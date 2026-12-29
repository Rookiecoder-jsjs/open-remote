// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build windows

package winsvc

import (
	"errors"
	"fmt"
	"golang.org/x/sys/windows"
	"os"
	"testing"
)

func TestInstallExitCode(t *testing.T) {
	for _, tt := range []struct {
		name string
		err  error
		want int
	}{
		{"success", nil, 0},
		{"restart", componentFailure(componentRestart, errors.New("reboot")), 14},
		{"native setup", componentFailure(vddDriverFailed, windows.Errno(0xe0000247)), int(uint32(0xe0000247))},
		{"win32 setup", componentFailure(vddDriverFailed, windows.Errno(87)), 0x20000057},
		{"mic cancel", componentFailure(micSetup, windows.ERROR_CANCELLED), 11},
		{"timeout", cableHTTPError(windows.Errno(12002)), 30},
		{"network", cableHTTPError(windows.Errno(12007)), 31},
		{"tls", cableHTTPError(windows.Errno(12175)), 32},
		{"corrupt", componentFailure(micPackage, errors.New("wrong bytes")), 34},
		{"foreign display", fmt.Errorf("wrapped: %w", errForeignVDD), 10},
		{"cancel", windows.ERROR_CANCELLED, 11},
		{"denied", fmt.Errorf("registry: %w", windows.ERROR_ACCESS_DENIED), 12},
		{"missing", &os.PathError{Op: "stat", Path: "MttVDD.inf", Err: windows.ERROR_FILE_NOT_FOUND}, 13},
		{"unknown", errors.New("unknown failure"), 1},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if got := InstallExitCode(tt.err); got != tt.want {
				t.Errorf("got %d, want %d", got, tt.want)
			}
		})
	}
}
