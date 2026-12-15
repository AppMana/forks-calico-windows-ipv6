// Copyright (c) 2019-2026 Tigera, Inc. All rights reserved.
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

// This package re-exports the HCN API as a struct so that it can be shimmed and UTs can run on Linux.
package hcn

import realhcn "github.com/Microsoft/hcsshim/hcn"

type API struct{}

type HostComputeNetwork = realhcn.HostComputeNetwork
type RemoteSubnetRoutePolicySetting = realhcn.RemoteSubnetRoutePolicySetting
type PolicyNetworkRequest = realhcn.PolicyNetworkRequest
type NetworkPolicy = realhcn.NetworkPolicy
type NetworkPolicyType = realhcn.NetworkPolicyType
type SetPolicySetting = realhcn.SetPolicySetting
type SetPolicyType = realhcn.SetPolicyType
type ModifyNetworkSettingRequest = realhcn.ModifyNetworkSettingRequest
type NetworkResourceType = realhcn.NetworkResourceType
type RequestType = realhcn.RequestType

const (
	RemoteSubnetRoute        = realhcn.RemoteSubnetRoute
	SetPolicy                = realhcn.SetPolicy
	SetPolicyTypeIpSet       = realhcn.SetPolicyTypeIpSet
	SetPolicyTypeNestedIpSet = realhcn.SetPolicyTypeNestedIpSet
)

var (
	NetworkResourceTypePolicy = realhcn.NetworkResourceTypePolicy
	RequestTypeAdd            = realhcn.RequestTypeAdd
	RequestTypeRemove         = realhcn.RequestTypeRemove
	RequestTypeUpdate         = realhcn.RequestTypeUpdate
)

func (API) ListNetworks() ([]HostComputeNetwork, error) {
	return realhcn.ListNetworks()
}

func (API) SetPolicySupported() error {
	return realhcn.SetPolicySupported()
}

func (API) ModifyNetworkSettings(network *HostComputeNetwork, request *ModifyNetworkSettingRequest) error {
	return network.ModifyNetworkSettings(request)
}
