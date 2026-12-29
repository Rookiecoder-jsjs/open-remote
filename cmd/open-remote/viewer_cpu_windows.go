// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package main

import (
	"context"
	"os"
	"runtime"
	"time"

	"golang.org/x/sys/windows"
)

func viewerCPUTime() (time.Duration, bool) {
	var created, exit, kernel, user windows.Filetime
	if windows.GetProcessTimes(windows.CurrentProcess(), &created, &exit, &kernel, &user) != nil {
		return 0, false
	}
	ticks := func(t windows.Filetime) uint64 { return uint64(t.HighDateTime)<<32 | uint64(t.LowDateTime) }
	return time.Duration(ticks(kernel)+ticks(user)) * (100 * time.Nanosecond), true
}

func scheduleViewer(ctx context.Context) {
	if _, explicit := os.LookupEnv("GOMAXPROCS"); explicit || runtime.GOMAXPROCS(0) <= 1 {
		return
	}
	cpu, ok := viewerCPUTime()
	if !ok {
		return
	}
	original := runtime.GOMAXPROCS(1)
	go monitorViewer(ctx, viewerBudget{stamp: time.Now(), cpu: cpu}, viewerCPUTime, func() {
		runtime.GOMAXPROCS(original)
	})
}
