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
	"fmt"
	"slices"
	"strings"

	log "github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/felix/dataplane/windows/hcn"
	"github.com/projectcalico/calico/felix/dataplane/windows/policysets"
	"github.com/projectcalico/calico/libcalico-go/lib/set"
)

const maxSetPoliciesPerModifyBatch = 64

type hcnSetPolicyInterface interface {
	SetPolicySupported() error
	ListNetworks() ([]hcn.HostComputeNetwork, error)
	ModifyNetworkSettings(network *hcn.HostComputeNetwork, request *hcn.ModifyNetworkSettingRequest) error
}

type setPolicyProvider interface {
	EnableSetPolicies(enabled bool)
	SetPoliciesEnabled() bool
	DesiredSetPolicies() map[string]policysets.SetPolicySpec
}

func (m *endpointManager) setPolicyProvider() (setPolicyProvider, bool) {
	if m.hcn == nil || m.policysetsDataplane == nil {
		return nil, false
	}
	sp, ok := m.policysetsDataplane.(setPolicyProvider)
	if !ok || !sp.SetPoliciesEnabled() {
		return nil, false
	}
	return sp, true
}

func (m *endpointManager) matchingHCNNetworks() ([]*hcn.HostComputeNetwork, error) {
	networks, err := m.hcn.ListNetworks()
	if err != nil {
		return nil, fmt.Errorf("failed to list HCN networks: %w", err)
	}
	var matched []*hcn.HostComputeNetwork
	for i := range networks {
		if m.hnsNetworkRegexp.MatchString(networks[i].Name) {
			matched = append(matched, &networks[i])
		}
	}
	return matched, nil
}

func existingManagedSetPolicies(network *hcn.HostComputeNetwork) (map[string]hcn.SetPolicySetting, error) {
	existing := map[string]hcn.SetPolicySetting{}
	for _, pol := range network.Policies {
		if pol.Type != hcn.SetPolicy {
			continue
		}
		var s hcn.SetPolicySetting
		if err := json.Unmarshal(pol.Settings, &s); err != nil {
			return nil, fmt.Errorf("failed to unmarshal HCN SetPolicy on network %s: %w", network.Name, err)
		}
		if policysets.IsManagedSetPolicyID(s.Id) {
			existing[s.Id] = s
		}
	}
	return existing, nil
}

func (m *endpointManager) applySetPolicyBatches(
	network *hcn.HostComputeNetwork,
	reqType hcn.RequestType,
	settings []hcn.SetPolicySetting,
) error {
	for start := 0; start < len(settings); start += maxSetPoliciesPerModifyBatch {
		end := min(start+maxSetPoliciesPerModifyBatch, len(settings))
		var policies []hcn.NetworkPolicy
		for _, s := range settings[start:end] {
			raw, err := json.Marshal(s)
			if err != nil {
				return fmt.Errorf("failed to marshal SetPolicy %s: %w", s.Id, err)
			}
			policies = append(policies, hcn.NetworkPolicy{
				Type:     hcn.SetPolicy,
				Settings: raw,
			})
		}
		reqBytes, err := json.Marshal(hcn.PolicyNetworkRequest{Policies: policies})
		if err != nil {
			return fmt.Errorf("failed to marshal HCN PolicyNetworkRequest: %w", err)
		}
		err = m.hcn.ModifyNetworkSettings(network, &hcn.ModifyNetworkSettingRequest{
			ResourceType: hcn.NetworkResourceTypePolicy,
			RequestType:  reqType,
			Settings:     reqBytes,
		})
		if err != nil {
			return fmt.Errorf("HCN SetPolicy %s on network %s failed: %w", reqType, network.Name, err)
		}
	}
	return nil
}

// syncDesiredSetPoliciesPreACL adds new Calico HCN SetPolicies and updates
// changed member lists before any endpoint ACLs referencing them are applied.
func (m *endpointManager) syncDesiredSetPoliciesPreACL() ([]*hcn.HostComputeNetwork, error) {
	sp, ok := m.setPolicyProvider()
	if !ok || !m.setPoliciesDirty {
		return nil, nil
	}
	networks, err := m.matchingHCNNetworks()
	if err != nil {
		return nil, err
	}
	desired := sp.DesiredSetPolicies()
	if len(networks) == 0 {
		if len(desired) > 0 && (len(m.pendingWlEpUpdates) > 0 || len(m.activeWlEndpoints) > 0) {
			return nil, fmt.Errorf("no HCN network matching %s found for %d SetPolicies", m.hnsNetworkRegexp.String(), len(desired))
		}
		return nil, nil
	}

	var sortedIDs []string
	for id := range desired {
		sortedIDs = append(sortedIDs, id)
	}
	slices.Sort(sortedIDs)

	for _, network := range networks {
		existing, err := existingManagedSetPolicies(network)
		if err != nil {
			return nil, err
		}
		var toAdd, toUpdate []hcn.SetPolicySetting
		for _, id := range sortedIDs {
			spec := desired[id]
			setting := hcn.SetPolicySetting{
				Id:     spec.ID,
				Name:   spec.Name,
				Type:   hcn.SetPolicyTypeIpSet,
				Values: spec.Values,
			}
			cur, found := existing[id]
			if !found {
				toAdd = append(toAdd, setting)
			} else if cur.Values != setting.Values || cur.Type != hcn.SetPolicyTypeIpSet {
				toUpdate = append(toUpdate, setting)
			}
		}
		if len(toAdd) > 0 {
			log.WithFields(log.Fields{"network": network.Name, "count": len(toAdd)}).Info("Adding HCN SetPolicies")
			if err := m.applySetPolicyBatches(network, hcn.RequestTypeAdd, toAdd); err != nil {
				return nil, err
			}
		}
		if len(toUpdate) > 0 {
			log.WithFields(log.Fields{"network": network.Name, "count": len(toUpdate)}).Info("Updating HCN SetPolicies")
			if err := m.applySetPolicyBatches(network, hcn.RequestTypeUpdate, toUpdate); err != nil {
				return nil, err
			}
		}
	}
	return networks, nil
}

func (m *endpointManager) referencedSetPolicyIDsInActiveACLs() set.Set[string] {
	refs := set.New[string]()
	for _, rules := range m.activeWlACLPolicies {
		for _, r := range rules {
			for _, field := range []string{r.LocalAddresses, r.RemoteAddresses} {
				if field == "" {
					continue
				}
				for tok := range strings.SplitSeq(field, ",") {
					id := strings.TrimSpace(tok)
					if policysets.IsManagedSetPolicyID(id) {
						refs.Add(id)
					}
				}
			}
		}
	}
	return refs
}

// cleanupOrphanSetPoliciesPostACL removes Calico-managed HCN SetPolicies only
// after no desired policy and no active endpoint ACL references them.
func (m *endpointManager) cleanupOrphanSetPoliciesPostACL(networks []*hcn.HostComputeNetwork) error {
	sp, ok := m.setPolicyProvider()
	if !ok || !m.setPoliciesDirty {
		return nil
	}
	if len(networks) == 0 {
		return nil
	}
	desired := sp.DesiredSetPolicies()
	activeRefs := m.referencedSetPolicyIDsInActiveACLs()

	for _, network := range networks {
		existing, err := existingManagedSetPolicies(network)
		if err != nil {
			return err
		}
		var orphanIDs []string
		for id := range existing {
			if _, stillDesired := desired[id]; stillDesired {
				continue
			}
			if activeRefs.Contains(id) {
				continue
			}
			orphanIDs = append(orphanIDs, id)
		}
		if len(orphanIDs) == 0 {
			continue
		}
		slices.Sort(orphanIDs)
		var toRemove []hcn.SetPolicySetting
		for _, id := range orphanIDs {
			toRemove = append(toRemove, existing[id])
		}
		log.WithFields(log.Fields{"network": network.Name, "count": len(toRemove)}).Info("Removing unreferenced HCN SetPolicies")
		if err := m.applySetPolicyBatches(network, hcn.RequestTypeRemove, toRemove); err != nil {
			return err
		}
	}

	m.setPoliciesDirty = false
	return nil
}
