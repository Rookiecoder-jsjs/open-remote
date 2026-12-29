// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
)

const videoBandwidthPercent = 85

func bandwidthForVideo(bitrate int) int {
	return int((int64(bitrate)*100 + videoBandwidthPercent - 1) / videoBandwidthPercent)
}

func videoBitrate(estimate, ceiling int) int {
	return max(hostio.MinVideoBitrate, min(ceiling, int(int64(estimate)*videoBandwidthPercent/100)))
}

const (
	rttMinWindowSeconds = 60
	rttBaselineWarmup   = 2 * time.Second
)

// rttWindow tracks a 60-second sliding-window minimum RTT as the propagation
// baseline so sustained bottleneck queuing (>10 s) stays visible without losing
// the baseline, while still adapting if the path genuinely changes mid-session.
type rttWindow struct {
	firstSeen time.Time
	sec       [rttMinWindowSeconds]int64
	vals      [rttMinWindowSeconds]time.Duration
}

func (w *rttWindow) observe(now time.Time, rtt time.Duration) time.Duration {
	if rtt > 0 {
		if w.firstSeen.IsZero() {
			w.firstSeen = now
		}
		s := now.Unix()
		idx := int(((s % rttMinWindowSeconds) + rttMinWindowSeconds) % rttMinWindowSeconds)
		if w.sec[idx] != s || w.vals[idx] == 0 || rtt < w.vals[idx] {
			w.sec[idx] = s
			w.vals[idx] = rtt
		}
	}
	return w.min(now)
}

func (w *rttWindow) baselineReady(now time.Time) bool {
	return !w.firstSeen.IsZero() && now.Sub(w.firstSeen) >= rttBaselineWarmup
}

func (w *rttWindow) min(now time.Time) time.Duration {
	s := now.Unix()
	var best time.Duration
	for i := range w.vals {
		if w.vals[i] > 0 && s-w.sec[i] >= 0 && s-w.sec[i] < rttMinWindowSeconds {
			if best == 0 || w.vals[i] < best {
				best = w.vals[i]
			}
		}
	}
	return best
}

func (s *hostSession) updateAutoBitrate(now time.Time, p *measuredPacer, reset bool) {
	if s.customBitrate {
		return
	}
	start := min(hostio.DefaultVideoBitrate, s.supportedBitrate())
	a := &s.adaptation
	if reset || s.pathName != "direct" || s.estimateStale || !s.videoFormatReady ||
		a.index >= len(a.levels) || a.base.Width <= 0 || a.base.Height <= 0 || s.multiScreen.started || s.windowRemote.hasActive() {
		s.qualityCeiling = start
		s.rateHeadroomSince = time.Time{}
		return
	}

	// Two motion budgets bound the benefit of raising quality at this
	// actual size and cadence. Never force probes all the way to the
	// device maximum, or use a low-output desktop as evidence of capacity.
	limit := min(s.supportedBitrate(), max(start, 2*a.demand(a.index, s.videoCodec)))
	ceiling := min(limit, max(start, s.qualityCeiling))
	q := p.bounded
	q.mu.Lock()
	ack, last, clean := q.ackBps, q.lastMediaAck, now.Before(q.cleanUntil)
	pressure := now.Sub(q.lastPressure) < time.Second || q.lossBP >= 100 || now.Before(a.encoderBusyUntil)
	backlog, first := q.videoCost, q.firstMediaAck
	q.mu.Unlock()
	rate := min(s.lastEstimate, int(p.rate.Load()))
	base := s.rttWin.min(now)
	rtt := time.Duration(q.rtt.Load())
	delayed := base > 0 && rtt > base+max(25*time.Millisecond, base/2)
	if pressure || rate < ceiling*3/4 {
		// Let the estimator cut below the starting ceiling. Lowering the
		// estimator's own limit to its cut would prevent recovery probes.
		ceiling = start
	}
	s.qualityCeiling = ceiling
	if !clean || pressure || delayed || now.Sub(last) > 300*time.Millisecond ||
		!s.estimateReceived || !s.rateConfirmed || s.pending != nil || s.pendingVideo != nil ||
		ceiling >= limit || rate < ceiling*9/10 || ack < ceiling*3/5 ||
		int64(backlog)*8*1000 > int64(rate)*35 {
		s.rateHeadroomSince = time.Time{}
		return
	}
	if s.rateHeadroomSince.IsZero() || first.After(s.rateHeadroomSince) {
		s.rateHeadroomSince = now
		return
	}
	if now.Sub(s.rateHeadroomSince) >= 1500*time.Millisecond {
		s.qualityCeiling = min(limit, ceiling+min(5_000_000, ceiling/8))
		s.rateHeadroomSince = time.Time{}
	}
}

func qualityTarget(ceiling, encoded, initial int, estimateReceived bool) int {
	if !estimateReceived {
		// Do not carry the previous peer's rate into an unmeasured path.
		ceiling = min(ceiling, initial)
	}
	return max(hostio.MinVideoBitrate, min(ceiling, encoded))
}
