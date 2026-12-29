// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestTouchInputRoundTripAndSizeBudget(t *testing.T) {
	// Worst-case 10 contacts (2-digit IDs, max 5-digit coordinates) combined
	// with maximum-length epochs and multi-screen target metadata.
	contacts := make([]int, 0, MaxTouchContacts*4)
	for i := 0; i < MaxTouchContacts; i++ {
		contacts = append(contacts, MaxTouchID-i, TouchPhaseCancel, MaxTouchCoord, MaxTouchCoord)
	}
	tp := MakeTouchPoints(contacts...)
	maxEpoch := strings.Repeat("a", 32)

	cases := []struct {
		name  string
		input Input
	}{
		{
			name: "10 contacts single display worst-case epochs",
			input: Input{
				Kind:         "touch",
				DisplayEpoch: maxEpoch,
				RouteEpoch:   maxEpoch,
				Touch:        tp,
			},
		},
		{
			name: "10 contacts multiscreen worst-case metadata",
			input: Input{
				Kind:             "touch",
				DisplayEpoch:     maxEpoch,
				RouteEpoch:       maxEpoch,
				TargetDisplay:    maxEpoch,
				MultiScreenEpoch: ^uint32(0),
				Touch:            tp,
			},
		},
		{
			name: "10 contacts window target worst-case metadata",
			input: Input{
				Kind:         "touch",
				DisplayEpoch: maxEpoch,
				RouteEpoch:   maxEpoch,
				TargetWindow: ^uint64(0),
				WindowEpoch:  ^uint32(0),
				Touch:        tp,
			},
		},
		{
			name: "whole-group cancel",
			input: Input{
				Kind:         "touch",
				DisplayEpoch: maxEpoch,
				TouchCancel:  true,
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw, err := EncodeInput(tc.input)
			if err != nil {
				t.Fatalf("EncodeInput failed: %v", err)
			}
			if len(raw) > 384 {
				t.Fatalf("encoded touch frame exceeds 384 bytes: got %d bytes (%s)", len(raw), string(raw))
			}
			parsed, ok := ParseInput(raw)
			if !ok {
				t.Fatalf("ParseInput rejected valid frame (%d B): %s", len(raw), string(raw))
			}
			if parsed != tc.input {
				t.Fatalf("round-trip mismatch: got %+v, want %+v", parsed, tc.input)
			}
			if parsed.IsMotion() {
				t.Fatal("touch frame must stay on reliable input-v1, not motion-v1")
			}
			if parsed.ForSecondDisplay() {
				t.Fatal("touch frame should not be allowed on second-display mode")
			}
		})
	}
}

func TestTouchInputHelpers(t *testing.T) {
	moveOnly := Input{
		Kind:  "touch",
		Touch: MakeTouchPoints(0, TouchPhaseMove, 100, 200, 1, TouchPhaseMove, 300, 400),
	}
	if moveOnly.IsTouchEnd() || !moveOnly.IsTouchMoveOnly() {
		t.Fatalf("unexpected move-only classification: end=%v moveOnly=%v", moveOnly.IsTouchEnd(), moveOnly.IsTouchMoveOnly())
	}

	downAndMove := Input{
		Kind:  "touch",
		Touch: MakeTouchPoints(0, TouchPhaseMove, 100, 200, 1, TouchPhaseDown, 300, 400),
	}
	if downAndMove.IsTouchEnd() || downAndMove.IsTouchMoveOnly() {
		t.Fatalf("unexpected down+move classification: end=%v moveOnly=%v", downAndMove.IsTouchEnd(), downAndMove.IsTouchMoveOnly())
	}

	upWhileOthersMove := Input{
		Kind:  "touch",
		Touch: MakeTouchPoints(0, TouchPhaseUp, 100, 200, 1, TouchPhaseMove, 300, 400),
	}
	if !upWhileOthersMove.IsTouchEnd() || upWhileOthersMove.IsTouchMoveOnly() {
		t.Fatalf("unexpected up+move classification: end=%v moveOnly=%v", upWhileOthersMove.IsTouchEnd(), upWhileOthersMove.IsTouchMoveOnly())
	}

	cancelAll := Input{Kind: "touch", TouchCancel: true}
	if !cancelAll.IsTouchEnd() || cancelAll.IsTouchMoveOnly() {
		t.Fatalf("unexpected cancelAll classification: end=%v moveOnly=%v", cancelAll.IsTouchEnd(), cancelAll.IsTouchMoveOnly())
	}
}

func TestTouchInputValidationRejectsMalformedFrames(t *testing.T) {
	elevenContacts := make([]int, 0, (MaxTouchContacts+1)*4)
	for i := 0; i < MaxTouchContacts+1; i++ {
		elevenContacts = append(elevenContacts, i, TouchPhaseDown, 1000, 1000)
	}
	bad := []struct {
		name string
		raw  string
	}{
		{"empty touch without cancel", `{"kind":"touch"}`},
		{"empty t array without cancel", `{"kind":"touch","t":[]}`},
		{"cancel combined with contacts", `{"kind":"touch","tc":true,"t":[0,1,100,200]}`},
		{"truncated tuple", `{"kind":"touch","t":[0,1,100]}`},
		{"extra tuple element", `{"kind":"touch","t":[0,1,100,200,0]}`},
		{"negative id", `{"kind":"touch","t":[-1,1,100,200]}`},
		{"id exceeds max", `{"kind":"touch","t":[64,1,100,200]}`},
		{"duplicate id in same frame", `{"kind":"touch","t":[3,1,100,200,3,2,300,400]}`},
		{"phase zero", `{"kind":"touch","t":[0,0,100,200]}`},
		{"phase out of range", `{"kind":"touch","t":[0,5,100,200]}`},
		{"negative x", `{"kind":"touch","t":[0,1,-1,200]}`},
		{"x exceeds 65535", `{"kind":"touch","t":[0,1,65536,200]}`},
		{"negative y", `{"kind":"touch","t":[0,1,100,-1]}`},
		{"y exceeds 65535", `{"kind":"touch","t":[0,1,100,65536]}`},
		{"atPointer disallowed", `{"kind":"touch","atPointer":true,"t":[0,1,100,200]}`},
	}
	for _, tc := range bad {
		if _, ok := ParseInput([]byte(tc.raw)); ok {
			t.Errorf("%s: ParseInput unexpectedly accepted %s", tc.name, tc.raw)
		}
	}

	rawEleven, err := json.Marshal(map[string]any{"kind": "touch", "t": elevenContacts})
	if err != nil {
		t.Fatalf("encode 11 contacts: %v", err)
	}
	if _, ok := ParseInput(rawEleven); ok {
		t.Fatalf("ParseInput accepted 11 contacts (%d B)", len(rawEleven))
	}
}

func TestNativeTouchCapabilityBackwardCompatibility(t *testing.T) {
	// New host capabilities message carrying optional nativeTouch boolean.
	msg := QualityMessage{
		Kind:        "capabilities",
		Version:     1,
		VideoFormat: true,
		NativeTouch: true,
		LimitWidth:  1920,
		LimitHeight: 1080,
		Width:       1920,
		Height:      1080,
		FPS:         60,
	}
	wire, err := json.Marshal(msg)
	if err != nil {
		t.Fatal(err)
	}
	// Legacy viewer struct without NativeTouch ignores the unknown field.
	var legacy struct {
		Kind        string `json:"kind"`
		Version     int    `json:"version"`
		VideoFormat bool   `json:"videoFormat"`
		LimitWidth  int    `json:"limitWidth"`
		LimitHeight int    `json:"limitHeight"`
		Width       int    `json:"width"`
		Height      int    `json:"height"`
		FPS         int    `json:"fps"`
	}
	if err := json.Unmarshal(wire, &legacy); err != nil || legacy.Version != 1 || !legacy.VideoFormat || legacy.Width != 1920 {
		t.Fatalf("legacy capabilities decode failed: %+v err=%v", legacy, err)
	}
	// Legacy host capabilities without nativeTouch decodes to NativeTouch=false.
	var fromLegacy QualityMessage
	if err := json.Unmarshal([]byte(`{"kind":"capabilities","version":1,"videoFormat":true,"limitWidth":1920,"limitHeight":1080,"width":1920,"height":1080,"fps":60}`), &fromLegacy); err != nil {
		t.Fatal(err)
	}
	if fromLegacy.NativeTouch {
		t.Fatal("legacy host unexpectedly marked NativeTouch=true")
	}
	// SessionSettings.Supports remains untouched (still accepts all 9 legacy caps).
	fullLegacy := QualityMessage{
		Kind: "session-state",
		Session: &SessionSettings{
			Privacy: "off",
			Volume:  50,
			Supports: []string{
				"lock", "lock-now", "privacy", "blur", "relative-mouse",
				"mute", "volume", "virtual-display", "sas",
			},
		},
	}
	if !ValidSessionState(fullLegacy) {
		t.Fatal("legacy 9-capability session-state rejected")
	}
}

func TestMultiScreenLayoutAcceptsTouch(t *testing.T) {
	layout := MultiScreenLayout{
		Kind:      "multiscreen-state",
		Available: true,
		Epoch:     7,
		Tiles: []MultiScreenTile{
			{ID: "win-1", Name: "Primary", Slot: 0, DesktopRect: DesktopRect{X: 0, Y: 0, Width: 1920, Height: 1080}},
			{ID: "win-2", Name: "Secondary", Slot: 1, DesktopRect: DesktopRect{X: 1920, Y: 0, Width: 1920, Height: 1080}},
		},
	}
	okTouch := Input{
		Kind:             "touch",
		TargetDisplay:    "win-2",
		MultiScreenEpoch: 7,
		Touch:            MakeTouchPoints(0, TouchPhaseDown, 32768, 32768),
	}
	if !layout.AcceptsInput(okTouch) {
		t.Fatal("MultiScreenLayout rejected valid touch frame")
	}
	staleTouch := okTouch
	staleTouch.MultiScreenEpoch = 6
	if layout.AcceptsInput(staleTouch) {
		t.Fatal("MultiScreenLayout accepted stale-epoch touch frame")
	}
}
