// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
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
