// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package rtc

import (
	"context"
	"strings"
	"time"

	"github.com/pion/webrtc/v4"
)

const (
	restartGatherBudget = 2 * time.Second
	restartHostGrace    = 150 * time.Millisecond
)

// These settings are negotiated only for mobile account sessions. A usable
// TURN pair need not wait for a direct path. Pion can later nominate a
// better validated pair without switching DTLS, media tracks or channels.
func ConfigureHandoff(se *webrtc.SettingEngine, relayOnly bool) {
	filterPaths(se)
	se.SetRelayAcceptanceMinWait(0)
	// A successful reflexive check can precede host/host by one LAN
	// round trip. Keep relay immediately eligible for a cellular restart.
	se.SetSrflxAcceptanceMinWait(60 * time.Millisecond)
	se.SetPrflxAcceptanceMinWait(60 * time.Millisecond)
	if !relayOnly {
		_ = se.SetICERenomination(webrtc.WithRenominationInterval(time.Second))
	}
}

func waitRestartGather(ctx context.Context, done, ready <-chan struct{}, relayOnly bool, currentSDP func() string, budget, hostGrace time.Duration) error {
	deadline := time.Now().Add(budget)
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-done:
			return ctx.Err()
		default:
		}
		if sdp := currentSDP(); strings.Contains(sdp, " typ relay") {
			if relayOnly || strings.Contains(sdp, " typ host") {
				return ctx.Err()
			}
			// A fast TURN allocation can arrive before local host gathering
			// completes (and trickle ICE is retired on restart). Give host
			// gathering a brief grace window so restart SDPs keep direct paths.
			if grace := time.Now().Add(hostGrace); grace.Before(deadline) {
				deadline = grace
			}
		}
		left := time.Until(deadline)
		if left <= 0 {
			return ctx.Err()
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-done:
			return ctx.Err()
		case <-ready:
		case <-time.After(left):
			return ctx.Err()
		}
	}
}

// Restart gathering starts inside CreateOffer / SetRemoteDescription. Arm
// this before either call. Don't wait for a stalled TCP allocation once UDP
// TURN is available (or vice versa), while verifying the current local SDP
// carries the new generation's relay (and giving host gathering a brief grace).
// Without a relay retain the normal bound.
func (r *Recovery) gatherer(pc *webrtc.PeerConnection) func(context.Context, webrtc.SessionDescription) error {
	if !r.Mobile {
		return func(ctx context.Context, d webrtc.SessionDescription) error {
			return Gather(ctx, pc, d, restartGatherBudget)
		}
	}
	ready := make(chan struct{}, 1)
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		select {
		case ready <- struct{}{}:
		default:
		}
	})
	return func(ctx context.Context, d webrtc.SessionDescription) error {
		done := webrtc.GatheringCompletePromise(pc)
		if err := pc.SetLocalDescription(d); err != nil {
			return err
		}
		relayOnly := pc.GetConfiguration().ICETransportPolicy == webrtc.ICETransportPolicyRelay
		return waitRestartGather(ctx, done, ready, relayOnly, func() string {
			if ld := pc.LocalDescription(); ld != nil {
				return ld.SDP
			}
			return ""
		}, restartGatherBudget, restartHostGrace)
	}
}
