package windows

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"runtime/debug"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Microsoft/hcsshim"
	"github.com/Microsoft/hcsshim/hcn"
	"github.com/containernetworking/cni/pkg/skel"
	cniv1 "github.com/containernetworking/cni/pkg/types/100"
	apiv3 "github.com/projectcalico/api/pkg/apis/projectcalico/v3"
	"github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/cni-plugin/pkg/types"
	"github.com/projectcalico/calico/libcalico-go/lib/apis/internalapi"
	calicoclient "github.com/projectcalico/calico/libcalico-go/lib/clientv3"
	"github.com/projectcalico/calico/libcalico-go/lib/options"
)

// These tests drive the production Windows dataplane against real HNS in a
// disposable VM with exactly one topology adapter. They create and replace the
// Calico L2Bridge and change the host's routes; never run them elsewhere.
const (
	labMgmtIPv4     = "192.0.2.10"
	labMgmtGateway  = "192.0.2.1"
	labBlockV4      = "198.18.10.0/26"
	labBlockV6      = "2001:db8:10::/116"
	labPodV4        = "198.18.10.20"
	labPodV6        = "2001:db8:10::20"
	labManagedRoute = "203.0.113.0/24"
	labRouteMetric  = 77
)

func requireL2BridgeLab(t *testing.T) {
	t.Helper()
	if os.Getenv("LABCONTAINERS_L2BRIDGE_REPRO") != "1" {
		t.Skip("requires a disposable single-adapter Windows lab VM")
	}
	// Production backoff is minutes; the decisions under test do not depend on it.
	oldPre, oldRetry := preCreateNetworkSleep, createNetworkRetrySleep
	preCreateNetworkSleep = time.Second
	createNetworkRetrySleep = func(int) time.Duration { return time.Second }
	t.Cleanup(func() { preCreateNetworkSleep, createNetworkRetrySleep = oldPre, oldRetry })
}

func labPowerShell(t *testing.T, script string) string {
	t.Helper()
	out, err := exec.Command(`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`,
		"-NoProfile", "-NonInteractive", "-Command", "$ErrorActionPreference='Stop'; "+script).CombinedOutput()
	if err != nil {
		t.Fatalf("PowerShell failed: %v\n%s\nscript: %s", err, out, script)
	}
	return strings.TrimSpace(string(out))
}

// labManagementAddress gives the only topology adapter a fixed management
// address. HNS moves it to the vEthernet adapter when the L2Bridge is created.
func labManagementAddress(t *testing.T) {
	t.Helper()
	labPowerShell(t, `
$owned = @(Get-NetIPAddress -IPAddress '`+labMgmtIPv4+`' -ErrorAction SilentlyContinue)
if (!$owned.Count) {
  $nic = @(Get-NetAdapter -Physical | Where-Object Status -ne 'Disabled')
  if ($nic.Count -ne 1) { throw "expected one topology adapter, found $($nic.Count)" }
  New-NetIPAddress -InterfaceIndex $nic[0].ifIndex -IPAddress '`+labMgmtIPv4+`' -PrefixLength 24 | Out-Null
}
$deadline = (Get-Date).AddSeconds(60)
while (@(Get-NetIPAddress -IPAddress '`+labMgmtIPv4+`' -ErrorAction SilentlyContinue | Where-Object AddressState -eq 'Preferred').Count -ne 1) {
  if ((Get-Date) -gt $deadline) { throw 'management address did not become preferred' }
  Start-Sleep -Milliseconds 500
}`)
}

func labStartupNetwork(t *testing.T, logger *logrus.Entry) *hcsshim.HNSNetwork {
	t.Helper()
	labManagementAddress(t)
	network, err := SetupL2bridgeNetworkAllowRecreate("Calico", mustParseCIDR(labBlockV4), mustParseCIDR(labBlockV6), labMgmtIPv4, "", logger)
	if err != nil {
		t.Fatal("node startup could not create the Calico L2Bridge:", err)
	}
	return network
}

// recordingHNS is the production HNS API; it only remembers who deleted what.
type recordingHNS struct {
	HNSNetworkAPI
	mu      sync.Mutex
	deletes []string
	created func(*HNSNetworkInfo)
}

func (r *recordingHNS) Delete(network *HNSNetworkInfo) error {
	r.mu.Lock()
	r.deletes = append(r.deletes, fmt.Sprintf("delete %s (%s) from:\n%s", network.Name, network.Id, debug.Stack()))
	r.mu.Unlock()
	return r.HNSNetworkAPI.Delete(network)
}

func (r *recordingHNS) Create(request string) (*HNSNetworkInfo, error) {
	network, err := r.HNSNetworkAPI.Create(request)
	if err != nil {
		r.mu.Lock()
		r.deletes = append(r.deletes, fmt.Sprintf("HNS rejected create %s: %v", request, err))
		r.mu.Unlock()
	}
	if err == nil && r.created != nil {
		r.created(network)
	}
	return network, err
}

func recordHNS(t *testing.T) *recordingHNS {
	t.Helper()
	recorder := &recordingHNS{HNSNetworkAPI: defaultHNS}
	defaultHNS = recorder
	t.Cleanup(func() { defaultHNS = recorder.HNSNetworkAPI })
	return recorder
}

type labLogs struct {
	mu      sync.Mutex
	entries []string
}

func (l *labLogs) Levels() []logrus.Level { return logrus.AllLevels }
func (l *labLogs) Fire(e *logrus.Entry) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.entries = append(l.entries, e.Time.Format(time.RFC3339Nano)+" "+e.Level.String()+" "+e.Message)
	return nil
}

func captureLogs(t *testing.T) *labLogs {
	t.Helper()
	hook := &labLogs{}
	logrus.AddHook(hook)
	t.Cleanup(func() { logrus.StandardLogger().ReplaceHooks(make(logrus.LevelHooks)) })
	return hook
}

// Fake datastore: IPAM already answered (pools listed); the node lookup either
// answers or fails like an API server that went away during the ADD.
type labCalicoClient struct {
	calicoclient.Interface
	nodeErr error
}

type labPools struct {
	calicoclient.IPPoolInterface
}

type labNodes struct {
	calicoclient.NodeInterface
	err error
}

func (c labCalicoClient) IPPools() calicoclient.IPPoolInterface { return labPools{} }
func (c labCalicoClient) Nodes() calicoclient.NodeInterface     { return labNodes{err: c.nodeErr} }

func (labPools) List(context.Context, options.ListOptions) (*apiv3.IPPoolList, error) {
	pools := &apiv3.IPPoolList{}
	for _, cidr := range []string{"198.18.0.0/16", "2001:db8:10::/48"} {
		pool := apiv3.NewIPPool()
		pool.Spec.CIDR = cidr
		pool.Spec.BlockSize = 26
		if strings.Contains(cidr, ":") {
			pool.Spec.BlockSize = 116
		}
		pool.Spec.NATOutgoing = true
		pools.Items = append(pools.Items, *pool)
	}
	return pools, nil
}

func (n labNodes) Get(context.Context, string, options.GetOptions) (*internalapi.Node, error) {
	if n.err != nil {
		return nil, n.err
	}
	node := internalapi.NewNode()
	node.Spec.BGP = &internalapi.NodeBGPSpec{IPv4Address: labMgmtIPv4 + "/24"}
	return node, nil
}

func labPodNamespace(t *testing.T) string {
	t.Helper()
	ns, err := hcn.NewNamespace(hcn.NamespaceTypeHost).Create()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ids, _ := hcn.GetNamespaceEndpointIds(ns.Id)
		for _, id := range ids {
			if ep, err := hcn.GetEndpointByID(id); err == nil {
				_ = deleteEndpointWithDetach(ep.Id, ns.Id, realEndpointDeletion{})
			}
		}
		if err := ns.Delete(); err != nil && !hcn.IsNotFoundError(err) {
			t.Error("namespace cleanup:", err)
		}
	})
	return ns.Id
}

func labPodAdd(t *testing.T, client calicoclient.Interface, result *cniv1.Result) error {
	t.Helper()
	netns := labPodNamespace(t)
	conf := types.NetConf{Name: "Calico", WindowsUseSingleNetwork: true, Nodename: "lab-node"}
	d := NewWindowsDataplane(conf, logrus.WithField("lab", t.Name()))
	args := &skel.CmdArgs{
		ContainerID: fmt.Sprintf("lab%x", time.Now().UnixNano()),
		Netns:       netns,
		IfName:      "eth0",
		StdinData:   []byte(`{"cniVersion":"1.0.0","name":"Calico","type":"calico"}`),
	}
	_, _, err := d.DoNetworking(context.Background(), client, args, result, "lab", nil, internalapi.NewWorkloadEndpoint(), nil, false)
	return err
}

func cniResult(v4, v6 string) *cniv1.Result {
	result := &cniv1.Result{CNIVersion: cniv1.ImplementedSpecVersion}
	for _, cidr := range []string{v4, v6} {
		ip, ipNet, err := net.ParseCIDR(cidr)
		if err != nil {
			panic(err)
		}
		ipNet.IP = ip
		result.IPs = append(result.IPs, &cniv1.IPConfig{Address: *ipNet})
	}
	return result
}

// A sandbox rebuilt for an existing pod reuses that pod's addresses. Calico
// IPAM returns a requested address as a host-length prefix, while a freshly
// auto-assigned one carries the affine block's prefix. The Windows dataplane
// must never treat the former as the node network's subnet.
func TestLabPodAddDoesNotReplaceLiveL2Bridge(t *testing.T) {
	requireL2BridgeLab(t)
	apiDown := errors.New(`Get "https://10.96.0.1:443/apis/crd.projectcalico.org/v1/nodes/lab-node": dial tcp 10.96.0.1:443: connectex: No connection could be made because the target machine actively refused it.`)
	cases := []struct {
		name   string
		client calicoclient.Interface
		result *cniv1.Result
	}{
		{"fresh block address, API down after IPAM", labCalicoClient{nodeErr: apiDown}, cniResult(labPodV4+"/26", labPodV6+"/116")},
		{"reused sandbox address, API up", labCalicoClient{}, cniResult(labPodV4+"/32", labPodV6+"/128")},
		{"reused sandbox address, API down after IPAM", labCalicoClient{nodeErr: apiDown}, cniResult(labPodV4+"/32", labPodV6+"/128")},
		{"other block, API down after IPAM", labCalicoClient{nodeErr: apiDown}, cniResult("198.18.20.20/26", "2001:db8:10:1::20/116")},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			logs := captureLogs(t)
			before := labStartupNetwork(t, logrus.WithField("lab", "startup"))
			recorder := recordHNS(t)
			err := labPodAdd(t, tc.client, tc.result)
			after, lookupErr := hcsshim.GetHNSNetworkByName("Calico")
			if lookupErr != nil || after == nil || !strings.EqualFold(after.Id, before.Id) || len(recorder.deletes) != 0 {
				t.Errorf("pod ADD replaced the live Calico L2Bridge %s: now=%v lookup=%v add=%v", before.Id, after, lookupErr, err)
				for _, d := range recorder.deletes {
					t.Log(d)
				}
				for _, line := range logs.entries {
					t.Log(line)
				}
				return
			}
			t.Logf("Calico L2Bridge %s preserved; ADD returned %v", before.Id, err)
		})
	}
}

// A replacement may leave the administrator route present only in the active
// store after HNS rebinds the management adapter. Recovery must still finish
// with a working Calico network and must not wedge every later reconciliation.
func TestLabActiveStoreOnlyManagementRouteKeepsCalicoNetwork(t *testing.T) {
	requireL2BridgeLab(t)
	logs := captureLogs(t)
	logger := logrus.WithField("lab", "startup")
	labStartupNetwork(t, logger)
	labPowerShell(t, `
$index = (Get-NetIPAddress -IPAddress '`+labMgmtIPv4+`').InterfaceIndex
Get-NetRoute -DestinationPrefix '`+labManagedRoute+`' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
New-NetRoute -DestinationPrefix '`+labManagedRoute+`' -NextHop '`+labMgmtGateway+`' -InterfaceIndex $index -RouteMetric `+fmt.Sprint(labRouteMetric)+` | Out-Null`)
	t.Cleanup(func() {
		_ = exec.Command(`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`, "-NoProfile", "-Command",
			`Get-NetRoute -DestinationPrefix '`+labManagedRoute+`' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false`).Run()
	})
	recorder := recordHNS(t)
	recorder.created = func(*HNSNetworkInfo) {
		// After this replacement the administrator route survives only in
		// the active store, as observed after HNS adapter rebinds.
		labPowerShell(t, `
$deadline = (Get-Date).AddSeconds(60)
do {
  $index = @(Get-NetIPAddress -IPAddress '`+labMgmtIPv4+`' -ErrorAction SilentlyContinue | Where-Object AddressState -eq 'Preferred').InterfaceIndex
  if ($index) { break }
  Start-Sleep -Milliseconds 500
} while ((Get-Date) -lt $deadline)
if (!$index) { throw 'management address missing after HNS create' }
Get-NetRoute -DestinationPrefix '`+labManagedRoute+`' -PolicyStore PersistentStore -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
if (!@(Get-NetRoute -DestinationPrefix '`+labManagedRoute+`' -PolicyStore ActiveStore -ErrorAction SilentlyContinue).Count) {
  New-NetRoute -DestinationPrefix '`+labManagedRoute+`' -NextHop '`+labMgmtGateway+`' -InterfaceIndex $index -RouteMetric `+fmt.Sprint(labRouteMetric)+` -PolicyStore ActiveStore | Out-Null
}`)
	}
	// Node startup has positively confirmed a new IPv6 block: a planned replacement.
	_, err := SetupL2bridgeNetworkAllowRecreate("Calico", mustParseCIDR(labBlockV4), mustParseCIDR("2001:db8:11::/116"), labMgmtIPv4, "", logger)
	recorder.created = nil
	network, lookupErr := hcsshim.GetHNSNetworkByName("Calico")
	hostEP, epErr := hcsshim.GetHNSEndpointByName("Calico_ep")
	if err != nil || lookupErr != nil || epErr != nil || !strings.EqualFold(hostEP.VirtualNetwork, network.Id) {
		t.Errorf("replacement left no working Calico network: setup=%v network=%v/%v hostEndpoint=%v/%v", err, network, lookupErr, hostEP, epErr)
		for _, line := range logs.entries {
			t.Log(line)
		}
	}
	// A pod ADD after the failure must not stay wedged on the checkpoint.
	if _, err := SetupL2bridgeNetworkAllowRecreate("Calico", mustParseCIDR(labBlockV4), mustParseCIDR("2001:db8:11::/116"), labMgmtIPv4, "", logger); err != nil {
		t.Errorf("reconciliation stays wedged after the route step: %v", err)
	}
	stores := labPowerShell(t, `(@(Get-NetRoute -DestinationPrefix '`+labManagedRoute+`' -PolicyStore PersistentStore -ErrorAction SilentlyContinue).Count).ToString() + '/' + (@(Get-NetRoute -DestinationPrefix '`+labManagedRoute+`' -PolicyStore ActiveStore -ErrorAction SilentlyContinue).Count).ToString()`)
	// Windows cannot add a persistent-only copy beside an active route; the
	// working route must be kept, not replaced.
	if stores != "0/1" {
		t.Errorf("administrator route persistent/active = %s, want 0/1", stores)
	}
}
