// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"runtime"
	"time"
)

// Pause submissions before encoding so a backed-up pacer can drain without
// breaking codec references. Keep capturing the latest desktop image.
type captureFlow struct {
	highSince time.Time
	paused    bool
	pauses    int
}

func (f *captureFlow) update(now time.Time, queueMs float64) bool {
	return f.updateAt(now, queueMs, 150)
}

func (f *captureFlow) updateAt(now time.Time, queueMs, pauseMS float64) (changed bool) {
	return f.thresholds(now, queueMs, pauseMS, 35, 25*time.Millisecond)
}

func (f *captureFlow) thresholds(now time.Time, queueMs, pauseMS, resumeMS float64, hold time.Duration) bool {
	if f.paused {
		if queueMs > resumeMS {
			return false
		}
		f.highSince, f.paused = time.Time{}, false
		return true
	}
	if queueMs < pauseMS {
		f.highSince = time.Time{}
	} else if f.highSince.IsZero() {
		f.highSince = now
	} else if now.Sub(f.highSince) >= hold {
		f.paused = true
		f.pauses++
		return true
	}
	return false
}

func (s *hostSession) updateCaptureFlow() {
	if s.windowRemote.mainPaused {
		return
	}
	enabled := s.videoState.CaptureFlow
	if !enabled && !s.captureFlow.paused {
		return
	}
	var ms float64
	recovering, needIDR := false, false
	pauseMS, resumeMS, hold, wake := 80.0, 35.0, 25*time.Millisecond, 20*time.Millisecond
	// Only short local paths. Preserve WAN/relay pacing and IDR recovery.
	if runtime.GOOS == "linux" && s.pathName == "direct" && !s.approved.RelayOnly && (s.localPair || s.lanRequest) {
		pauseMS, resumeMS, hold, wake = 32, 10, 8*time.Millisecond, 6*time.Millisecond
	}
	now := time.Now()
	if enabled && s.routeProbe == nil && s.displayPending == nil && s.pendingVideo == nil && s.modePending == "" {
		if entry, ok := senderPacers.Load(s.activePeer.Load()); ok {
			age, cut, queue := entry.(*measuredPacer).bounded.state(now)
			needIDR = cut
			recovering = queue.Recovering
			ms = float64(age.Microseconds()) / 1000
		}
	}
	changed := false
	if recovering {
		if !s.captureFlow.paused {
			s.captureFlow.paused = true
			s.captureFlow.pauses++
			changed = true
		}
	} else {
		changed = s.captureFlow.thresholds(now, ms, pauseMS, resumeMS, hold)
	}
	if changed {
		kind := "video-resume"
		if s.captureFlow.paused {
			kind = "video-pause"
		}
		s.events.send(Event{Kind: kind})
	}
	s.requestSenderKey(now, needIDR)
	// Verify even a lone large frame and resume an idle source without
	// relying on another video callback.
	if (s.captureFlow.paused || !s.captureFlow.highSince.IsZero() || ms > 0) && s.flowWake == nil {
		s.flowWake = time.After(wake)
	}
}
