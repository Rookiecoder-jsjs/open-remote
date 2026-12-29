// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/json"
	"errors"
	"slices"
	"strconv"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/webrtc/v4"
)

// Fence the previous decoder during native restart. Advanced color modes
// also wait for the native presenter before reporting the new mode.
type videoCodecChange struct {
	request  hostio.QualityMessage
	target   string
	previous string
	// Encoder backends: of the current trial, and of the picture before it.
	backend, previousBackend string
	received                 bool
	trial                    int
	ready                    bool
	picture                  bool
	ack                      bool
	restoring                bool
	failure                  string
	encoder                  string
	capture                  string
}

func (s *hostSession) sendCodecStateWithCode(kind, id, reason, code string) {
	codec := s.videoCodec
	if change := s.codecChange; change != nil {
		codec = change.previous
	}
	s.sendQuality(hostio.QualityMessage{Kind: kind, ID: id, Error: reason, ErrorCode: code, Codec: codec,
		Preference: s.codecPreference, PreferredBackend: s.backendPreference, Codecs: s.codecOptions,
		Encoder: s.videoState.Encoder, Capture: s.videoState.Capture,
		ColorDiagnostics: hostio.SanitizeColorDiagnostics(s.videoState.ColorDiagnostics)})
}

func (s *hostSession) sendCodecState(kind, id, reason string) {
	s.sendCodecStateWithCode(kind, id, reason, "")
}

func (s *hostSession) handleCodecRequest(request hostio.QualityMessage) {
	if request.Kind != "set-codec" {
		change := s.codecChange
		if change == nil || !change.ack || request.ID != change.request.ID || request.Codec != change.target {
			return
		}
		switch request.Kind {
		case "codec-received":
			if change.received {
				return
			}
			change.received = true
			s.videoCodec, s.video = change.target, s.videoTracks[change.target]
			s.videoBackend = change.backend
			s.refreshMultiScreen()
			s.videoStarted = false
			s.videoState.Encoder = change.encoder
			if change.capture != "" {
				s.videoState.Capture = change.capture
			}
			if hostio.IsAdvancedColor(change.target) {
				if hostio.IsColorCodec(change.target) {
					s.color.reset()
				}
				s.events.send(Event{Kind: "keyframe"})
				s.resetCodecTimer()
				return
			}
		case "codec-presented":
			if !change.received || !hostio.IsAdvancedColor(change.target) {
				return
			}
		}
		if change.restoring {
			s.finishCodecChange("codec-error", change.failure)
		} else {
			if !hostio.IsAdvancedColor(change.request.Preference) {
				s.codecPreference, s.backendPreference = change.request.Preference, change.request.PreferredBackend
			}
			s.finishCodecChange("codec-applied", "")
		}
		return
	}
	if s.videoState.NativePixels {
		s.sendCodecState("codec-error", request.ID, "请先切回自动或 4K 再更换编码器")
		return
	}
	if !s.connected || !s.videoFormatReady || s.pendingVideo != nil || s.displayPending != nil ||
		s.pending != nil && !s.pendingAutomatic || len(s.codecOptions) == 0 {
		s.sendCodecStateWithCode("codec-error", request.ID, "视频设置不可用或另一项切换正在进行", hostio.ErrQualityBusy)
		return
	}
	if request.Preference == hostio.CodecNormalColor {
		request.Preference, request.PreferredBackend = s.codecPreference, s.backendPreference
	}
	target := request.Preference
	if target == hostio.CodecAuto {
		target = s.automaticCodec()
	}
	if !s.codecAvailable(target) || hostio.IsColorCodec(target) && (s.color == nil || s.color.channel.ReadyState() != webrtc.DataChannelStateOpen) {
		s.sendCodecState("codec-error", request.ID, "两端不支持此编码")
		return
	}
	if target == s.videoCodec && s.requestedBackend(request, target) == s.videoBackend {
		if !hostio.IsAdvancedColor(target) {
			s.codecPreference, s.backendPreference = request.Preference, request.PreferredBackend
		}
		s.syncMultiScreenCodec()
		s.syncWindowCodec()
		s.sendCodecState("codec-applied", request.ID, "")
		return
	}
	if hostio.IsAdvancedColor(target) {
		if s.multiScreen.layout.Epoch != 0 {
			s.stopMultiScreen("")
		}
		if s.windowRemote.hasActive() {
			s.stopAllWindows("codec-change")
		}
	}
	s.pendingVideo = &request
	s.codecChange = &videoCodecChange{request: request, target: target, previous: s.videoCodec, previousBackend: s.videoBackend}
	s.inputState.generation.Add(1)
	if s.mainVideoPaused() {
		s.events.send(Event{Kind: "video-resume"})
	}
	s.beginCodecTrial()
}

func (s *hostSession) codecAvailable(codec string) bool {
	return slices.ContainsFunc(s.codecOptions, func(item hostio.VideoCodecOption) bool { return item.Codec == codec })
}

func (s *hostSession) resetCodecTimer() {
	if s.videoTimer != nil {
		s.videoTimer.Stop()
	}
	s.videoTimer = time.NewTimer(7 * time.Second)
	s.videoTimeout = s.videoTimer.C
}

func (change *videoCodecChange) nativeID() string {
	return change.request.ID + "-" + strconv.Itoa(change.trial)
}

func (s *hostSession) beginCodecTrial() {
	change := s.codecChange
	change.trial++
	switch {
	case !change.restoring:
		change.backend = s.requestedBackend(change.request, change.target)
	case change.target == change.previous:
		change.backend = change.previousBackend
	default:
		change.backend = s.regularBackend(change.target)
	}
	change.ready, change.picture, change.ack, change.received = false, false, false, false
	s.resetCodecTimer()
	event := Event{Kind: "video-codec-prepare", ID: change.nativeID(), Codec: change.target, Backend: change.backend}
	if !hostio.IsColorCodec(change.target) && (hostio.IsColorCodec(s.videoCodec) || hostio.IsColorCodec(change.previous)) {
		event.Bitrate = s.rateBaseline
	}
	s.events.send(event)
}

func (s *hostSession) handleCodecCommand(data []byte) (bool, error) {
	var reply hostio.QualityMessage
	if json.Unmarshal(data, &reply) != nil {
		return false, nil
	}
	change := s.codecChange
	if reply.Kind == "color-lost" {
		if s.videoCodec == reply.Codec && hostio.IsAdvancedColor(reply.Codec) {
			if change != nil {
				if change.target == reply.Codec {
					return true, s.failCodecChange(reply.Error)
				}
				return true, nil
			}
			s.restoreRegularColor(reply.Error)
		}
		return true, nil
	}
	if change == nil || (reply.Kind != "codec-prepared" && reply.Kind != "codec-prepare-failed") {
		return false, nil
	}
	if reply.ID != change.nativeID() || reply.Codec != change.target {
		return true, nil
	}
	if reply.Kind == "codec-prepare-failed" {
		return true, s.failCodecChange(reply.Error)
	}
	change.ready, change.encoder, change.capture = true, reply.Encoder, reply.Capture
	s.announceCodecTrack()
	return true, nil
}

func (s *hostSession) observeCodecFrame(frame hostio.Frame) {
	change := s.codecChange
	if !change.ack && !change.picture && matchingVideoKeyframe(change.target, frame) {
		change.picture = true
		s.announceCodecTrack()
	}
}

func (s *hostSession) announceCodecTrack() {
	change := s.codecChange
	if change.ack || !change.ready || !change.picture {
		return
	}
	change.ack = true
	s.resetCodecTimer()
	s.sendQuality(hostio.QualityMessage{Kind: "codec-track", ID: change.request.ID, Codec: change.target})
}

func (s *hostSession) failCodecChange(reason string) error {
	change := s.codecChange
	if reason == "" {
		reason = "无法启动视频编码器"
	}
	if change.restoring && hostio.IsAdvancedColor(change.target) {
		change.target, change.failure = s.regularColorTarget(), reason
		s.beginCodecTrial()
		return nil
	}
	if change.restoring && change.target != hostio.CodecH264 && !change.ack && s.codecAvailable(hostio.CodecH264) {
		change.target, change.failure = hostio.CodecH264, reason
		s.beginCodecTrial()
		return nil
	}
	if change.restoring || change.ack && !hostio.IsAdvancedColor(change.target) {
		s.sendVideoFatal(change.request.ID, reason)
		return errors.New(reason)
	}
	if change.request.Preference == hostio.CodecAuto && change.target == hostio.CodecH265 && s.codecAvailable(hostio.CodecH264) {
		change.target = hostio.CodecH264
	} else {
		change.target, change.restoring, change.failure = change.previous, true, reason
		if hostio.IsColorCodec(change.previous) && s.color.channel.ReadyState() != webrtc.DataChannelStateOpen {
			change.target = s.regularColorTarget()
		}
	}
	s.beginCodecTrial()
	return nil
}

func (s *hostSession) regularColorTarget() string {
	target := s.codecPreference
	if target == hostio.CodecAuto || !s.codecAvailable(target) {
		target = s.automaticCodec()
	}
	return target
}

// automaticCodec matches the choice selectVideoCodec makes at startup.
func (s *hostSession) automaticCodec() string {
	if s.hostCodec != "" && s.codecAvailable(s.hostCodec) {
		return s.hostCodec
	}
	if s.codecAvailable(hostio.CodecH265) && !(s.softDecodeH265 && s.codecAvailable(hostio.CodecH264)) {
		return hostio.CodecH265
	}
	return hostio.CodecH264
}

// backendFor resolves the encoder for codec: the viewer's request, then the
// host owner's choice, then automatic (empty). Unlisted names are ignored.
func (s *hostSession) backendFor(codec, requested string) string {
	if requested != "" && slices.Contains(hostio.EncodersFor(s.encoders, codec), requested) {
		return requested
	}
	if codec == s.hostCodec {
		return s.hostBackend
	}
	return ""
}

func (s *hostSession) requestedBackend(request hostio.QualityMessage, codec string) string {
	if codec != request.Preference {
		return s.backendFor(codec, "")
	}
	return s.backendFor(codec, request.PreferredBackend)
}

func (s *hostSession) regularBackend(codec string) string {
	return s.requestedBackend(hostio.QualityMessage{Preference: s.codecPreference, PreferredBackend: s.backendPreference}, codec)
}

func (s *hostSession) restoreRegularColor(reason string) {
	if s.codecChange != nil || !hostio.IsAdvancedColor(s.videoCodec) {
		return
	}
	request := hostio.QualityMessage{ID: "color-fallback", Preference: s.codecPreference, PreferredBackend: s.backendPreference}
	target := s.regularColorTarget()
	s.pendingVideo = &request
	s.codecChange = &videoCodecChange{request: request, target: target, previous: hostio.CodecH264,
		previousBackend: s.regularBackend(hostio.CodecH264), restoring: true, failure: reason}
	s.inputState.generation.Add(1)
	s.beginCodecTrial()
}

func (s *hostSession) finishCodecChange(kind, reason string) {
	id := s.codecChange.request.ID
	s.videoTimer.Stop()
	s.videoTimer, s.videoTimeout = nil, nil
	s.codecChange, s.pendingVideo = nil, nil
	s.inputState.generation.Add(1)
	s.videoStarted, s.rateConfirmed = false, false
	s.clearRejection()
	if !hostio.IsColorCodec(s.videoCodec) && s.color != nil {
		s.color.reset()
	}
	s.sendCodecState(kind, id, reason)
	s.offerStreamModes()
	s.events.send(Event{Kind: "video-codec-active"})
	if s.mainVideoPaused() {
		s.events.send(Event{Kind: "video-pause"})
	} else {
		s.events.send(Event{Kind: "keyframe"})
	}
	if kind == "codec-applied" {
		s.syncMultiScreenCodec()
		s.syncWindowCodec()
	}
}
