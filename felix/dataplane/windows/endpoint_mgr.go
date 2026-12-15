// Copyright (c) 2017-2025 Tigera, Inc. All rights reserved.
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
	"errors"
	"fmt"
	"net"
	"os"
	"reflect"
	"regexp"
	"sort"
	"strings"
	"time"

	v3 "github.com/projectcalico/api/pkg/apis/projectcalico/v3"
	log "github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/felix/dataplane/windows/hns"
	"github.com/projectcalico/calico/felix/dataplane/windows/policysets"
	"github.com/projectcalico/calico/felix/proto"
	"github.com/projectcalico/calico/felix/types"
	"github.com/projectcalico/calico/libcalico-go/lib/backend/model"
	"github.com/projectcalico/calico/libcalico-go/lib/names"
	"github.com/projectcalico/calico/libcalico-go/lib/set"
)

const (
	// cacheTimeout specifies the time after which our hns endpoint id cache
	// will be considered stale and need to be resync'd with the dataplane.
	cacheTimeout = time.Duration(10 * time.Minute)
	// suffix to use for IPv4 addresses.
	ipv4AddrSuffix = "/32"
	// envNetworkName specifies the environment variable which should be read
	// to obtain the name of the hns network for which we will be managing
	// endpoint policies.
	envNetworkName = "KUBE_NETWORK"
	// the default hns network name to use if the envNetworkName environment
	// variable does not resolve to a value
	defaultNetworkName = "(?i)calico.*"
)

var (
	ErrUnknownEndpoint = errors.New("endpoint could not be found")
	ErrUpdateFailed    = errors.New("endpoint update failed")
)

// endpointManager processes WorkloadEndpoint* updates from the datastore. Updates are
// stored and pended for processing during CompleteDeferredWork. endpointManager is also
// responsible for orchestrating a refresh of all impacted endpoints after a IPSet update.
type endpointManager struct {
	// the name of the hns network for which we will be managing endpoint policies.
	hnsNetworkRegexp *regexp.Regexp
	// the policysets dataplane to be used when looking up endpoint policies/profiles.
	policysetsDataplane policysets.PolicySetsDataplane
	// pendingWlEpUpdates stores any pending updates to be performed per endpoint.
	pendingWlEpUpdates map[types.WorkloadEndpointID]*proto.WorkloadEndpoint
	// activeWlEndpoints stores the active/current state that was applied per endpoint
	activeWlEndpoints map[types.WorkloadEndpointID]*proto.WorkloadEndpoint
	// activeWlACLPolicies stores the active/current hns policy rules that were applied per endpoint
	activeWlACLPolicies map[types.WorkloadEndpointID][]*hns.ACLPolicy
	// activeHnsEndpointIds records which HNS endpoint received activeWlACLPolicies.
	// A recreated pod sandbox keeps its workload endpoint but gets a new HNS
	// endpoint with only the CNI's default policies, so equal rules are not
	// proof that the current HNS endpoint has them.
	activeHnsEndpointIds map[types.WorkloadEndpointID]string
	// addressToEndpointId serves as a hns endpoint id cache. It enables us to lookup the hns
	// endpoint id for a given endpoint ip address.
	addressToEndpointId map[string]string
	// lastCacheUpdate records the last time that the addressToEndpointId map was refreshed.
	lastCacheUpdate time.Time
	// passStart is when the current CompleteDeferredWork pass began. A pass
	// lists HNS endpoints at most once, however many workloads are waiting.
	passStart       time.Time
	hns             hnsInterface
	hcn             hcnSetPolicyInterface
	setPoliciesDirty bool

	// pendingIPSetUpdate stores any ipset id which has been updated.
	pendingIPSetUpdate set.Set[string]

	// pendingHostAddrs is either nil if no update is pending for the host addresses, or it contains the new set of IPs.
	pendingHostAddrs []string
	// hostAddrs contains the list of IPv4 IPs detected on the host.
	// IPv6 addresses are fetched on-demand via getIPv6Addrs to avoid
	// triggering full-endpoint reprograms when they change.
	hostAddrs []string

	// getIPv6Addrs returns the current global unicast IPv6 addresses.
	// Overridable for testing.
	getIPv6Addrs func() []string
	// Verify endpoint MTU before publishing policy; nil retains platform defaults.
	ensureEndpointMTU func(string) error
	// A snapshot gives every active endpoint a turn without rechecking the
	// whole node synchronously. Only the dataplane loop accesses this queue.
	mtuRefreshQueue []types.WorkloadEndpointID
}

// queueMTURefresh schedules at most one active endpoint for reconciliation.
// Adapter restarts can reset an isolated interface's MTU without a datastore
// update. Reuse normal reconciliation so HNS identity and cached-policy checks
// remain identical to a workload update. Never replace pending updates/deletes.
func (m *endpointManager) queueMTURefresh() bool {
	if m.ensureEndpointMTU == nil {
		return false
	}
	if len(m.mtuRefreshQueue) == 0 {
		for id := range m.activeWlEndpoints {
			m.mtuRefreshQueue = append(m.mtuRefreshQueue, id)
		}
	}
	for len(m.mtuRefreshQueue) > 0 {
		id := m.mtuRefreshQueue[0]
		m.mtuRefreshQueue = m.mtuRefreshQueue[1:]
		workload, active := m.activeWlEndpoints[id]
		_, pending := m.pendingWlEpUpdates[id]
		if active && !pending {
			m.pendingWlEpUpdates[id] = workload
			return true
		}
	}
	return false
}

type hnsInterface interface {
	GetHNSSupportedFeatures() hns.HNSSupportedFeatures
	HNSListEndpointRequest() ([]hns.HNSEndpoint, error)
	ApplyACLPolicy(string, ...*hns.ACLPolicy) error
}

func newEndpointManager(hnsInterface hnsInterface,
	policysets policysets.PolicySetsDataplane,
) *endpointManager {
	return newEndpointManagerWithHCN(hnsInterface, nil, policysets)
}

func newEndpointManagerWithHCN(hnsInterface hnsInterface,
	hcnInterface hcnSetPolicyInterface,
	policysets policysets.PolicySetsDataplane,
) *endpointManager {
	var networkName string
	if os.Getenv(envNetworkName) != "" {
		networkName = os.Getenv(envNetworkName)
		log.WithField("NetworkName", networkName).Info("Setting hns network name from environment variable")
	} else {
		networkName = defaultNetworkName
		log.WithField("NetworkName", networkName).Info("No Network Name environment variable was found, using default name")
	}
	networkNameRegexp, err := regexp.Compile(networkName)
	if err != nil {
		log.WithError(err).Panicf(
			"Supplied value (%s) for %s environment variable not a valid regular expression.",
			networkName, envNetworkName)
	}

	hostAddrs, err := net.InterfaceAddrs()
	if err != nil {
		log.WithError(err).Panic("Failed to load host interface addresses.")
	}

	hostIPv4s := extractIPv4UnicastAddrs(hostAddrs)
	sort.Strings(hostIPv4s)

	mgr := &endpointManager{
		hns:                  hnsInterface,
		hnsNetworkRegexp:     networkNameRegexp,
		policysetsDataplane:  policysets,
		addressToEndpointId:  make(map[string]string),
		activeWlEndpoints:    map[types.WorkloadEndpointID]*proto.WorkloadEndpoint{},
		activeWlACLPolicies:  map[types.WorkloadEndpointID][]*hns.ACLPolicy{},
		activeHnsEndpointIds: map[types.WorkloadEndpointID]string{},
		pendingWlEpUpdates:   map[types.WorkloadEndpointID]*proto.WorkloadEndpoint{},
		pendingIPSetUpdate:   set.New[string](),
		hostAddrs:            hostIPv4s,
	}
	mgr.getIPv6Addrs = mgr.getCurrentIPv6Addrs
	if hcnInterface != nil {
		if err := hcnInterface.SetPolicySupported(); err != nil {
			log.WithError(err).Info("HCN SetPolicy not supported; using inline endpoint ACLs")
		} else if sp, ok := policysets.(setPolicyProvider); ok {
			log.Info("Enabling HCN SetPolicy rendering for flow-preserving endpoint ACL updates")
			sp.EnableSetPolicies(true)
			mgr.hcn = hcnInterface
			mgr.setPoliciesDirty = true
		}
	}
	return mgr
}

func (m *endpointManager) OnHostAddrsUpdate(hostAddrs []string) {
	m.pendingHostAddrs = hostAddrs
}

func (m *endpointManager) OnIPSetsUpdate(ipSetId string) {
	m.pendingIPSetUpdate.Add(ipSetId)
	m.setPoliciesDirty = true
}

// OnUpdate is called by the main dataplane driver loop during the first phase. It processes
// specific types of updates from the datastore.
func (m *endpointManager) OnUpdate(msg any) {
	switch msg := msg.(type) {
	case *proto.WorkloadEndpointUpdate:
		log.WithField("workloadEndpointId", msg.Id).Info("Processing WorkloadEndpointUpdate")
		id := types.ProtoToWorkloadEndpointID(msg.GetId())
		m.pendingWlEpUpdates[id] = msg.Endpoint
		m.setPoliciesDirty = true
		m.refreshWorkloadHostExemptions(msg.Endpoint)
	case *proto.WorkloadEndpointRemove:
		log.WithField("workloadEndpointId", msg.Id).Info("Processing WorkloadEndpointRemove")
		id := types.ProtoToWorkloadEndpointID(msg.GetId())
		m.pendingWlEpUpdates[id] = nil
		m.setPoliciesDirty = true
	case *proto.ActivePolicyUpdate:
		if model.KindIsStaged(msg.Id.Kind) {
			log.WithField("policyID", msg.Id).Debug("Skipping ActivePolicyUpdate with staged policy")
			return
		}
		log.WithField("policyID", msg.Id).Info("Processing ActivePolicyUpdate")
		m.setPoliciesDirty = true
		m.ProcessPolicyProfileUpdate(policyIDToString(policysets.PolicyNamePrefix, msg.Id))
	case *proto.ActivePolicyRemove:
		if model.KindIsStaged(msg.Id.Kind) {
			return
		}
		m.setPoliciesDirty = true
	case *proto.ActiveProfileUpdate:
		log.WithField("profileId", msg.Id).Info("Processing ActiveProfileUpdate")
		m.setPoliciesDirty = true
		m.ProcessPolicyProfileUpdate(profileIDToString(policysets.ProfileNamePrefix, msg.Id.Name))
	case *proto.ActiveProfileRemove:
		m.setPoliciesDirty = true
	}
}

// RefreshHnsEndpointCache refreshes the hns endpoint id cache if enough time has passed since the
// last refresh or if a forceRefresh is requested (may happen if the endpointManager determines that
// a required endpoint id is not present in the cache).
func (m *endpointManager) RefreshHnsEndpointCache(forceRefresh bool) error {
	if !forceRefresh && (time.Since(m.lastCacheUpdate) < cacheTimeout) {
		log.Debug("Skipping HNS endpoint cache update; cache is recent.")
		return nil
	}

	log.Info("Refreshing the endpoint cache")
	endpoints, err := m.hns.HNSListEndpointRequest()
	if err != nil {
		log.Infof("Failed to obtain HNS endpoints: %v", err)
		return err
	}

	log.Debug("Clearing the endpoint cache")
	oldCache := m.addressToEndpointId
	m.addressToEndpointId = make(map[string]string)

	debug := log.GetLevel() >= log.DebugLevel
	for _, endpoint := range endpoints {
		if endpoint.IsRemoteEndpoint {
			if debug {
				log.WithField("id", endpoint.Id).Debug("Skipping remote endpoint")
			}
			continue
		}
		if !m.hnsNetworkRegexp.MatchString(endpoint.VirtualNetworkName) {
			if debug {
				log.WithFields(log.Fields{
					"id":          endpoint.Id,
					"ourNet":      m.hnsNetworkRegexp.String(),
					"endpointNet": endpoint.VirtualNetworkName,
				}).Debug("Skipping endpoint on other HNS network")
			}
			continue
		}

		// Some CNI plugins do not clear endpoint properly when a pod has been torn down.
		// In that case, it is possible Felix sees multiple endpoints with the same IP.
		// We need to filter out inactive endpoints that do not attach to any container.
		// An endpoint is considered to be active if its state is Attached or AttachedSharing.
		// Note: Endpoint.State attribute is dependent on HNS v1 api. If hcsshim upgrades to HNS v2
		// api this will break. We then need to Reach out to Microsoft to facilate the change via HNS.
		if endpoint.State.String() != "Attached" && endpoint.State.String() != "AttachedSharing" {
			log.WithFields(log.Fields{
				"id":   endpoint.Id,
				"name": endpoint.Name,
			}).Warn("This is a stale endpoint with no container attached")
			log.WithFields(log.Fields{
				"id":               endpoint.Id,
				"name":             endpoint.Name,
				"state":            endpoint.State.String(),
				"sharedcontainers": endpoint.SharedContainers,
			}).Debug("Stale endpoint debug information")
			continue
		}
		ip := endpoint.IPAddress.String() + ipv4AddrSuffix
		logCxt := log.WithFields(log.Fields{"IPAddress": ip, "EndpointId": endpoint.Id})
		logCxt.Debug("Adding HNS Endpoint Id entry to cache")
		m.addressToEndpointId[ip] = endpoint.Id
		if _, prs := oldCache[ip]; !prs {
			logCxt.Info("Found new HNS endpoint")
		} else {
			logCxt.Debug("Endpoint already cached.")
			delete(oldCache, ip)
		}
		// Also cache the IPv6 address if present.
		if len(endpoint.IPv6Address) > 0 && !endpoint.IPv6Address.IsUnspecified() {
			ipv6 := endpoint.IPv6Address.String() + "/128"
			m.addressToEndpointId[ipv6] = endpoint.Id
			if _, prs := oldCache[ipv6]; !prs {
				log.WithFields(log.Fields{"IPv6Address": ipv6, "EndpointId": endpoint.Id}).Info("Found new HNS endpoint (IPv6)")
			} else {
				delete(oldCache, ipv6)
			}
		}
	}

	for id := range oldCache {
		log.WithField("id", id).Info("HNS endpoint removed from cache")
	}

	log.Infof("Cache refresh is complete. %v endpoints were cached", len(m.addressToEndpointId))
	m.lastCacheUpdate = time.Now()

	return nil
}

// Refresh pendingWlEpUpdates on the event of Policy, Profile or IPSet updates.
func (m *endpointManager) refreshPendingWlEpUpdates(updatedPolicies []string) {
	if updatedPolicies == nil {
		return
	}

	log.Debugf("Checking if any active endpoint policies need to be refreshed")
	for endpointId, workload := range m.activeWlEndpoints {
		if _, present := m.pendingWlEpUpdates[endpointId]; present {
			// skip this endpoint as it is already marked as pending update
			continue
		}

		var activePolicies []string
		var anyIngress, anyEgress, defaultIngress, defaultEgress bool
		for _, t := range workload.Tiers {
			if len(t.IngressPolicies) > 0 {
				anyIngress = true
				if t.Name == names.DefaultTierName {
					defaultIngress = true
				}
				activePolicies = append(activePolicies, policyIDsToStrings(policysets.PolicyNamePrefix, t.IngressPolicies)...)
			}
			if len(t.EgressPolicies) > 0 {
				anyEgress = true
				if t.Name == names.DefaultTierName {
					defaultEgress = true
				}
				activePolicies = append(activePolicies, policyIDsToStrings(policysets.PolicyNamePrefix, t.EgressPolicies)...)
			}
		}
		profilesApply := (!anyIngress || !defaultIngress) || (!anyEgress || !defaultEgress)

		if profilesApply && len(workload.ProfileIds) > 0 {
			activePolicies = append(activePolicies, profileIDsToStrings(policysets.ProfileNamePrefix, workload.ProfileIds)...)
		}

	Policies:
		for _, policyName := range activePolicies {
			for _, updatedPolicy := range updatedPolicies {
				if policyName == updatedPolicy {
					log.WithFields(log.Fields{"policyName": policyName, "endpointId": endpointId}).Info("Endpoint is being marked for policy refresh")
					m.pendingWlEpUpdates[endpointId] = workload
					break Policies
				}
			}
		}
	}
}

// ProcessIpSetUpdate is called when a IPSet has changed. The ipSetsManager will have already updated
// the IPSet itself, but the endpointManager is responsible for requesting all impacted policy sets
// to be updated and for marking all impacted endpoints as pending so that updated policies can be
// pushed to them.
func (m *endpointManager) ProcessIpSetUpdate(ipSetId string) {
	log.WithField("ipSetId", ipSetId).Debug("Requesting PolicySetsDataplane to process the IP set update")
	updatedPolicies := m.policysetsDataplane.ProcessIpSetUpdate(ipSetId)
	m.refreshPendingWlEpUpdates(updatedPolicies)
}

// ProcessPolicyProfileUpdate is called when a Policy or Profile has changed. The policySetsDataplane will have
// already updated the Policy or Profile itself, but the endpointManager is responsible for marking all
// impacted endpoints as pending so that updated policies can be pushed to them.
func (m *endpointManager) ProcessPolicyProfileUpdate(policySetId string) {
	// PolicySets updates will be done by policySetsDataplane on the update event.
	// Here we just need to refresh pendingWlEpUpdates.
	log.WithField("policySetId", policySetId).Debug("Refresh pendingWlEpUpdates")
	m.refreshPendingWlEpUpdates([]string{policySetId})
}

// CompleteDeferredWork will apply all pending updates by gathering the rules to be updated per
// endpoint and communicating them to hns. Note that CompleteDeferredWork is called during the
// second phase of the main dataplane driver loop, so all IPSet/Policy/Profile/Workload updates
// have already been processed by the various managers and we should now have a complete picture
// of the policy/rules to be applied for each pending endpoint.
func (m *endpointManager) CompleteDeferredWork() error {
	for id := range m.pendingIPSetUpdate.All() {
		m.ProcessIpSetUpdate(id)
		m.pendingIPSetUpdate.Discard(id)
		m.setPoliciesDirty = true
	}

	if m.pendingHostAddrs != nil {
		log.WithField("update", m.pendingHostAddrs).Debug("Pending host addrs update")
		// Defensive: sort before comparison.  We do this in the poll loop too but just in case we add another source of
		// updates later.
		sort.Strings(m.pendingHostAddrs)
		sort.Strings(m.hostAddrs)
		if !reflect.DeepEqual(m.pendingHostAddrs, m.hostAddrs) {
			log.WithField("newAddresses", m.pendingHostAddrs).Info(
				"Host interface addresses changed, updating host to workload rules.")
			m.hostAddrs = m.pendingHostAddrs
			m.markAllEndpointForRefresh()
		} else {
			log.Debug("No change to host addresses")
		}
		m.pendingHostAddrs = nil
	}

	hcnNetworks, err := m.syncDesiredSetPoliciesPreACL()
	if err != nil {
		log.WithError(err).Error("Failed to synchronize HCN SetPolicies prior to endpoint ACL apply")
		return err
	}

	m.passStart = time.Now()
	if len(m.pendingWlEpUpdates) > 0 {
		// HnsEndpointCache needs to be refreshed before endpoint manager processes any
		// WEP updates. This is because an IP address can be recycled and assigned to a
		// different endpoint since last time HnsEndpointCache been updated.
		_ = m.RefreshHnsEndpointCache(true)
	}

	// Loop through each pending update
	var missingEndpoints bool
	var mtuError error
	for id, workload := range m.pendingWlEpUpdates {
		logCxt := log.WithField("id", id)
		var endpointId string

		// A non-nil workload indicates this is a pending add or update operation
		if workload != nil {
			for _, ip := range workload.Ipv4Nets {
				var err error
				logCxt.WithField("ip", ip).Debug("Resolving workload ip to hns endpoint Id")
				endpointId, err = m.getHnsEndpointId(ip)
				if err == nil && endpointId != "" {
					break
				}
			}
			if endpointId == "" {
				// Try IPv6 addresses if IPv4 lookup failed.
				for _, ip := range workload.Ipv6Nets {
					var err error
					logCxt.WithField("ip", ip).Debug("Resolving workload IPv6 to hns endpoint Id")
					endpointId, err = m.getHnsEndpointId(ip)
					if err == nil && endpointId != "" {
						break
					}
				}
			}
			if endpointId == "" {
				// No attached HNS endpoint has this workload's address yet:
				// the CNI writes the workload endpoint before the container
				// attaches, and a dead sandbox leaves the workload without one
				// until kubelet recreates it. The workload stays pending until
				// its endpoint attaches or the datastore removes it; the other
				// pending workloads in this pass are still programmed.
				logCxt.Warn("Failed to look up HNS endpoint for workload")
				missingEndpoints = true
				continue
			}

			if m.ensureEndpointMTU != nil {
				if err := m.ensureEndpointMTU(endpointId); err != nil {
					logCxt.WithError(err).Warn("Deferring endpoint policy until MTU is verified")
					mtuError = errors.Join(mtuError, err)
					// Preserve initial ingress deny or existing rules and retain
					// this update. Other endpoints must still make progress.
					continue
				}
			}
			logCxt.Info("Processing endpoint add/update")

			// Figure out which tiers apply in the ingress/egress direction.  We skip any tiers that have no policies
			// that apply to this endpoint.  At this point we're working with policy names only.
			//
			// Also note whether the default tier has policies or not. If the
			// default tier does not have policies in a direction, then a profile should be added for that direction.
			var defaultTierIngressAppliesToEP bool
			var defaultTierEgressAppliesToEP bool
			var ingressRules, egressRules [][]*hns.ACLPolicy
			for _, t := range workload.Tiers {
				log.Debugf("windows workload %v, tiers: %v", workload.Name, t.Name)
				endOfTierDrop := (t.DefaultAction != string(v3.Pass))
				if len(t.IngressPolicies) > 0 {
					if t.Name == names.DefaultTierName {
						defaultTierIngressAppliesToEP = true
					}
					policyNames := policyIDsToStrings(policysets.PolicyNamePrefix, t.IngressPolicies)
					ingressRules = append(ingressRules, m.policysetsDataplane.GetPolicySetRules(policyNames, true, endOfTierDrop))
				}
				if len(t.EgressPolicies) > 0 {
					if t.Name == names.DefaultTierName {
						defaultTierEgressAppliesToEP = true
					}
					policyNames := policyIDsToStrings(policysets.PolicyNamePrefix, t.EgressPolicies)
					egressRules = append(egressRules, m.policysetsDataplane.GetPolicySetRules(policyNames, false, endOfTierDrop))
				}
			}
			log.Debugf("default tier has ingress policies: %v, egress policies: %v", defaultTierIngressAppliesToEP, defaultTierEgressAppliesToEP)

			// If _no_ policies apply at all, then we fall through to the profiles.  Otherwise, there's no way to get
			// from policies to profiles.
			if len(ingressRules) == 0 || !defaultTierIngressAppliesToEP {
				policyNames := profileIDsToStrings(policysets.ProfileNamePrefix, workload.ProfileIds)
				ingressRules = append(ingressRules, m.policysetsDataplane.GetPolicySetRules(policyNames, true, true))
			}

			if len(egressRules) == 0 || !defaultTierEgressAppliesToEP {
				policyNames := profileIDsToStrings(policysets.ProfileNamePrefix, workload.ProfileIds)
				egressRules = append(egressRules, m.policysetsDataplane.GetPolicySetRules(policyNames, false, true))
			}

			// Flatten any tiers.
			flatIngressRules := flattenTiers(ingressRules)
			flatEgressRules := flattenTiers(egressRules)

			if log.GetLevel() >= log.DebugLevel {
				for _, rule := range flatIngressRules {
					log.WithFields(log.Fields{"rule": rule}).Debug("ingress rules after flattening")
				}
				for _, rule := range flatEgressRules {
					log.WithFields(log.Fields{"rule": rule}).Debug("egress rules after flattening")
				}
			}

			// Make sure priorities are ascending.
			rewritePriorities(flatIngressRules, policysets.PolicyRuleMaxPriority)
			rewritePriorities(flatEgressRules, policysets.PolicyRuleMaxPriority)

			// Finally, add default allow rule with a host-scope to allow traffic through
			// the host windows firewall. Required by l2bridge network.
			// We need to add host rules after priority is rewritten because the value of the priority
			// for a host rule depends on AclNoHostRulePriority feature support.
			flatIngressRules = append(flatIngressRules, m.policysetsDataplane.NewHostRule(true))
			flatEgressRules = append(flatEgressRules, m.policysetsDataplane.NewHostRule(false))

			rules := m.getHnsPolicyRules(id, endpointId, flatIngressRules, flatEgressRules)
			// Check if the rules have already been applied.
			rulesApplied, ok := m.activeWlACLPolicies[id]
			if !ok || m.activeHnsEndpointIds[id] != endpointId || !reflect.DeepEqual(rules, rulesApplied) {
				// Apply updated rules to the endpoint.
				err := m.applyRules(id, endpointId, rules)
				if err != nil {
					// Failed to apply, this will be rescheduled and retried
					log.WithError(err).Error("Failed to apply rules update")
					return err
				}

				m.activeWlACLPolicies[id] = rules
				m.activeHnsEndpointIds[id] = endpointId
			} else {
				logCxt := log.WithFields(log.Fields{"id": id, "endpointId": endpointId})
				logCxt.Debug("No new rules applied to the endpoint")
			}
			// Publish applied workload state only after HNS accepts its policies.
			m.activeWlEndpoints[id] = workload
			delete(m.pendingWlEpUpdates, id)
		} else {
			// For now, we don't need to do anything. As the endpoint is being removed, HNS will automatically
			// handle the removal of any associated policies from the dataplane for us
			logCxt.Info("Processing endpoint removal")
			delete(m.activeWlEndpoints, id)
			delete(m.activeWlACLPolicies, id)
			delete(m.activeHnsEndpointIds, id)
			delete(m.pendingWlEpUpdates, id)
		}
	}

	if missingEndpoints {
		log.Warn("Failed to look up one or more HNS endpoints; will schedule a retry")
		if mtuError != nil {
			return errors.Join(ErrUnknownEndpoint, mtuError)
		}
		return ErrUnknownEndpoint
	}
	if mtuError != nil {
		return mtuError
	}

	if err := m.cleanupOrphanSetPoliciesPostACL(hcnNetworks); err != nil {
		log.WithError(err).Error("Failed to remove unreferenced HCN SetPolicies")
		return err
	}

	return nil
}

// extractUnicastAddrs examines the raw input addresses and returns any unicast IPv4 or IPv6 addresses found.
func extractUnicastAddrs(addrs []net.Addr) []string {
	var ips []string

	for _, a := range addrs {
		var ip net.IP

		switch a := a.(type) {
		case *net.IPNet:
			ip = a.IP
		case *net.IPAddr:
			ip = a.IP
		}

		if ip == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
			continue
		}
		if ip.To4() != nil {
			ips = append(ips, ip.String()+"/32")
		} else {
			ips = append(ips, ip.String()+"/128")
		}
	}

	return ips
}

// extractIPv4UnicastAddrs returns only IPv4 unicast addresses.  This is used
// for the host-to-endpoint ACL rule to keep the HNS policy payload small.
// Including IPv6 addresses (which are 39 chars each plus /128) can cause
// ERROR_BUFFER_OVERFLOW when HNS applies the policies.
func extractIPv4UnicastAddrs(addrs []net.Addr) []string {
	var ips []string

	for _, a := range addrs {
		var ip net.IP

		switch a := a.(type) {
		case *net.IPNet:
			ip = a.IP
		case *net.IPAddr:
			ip = a.IP
		}

		if ip == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
			continue
		}
		if ip.To4() != nil {
			ips = append(ips, ip.String()+"/32")
		}
	}

	return ips
}

// markAllEndpointForRefresh queues a pending update for each endpoint that doesn't already have one.
func (m *endpointManager) markAllEndpointForRefresh() {
	for k, v := range m.activeWlEndpoints {
		if _, ok := m.pendingWlEpUpdates[k]; ok {
			// Endpoint already has a pending update, make sure we don't overwrite it.
			continue
		}
		m.pendingWlEpUpdates[k] = v
	}
}

// getHnsPolicyRules gathers all of the rules for the specified policies.
func (m *endpointManager) getHnsPolicyRules(workloadId types.WorkloadEndpointID, endpointId string, inboundRules, outboundRules []*hns.ACLPolicy) []*hns.ACLPolicy {
	rules := make([]*hns.ACLPolicy, 0, len(inboundRules)+len(outboundRules)+1)

	nodeRules := m.nodeToEndpointRules()
	if len(nodeRules) > 0 {
		log.WithField("hostAddrs", m.hostAddrs).Debug("Adding node->endpoint allow rules")
		rules = append(rules, nodeRules...)
	}
	rules = append(rules, inboundRules...)
	rules = append(rules, outboundRules...)

	return rules
}

// applyRules sends policy rules to hns as an endpoint policy update (this actually applies the rules to the dataplane).
func (m *endpointManager) applyRules(workloadId types.WorkloadEndpointID, endpointId string, rules []*hns.ACLPolicy) error {
	logCxt := log.WithFields(log.Fields{"id": workloadId, "endpointId": endpointId})
	logCxt.Info("Applying endpoint rules")

	if len(rules) > 0 {
		if log.GetLevel() >= log.DebugLevel {
			for _, rule := range rules {
				logCxt.WithField("rule", rule).Debug("Complete set of rules to be applied")
			}
		}
	} else {
		logCxt.Info("No policies/profiles were specified, all rules will be removed from this endpoint")
	}

	logCxt.Debug("Sending request to hns to apply the rules")

	if err := m.hns.ApplyACLPolicy(endpointId, rules...); err != nil {
		logCxt.WithError(err).Warning("Failed to apply rules. This operation will be retried.")
		return ErrUpdateFailed
	}

	return nil
}

// nodeToEndpointRules creates HNS rules that allow traffic from the node's IPs to the endpoint.
// IPv4 and IPv6 addresses are put in separate rules to keep each rule's RemoteAddresses
// short enough for the HNS API buffer.
func (m *endpointManager) nodeToEndpointRules() []*hns.ACLPolicy {
	if len(m.hostAddrs) == 0 {
		log.Warn("Didn't detect any IPs on the host; host-to-pod traffic may be blocked.")
		return nil
	}
	var rules []*hns.ACLPolicy

	// m.hostAddrs contains only IPv4 addresses (from the polling loop).
	// Build the IPv4 ACL rule from those.
	if len(m.hostAddrs) > 0 {
		rule := m.policysetsDataplane.NewRule(true, policysets.HostToEndpointRulePriority)
		rule.Action = hns.Allow
		rule.RemoteAddresses = strings.Join(m.hostAddrs, ",")
		rule.Id = "allow-host-to-endpoint"
		rules = append(rules, rule)
	}

	// Fetch IPv6 addresses at rule-build time via the injectable function.
	// This avoids triggering markAllEndpointForRefresh() when IPv6
	// addresses change (SLAAC, new vSwitch endpoints), which would
	// reprogram HNS ACLs on every existing pod.
	ipv6Addrs := m.excludeWorkloadIPv6Addrs(m.getIPv6Addrs())
	if len(ipv6Addrs) > 0 {
		rule := m.policysetsDataplane.NewRule(true, policysets.HostToEndpointRulePriority)
		rule.Action = hns.Allow
		rule.RemoteAddresses = strings.Join(ipv6Addrs, ",")
		rule.Id = "allow-host-to-endpoint-v6"
		rules = append(rules, rule)
	}

	return rules
}

// A workload address must never acquire the host's higher-priority allow rule,
// even if Windows also reports it in the host interface snapshot. Keep active
// addresses excluded until their removal is applied, and include pending
// updates so a newly created pod cannot temporarily inherit a host exemption.
func (m *endpointManager) excludeWorkloadIPv6Addrs(addrs []string) []string {
	workloadIPs := set.New[string]()
	for _, workloads := range []map[types.WorkloadEndpointID]*proto.WorkloadEndpoint{m.activeWlEndpoints, m.pendingWlEpUpdates} {
		for _, workload := range workloads {
			if workload != nil {
				for _, addr := range workload.Ipv6Nets {
					workloadIPs.Add(canonicalAddress(addr))
				}
			}
		}
	}
	var hosts []string
	for _, addr := range addrs {
		if !workloadIPs.Contains(canonicalAddress(addr)) {
			hosts = append(hosts, addr)
		}
	}
	return hosts
}

func canonicalAddress(addr string) string {
	if ip, _, err := net.ParseCIDR(addr); err == nil {
		return ip.String()
	}
	if ip := net.ParseIP(addr); ip != nil {
		return ip.String()
	}
	return addr
}

// Repair only rules that previously mistook the newly observed workload for
// the host. Refreshing every endpoint on pod creation resets unrelated TCP
// connections on HNS, so ordinary IPv6 interface churn remains a no-op.
func (m *endpointManager) refreshWorkloadHostExemptions(workload *proto.WorkloadEndpoint) {
	if workload == nil || len(workload.Ipv6Nets) == 0 {
		return
	}
	workloadIPs := set.New[string]()
	for _, addr := range workload.Ipv6Nets {
		workloadIPs.Add(canonicalAddress(addr))
	}
	for id, rules := range m.activeWlACLPolicies {
		if _, pending := m.pendingWlEpUpdates[id]; pending {
			continue
		}
		for _, rule := range rules {
			if rule.Id != "allow-host-to-endpoint-v6" {
				continue
			}
			for _, addr := range strings.Split(rule.RemoteAddresses, ",") {
				if workloadIPs.Contains(canonicalAddress(addr)) {
					if active := m.activeWlEndpoints[id]; active != nil {
						m.pendingWlEpUpdates[id] = active
					}
					break
				}
			}
		}
	}
}

// getCurrentIPv6Addrs returns the current global unicast IPv6 addresses on
// the host.  Called at rule-build time so the ACL is always up-to-date
// without requiring the polling loop to track IPv6 (which would cause
// unnecessary full-endpoint reprograms).
func (m *endpointManager) getCurrentIPv6Addrs() []string {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		log.WithError(err).Warn("Failed to get interface addresses for IPv6 ACL")
		return nil
	}
	var ipv6s []string
	for _, a := range addrs {
		var ip net.IP
		switch a := a.(type) {
		case *net.IPNet:
			ip = a.IP
		case *net.IPAddr:
			ip = a.IP
		}
		if ip == nil || ip.To4() != nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() {
			continue
		}
		ipv6s = append(ipv6s, ip.String()+"/128")
	}
	return ipv6s
}

// getHnsEndpointId retrieves the hns endpoint id for the given ip address. First, a cache lookup
// is performed. If no entry is found in the cache, then we will attempt to refresh the cache. If
// the id is still not found, we fail and let the caller implement any needed retry/backoff logic.
func (m *endpointManager) getHnsEndpointId(ip string) (string, error) {
	// A cache already listed during this pass is current; listing again for
	// each waiting address would cost one HNS query per workload per pass.
	allowRefresh := m.passStart.IsZero() || !m.lastCacheUpdate.After(m.passStart)
	for {
		// First check the endpoint cache
		id, ok := m.addressToEndpointId[ip]
		if ok {
			log.WithFields(log.Fields{"ip": ip, "id": id}).Info("Resolved hns endpoint id")
			return id, nil
		}

		if allowRefresh {
			// No cached entry was found, force refresh the cache and check again
			log.WithField("ip", ip).Debug("Cache miss, requesting a cache refresh")
			allowRefresh = false
			_ = m.RefreshHnsEndpointCache(true)
			continue
		}
		break
	}

	log.WithField("ip", ip).Info("Could not resolve hns endpoint id")
	return "", ErrUnknownEndpoint
}

// profileIDsToStrings converts a list of profile names to their string representation with prefix.
func profileIDsToStrings(prefix string, in []string) (out []string) {
	for _, s := range in {
		out = append(out, profileIDToString(prefix, s))
	}
	return
}

func profileIDToString(prefix string, name string) string {
	return fmt.Sprintf("%s%s", prefix, name)
}

// policyIDsToStrings converts a list of PolicyID to their string representation with prefix.
func policyIDsToStrings(prefix string, in []*proto.PolicyID) []string {
	var out []string
	for _, id := range in {
		out = append(out, policyIDToString(prefix, id))
	}
	return out
}

func policyIDToString(prefix string, id *proto.PolicyID) string {
	if id.Namespace != "" {
		return fmt.Sprintf("%s%s/%s/%s", prefix, id.Kind, id.Namespace, id.Name)
	}
	return fmt.Sprintf("%s%s/%s", prefix, id.Kind, id.Name)
}

// loopPollingForInterfaceAddrs periodically checks the IPv4 addresses on the
// host and sends updates on the channel when they change.
//
// Only IPv4 addresses are tracked for change detection.  IPv6 addresses
// (SLAAC, privacy extensions) fluctuate when HNS creates new vSwitch
// endpoints for pods.  If IPv6 were included, every pod creation would
// trigger markAllEndpointForRefresh(), which reprograms HNS ACLs on every
// existing pod and causes TCP RSTs (a known HNS limitation documented at
// docs.tigera.io/calico/latest/getting-started/kubernetes/windows-calico/limitations).
//
// IPv6 addresses are still included in the host-to-endpoint ACL rules via
// nodeToEndpointRules(), which fetches them at rule-build time.
func loopPollingForInterfaceAddrs(c chan []string) {
	var lastSortedUpdate []string
	for range time.NewTicker(10 * time.Second).C {
		addrs, err := net.InterfaceAddrs()
		if err != nil {
			log.WithError(err).Panic("Failed to get host interface addresses")
		}

		ipv4s := extractIPv4UnicastAddrs(addrs)
		sort.Strings(ipv4s)

		if reflect.DeepEqual(lastSortedUpdate, ipv4s) {
			continue
		}

		log.WithField("update", ipv4s).Debug("Interface addresses updated.")
		c <- ipv4s
	}
}
