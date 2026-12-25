// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import "encoding/json"

// Shadow results compare a successful legacy admission with the proposed
// additional session checks. Existing refusals are unconditional in both
// policies. No result here authorizes a request. These hints come from the
// app and are NOT independent proof of consent or of a live session.
type shadowResult string

const (
	shadowMatch       shadowResult = ""
	shadowPending     shadowResult = "pending"
	shadowUnavailable shadowResult = "unavailable"
	shadowApproval    shadowResult = "deny-approval"
	shadowSession     shadowResult = "deny-session"
	shadowEnded       shadowResult = "deny-ended"
)

// The app reports its local answer separately from the mode confirmed by
// the agent. Only a fixed result code can outlive this call. No account,
// process, connection or input data belongs in these diagnostics.
func observeDesktop(mode string, raw json.RawMessage) shadowResult {
	var note struct {
		Approval string `json:"approval"`
		Session  string `json:"session"`
	}
	if len(raw) == 0 || len(raw) > 128 || json.Unmarshal(raw, &note) != nil {
		return shadowUnavailable
	}
	if note.Session == "ended" {
		return shadowEnded
	}
	switch note.Approval {
	case "view", "control":
		if note.Approval != mode {
			return shadowApproval
		}
	case "deny":
		return shadowApproval
	default:
		return shadowUnavailable
	}
	switch note.Session {
	case "pending":
		// Multi-screen capability discovery precedes the agent's answer.
		return shadowPending
	case "view", "control":
		if note.Session == mode {
			return shadowMatch
		}
		return shadowSession
	case "deny":
		return shadowSession
	default:
		return shadowUnavailable
	}
}

// Called only after the normal ownership, liveness, control and throttle
// checks. A reservation may have become active. A conflicting or missing
// opening observation must not be silently repaired by the new hint.
func observeSAS(opening shadowResult, raw json.RawMessage) shadowResult {
	current := observeDesktop("control", raw)
	if current == shadowEnded || opening == shadowMatch || opening == shadowPending {
		return current
	}
	return opening
}
