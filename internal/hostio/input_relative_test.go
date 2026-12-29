// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import "testing"

func TestParseInputMoveRelative(t *testing.T) {
	validCases := []string{
		`{"kind":"move-relative","dx":1,"dy":0}`,
		`{"kind":"move-relative","dx":0,"dy":-1}`,
		`{"kind":"move-relative","dx":1200,"dy":-1200}`,
		`{"kind":"move-relative","dx":-1200,"dy":1200}`,
	}
	for _, raw := range validCases {
		in, ok := ParseInput([]byte(raw))
		if !ok {
			t.Fatalf("expected valid move-relative: %s", raw)
		}
		if !in.IsMotion() {
			t.Fatalf("expected IsMotion() == true for %s", raw)
		}
		if in.ForSecondDisplay() {
			t.Fatalf("expected ForSecondDisplay() == false for %s", raw)
		}
	}

	invalidCases := []string{
		`{"kind":"move-relative"}`,
		`{"kind":"move-relative","dx":0,"dy":0}`,
		`{"kind":"move-relative","dx":1201,"dy":0}`,
		`{"kind":"move-relative","dx":0,"dy":-1201}`,
		`{"kind":"move-relative","dx":10,"dy":0,"targetDisplay":"d1","multiScreenEpoch":1}`,
		`{"kind":"move-relative","dx":10,"dy":0,"targetWindow":101,"windowEpoch":1}`,
	}
	for _, raw := range invalidCases {
		if _, ok := ParseInput([]byte(raw)); ok {
			t.Fatalf("expected invalid move-relative to be rejected: %s", raw)
		}
	}
}

func TestParseInputAtPointerClickAndWheel(t *testing.T) {
	for _, raw := range []string{
		`{"kind":"click","x":0,"y":0,"atPointer":true,"button":0,"down":true}`,
		`{"kind":"click","atPointer":true,"button":4,"down":false}`,
		`{"kind":"wheel","x":0,"y":0,"atPointer":true,"dx":0,"dy":-120}`,
	} {
		in, ok := ParseInput([]byte(raw))
		if !ok {
			t.Fatalf("expected valid atPointer input: %s", raw)
		}
		if !in.AtPointer {
			t.Fatalf("expected AtPointer == true for %s", raw)
		}
		if in.ForSecondDisplay() {
			t.Fatalf("expected ForSecondDisplay() == false for atPointer input %s", raw)
		}
	}
}
