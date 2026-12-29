// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package main

import (
	"context"
	"time"
)

// Share the steady-state work on one Go processor to avoid waking other
// workers on every packet. Only the Windows viewer helper uses this guard.
// A saturated helper gets back its original parallelism for the rest of
// the session. This is not a thread affinity or a process CPU limit.
const viewerSample = 250 * time.Millisecond

type viewerBudget struct {
	stamp time.Time
	cpu   time.Duration
	warm  bool
}

// Process time includes kernel work. Allow one moderately busy interval
// (e.g. the initial IDR); do not wait for confirmation near saturation.
func (b *viewerBudget) overloaded(now time.Time, cpu time.Duration) bool {
	dt, used := now.Sub(b.stamp), cpu-b.cpu
	if dt <= 0 || used < 0 {
		return true
	}
	b.stamp, b.cpu = now, cpu
	if dt > 4*viewerSample {
		// Sleep/resume and timer slip aren't evidence of a backed-up worker.
		b.warm = false
		return false
	}
	hot := used >= dt*7/10
	release := used >= dt*9/10 || hot && b.warm
	b.warm = hot
	return release
}

func monitorViewer(ctx context.Context, budget viewerBudget, read func() (time.Duration, bool), release func()) {
	ticker := time.NewTicker(viewerSample)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			cpu, ok := read()
			if !ok || budget.overloaded(time.Now(), cpu) {
				release()
				return
			}
		}
	}
}
