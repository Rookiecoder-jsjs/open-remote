// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/binary"
	"encoding/json"
	"sync"

	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pion/webrtc/v4"
)

type hostMicrophone struct {
	mu          sync.Mutex
	events      *eventWriter
	control     *webrtc.DataChannel
	last        uint32
	epoch       uint32
	ready       bool
	setup       bool
	downloading bool
}

func bindMicrophone(pc *webrtc.PeerConnection, events *eventWriter) (*hostMicrophone, error) {
	control, err := pc.CreateDataChannel(hostio.MicrophoneControl, nil)
	if err != nil {
		return nil, err
	}
	lifetime := uint16(60)
	media, err := pc.CreateDataChannel(hostio.MicrophoneMedia, &webrtc.DataChannelInit{MaxPacketLifeTime: &lifetime})
	if err != nil {
		return nil, err
	}
	m := &hostMicrophone{events: events, control: control}
	requests := rateWindow{max: 12}
	control.OnMessage(func(data webrtc.DataChannelMessage) {
		var request hostio.MicrophoneMessage
		if !data.IsString || len(data.Data) > 256 || json.Unmarshal(data.Data, &request) != nil || !request.ValidRequest() {
			return
		}
		m.mu.Lock()
		defer m.mu.Unlock()
		if request.Kind == "microphone-stop" {
			if request.Epoch == m.epoch {
				m.stopLocked()
			}
			return
		}
		if request.Epoch <= m.last || !requests.allow() || pc.ConnectionState() != webrtc.PeerConnectionStateConnected || media.ReadyState() != webrtc.DataChannelStateOpen {
			return
		}
		m.stopLocked()
		m.last, m.epoch = request.Epoch, request.Epoch
		m.setup, m.downloading = request.InstallDriver, false
		m.events.send(Event{Kind: request.Kind, Epoch: request.Epoch, InstallDriver: request.InstallDriver})
	})
	packets := rateWindow{max: 80}
	media.OnMessage(func(data webrtc.DataChannelMessage) {
		if data.IsString || len(data.Data) <= 4 || len(data.Data) > 4+hostio.MicrophoneMaxOpus || !packets.allow() {
			return
		}
		epoch := binary.BigEndian.Uint32(data.Data)
		m.mu.Lock()
		defer m.mu.Unlock()
		if m.ready && epoch == m.epoch && pc.ConnectionState() == webrtc.PeerConnectionStateConnected {
			m.events.send(Event{Kind: "microphone-packet", Epoch: epoch, Packet: data.Data[4:]})
		}
	})
	control.OnClose(m.stop)
	media.OnClose(m.stop)
	return m, nil
}

func (m *hostMicrophone) result(data []byte) {
	var result hostio.MicrophoneMessage
	if len(data) > 256 || json.Unmarshal(data, &result) != nil || !result.ValidResult() {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if result.Epoch != m.epoch {
		return
	}
	if result.Kind == "microphone-setup" {
		// Legacy setup is sent once. A two-stage setup may advance exactly
		// once, so a duplicate progress event cannot renew the viewer timer.
		if !m.ready && (m.setup || (m.downloading && result.Stage == "install")) {
			m.setup, m.downloading = false, result.Stage == "download"
			payload, _ := json.Marshal(result)
			if err := m.control.SendText(string(payload)); err != nil {
				m.stopLocked()
			}
		}
		return
	}
	m.ready = result.Kind == "microphone-ready"
	payload, _ := json.Marshal(result)
	if err := m.control.SendText(string(payload)); err != nil || !m.ready {
		m.stopLocked()
	}
}

func (m *hostMicrophone) stopLocked() {
	if m.epoch != 0 {
		m.events.send(Event{Kind: "microphone-stop", Epoch: m.epoch})
		m.epoch, m.ready = 0, false
		m.setup, m.downloading = false, false
	}
}

func (m *hostMicrophone) stop() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.stopLocked()
}
