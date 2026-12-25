// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"runtime"
	"sort"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
)

func TestLocalFlowHysteresis(t *testing.T) {
	var lan, wan captureFlow
	now := time.Now()
	step := func(age int, ms float64) bool {
		return lan.thresholds(now.Add(time.Duration(age)*time.Millisecond), ms, 32, 10, 8*time.Millisecond)
	}
	if step(0, 36) || step(7, 38) || !step(8, 36) || !lan.paused || step(16, 11) || !step(22, 9) || lan.paused || lan.pauses != 1 {
		t.Fatal("bad local hysteresis")
	}
	if wan.updateAt(now, 40, 80) || wan.updateAt(now.Add(time.Second), 40, 80) || wan.paused {
		t.Fatal("WAN paused at LAN threshold")
	}
	for _, tt := range []struct {
		address string
		kind    webrtc.ICECandidateType
		want    bool
	}{
		{"192.168.1.1", webrtc.ICECandidateTypeHost, true}, {"fd00::1", webrtc.ICECandidateTypeHost, true},
		{"192.168.1.1", webrtc.ICECandidateTypeRelay, false}, {"1.1.1.1", webrtc.ICECandidateTypeHost, false},
		{"name.local", webrtc.ICECandidateTypeHost, false},
	} {
		if localCandidate(&webrtc.ICECandidate{Address: tt.address, Typ: tt.kind}) != tt.want {
			t.Fatal(tt.address)
		}
	}
}

// Deterministic queue model, not a measurement of glass-to-glass latency.
// Offer 30 kB every 16 2/3 ms for 30 seconds. Capacity falls from 20 to
// 8 Mbps for 600 ms every 3 s. Sample the age of the oldest queued byte.
func TestLocalFlowReplay(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("Linux thresholds")
	}
	type packet struct{ at, remaining int }
	run := func(local bool) (int, int) {
		var s hostSession
		s.setCaptureRoute("direct", local)
		high, low, hold, wake := s.captureThresholds()
		var flow captureFlow
		var fifo []packet
		var ages []int
		tick, submitted := 0, 0
		for ms := 0; ms < 30000; ms++ {
			capacity := 2500
			if ms%3000 < 600 {
				capacity = 1000
			}
			for capacity > 0 && len(fifo) > 0 {
				n := min(capacity, fifo[0].remaining)
				capacity -= n
				fifo[0].remaining -= n
				if fifo[0].remaining == 0 {
					fifo = fifo[1:]
				}
			}
			age := 0
			if len(fifo) > 0 {
				age = ms - fifo[0].at
			}
			ages = append(ages, age)
			due := ms*60%1000 < 60
			if ms >= tick || due && !flow.paused {
				flow.thresholds(time.UnixMilli(int64(ms)), float64(age), high, low, hold)
				tick = ms + int(wake.Milliseconds())
			}
			if due && !flow.paused {
				fifo = append(fifo, packet{ms, 30000})
				submitted++
			}
		}
		sort.Ints(ages)
		p95 := ages[len(ages)*95/100-1]
		t.Logf("local=%t p95_ms=%d max_ms=%d submitted=%d pauses=%d", local, p95, ages[len(ages)-1], submitted, flow.pauses)
		return p95, submitted
	}
	oldAge, oldFrames := run(false)
	newAge, newFrames := run(true)
	if newAge >= oldAge || newFrames*10 < oldFrames*9 {
		t.Fatal("queue age or throughput regression")
	}
}

func TestCaptureRouteThresholds(t *testing.T) {
	for _, tt := range []struct {
		path                                      string
		lanRequest, localPair, relayOnly, wantLAN bool
	}{
		{"direct", true, false, false, true},
		{"direct", false, true, false, true},
		{"direct", false, false, false, false},
		{"unknown", true, true, false, false},
		{"relay", true, true, false, false},
		{"direct", true, true, true, false},
	} {
		// Start on a LAN path to cover changes during ICE recovery.
		s := hostSession{pathName: "direct", directLAN: true, lanRequest: tt.lanRequest}
		s.approved.RelayOnly = tt.relayOnly
		s.setCaptureRoute(tt.path, tt.localPair)
		high, low, hold, wake := s.captureThresholds()
		if runtime.GOOS == "linux" && tt.wantLAN {
			if high != 32 || low != 10 || hold != 8*time.Millisecond || wake != 6*time.Millisecond {
				t.Fatalf("incorrect LAN thresholds for %+v", tt)
			}
		} else if high != 80 || low != 35 || hold != 25*time.Millisecond || wake != 20*time.Millisecond {
			t.Fatalf("changed default thresholds for %+v", tt)
		}
	}
}
