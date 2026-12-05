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
	"path/filepath"
	"strings"
	"testing"

	"github.com/projectcalico/calico/libcalico-go/lib/winutils"
)

// mockHNSEndpointAPI simulates HNS endpoint operations for testing.
type mockHNSEndpointAPI struct {
	endpoints      map[string]*HNSEndpointInfo
	createCalls    int
	deleteCalls    int
	attachCalls    int
	lastCreateJSON string
	// attachErrors fail the next HostAttach calls in order.
	attachErrors []error
	// local holds pod endpoints by network; namespaces lists live namespaces.
	local      map[string][]*HNSEndpointInfo
	namespaces map[string]bool
	listErr    error
}

func newMockHNSEndpointAPI() *mockHNSEndpointAPI {
	return &mockHNSEndpointAPI{endpoints: make(map[string]*HNSEndpointInfo)}
}

func (m *mockHNSEndpointAPI) GetByName(name string) (*HNSEndpointInfo, error) {
	ep, ok := m.endpoints[name]
	if !ok {
		return nil, fmt.Errorf("not found")
	}
	return ep, nil
}

func (m *mockHNSEndpointAPI) Delete(endpoint *HNSEndpointInfo) error {
	m.deleteCalls++
	delete(m.endpoints, endpoint.Name)
	return nil
}

func (m *mockHNSEndpointAPI) Create(jsonRequest string) (*HNSEndpointInfo, error) {
	m.createCalls++
	m.lastCreateJSON = jsonRequest

	var req map[string]interface{}
	_ = json.Unmarshal([]byte(jsonRequest), &req)

	ep := &HNSEndpointInfo{
		Id:             fmt.Sprintf("mock-ep-id-%d", m.createCalls),
		Name:           req["Name"].(string),
		VirtualNetwork: req["VirtualNetwork"].(string),
		IPAddress:      net.ParseIP(req["IPAddress"].(string)),
	}
	m.endpoints[ep.Name] = ep
	return ep, nil
}

func (m *mockHNSEndpointAPI) LocalEndpoints(networkID string) ([]*HNSEndpointInfo, error) {
	if m.listErr != nil {
		return nil, m.listErr
	}
	var out []*HNSEndpointInfo
	for _, ep := range m.endpoints {
		if strings.EqualFold(ep.VirtualNetwork, networkID) {
			out = append(out, ep)
		}
	}
	for network, eps := range m.local {
		if strings.EqualFold(network, networkID) {
			out = append(out, eps...)
		}
	}
	return out, nil
}

func (m *mockHNSEndpointAPI) NamespaceExists(namespaceID string) (bool, error) {
	return m.namespaces[namespaceID], nil
}

func (m *mockHNSEndpointAPI) HostAttach(endpoint *HNSEndpointInfo, compartmentID uint16) error {
	m.attachCalls++
	if len(m.attachErrors) > 0 {
		err := m.attachErrors[0]
		m.attachErrors = m.attachErrors[1:]
		return err
	}
	endpoint.State = 3
	return nil
}

func TestCreateAndAttachHostEP_IPv4Only_NoIPv6Address(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ep == nil {
		t.Fatal("expected endpoint to be created")
	}
	if mock.createCalls != 1 {
		t.Errorf("expected 1 create call, got %d", mock.createCalls)
	}
	if strings.Contains(mock.lastCreateJSON, "IPv6Address") {
		t.Errorf("expected no IPv6Address in JSON for IPv4-only network, got: %s", mock.lastCreateJSON)
	}
}

func TestCreateAndAttachHostEP_DualStack_SetsIPv6Address(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
			{AddressPrefix: "2001:db8::/122", GatewayAddress: "2001:db8::1"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ep == nil {
		t.Fatal("expected endpoint to be created")
	}
	if mock.createCalls != 1 {
		t.Errorf("expected 1 create call, got %d", mock.createCalls)
	}
	if !strings.Contains(mock.lastCreateJSON, `"IPv6Address"`) {
		t.Errorf("expected IPv6Address in JSON for dual-stack network, got: %s", mock.lastCreateJSON)
	}
	if !strings.Contains(mock.lastCreateJSON, "2001:db8::2") {
		t.Errorf("expected IPv6Address to be 2001:db8::2, got: %s", mock.lastCreateJSON)
	}
}

func TestCreateAndAttachHostEP_DualStack_IPv6AddressIsSecondInBlock(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
			{AddressPrefix: "2001:db8::40/122", GatewayAddress: "2001:db8::41"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	_, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !strings.Contains(mock.lastCreateJSON, "2001:db8::42") {
		t.Errorf("expected IPv6Address to be 2001:db8::42, got: %s", mock.lastCreateJSON)
	}
}

func TestCreateAndAttachHostEP_ExistingMatchingIP_Reused(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	mock.endpoints["Calico_ep"] = &HNSEndpointInfo{
		Id:             "existing-ep-id",
		Name:           "Calico_ep",
		IPAddress:      net.ParseIP("10.3.16.2"),
		VirtualNetwork: "net-1",
		State:          3,
	}

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ep == nil {
		t.Fatal("expected endpoint to be returned")
	}
	if ep.Id != "existing-ep-id" {
		t.Errorf("expected existing endpoint to be reused, got new ID: %s", ep.Id)
	}
	if mock.createCalls != 0 {
		t.Errorf("expected 0 create calls (reuse existing), got %d", mock.createCalls)
	}
	if mock.deleteCalls != 0 {
		t.Errorf("expected 0 delete calls, got %d", mock.deleteCalls)
	}
	if mock.attachCalls != 0 {
		t.Errorf("expected 0 attach calls (existing matches), got %d", mock.attachCalls)
	}
}

func TestCreateAndAttachHostEP_ExistingWrongIP_DeletedAndRecreated(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	mock.endpoints["Calico_ep"] = &HNSEndpointInfo{
		Id:             "stale-ep-id",
		Name:           "Calico_ep",
		IPAddress:      net.ParseIP("10.3.16.99"),
		VirtualNetwork: "net-1",
	}

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ep == nil {
		t.Fatal("expected new endpoint to be created")
	}
	if mock.deleteCalls != 1 {
		t.Errorf("expected 1 delete call for stale endpoint, got %d", mock.deleteCalls)
	}
	if mock.createCalls != 1 {
		t.Errorf("expected 1 create call for new endpoint, got %d", mock.createCalls)
	}
	if !strings.Contains(mock.lastCreateJSON, "10.3.16.2") {
		t.Errorf("expected new endpoint IP to be 10.3.16.2, got: %s", mock.lastCreateJSON)
	}
}

func TestCreateAndAttachHostEP_ExistingWrongIP_DualStack_RecreatedWithIPv6(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
			{AddressPrefix: "2001:db8::/122", GatewayAddress: "2001:db8::1"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	mock.endpoints["Calico_ep"] = &HNSEndpointInfo{
		Id:             "stale-ep-id",
		Name:           "Calico_ep",
		IPAddress:      net.ParseIP("10.3.16.99"),
		VirtualNetwork: "net-1",
	}

	_, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if mock.deleteCalls != 1 {
		t.Errorf("expected 1 delete call for stale endpoint, got %d", mock.deleteCalls)
	}
	if mock.createCalls != 1 {
		t.Errorf("expected 1 create call, got %d", mock.createCalls)
	}
	if !strings.Contains(mock.lastCreateJSON, "2001:db8::2") {
		t.Errorf("expected recreated endpoint to include IPv6Address 2001:db8::2, got: %s", mock.lastCreateJSON)
	}
}

func TestCreateAndAttachHostEP_NewEndpoint_AttachedToHost(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	network := &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
		},
	}
	subV4 := mustParseCIDR("10.3.16.0/26")

	_, err := createAndAttachHostEPWithAPI("Calico_ep", network, subV4, testLogger(), mock)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if mock.attachCalls != 1 {
		t.Errorf("expected 1 attach call for new endpoint, got %d", mock.attachCalls)
	}
}

func hostEndpointTestNetwork() *HNSNetworkInfo {
	return &HNSNetworkInfo{
		Id:   "net-1",
		Name: "Calico",
		Type: "L2Bridge",
		Subnets: []HNSSubnet{
			{AddressPrefix: "10.3.16.0/26", GatewayAddress: "10.3.16.1"},
		},
	}
}

// An interruption between Create and HostAttach leaves an endpoint with the
// right address and network that has no host vNIC. Reusing it without
// attaching means no interface ever carries the management IP.
func TestCreateAndAttachHostEP_ExistingCreatedButUnattached_IsAttached(t *testing.T) {
	// 1 is Created (never attached); 4 is Detached.
	for _, state := range []uint16{1, 4} {
		mock := newMockHNSEndpointAPI()
		mock.endpoints["Calico_ep"] = &HNSEndpointInfo{
			Id:             "existing-ep-id",
			Name:           "Calico_ep",
			IPAddress:      net.ParseIP("10.3.16.2"),
			VirtualNetwork: "NET-1",
			State:          state,
		}

		ep, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
		if err != nil {
			t.Fatalf("state %d: unexpected error: %v", state, err)
		}
		if ep == nil || ep.Id != "existing-ep-id" {
			t.Fatalf("state %d: expected the existing endpoint to be reused, got %+v", state, ep)
		}
		if mock.attachCalls != 1 {
			t.Errorf("state %d: expected 1 attach call for an unattached endpoint, got %d", state, mock.attachCalls)
		}
		if mock.createCalls != 0 || mock.deleteCalls != 0 {
			t.Errorf("state %d: expected no recreate, got %d creates and %d deletes", state, mock.createCalls, mock.deleteCalls)
		}
	}
}

func TestCreateAndAttachHostEP_ExistingAttached_NotReattached(t *testing.T) {
	for _, state := range []uint16{2, 3} {
		mock := newMockHNSEndpointAPI()
		mock.endpoints["Calico_ep"] = &HNSEndpointInfo{
			Id:             "existing-ep-id",
			Name:           "Calico_ep",
			IPAddress:      net.ParseIP("10.3.16.2"),
			VirtualNetwork: "net-1",
			State:          state,
		}
		if _, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock); err != nil {
			t.Fatalf("state %d: unexpected error: %v", state, err)
		}
		if mock.attachCalls != 0 || mock.createCalls != 0 || mock.deleteCalls != 0 {
			t.Errorf("state %d: expected no changes, got %d attaches, %d creates, %d deletes",
				state, mock.attachCalls, mock.createCalls, mock.deleteCalls)
		}
	}
}

func TestCreateAndAttachHostEP_UnattachedEndpointThatCannotAttach_IsRecreated(t *testing.T) {
	for _, state := range []uint16{0, 1, 4, 5, 6} {
		mock := newMockHNSEndpointAPI()
		mock.endpoints["Calico_ep"] = &HNSEndpointInfo{
			Id:             "existing-ep-id",
			Name:           "Calico_ep",
			IPAddress:      net.ParseIP("10.3.16.2"),
			VirtualNetwork: "net-1",
			State:          state,
		}
		mock.attachErrors = []error{fmt.Errorf("attach rejected")}

		ep, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
		if err != nil {
			t.Fatalf("state %d: unexpected error: %v", state, err)
		}
		if ep == nil || ep.Id == "existing-ep-id" {
			t.Fatalf("state %d: expected a recreated endpoint, got %+v", state, ep)
		}
		if mock.deleteCalls != 1 || mock.createCalls != 1 || mock.attachCalls != 2 {
			t.Errorf("state %d: expected 1 delete, 1 create, 2 attaches, got %d, %d, %d",
				state, mock.deleteCalls, mock.createCalls, mock.attachCalls)
		}
	}
}

func TestCreateAndAttachHostEP_NewEndpointAttachFailure_Fails(t *testing.T) {
	mock := newMockHNSEndpointAPI()
	mock.attachErrors = []error{fmt.Errorf("attach rejected")}

	if _, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock); err == nil {
		t.Fatal("expected a failed attach of a new endpoint to fail")
	}
	if mock.createCalls != 1 || mock.attachCalls != 1 {
		t.Errorf("expected 1 create and 1 attach, got %d and %d", mock.createCalls, mock.attachCalls)
	}
}

func useTempHostEndpointRefusal(t *testing.T) {
	t.Helper()
	old := winutils.HostEndpointRefusalPath
	winutils.HostEndpointRefusalPath = filepath.Join(t.TempDir(), "host-endpoint-replacement-refused.json")
	t.Cleanup(func() { winutils.HostEndpointRefusalPath = old })
}

func readHostEndpointRefusal(t *testing.T) *winutils.HostEndpointRefusal {
	t.Helper()
	r, err := winutils.ReadHostEndpointRefusal()
	if err != nil {
		t.Fatal(err)
	}
	return r
}

// livePodMock has a host endpoint plus one pod endpoint whose namespace exists
// (a running pod) and one whose namespace is gone (a sandbox that did not
// survive a reboot or teardown).
func livePodMock(hostEP *HNSEndpointInfo, livePods bool) *mockHNSEndpointAPI {
	mock := newMockHNSEndpointAPI()
	mock.endpoints[hostEP.Name] = hostEP
	mock.local = map[string][]*HNSEndpointInfo{
		hostEP.VirtualNetwork: {{Id: "dead-pod-ep", Name: "dead_Calico", VirtualNetwork: hostEP.VirtualNetwork, State: 3, NamespaceID: "gone-ns"}},
	}
	mock.namespaces = map[string]bool{}
	if livePods {
		mock.local[hostEP.VirtualNetwork] = append(mock.local[hostEP.VirtualNetwork],
			&HNSEndpointInfo{Id: "live-pod-ep", Name: "live_Calico", VirtualNetwork: hostEP.VirtualNetwork, State: 3, NamespaceID: "live-ns"})
		mock.namespaces["live-ns"] = true
	}
	return mock
}

// Replacing the attached host endpoint under running pods leaves their host
// neighbor stuck and only a new sandbox recovers them. A wrong address on the
// same network must be refused, recorded and surfaced instead.
func TestCreateAndAttachHostEP_StaleIPOnSameNetworkWithLivePods_Refused(t *testing.T) {
	useTempHostEndpointRefusal(t)
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.16.66"), VirtualNetwork: "net-1", State: 2}, true)

	_, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
	var refused *HostEndpointReplacementRefusedError
	if !errors.As(err, &refused) {
		t.Fatalf("expected a refusal, got %v", err)
	}
	if mock.deleteCalls != 0 || mock.createCalls != 0 {
		t.Fatalf("live pods' host endpoint was replaced: %d deletes, %d creates", mock.deleteCalls, mock.createCalls)
	}
	if len(refused.LiveEndpoints) != 1 || refused.LiveEndpoints[0] != "live_Calico" {
		t.Fatalf("only pods attached to live namespaces count, got %v", refused.LiveEndpoints)
	}
	if r := readHostEndpointRefusal(t); r == nil || r.ID != "host-ep" || len(r.LiveEndpoints) != 1 {
		t.Fatalf("refusal must be recorded for readiness and the Node Event, got %+v", r)
	}
}

func TestCreateAndAttachHostEP_StaleIPWithOnlyDeadNamespaces_Replaced(t *testing.T) {
	useTempHostEndpointRefusal(t)
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.16.66"), VirtualNetwork: "net-1", State: 2}, false)

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
	if err != nil {
		t.Fatalf("endpoints whose namespace is gone carry no traffic and must not block replacement: %v", err)
	}
	if ep == nil || !ep.IPAddress.Equal(net.ParseIP("10.3.16.2")) || mock.deleteCalls != 1 {
		t.Fatalf("expected replacement, got %+v with %d deletes", ep, mock.deleteCalls)
	}
	if r := readHostEndpointRefusal(t); r != nil {
		t.Fatalf("no refusal expected, got %+v", r)
	}
}

// A real subnet change recreates the HNS network first (networkSubnetsNeedRecreate),
// which replaces every endpoint. The old host endpoint then belongs to the old
// network, whose pods are gone, and is replaced even while the new network has pods.
func TestCreateAndAttachHostEP_StaleIPOnReplacedNetwork_Replaced(t *testing.T) {
	useTempHostEndpointRefusal(t)
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.20.2"), VirtualNetwork: "old-net", State: 2}, false)
	mock.local["net-1"] = []*HNSEndpointInfo{{Id: "new-pod-ep", Name: "new_Calico", VirtualNetwork: "net-1", State: 3, NamespaceID: "new-ns"}}
	mock.namespaces["new-ns"] = true

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
	if err != nil {
		t.Fatalf("host endpoint of a replaced network must be replaced: %v", err)
	}
	if ep == nil || ep.VirtualNetwork != "net-1" || mock.deleteCalls != 1 {
		t.Fatalf("expected replacement on the new network, got %+v with %d deletes", ep, mock.deleteCalls)
	}
}

func TestCreateAndAttachHostEP_UnattachedThatCannotAttachWithLivePods_Refused(t *testing.T) {
	useTempHostEndpointRefusal(t)
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.16.2"), VirtualNetwork: "net-1", State: 1}, true)
	mock.attachErrors = []error{fmt.Errorf("attach rejected")}

	_, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
	var refused *HostEndpointReplacementRefusedError
	if !errors.As(err, &refused) {
		t.Fatalf("expected a refusal, got %v", err)
	}
	if mock.deleteCalls != 0 || mock.createCalls != 0 {
		t.Fatalf("host endpoint was replaced under live pods: %d deletes, %d creates", mock.deleteCalls, mock.createCalls)
	}
	if r := readHostEndpointRefusal(t); r == nil || !strings.Contains(r.Reason, "attach rejected") {
		t.Fatalf("refusal must be recorded with the attach failure, got %+v", r)
	}
}

func TestCreateAndAttachHostEP_UnattachedThatCannotAttachWithOnlyDeadNamespaces_Recreated(t *testing.T) {
	useTempHostEndpointRefusal(t)
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.16.2"), VirtualNetwork: "net-1", State: 1}, false)
	mock.attachErrors = []error{fmt.Errorf("attach rejected")}

	ep, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock)
	if err != nil || ep == nil || ep.Id == "host-ep" || mock.deleteCalls != 1 {
		t.Fatalf("expected a recreated endpoint, got %+v %v with %d deletes", ep, err, mock.deleteCalls)
	}
}

func TestCreateAndAttachHostEP_EndpointListFailure_FailsClosed(t *testing.T) {
	useTempHostEndpointRefusal(t)
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.16.66"), VirtualNetwork: "net-1", State: 2}, false)
	mock.listErr = errors.New("hns unavailable")

	if _, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock); err == nil {
		t.Fatal("unknown pod endpoints must not permit replacing the host endpoint")
	}
	if mock.deleteCalls != 0 {
		t.Fatalf("host endpoint deleted without knowing its pods: %d deletes", mock.deleteCalls)
	}
}

// Once the node is drained and recovered, an attached host endpoint clears the
// refusal so readiness returns.
func TestCreateAndAttachHostEP_AttachedEndpointClearsRefusal(t *testing.T) {
	useTempHostEndpointRefusal(t)
	if err := winutils.RecordHostEndpointRefusal(winutils.NewHostEndpointRefusal("Calico_ep", "old", "net-1", "earlier", []string{"live_Calico"})); err != nil {
		t.Fatal(err)
	}
	mock := livePodMock(&HNSEndpointInfo{Id: "host-ep", Name: "Calico_ep", IPAddress: net.ParseIP("10.3.16.2"), VirtualNetwork: "net-1", State: 2}, true)
	if _, err := createAndAttachHostEPWithAPI("Calico_ep", hostEndpointTestNetwork(), mustParseCIDR("10.3.16.0/26"), testLogger(), mock); err != nil {
		t.Fatal(err)
	}
	if r := readHostEndpointRefusal(t); r != nil {
		t.Fatalf("refusal must clear once the host endpoint is attached, got %+v", r)
	}
}
