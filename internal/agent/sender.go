// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"fmt"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

type senderFormat struct{ width, height, fps int }

func capSenderFPS(requested, source int) int {
	if source <= 0 || requested <= source {
		return requested
	}
	for _, fps := range []int{240, 165, 144, 120, 90, 60, 45, 30, 15} {
		if fps <= source {
			return fps
		}
	}
	return 15
}

func (s *hostSession) senderSourceFPS() int {
	for _, display := range s.displayList.Displays {
		if display.ID != s.displayList.Current {
			continue
		}
		// Prefer the selected output's mode. DWM's aggregate refresh can
		// describe a different Windows monitor.
		hz := display.RefreshMilliHz
		if display.CurrentMode != nil && display.CurrentMode.RefreshMilliHz > 0 {
			hz = display.CurrentMode.RefreshMilliHz
		}
		return (hz + 500) / 1000
	}
	return 0
}

func boundedSender(pc *webrtc.PeerConnection) *senderPacer {
	if entry, ok := senderPacers.Load(pc); ok {
		return entry.(*measuredPacer).bounded
	}
	return nil
}

func writeSenderSample(pc *webrtc.PeerConnection, track *webrtc.TrackLocalStaticSample, slot uint8, sample media.Sample, key bool) (bool, error) {
	pacer := boundedSender(pc)
	if pacer == nil {
		err := track.WriteSample(sample)
		return err == nil, err
	}
	if !pacer.beginVideo(time.Now(), slot, key) {
		return false, nil
	}
	err := track.WriteSample(sample)
	admitted := pacer.finishVideo(time.Now(), err == nil)
	return admitted, err
}

func (s *hostSession) updateSender(now time.Time) {
	if !s.connected || s.recovery.Timeout != nil {
		return
	}
	pc := s.activePeer.Load()
	entry, ok := senderPacers.Load(pc)
	if !ok {
		return
	}
	measured := entry.(*measuredPacer)
	pacer := measured.bounded
	if pacer == nil {
		return
	}
	age, needIDR, stats := pacer.state(now)
	s.requestSenderKey(now, needIDR)
	ceiling, _ := s.pathBitrate(s.qualityCeiling)
	// updatePath owns the selected route, including temporary unknown
	// ICE samples and an explicitly forced relay.
	measured.setCeiling(ceiling, s.pathName == "direct")
	if s.mainVideoPaused() {
		return
	}
	path := measured.senderPathVideoBudget()
	target := min(ceiling, path)
	if s.multiScreen.started {
		for _, rate := range s.multiScreen.rates[1:] {
			target -= rate
		}
		target = max(hostio.MinVideoBitrate, target)
	}
	if sum := s.windowRemote.activeRateSum(); sum > 0 {
		target = max(hostio.MinVideoBitrate, target-sum)
	}
	if !s.videoFormatReady || target <= 0 || s.pending != nil ||
		s.pendingVideo != nil || s.modePending != "" || s.codecChange != nil || s.displayPending != nil {
		return
	}
	s.adaptSender(now, target, ceiling, age, stats, measured)
}

func (s *hostSession) requestSenderKey(now time.Time, needed bool) {
	if !needed || s.captureFlow.paused || s.mainVideoPaused() || s.pendingVideo != nil {
		return
	}
	p := boundedSender(s.activePeer.Load())
	if p != nil && !p.allowKey(now) {
		return
	}
	s.events.send(p.keyframeEvent())
}

func (s *hostSession) requestSenderFormat(format senderFormat) {
	s.automaticSequence++
	request := hostio.QualityMessage{Kind: "set-video", ID: fmt.Sprintf("v%x_%x", s.automaticNonce, s.automaticSequence),
		LimitWidth: format.width, LimitHeight: format.height, FPS: format.fps, NativePixels: s.videoState.NativePixels && s.videoState.LimitWidth == format.width && s.videoState.LimitHeight == format.height}
	s.startVideoFormat(request, true)
}
