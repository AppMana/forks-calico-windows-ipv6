// Copyright (c) 2026 AppMana. All rights reserved.
//go:build !windows

package wfp

import (
	"context"
	"time"
)

func RunWindowsSecurityLogTail(ctx context.Context, _ *Collector, _ time.Duration) error {
	<-ctx.Done()
	return ctx.Err()
}
