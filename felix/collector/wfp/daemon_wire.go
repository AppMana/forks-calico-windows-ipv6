// Copyright (c) 2026 AppMana. All rights reserved.

package wfp

import (
	"context"
	"os"
	"strings"
	"time"

	log "github.com/sirupsen/logrus"

	"github.com/projectcalico/calico/goldmane/pkg/client"
)

const DefaultTraceLabel = "network.appmana.com/trace=full"

type DaemonOptions struct {
	Enabled    bool
	TraceLabel string
}

func DaemonOptionsFromEnv() DaemonOptions {
	enabled := strings.EqualFold(strings.TrimSpace(os.Getenv("FELIX_WFPGOLDMANEENABLED")), "true")
	traceLabel := strings.TrimSpace(os.Getenv("FELIX_WFPGOLDMANETRACELABEL"))
	if traceLabel == "" {
		traceLabel = DefaultTraceLabel
	}
	return DaemonOptions{
		Enabled:    enabled,
		TraceLabel: traceLabel,
	}
}

// OptInTraceFilter suppresses Allow (5156) events for pods without traceLabel
// (zero always-on overhead) while ALWAYS emitting Deny (5157) security events.
func OptInTraceFilter(traceLabel string) func(ev WFPEvent, src EndpointMeta) bool {
	return func(ev WFPEvent, src EndpointMeta) bool {
		if ev.EventID == 5157 {
			return true
		}
		for _, l := range src.Labels {
			if l == traceLabel {
				return true
			}
		}
		return false
	}
}

// MaybeStartFromEnv starts the Windows WFP -> Goldmane collector when
// FELIX_WFPGOLDMANEENABLED=true and goldmaneAddr is configured.
// On non-Windows platforms or when disabled, this is a no-op.
func MaybeStartFromEnv(
	ctx context.Context,
	goldmaneAddr, certFile, keyFile, caFile string,
	resolver EndpointResolver,
	flushInterval time.Duration,
) (*Collector, error) {
	opts := DaemonOptionsFromEnv()
	if !opts.Enabled || goldmaneAddr == "" {
		return nil, nil
	}
	fc, err := client.NewFlowClient(goldmaneAddr, certFile, keyFile, caFile)
	if err != nil {
		return nil, err
	}
	go fc.Connect(ctx)

	c := NewCollector(Config{
		Pusher:        fc,
		Resolver:      resolver,
		Filter:        OptInTraceFilter(opts.TraceLabel),
		FlushInterval: flushInterval,
	})
	go c.Run(ctx)
	go func() {
		if err := RunWindowsSecurityLogTail(ctx, c, flushInterval); err != nil && ctx.Err() == nil {
			log.WithError(err).Warn("WFP event log source exited")
		}
	}()
	log.WithFields(log.Fields{
		"goldmane":   goldmaneAddr,
		"traceLabel": opts.TraceLabel,
	}).Info("Started Windows WFP -> Goldmane flow collector")
	return c, nil
}
