// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"bytes"
	"strings"
	"time"
)

// DesktopApproval is sent directly by the verified resident transport after
// the local decision and the signalling reply agree. It is never accepted
// on the UI command path. No credentials or peer identifiers cross this link.
type DesktopApproval struct {
	Source    string
	Requested string
	Approved  string
	Accepted  string
	Unlock    bool
}

func (a DesktopApproval) valid() bool {
	switch a.Source {
	case "account", "lan", "assist":
	default:
		return false
	}
	if a.Requested != "view" && a.Requested != "control" || a.Approved != a.Accepted {
		return false
	}
	if a.Accepted != "view" && !(a.Accepted == "control" && a.Requested == "control") {
		return false
	}
	return !a.Unlock || a.Source == "account" && a.Accepted == "control"
}

const (
	// One startup window for encoder negotiation, then four missed 5 s
	// resident heartbeats. A late heartbeat must never revive a grant.
	openingWindow = 45 * time.Second
	activeWindow  = 20 * time.Second
)

// All changes are serialized by the broker. Each reference is consumed
// once even when helper creation fails. It cannot transfer across sessions.
type desktopLease struct {
	worker  processID
	parent  uint32
	scope   DesktopApproval
	expires time.Time
	claimed bool
}

func validLeaseID(id string) bool {
	return len(id) == 32 && strings.Trim(id, "0123456789abcdef") == ""
}

// The service pipe is a byte stream. Read fragments against one deadline;
// timing out or losing a partial reply must never reissue the approval.
func readLeaseID(read func([]byte, uint32) (uint32, error)) string {
	deadline := time.Now().Add(2500 * time.Millisecond)
	var reply [33]byte
	for used := 0; used < len(reply); {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return ""
		}
		n, err := read(reply[used:], uint32((remaining+time.Millisecond-1)/time.Millisecond))
		if err != nil || n == 0 || n > uint32(len(reply)-used) {
			return ""
		}
		used += int(n)
		if bytes.IndexByte(reply[:used], '\n') >= 0 {
			break
		}
	}
	id := string(reply[:32])
	if reply[32] != '\n' || !validLeaseID(id) {
		return ""
	}
	return id
}

func (l *desktopLease) active(now time.Time) bool {
	return l != nil && now.Before(l.expires)
}

func (l *desktopLease) renew(now time.Time) bool {
	if !l.active(now) {
		return false
	}
	l.expires = now.Add(activeWindow)
	return true
}

func (l *desktopLease) claim(owner processID, mode string, now time.Time) bool {
	if !l.active(now) || l.claimed || !l.scope.valid() || l.scope.Accepted != mode ||
		l.parent == 0 || owner.pid != l.parent || owner.user != l.worker.user ||
		owner.started <= 0 || owner.started > l.worker.started {
		return false
	}
	l.claimed = true
	return true
}

func (l *desktopLease) revoke() { l.expires = time.Time{} }

// DesktopLink is owned by one runRequest invocation, including when the
// resident transport is reused. Only the session loop can extend its life.
type DesktopLink struct {
	ID    string
	close func()
	pulse func() bool
}

func (l *DesktopLink) Close() {
	if l.close != nil {
		l.close()
	}
	*l = DesktopLink{}
}

func (l *DesktopLink) Renew() {
	if l.pulse != nil && !l.pulse() {
		l.Close()
	}
}
