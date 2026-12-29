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
	"slices"
	"testing"
	"time"

	"github.com/pepedd864/open-remote/internal/agent"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pepedd864/open-remote/internal/signal"
)

func TestNativeTouchEndToEndControlAndLegacyCompat(t *testing.T) {
	for _, hostSupportsTouch := range []bool{true, false} {
		name := "windows_native_touch"
		if !hostSupportsTouch {
			name = "legacy_host_compat"
		}
		t.Run(name, func(t *testing.T) {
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
				_ = agent.Run(ctx, agent.Config{Origin: server.URL, IncludeLoopback: true}, hi, ho)
			}()
			hostEvents := make(chan agent.Event, 512)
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
						t.Fatalf("host waiting for %s: %v", kind, ctx.Err())
					}
				}
			}

			code := nextHost("ready").Code
			go func() {
				defer vo.Close()
				_ = Run(ctx, server.URL, true, vi, vo)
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
			nextViewer := func(kind string) Event {
				t.Helper()
				for {
					select {
					case e := <-viewerEvents:
						if e.Kind == kind {
							return e
						}
					case <-ctx.Done():
						t.Fatalf("viewer waiting for %s: %v", kind, ctx.Err())
					}
				}
			}
			hostSend := func(v any) {
				t.Helper()
				data, err := json.Marshal(v)
				if err != nil {
					t.Fatal(err)
				}
				if err := hostio.Write(hw, hostio.Frame{Kind: hostio.Command, Data: data}); err != nil {
					t.Fatal(err)
				}
			}

			fmt.Fprintf(vw, "{\"kind\":\"connect\",\"code\":%q,\"mode\":\"control\",\"profile\":\"balanced\"}\n", code)
			nextHost("request")
			hostSend(map[string]any{"mode": "control"})
			nextHost("connected")

			// Host sends quality-ready (with or without nativeTouch) plus full 9-cap session-state.
			hostSend(hostio.QualityMessage{
				Kind:        "quality-ready",
				VideoFormat: true,
				NativeTouch: hostSupportsTouch,
				LimitWidth:  1920,
				LimitHeight: 1080,
				Width:       1920,
				Height:      1080,
				FPS:         60,
			})
			supports := []string{"lock", "lock-now", "privacy", "blur", "relative-mouse", "mute", "volume", "virtual-display", "sas"}
			hostSend(hostio.QualityMessage{
				Kind:    "session-state",
				Session: &hostio.SessionSettings{Privacy: "off", Volume: 55, Supports: supports},
			})

			qr := nextViewer("quality-ready")
			if qr.NativeTouch != hostSupportsTouch {
				t.Fatalf("quality-ready NativeTouch=%v, want %v", qr.NativeTouch, hostSupportsTouch)
			}
			ss := nextViewer("session-state")
			if ss.Session == nil || ss.Session.Volume != 55 || !slices.Equal(ss.Session.Supports, supports) {
				t.Fatalf("session-state corrupted: %+v", ss.Session)
			}

			if !hostSupportsTouch {
				// Legacy mouse flow remains unaffected.
				fmt.Fprintln(vw, `{"kind":"input","input":{"kind":"click","x":0.5,"y":0.5,"button":0,"down":true}}`)
				e := nextHost("input")
				if e.Input == nil || e.Input.Kind != "click" || !e.Input.Down {
					t.Fatalf("legacy click failed: %+v", e.Input)
				}
				fmt.Fprintln(vw, `{"kind":"input","input":{"kind":"click","x":0.5,"y":0.5,"button":0,"down":false}}`)
				e = nextHost("input")
				if e.Input == nil || e.Input.Kind != "click" || e.Input.Down {
					t.Fatalf("legacy click up failed: %+v", e.Input)
				}
				return
			}

			// 1) 10 simultaneous fingers down.
			tenDown := make([]int, 0, 40)
			for i := 0; i < 10; i++ {
				tenDown = append(tenDown, i, hostio.TouchPhaseDown, 6000+i*5000, 32768)
			}
			sendTouch := func(in hostio.Input) {
				t.Helper()
				raw, err := hostio.EncodeInput(in)
				if err != nil {
					t.Fatal(err)
				}
				if len(raw) > 384 {
					t.Fatalf("encoded touch input %d > 384", len(raw))
				}
				fmt.Fprintf(vw, "{\"kind\":\"input\",\"input\":%s}\n", raw)
			}
			sendTouch(hostio.Input{Kind: "touch", Touch: hostio.MakeTouchPoints(tenDown...)})
			got := nextHost("input")
			if got.Input == nil || got.Input.Kind != "touch" || got.Input.Touch.Len() != 40 {
				t.Fatalf("expected 10-finger down frame, got %+v", got.Input)
			}

			// 2) Single finger (id=3) lifts while the remaining 9 continue moving.
			liftAndMove := make([]int, 0, 40)
			for i := 0; i < 10; i++ {
				phase := hostio.TouchPhaseMove
				if i == 3 {
					phase = hostio.TouchPhaseUp
				}
				liftAndMove = append(liftAndMove, i, phase, 6500+i*5000, 34000)
			}
			sendTouch(hostio.Input{Kind: "touch", Touch: hostio.MakeTouchPoints(liftAndMove...)})
			got = nextHost("input")
			if got.Input == nil || got.Input.Kind != "touch" || got.Input.Touch.Len() != 40 || got.Input.Touch.Data[3*4+1] != hostio.TouchPhaseUp {
				t.Fatalf("expected single-finger up + 9 moves, got %+v", got.Input)
			}

			// 3) Burst move frames beyond rate limit (200/s) followed by whole-group cancel:
			// whole-group cancel must still pass through without being rate-limited.
			nineMove := make([]int, 0, 36)
			for i := 0; i < 10; i++ {
				if i == 3 {
					continue
				}
				nineMove = append(nineMove, i, hostio.TouchPhaseMove, 7000+i*5000, 35000)
			}
			ninePoints := hostio.MakeTouchPoints(nineMove...)
			for range 220 {
				sendTouch(hostio.Input{Kind: "touch", Touch: ninePoints})
			}
			sendTouch(hostio.Input{Kind: "touch", TouchCancel: true})
			var sawCancel bool
			deadline := time.After(5 * time.Second)
			for !sawCancel {
				select {
				case e := <-hostEvents:
					if e.Kind == "input" && e.Input != nil && e.Input.Kind == "touch" && e.Input.TouchCancel {
						sawCancel = true
					}
				case <-deadline:
					t.Fatal("whole-group touch cancel was dropped under rate burst")
				}
			}

			// 4) Network change / disconnect emits synthetic release to clear any active touch.
			fmt.Fprintln(vw, `{"kind":"network-changed"}`)
			var sawRelease bool
			for !sawRelease {
				e := nextHost("input")
				if e.Input != nil && e.Input.Kind == "release" {
					sawRelease = true
				}
			}
		})
	}
}

func TestViewOnlySessionRejectsTouch(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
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
	hostEvents := make(chan agent.Event, 64)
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
				t.Fatalf("host waiting for %s: %v", kind, ctx.Err())
			}
		}
	}

	code := nextHost("ready").Code
	go func() {
		defer vo.Close()
		_ = RunLoopback(ctx, server.URL, vi, vo)
	}()
	viewerEvents := make(chan Event, 64)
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
		data, _ := json.Marshal(v)
		_ = hostio.Write(hw, hostio.Frame{Kind: hostio.Command, Data: data})
	}

	fmt.Fprintf(vw, "{\"kind\":\"connect\",\"code\":%q,\"mode\":\"view\",\"profile\":\"balanced\"}\n", code)
	nextHost("request")
	hostSend(map[string]any{"mode": "view"})
	nextHost("connected")
	hostSend(hostio.QualityMessage{Kind: "quality-ready", VideoFormat: true, NativeTouch: true, LimitWidth: 1920, LimitHeight: 1080, Width: 1920, Height: 1080, FPS: 60})
	// Wait for viewer quality-ready to confirm data channels are up.
	for {
		select {
		case e := <-viewerEvents:
			if e.Kind == "quality-ready" {
				goto ready
			}
		case <-ctx.Done():
			t.Fatal("viewer never received quality-ready")
		}
	}
ready:
	fmt.Fprintln(vw, `{"kind":"input","input":{"kind":"touch","t":[0,1,32768,32768]}}`)
	select {
	case e := <-hostEvents:
		if e.Kind == "input" {
			t.Fatalf("view-only session forwarded touch input to host: %+v", e.Input)
		}
	case <-time.After(300 * time.Millisecond):
	}
}
