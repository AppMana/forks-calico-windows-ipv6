package windows

import (
	"errors"
	"net"
	"os"
	"testing"

	"github.com/Microsoft/hcsshim"
	"github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/libcalico-go/lib/winutils"
)

// These drive the production host endpoint reconciliation against the live
// Calico L2Bridge of a disposable Windows lab node that runs pods. They never
// run elsewhere.
//
// refuse: reconcile against a host subnet whose host address differs from the
// current Calico_ep, the stale-address replacement path. With pods attached to
// live namespaces the replacement must be refused and recorded, and Calico_ep
// must be left exactly as it was.
//
// clear: reconcile against the network's own subnet, as calico-node startup and
// every CNI ADD do; the attached Calico_ep is kept and the record is removed.
func TestLabLiveHostEndpointReplacement(t *testing.T) {
	mode := os.Getenv("LABCONTAINERS_LIVE_HOST_ENDPOINT")
	if mode != "refuse" && mode != "clear" {
		t.Skip("requires a disposable Windows lab node running pods")
	}
	network, err := hcsshim.GetHNSNetworkByName("Calico")
	if err != nil {
		t.Fatal(err)
	}
	info := hcsshimNetworkToInfo(network)
	subnet := networkIPv4Subnet(info)
	if subnet == nil {
		t.Fatalf("Calico network has no IPv4 subnet: %+v", info.Subnets)
	}
	before, err := hcsshim.GetHNSEndpointByName("Calico_ep")
	if err != nil {
		t.Fatal(err)
	}
	logger := logrus.WithField("lab", mode)

	if mode == "clear" {
		after, err := CreateAndAttachHostEP("Calico_ep", network, subnet, logger)
		if err != nil {
			t.Fatal(err)
		}
		if after.Id != before.Id {
			t.Fatalf("attached Calico_ep must be kept, was %s now %s", before.Id, after.Id)
		}
		if r, err := winutils.ReadHostEndpointRefusal(); err != nil || r != nil {
			t.Fatalf("refusal must be cleared, got %+v %v", r, err)
		}
		return
	}

	live, err := livePodEndpoints(network.Id, before.Id, defaultHNSEndpoint)
	if err != nil {
		t.Fatal(err)
	}
	if len(live) == 0 {
		t.Fatal("the lab must run pods for this check")
	}
	shifted := &net.IPNet{IP: getNthIP(subnet, 4), Mask: subnet.Mask}
	_, err = CreateAndAttachHostEP("Calico_ep", network, shifted, logger)
	var refused *HostEndpointReplacementRefusedError
	if !errors.As(err, &refused) {
		t.Fatalf("expected a refusal, got %v", err)
	}
	after, err := hcsshim.GetHNSEndpointByName("Calico_ep")
	if err != nil {
		t.Fatal(err)
	}
	if after.Id != before.Id || !after.IPAddress.Equal(before.IPAddress) || after.State != before.State {
		t.Fatalf("Calico_ep changed under live pods: before %s %s %d, after %s %s %d",
			before.Id, before.IPAddress, before.State, after.Id, after.IPAddress, after.State)
	}
	r, err := winutils.ReadHostEndpointRefusal()
	if err != nil || r == nil || r.ID != before.Id || len(r.LiveEndpoints) != len(live) {
		t.Fatalf("refusal must be recorded for %d live pod endpoints, got %+v %v", len(live), r, err)
	}
	t.Logf("refused: %s", r.Message())
}
