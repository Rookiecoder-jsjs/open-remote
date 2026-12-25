// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"encoding/json"
	"testing"
)

func TestServiceRequestOutcomes(t *testing.T) {
	const desk = "{\"version\":3,\"lease\":\"0123456789abcdef0123456789abcdef\",\"request\":{\"desk\":\"view\"}}\n"
	for _, tc := range []struct {
		name, line        string
		current, stopping bool
		code              string
	}{
		{"desktop", desk, true, false, ""},
		{"closed caller", desk, false, false, "caller_not_current"},
		{"shutting down", desk, true, true, "stopping"},
		{"other protocol", "{\"version\":4,\"request\":{\"desk\":\"view\"}}\n", true, false, "incompatible_version"},
		{"legacy desktop", "{\"version\":2,\"request\":{\"desk\":\"view\"}}\n", true, false, "incompatible_version"},
		{"legacy cleanup", "{\"version\":2,\"request\":{\"display\":\"off\"}}\n", true, false, ""},
		{"missing session", "{\"version\":3,\"request\":{\"desk\":\"view\"}}\n", true, false, "session_required"},
		{"SAS without session", "{\"version\":3,\"request\":{\"sas\":true,\"helper\":3}}\n", true, false, "session_required"},
		{"missing version", "{}\n", true, false, "invalid_request"},
		{"invalid v2", "{\"version\":2,\"request\":{}}\n", true, false, "invalid_request"},
		{"partial line", desk[:len(desk)-1], true, false, "invalid_request"},
		{"broken frame", "{\"version\":3,\n", true, false, "invalid_request"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			msg, reply, allowed := checkRequest([]byte(tc.line), func() bool { return tc.current }, func() bool { return tc.stopping })
			if allowed != (tc.code == "") || (reply.Error == "") != allowed || ValidRequest(msg.Request) != allowed {
				t.Fatalf("unexpected dispatch eligibility: %+v %+v", msg, reply)
			}
			var got Reply
			want := 2
			if msg.Version == 3 {
				want = 3
			}
			if err := json.Unmarshal(msg.encodeReply(reply), &got); err != nil || got.Version != want || got.Code != tc.code || got.Error != reply.Error {
				t.Fatalf("wire response %+v (%v), expected %q", got, err, tc.code)
			}
		})
	}
}
