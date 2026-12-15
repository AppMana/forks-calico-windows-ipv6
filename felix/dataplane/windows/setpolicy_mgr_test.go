// Copyright (c) 2026 Tigera, Inc. All rights reserved.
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

package windataplane

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strings"
	"testing"

	dpsets "github.com/projectcalico/calico/felix/dataplane/ipsets"
	"github.com/projectcalico/calico/felix/dataplane/windows/hcn"
	"github.com/projectcalico/calico/felix/dataplane/windows/hns"
	"github.com/projectcalico/calico/felix/dataplane/windows/ipsets"
	"github.com/projectcalico/calico/felix/dataplane/windows/policysets"
	"github.com/projectcalico/calico/felix/proto"
)

type recordingHCN struct {
	supportedErr error
	networks     []hcn.HostComputeNetwork
	events       *[]string
	modifyErr    error
}

func (r *recordingHCN) SetPolicySupported() error {
	return r.supportedErr
}

func (r *recordingHCN) ListNetworks() ([]hcn.HostComputeNetwork, error) {
	return r.networks, nil
}

func (r *recordingHCN) ModifyNetworkSettings(network *hcn.HostComputeNetwork, req *hcn.ModifyNetworkSettingRequest) error {
	var polReq hcn.PolicyNetworkRequest
	if err := json.Unmarshal(req.Settings, &polReq); err != nil {
		return err
	}
	if r.events != nil {
		var ids []string
		for _, p := range polReq.Policies {
			var s hcn.SetPolicySetting
			if json.Unmarshal(p.Settings, &s) == nil {
				ids = append(ids, s.Id+"="+s.Values)
			}
		}
		*r.events = append(*r.events, "hcn:"+string(req.RequestType)+":"+strings.Join(ids, ";"))
	}
	if r.modifyErr != nil {
		return r.modifyErr
	}
	targetIdx := -1
	for i := range r.networks {
		if r.networks[i].Id == network.Id || r.networks[i].Name == network.Name {
			targetIdx = i
			break
		}
	}
	if targetIdx < 0 {
		return fmt.Errorf("network %s not found", network.Name)
	}
	netObj := &r.networks[targetIdx]
	findSetIndex := func(id string) int {
		for i, existing := range netObj.Policies {
			if existing.Type != hcn.SetPolicy {
				continue
			}
			var s hcn.SetPolicySetting
			if json.Unmarshal(existing.Settings, &s) == nil && s.Id == id {
				return i
			}
		}
		return -1
	}
	for _, p := range polReq.Policies {
		var s hcn.SetPolicySetting
		if err := json.Unmarshal(p.Settings, &s); err != nil {
			return err
		}
		idx := findSetIndex(s.Id)
		switch req.RequestType {
		case hcn.RequestTypeAdd:
			if idx >= 0 {
				return fmt.Errorf("SetPolicy %s already exists", s.Id)
			}
			netObj.Policies = append(netObj.Policies, p)
		case hcn.RequestTypeUpdate:
			if idx < 0 {
				return fmt.Errorf("SetPolicy %s missing on update", s.Id)
			}
			netObj.Policies[idx] = p
		case hcn.RequestTypeRemove:
			if idx < 0 {
				return fmt.Errorf("SetPolicy %s missing on remove", s.Id)
			}
			netObj.Policies = append(netObj.Policies[:idx], netObj.Policies[idx+1:]...)
		default:
			return fmt.Errorf("unexpected RequestType %s", req.RequestType)
		}
	}
	network.Policies = netObj.Policies
	return nil
}

type recordingHNS struct {
	features  hns.HNSSupportedFeatures
	endpoints []hns.HNSEndpoint
	events    *[]string
	applyCnt  map[string]int
	applyErr  error
}

func (r *recordingHNS) GetHNSSupportedFeatures() hns.HNSSupportedFeatures {
	return r.features
}

func (r *recordingHNS) HNSListEndpointRequest() ([]hns.HNSEndpoint, error) {
	return r.endpoints, nil
}

func (r *recordingHNS) ApplyACLPolicy(epID string, rules ...*hns.ACLPolicy) error {
	if r.events != nil {
		*r.events = append(*r.events, "hns:ApplyACLPolicy:"+epID)
	}
	if r.applyErr != nil {
		return r.applyErr
	}
	if r.applyCnt == nil {
		r.applyCnt = map[string]int{}
	}
	r.applyCnt[epID]++
	return nil
}

func activeSetPoliciesOnNetwork(t *testing.T, net hcn.HostComputeNetwork) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, p := range net.Policies {
		if p.Type != hcn.SetPolicy {
			continue
		}
		var s hcn.SetPolicySetting
		if err := json.Unmarshal(p.Settings, &s); err != nil {
			t.Fatalf("unmarshal SetPolicy: %v", err)
		}
		out[s.Id] = s.Values
	}
	return out
}

func TestEndpointManager_SetPolicyFlowPreservingLifecycle(t *testing.T) {
	var events []string

	staleRaw, _ := json.Marshal(hcn.SetPolicySetting{
		Id: "cali4-stale0000000000000", Name: "cali4-stale0000000000000",
		Type: hcn.SetPolicyTypeIpSet, Values: "198.51.100.9",
	})
	otherSetRaw, _ := json.Marshal(hcn.SetPolicySetting{
		Id: "external-set", Name: "external-set",
		Type: hcn.SetPolicyTypeIpSet, Values: "203.0.113.5",
	})

	hcnMock := &recordingHCN{
		events: &events,
		networks: []hcn.HostComputeNetwork{
			{
				Id:   "net-calico",
				Name: "Calico",
				Type: "L2Bridge",
				Policies: []hcn.NetworkPolicy{
					{Type: "NetAdapterName", Settings: json.RawMessage(`{"NetworkAdapterName":"Ethernet"}`)},
					{Type: hcn.SetPolicy, Settings: staleRaw},
					{Type: hcn.SetPolicy, Settings: otherSetRaw},
				},
			},
		},
	}

	hnsMock := &recordingHNS{
		events: &events,
		endpoints: []hns.HNSEndpoint{
			{
				Id:                 "ep-win-1",
				IPAddress:          net.ParseIP("10.244.10.20"),
				IPv6Address:        net.ParseIP("2001:db8:244::14"),
				VirtualNetworkName: "Calico",
				State:              hns.Attached,
			},
		},
	}
	hnsMock.features.Acl.AclRuleId = true
	hnsMock.features.Acl.AclNoHostRulePriority = true

	ipSetsV4 := ipsets.NewIPSets(ipsets.NewIPVersionConfig(ipsets.IPFamilyV4))
	ipSetsV6 := ipsets.NewIPSets(ipsets.NewIPVersionConfig(ipsets.IPFamilyV6))
	ps := policysets.NewPolicySets(hnsMock, []policysets.IPSetCache{ipSetsV4, ipSetsV6}, mockReader(""))

	v4Mgr := dpsets.NewIPSetsManager("ipv4", ipSetsV4, 1<<20)
	v6Mgr := dpsets.NewIPSetsManager("ipv6", ipSetsV6, 1<<20)
	polMgr := newPolicyManager(ps)
	epMgr := newEndpointManagerWithHCN(hnsMock, hcnMock, ps)
	ipSetsV4.SetCallback(epMgr.OnIPSetsUpdate)
	ipSetsV6.SetCallback(epMgr.OnIPSetsUpdate)

	deliver := func(msgs ...any) error {
		for _, msg := range msgs {
			v4Mgr.OnUpdate(msg)
			v6Mgr.OnUpdate(msg)
			polMgr.OnUpdate(msg)
			epMgr.OnUpdate(msg)
		}
		if err := v4Mgr.CompleteDeferredWork(); err != nil {
			return err
		}
		if err := v6Mgr.CompleteDeferredWork(); err != nil {
			return err
		}
		if err := polMgr.CompleteDeferredWork(); err != nil {
			return err
		}
		return epMgr.CompleteDeferredWork()
	}

	polID := &proto.PolicyID{Name: "jaeger-egress", Kind: "GlobalNetworkPolicy"}
	wepID := &proto.WorkloadEndpointID{OrchestratorId: "k8s", WorkloadId: "app/unity-1", EndpointId: "eth0"}

	// 1. Initial sync: IPSet + Policy + WorkloadEndpoint.
	err := deliver(
		&proto.IPSetUpdate{
			Id:      "s:jaeger",
			Type:    proto.IPSetUpdate_NET,
			Members: []string{"10.244.5.10/32", "2001:db8:244::5a/128"},
		},
		&proto.ActivePolicyUpdate{
			Id: polID,
			Policy: &proto.Policy{
				OutboundRules: []*proto.Rule{
					{
						Action:      "Deny",
						RuleId:      "r1",
						Protocol:    &proto.Protocol{NumberOrName: &proto.Protocol_Name{Name: "tcp"}},
						DstIpSetIds: []string{"s:jaeger"},
						DstPorts:    []*proto.PortRange{{First: 16686, Last: 16686}},
					},
				},
			},
		},
		&proto.WorkloadEndpointUpdate{
			Id: wepID,
			Endpoint: &proto.WorkloadEndpoint{
				Name:     "eth0",
				Ipv4Nets: []string{"10.244.10.20/32"},
				Ipv6Nets: []string{"2001:db8:244::14/128"},
				Tiers: []*proto.TierInfo{
					{Name: "default", EgressPolicies: []*proto.PolicyID{polID}},
				},
			},
		},
	)
	if err != nil {
		t.Fatalf("initial sync failed: %v", err)
	}

	// Verify Add happened BEFORE ApplyACLPolicy, and stale Remove happened AFTER ApplyACLPolicy.
	addIdx, aclIdx, remIdx := -1, -1, -1
	for i, ev := range events {
		if strings.HasPrefix(ev, "hcn:Add:") && addIdx == -1 {
			addIdx = i
		}
		if ev == "hns:ApplyACLPolicy:ep-win-1" && aclIdx == -1 {
			aclIdx = i
		}
		if strings.HasPrefix(ev, "hcn:Remove:") && remIdx == -1 {
			remIdx = i
		}
	}
	if addIdx == -1 || aclIdx == -1 || remIdx == -1 || !(addIdx < aclIdx && aclIdx < remIdx) {
		t.Fatalf("expected Add < ApplyACLPolicy < Remove ordering, got events: %v", events)
	}
	if hnsMock.applyCnt["ep-win-1"] != 1 {
		t.Fatalf("ApplyACLPolicy count = %d, want 1", hnsMock.applyCnt["ep-win-1"])
	}

	netSets := activeSetPoliciesOnNetwork(t, hcnMock.networks[0])
	if _, hasStale := netSets["cali4-stale0000000000000"]; hasStale {
		t.Fatalf("stale Calico SetPolicy was not removed: %v", netSets)
	}
	if netSets["external-set"] != "203.0.113.5" {
		t.Fatalf("non-Calico SetPolicy was disturbed: %v", netSets)
	}

	// 2. Peer pod churn even while host IPv6 SLAAC/vSwitch addresses fluctuate:
	// Endpoint ApplyACLPolicy MUST NOT be called again!
	hostV6 := []string{"2001:db8:244::1/128"}
	epMgr.getIPv6Addrs = func() []string { return hostV6 }
	hostV6 = []string{"2001:db8:244::1/128", "2001:db8:244::2/128"}
	events = nil
	if err := deliver(&proto.IPSetDeltaUpdate{
		Id:             "s:jaeger",
		AddedMembers:   []string{"10.244.5.11/32", "10.244.5.12/32"},
		RemovedMembers: []string{"10.244.5.10/32"},
	}); err != nil {
		t.Fatalf("delta churn 1 failed: %v", err)
	}
	if err := deliver(&proto.IPSetUpdate{
		Id:      "s:jaeger",
		Type:    proto.IPSetUpdate_NET,
		Members: nil,
	}); err != nil {
		t.Fatalf("scale-to-zero churn failed: %v", err)
	}
	if err := deliver(&proto.IPSetDeltaUpdate{
		Id:           "s:jaeger",
		AddedMembers: []string{"10.244.5.99/32"},
	}); err != nil {
		t.Fatalf("scale-from-zero churn failed: %v", err)
	}
	if hnsMock.applyCnt["ep-win-1"] != 1 {
		t.Fatalf("ApplyACLPolicy count rose to %d during peer IPSet churn (events=%v); want 1", hnsMock.applyCnt["ep-win-1"], events)
	}

	// 3. Policy removal with transient ApplyACLPolicy failure:
	// SetPolicy MUST NOT be deleted from HCN while ep-win-1 still holds old ACLs!
	events = nil
	hnsMock.applyErr = errors.New("simulated HNS busy")
	err = deliver(
		&proto.WorkloadEndpointUpdate{
			Id: wepID,
			Endpoint: &proto.WorkloadEndpoint{
				Name:     "eth0",
				Ipv4Nets: []string{"10.244.10.20/32"},
				Ipv6Nets: []string{"2001:db8:244::14/128"},
				Tiers:    []*proto.TierInfo{{Name: "default"}},
			},
		},
		&proto.ActivePolicyRemove{Id: polID},
	)
	if err == nil {
		t.Fatal("expected error when ApplyACLPolicy fails")
	}
	netSets = activeSetPoliciesOnNetwork(t, hcnMock.networks[0])
	if len(netSets) != 3 { // external-set + cali4 + cali6 still retained!
		t.Fatalf("SetPolicies removed while endpoint still referenced them: %v", netSets)
	}

	// Retry succeeds -> endpoint ACLs updated first, then unreferenced Calico SetPolicies removed!
	events = nil
	hnsMock.applyErr = nil
	if err := epMgr.CompleteDeferredWork(); err != nil {
		t.Fatalf("retry CompleteDeferredWork failed: %v", err)
	}
	netSets = activeSetPoliciesOnNetwork(t, hcnMock.networks[0])
	if len(netSets) != 1 || netSets["external-set"] != "203.0.113.5" {
		t.Fatalf("expected only external-set remaining after endpoint unreferenced Calico sets, got: %v (events=%v)", netSets, events)
	}
}

func TestEndpointManager_InPlaceActivePolicyUpdateRefreshesEndpoint(t *testing.T) {
	hcnMock := &recordingHCN{
		supportedErr: errors.New("disabled"),
	}
	hnsMock := &recordingHNS{
		endpoints: []hns.HNSEndpoint{
			{
				Id:                 "ep-win-upd",
				IPAddress:          net.ParseIP("10.244.10.30"),
				VirtualNetworkName: "Calico",
				State:              hns.Attached,
			},
		},
	}
	hnsMock.features.Acl.AclRuleId = true
	hnsMock.features.Acl.AclNoHostRulePriority = true

	ipSetsV4 := ipsets.NewIPSets(ipsets.NewIPVersionConfig(ipsets.IPFamilyV4))
	ps := policysets.NewPolicySets(hnsMock, []policysets.IPSetCache{ipSetsV4}, mockReader(""))
	polMgr := newPolicyManager(ps)
	epMgr := newEndpointManagerWithHCN(hnsMock, hcnMock, ps)

	polID := &proto.PolicyID{Name: "web-allow", Namespace: "app", Kind: "NetworkPolicy"}
	wepID := &proto.WorkloadEndpointID{OrchestratorId: "k8s", WorkloadId: "app/web-1", EndpointId: "eth0"}

	polMgr.OnUpdate(&proto.ActivePolicyUpdate{
		Id: polID,
		Policy: &proto.Policy{
			OutboundRules: []*proto.Rule{{Action: "Allow", DstNet: []string{"10.0.0.1/32"}, RuleId: "r1"}},
		},
	})
	epMgr.OnUpdate(&proto.WorkloadEndpointUpdate{
		Id: wepID,
		Endpoint: &proto.WorkloadEndpoint{
			Name:     "eth0",
			Ipv4Nets: []string{"10.244.10.30/32"},
			Tiers:    []*proto.TierInfo{{Name: "default", EgressPolicies: []*proto.PolicyID{polID}}},
		},
	})
	if err := epMgr.CompleteDeferredWork(); err != nil {
		t.Fatalf("initial CompleteDeferredWork: %v", err)
	}
	if hnsMock.applyCnt["ep-win-upd"] != 1 {
		t.Fatalf("initial ApplyACLPolicy count = %d, want 1", hnsMock.applyCnt["ep-win-upd"])
	}

	// Update the existing policy's CIDR in-place without a WorkloadEndpointUpdate.
	upd := &proto.ActivePolicyUpdate{
		Id: polID,
		Policy: &proto.Policy{
			OutboundRules: []*proto.Rule{{Action: "Allow", DstNet: []string{"10.0.0.2/32"}, RuleId: "r1"}},
		},
	}
	polMgr.OnUpdate(upd)
	epMgr.OnUpdate(upd)
	if err := epMgr.CompleteDeferredWork(); err != nil {
		t.Fatalf("update CompleteDeferredWork: %v", err)
	}
	if hnsMock.applyCnt["ep-win-upd"] != 2 {
		t.Fatalf("ApplyACLPolicy count after in-place ActivePolicyUpdate = %d, want 2", hnsMock.applyCnt["ep-win-upd"])
	}
}
