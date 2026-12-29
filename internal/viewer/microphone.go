// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"encoding/binary"
	"encoding/json"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

func (s *viewerSession) bindMicrophoneControl(peer *webrtc.PeerConnection, dc *webrtc.DataChannel) {
	dc.OnMessage(func(data webrtc.DataChannelMessage) {
		var result hostio.MicrophoneMessage
		if data.IsString && len(data.Data) <= 256 && json.Unmarshal(data.Data, &result) == nil && result.ValidResult() {
			s.mediaOutput.withActive(peer, func() {
				reason := result.Error
				if result.Detail != "" {
					reason = result.Detail
				}
				s.out.event(Event{Kind: result.Kind, Epoch: result.Epoch, Error: reason, Stage: result.Stage})
			})
		}
	})
}

func (s *viewerSession) openMicrophoneChannel(label string) *webrtc.DataChannel {
	if dc := s.channels[label]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
		return dc
	}
	return nil
}

func (s *viewerSession) maybeEmitMicrophoneAvailable() {
	if !s.micAvailableSent && s.isConnected && s.openMicrophoneChannel(hostio.MicrophoneControl) != nil && s.openMicrophoneChannel(hostio.MicrophoneMedia) != nil {
		s.micAvailableSent = true
		s.out.event(Event{Kind: "microphone-available"})
	}
}

func (s *viewerSession) handleMicrophoneCommand(cmd Command) {
	if s.accepted.Mode != sigproto.ModeControl || cmd.Epoch == 0 {
		return
	}
	if cmd.Kind == "microphone-packet" {
		dc := s.openMicrophoneChannel(hostio.MicrophoneMedia)
		if s.isConnected && dc != nil && len(cmd.Packet) > 0 && len(cmd.Packet) <= hostio.MicrophoneMaxOpus && dc.BufferedAmount() <= 4096 {
			_ = dc.Send(append(binary.BigEndian.AppendUint32(nil, cmd.Epoch), cmd.Packet...))
		}
		return
	}
	control := s.openMicrophoneChannel(hostio.MicrophoneControl)
	request := hostio.MicrophoneMessage{Kind: cmd.Kind, Epoch: cmd.Epoch, InstallDriver: cmd.InstallDriver}
	if request.ValidRequest() && control != nil && (cmd.Kind == "microphone-stop" || s.isConnected && s.openMicrophoneChannel(hostio.MicrophoneMedia) != nil) {
		payload, _ := json.Marshal(request)
		if err := control.SendText(string(payload)); err == nil {
			return
		}
	}
	if cmd.Kind == "microphone-start" {
		s.out.event(Event{Kind: "microphone-error", Epoch: cmd.Epoch, Error: "microphone-link-unavailable"})
	}
}
