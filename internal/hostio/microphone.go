// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

const (
	MicrophoneControl = "microphone-control-v1"
	MicrophoneMedia   = "microphone-media-v1"
	MicrophoneMaxOpus = 1275
)

type MicrophoneMessage struct {
	Kind          string `json:"kind"`
	Epoch         uint32 `json:"epoch"`
	Error         string `json:"error,omitempty"`
	InstallDriver bool   `json:"installDriver,omitempty"`
	// Keep Error compatible with older viewers. Detail carries only a known
	// reason, never a host path, message or arbitrary installer output.
	Stage  string `json:"stage,omitempty"`
	Detail string `json:"detail,omitempty"`
}

func (m MicrophoneMessage) ValidRequest() bool {
	return m.Epoch != 0 && m.Error == "" && m.Detail == "" && m.Stage == "" && (m.Kind == "microphone-start" || m.Kind == "microphone-stop" && !m.InstallDriver)
}

func (m MicrophoneMessage) ValidResult() bool {
	if m.Epoch == 0 || m.InstallDriver {
		return false
	}
	switch m.Kind {
	case "microphone-setup":
		return m.Error == "" && m.Detail == "" && (m.Stage == "" || m.Stage == "download" || m.Stage == "install")
	case "microphone-ready":
		return m.Error == "" && m.Detail == "" && m.Stage == ""
	case "microphone-error":
		if m.Stage != "" {
			return false
		}
		if m.Detail != "" {
			if m.Error != "virtual-device-install-failed" {
				return false
			}
			switch m.Detail {
			case "mic-download-timeout", "mic-download-network", "mic-download-tls", "mic-download-http", "mic-download-proxy",
				"mic-package-invalid", "mic-extract-failed", "mic-setup-failed", "mic-access-denied", "mic-setup-cancelled",
				"mic-unsupported-arch", "mic-cable-disabled", "mic-cable-partial", "mic-enumeration-failed", "mic-setup-timeout":
				return true
			}
			return false
		}
		switch m.Error {
		case "no-virtual-device", "virtual-device-failed", "virtual-device-install-failed",
			"virtual-device-install-cancelled", "virtual-device-restart-required",
			"windows-virtual-device-missing", "windows-virtual-device-default-output", "windows-virtual-device-failed",
			"windows-virtual-device-restart-required":
			return true
		}
	}
	return false
}
