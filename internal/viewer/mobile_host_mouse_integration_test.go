// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/pepedd864/open-remote/internal/agent"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pepedd864/open-remote/internal/signal"
)

// Verifies the real WebRTC loopback transport for mobile host-mouse relative
// input: continuous move-relative deltas without edge clamping, plus
// atPointer clicks/wheel and clean release.
func TestMobileHostMouseRelativeLoopback(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	server := httptest.NewServer(signal.NewServer(signal.ServerConfig{MaxSession: time.Minute}))
	defer server.Close()

	hi, hw := io.Pipe()
	hr, ho := io.Pipe()
	vi, vw := io.Pipe()
	vr, vo := io.Pipe()
	defer hw.Close()
	defer hr.Close()
	defer vw.Close()
	defer vr.Close()

	go func() {
		defer ho.Close()
		_ = agent.Run(ctx, agent.Config{Origin: server.URL, IncludeLoopback: true, LoopbackOnly: true}, hi, ho)
	}()

	hostEvents := make(chan agent.Event, 256)
	go func() {
		s := bufio.NewScanner(hr)
		for s.Scan() {
			var e agent.Event
			if json.Unmarshal(s.Bytes(), &e) == nil {
				hostEvents <- e
			}
		}
	}()
	nextHost := func(kind string) agent.Event {
		t.Helper()
		for {
			select {
			case e := <-hostEvents:
				if e.Kind == kind {
					return e
				}
			case <-ctx.Done():
				t.Fatalf("host %s: %v", kind, ctx.Err())
			}
		}
	}

	code := nextHost("ready").Code
	go func() {
		defer vo.Close()
		_ = RunLoopback(ctx, server.URL, vi, vo)
	}()

	viewerEvents := make(chan Event, 256)
	go func() {
		for {
			f, err := hostio.Read(vr)
			if err != nil {
				return
			}
			if f.Kind == hostio.Command {
				var e Event
				if json.Unmarshal(f.Data, &e) == nil {
					viewerEvents <- e
				}
			}
		}
	}()

	hostSend := func(v any) {
		t.Helper()
		data, _ := json.Marshal(v)
		if err := hostio.Write(hw, hostio.Frame{Kind: hostio.Command, Data: data}); err != nil {
			t.Fatal(err)
		}
	}

	fmt.Fprintf(vw, "{\"kind\":\"connect\",\"code\":%q,\"mode\":\"control\",\"profile\":\"balanced\"}\n", code)
	nextHost("request")
	hostSend(map[string]any{"mode": "control"})
	nextHost("connected")

	inputOpen, motionOpen := false, false
	for !inputOpen || !motionOpen {
		select {
		case e := <-viewerEvents:
			if e.Kind == "channel" {
				inputOpen = inputOpen || e.Channel == "input-v1"
				motionOpen = motionOpen || e.Channel == "motion-v1"
			}
		case <-ctx.Done():
			t.Fatalf("channels did not open (input=%t motion=%t): %v", inputOpen, motionOpen, ctx.Err())
		}
	}

	sendInput := func(input hostio.Input) {
		t.Helper()
		raw, err := json.Marshal(struct {
			Kind  string       `json:"kind"`
			Input hostio.Input `json:"input"`
		}{Kind: "input", Input: input})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fmt.Fprintln(vw, string(raw)); err != nil {
			t.Fatal(err)
		}
	}

	// Simulate 40 continuous forward relative steps (4 x 0.6 screen swipes)
	// plus 3 reverse steps, paced one-by-one to confirm ordered delivery on loopback.
	const forwardSteps = 40
	const stepDX = 161
	totalForwardDX := 0
	for i := range forwardSteps {
		sendInput(hostio.Input{Kind: "move-relative", DX: stepDX, DY: 0})
		got := nextHost("input").Input
		if got == nil || got.Kind != "move-relative" || got.DX != stepDX || got.DY != 0 {
			t.Fatalf("forward step %d: got %+v", i, got)
		}
		totalForwardDX += got.DX
	}
	if totalForwardDX != forwardSteps*stepDX {
		t.Fatalf("total forward dx = %d, want %d", totalForwardDX, forwardSteps*stepDX)
	}

	for i := range 3 {
		sendInput(hostio.Input{Kind: "move-relative", DX: -stepDX, DY: 5})
		got := nextHost("input").Input
		if got == nil || got.Kind != "move-relative" || got.DX != -stepDX || got.DY != 5 {
			t.Fatalf("reverse step %d: got %+v", i, got)
		}
	}

	// Verify atPointer click & wheel (no absolute coordinate jump) + release.
	for _, want := range []hostio.Input{
		{Kind: "click", X: 0.46, Y: 0.42, AtPointer: true, Button: 0, Down: true},
		{Kind: "click", X: 0.46, Y: 0.42, AtPointer: true, Button: 0, Down: false},
		{Kind: "wheel", X: 0.46, Y: 0.42, AtPointer: true, DX: 0, DY: -120},
		{Kind: "release"},
	} {
		sendInput(want)
		got := nextHost("input").Input
		if got == nil || *got != want {
			t.Fatalf("received %+v, want %+v", got, want)
		}
	}
}
