// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestObserveDesktop(t *testing.T) {
	for _, tc := range []struct {
		name, mode, note string
		want             shadowResult
	}{
		{"control", "control", `{"approval":"control","session":"control"}`, shadowMatch},
		{"view", "view", `{"approval":"view","session":"view"}`, shadowMatch},
		{"preflight", "control", `{"approval":"control","session":"pending"}`, shadowPending},
		{"view preflight", "view", `{"approval":"view","session":"pending"}`, shadowPending},
		{"local view", "control", `{"approval":"view","session":"control"}`, shadowApproval},
		{"denied before confirmation", "control", `{"approval":"deny","session":"pending"}`, shadowApproval},
		{"confirmed view", "control", `{"approval":"control","session":"view"}`, shadowSession},
		{"session refusal", "view", `{"approval":"view","session":"deny"}`, shadowSession},
		{"ended", "control", `{"approval":"control","session":"ended"}`, shadowEnded},
		{"legacy", "view", "", shadowUnavailable},
		{"partial", "view", `{"approval":"view"}`, shadowUnavailable},
		{"unknown", "control", `{"approval":"test-private","session":"control"}`, shadowUnavailable},
		{"unexpected type", "view", `{"approval":"view","session":42}`, shadowUnavailable},
		{"oversize", "view", `{"approval":"view","session":"view","extra":"` + strings.Repeat("x", 128) + `"}`, shadowUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := observeDesktop(tc.mode, []byte(tc.note)); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}

func TestObserveSAS(t *testing.T) {
	active := json.RawMessage(`{"approval":"control","session":"control"}`)
	for _, opening := range []shadowResult{shadowMatch, shadowPending} {
		if observeSAS(opening, active) != shadowMatch ||
			observeSAS(opening, nil) != shadowUnavailable ||
			observeSAS(opening, []byte(`{"approval":"control","session":"pending"}`)) != shadowPending ||
			observeSAS(opening, []byte(`{"approval":"control","session":"ended"}`)) != shadowEnded ||
			observeSAS(opening, []byte(`{"approval":"control","session":"view"}`)) != shadowSession {
			t.Fatalf("bad update for opening result %q", opening)
		}
	}
	for _, opening := range []shadowResult{shadowApproval, shadowSession, shadowEnded, shadowUnavailable} {
		if observeSAS(opening, active) != opening {
			t.Fatalf("lost opening discrepancy %q", opening)
		}
	}
}

func TestSessionObservationIsIsolatedFromV2(t *testing.T) {
	const request = `{"version":2,"request":{"desk":"control"}`
	const okReply = `{"version":2,"pid":7,"handle":10}` + "\n"
	const denied = `{"version":2,"error":"denied"}` + "\n"
	for _, observation := range []string{
		"", `,"observation":null`, `,"observation":42`, `,"observation":[]`,
		`,"observation":{"approval":"view","session":"test-private"}`,
		`,"observation":{"approval":"control","session":"control"}`,
	} {
		msg, ok := parseRequest([]byte(request + observation + "}\n"))
		if !ok || msg.Request.Desk != "control" {
			t.Fatal("optional observation changed request validation")
		}
		shadow := observeDesktop(msg.Request.Desk, msg.Observation)
		got := string(msg.encodeReply(Reply{PID: 7, Handle: 10, Shadow: shadow}))
		if observation == "" || shadow == shadowMatch {
			if got != okReply {
				t.Fatal("unexpected v2 wire change", got)
			}
		} else if !strings.Contains(got, `"shadow":"`+string(shadow)+`"`) || strings.Contains(got, "test-private") {
			t.Fatal("unexpected diagnostic output", got)
		}
		// Decode with an old client. Mismatches never remove the original grant.
		var old struct{ Version, PID, Handle int }
		if err := json.Unmarshal([]byte(got), &old); err != nil || old.Version != 2 || old.PID != 7 || old.Handle != 10 {
			t.Fatal("old client lost a grant", got)
		}
		if string(msg.encodeReply(Reply{Error: "denied", Shadow: shadow})) != denied {
			t.Fatal("legacy denial changed")
		}
	}
	const hint = `,"observation":{"approval":"control","session":"control"}}`
	for _, prefix := range []string{
		`{"version":1,"request":{"desk":"control"}`,
		`{"version":2,"request":{"sas":true}`,
		`{"version":2,"request":{"desk":"control","display":"on"}`,
		`{"version":2,"request":{}`,
	} {
		if _, ok := parseRequest([]byte(prefix + hint)); ok {
			t.Fatal("observation changed an invalid request")
		}
	}
	display, ok := parseRequest([]byte(`{"version":2,"request":{"display":"off"}` + hint))
	if !ok || string(display.encodeReply(Reply{Shadow: shadowPending})) != "{\"version\":2}\n" {
		t.Fatal("sessionless display cleanup changed")
	}
}
