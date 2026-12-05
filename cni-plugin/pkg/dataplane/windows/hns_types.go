// Copyright (c) 2024 Tigera, Inc. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package windows

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"time"

	apiv3 "github.com/projectcalico/api/pkg/apis/projectcalico/v3"
	"github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/libcalico-go/lib/winutils"
)

// Tuning knobs for the create-and-verify ManagementIPv6 pinning loop.
// Exposed as package vars so tests can shorten them; production uses
// the defaults (~15-30s of total polling budget per recreate). Setting
// createMgmtIPv6Retries=1 disables the outer retry but the post-create
// poll still runs.
var (
	createMgmtIPv6Retries   = 3
	createMgmtIPv6PollSteps = 5
	createMgmtIPv6PollSleep = 3 * time.Second
	preCreateNetworkSleep   = 10 * time.Second
	createNetworkRetrySleep = func(attempt int) time.Duration {
		delay := time.Duration(3*attempt) * time.Second
		if delay > 10*time.Second {
			delay = 10 * time.Second
		}
		return delay
	}
)

func windowsIPv6SupportEnabled() bool {
	return strings.EqualFold(os.Getenv("FELIX_IPV6SUPPORT"), "true")
}

// HNSSubnet mirrors hcsshim.Subnet without the hcsshim dependency.
type HNSSubnet struct {
	AddressPrefix  string
	GatewayAddress string
}

// HNSNetworkInfo mirrors the fields of hcsshim.HNSNetwork used by our logic.
//
// ManagementIP and ManagementIPv6 are the host-side IPs that VFP installs
// permit rules for, so traffic destined to those addresses is delivered
// to the management OS rather than swallowed by the vSwitch. NDP for any
// host IPv6 outside ManagementIPv6 is dropped — this is the failure mode
// that traps ULA-target NS when the L2Bridge is created with the GUA as
// ManagementIPv6 (HNS auto-picks the first IPv6 on the NIC, which is the
// SLAAC-derived GUA, not the ULA we want to use for stable BGP).
type HNSNetworkInfo struct {
	Id             string
	Name           string
	Type           string
	Subnets        []HNSSubnet
	ManagementIP   string
	ManagementIPv6 string
}

// HNSEndpointInfo mirrors the fields of hcsshim.HNSEndpoint used by our logic.
type HNSEndpointInfo struct {
	Id             string
	Name           string
	VirtualNetwork string
	IPAddress      net.IP
	// State is the HNS endpoint lifecycle state (hcsshim EndpointState).
	State uint16
	// NamespaceID is the HCN namespace the endpoint is attached to, if any.
	NamespaceID string
}

// HNSNetworkAPI abstracts HNS network operations for testing.
type HNSNetworkAPI interface {
	// Preserve administrator route intent across HNS adapter replacement.
	// Begin must durably checkpoint before deletion. Complete must retain the
	// checkpoint on failure so a subsequent ADD can finish without recreation.
	BeginManagementRouteTransition(logger *logrus.Entry) error
	CompleteManagementRouteTransition(logger *logrus.Entry) error
	BeginBGPSessionTransition(logger *logrus.Entry) error
	CompleteBGPSessionTransition(logger *logrus.Entry, network *HNSNetworkInfo) error
	GetByName(name string) (*HNSNetworkInfo, error)
	Delete(network *HNSNetworkInfo) error
	Create(jsonRequest string) (*HNSNetworkInfo, error)
	// EnsureWeakHost reconciles WeakHostReceive / WeakHostSend /
	// Forwarding to Enabled on the host's management vNIC and the
	// L2Bridge endpoint vNIC for both IPv4 and IPv6. Must be called
	// every time the L2Bridge network is created/recreated, because
	// HNS resets these settings to Disabled on every recreate.
	//
	// Without WeakHostReceive=Enabled on vEthernet (Ethernet), the
	// strong-host model drops cross-node Linux→Win pod packets that
	// arrive on the management adapter destined for a pod IP whose
	// route points at vEthernet (Calico_ep). Empirically observed
	// after a DHCPv6-PD prefix rotation triggered
	// networkNeedsRecreate from the per-pod CNI path: WeakHost reset
	// to Disabled, every Linux pod → Win pod ping went 100% loss
	// even though Linux node → Win pod still worked. Apply-WeakHost
	// in node-service.ps1 only fires on calico-node startup, not on
	// CNI-driven recreates, hence this hook in the CNI dataplane.
	EnsureWeakHost(logger *logrus.Entry) error

	// StripNonDesiredHostIPv6 removes RA-derived host IPv6 addresses
	// from vEthernet (Ethernet*) that don't match the operator's
	// desired ManagementIPv6. Caller MUST disable RouterDiscovery
	// first via DisableHostIPv6RouterDiscovery so SLAAC doesn't
	// re-add the addresses while HNS is scanning the NIC.
	StripNonDesiredHostIPv6(mgmtIPv6 string, logger *logrus.Entry) error

	// DisableHostIPv6RouterDiscovery / RestoreHostIPv6RouterDiscovery
	// bracket the create+verify block. While disabled, SLAAC cannot
	// re-add a GUA we just removed. Called ONCE per outer block (not
	// per retry) because the underlying CIM provider is flaky.
	DisableHostIPv6RouterDiscovery(logger *logrus.Entry) error
	RestoreHostIPv6RouterDiscovery(logger *logrus.Entry) error
}

// HNSEndpointAPI abstracts HNS endpoint operations for testing.
type HNSEndpointAPI interface {
	GetByName(name string) (*HNSEndpointInfo, error)
	Delete(endpoint *HNSEndpointInfo) error
	Create(jsonRequest string) (*HNSEndpointInfo, error)
	HostAttach(endpoint *HNSEndpointInfo, compartmentID uint16) error
	// LocalEndpoints lists the network's endpoints on this host, excluding
	// remote endpoints.
	LocalEndpoints(networkID string) ([]*HNSEndpointInfo, error)
	// NamespaceExists reports whether an HCN namespace still exists.
	NamespaceExists(namespaceID string) (bool, error)
}

// HostEndpointReplacementRefusedError reports that replacing the host endpoint
// was refused because pod endpoints attached to live namespaces depend on it.
type HostEndpointReplacementRefusedError struct {
	Endpoint, ID, Network, Reason string
	LiveEndpoints                 []string
}

func (e *HostEndpointReplacementRefusedError) Error() string {
	return fmt.Sprintf("refusing to replace host endpoint %s (%s) on network %s: %s; %d pod endpoint(s) attached to live namespaces would lose their host path: %s",
		e.Endpoint, e.ID, e.Network, e.Reason, len(e.LiveEndpoints), strings.Join(e.LiveEndpoints, ", "))
}

// getNthIP returns the network address of PodCIDR offset by n. Carries
// across byte boundaries, so it works correctly for any n that fits in
// the address family (n up to 2^32-1 for IPv4, 2^64-1+ for IPv6 in
// practice limited by uint64 here, which is enough for /64 carving).
//
// Used for picking the gateway (n=1) and host endpoint (n=2) within a
// pod block, plus tests that exercise carry across larger n.
func getNthIP(PodCIDR *net.IPNet, n int) net.IP {
	ip := PodCIDR.IP
	add := uint64(n)
	if v4 := ip.To4(); v4 != nil {
		buf := make([]byte, 4)
		copy(buf, v4)
		var carry uint64 = add
		for i := 3; i >= 0 && carry > 0; i-- {
			sum := uint64(buf[i]) + (carry & 0xff)
			buf[i] = byte(sum & 0xff)
			carry = (carry >> 8) + (sum >> 8)
		}
		return buf
	}
	buf := make([]byte, 16)
	copy(buf, ip.To16())
	var carry uint64 = add
	for i := 15; i >= 0 && carry > 0; i-- {
		sum := uint64(buf[i]) + (carry & 0xff)
		buf[i] = byte(sum & 0xff)
		carry = (carry >> 8) + (sum >> 8)
	}
	return buf
}

// networkNeedsRecreate checks whether an existing HNS network can satisfy
// the requested IPv4 (and optional IPv6) configuration. Returns true when
// the network must be recreated.
//
// Asymmetric semantics: the caller (CNI plugin) is invoked per-pod, and
// pods do not all request the same address families. The function MUST
// NOT trigger a recreate just because the existing network has more
// subnets than the current pod needs. Specifically, an IPv4-only pod's
// CNI invocation (subNetV6==nil) must reuse a dual-stack network as-is,
// because deleting it would destroy every running dual-stack pod's HNS
// endpoint.
//
// Stripping IPv6 from the node network entirely is operator-driven via
// FELIX_IPV6SUPPORT=false at calico-node startup, not a per-pod CNI
// decision.
//
// Recreate is required in these cases:
//   - existing has no matching IPv4 prefix/gateway (subV4 changed)
//   - subNetV6 != nil and existing does not contain a matching IPv6 entry
//     (network needs to gain IPv6, or the IPv6 prefix rotated via DHCPv6-PD)
//
// Recreate is NOT triggered when:
//   - subNetV6 == nil and existing already has matching IPv4 (extra IPv6
//     entries are tolerated)
//   - subNetV6 == nil and existing has matching IPv4 plus extra unrelated
//     IPv4 subnets (don't tear down on per-pod CNI invocations)
//   - both prefixes match exactly, regardless of subnet ordering
//
// Recreate is also triggered when the caller has explicit ManagementIP /
// ManagementIPv6 expectations that don't match the existing network. This
// catches the case where Calico's IP autodetection has been re-pointed
// (e.g. from GUA to a stable ULA) but the HNS L2Bridge still holds the
// old auto-picked address. VFP only delivers NS to the management OS for
// the registered ManagementIP/v6, so a stale value silently breaks NDP.
func networkNeedsRecreate(existing *HNSNetworkInfo, subNet *net.IPNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6 string) bool {
	return networkNeedsRecreateWithOptions(existing, subNet, subNetV6, mgmtIP, mgmtIPv6, true)
}

func networkSubnetsNeedRecreate(existing *HNSNetworkInfo, subNet *net.IPNet, subNetV6 *net.IPNet) bool {
	v4Prefix := subNet.String()
	v4GW := getNthIP(subNet, 1).String()

	v4Found := false
	for _, s := range existing.Subnets {
		if s.AddressPrefix == v4Prefix && s.GatewayAddress == v4GW {
			v4Found = true
			break
		}
	}
	if !v4Found {
		return true
	}

	if subNetV6 == nil {
		return false
	}

	v6Prefix := subNetV6.String()
	v6GW := getNthIP(subNetV6, 1).String()
	for _, s := range existing.Subnets {
		if s.AddressPrefix == v6Prefix && s.GatewayAddress == v6GW {
			return false
		}
	}
	return true
}

func networkNeedsRecreateWithOptions(existing *HNSNetworkInfo, subNet *net.IPNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6 string, checkMgmtIPv6 bool) bool {
	if networkSubnetsNeedRecreate(existing, subNet, subNetV6) {
		return true
	}

	if mgmtIP != "" && existing.ManagementIP != "" && existing.ManagementIP != mgmtIP {
		return true
	}
	if checkMgmtIPv6 && mgmtIPv6 != "" && existing.ManagementIPv6 != "" && existing.ManagementIPv6 != mgmtIPv6 {
		return true
	}

	return false
}

// networkIntent states who is reconciling the Calico network and what the
// requested subnets are known to be.
type networkIntent struct {
	// caller names the reconciler in logs and deletion records.
	caller string
	// startup is calico-node startup. Its subnets are the node's IPAM blocks
	// from EnsureBlock, so it may replace a bridge whose subnets or
	// management addresses differ.
	startup bool
	// confirmed reports that this invocation read the requested subnets and
	// management addresses from the datastore: they are IPAM blocks of a
	// listed IPPool and the node's BGP addresses were read successfully. A
	// per-pod ADD mutates HNS only on confirmed intent.
	confirmed bool
}

// ensureNetworkExistsWithAPI creates or validates the Calico HNS L2Bridge network.
//
// mgmtIP / mgmtIPv6 are the host's BGP/cluster IPs (typically populated
// by Calico IP autodetection — node.Spec.BGP.IPv4Address and IPv6Address).
// When non-empty they are forwarded to HNS as ManagementIP / ManagementIPv6
// in the create request, which makes VFP deliver NS for those exact
// addresses to the management OS. Empty string means "let HNS pick from
// the underlying NIC" (the legacy behaviour).
func ensureNetworkExistsWithAPI(networkName string, subNet *net.IPNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6 string, logger *logrus.Entry, api HNSNetworkAPI) (*HNSNetworkInfo, error) {
	return ensureNetworkExistsWithIntent(networkName, subNet, subNetV6, mgmtIP, mgmtIPv6, networkIntent{caller: "CNI ADD", confirmed: true}, logger, api)
}

func ensureNetworkExistsWithAPIAllowRecreate(networkName string, subNet *net.IPNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6 string, logger *logrus.Entry, api HNSNetworkAPI) (*HNSNetworkInfo, error) {
	return ensureNetworkExistsWithIntent(networkName, subNet, subNetV6, mgmtIP, mgmtIPv6, networkIntent{caller: "calico-node startup", startup: true, confirmed: true}, logger, api)
}

// isHostPrefix reports a /32 or /128: one address, never a network subnet.
// Calico IPAM returns these for an address reused by a rebuilt sandbox.
func isHostPrefix(subnet *net.IPNet) bool {
	if subnet == nil {
		return false
	}
	ones, bits := subnet.Mask.Size()
	return ones == bits
}

// networkSubnetFor returns the network's subnet containing ip, or nil.
func networkSubnetFor(network *HNSNetworkInfo, ip net.IP) *net.IPNet {
	if network == nil || ip == nil {
		return nil
	}
	for _, s := range network.Subnets {
		_, subnet, err := net.ParseCIDR(s.AddressPrefix)
		if err == nil && subnet.Contains(ip) && (subnet.IP.To4() == nil) == (ip.To4() == nil) {
			return subnet
		}
	}
	return nil
}

// networkIPv4Subnet returns the network's IPv4 subnet, or nil.
func networkIPv4Subnet(network *HNSNetworkInfo) *net.IPNet {
	for _, s := range network.Subnets {
		if _, subnet, err := net.ParseCIDR(s.AddressPrefix); err == nil && subnet.IP.To4() != nil {
			return subnet
		}
	}
	return nil
}

// networkServesPod reports whether the network already carries the pod's
// addresses, whatever prefix length the IPAM result used for them.
func networkServesPod(network *HNSNetworkInfo, subNet, subNetV6 *net.IPNet) bool {
	if subNet != nil && networkSubnetFor(network, subNet.IP) == nil {
		return false
	}
	if subNetV6 != nil && networkSubnetFor(network, subNetV6.IP) == nil {
		return false
	}
	return true
}

func describeSubnets(network *HNSNetworkInfo) string {
	var prefixes []string
	for _, s := range network.Subnets {
		prefixes = append(prefixes, s.AddressPrefix)
	}
	return "[" + strings.Join(prefixes, " ") + "]"
}

func describeRequest(subNet, subNetV6 *net.IPNet) string {
	request := subNet.String()
	if subNetV6 != nil {
		request += " " + subNetV6.String()
	}
	return "[" + request + "]"
}

// replacementReason decides whether an existing network must be replaced.
// It returns a non-empty reason only for a positively confirmed difference,
// and an error when the network must be kept but cannot serve the request.
func replacementReason(existing *HNSNetworkInfo, subNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6 string, intent networkIntent) (string, error) {
	request := describeRequest(subNet, subNetV6)
	if intent.startup {
		if !networkNeedsRecreateWithOptions(existing, subNet, subNetV6, mgmtIP, mgmtIPv6, true) {
			return "", nil
		}
		if networkSubnetsNeedRecreate(existing, subNet, subNetV6) {
			return fmt.Sprintf("%s: HNS network subnets %s differ from this node's IPAM blocks %s", intent.caller, describeSubnets(existing), request), nil
		}
		return fmt.Sprintf("%s: HNS ManagementIP %q/%q differs from the node's BGP addresses %q/%q",
			intent.caller, existing.ManagementIP, existing.ManagementIPv6, mgmtIP, mgmtIPv6), nil
	}
	staleManagement := mgmtIP != "" && existing.ManagementIP != "" && existing.ManagementIP != mgmtIP
	if networkServesPod(existing, subNet, subNetV6) {
		if staleManagement && existing.Type == "L2Bridge" {
			return "", fmt.Errorf("existing HNS network %s has stale ManagementIP values; refusing to delete live L2Bridge from per-pod CNI path", existing.Name)
		}
		if !staleManagement {
			return "", nil
		}
	}
	if isHostPrefix(subNet) || isHostPrefix(subNetV6) {
		return "", fmt.Errorf("pod addresses %s are outside HNS network %s subnets %s and the IPAM result carries no block prefix; refusing to replace the network", request, existing.Name, describeSubnets(existing))
	}
	if !intent.confirmed {
		return "", fmt.Errorf("pod subnets %s differ from HNS network %s subnets %s but the datastore did not confirm them; refusing to replace the network", request, existing.Name, describeSubnets(existing))
	}
	if staleManagement {
		return fmt.Sprintf("%s: HNS network subnets %s and ManagementIP %q differ from the confirmed IPAM blocks %s and BGP address %q", intent.caller, describeSubnets(existing), existing.ManagementIP, request, mgmtIP), nil
	}
	return fmt.Sprintf("%s: HNS network subnets %s do not contain the pod's confirmed IPAM blocks %s", intent.caller, describeSubnets(existing), request), nil
}

func ensureNetworkExistsWithIntent(networkName string, subNet *net.IPNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6 string, intent networkIntent, logger *logrus.Entry, api HNSNetworkAPI) (*HNSNetworkInfo, error) {
	// Only a successful lookup says whether the network exists. HNS errors
	// (RPC unavailable, service restarting) are never treated as absence.
	hnsNetwork, err := api.GetByName(networkName)
	if err != nil {
		return nil, fmt.Errorf("look up HNS network %s: %w", networkName, err)
	}
	reason := ""
	if hnsNetwork != nil {
		reason, err = replacementReason(hnsNetwork, subNet, subNetV6, mgmtIP, mgmtIPv6, intent)
		if err != nil {
			logger.WithError(err).Warnf("Keeping HNS network %s [%+v]", networkName, hnsNetwork)
			return nil, err
		}
		if reason == "" {
			logger.Infof("Found existing HNS network [%+v]", hnsNetwork)
		}
	} else {
		if !intent.startup {
			if isHostPrefix(subNet) || isHostPrefix(subNetV6) {
				return nil, fmt.Errorf("HNS network %s is missing and pod addresses %s carry no block prefix; refusing to create it from the per-pod CNI path", networkName, describeRequest(subNet, subNetV6))
			}
			if !intent.confirmed {
				return nil, fmt.Errorf("HNS network %s is missing and the datastore did not confirm pod subnets %s; refusing to create it from the per-pod CNI path", networkName, describeRequest(subNet, subNetV6))
			}
			if subNetV6 == nil && windowsIPv6SupportEnabled() {
				err := fmt.Errorf("HNS network %s is missing while Windows IPv6 support is enabled; refusing to create IPv4-only L2Bridge from per-pod CNI path", networkName)
				logger.WithError(err).Warn("Startup reconciliation must create the shared dual-stack L2Bridge network before pod CNI ADD")
				return nil, err
			}
		}
		reason = fmt.Sprintf("%s: HNS network %s does not exist", intent.caller, networkName)
	}

	if reason != "" {
		previous := hnsNetwork
		if previous != nil {
			// L2Bridge subnets can't be modified dynamically
			// (microsoft/hcsshim#786): replacing the network disrupts every
			// pod on it, so it only happens for the confirmed reason above.
			logger.Warnf("Replacing HNS network %s; existing pods will be disrupted. Reason: %s", networkName, reason)
		}
		if err := api.BeginManagementRouteTransition(logger); err != nil {
			return nil, fmt.Errorf("checkpoint management routes before HNS replacement: %w", err)
		}
		// Close sessions while their old interface can still deliver the BGP
		// Cease. Removing it first strands the remote Established session and
		// makes the peer reject replacement connections until its hold expires.
		if err := api.BeginBGPSessionTransition(logger); err != nil {
			return nil, fmt.Errorf("close BGP sessions before HNS replacement: %w", err)
		}
		if err := cleanupBlockingHNSNetworks(networkName, previous, false, reason, logger, api); err != nil {
			return nil, err
		}
		// Wait for the adapter to become available after deleting networks.
		time.Sleep(preCreateNetworkSleep)

		adapterName := chooseHNSNetworkAdapterName(os.Getenv("CALICO_HNS_ADAPTER_NAME"), mgmtIP, logger)
		reqStr, err := networkCreateRequest(networkName, subNet, subNetV6, mgmtIP, mgmtIPv6, adapterName)
		if err != nil {
			logger.Errorf("Error in converting to json format")
			return nil, err
		}

		// One-shot pre-create strip: the simpler approach. PS-side
		// Strip in node-service.ps1 already ran on calico-node startup.
		// We re-strip now in case SLAAC re-added the GUA in the gap,
		// then create. If HNS still picks the wrong v6, the next startup
		// reconciliation detects the mismatch and tries again with
		// another fresh strip.
		//
		// This is INTENTIONALLY simpler than the previous
		// disable-RouterDiscovery + retry-loop approach which caused
		// HCN failures and CIM provider issues during HNS create.
		// Trading complete first-attempt success for system stability.
		if mgmtIPv6 != "" {
			if stripErr := api.StripNonDesiredHostIPv6(mgmtIPv6, logger); stripErr != nil {
				logger.WithError(stripErr).Warn("StripNonDesiredHostIPv6 failed; HNS may pin the wrong ManagementIPv6")
			}
		}

		logger.Infof("Attempting to create HNS network, request: %v", reqStr)
		hnsNetwork, err = createNetworkWithRetries(networkName, reqStr, intent.caller, func(existing *HNSNetworkInfo) bool {
			if existing.Type != "L2Bridge" {
				return false
			}
			r, err := replacementReason(existing, subNet, subNetV6, mgmtIP, mgmtIPv6, networkIntent{caller: intent.caller, startup: true})
			return err == nil && r == ""
		}, logger, api)
		if err != nil {
			logger.Errorf("unable to create network [%v] after retries, error: %v", networkName, err)
			if previous == nil {
				return nil, err
			}
			// Never leave the node without a Calico network: put back the
			// network this invocation removed before reporting the failure.
			restored, restoreErr := restoreNetwork(previous, adapterName, intent.caller, logger, api)
			if restoreErr != nil {
				return nil, fmt.Errorf("replace HNS network %s: %w; restoring the previous network also failed: %v", networkName, err, restoreErr)
			}
			if finishErr := finishNetworkTransition(restored, logger, api); finishErr != nil {
				return restored, fmt.Errorf("replace HNS network %s: %w; restored the previous network but %v", networkName, err, finishErr)
			}
			return restored, fmt.Errorf("replace HNS network %s: %w; restored the previous network %s", networkName, err, restored.Id)
		}
		logger.Infof("Created HNS network [%v] as %+v", networkName, hnsNetwork)
	}

	// Also finish an interrupted transition when the replacement network
	// already exists. A failed restoration must not report a successful ADD,
	// but the caller still gets the network so it can finish making it
	// usable (host endpoint, forwarding) before reporting the failure.
	if err := finishNetworkTransition(hnsNetwork, logger, api); err != nil {
		return hnsNetwork, err
	}
	return hnsNetwork, nil
}

func networkCreateRequest(networkName string, subNet, subNetV6 *net.IPNet, mgmtIP, mgmtIPv6, adapterName string) (string, error) {
	subnets := []interface{}{
		map[string]interface{}{
			"AddressPrefix":  subNet.String(),
			"GatewayAddress": getNthIP(subNet, 1).String(),
		},
	}
	if subNetV6 != nil {
		subnets = append(subnets, map[string]interface{}{
			"AddressPrefix":  subNetV6.String(),
			"GatewayAddress": getNthIP(subNetV6, 1).String(),
		})
	}
	req := map[string]interface{}{
		"Name":    networkName,
		"Type":    "L2Bridge",
		"Subnets": subnets,
	}
	if subNetV6 != nil {
		req["IPv6"] = true
	}
	// Force-pin ManagementIP / ManagementIPv6 so HNS doesn't pick the
	// wrong address from the NIC. Without these, HNS auto-selects the
	// first IPv6 (typically the SLAAC-derived GUA), and VFP drops NS
	// for any other host IPv6 — including the ULA we use for stable
	// BGP. The hcsshim Go struct (v0.11.x, v0.14.x) doesn't declare
	// ManagementIPv6, but the underlying HNS REST API accepts it as
	// an input field (and reports it back on GET).
	if mgmtIP != "" {
		req["ManagementIP"] = mgmtIP
	}
	if mgmtIPv6 != "" {
		req["ManagementIPv6"] = mgmtIPv6
	}
	// Pin NetworkAdapterName when CALICO_HNS_ADAPTER_NAME is set in
	// the env. Without it, HNS searches its NIC list for one that
	// has the requested ManagementIP AND has the vms_pp (Hyper-V
	// Extensible Virtual Switch) binding ENABLED — and on a fresh
	// node where the placeholder External L2Bridge was just deleted
	// (10s sleep above isn't always enough), Windows has already
	// disabled vms_pp on the management NIC, so the search fails
	// with HCN_E_ADAPTER_NOT_FOUND (0x803b0006). Specifying
	// NetworkAdapterName makes HNS use the named adapter directly
	// without doing the binding-aware search.
	// node-service.ps1 derives this from IP_AUTODETECTION_METHOD's
	// cidr= prefix and exports it before invoking calico-node.exe.
	if adapterName != "" {
		req["NetworkAdapterName"] = adapterName
	}
	reqStr, err := json.Marshal(req)
	return string(reqStr), err
}

// createNetworkWithRetries creates the network, removing partial objects a
// failed attempt left behind. acceptConcurrent decides whether a network that
// another Calico process created meanwhile can be used as is.
func createNetworkWithRetries(networkName, request, caller string, acceptConcurrent func(*HNSNetworkInfo) bool, logger *logrus.Entry, api HNSNetworkAPI) (*HNSNetworkInfo, error) {
	var network *HNSNetworkInfo
	var createErr error
	for attempt := 0; attempt < 10; attempt++ {
		if attempt > 0 {
			// Another CNI ADD or node startup may have completed the
			// shared network while we were creating it. Never delete a
			// compatible winner: it may already carry live endpoints.
			// The legacy HNS API includes the HRESULT in its error
			// text. Only ALREADY_EXISTS establishes a competing owner;
			// adapter failures can leave an incomplete object instead.
			if strings.Contains(strings.ToLower(createErr.Error()), "0x803b0010") {
				existing, lookupErr := api.GetByName(networkName)
				if lookupErr != nil {
					return nil, fmt.Errorf("inspect concurrent HNS network: %w", lookupErr)
				}
				if existing == nil || !acceptConcurrent(existing) {
					return nil, fmt.Errorf("concurrent HNS network does not match requested configuration; refusing to delete it: %w", createErr)
				}
				logger.Infof("Reusing concurrently created HNS network [%+v]", existing)
				return existing, nil
			}
			// HNS can return an error after creating a partial network
			// object. Clean before each retry so the next create is not
			// blocked by HCN_E_NETWORK_ALREADY_EXISTS.
			reason := fmt.Sprintf("%s: remove the partial network left by failed create attempt %d (%v)", caller, attempt, createErr)
			if err := cleanupBlockingHNSNetworks(networkName, nil, true, reason, logger, api); err != nil {
				return nil, err
			}
			time.Sleep(preCreateNetworkSleep)
		}
		network, createErr = api.Create(request)
		if createErr == nil {
			return network, nil
		}
		delay := createNetworkRetrySleep(attempt + 1)
		logger.WithError(createErr).Warnf("HNS network creation attempt %d/10 failed, retrying in %v", attempt+1, delay)
		time.Sleep(delay)
	}
	return nil, createErr
}

// restoreNetwork recreates a network this invocation deleted, with the
// subnets and management address it had.
func restoreNetwork(previous *HNSNetworkInfo, adapterName, caller string, logger *logrus.Entry, api HNSNetworkAPI) (*HNSNetworkInfo, error) {
	var subNet, subNetV6 *net.IPNet
	for _, s := range previous.Subnets {
		_, subnet, err := net.ParseCIDR(s.AddressPrefix)
		if err != nil {
			return nil, fmt.Errorf("previous subnet %q: %w", s.AddressPrefix, err)
		}
		if subnet.IP.To4() != nil && subNet == nil {
			subNet = subnet
		} else if subnet.IP.To4() == nil && subNetV6 == nil {
			subNetV6 = subnet
		}
	}
	if subNet == nil {
		return nil, fmt.Errorf("previous network %s had no IPv4 subnet", previous.Name)
	}
	request, err := networkCreateRequest(previous.Name, subNet, subNetV6, previous.ManagementIP, previous.ManagementIPv6, adapterName)
	if err != nil {
		return nil, err
	}
	logger.Warnf("Restoring previous HNS network %s, request: %s", previous.Name, request)
	return createNetworkWithRetries(previous.Name, request, caller+" restoring the previous network", func(existing *HNSNetworkInfo) bool {
		return existing.Type == "L2Bridge" && !networkSubnetsNeedRecreate(existing, subNet, subNetV6)
	}, logger, api)
}

func finishNetworkTransition(network *HNSNetworkInfo, logger *logrus.Entry, api HNSNetworkAPI) error {
	if err := api.CompleteManagementRouteTransition(logger); err != nil {
		return fmt.Errorf("restore management routes after HNS replacement: %w", err)
	}
	// HNS resets WeakHost / Forwarding to Disabled on every L2Bridge
	// (re)create. Reconcile here so the host accepts cross-node pod
	// traffic that lands on vEthernet (Ethernet) destined for a pod
	// reachable via vEthernet (Calico_ep). Run on the no-create path
	// too, because callers that found an existing network may still
	// have raced an HNS-internal reset between create and Get.
	// Failures are non-fatal: log and proceed.
	if whErr := api.EnsureWeakHost(logger); whErr != nil {
		logger.WithError(whErr).Warn("EnsureWeakHost failed; cross-node Linux->Win pod traffic may be dropped until a successor invocation reconciles")
	}
	if err := api.CompleteBGPSessionTransition(logger, network); err != nil {
		return fmt.Errorf("resume BGP sessions after HNS replacement: %w", err)
	}
	return nil
}

// cleanupBlockingHNSNetworks removes what prevents creating networkName.
// expected is the network this invocation evaluated and decided to replace;
// nil means networkName was absent. removePartial removes whatever network of
// that name a failed create attempt of this invocation left behind.
func cleanupBlockingHNSNetworks(networkName string, expected *HNSNetworkInfo, removePartial bool, reason string, logger *logrus.Entry, api HNSNetworkAPI) error {
	// External: only delete if it's the L2Bridge placeholder our own
	// node-service.ps1 created (or a stale leftover of same shape).
	// We must NOT touch unrelated Externals (Overlay, Hyper-V VM
	// switches, etc.) — preserved by the type==L2Bridge guard.
	external, err := api.GetByName("External")
	if err != nil {
		return fmt.Errorf("look up External network before recreate: %w", err)
	}
	if external != nil && external.Type == "L2Bridge" {
		logger.Infof("Removing L2Bridge network %q to free the physical adapter", "External")
		if err := deleteHNSNetworkAudited(api, external, reason+"; remove the External placeholder L2Bridge holding the adapter", logger); err != nil {
			return fmt.Errorf("delete External network before recreate: %w", err)
		}
	}
	n, err := api.GetByName(networkName)
	if err != nil {
		return fmt.Errorf("look up %s network before recreate: %w", networkName, err)
	}
	if n == nil {
		return nil
	}
	if !removePartial {
		if expected == nil {
			return fmt.Errorf("HNS network %s appeared while it was being created; refusing to delete it", networkName)
		}
		if expected.Id != "" && !strings.EqualFold(n.Id, expected.Id) {
			return fmt.Errorf("HNS network %s changed identity from %s to %s; refusing to delete it", networkName, expected.Id, n.Id)
		}
	}
	// networkName ("Calico"): we own this name, so delete a stale
	// network of ANY type with this name.
	logger.Infof("Removing existing %q network (Type=%s) before recreate", networkName, n.Type)
	if err := deleteHNSNetworkAudited(api, n, reason, logger); err != nil {
		return fmt.Errorf("delete %s network before recreate: %w", networkName, err)
	}
	return nil
}

// deleteHNSNetworkAudited is the only way Calico's CNI and node startup delete
// an HNS network: every deletion is logged and recorded on the host with the
// deleting process, its code path and its reason.
func deleteHNSNetworkAudited(api HNSNetworkAPI, network *HNSNetworkInfo, reason string, logger *logrus.Entry) error {
	logger.WithFields(logrus.Fields{"network": network.Name, "id": network.Id, "type": network.Type, "reason": reason}).Warn("Deleting HNS network")
	err := api.Delete(network)
	record := winutils.NewHNSNetworkDeletion(network.Name, network.Id, network.Type, reason, err)
	logger.WithFields(logrus.Fields{"process": record.Process, "pid": record.PID, "ppid": record.PPID, "codePath": record.CodePath}).Warn(record.Message())
	if recordErr := recordHNSNetworkDeletion(record); recordErr != nil {
		logger.WithError(recordErr).Error("Failed to record HNS network deletion on the host")
	}
	return err
}

var recordHNSNetworkDeletion = winutils.RecordHNSNetworkDeletion

func chooseHNSNetworkAdapterName(envAdapterName, mgmtIP string, logger *logrus.Entry) string {
	if mgmtIP == "" {
		return envAdapterName
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		logger.WithError(err).Debug("Failed to list host interfaces while validating CALICO_HNS_ADAPTER_NAME")
		return envAdapterName
	}
	if adapterName := hnsAdapterNameForManagementIP(mgmtIP, ifaces); adapterName != "" {
		if envAdapterName != "" && envAdapterName != adapterName {
			logger.Infof("Ignoring CALICO_HNS_ADAPTER_NAME=%q because ManagementIP %s is on %q", envAdapterName, mgmtIP, adapterName)
		}
		return adapterName
	}
	return envAdapterName
}

type interfaceWithAddrs interface {
	interfaceName() string
	interfaceAddrs() ([]net.Addr, error)
}

type netInterfaceAdapter struct {
	net.Interface
}

func (i netInterfaceAdapter) interfaceName() string {
	return i.Name
}

func (i netInterfaceAdapter) interfaceAddrs() ([]net.Addr, error) {
	return i.Addrs()
}

func hnsAdapterNameForManagementIP(mgmtIP string, netIfaces []net.Interface) string {
	ifaces := make([]interfaceWithAddrs, 0, len(netIfaces))
	for _, iface := range netIfaces {
		ifaces = append(ifaces, netInterfaceAdapter{Interface: iface})
	}
	return hnsAdapterNameForManagementIPFromInterfaces(mgmtIP, ifaces)
}

func hnsAdapterNameForManagementIPFromInterfaces(mgmtIP string, ifaces []interfaceWithAddrs) string {
	parsed := net.ParseIP(mgmtIP)
	if parsed == nil {
		return ""
	}
	for _, iface := range ifaces {
		addrs, err := iface.interfaceAddrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			if interfaceAddrContainsIP(addr, parsed) {
				return unwrapVSwitchAdapterName(iface.interfaceName())
			}
		}
	}
	return ""
}

func interfaceAddrContainsIP(addr net.Addr, ip net.IP) bool {
	switch a := addr.(type) {
	case *net.IPNet:
		return a.IP.Equal(ip)
	case *net.IPAddr:
		return a.IP.Equal(ip)
	default:
		host, _, err := net.SplitHostPort(addr.String())
		if err == nil {
			return net.ParseIP(host).Equal(ip)
		}
		addrIP, _, err := net.ParseCIDR(addr.String())
		if err == nil {
			return addrIP.Equal(ip)
		}
		return net.ParseIP(addr.String()).Equal(ip)
	}
}

func unwrapVSwitchAdapterName(name string) string {
	const prefix = "vEthernet ("
	if strings.HasPrefix(name, prefix) && strings.HasSuffix(name, ")") {
		return strings.TrimSuffix(strings.TrimPrefix(name, prefix), ")")
	}
	return name
}

// HNS endpoint lifecycle states (hcsshim EndpointState).
const (
	hnsEndpointAttached        uint16 = 2
	hnsEndpointAttachedSharing uint16 = 3
)

// hnsEndpointIsAttached reports whether an endpoint is attached to a
// compartment. Every other state, including Created, has no vNIC.
func hnsEndpointIsAttached(endpoint *HNSEndpointInfo) bool {
	return endpoint.State == hnsEndpointAttached || endpoint.State == hnsEndpointAttachedSharing
}

// createAndAttachHostEPWithAPI creates (or reuses) the host endpoint on an HNS
// network and makes sure it is attached to the host compartment. An endpoint
// left created but unattached, for example by an interruption between Create
// and HostAttach, is attached; if that fails it is deleted and recreated.
// An existing host endpoint is never replaced while pod endpoints on its
// network are attached to live namespaces: the replacement is refused and
// recorded, which keeps calico-node-windows unready and posts a Warning Event
// on the Node, until an attached host endpoint clears the record.
func createAndAttachHostEPWithAPI(epName string, hnsNetwork *HNSNetworkInfo, subNet *net.IPNet, logger *logrus.Entry, api HNSEndpointAPI) (*HNSEndpointInfo, error) {
	ep, err := ensureHostEP(epName, hnsNetwork, subNet, logger, api)
	if err != nil {
		var refused *HostEndpointReplacementRefusedError
		if errors.As(err, &refused) {
			logger.WithError(err).Error("Host endpoint replacement refused; calico-node-windows stays unready until the node is drained and recovered")
			record := winutils.NewHostEndpointRefusal(refused.Endpoint, refused.ID, refused.Network, refused.Reason, refused.LiveEndpoints)
			if recordErr := winutils.RecordHostEndpointRefusal(record); recordErr != nil {
				logger.WithError(recordErr).Error("Unable to record the host endpoint refusal")
			}
		}
		return nil, err
	}
	if clearErr := winutils.ClearHostEndpointRefusal(); clearErr != nil {
		logger.WithError(clearErr).Warn("Unable to clear the host endpoint refusal record")
	}
	return ep, nil
}

// livePodEndpoints names the endpoints on networkID, other than the host
// endpoint, that are attached to an HCN namespace that still exists. Endpoints
// whose namespace is gone (sandboxes that did not survive a reboot or teardown)
// carry no traffic.
func livePodEndpoints(networkID, hostEndpointID string, api HNSEndpointAPI) ([]string, error) {
	endpoints, err := api.LocalEndpoints(networkID)
	if err != nil {
		return nil, fmt.Errorf("list endpoints on network %s: %w", networkID, err)
	}
	var live []string
	for _, ep := range endpoints {
		if strings.EqualFold(ep.Id, hostEndpointID) || isUnattachedNamespaceID(ep.NamespaceID) {
			continue
		}
		exists, err := api.NamespaceExists(ep.NamespaceID)
		if err != nil {
			return nil, fmt.Errorf("look up namespace %s of endpoint %s: %w", ep.NamespaceID, ep.Name, err)
		}
		if exists {
			live = append(live, ep.Name)
		}
	}
	return live, nil
}

// deleteHostEPIfNoLivePods deletes the host endpoint only when no pod endpoint
// on its network is attached to a live namespace. Replacing it under running
// pods leaves them without a host path until their sandboxes are recreated.
func deleteHostEPIfNoLivePods(hostEP *HNSEndpointInfo, reason string, api HNSEndpointAPI) error {
	live, err := livePodEndpoints(hostEP.VirtualNetwork, hostEP.Id, api)
	if err != nil {
		return fmt.Errorf("refusing to replace host endpoint %s without knowing its pods: %w", hostEP.Name, err)
	}
	if len(live) > 0 {
		return &HostEndpointReplacementRefusedError{Endpoint: hostEP.Name, ID: hostEP.Id, Network: hostEP.VirtualNetwork, Reason: reason, LiveEndpoints: live}
	}
	return api.Delete(hostEP)
}

func ensureHostEP(epName string, hnsNetwork *HNSNetworkInfo, subNet *net.IPNet, logger *logrus.Entry, api HNSEndpointAPI) (*HNSEndpointInfo, error) {
	var err error
	endpointAddress := getNthIP(subNet, 2)

	hnsEndpoint, _ := api.GetByName(epName)
	if hnsEndpoint != nil {
		if !hnsEndpoint.IPAddress.Equal(endpointAddress) {
			reason := fmt.Sprintf("its address %s is not the network's host address %s", hnsEndpoint.IPAddress, endpointAddress)
			if err = deleteHostEPIfNoLivePods(hnsEndpoint, reason, api); err != nil {
				logger.Errorf("Unable to delete existing bridge endpoint [%v], error: %v", epName, err)
				return nil, err
			}
			logger.Infof("Deleted stale bridge endpoint [%v]", epName)
			hnsEndpoint = nil
		} else if strings.ToUpper(hnsEndpoint.VirtualNetwork) == strings.ToUpper(hnsNetwork.Id) {
			if hnsEndpointIsAttached(hnsEndpoint) {
				return hnsEndpoint, nil
			}
			logger.Infof("Bridge endpoint [%v] exists in state %d without a host attachment; attaching it", epName, hnsEndpoint.State)
			if err = api.HostAttach(hnsEndpoint, 1); err == nil {
				logger.Infof("Attached bridge endpoint [%v] to host", epName)
				return hnsEndpoint, nil
			}
			logger.Warnf("Unable to hot attach existing bridge endpoint [%v], recreating it: %v", epName, err)
			if err = deleteHostEPIfNoLivePods(hnsEndpoint, fmt.Sprintf("attaching it to the host failed: %v", err), api); err != nil {
				logger.Errorf("Unable to delete unattached bridge endpoint [%v], error: %v", epName, err)
				return nil, err
			}
			hnsEndpoint = nil
		} else {
			logger.Errorf("HnsEndpoint virtual network %s not matching ID %s",
				hnsEndpoint.VirtualNetwork, hnsNetwork.Id)
		}
	}

	if hnsEndpoint == nil {
		epReq := map[string]interface{}{
			"Name":           epName,
			"IPAddress":      endpointAddress.String(),
			"VirtualNetwork": hnsNetwork.Id,
		}

		for _, subnet := range hnsNetwork.Subnets {
			_, sn, err := net.ParseCIDR(subnet.AddressPrefix)
			if err == nil && sn.IP.To4() == nil {
				epReq["IPv6Address"] = getNthIP(sn, 2).String()
				logger.Infof("Setting host endpoint IPv6 address to %s", epReq["IPv6Address"])
				break
			}
		}

		epJSON, _ := json.Marshal(epReq)
		logger.Infof("Attempting to create bridge endpoint [%s]", string(epJSON))
		var created *HNSEndpointInfo
		created, err = api.Create(string(epJSON))
		if err != nil {
			logger.Errorf("Unable to create bridge endpoint [%v], error: %v", epName, err)
			return nil, err
		}
		hnsEndpoint = created
		logger.Infof("Created bridge endpoint [%v] as %+v", epName, hnsEndpoint)
	}

	if err = api.HostAttach(hnsEndpoint, 1); err != nil {
		logger.Errorf("Unable to hot attach bridge endpoint [%v] to host compartment, error: %v", epName, err)
		return nil, err
	}
	logger.Infof("Attached bridge endpoint [%v] to host", epName)
	return hnsEndpoint, nil
}

// filterIPAMPools filters out IPv6 pools (which HNS rejects in OutBoundNAT)
// and determines whether NAT outgoing should be enabled based on which pool
// contains the pod's IP.
func filterIPAMPools(pools []apiv3.IPPool, podIP net.IP) (cidrs []*net.IPNet, natOutgoing bool) {
	natOutgoing = true
	for _, pool := range pools {
		_, cidr, err := net.ParseCIDR(pool.Spec.CIDR)
		if err != nil {
			continue
		}
		// Skip IPv6 CIDRs: HNS on Windows rejects OutBoundNAT policies
		// containing IPv6 CIDRs.
		if cidr.IP.To4() == nil {
			continue
		}
		cidrs = append(cidrs, cidr)
		if cidr.Contains(podIP) {
			natOutgoing = pool.Spec.NATOutgoing
		}
	}
	return cidrs, natOutgoing
}

// CreateNetworkName builds the network name from the given prefix and subnet.
func CreateNetworkName(netName string, subnet *net.IPNet) string {
	str := subnet.IP.String()
	network := strings.Replace(str, ".", "-", -1)
	name := netName + "-" + network
	return name
}

// mustParseCIDR is a test helper that parses a CIDR or panics.
func mustParseCIDR(s string) *net.IPNet {
	_, n, err := net.ParseCIDR(s)
	if err != nil {
		panic(fmt.Sprintf("mustParseCIDR(%q): %v", s, err))
	}
	return n
}

// subnetsAreIPAMBlocks reports whether each subnet is exactly one IPAM block
// of a listed IPPool: the prefix length an AutoAssign result carries for an
// address from this node's affine block.
func subnetsAreIPAMBlocks(pools []apiv3.IPPool, subnets ...*net.IPNet) bool {
	for _, subnet := range subnets {
		if subnet == nil {
			continue
		}
		ones, bits := subnet.Mask.Size()
		if ones == bits || !subnet.IP.Equal(subnet.IP.Mask(subnet.Mask)) {
			return false
		}
		found := false
		for _, pool := range pools {
			_, cidr, err := net.ParseCIDR(pool.Spec.CIDR)
			if err != nil || !cidr.Contains(subnet.IP) || (cidr.IP.To4() == nil) != (subnet.IP.To4() == nil) {
				continue
			}
			blockSize := pool.Spec.BlockSize
			if blockSize == 0 {
				blockSize = 26
				if bits == 128 {
					blockSize = 122
				}
			}
			if blockSize == ones {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}
