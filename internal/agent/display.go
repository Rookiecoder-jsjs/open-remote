// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"encoding/json"
	"fmt"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

func (s *hostSession) sendDisplay(message hostio.DisplayMessage) {
	if s.display.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	if data, err := json.Marshal(message); err == nil {
		if message.Kind == "list" && len(data) > 8192 {
			legacy := message
			legacy.Displays = append([]hostio.DisplayInfo(nil), message.Displays...)
			for i := range legacy.Displays {
				legacy.Displays[i].VirtualModes = nil
				legacy.Displays[i].CurrentMode = nil
			}
			if legacyData, legacyErr := json.Marshal(legacy); legacyErr == nil {
				_ = s.display.SendText(string(legacyData))
			}
		}
		if len(data) <= hostio.MaxDisplayListBytes {
			_ = s.display.SendText(string(data))
		}
	}
}

func (s *hostSession) handleDisplayCommand(data []byte) error {
	var screen hostio.DisplayMessage
	if json.Unmarshal(data, &screen) != nil {
		return nil
	}
	switch screen.Kind {
	case "display-list":
		screen.Kind = "list"
		if hostio.ValidDisplayList(screen) {
			s.displayList = screen
			s.sendDisplay(screen)
			s.refreshMultiScreen()
			s.offerStreamModes()
		}
	case "display-applied":
		if s.displayPending != nil && screen.ID == s.displayPending.ID &&
			(s.displayPending.Kind != "select" || screen.Display == s.displayPending.Display) &&
			(screen.Error != "" || hostio.ValidDisplayID(screen.Display)) {
			if screen.Error != "" {
				s.sendDisplay(hostio.DisplayMessage{Kind: "error", ID: screen.ID, Error: "切换显示器失败，采集已停止", Fatal: true})
				// Wait briefly for the viewer to forward the explicit error
				// to its UI before tearing down an unrecoverable capture.
				deadline := time.NewTimer(3 * time.Second)
			waitForErrorAck:
				for {
					select {
					case receipt := <-s.notice.displayRequests:
						if receipt.peer == s.pc && receipt.message.Kind == "fatal-received" && receipt.message.ID == screen.ID {
							break waitForErrorAck
						}
					case <-deadline.C:
						break waitForErrorAck
					case <-s.ctx.Done():
						break waitForErrorAck
					}
				}
				deadline.Stop()
				return fmt.Errorf("显示器切换失败，采集已停止")
			}
			s.displayPending.Display = screen.Display
			s.displayList.Current = screen.Display
			s.offerStreamModes()
			s.displayMarked = false
			s.displayApplied = true
			// A display swap replaces the capture/encoder; clear any prior
			// encoder rejection backoff and reconfirm the bitrate on the new one.
			s.rateConfirmed = false
			s.clearRejection()
			s.sendDisplay(hostio.DisplayMessage{Kind: "applied", ID: screen.ID, Display: screen.Display})
			if !hostio.IsColorCodec(s.videoCodec) {
				s.resetCaptureVideo()
			} else {
				s.requestDisplayKeyframe()
			}
		}
	case "display-rejected":
		if s.displayPending != nil && screen.ID == s.displayPending.ID {
			message := screen.Error
			if len(message) == 0 || len(message) > 300 {
				message = "显示器不可用，请刷新后重试"
			}
			s.rejectDisplayChange(screen.ID, message, "")
		}
	}
	return nil
}

func (s *hostSession) handleDisplayOpened(openedPeer *webrtc.PeerConnection) {
	if openedPeer != s.pc {
		return
	}
	if hostio.ValidDisplayList(s.displayList) {
		s.sendDisplay(s.displayList)
	}
}

func (s *hostSession) handleDisplayRequest(incoming peerDisplay) {
	if incoming.peer != s.pc {
		return
	}
	request := incoming.message
	if request.Kind == "fatal-received" {
		return
	}
	if request.Kind == "refresh" {
		if s.connected && s.displayPending == nil {
			s.events.send(Event{Kind: "display-refresh"})
		}
		return
	}
	if request.Kind == "retry" {
		if s.displayPending == nil && s.lastDisplayConfirmation.ID == request.ID {
			s.sendDisplay(s.lastDisplayConfirmation)
			return
		}
		if s.displayPending != nil && request.ID == s.displayPending.ID {
			if s.displayApplied {
				if hostio.IsColorCodec(s.videoCodec) {
					s.displayMarked = false
				}
				s.requestDisplayKeyframe()
			}
			if s.displayTimer != nil {
				s.displayTimer.Reset(s.displayWait)
				s.displayTimeout = s.displayTimer.C
			}
		}
		return
	}
	if s.displayPending == nil && s.lastDisplayConfirmation.ID == request.ID {
		s.sendDisplay(s.lastDisplayConfirmation)
		return
	}
	if request.Kind == "confirm" {
		if s.displayPending != nil && s.displayMarked && request.ID == s.displayPending.ID {
			s.inputState.required.Store(request.ID)
			s.lastDisplayConfirmation = hostio.DisplayMessage{Kind: "confirmed", ID: request.ID, Display: s.displayPending.Display}
			s.sendDisplay(s.lastDisplayConfirmation)
			s.finishDisplayChange(request.ID)
		}
		return
	}
	if hostio.IsColorCodec(s.videoCodec) && !request.ColorFrame {
		s.sendDisplay(hostio.DisplayMessage{Kind: "error", ID: request.ID, Error: "请先切回常规色彩，再切换或配置显示器"})
		return
	}
	if !s.connected {
		s.sendDisplay(hostio.DisplayMessage{Kind: "error", ID: request.ID, Error: "连接正在恢复，请稍后重试"})
		return
	}
	control := s.approved.Mode == sigproto.ModeControl
	if !hostio.AllowsDisplayRequest(s.displayList, request, control) {
		s.sendDisplay(hostio.DisplayMessage{Kind: "error", ID: request.ID, Error: "当前显示器不支持这项操作"})
		return
	}
	// The worker associates a bitrate reply with the capture that applied it.
	// A background bitrate update can finish or be rejected during a swap.
	if s.displayPending != nil || s.pendingVideo != nil || s.modePending != "" || s.codecChange != nil || (s.pending != nil && !s.pendingAutomatic) {
		s.sendDisplay(hostio.DisplayMessage{Kind: "error", ID: request.ID, Error: "上一项显示或画质调整尚未完成"})
		return
	}
	s.inputState.generation.Add(1)
	if s.color != nil {
		s.color.latest = nil // Drop the unsent frame from the old display.
	}
	if s.multiScreen.layout.Epoch != 0 {
		s.stopMultiScreen("")
	}
	s.displayPending = &request
	s.displayMarked = false
	s.displayApplied = false
	s.displayTimer = time.NewTimer(s.displayWait)
	s.displayTimeout = s.displayTimer.C
	s.updateCaptureFlow()
	kind := "display-" + request.Kind
	if request.Kind == "select" {
		kind = "display-set"
	}
	s.events.send(Event{Kind: kind, ID: request.ID, Display: request.Display, Width: request.Width, Height: request.Height, Scale: request.Scale, SystemScale: request.SystemScale, RefreshMilliHz: request.RefreshMilliHz})
}

func (s *hostSession) handleDisplayTimeout() {
	if s.displayPending != nil {
		message := "切换仍在进行；如持续无响应，可断开并重新连接"
		if s.displayApplied {
			message = "仍在等待新画面，可重试"
		}
		s.sendDisplay(hostio.DisplayMessage{Kind: "waiting", ID: s.displayPending.ID, Error: message, Retryable: s.displayApplied})
		if s.displayApplied {
			s.requestDisplayKeyframe()
		}
		s.displayTimer.Reset(s.displayWait)
		s.displayTimeout = s.displayTimer.C
	}
}

func (s *hostSession) requestDisplayKeyframe() {
	s.events.send(Event{Kind: "keyframe"})
}

func (s *hostSession) rejectDisplayChange(id, message, status string) {
	s.resetCaptureVideo()
	s.inputState.required.Store(id)
	s.sendDisplay(hostio.DisplayMessage{Kind: "error", ID: id, Error: message, InputEpoch: id, Status: status})
	s.finishDisplayChange(id)
}

func (s *hostSession) finishDisplayChange(id string) {
	s.displayPending = nil
	s.displayMarked = false
	s.displayApplied = false
	s.inputState.required.Store(id)
	s.inputState.generation.Add(1)
	if s.displayTimer != nil {
		s.displayTimer.Stop()
		s.displayTimer = nil
	}
	s.displayTimeout = nil
	if request := s.multiScreen.deferred; request != nil {
		s.multiScreen.deferred = nil
		s.setMultiScreen(*request)
	}
}
