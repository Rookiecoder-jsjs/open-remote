// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"encoding/json"
	"slices"
	"time"

	"github.com/pepedd864/open-remote/internal/filetransfer"
	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

func (s *viewerSession) handleChannel(peer *webrtc.PeerConnection, dc *webrtc.DataChannel) {
	onActive := func(callback func(webrtc.DataChannelMessage)) func(webrtc.DataChannelMessage) {
		return func(message webrtc.DataChannelMessage) {
			s.mediaOutput.withActive(peer, func() { callback(message) })
		}
	}
	if s.accepted.Mode == sigproto.ModeDisplay && dc.Label() != "input-v1" && dc.Label() != "quality-v1" && dc.Label() != hostio.FECChannel {
		dc.Close()
		return
	}
	if s.accepted.Mode != sigproto.ModeControl && s.accepted.Mode != sigproto.ModeDisplay &&
		dc.Label() != hostio.ColorChannel && dc.Label() != hostio.CursorChannel &&
		dc.Label() != hostio.FECChannel &&
		dc.Label() != "quality-v1" && dc.Label() != "display-v1" && dc.Label() != hostio.MultiScreenChannel &&
		dc.Label() != hostio.WindowChannel &&
		!(dc.Label() == "file-v1" && s.accepted.Files) {
		dc.Close()
		return
	}
	switch dc.Label() {
	case hostio.MultiScreenChannel:
		s.bindMultiScreenChannel(dc)
	case hostio.WindowChannel:
		s.bindWindowChannel(dc)
	case hostio.FECChannel:
		if s.fec == nil {
			dc.Close()
			return
		}
		dc.OnMessage(func(message webrtc.DataChannelMessage) {
			if !message.IsString {
				s.fec.onFEC(message.Data)
			}
		})
	case hostio.ColorChannel:
		if !s.allowColor(hostio.CodecRGB) && !s.allowColor(hostio.CodecHDR) {
			dc.Close()
			return
		}
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			s.colorFrame(dc, message)
		}))
	case hostio.CursorChannel:
		var lastPNG []byte
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			if !message.IsString {
				return
			}
			if cursor, valid := hostio.DecodeCursorMessage(message.Data, lastPNG); valid {
				if cursor.Visible {
					// Hidden shape snapshots do not change the visible
					// delta base, so older peers remain compatible.
					lastPNG = cursor.PNG
				}
				s.out.event(Event{Kind: "cursor-state", Cursor: cursor})
			}
		}))
		dc.OnClose(func() {
			s.mediaOutput.withActive(peer, func() {
				s.out.event(Event{Kind: "cursor-state", Cursor: &hostio.CursorState{}})
			})
		})
	case "display-v1":
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			s.handleDisplayChannelMessage(dc, message)
		}))
	case "quality-v1":
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			s.handleQualityChannelMessage(dc, message)
		}))
	case hostio.UnlockChannel:
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			var reply hostio.UnlockReply
			if message.IsString && len(message.Data) <= hostio.UnlockMessageLimit &&
				json.Unmarshal(message.Data, &reply) == nil && reply.Valid() {
				s.out.event(Event{Kind: "unlock-result", Unlock: &reply})
			}
		}))
	case "launch-v1":
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			s.handleLaunchChannelMessage(message)
		}))
	case hostio.MicrophoneControl, hostio.MicrophoneMedia:
		if dc.Label() == hostio.MicrophoneControl {
			s.bindMicrophoneControl(peer, dc)
		}
		dc.OnClose(func() {
			s.mediaOutput.withActive(peer, func() { s.out.event(Event{Kind: "microphone-unavailable"}) })
		})
	case hostio.GamepadControl, hostio.GamepadMotion:
		if dc.Label() == hostio.GamepadControl {
			s.bindGamepadControl(peer, dc)
		}
		dc.OnClose(func() {
			s.mediaOutput.withActive(peer, func() { s.out.event(Event{Kind: "gamepad-unavailable"}) })
		})
	case "input-v1", "motion-v1":
	case "clipboard-v1":
		if !s.accepted.Clipboard {
			dc.Close()
			return
		}
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			if clip, valid := hostio.ParseClipboard(message.Data, true); message.IsString && valid {
				s.out.event(Event{Kind: "clipboard", Clip: &clip})
			}
		}))
	case hostio.ClipboardChannel:
		if !s.accepted.Clipboard {
			dc.Close()
			return
		}
		var receiver hostio.ClipboardReceiver
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			if clip, valid := receiver.Receive(message, true); valid {
				s.out.event(Event{Kind: hostio.ClipboardChannel, RichClip: &clip})
			}
		}))
	case "file-v1":
		if !s.accepted.Files {
			dc.Close()
			return
		}
		dc.OnMessage(onActive(func(message webrtc.DataChannelMessage) {
			var reply filetransfer.Message
			if message.IsString && len(message.Data) <= 1024 && json.Unmarshal(message.Data, &reply) == nil {
				select {
				case s.fileReplies <- reply:
				default:
				}
			}
		}))
	default:
		dc.Close()
		return
	}
	dc.OnOpen(func() {
		select {
		case s.opens <- peerChannel{peer: peer, channel: dc}:
		case <-s.ctx.Done():
		}
	})
}

func (s *viewerSession) syncCursorSubscription() {
	dc := s.channels[hostio.CursorChannel]
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	if s.cursorWanted {
		_ = dc.SendText("subscribe")
	} else {
		_ = dc.SendText("unsubscribe")
	}
}

func (s *viewerSession) handleDisplayChannelMessage(dc *webrtc.DataChannel, message webrtc.DataChannelMessage) {
	var reply hostio.DisplayMessage
	if !message.IsString || len(message.Data) > hostio.MaxDisplayListBytes || json.Unmarshal(message.Data, &reply) != nil {
		return
	}
	if reply.Kind == "list" && hostio.ValidDisplayList(reply) {
		s.displayMu.Lock()
		s.displayList = reply
		s.displayMu.Unlock()
		s.out.event(Event{Kind: "display-list", Current: reply.Current, Displays: reply.Displays, MaxVirtual: reply.MaxVirtual})
		return
	}
	s.displayMu.Lock()
	match := s.displayPendingID != "" && reply.ID == s.displayPendingID
	if match && reply.Kind == "applied" && s.displayPendingTarget == "" && hostio.ValidDisplayID(reply.Display) {
		s.displayPendingTarget = reply.Display
	}
	if match && (reply.Kind == "applied" || reply.Kind == "confirmed") {
		match = hostio.ValidDisplayID(reply.Display) && reply.Display == s.displayPendingTarget
	}
	if match && (reply.Kind == "confirmed" || reply.Kind == "error") {
		if reply.Kind == "confirmed" && reply.Display == s.displayPendingTarget {
			s.displayList.Current = reply.Display
			s.displayEpoch = reply.ID
		}
		if reply.Kind == "error" && !reply.Fatal && reply.InputEpoch == reply.ID {
			s.displayEpoch = reply.ID
		}
		s.displayPendingID = ""
		s.displayPendingSlot = 0
		s.displayPendingTarget = ""
		s.displaySeen = false
	}
	s.displayMu.Unlock()
	if match && (reply.Kind == "applied" || reply.Kind == "confirmed" || reply.Kind == "error" || reply.Kind == "waiting") {
		s.out.event(Event{Kind: "display-" + reply.Kind, ID: reply.ID, Display: reply.Display, Error: reply.Error, Fatal: reply.Fatal, Retryable: reply.Retryable, Status: reply.Status})
		if reply.Kind == "error" && reply.Fatal {
			ack, _ := json.Marshal(hostio.DisplayMessage{Kind: "fatal-received", ID: reply.ID})
			_ = dc.SendText(string(ack))
		}
	}
}

func (s *viewerSession) sendAWDLRisk(dc *webrtc.DataChannel) {
	if dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && s.awdlRisk != nil {
		if body, err := json.Marshal(hostio.QualityMessage{Kind: hostio.AWDLRisk, AWDLRisk: s.awdlRisk}); err == nil {
			_ = dc.SendText(string(body))
		}
	}
}

func (s *viewerSession) syncMediaPause() {
	if !s.mediaPauseDirty || s.accepted.Mode == sigproto.ModeDisplay {
		return
	}
	dc := s.channels["quality-v1"]
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	paused := s.mediaPaused
	if body, err := json.Marshal(hostio.QualityMessage{Kind: hostio.MediaPause, Paused: &paused}); err == nil && dc.SendText(string(body)) == nil {
		s.mediaPauseDirty = false
	}
}

// Called with the active media lock held via onActive.
func (s *viewerSession) handleQualityChannelMessage(dc *webrtc.DataChannel, message webrtc.DataChannelMessage) {
	var reply hostio.QualityMessage
	// Room for the host's display mode list.
	if !message.IsString || len(message.Data) > 16384 || json.Unmarshal(message.Data, &reply) != nil {
		return
	}
	switch reply.Kind {
	case "frame-clock-pong":
		s.frameClock.observe(s.mediaOutput.active, reply, time.Now())
	case hostio.SecondDisplayViewOnly:
		if s.accepted.Mode == sigproto.ModeDisplay && reply.ViewOnly != nil {
			s.out.event(Event{Kind: reply.Kind, ViewOnly: reply.ViewOnly})
		}
	case hostio.SystemAudioUnavailable, hostio.SystemAudioRestored:
		if s.accepted.Audio && s.accepted.Mode != sigproto.ModeDisplay {
			s.out.event(Event{Kind: reply.Kind})
		}
	case "codec-track":
		if hostio.ValidQualityID(reply.ID) && hostio.ValidCodecPreference(reply.Codec) && reply.Codec != hostio.CodecAuto {
			if hostio.IsAdvancedColor(reply.Codec) && !s.allowColor(reply.Codec) {
				return
			}
			wasColor := hostio.IsAdvancedColor(s.mediaOutput.activeCodec)
			s.mediaOutput.activeCodec = reply.Codec
			s.color.request, s.color.shown, s.color.firstSerial, s.color.lastSerial = reply.ID, false, 0, 0
			s.color.display = ""
			if wasColor || hostio.IsAdvancedColor(reply.Codec) {
				s.out.event(Event{Kind: "color-track", ID: reply.ID, Codec: reply.Codec})
			}
			body, _ := json.Marshal(hostio.QualityMessage{Kind: "codec-received", ID: reply.ID, Codec: reply.Codec})
			_ = dc.SendText(string(body))
		}
	case "codec-options", "codec-applied", "codec-error":
		if reply.Kind == "codec-options" && s.mediaOutput.activeCodec == "" && hostio.ValidCodecPreference(reply.Codec) {
			s.mediaOutput.activeCodec = reply.Codec
		}
		for i := range reply.Codecs {
			reply.Codecs[i].SoftwareDecode = slices.Contains(SoftwareCodecs, reply.Codecs[i].Codec)
		}
		s.out.event(Event{Kind: reply.Kind, ID: reply.ID, Error: reply.Error, ErrorCode: reply.ErrorCode, Codec: reply.Codec,
			CodecPreference: hostio.JoinCodecChoice(reply.Preference, reply.PreferredBackend), Codecs: reply.Codecs,
			Encoder: displayText(reply.Encoder), Capture: displayText(reply.Capture),
			ColorDiagnostics: hostio.SanitizeColorDiagnostics(reply.ColorDiagnostics)})
	case "stream-offer", "stream-options":
		if reply.StreamCapsVersion != hostio.StreamCapsVersion || reply.Codec != hostio.CodecH265 ||
			!hostio.ValidQualityID(reply.ID) || !hostio.ValidStreamModes(reply.StreamModes) || !hostio.ValidStreamBlocks(reply.StreamBlocks) {
			return
		}
		if reply.Kind == "stream-offer" {
			s.mediaOutput.streamOffer = reply.ID
			s.mediaOutput.streamID = ""
		} else {
			if s.mediaOutput.streamOffer != reply.ID {
				return
			}
			s.mediaOutput.streamID = reply.ID
		}
		s.out.event(Event{Kind: reply.Kind, StreamCapsVersion: reply.StreamCapsVersion, ID: reply.ID, Codec: reply.Codec, StreamModes: reply.StreamModes, StreamBlocks: reply.StreamBlocks})
	case "capabilities":
		if reply.Version == 1 {
			if reply.MaxBitrate < hostio.MinVideoBitrate || reply.MaxBitrate > hostio.MaxVideoBitrate {
				reply.MaxBitrate = 0
			}
			s.out.event(Event{Kind: "quality-ready", NativeTouch: reply.NativeTouch, VideoFormat: reply.VideoFormat && hostio.ValidVideoState(reply), ExtendedSizes: reply.ExtendedSizes,
				LimitWidth: reply.LimitWidth, LimitHeight: reply.LimitHeight, Width: reply.Width, Height: reply.Height, FPS: reply.FPS,
				Modes: reply.Modes, Mode: reply.Mode, Encoder: displayText(reply.Encoder), Capture: displayText(reply.Capture), MaxBitrate: reply.MaxBitrate,
				EncoderBackend: hostio.ValidEncoderBackend(reply.EncoderBackend), EncoderFallback: reply.EncoderFallback,
				EncoderFallbackReason: hostio.SanitizeTelemetryText(reply.EncoderFallbackReason, 120),
				GPUName:               hostio.SanitizeTelemetryText(reply.GPUName, 128), GPUDriverVersion: hostio.SanitizeTelemetryText(reply.GPUDriverVersion, 64),
				HostEnv: hostio.SanitizeHostEnv(reply.HostEnv), ColorDiagnostics: hostio.SanitizeColorDiagnostics(reply.ColorDiagnostics)})
		}
	case "video-adapted":
		if hostio.ValidVideoState(reply) {
			s.out.event(Event{Kind: reply.Kind, AdaptationNotice: reply.AdaptationNotice, LimitWidth: reply.LimitWidth, LimitHeight: reply.LimitHeight,
				Width: reply.Width, Height: reply.Height, FPS: reply.FPS, Modes: reply.Modes, Mode: reply.Mode,
				Encoder: displayText(reply.Encoder), Capture: displayText(reply.Capture)})
		}
	case "video-applied", "video-error":
		if len(reply.ID) > 0 && len(reply.ID) <= 48 && (reply.Kind == "video-error" || hostio.ValidVideoState(reply)) {
			if reply.ID == s.mediaOutput.streamTrial {
				s.mediaOutput.streamTrial = ""
			}
			s.out.event(Event{Kind: reply.Kind, NativePixels: reply.NativePixels, ID: reply.ID, Error: reply.Error, ErrorCode: reply.ErrorCode, Fatal: reply.Fatal, LimitWidth: reply.LimitWidth, LimitHeight: reply.LimitHeight, Width: reply.Width, Height: reply.Height, FPS: reply.FPS, Encoder: displayText(reply.Encoder), Capture: displayText(reply.Capture)})
			if reply.Kind == "video-error" && reply.Fatal {
				receipt, _ := json.Marshal(hostio.QualityMessage{Kind: "video-fatal-received", ID: reply.ID})
				_ = dc.SendText(string(receipt))
			}
		}
	case "capture-state":
		encoder, capture := displayText(reply.Encoder), displayText(reply.Capture)
		backend := hostio.ValidEncoderBackend(reply.EncoderBackend)
		fallbackReason := hostio.SanitizeTelemetryText(reply.EncoderFallbackReason, 120)
		gpuName := hostio.SanitizeTelemetryText(reply.GPUName, 128)
		gpuDriver := hostio.SanitizeTelemetryText(reply.GPUDriverVersion, 64)
		if encoder != "" || capture != "" || backend != "" || reply.EncoderFallback || fallbackReason != "" {
			s.out.event(Event{Kind: "capture-state", Encoder: encoder, Capture: capture,
				EncoderBackend: backend, EncoderFallback: reply.EncoderFallback,
				EncoderFallbackReason: fallbackReason, GPUName: gpuName, GPUDriverVersion: gpuDriver})
		}
	case "host-input-diagnostics":
		if s.observeStartup && reply.InputDiagnostics != nil {
			s.out.event(Event{Kind: reply.Kind, HostInput: reply.InputDiagnostics})
		}
	case "host-startup":
		if s.observeStartup && reply.Startup.Valid() {
			s.out.event(Event{Kind: reply.Kind, Startup: reply.Startup})
		}
	case hostio.StreamHealthSample:
		if s.observeStreamHealth && reply.StreamHealth != nil {
			s.out.event(Event{Kind: reply.Kind, StreamHealth: reply.StreamHealth})
		}
	case "frame-stats":
		clamp := func(ms float64) float64 { return max(0, min(ms, 10_000)) }
		capture := hostio.ValidCaptureMs(reply.CaptureMs)
		present := hostio.ValidPresentFPS(reply.PresentFPS)
		sender := senderIntervalFromQuality(reply)
		s.out.event(Event{Kind: "frame-stats", CaptureMs: capture, CaptureSource: hostio.ValidCaptureSource(reply.CaptureSource, capture),
			EncodeMs: clamp(reply.EncodeMs), SendMs: clamp(reply.SendMs), PresentFPS: present,
			AssembleMs: s.mediaOutput.assembleAverage(), SenderIntervalMs: sender,
			Encoder: displayText(reply.Encoder), EncoderBackend: hostio.ValidEncoderBackend(reply.EncoderBackend),
			EncoderFallback: reply.EncoderFallback, EncoderFallbackReason: hostio.SanitizeTelemetryText(reply.EncoderFallbackReason, 120),
			GPUName: hostio.SanitizeTelemetryText(reply.GPUName, 128), GPUDriverVersion: hostio.SanitizeTelemetryText(reply.GPUDriverVersion, 64)})
	case hostio.AWDLRisk:
		if reply.AWDLRisk != nil && s.accepted.Mode != sigproto.ModeDisplay {
			s.out.event(Event{Kind: hostio.AWDLRisk, AWDLRisk: reply.AWDLRisk})
		}
	case "session-state":
		if hostio.ValidSessionState(reply) {
			s.out.event(Event{Kind: "session-state", ID: reply.ID, Session: reply.Session})
		}
	case "mode-applied", "mode-error":
		if hostio.ValidQualityID(reply.ID) {
			s.out.event(Event{Kind: reply.Kind, ID: reply.ID, Error: reply.Error, Mode: reply.Mode, Modes: reply.Modes, Width: reply.Width, Height: reply.Height, Encoder: displayText(reply.Encoder), Capture: displayText(reply.Capture)})
		}
	case "applied", "error":
		if len(reply.ID) > 0 && len(reply.ID) <= 48 {
			s.out.event(Event{Kind: "quality-" + reply.Kind, ID: reply.ID, Bitrate: reply.Bitrate, Target: reply.Target, Error: reply.Error, ErrorCode: reply.ErrorCode})
		}
	}
}

func (s *viewerSession) handleLaunchChannelMessage(message webrtc.DataChannelMessage) {
	var reply hostio.LaunchMessage
	if !message.IsString || len(message.Data) > 1024 || json.Unmarshal(message.Data, &reply) != nil || !hostio.ValidLaunchResult(reply) {
		return
	}
	s.out.event(Event{
		Kind:   "launch-result",
		ID:     reply.ID,
		AppID:  reply.AppID,
		OK:     reply.OK,
		Status: reply.Status,
		Error:  reply.Error,
	})
}

func (s *viewerSession) handleCommand(cmd Command, ok bool) bool {
	if !ok || cmd.Kind == "stop" {
		return true
	}
	switch cmd.Kind {
	case "multiscreen-presentation":
		m := &s.multiScreen
		m.mu.Lock()
		m.split = cmd.Enabled
		m.mu.Unlock()
		return false
	case "multiscreen-set":
		s.setMultiScreen(cmd.Enabled)
		return false
	case hostio.MediaPause:
		if s.accepted.Mode != sigproto.ModeDisplay && s.mediaPaused != cmd.Paused {
			s.mediaPaused = cmd.Paused
			s.mediaPauseDirty = true
			s.syncMediaPause()
		}
		return false
	case "window-list-request", "window-open", "window-close", "window-resize", "window-focus", "window-keyframe", "window-main-pause":
		s.handleWindowCommand(cmd)
		return false
	case "unlock-request":
		s.handleUnlockCommand(cmd.Unlock)
		return false
	case "microphone-start", "microphone-stop", "microphone-packet":
		s.handleMicrophoneCommand(cmd)
		return false
	case "gamepad-connect", "gamepad-state", "gamepad-disconnect":
		s.handleGamepadCommand(cmd)
		return false
	}
	if !s.isConnected {
		if cmd.Kind == "display-set" || cmd.Kind == "display-add" || cmd.Kind == "display-remove" || cmd.Kind == "display-config" || cmd.Kind == "display-primary" {
			s.out.event(Event{Kind: "display-error", ID: cmd.ID, Error: "连接已中断"})
		} else if cmd.Kind == "launch-app" {
			s.out.event(Event{Kind: "launch-result", ID: cmd.ID, AppID: cmd.AppID, OK: false, Error: "连接已中断"})
		}
		return false
	}
	switch cmd.Kind {
	case "request-keyframe":
		for _, receiver := range s.pc.GetReceivers() {
			if track := receiver.Track(); track != nil && track.Kind() == webrtc.RTPCodecTypeVideo {
				requestVideoKeyframe(s.pc, track)
			}
		}
	case "display-set", "display-add", "display-remove", "display-config", "display-primary":
		kind := cmd.Kind[len("display-"):]
		if kind == "set" {
			kind = "select"
		}
		request := hostio.DisplayMessage{Kind: kind, ID: cmd.ID, Display: cmd.Display, Width: cmd.Width, Height: cmd.Height, Scale: cmd.Scale, SystemScale: cmd.SystemScale, RefreshMilliHz: cmd.RefreshMilliHz}
		request.ColorFrame = true
		s.displayMu.Lock()
		if s.displayPendingID != "" && s.displayPendingID == cmd.ID {
			s.displayMu.Unlock()
			return false
		}
		control := s.accepted.Mode == sigproto.ModeControl
		allowed := hostio.AllowsDisplayRequest(s.displayList, request, control) && s.displayPendingID == ""
		if allowed {
			s.displayPendingID = cmd.ID
			s.displayPendingSlot = 0
			s.displayPendingTarget = ""
			if kind == "select" {
				s.displayPendingTarget = cmd.Display
			}
			s.displaySeen = false
		}
		s.displayMu.Unlock()
		if allowed {
			if dc := s.channels["display-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
				if data, e := json.Marshal(request); e == nil && dc.SendText(string(data)) == nil {
					return false
				}
			}
		}
		s.displayMu.Lock()
		if allowed && s.displayPendingID == cmd.ID {
			s.displayPendingID = ""
			s.displayPendingSlot = 0
			s.displayPendingTarget = ""
		}
		s.displayMu.Unlock()
		s.out.event(Event{Kind: "display-error", ID: cmd.ID, Error: "显示器不可用"})
	case "display-refresh":
		if dc := s.channels["display-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
			_ = dc.SendText(`{"kind":"refresh"}`)
		}
	case "display-confirm":
		s.displayMu.Lock()
		allowed := s.displayPendingID != "" && s.displayPendingID == cmd.ID && s.displaySeen
		s.displayMu.Unlock()
		if allowed {
			if dc := s.channels["display-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
				data, _ := json.Marshal(hostio.DisplayMessage{Kind: "confirm", ID: cmd.ID})
				_ = dc.SendText(string(data))
			}
		}
	case "display-retry":
		s.displayMu.Lock()
		allowed := s.displayPendingID != "" && s.displayPendingID == cmd.ID
		s.displayMu.Unlock()
		if allowed {
			if dc := s.channels["display-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
				data, _ := json.Marshal(hostio.DisplayMessage{Kind: "retry", ID: cmd.ID})
				_ = dc.SendText(string(data))
			}
		}
	case "video-color-rendered":
		s.colorRendered(s.channels["quality-v1"], cmd)
	case "video-color-lost":
		if s.allowColor(cmd.Codec) {
			s.mediaOutput.withActive(s.pc, func() {
				if cmd.Codec != s.mediaOutput.activeCodec {
					return
				}
				if dc := s.channels["quality-v1"]; dc != nil {
					request := hostio.QualityMessage{Kind: "color-unavailable", ID: "color-fallback", Codec: cmd.Codec}
					body, _ := json.Marshal(request)
					_ = dc.SendText(string(body))
				}
			})
		}
	case "video-codec-set":
		codec, backend := hostio.SplitCodecChoice(cmd.Codec)
		request := hostio.QualityMessage{Kind: "set-codec", ID: cmd.ID, Preference: codec, PreferredBackend: backend}
		if dc := s.channels["quality-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && hostio.ValidCodecRequest(request) {
			if body, err := json.Marshal(request); err == nil && dc.SendText(string(body)) == nil {
				return false
			}
		}
		s.out.event(Event{Kind: "codec-error", ID: cmd.ID, Error: "无法发送编码切换请求"})
	case "stream-answer", "video-presented":
		s.mediaOutput.withActive(s.pc, func() {
			if cmd.Kind == "stream-answer" && cmd.ID != s.mediaOutput.streamOffer || cmd.Kind == "video-presented" && cmd.ID != s.mediaOutput.streamTrial {
				return
			}
			request := hostio.QualityMessage{Kind: cmd.Kind, ID: cmd.ID, StreamCapsVersion: hostio.StreamCapsVersion, Codec: hostio.CodecH265, StreamModes: cmd.StreamModes, Width: cmd.Width, Height: cmd.Height}
			if dc := s.channels["quality-v1"]; dc != nil && hostio.ValidStreamControl(request) {
				if data, err := json.Marshal(request); err == nil {
					_ = dc.SendText(string(data))
				}
			}
		})
	case "video-format-set":
		var streamID string
		if cmd.NativePixels {
			s.mediaOutput.withActive(s.pc, func() {
				streamID = s.mediaOutput.streamID
				if streamID != "" {
					s.mediaOutput.streamTrial = cmd.ID
				}
			})
			if streamID == "" {
				s.out.event(Event{Kind: "video-error", ID: cmd.ID, Error: "主被控尚未协商此分辨率"})
				return false
			}
		}
		request := hostio.QualityMessage{Kind: "set-video", NativePixels: cmd.NativePixels, StreamID: streamID, ID: cmd.ID, LimitWidth: cmd.LimitWidth, LimitHeight: cmd.LimitHeight, FPS: cmd.FPS, FixedSize: cmd.FixedSize}
		if dc := s.channels["quality-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && hostio.ValidVideoFormat(request) {
			if body, e := json.Marshal(request); e == nil && dc.SendText(string(body)) == nil {
				return false
			}
		}
		s.out.event(Event{Kind: "video-error", ID: cmd.ID, Error: "无法发送视频格式请求"})
	case hostio.AWDLRisk:
		if cmd.AWDLRisk != nil && s.accepted.Mode != sigproto.ModeDisplay {
			s.awdlRisk = cmd.AWDLRisk
			s.sendAWDLRisk(s.channels["quality-v1"])
		}
	case "session-set":
		request := hostio.QualityMessage{Kind: "set-session", ID: cmd.ID, Session: cmd.Session}
		if dc := s.channels["quality-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && hostio.ValidSessionRequest(request) {
			if body, err := json.Marshal(request); err == nil && dc.SendText(string(body)) == nil {
				return false
			}
		}
		s.out.event(Event{Kind: "session-error", ID: cmd.ID, Error: "无法发送会话设置"})
	case "display-mode-set":
		request := hostio.QualityMessage{Kind: "set-mode", ID: cmd.ID, Mode: cmd.Mode}
		if dc := s.channels["quality-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && hostio.ValidModeRequest(request) {
			if body, err := json.Marshal(request); err == nil && dc.SendText(string(body)) == nil {
				return false
			}
		}
		s.out.event(Event{Kind: "mode-error", ID: cmd.ID, Error: "无法切换分辨率"})
	case "quality-set":
		request := hostio.QualityMessage{Kind: "set", ID: cmd.ID, Bitrate: cmd.Bitrate, AutoBitrate: cmd.AutoBitrate}
		if dc := s.channels["quality-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && hostio.ValidQualityRequest(request) {
			if body, err := json.Marshal(request); err == nil && dc.SendText(string(body)) == nil {
				return false
			}
		}
		s.out.event(Event{Kind: "quality-error", ID: cmd.ID, Error: "无法发送码率请求"})
	case "cursor-stream":
		s.cursorWanted = cmd.Enabled
		s.syncCursorSubscription()
	case "input":
		s.forwardInput(cmd.Input)
	case "clipboard":
		if dc := s.channels["clipboard-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
			if _, valid := hostio.ParseClipboard(cmd.Clip, false); valid {
				_ = dc.SendText(string(cmd.Clip))
			}
		}
	case hostio.ClipboardChannel:
		if !s.accepted.Clipboard {
			return false
		}
		if clip, valid := hostio.ParseRichClipboard(cmd.Clip, false); len(clip.ID) > 0 && len(clip.ID) <= 64 {
			failed := func() {
				s.out.event(Event{Kind: hostio.ClipboardChannel, RichClip: &hostio.RichClipboard{
					Action: "unavailable", ID: clip.ID,
				}})
			}
			if !valid || !s.richClipboard.Submit(s.ctx, clip, failed) {
				failed()
			}
		}
	case "file":
		if dc := s.channels["file-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && !s.uploading {
			s.uploading = true
			go func(path string) { s.uploadDone <- sendFile(s.ctx, dc, s.fileReplies, path, s.out) }(cmd.Path)
		}
	case "launch-app":
		request := hostio.LaunchMessage{Kind: "launch-app", ID: cmd.ID, AppID: cmd.AppID}
		if dc := s.channels["launch-v1"]; s.accepted.Mode == sigproto.ModeControl && dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen && hostio.ValidLaunchRequest(request) {
			if body, err := json.Marshal(request); err == nil && dc.SendText(string(body)) == nil {
				return false
			}
		}
		s.out.event(Event{Kind: "launch-result", ID: cmd.ID, AppID: cmd.AppID, OK: false, Error: "对方未开启控制权限或不支持快捷启动"})
	}
	return false
}

// displayText keeps a short, printable label from the host.
func displayText(s string) string {
	if len(s) > 48 {
		return ""
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return ""
		}
	}
	return s
}

func (s *viewerSession) forwardInput(raw json.RawMessage) {
	d := &s.inputDiagnostics
	d.Received++
	s.displayMu.Lock()
	switching, epoch := s.displayPendingID != "", s.displayEpoch
	s.displayMu.Unlock()
	if switching {
		d.Switching++
		return
	}
	input, valid := hostio.ParseInput(raw)
	display := s.accepted.Mode == sigproto.ModeDisplay
	if !valid || len(raw) > 384 || display && (!input.ForSecondDisplay() || input.MultiScreenEpoch != 0 || input.WindowEpoch != 0) || !s.allowsMultiScreenInput(input) || !s.allowsWindowInput(input) {
		d.Invalid++
		return
	}
	input.DisplayEpoch, input.RouteEpoch = epoch, ""
	label := "input-v1"
	// Targeted mouse moves share the reliable click lane, preserving drag order
	// across display/window boundaries. Single-screen motion retains its low-latency lane.
	if input.IsMotion() && !display && input.MultiScreenEpoch == 0 && input.WindowEpoch == 0 {
		label = "motion-v1"
	}
	dc := s.channels[label]
	if dc == nil || dc.ReadyState() != webrtc.DataChannelStateOpen {
		d.ChannelDown++
		return
	}
	if (input.IsMotion() || input.IsTouchMoveOnly() || display && input.Kind == "wheel") && dc.BufferedAmount() >= 16000 {
		d.Backlog++
		return
	}
	body, err := hostio.EncodeInput(input)
	if err != nil || len(body) > 384 || dc.SendText(string(body)) != nil {
		d.SendFailed++
		return
	}
	d.Sent++
}
