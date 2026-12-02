// Copyright (c) 2026 AppMana. All rights reserved.

package wfp

import (
	"context"
	"net"
	"sync"
	"testing"
	"time"

	"google.golang.org/grpc"

	"github.com/projectcalico/calico/goldmane/pkg/client"
	"github.com/projectcalico/calico/goldmane/proto"
)

const sampleWFPAllow5156XML = `<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'>
  <System>
    <EventID>5156</EventID>
    <TimeCreated SystemTime='2026-12-02T18:00:00.1234567Z'/>
  </System>
  <EventData>
    <Data Name='Application'>\device\harddiskvolume3\program files\unity\editor\unity.exe</Data>
    <Data Name='Direction'>%%14593</Data>
    <Data Name='SourceAddress'>10.3.48.200</Data>
    <Data Name='SourcePort'>54321</Data>
    <Data Name='DestAddress'>140.82.114.4</Data>
    <Data Name='DestPort'>443</Data>
    <Data Name='Protocol'>6</Data>
    <Data Name='FilterRTID'>99123</Data>
  </EventData>
</Event>`

const sampleWFPBlock5157XML = `<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'>
  <System>
    <EventID>5157</EventID>
    <TimeCreated SystemTime='2026-12-02T18:00:01.0000000Z'/>
  </System>
  <EventData>
    <Data Name='Application'>\device\harddiskvolume3\program files\unity\editor\unity.exe</Data>
    <Data Name='Direction'>%%14593</Data>
    <Data Name='SourceAddress'>10.3.48.200</Data>
    <Data Name='SourcePort'>54322</Data>
    <Data Name='DestAddress'>34.111.113.40</Data>
    <Data Name='DestPort'>443</Data>
    <Data Name='Protocol'>6</Data>
    <Data Name='FilterRTID'>99124</Data>
  </EventData>
</Event>`

const sampleWFPExcludedPodXML = `<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'>
  <System>
    <EventID>5156</EventID>
    <TimeCreated SystemTime='2026-12-02T18:00:02.0000000Z'/>
  </System>
  <EventData>
    <Data Name='Application'>\device\harddiskvolume3\windows\system32\svchost.exe</Data>
    <Data Name='Direction'>%%14593</Data>
    <Data Name='SourceAddress'>10.3.48.201</Data>
    <Data Name='SourcePort'>55000</Data>
    <Data Name='DestAddress'>1.1.1.1</Data>
    <Data Name='DestPort'>53</Data>
    <Data Name='Protocol'>17</Data>
    <Data Name='FilterRTID'>99125</Data>
  </EventData>
</Event>`

type fakeGoldmaneServer struct {
	proto.UnimplementedFlowCollectorServer
	mu    sync.Mutex
	flows []*proto.Flow
}

func (f *fakeGoldmaneServer) Connect(stream proto.FlowCollector_ConnectServer) error {
	for {
		upd, err := stream.Recv()
		if err != nil {
			return err
		}
		f.mu.Lock()
		f.flows = append(f.flows, upd.Flow)
		f.mu.Unlock()
		if err := stream.Send(&proto.FlowReceipt{}); err != nil {
			return err
		}
	}
}

func (f *fakeGoldmaneServer) snapshot() []*proto.Flow {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]*proto.Flow, len(f.flows))
	copy(out, f.flows)
	return out
}

func TestParseWFPEventXML(t *testing.T) {
	ev, err := ParseEventXML([]byte(sampleWFPAllow5156XML))
	if err != nil {
		t.Fatalf("ParseEventXML allow: %v", err)
	}
	if ev.EventID != 5156 || ev.Direction != DirectionOutbound || ev.SourceIP != "10.3.48.200" || ev.DestIP != "140.82.114.4" || ev.DestPort != 443 || ev.Protocol != "TCP" {
		t.Fatalf("unexpected allow event: %+v", ev)
	}
	evBlock, err := ParseEventXML([]byte(sampleWFPBlock5157XML))
	if err != nil {
		t.Fatalf("ParseEventXML block: %v", err)
	}
	if evBlock.EventID != 5157 || evBlock.Action() != proto.Action_Deny {
		t.Fatalf("expected Deny action for 5157, got %+v", evBlock)
	}
}

func TestWFPCollectorStreamsToRealGoldmaneGRPCWithOptInFilter(t *testing.T) {
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	srv := grpc.NewServer()
	gm := &fakeGoldmaneServer{}
	proto.RegisterFlowCollectorServer(srv, gm)
	go func() { _ = srv.Serve(lis) }()
	defer srv.Stop()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	fc, err := client.NewFlowClient(lis.Addr().String(), "", "", "")
	if err != nil {
		t.Fatalf("NewFlowClient: %v", err)
	}
	ready := fc.Connect(ctx)
	select {
	case <-ready:
	case <-ctx.Done():
		t.Fatal("timed out waiting for FlowClient to connect")
	}

	resolver := MapEndpointResolver{
		"10.3.48.200": {Name: "unity-win-build-pod", Namespace: "tenant-build", Labels: []string{"network.appmana.com/trace=full"}},
		"10.3.48.201": {Name: "untraced-pod", Namespace: "tenant-build", Labels: []string{"app=normal"}},
	}

	c := NewCollector(Config{
		Pusher:   fc,
		Resolver: resolver,
		// Opt-in filter: only trace pods carrying network.appmana.com/trace=full (plus always emit Deny 5157).
		Filter: func(ev WFPEvent, src EndpointMeta) bool {
			if ev.EventID == 5157 {
				return true
			}
			for _, l := range src.Labels {
				if l == "network.appmana.com/trace=full" {
					return true
				}
			}
			return false
		},
	})

	// Ingest 2 identical allow events (should aggregate to NumConnectionsStarted=2),
	// 1 block event, and 1 untraced pod allow event (must be filtered out!).
	for _, raw := range []string{sampleWFPAllow5156XML, sampleWFPAllow5156XML, sampleWFPBlock5157XML, sampleWFPExcludedPodXML} {
		if err := c.IngestXML([]byte(raw)); err != nil {
			t.Fatalf("IngestXML: %v", err)
		}
	}
	c.Flush()

	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if len(gm.snapshot()) >= 2 {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}

	flows := gm.snapshot()
	if len(flows) != 2 {
		t.Fatalf("expected 2 flows (1 aggregated Allow + 1 Deny; untraced pod filtered out), got %d: %+v", len(flows), flows)
	}

	var gotAllow, gotDeny *proto.Flow
	for _, f := range flows {
		switch f.Key.Action {
		case proto.Action_Allow:
			gotAllow = f
		case proto.Action_Deny:
			gotDeny = f
		}
	}
	if gotAllow == nil || gotDeny == nil {
		t.Fatalf("expected both Allow and Deny flows, got %+v", flows)
	}
	if gotAllow.Key.SourceName != "unity-win-build-pod" || gotAllow.Key.SourceNamespace != "tenant-build" || gotAllow.Key.DestPort != 443 || gotAllow.NumConnectionsStarted != 2 {
		t.Fatalf("unexpected aggregated allow flow: %+v", gotAllow)
	}
	if gotDeny.Key.DestName != "34.111.113.40" || gotDeny.Key.Proto != "TCP" {
		t.Fatalf("unexpected deny flow: %+v", gotDeny)
	}
}

func TestDaemonOptionsFromEnvDefaultsDisabledAndOptInFilter(t *testing.T) {
	t.Setenv("FELIX_WFPGOLDMANEENABLED", "")
	t.Setenv("FELIX_WFPGOLDMANETRACELABEL", "")
	opts := DaemonOptionsFromEnv()
	if opts.Enabled {
		t.Fatal("expected WFP Goldmane collector to default to disabled (zero overhead)")
	}
	if opts.TraceLabel != DefaultTraceLabel {
		t.Fatalf("expected default trace label %q, got %q", DefaultTraceLabel, opts.TraceLabel)
	}

	t.Setenv("FELIX_WFPGOLDMANEENABLED", "true")
	t.Setenv("FELIX_WFPGOLDMANETRACELABEL", "network.appmana.com/trace=full")
	opts = DaemonOptionsFromEnv()
	if !opts.Enabled {
		t.Fatal("expected WFP Goldmane collector enabled when FELIX_WFPGOLDMANEENABLED=true")
	}

	filter := OptInTraceFilter(opts.TraceLabel)
	if filter(WFPEvent{EventID: 5156}, EndpointMeta{Labels: []string{"app=normal"}}) {
		t.Fatal("untraced 5156 Allow must be suppressed")
	}
	if !filter(WFPEvent{EventID: 5156}, EndpointMeta{Labels: []string{"network.appmana.com/trace=full"}}) {
		t.Fatal("traced 5156 Allow must be emitted")
	}
	if !filter(WFPEvent{EventID: 5157}, EndpointMeta{Labels: []string{"app=normal"}}) {
		t.Fatal("untraced 5157 Deny must ALWAYS be emitted")
	}
}
