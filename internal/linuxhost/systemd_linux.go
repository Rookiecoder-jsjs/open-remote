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
	"strings"
)

const SystemdUnitName = "open-remote-host.service"

func SystemdUnitPath() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "systemd", "user", SystemdUnitName), nil
}

func RenderSystemdUserUnit(binaryPath, workerPath, configPath string) string {
	var b strings.Builder
	b.WriteString("[Unit]\n")
	b.WriteString("Description=Open Remote Linux Host (X11 or Wayland)\n")
	b.WriteString("After=graphical-session.target network-online.target\n")
	b.WriteString("Wants=network-online.target\n\n")
	b.WriteString("[Service]\n")
	b.WriteString("Type=simple\n")
	if workerPath != "" {
		fmt.Fprintf(&b, "Environment=OPENREMOTE_LINUX_WORKER=%s\n", workerPath)
	}
	if configPath != "" {
		fmt.Fprintf(&b, "Environment=OPENREMOTE_HOST_CONFIG=%s\n", configPath)
	}
	fmt.Fprintf(&b, "ExecStart=%s host run\n", binaryPath)
	b.WriteString("Restart=on-failure\n")
	b.WriteString("RestartSec=3\n\n")
	b.WriteString("[Install]\n")
	b.WriteString("WantedBy=graphical-session.target default.target\n")
	return b.String()
}

func InstallUserService(binaryPath, workerPath, configPath string, startNow bool) (string, error) {
	if binaryPath == "" {
		exe, err := os.Executable()
		if err != nil {
			return "", err
		}
		binaryPath, err = filepath.Abs(exe)
		if err != nil {
			return "", err
		}
	}
	if workerPath == "" {
		if found, err := FindWorkerBinary(""); err == nil {
			workerPath = found
		}
	}
	unitPath, err := SystemdUnitPath()
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Dir(unitPath), 0o755); err != nil {
		return "", err
	}
	content := RenderSystemdUserUnit(binaryPath, workerPath, configPath)
	if err := os.WriteFile(unitPath, []byte(content), 0o644); err != nil {
		return "", err
	}
	if out, err := exec.Command("systemctl", "--user", "daemon-reload").CombinedOutput(); err != nil {
		return unitPath, fmt.Errorf("systemctl --user daemon-reload: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	args := []string{"--user", "enable"}
	if startNow {
		args = append(args, "--now")
	}
	args = append(args, SystemdUnitName)
	if out, err := exec.Command("systemctl", args...).CombinedOutput(); err != nil {
		return unitPath, fmt.Errorf("systemctl %s: %w (%s)", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}
	return unitPath, nil
}

func UninstallUserService() error {
	_ = exec.Command("systemctl", "--user", "disable", "--now", SystemdUnitName).Run()
	unitPath, err := SystemdUnitPath()
	if err != nil {
		return err
	}
	if err := os.Remove(unitPath); err != nil && !os.IsNotExist(err) {
		return err
	}
	_ = exec.Command("systemctl", "--user", "daemon-reload").Run()
	return nil
}
