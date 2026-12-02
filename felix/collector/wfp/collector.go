// Copyright (c) 2026 AppMana. All rights reserved.

package wfp

import (
	"context"
	"sync"
	"time"

	"github.com/projectcalico/calico/goldmane/pkg/types"
	"github.com/projectcalico/calico/goldmane/proto"
)

type EndpointMeta struct {
	Name      string
	Namespace string
	Labels    []string
}

type EndpointResolver interface {
	Resolve(ip string) (EndpointMeta, bool)
}

type MapEndpointResolver map[string]EndpointMeta

func (m MapEndpointResolver) Resolve(ip string) (EndpointMeta, bool) {
	meta, ok := m[ip]
	return meta, ok
}

type FlowPusher interface {
	Push(*types.Flow)
}

type Config struct {
	Pusher        FlowPusher
	Resolver      EndpointResolver
	Filter        func(ev WFPEvent, src EndpointMeta) bool
	FlushInterval time.Duration
}

type aggFlow struct {
	flow *proto.Flow
}

type Collector struct {
	cfg     Config
	mu      sync.Mutex
	pending map[types.FlowKey]*aggFlow
}

func NewCollector(cfg Config) *Collector {
	if cfg.FlushInterval <= 0 {
		cfg.FlushInterval = 5 * time.Second
	}
	return &Collector{
		cfg:     cfg,
		pending: make(map[types.FlowKey]*aggFlow),
	}
}

func (c *Collector) IngestXML(raw []byte) error {
	ev, err := ParseEventXML(raw)
	if err != nil {
		return err
	}
	c.IngestEvent(ev)
	return nil
}

func (c *Collector) IngestEvent(ev WFPEvent) {
	var srcMeta, dstMeta EndpointMeta
	var srcKnown, dstKnown bool
	if c.cfg.Resolver != nil {
		srcMeta, srcKnown = c.cfg.Resolver.Resolve(ev.SourceIP)
		dstMeta, dstKnown = c.cfg.Resolver.Resolve(ev.DestIP)
	}
	if c.cfg.Filter != nil && !c.cfg.Filter(ev, srcMeta) {
		return
	}

	srcName := ev.SourceIP
	srcType := proto.EndpointType_NetworkSet
	if srcKnown && srcMeta.Name != "" {
		srcName = srcMeta.Name
		srcType = proto.EndpointType_WorkloadEndpoint
	}
	dstName := ev.DestIP
	dstType := proto.EndpointType_NetworkSet
	if dstKnown && dstMeta.Name != "" {
		dstName = dstMeta.Name
		dstType = proto.EndpointType_WorkloadEndpoint
	}

	pbKey := &proto.FlowKey{
		SourceName:      srcName,
		SourceNamespace: srcMeta.Namespace,
		SourceType:      srcType,
		DestName:        dstName,
		DestNamespace:   dstMeta.Namespace,
		DestType:        dstType,
		DestPort:        ev.DestPort,
		Proto:           ev.Protocol,
		Reporter:        ev.Reporter(),
		Action:          ev.Action(),
	}
	tk := *types.ProtoToFlowKey(pbKey)
	ts := ev.Timestamp.Unix()

	c.mu.Lock()
	defer c.mu.Unlock()
	if existing, ok := c.pending[tk]; ok {
		existing.flow.NumConnectionsStarted++
		existing.flow.PacketsOut++
		if ts < existing.flow.StartTime {
			existing.flow.StartTime = ts
		}
		if ts > existing.flow.EndTime {
			existing.flow.EndTime = ts
		}
		return
	}
	c.pending[tk] = &aggFlow{
		flow: &proto.Flow{
			Key:                   pbKey,
			StartTime:             ts,
			EndTime:               ts + 1,
			SourceLabels:          srcMeta.Labels,
			DestLabels:            dstMeta.Labels,
			PacketsOut:            1,
			NumConnectionsStarted: 1,
		},
	}
}

func (c *Collector) Flush() int {
	c.mu.Lock()
	batch := c.pending
	c.pending = make(map[types.FlowKey]*aggFlow)
	c.mu.Unlock()

	if c.cfg.Pusher == nil {
		return len(batch)
	}
	for _, entry := range batch {
		c.cfg.Pusher.Push(types.ProtoToFlow(entry.flow))
	}
	return len(batch)
}

func (c *Collector) Run(ctx context.Context) {
	ticker := time.NewTicker(c.cfg.FlushInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			c.Flush()
			return
		case <-ticker.C:
			c.Flush()
		}
	}
}
