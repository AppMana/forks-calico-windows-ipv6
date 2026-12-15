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

package policysets

import (
	"reflect"
	"regexp"
	"testing"

	"github.com/projectcalico/calico/felix/dataplane/windows/hns"
	"github.com/projectcalico/calico/felix/proto"
)

type trackedIPSetCache struct {
	family uint8
	sets   map[string][]string
}

func (c *trackedIPSetCache) HasIPSet(id string) bool {
	_, ok := c.sets[id]
	return ok
}

func (c *trackedIPSetCache) GetIPSetMembers(id string) []string {
	m := c.sets[id]
	if len(m) == 0 {
		return nil
	}
	return m
}

var validSetIDPattern = regexp.MustCompile(`^cali[46]-[a-z0-9]{1,25}$`)

func TestSetPolicies_EgressSelectorChurnKeepsACLsIdentical(t *testing.T) {
	h := mockHNS{}
	h.SupportedFeatures.Acl.AclRuleId = true
	h.SupportedFeatures.Acl.AclNoHostRulePriority = true

	v4 := &trackedIPSetCache{family: 4, sets: map[string][]string{
		"s:peers": {"10.244.1.5/32", "10.244.2.0/24"},
	}}
	v6 := &trackedIPSetCache{family: 6, sets: map[string][]string{
		"s:peers": {"fd00:10:244::5/128"},
	}}

	ps := NewPolicySets(&h, []IPSetCache{v4, v6}, mockReader(""))
	ps.EnableSetPolicies(true)

	ps.AddOrReplacePolicySet("policy-gnp/churn-egress", &proto.Policy{
		OutboundRules: []*proto.Rule{
			{
				Action:      "Deny",
				RuleId:      "r1",
				Protocol:    &proto.Protocol{NumberOrName: &proto.Protocol_Name{Name: "tcp"}},
				DstIpSetIds: []string{"s:peers"},
				DstPorts:    []*proto.PortRange{{First: 16686, Last: 16686}},
			},
		},
	})

	initialRules := ps.GetPolicySetRules([]string{"policy-gnp/churn-egress"}, false, true)
	// Expect IPv4 rule + IPv6 rule + end-of-tier rule = 3 rules.
	if len(initialRules) != 3 {
		t.Fatalf("got %d rules, want 3: %+v", len(initialRules), initialRules)
	}
	v4SetID := initialRules[0].RemoteAddresses
	v6SetID := initialRules[1].RemoteAddresses
	if !validSetIDPattern.MatchString(v4SetID) || len(v4SetID) > 31 {
		t.Fatalf("invalid IPv4 SetPolicy ID %q", v4SetID)
	}
	if !validSetIDPattern.MatchString(v6SetID) || len(v6SetID) > 31 || v6SetID == v4SetID {
		t.Fatalf("invalid IPv6 SetPolicy ID %q", v6SetID)
	}

	desired := ps.DesiredSetPolicies()
	if got := desired[v4SetID].Values; got != "10.244.1.5,10.244.2.0/24" {
		t.Fatalf("initial v4 SetPolicy Values = %q, want %q", got, "10.244.1.5,10.244.2.0/24")
	}
	if got := desired[v6SetID].Values; got != "fd00:10:244::5" {
		t.Fatalf("initial v6 SetPolicy Values = %q, want %q", got, "fd00:10:244::5")
	}

	// Churn 1: add new pods and remove an existing pod.
	v4.sets["s:peers"] = []string{"10.244.9.10/32", "10.244.1.8/32"}
	v6.sets["s:peers"] = []string{"fd00:10:244::99/128", "fd00:10:244::5/128"}
	if changed := ps.ProcessIpSetUpdate("s:peers"); len(changed) != 0 {
		t.Fatalf("ProcessIpSetUpdate returned %v for SetPolicy-only member update, want empty", changed)
	}

	afterAddRules := ps.GetPolicySetRules([]string{"policy-gnp/churn-egress"}, false, true)
	if !reflect.DeepEqual(afterAddRules, initialRules) {
		t.Fatalf("endpoint ACL rules changed on IPSet member churn:\ngot:  %+v\nwant: %+v", afterAddRules, initialRules)
	}
	desired = ps.DesiredSetPolicies()
	if got := desired[v4SetID].Values; got != "10.244.1.8,10.244.9.10" {
		t.Fatalf("updated v4 SetPolicy Values = %q, want %q", got, "10.244.1.8,10.244.9.10")
	}
	if got := desired[v6SetID].Values; got != "fd00:10:244::5,fd00:10:244::99" {
		t.Fatalf("updated v6 SetPolicy Values = %q, want %q", got, "fd00:10:244::5,fd00:10:244::99")
	}

	// Churn 2: scale down to 0 pods (empty IPSet), then scale back up to 1 pod.
	v4.sets["s:peers"] = nil
	v6.sets["s:peers"] = nil
	ps.ProcessIpSetUpdate("s:peers")

	emptyRules := ps.GetPolicySetRules([]string{"policy-gnp/churn-egress"}, false, true)
	if !reflect.DeepEqual(emptyRules, initialRules) {
		t.Fatalf("endpoint ACL rules changed when IPSet scaled to 0 members:\ngot:  %+v\nwant: %+v", emptyRules, initialRules)
	}
	desired = ps.DesiredSetPolicies()
	if spec, ok := desired[v4SetID]; !ok || spec.Values != "" {
		t.Fatalf("empty v4 SetPolicy = %+v (present=%v), want empty Values", spec, ok)
	}
	if spec, ok := desired[v6SetID]; !ok || spec.Values != "" {
		t.Fatalf("empty v6 SetPolicy = %+v (present=%v), want empty Values", spec, ok)
	}

	// Remove policy -> SetPolicies are no longer desired.
	ps.RemovePolicySet("policy-gnp/churn-egress")
	if got := ps.DesiredSetPolicies(); len(got) != 0 {
		t.Fatalf("DesiredSetPolicies after policy removal = %+v, want empty", got)
	}
}

func TestSetPolicies_ServiceIPPortSetChurnKeepsACLsIdentical(t *testing.T) {
	h := mockHNS{}
	h.SupportedFeatures.Acl.AclRuleId = true
	h.SupportedFeatures.Acl.AclNoHostRulePriority = true

	v4 := &trackedIPSetCache{family: 4, sets: map[string][]string{
		"svc:turn": {
			"10.96.0.40,udp:3478",
			"10.96.0.40,tcp:3478",
			"10.244.1.10,tcp:3478",
			"10.244.1.10,udp:3478",
		},
	}}
	v6 := &trackedIPSetCache{family: 6, sets: map[string][]string{
		"svc:turn": nil,
	}}

	ps := NewPolicySets(&h, []IPSetCache{v4, v6}, mockReader(""))
	ps.EnableSetPolicies(true)

	ps.AddOrReplacePolicySet("policy-gnp/runtime-turn", &proto.Policy{
		OutboundRules: []*proto.Rule{
			{
				Action:          "Allow",
				RuleId:          "svc-rule",
				DstIpPortSetIds: []string{"svc:turn"},
			},
		},
	})

	initialRules := ps.GetPolicySetRules([]string{"policy-gnp/runtime-turn"}, false, true)
	// TCP 3478 (v4) + UDP 3478 (v4) + end-of-tier = 3 rules, ordered deterministically by (proto, port).
	if len(initialRules) != 3 {
		t.Fatalf("got %d rules, want 3: %+v", len(initialRules), initialRules)
	}
	if initialRules[0].Protocol != 6 || initialRules[0].RemotePorts != "3478" {
		t.Fatalf("first service rule = %+v, want TCP 3478", initialRules[0])
	}
	if initialRules[1].Protocol != 17 || initialRules[1].RemotePorts != "3478" {
		t.Fatalf("second service rule = %+v, want UDP 3478", initialRules[1])
	}
	tcpSetID := initialRules[0].RemoteAddresses
	udpSetID := initialRules[1].RemoteAddresses
	if !validSetIDPattern.MatchString(tcpSetID) || !validSetIDPattern.MatchString(udpSetID) || tcpSetID == udpSetID {
		t.Fatalf("unexpected service SetPolicy IDs tcp=%q udp=%q", tcpSetID, udpSetID)
	}

	// Backend pod rolls to a new IP and order reverses in input slice.
	v4.sets["svc:turn"] = []string{
		"10.244.9.99,udp:3478",
		"10.96.0.40,tcp:3478",
		"10.244.9.99,tcp:3478",
		"10.96.0.40,udp:3478",
	}
	if changed := ps.ProcessIpSetUpdate("svc:turn"); len(changed) != 0 {
		t.Fatalf("ProcessIpSetUpdate returned %v for existing service slice churn, want empty", changed)
	}

	afterRoll := ps.GetPolicySetRules([]string{"policy-gnp/runtime-turn"}, false, true)
	if !reflect.DeepEqual(afterRoll, initialRules) {
		t.Fatalf("service endpoint churn changed endpoint ACLs:\ngot:  %+v\nwant: %+v", afterRoll, initialRules)
	}
	desired := ps.DesiredSetPolicies()
	if got := desired[tcpSetID].Values; got != "10.244.9.99,10.96.0.40" {
		t.Fatalf("tcp SetPolicy Values = %q, want %q", got, "10.244.9.99,10.96.0.40")
	}
	if got := desired[udpSetID].Values; got != "10.244.9.99,10.96.0.40" {
		t.Fatalf("udp SetPolicy Values = %q, want %q", got, "10.244.9.99,10.96.0.40")
	}
}

func TestSetPolicies_IngressAndCIDRIntersection(t *testing.T) {
	h := mockHNS{}
	h.SupportedFeatures.Acl.AclRuleId = true
	h.SupportedFeatures.Acl.AclNoHostRulePriority = true

	v4 := &trackedIPSetCache{family: 4, sets: map[string][]string{
		"s:clients": {"10.244.4.5/32", "192.168.1.9/32"},
	}}
	v6 := &trackedIPSetCache{family: 6, sets: map[string][]string{}}

	ps := NewPolicySets(&h, []IPSetCache{v4, v6}, mockReader(""))
	ps.EnableSetPolicies(true)

	ps.AddOrReplacePolicySet("policy-knp/ingress-intersect", &proto.Policy{
		InboundRules: []*proto.Rule{
			{
				Action:      "Allow",
				IpVersion:   4,
				RuleId:      "in1",
				SrcNet:      []string{"10.244.0.0/16"},
				SrcIpSetIds: []string{"s:clients"},
				DstPorts:    []*proto.PortRange{{First: 8080, Last: 8080}},
				Protocol:    &proto.Protocol{NumberOrName: &proto.Protocol_Name{Name: "tcp"}},
			},
		},
	})

	rules := ps.GetPolicySetRules([]string{"policy-knp/ingress-intersect"}, true, true)
	if len(rules) != 2 {
		t.Fatalf("got %d rules, want 2: %+v", len(rules), rules)
	}
	allow := rules[0]
	if allow.Direction != hns.In || allow.LocalPorts != "8080" {
		t.Fatalf("unexpected inbound rule %+v", allow)
	}
	// Check whichever field SetPolicy inbound source maps to holds the intersected SetPolicy ID.
	setID := allow.LocalAddresses
	if setID == "" {
		setID = allow.RemoteAddresses
	}
	if !validSetIDPattern.MatchString(setID) {
		t.Fatalf("inbound rule did not reference a SetPolicy ID: %+v", allow)
	}
	if got := ps.DesiredSetPolicies()[setID].Values; got != "10.244.4.5" {
		t.Fatalf("intersected SetPolicy Values = %q, want %q", got, "10.244.4.5")
	}

	// Remove matching pod so intersection becomes empty; rule must stay stable with Values="".
	v4.sets["s:clients"] = []string{"192.168.1.9/32"}
	ps.ProcessIpSetUpdate("s:clients")
	afterEmpty := ps.GetPolicySetRules([]string{"policy-knp/ingress-intersect"}, true, true)
	if !reflect.DeepEqual(afterEmpty, rules) {
		t.Fatalf("inbound intersected ACL changed when intersection became empty:\ngot:  %+v\nwant: %+v", afterEmpty, rules)
	}
	if got := ps.DesiredSetPolicies()[setID].Values; got != "" {
		t.Fatalf("empty intersected SetPolicy Values = %q, want empty", got)
	}
}
