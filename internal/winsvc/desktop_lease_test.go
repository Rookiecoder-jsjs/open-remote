// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"io"
	"testing"
	"time"
)

func TestLeaseReplyFragments(t *testing.T) {
	const id = "0123456789abcdef0123456789abcdef"
	for _, tc := range []struct {
		name  string
		parts []string
		want  string
	}{
		{"fragmented", []string{id[:5], id[5:], "\n"}, id},
		{"disconnect", []string{id[:15]}, ""},
		{"no progress", []string{"", id + "\n"}, ""},
		{"short line", []string{"abc\n", id + "\n"}, ""},
		{"unterminated", []string{id + "x"}, ""},
		{"wrong alphabet", []string{"?" + id[1:] + "\n"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			parts := tc.parts
			limit := uint32(2500)
			got := readLeaseID(func(dst []byte, timeout uint32) (uint32, error) {
				if timeout == 0 || timeout > limit {
					t.Fatalf("invalid remaining budget %d", timeout)
				}
				limit = timeout
				if len(parts) == 0 {
					return 0, io.EOF
				}
				n := copy(dst, parts[0])
				parts = parts[1:]
				return uint32(n), nil
			})
			if got != tc.want {
				t.Fatal("incorrect handling of a partial service reply")
			}
		})
	}
}

func TestDesktopApproval(t *testing.T) {
	for _, source := range []string{"account", "assist", "lan"} {
		for _, modes := range [][3]string{{"view", "view", "view"}, {"control", "view", "view"}, {"control", "control", "control"}} {
			a := DesktopApproval{source, modes[0], modes[1], modes[2], false}
			if !a.valid() {
				t.Fatalf("valid session rejected: %+v", a)
			}
			a.Unlock = true
			if a.valid() != (source == "account" && modes[2] == "control") {
				t.Fatalf("wrong unlock scope: %+v", a)
			}
		}
	}
	for _, a := range []DesktopApproval{
		{"", "control", "control", "control", false},
		{"account", "view", "control", "control", true},
		{"account", "control", "control", "view", false},
		{"account", "control", "view", "control", false},
		{"lan", "control", "deny", "control", false},
		{"assist", "control", "control", "pending", false},
		{"account", "second-display", "view", "view", false},
	} {
		if a.valid() {
			t.Fatalf("invalid approval accepted: %+v", a)
		}
	}
}

func TestDesktopLeaseLifetime(t *testing.T) {
	now := time.Now()
	user := login{3, "console"}
	app := processID{11, 10, user}
	session := func() *desktopLease {
		return &desktopLease{worker: processID{12, 11, user}, parent: 11, scope: DesktopApproval{"lan", "control", "view", "view", false}, expires: now.Add(openingWindow)}
	}
	w := session()
	for _, wrong := range []processID{{12, 10, user}, {11, 12, user}, {11, 10, login{4, "console"}}, {11, 10, login{3, "new"}}} {
		if w.claim(wrong, "view", now) {
			t.Fatal("wrong owner received session")
		}
	}
	if w.claim(app, "control", now) || !w.claim(app, "view", now) || w.claim(app, "view", now) {
		t.Fatal("grant was upgraded or reused")
	}
	if !w.renew(now.Add(5*time.Second)) || !w.active(now.Add(24*time.Second)) {
		t.Fatal("long running session lost its permission")
	}
	if w.active(now.Add(25*time.Second)) || w.renew(now.Add(25*time.Second)) {
		t.Fatal("expired session was extended")
	}
	w = session()
	if w.claim(app, "view", now.Add(openingWindow)) {
		t.Fatal("stale preflight accepted")
	}
	w.revoke()
	if w.claim(app, "view", now) || w.renew(now) {
		t.Fatal("revocation not final")
	}
	if !session().claim(app, "view", now) {
		t.Fatal("reconnected session rejected")
	}
}

func TestDesktopLinkFailedPulseClosesOnce(t *testing.T) {
	closed := 0
	l := DesktopLink{ID: "scope", pulse: func() bool { return false }, close: func() { closed++ }}
	l.Renew()
	l.Renew()
	l.Close()
	if closed != 1 || l.ID != "" {
		t.Fatal("lost worker scope remained usable")
	}
}
