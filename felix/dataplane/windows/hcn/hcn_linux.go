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

// Dummy version of the HCN API for compilation on Linux.
package hcn

import (
	"encoding/json"
	"errors"
	"fmt"
	"reflect"

	"github.com/davecgh/go-spew/spew"
	"github.com/sirupsen/logrus"
)

type API struct{}

type HostComputeNetwork struct {
	// Back pointer back to the original copy of this object. Since we get returned by
	// slice of structs we need some way to update the original data.
	Ptr *HostComputeNetwork

	Id       string
	Name     string
	Type     NetworkType
	Policies []NetworkPolicy
	Err      error
}

func (network *HostComputeNetwork) target() *HostComputeNetwork {
	if network.Ptr != nil {
		return network.Ptr
	}
	return network
}

func (network *HostComputeNetwork) RemovePolicy(request PolicyNetworkRequest) error {
	if network.Err != nil {
		return network.Err
	}
	t := network.target()
	updatedPols := t.Policies[:0]

outer:
	for _, p := range t.Policies {
		for _, p2 := range request.Policies {
			logrus.Infof("Comparing\n%s\nagainst\n%s", spew.Sdump(p), spew.Sdump(p2))
			if reflect.DeepEqual(p, p2) {
				logrus.Info("Match!")
				continue outer
			}
		}
		updatedPols = append(updatedPols, p)
	}
	t.Policies = updatedPols

	return nil
}

func (network *HostComputeNetwork) AddPolicy(request PolicyNetworkRequest) error {
	if network.Err != nil {
		return network.Err
	}
	t := network.target()
	t.Policies = append(t.Policies, request.Policies...)
	return nil
}

func (network *HostComputeNetwork) ModifyNetworkSettings(request *ModifyNetworkSettingRequest) error {
	if network.Err != nil {
		return network.Err
	}
	if request == nil || request.ResourceType != NetworkResourceTypePolicy {
		return fmt.Errorf("unsupported network resource type: %v", request)
	}
	var polReq PolicyNetworkRequest
	if err := json.Unmarshal(request.Settings, &polReq); err != nil {
		return err
	}
	t := network.target()
	findSetIndex := func(id string) int {
		for i, existing := range t.Policies {
			if existing.Type != SetPolicy {
				continue
			}
			var s SetPolicySetting
			if json.Unmarshal(existing.Settings, &s) == nil && s.Id == id {
				return i
			}
		}
		return -1
	}
	for _, p := range polReq.Policies {
		if p.Type != SetPolicy {
			switch request.RequestType {
			case RequestTypeAdd:
				t.Policies = append(t.Policies, p)
			case RequestTypeRemove:
				if err := network.RemovePolicy(PolicyNetworkRequest{Policies: []NetworkPolicy{p}}); err != nil {
					return err
				}
			default:
				return fmt.Errorf("unsupported request type %s for policy %s", request.RequestType, p.Type)
			}
			continue
		}
		var s SetPolicySetting
		if err := json.Unmarshal(p.Settings, &s); err != nil {
			return err
		}
		if s.Id == "" || s.Type == "" {
			return fmt.Errorf("invalid SetPolicySetting: %+v", s)
		}
		idx := findSetIndex(s.Id)
		switch request.RequestType {
		case RequestTypeAdd:
			if idx >= 0 {
				return fmt.Errorf("SetPolicy %s already exists", s.Id)
			}
			t.Policies = append(t.Policies, p)
		case RequestTypeUpdate:
			if idx < 0 {
				return fmt.Errorf("SetPolicy %s does not exist for update", s.Id)
			}
			t.Policies[idx] = p
		case RequestTypeRemove:
			if idx < 0 {
				return fmt.Errorf("SetPolicy %s does not exist for remove", s.Id)
			}
			t.Policies = append(t.Policies[:idx], t.Policies[idx+1:]...)
		default:
			return fmt.Errorf("unsupported SetPolicy RequestType %q", request.RequestType)
		}
	}
	return nil
}

type NetworkType string

type RemoteSubnetRoutePolicySetting struct {
	DestinationPrefix           string
	IsolationId                 uint16
	ProviderAddress             string
	DistributedRouterMacAddress string
}

type PolicyNetworkRequest struct {
	Policies []NetworkPolicy
}

// NetworkPolicy is a collection of Policy settings for a Network.
type NetworkPolicy struct {
	Type     NetworkPolicyType
	Settings json.RawMessage
}

// NetworkPolicyType are the potential Policies that apply to Networks.
type NetworkPolicyType string

type SetPolicyType string

type SetPolicySetting struct {
	Id     string
	Name   string
	Type   SetPolicyType `json:"PolicyType"`
	Values string
}

type NetworkResourceType string

type RequestType string

type ModifyNetworkSettingRequest struct {
	ResourceType NetworkResourceType `json:",omitempty"`
	RequestType  RequestType         `json:",omitempty"`
	Settings     json.RawMessage     `json:",omitempty"`
}

const (
	RemoteSubnetRoute         NetworkPolicyType   = "RemoteSubnetRoute"
	SetPolicy                 NetworkPolicyType   = "SetPolicy"
	SetPolicyTypeIpSet        SetPolicyType       = "IPSET"
	SetPolicyTypeNestedIpSet  SetPolicyType       = "NESTEDIPSET"
	NetworkResourceTypePolicy NetworkResourceType = "Policy"
	RequestTypeAdd            RequestType         = "Add"
	RequestTypeRemove         RequestType         = "Remove"
	RequestTypeUpdate         RequestType         = "Update"
)

func (API) ListNetworks() ([]HostComputeNetwork, error) {
	return nil, nil
}

func (API) SetPolicySupported() error {
	return errors.New("HCN SetPolicy not supported on Linux")
}

func (API) ModifyNetworkSettings(network *HostComputeNetwork, request *ModifyNetworkSettingRequest) error {
	return network.ModifyNetworkSettings(request)
}
