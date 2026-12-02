// Copyright (c) 2026 AppMana. All rights reserved.
//go:build windows

package wfp

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"time"
)

// RunWindowsSecurityLogTail polls Windows Filtering Platform connection audit events
// (Event IDs 5156/5157) using wevtutil and feeds them into the Collector.
func RunWindowsSecurityLogTail(ctx context.Context, c *Collector, pollInterval time.Duration) error {
	if pollInterval <= 0 {
		pollInterval = 5 * time.Second
	}
	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()
	windowMs := int64(pollInterval / time.Millisecond)

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
			query := fmt.Sprintf("*[System[(EventID=5156 or EventID=5157) and TimeCreated[timediff(@SystemTime) <= %d]]]", windowMs)
			cmd := exec.CommandContext(ctx, "wevtutil.exe", "qe", "Security", "/f:xml", "/q:"+query)
			out, err := cmd.Output()
			if err != nil || len(out) == 0 {
				continue
			}
			for _, chunk := range bytes.Split(out, []byte("</Event>")) {
				idx := bytes.Index(chunk, []byte("<Event"))
				if idx < 0 {
					continue
				}
				rec := append(chunk[idx:], []byte("</Event>")...)
				_ = c.IngestXML(rec)
			}
		}
	}
}
