// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build linux

package linuxhost

import (
	"os"
	"path/filepath"
	"testing"
)

func TestProbeDesktop(t *testing.T) {
	for _, test := range []struct {
		name, report string
		ok           bool
	}{
		{"wayland", `{"wayland":true,"codecs":["h264"]}`, true},
		{"legacy-x11", `{"x11":true,"codecs":["h264"]}`, true},
		{"no-encoder", `{"wayland":true,"codecs":[]}`, false},
		{"no-display", `{"wayland":false,"x11":false,"codecs":["h264"]}`, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			worker := filepath.Join(t.TempDir(), "probe")
			t.Setenv("XDG_SESSION_TYPE", "wayland")
			t.Setenv("WAYLAND_DISPLAY", "wayland-test")
			t.Setenv("DISPLAY", ":99")
			t.Setenv("XAUTHORITY", "test")
			script := "#!/bin/sh\n[ \"$1\" = --probe ] && [ \"$WAYLAND_DISPLAY\" = wayland-test ] || exit 1\necho '" + test.report + "'\n"
			if err := os.WriteFile(worker, []byte(script), 0700); err != nil {
				t.Fatal(err)
			}
			if _, err := ProbeWorker(t.Context(), worker); (err == nil) != test.ok {
				t.Fatalf("ok=%t, got %v", test.ok, err)
			}
		})
	}
}
