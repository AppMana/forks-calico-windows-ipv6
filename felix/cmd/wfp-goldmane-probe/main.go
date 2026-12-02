// Copyright (c) 2026 AppMana. All rights reserved.

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc"

	"github.com/projectcalico/calico/felix/collector/wfp"
	"github.com/projectcalico/calico/goldmane/pkg/client"
	"github.com/projectcalico/calico/goldmane/proto"
)

type flowRecord struct {
	SourceName      string `json:"source_name"`
	SourceNamespace string `json:"source_namespace"`
	DestName        string `json:"dest_name"`
	DestPort        int64  `json:"dest_port"`
	Proto           string `json:"proto"`
	Action          string `json:"action"`
	Reporter        string `json:"reporter"`
	Connections     int64  `json:"connections"`
}

type sinkServer struct {
	proto.UnimplementedFlowCollectorServer
	mu         sync.Mutex
	out        *os.File
	forwardURL string
	httpClient *http.Client
}

func (s *sinkServer) Connect(stream proto.FlowCollector_ConnectServer) error {
	for {
		upd, err := stream.Recv()
		if err != nil {
			return err
		}
		f := upd.GetFlow()
		k := f.GetKey()
		rec := flowRecord{
			SourceName:      k.GetSourceName(),
			SourceNamespace: k.GetSourceNamespace(),
			DestName:        k.GetDestName(),
			DestPort:        k.GetDestPort(),
			Proto:           k.GetProto(),
			Action:          k.GetAction().String(),
			Reporter:        k.GetReporter().String(),
			Connections:     f.GetNumConnectionsStarted(),
		}
		b, err := json.Marshal(rec)
		if err != nil {
			return err
		}
		s.mu.Lock()
		_, werr := s.out.Write(append(b, '\n'))
		if werr == nil {
			werr = s.out.Sync()
		}
		s.mu.Unlock()
		if werr != nil {
			return werr
		}
		if s.forwardURL != "" {
			resp, ferr := s.httpClient.Post(s.forwardURL, "application/json", bytes.NewReader(b))
			if ferr != nil {
				fmt.Fprintf(os.Stderr, "forward to %s failed: %v\n", s.forwardURL, ferr)
			} else {
				_ = resp.Body.Close()
			}
		}
		if err := stream.Send(&proto.FlowReceipt{}); err != nil {
			return err
		}
	}
}

func runSink(args []string) error {
	fs := flag.NewFlagSet("sink", flag.ExitOnError)
	listen := fs.String("listen", "0.0.0.0:7443", "gRPC listen address")
	outPath := fs.String("out", "/tmp/flows.jsonl", "output JSONL file path")
	forwardURL := fs.String("forward-url", "", "optional HTTP endpoint (e.g. network-otel-ingester /ingest/goldmane) to forward each flow")
	_ = fs.Parse(args)

	f, err := os.OpenFile(*outPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()

	lis, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	srv := grpc.NewServer()
	proto.RegisterFlowCollectorServer(srv, &sinkServer{
		out:        f,
		forwardURL: *forwardURL,
		httpClient: &http.Client{Timeout: 5 * time.Second},
	})
	return srv.Serve(lis)
}

func runEmit(args []string) error {
	fs := flag.NewFlagSet("emit", flag.ExitOnError)
	target := fs.String("target", "", "Goldmane gRPC host:port")
	eventsPath := fs.String("events", "", "path to WFP XML events separated by ---")
	endpointsPath := fs.String("endpoints", "", "optional JSON map of IP -> EndpointMeta")
	timeout := fs.Duration("timeout", 4*time.Second, "gRPC connect timeout")
	_ = fs.Parse(args)

	if *target == "" || *eventsPath == "" {
		return fmt.Errorf("--target and --events are required")
	}

	resolver := wfp.MapEndpointResolver{}
	if *endpointsPath != "" {
		raw, err := os.ReadFile(*endpointsPath)
		if err != nil {
			return err
		}
		if err := json.Unmarshal(raw, &resolver); err != nil {
			return err
		}
	}

	rawEvents, err := os.ReadFile(*eventsPath)
	if err != nil {
		return err
	}

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()

	fc, err := client.NewFlowClient(*target, "", "", "")
	if err != nil {
		return err
	}
	ready := fc.Connect(ctx)
	select {
	case <-ready:
	case <-ctx.Done():
		return fmt.Errorf("connect to goldmane %s timed out: %w", *target, ctx.Err())
	}

	c := wfp.NewCollector(wfp.Config{
		Pusher:   fc,
		Resolver: resolver,
		Filter: func(ev wfp.WFPEvent, src wfp.EndpointMeta) bool {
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

	for _, chunk := range strings.Split(string(rawEvents), "\n---\n") {
		chunk = strings.TrimSpace(chunk)
		if chunk == "" {
			continue
		}
		if err := c.IngestXML([]byte(chunk)); err != nil {
			return err
		}
	}
	c.Flush()
	time.Sleep(500 * time.Millisecond)
	return nil
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: wfp-goldmane-probe <sink|emit> [flags]")
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "sink":
		err = runSink(os.Args[2:])
	case "emit":
		err = runEmit(os.Args[2:])
	default:
		err = fmt.Errorf("unknown subcommand %q", os.Args[1])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
