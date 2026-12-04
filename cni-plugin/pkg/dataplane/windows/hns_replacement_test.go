package windows

import (
	"fmt"
	"net"
	"strings"
	"testing"

	apiv3 "github.com/projectcalico/api/pkg/apis/projectcalico/v3"
)

func liveDualStackHNS() *mockHNS {
	m := newMockHNS()
	m.networks["Calico"] = &HNSNetworkInfo{Id: "live", Name: "Calico", Type: "L2Bridge", ManagementIP: "192.0.2.20", Subnets: []HNSSubnet{
		{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
		{AddressPrefix: "2001:db8:1::/116", GatewayAddress: "2001:db8:1::1"},
	}}
	m.AddLocalEndpoint("running-pod", "Calico")
	return m
}

func requireLiveNetworkKept(t *testing.T, m *mockHNS) {
	t.Helper()
	if m.deleteCalls != 0 || m.createCalls != 0 {
		t.Fatalf("live L2Bridge was replaced: deletes=%d creates=%d", m.deleteCalls, m.createCalls)
	}
	if n := m.networks["Calico"]; n == nil || n.Id != "live" || m.localEndpoints["running-pod"] != "Calico" {
		t.Fatalf("live L2Bridge or its endpoints were lost: %+v %v", n, m.localEndpoints)
	}
}

// Calico IPAM returns an address reused for a rebuilt sandbox as a host-length
// prefix. It belongs to the node's block, so it must attach to the live bridge.
func TestPerPodReusedSandboxAddressKeepsLiveNetwork(t *testing.T) {
	m := liveDualStackHNS()
	network, err := ensureNetworkExistsWithAPI("Calico", mustParseCIDR("10.3.16.20/32"), mustParseCIDR("2001:db8:1::20/128"), "192.0.2.20", "", testLogger(), m)
	if err != nil {
		t.Fatal(err)
	}
	requireLiveNetworkKept(t, m)
	if network.Id != "live" {
		t.Fatalf("got network %+v", network)
	}
}

// A host-length prefix never describes a network subnet, so it can never be
// the positive reason for replacing the node's bridge.
func TestPerPodHostLengthAddressOutsideNetworkRefusesReplacement(t *testing.T) {
	m := liveDualStackHNS()
	_, err := ensureNetworkExistsWithAPI("Calico", mustParseCIDR("10.3.17.20/32"), mustParseCIDR("2001:db8:2::20/128"), "192.0.2.20", "", testLogger(), m)
	if err == nil {
		t.Fatal("host-length address outside the bridge was accepted")
	}
	requireLiveNetworkKept(t, m)
}

// An HNS query that fails says nothing about whether the network exists.
func TestNetworkLookupErrorNeverMutatesHNS(t *testing.T) {
	for _, startup := range []bool{false, true} {
		t.Run(fmt.Sprintf("startup=%v", startup), func(t *testing.T) {
			m := liveDualStackHNS()
			m.getErr = fmt.Errorf("hnsCall failed in Win32: The RPC server is unavailable. (0x6ba)")
			ensure := ensureNetworkExistsWithAPI
			if startup {
				ensure = ensureNetworkExistsWithAPIAllowRecreate
			}
			_, err := ensure("Calico", mustParseCIDR("10.3.16.0/26"), mustParseCIDR("2001:db8:2::/116"), "192.0.2.20", "", testLogger(), m)
			if err == nil || !strings.Contains(err.Error(), "0x6ba") {
				t.Fatalf("lookup failure must be returned, got %v", err)
			}
			requireLiveNetworkKept(t, m)
		})
	}
}

// When the replacement cannot be created, the node must not be left without
// any Calico network: the previous bridge is recreated before failing.
func TestFailedReplacementRestoresPreviousNetwork(t *testing.T) {
	m := liveDualStackHNS()
	m.createFailFor = 10
	m.createErr = fmt.Errorf("hnsCall failed in Win32: Element not found. (0x490)")
	returned, err := ensureNetworkExistsWithAPIAllowRecreate("Calico", mustParseCIDR("10.3.16.0/26"), mustParseCIDR("2001:db8:2::/116"), "192.0.2.20", "", testLogger(), m)
	if err == nil || !strings.Contains(err.Error(), "0x490") {
		t.Fatalf("replacement failure must be returned, got %v", err)
	}
	restored := m.networks["Calico"]
	if returned != restored {
		t.Fatalf("caller must get the restored network to rebuild its host endpoint: %+v", returned)
	}
	if restored == nil || restored.Type != "L2Bridge" || restored.ManagementIP != "192.0.2.20" ||
		networkSubnetsNeedRecreate(restored, mustParseCIDR("10.3.16.0/26"), mustParseCIDR("2001:db8:1::/116")) {
		t.Fatalf("previous Calico network not restored: %+v", restored)
	}
}

// A per-pod ADD whose datastore reads failed (API server unavailable after
// IPAM) has no confirmed reason to replace, or to create, the node's bridge.
func TestPerPodUnconfirmedSubnetsNeverMutateHNS(t *testing.T) {
	unconfirmed := networkIntent{caller: "CNI ADD"}
	m := liveDualStackHNS()
	_, err := ensureNetworkExistsWithIntent("Calico", mustParseCIDR("10.3.17.0/26"), mustParseCIDR("2001:db8:2::/116"), "192.0.2.20", "", unconfirmed, testLogger(), m)
	if err == nil {
		t.Fatal("unconfirmed subnets replaced the bridge")
	}
	requireLiveNetworkKept(t, m)

	m = newMockHNS()
	if _, err := ensureNetworkExistsWithIntent("Calico", mustParseCIDR("10.3.17.0/26"), mustParseCIDR("2001:db8:2::/116"), "", "", unconfirmed, testLogger(), m); err == nil || m.createCalls != 0 {
		t.Fatalf("unconfirmed subnets created a bridge: err=%v creates=%d", err, m.createCalls)
	}

	// The same ADD still attaches to a bridge that already serves the pod.
	m = liveDualStackHNS()
	if _, err := ensureNetworkExistsWithIntent("Calico", mustParseCIDR("10.3.16.20/32"), mustParseCIDR("2001:db8:1::20/128"), "", "", unconfirmed, testLogger(), m); err != nil {
		t.Fatal(err)
	}
	requireLiveNetworkKept(t, m)
}

func TestNetworkDeletionIsRecordedWithCallerAndReason(t *testing.T) {
	recordedDeletions = nil
	m := liveDualStackHNS()
	if _, err := ensureNetworkExistsWithAPIAllowRecreate("Calico", mustParseCIDR("10.3.16.0/26"), mustParseCIDR("2001:db8:2::/116"), "192.0.2.20", "", testLogger(), m); err != nil {
		t.Fatal(err)
	}
	if len(recordedDeletions) != 1 {
		t.Fatalf("want one deletion record, got %+v", recordedDeletions)
	}
	r := recordedDeletions[0]
	for _, want := range []string{"calico-node startup", "2001:db8:1::/116", "2001:db8:2::/116"} {
		if !strings.Contains(r.Reason, want) {
			t.Errorf("reason %q lacks %q", r.Reason, want)
		}
	}
	if r.Network != "Calico" || r.ID != "live" || r.PID == 0 || !strings.Contains(r.CodePath, "ensureNetworkExistsWithIntent") || r.Error != "" {
		t.Errorf("incomplete deletion record %+v", r)
	}
}

func TestSubnetsAreIPAMBlocks(t *testing.T) {
	pools := []apiv3.IPPool{
		{Spec: apiv3.IPPoolSpec{CIDR: "10.3.0.0/16", BlockSize: 26}},
		{Spec: apiv3.IPPoolSpec{CIDR: "2001:db8::/32", BlockSize: 116}},
	}
	for _, tc := range []struct {
		subnets []*net.IPNet
		want    bool
	}{
		{[]*net.IPNet{mustParseCIDR("10.3.16.0/26"), mustParseCIDR("2001:db8:1::/116")}, true},
		{[]*net.IPNet{mustParseCIDR("10.3.16.0/26"), nil}, true},
		{[]*net.IPNet{mustParseCIDR("10.3.16.20/32"), mustParseCIDR("2001:db8:1::/116")}, false},
		{[]*net.IPNet{mustParseCIDR("10.3.16.0/26"), mustParseCIDR("2001:db8:1::20/128")}, false},
		{[]*net.IPNet{mustParseCIDR("10.3.16.0/24")}, false},
		{[]*net.IPNet{mustParseCIDR("10.4.16.0/26")}, false},
	} {
		if got := subnetsAreIPAMBlocks(pools, tc.subnets...); got != tc.want {
			t.Errorf("subnetsAreIPAMBlocks(%v) = %v, want %v", tc.subnets, got, tc.want)
		}
	}
	if subnetsAreIPAMBlocks(nil, mustParseCIDR("10.3.16.0/26")) {
		t.Error("no listed pool confirmed a block")
	}
}
