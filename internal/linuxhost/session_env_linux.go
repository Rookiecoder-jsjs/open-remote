// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build linux

package linuxhost

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

// ResolveGraphicalEnv resolves WAYLAND_DISPLAY, DISPLAY, XAUTHORITY, XDG_RUNTIME_DIR,
// DBUS_SESSION_BUS_ADDRESS and PULSE_SERVER for the native desktop
// worker when launched from a systemd user service or SSH shell.
func ResolveGraphicalEnv(base []string) []string {
	env := envSliceToMap(base)
	uid := os.Getuid()
	home, _ := os.UserHomeDir()

	if env["XDG_RUNTIME_DIR"] == "" {
		candidate := fmt.Sprintf("/run/user/%d", uid)
		if info, err := os.Stat(candidate); err == nil && info.IsDir() {
			env["XDG_RUNTIME_DIR"] = candidate
		}
	}
	runtimeDir := env["XDG_RUNTIME_DIR"]
	if env["DBUS_SESSION_BUS_ADDRESS"] == "" && runtimeDir != "" {
		bus := filepath.Join(runtimeDir, "bus")
		if _, err := os.Stat(bus); err == nil {
			env["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=" + bus
		}
	}
	if env["PULSE_SERVER"] == "" && runtimeDir != "" {
		pulse := filepath.Join(runtimeDir, "pulse", "native")
		if _, err := os.Stat(pulse); err == nil {
			env["PULSE_SERVER"] = "unix:" + pulse
		}
	}

	// Try importing desktop connection details from the active systemd user manager if missing.
	if env["DISPLAY"] == "" || env["XAUTHORITY"] == "" ||
		(env["XDG_SESSION_TYPE"] == "wayland" && env["WAYLAND_DISPLAY"] == "") {
		if imported := readSystemdUserEnv(); len(imported) > 0 {
			for _, k := range []string{"WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP"} {
				if k == "WAYLAND_DISPLAY" && (env["XDG_SESSION_TYPE"] == "x11" ||
					(env["XDG_SESSION_TYPE"] == "" && env["DISPLAY"] != "")) {
					continue
				}
				if env[k] == "" && imported[k] != "" {
					env[k] = imported[k]
				}
			}
		}
	}

	if env["DISPLAY"] == "" {
		if d := detectX11SocketDisplay(); d != "" {
			env["DISPLAY"] = d
		}
	}
	if env["XAUTHORITY"] == "" {
		for _, candidate := range candidateXauthority(runtimeDir, home) {
			if info, err := os.Stat(candidate); err == nil && !info.IsDir() {
				env["XAUTHORITY"] = candidate
				break
			}
		}
	}
	return envMapToSlice(env)
}

func readSystemdUserEnv() map[string]string {
	out, err := exec.Command("systemctl", "--user", "show-environment").Output()
	if err != nil {
		return nil
	}
	res := make(map[string]string)
	for _, line := range strings.Split(string(out), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if ok && k != "" {
			res[k] = v
		}
	}
	return res
}

func detectX11SocketDisplay() string {
	entries, err := os.ReadDir("/tmp/.X11-unix")
	if err != nil {
		return ""
	}
	var nums []string
	for _, e := range entries {
		name := e.Name()
		if rest, ok := strings.CutPrefix(name, "X"); ok && rest != "" {
			nums = append(nums, rest)
		}
	}
	sort.Strings(nums)
	if len(nums) > 0 {
		return ":" + nums[0]
	}
	return ""
}

func candidateXauthority(runtimeDir, home string) []string {
	var list []string
	if runtimeDir != "" {
		list = append(list, filepath.Join(runtimeDir, "gdm", "Xauthority"))
		if matches, err := filepath.Glob(filepath.Join(runtimeDir, "xauth_*")); err == nil {
			list = append(list, matches...)
		}
	}
	if home != "" {
		list = append(list, filepath.Join(home, ".Xauthority"))
	}
	return list
}

func envSliceToMap(in []string) map[string]string {
	out := make(map[string]string, len(in))
	for _, item := range in {
		if k, v, ok := strings.Cut(item, "="); ok {
			out[k] = v
		}
	}
	return out
}

func envMapToSlice(in map[string]string) []string {
	out := make([]string, 0, len(in))
	for k, v := range in {
		out = append(out, k+"="+v)
	}
	sort.Strings(out)
	return out
}
