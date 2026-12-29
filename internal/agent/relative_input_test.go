// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package agent

import (
	"bytes"
	"encoding/json"
	"fmt"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

func TestMotionRateWindowAllowsHighFrequencyRelativeBurst(t *testing.T) {
	w := rateWindow{max: 250}
	for i := 0; i < 250; i++ {
		if !w.allow() {
			t.Fatalf("expected motion packet %d/250 to be allowed", i+1)
		}
	}
	if w.allow() {
		t.Fatal("expected 251st packet in same window to be throttled")
	}
}

func TestBindChannelsForwardsRelativeMotionBurstAndAtPointer(t *testing.T) {
	hostPC, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	defer hostPC.Close()
	viewerPC, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatal(err)
	}
	defer viewerPC.Close()

	var (
		mu       sync.Mutex
		received []hostio.Input
		buf      bytes.Buffer
	)
	var gate inputGate
	gate.required.Store("")
	var active atomic.Pointer[webrtc.PeerConnection]
	active.Store(hostPC)
	events := &eventWriter{out: json.NewEncoder(&buf)}

	if _, err := bindChannels(hostPC, sigproto.Message{Mode: sigproto.ModeControl}, events, &gate, &active); err != nil {
		t.Fatal(err)
	}

	inputReady := make(chan *webrtc.DataChannel, 1)
	motionReady := make(chan *webrtc.DataChannel, 1)
	viewerPC.OnDataChannel(func(dc *webrtc.DataChannel) {
		dc.OnOpen(func() {
			switch dc.Label() {
			case "input-v1":
				inputReady <- dc
			case "motion-v1":
				motionReady <- dc
			}
		})
	})

	offer, err := hostPC.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	gatherHost := webrtc.GatheringCompletePromise(hostPC)
	if err := hostPC.SetLocalDescription(offer); err != nil {
		t.Fatal(err)
	}
	<-gatherHost
	if err := viewerPC.SetRemoteDescription(*hostPC.LocalDescription()); err != nil {
		t.Fatal(err)
	}
	answer, err := viewerPC.CreateAnswer(nil)
	if err != nil {
		t.Fatal(err)
	}
	gatherViewer := webrtc.GatheringCompletePromise(viewerPC)
	if err := viewerPC.SetLocalDescription(answer); err != nil {
		t.Fatal(err)
	}
	<-gatherViewer
	if err := hostPC.SetRemoteDescription(*viewerPC.LocalDescription()); err != nil {
		t.Fatal(err)
	}

	var inputDC, motionDC *webrtc.DataChannel
	deadline := time.After(5 * time.Second)
	for inputDC == nil || motionDC == nil {
		select {
		case dc := <-inputReady:
			inputDC = dc
		case dc := <-motionReady:
			motionDC = dc
		case <-deadline:
			t.Fatal("timed out waiting for data channels")
		}
	}

	// Send 180 relative moves (> old 120 cap) on motion-v1, plus an invalid
	// move-relative on input-v1 (must be dropped) and an atPointer click on input-v1.
	for i := 0; i < 180; i++ {
		if err := motionDC.SendText(fmt.Sprintf(`{"kind":"move-relative","dx":10,"dy":-5}`)); err != nil {
			t.Fatal(err)
		}
	}
	if err := inputDC.SendText(`{"kind":"move-relative","dx":99,"dy":0}`); err != nil {
		t.Fatal(err)
	}
	if err := inputDC.SendText(`{"kind":"click","x":0,"y":0,"atPointer":true,"button":0,"down":true}`); err != nil {
		t.Fatal(err)
	}

	waitDeadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(waitDeadline) {
		events.mu.Lock()
		raw := append([]byte(nil), buf.Bytes()...)
		events.mu.Unlock()
		dec := json.NewDecoder(bytes.NewReader(raw))
		var list []hostio.Input
		for {
			var ev Event
			if err := dec.Decode(&ev); err != nil {
				break
			}
			if ev.Kind == "input" && ev.Input != nil {
				list = append(list, *ev.Input)
			}
		}
		mu.Lock()
		received = list
		mu.Unlock()
		if len(list) >= 181 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}

	relCount := 0
	clickAtPointer := 0
	for _, in := range received {
		switch in.Kind {
		case "move-relative":
			if in.DX == 99 {
				t.Fatal("move-relative sent on input-v1 should have been rejected")
			}
			relCount++
		case "click":
			if in.AtPointer && in.Button == 0 && in.Down {
				clickAtPointer++
			}
		}
	}
	if relCount != 180 {
		t.Fatalf("expected 180 move-relative events on motion-v1, got %d", relCount)
	}
	if clickAtPointer != 1 {
		t.Fatalf("expected 1 atPointer click on input-v1, got %d", clickAtPointer)
	}
}
