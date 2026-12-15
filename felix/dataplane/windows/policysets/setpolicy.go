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
	"crypto/sha256"
	"fmt"
	"math/big"
	"net/netip"
	"slices"
	"sort"
	"strings"

	log "github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/felix/dataplane/windows/hns"
	"github.com/projectcalico/calico/felix/iputils"
	"github.com/projectcalico/calico/felix/proto"
)

const (
	setPolicyV4Prefix  = "cali4-"
	setPolicyV6Prefix  = "cali6-"
	setPolicyDigestLen = 20
)

var setPolicyModulus = new(big.Int).Exp(big.NewInt(36), big.NewInt(setPolicyDigestLen), nil)

// SetPolicySpec describes one HCN network SetPolicy (IPSET) desired by PolicySets.
type SetPolicySpec struct {
	ID     string
	Name   string
	Values string
}

// IsManagedSetPolicyID reports whether id belongs to a Calico-managed HCN SetPolicy.
func IsManagedSetPolicyID(id string) bool {
	return strings.HasPrefix(id, setPolicyV4Prefix) || strings.HasPrefix(id, setPolicyV6Prefix)
}

// EnableSetPolicies switches IP-set-backed policy rendering to HCN network
// SetPolicies (IPSET), keeping endpoint ACLs invariant across peer pod churn.
func (s *PolicySets) EnableSetPolicies(enabled bool) {
	if s.useSetPolicies == enabled {
		return
	}
	s.useSetPolicies = enabled
	for id, ps := range s.policySetIdToPolicySet {
		s.AddOrReplacePolicySet(id, ps.Policy)
	}
}

// SetPoliciesEnabled reports whether HCN SetPolicy rendering is active.
func (s *PolicySets) SetPoliciesEnabled() bool {
	return s.useSetPolicies
}

// DesiredSetPolicies returns the union of HCN SetPolicies required by all
// currently active policies and profiles.
func (s *PolicySets) DesiredSetPolicies() map[string]SetPolicySpec {
	if !s.useSetPolicies {
		return nil
	}
	out := map[string]SetPolicySpec{}
	for _, ps := range s.policySetIdToPolicySet {
		for id, spec := range ps.SetPolicies {
			out[id] = spec
		}
	}
	return out
}

func makeSetPolicyID(family uint8, kind byte, key string) string {
	prefix := setPolicyV4Prefix
	if family == 6 {
		prefix = setPolicyV6Prefix
	}
	sum := sha256.Sum256([]byte(key))
	digest := new(big.Int).Mod(new(big.Int).SetBytes(sum[:]), setPolicyModulus).Text(36)
	if len(digest) < setPolicyDigestLen {
		digest = strings.Repeat("0", setPolicyDigestLen-len(digest)) + digest
	}
	return prefix + string(kind) + digest[:setPolicyDigestLen]
}

func normalizeSetMember(raw string) (string, uint8, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", 0, false
	}
	if p, err := netip.ParsePrefix(raw); err == nil {
		addr := p.Addr()
		if addr.Is4In6() {
			unmapped := addr.Unmap()
			bits := p.Bits() - 96
			if bits < 0 {
				bits = 0
			}
			p = netip.PrefixFrom(unmapped, bits)
			addr = unmapped
		}
		family := uint8(4)
		if addr.Is6() {
			family = 6
		}
		if p.IsSingleIP() {
			return addr.String(), family, true
		}
		return p.Masked().String(), family, true
	}
	if addr, err := netip.ParseAddr(raw); err == nil {
		if addr.Is4In6() {
			addr = addr.Unmap()
		}
		family := uint8(4)
		if addr.Is6() {
			family = 6
		}
		return addr.String(), family, true
	}
	return "", 0, false
}

func canonicalSetValues(addrs []string, family uint8) string {
	var members []string
	for _, a := range addrs {
		m, fam, ok := normalizeSetMember(a)
		if ok && fam == family {
			members = append(members, m)
		}
	}
	if len(members) == 0 {
		return ""
	}
	slices.Sort(members)
	members = slices.Compact(members)
	return strings.Join(members, ",")
}

func sortedUniqueStrings(in []string) []string {
	out := slices.Clone(in)
	slices.Sort(out)
	return slices.Compact(out)
}

func (s *PolicySets) resolveIPSetMembersAllowEmpty(setIDs []string) ([]string, error) {
	var addresses []string
	for _, id := range setIDs {
		exists := false
		for _, cache := range s.IpSets {
			if ec, ok := cache.(interface{ HasIPSet(string) bool }); ok {
				if ec.HasIPSet(id) {
					exists = true
				}
			}
			members := cache.GetIPSetMembers(id)
			if members != nil {
				exists = true
				addresses = append(addresses, members...)
			}
		}
		if !exists {
			log.WithField("ipsetId", id).Info("IPSet could not be found")
			return nil, ErrMissingIPSet
		}
	}
	return addresses, nil
}

func activeFamiliesForVersion(effectiveIPVersion uint8) []uint8 {
	switch effectiveIPVersion {
	case 4:
		return []uint8{4}
	case 6:
		return []uint8{6}
	default:
		return []uint8{4, 6}
	}
}

// assignSetPolicyAddresses maps Calico source/destination HCN SetPolicy IDs
// onto HNS ACLPolicy LocalAddresses/RemoteAddresses. Unlike direct-IP HNS ACLs,
// HNS SetPolicy ACLs bind LocalAddresses to source sets and RemoteAddresses to
// destination sets in both directions.
func assignSetPolicyAddresses(_ bool, srcSetID, dstSetID string) (local, remote string) {
	return srcSetID, dstSetID
}

type ipPortSliceKey struct {
	family uint8
	proto  uint16
	port   string
}

func (s *PolicySets) renderDstIPPortSetRulesWithSetPolicies(
	policyID string,
	ruleCopy *proto.Rule,
	baseACL *hns.ACLPolicy,
	effectiveIPVersion uint8,
	desired map[string]SetPolicySpec,
) ([]*hns.ACLPolicy, error) {
	members, err := s.resolveIPSetMembersAllowEmpty(ruleCopy.DstIpPortSetIds)
	if err != nil {
		return nil, err
	}
	canonicalIDs := strings.Join(sortedUniqueStrings(ruleCopy.DstIpPortSetIds), ",")
	if s.knownServiceSlices == nil {
		s.knownServiceSlices = map[string]map[ipPortSliceKey]struct{}{}
	}
	if s.knownServiceSlices[canonicalIDs] == nil {
		s.knownServiceSlices[canonicalIDs] = map[ipPortSliceKey]struct{}{}
	}

	addrsBySlice := map[ipPortSliceKey][]string{}
	for _, m := range members {
		addr, protoNum, port, ok := parseIPPortMember(m)
		if !ok {
			continue
		}
		normAddr, fam, ok := normalizeSetMember(addr)
		if !ok {
			continue
		}
		if effectiveIPVersion != 0 && fam != effectiveIPVersion {
			continue
		}
		k := ipPortSliceKey{family: fam, proto: protoNum, port: port}
		s.knownServiceSlices[canonicalIDs][k] = struct{}{}
		addrsBySlice[k] = append(addrsBySlice[k], normAddr)
	}

	var keys []ipPortSliceKey
	for k := range s.knownServiceSlices[canonicalIDs] {
		if effectiveIPVersion != 0 && k.family != effectiveIPVersion {
			continue
		}
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		if keys[i].proto != keys[j].proto {
			return keys[i].proto < keys[j].proto
		}
		if keys[i].port != keys[j].port {
			return keys[i].port < keys[j].port
		}
		return keys[i].family < keys[j].family
	})

	var aclPolicies []*hns.ACLPolicy
	for idx, k := range keys {
		setKey := fmt.Sprintf("ipport|%s|%d|%s", canonicalIDs, k.proto, k.port)
		setID := makeSetPolicyID(k.family, 'p', setKey)
		desired[setID] = SetPolicySpec{
			ID:     setID,
			Name:   setID,
			Values: canonicalSetValues(addrsBySlice[k], k.family),
		}
		newPolicy := *baseACL
		_, newPolicy.RemoteAddresses = assignSetPolicyAddresses(false, "", setID)
		newPolicy.RemotePorts = k.port
		newPolicy.Protocol = k.proto
		if s.supportedFeatures.Acl.AclRuleId {
			newPolicy.Id = fmt.Sprintf("%s-%s-%d", policyID, ruleCopy.RuleId, idx)
		}
		aclPolicies = append(aclPolicies, &newPolicy)
	}
	return aclPolicies, nil
}

func (s *PolicySets) buildSideSetPolicy(
	nets []string,
	setIDs []string,
	family uint8,
	desired map[string]SetPolicySpec,
) (string, bool, error) {
	if len(setIDs) == 0 && len(nets) == 0 {
		return "", true, nil
	}
	if len(setIDs) == 0 {
		famNets, filteredAll := filterNets(nets, family)
		if filteredAll {
			return "", false, nil
		}
		key := "cidr|" + strings.Join(sortedUniqueStrings(famNets), ",")
		id := makeSetPolicyID(family, 'c', key)
		desired[id] = SetPolicySpec{
			ID:     id,
			Name:   id,
			Values: canonicalSetValues(famNets, family),
		}
		return id, true, nil
	}

	ipsetMembers, err := s.resolveIPSetMembersAllowEmpty(setIDs)
	if err != nil {
		return "", false, err
	}
	canonicalIDs := strings.Join(sortedUniqueStrings(setIDs), ",")
	if len(nets) == 0 {
		id := makeSetPolicyID(family, 's', "set|"+canonicalIDs)
		desired[id] = SetPolicySpec{
			ID:     id,
			Name:   id,
			Values: canonicalSetValues(ipsetMembers, family),
		}
		return id, true, nil
	}

	famNets, filteredAll := filterNets(nets, family)
	if filteredAll {
		return "", false, nil
	}
	famMembers, _ := filterNets(ipsetMembers, family)
	var intersected []string
	if len(famMembers) > 0 {
		intersected = iputils.IntersectCIDRs(famNets, famMembers)
	}
	key := "ix|" + strings.Join(sortedUniqueStrings(famNets), ",") + "|" + canonicalIDs
	id := makeSetPolicyID(family, 'i', key)
	desired[id] = SetPolicySpec{
		ID:     id,
		Name:   id,
		Values: canonicalSetValues(intersected, family),
	}
	return id, true, nil
}

func (s *PolicySets) renderSelectorRuleWithSetPolicies(
	policyID string,
	pRule *proto.Rule,
	ruleCopy *proto.Rule,
	baseACL *hns.ACLPolicy,
	isInbound bool,
	effectiveIPVersion uint8,
	ipPortsPerRule int,
	desired map[string]SetPolicySpec,
) ([]*hns.ACLPolicy, error) {
	var remotePortChunks, localPortChunks [][]*proto.PortRange
	if isInbound {
		remotePortChunks = SplitPortList(pRule.SrcPorts, ipPortsPerRule)
		localPortChunks = SplitPortList(pRule.DstPorts, ipPortsPerRule)
	} else {
		localPortChunks = SplitPortList(pRule.SrcPorts, ipPortsPerRule)
		remotePortChunks = SplitPortList(pRule.DstPorts, ipPortsPerRule)
	}

	var aclPolicies []*hns.ACLPolicy
	ruleIdx := 0
	for _, family := range activeFamiliesForVersion(effectiveIPVersion) {
		srcSetID, srcOK, err := s.buildSideSetPolicy(ruleCopy.SrcNet, ruleCopy.SrcIpSetIds, family, desired)
		if err != nil {
			return nil, err
		}
		if !srcOK {
			continue
		}
		dstSetID, dstOK, err := s.buildSideSetPolicy(ruleCopy.DstNet, ruleCopy.DstIpSetIds, family, desired)
		if err != nil {
			return nil, err
		}
		if !dstOK {
			continue
		}
		localSet, remoteSet := assignSetPolicyAddresses(isInbound, srcSetID, dstSetID)
		for _, lPorts := range localPortChunks {
			localPorts := appendPortsinList(lPorts)
			for _, rPorts := range remotePortChunks {
				remotePorts := appendPortsinList(rPorts)
				newPolicy := *baseACL
				if s.supportedFeatures.Acl.AclRuleId {
					newPolicy.Id = fmt.Sprintf("%s-%s-%d", policyID, ruleCopy.RuleId, ruleIdx)
					ruleIdx++
				}
				newPolicy.LocalPorts = localPorts
				newPolicy.RemotePorts = remotePorts
				newPolicy.LocalAddresses = localSet
				newPolicy.RemoteAddresses = remoteSet
				aclPolicies = append(aclPolicies, &newPolicy)
			}
		}
	}
	if len(aclPolicies) == 0 {
		return nil, ErrRuleIsNoOp
	}
	return aclPolicies, nil
}
