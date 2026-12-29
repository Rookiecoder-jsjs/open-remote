// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Package winsvc is the OpenRemote Windows service: running as SYSTEM, it starts
// the desktop helper (OpenRemoteDesktopHelper.exe) in the console session for the app's
// host sessions, so the lock screen, the sign-in screen and UAC prompts can
// be seen and controlled. Other platforms have no service.
package winsvc

import (
	"encoding/json"
	"errors"
)

// Name is the service's stable key in the Windows Service Control Manager.
const Name = "OpenRemote"

// PipeName is where the app asks the service for a helper.
const legacyPipeName = `\\.\pipe\openremote-service`
const PipeName = legacyPipeName + "-v2"

// Request is one line from the app: start a helper in view/control mode, turn
// the virtual display "on" (Width×Height preferred) or "off", or raise
// Ctrl+Alt+Del (SAS) for a viewer.
type Request struct {
	Desk    string   `json:"desk,omitempty"`
	Display string   `json:"display,omitempty"`
	Width   int      `json:"width,omitempty"`
	Height  int      `json:"height,omitempty"`
	Count   int      `json:"count,omitempty"`
	Modes   [][2]int `json:"modes,omitempty"`
	GPU     string   `json:"gpu,omitempty"`
	SAS     bool     `json:"sas,omitempty"`
	Helper  uint32   `json:"helper,omitempty"`
}

// Session operations require v3. A v2 service must reject them even if
// it replaced the current service after the agent received its lease.
type envelope struct {
	Version int `json:"version"`
	Request `json:"request"`
	Lease   string `json:"lease,omitempty"`
	// Keep optional diagnostics out of Request and its validation. Older v2
	// peers omit this field, and an unexpected type must not break a call.
	Observation json.RawMessage `json:"observation,omitempty"`
}

func parseRequest(data []byte) (envelope, bool) {
	var msg envelope
	if json.Unmarshal(data, &msg) != nil {
		return envelope{}, false
	}
	if (msg.Version != 2 && msg.Version != 3) || !ValidRequest(msg.Request) {
		return envelope{Version: msg.Version}, false
	}
	return msg, true
}

type Reply struct {
	Version int          `json:"version"`
	PID     uint32       `json:"pid,omitempty"`
	Handle  uintptr      `json:"handle,omitempty"`
	Error   string       `json:"error,omitempty"`
	Code    string       `json:"code,omitempty"`
	Shadow  shadowResult `json:"shadow,omitempty"`
}

// Only an authenticated caller can reach this point. Keep the error string
// for v2 clients; newer clients use the code, never text matching.
func checkRequest(line []byte, current, stopping func() bool) (envelope, Reply, bool) {
	if len(line) == 0 || line[len(line)-1] != '\n' {
		return envelope{}, Reply{Code: "invalid_request", Error: "Incomplete request"}, false
	}
	msg, valid := parseRequest(line)
	switch {
	case msg.Version > 0 && msg.Version != 2 && msg.Version != 3:
		return envelope{}, Reply{Code: "incompatible_version", Error: "Update OpenRemote and the system helper together"}, false
	case !valid:
		return envelope{Version: msg.Version}, Reply{Code: "invalid_request", Error: "Invalid request"}, false
	case !current():
		return envelope{Version: msg.Version}, Reply{Code: "caller_not_current", Error: "Cannot confirm the current desktop caller"}, false
	case stopping():
		return envelope{Version: msg.Version}, Reply{Code: "stopping", Error: "System helper is stopping"}, false
	case (msg.Display == "") != (msg.Version == 3):
		return envelope{Version: msg.Version}, Reply{Code: "incompatible_version", Error: "Update OpenRemote and the system helper together"}, false
	case msg.Display == "" && !validLeaseID(msg.Lease):
		return envelope{Version: msg.Version}, Reply{Code: "session_required", Error: "Desktop authorization is missing"}, false
	}
	return msg, Reply{}, true
}

func (msg envelope) encodeReply(reply Reply) []byte {
	reply.Version = 2
	if msg.Version == 3 {
		reply.Version = 3
	}
	// Observations never change errors or unrelated operations.
	if len(msg.Observation) == 0 || reply.Error != "" || msg.Request.Display != "" {
		reply.Shadow = shadowMatch
	}
	data, _ := json.Marshal(reply)
	return append(data, '\n')
}

// ValidRequest: exactly one of a helper, a virtual display change or SAS.
func ValidRequest(r Request) bool {
	if r.SAS {
		return r.Helper != 0 && r.Desk == "" && r.Display == "" && r.Width == 0 && r.Height == 0 && r.Count == 0 && len(r.Modes) == 0 && r.GPU == ""
	}
	if r.Helper != 0 {
		return false
	}
	if r.Display != "" {
		if r.Desk != "" {
			return false
		}
		if r.Display == "off" {
			return r.Count == 0 && r.Width == 0 && r.Height == 0 && len(r.Modes) == 0 && r.GPU == ""
		}
		if r.Display != "on" || r.Count < 0 || r.Count > 4 || len(r.Modes) > 8 || !validVDDGPU(r.GPU) {
			return false
		}
		if r.Width != 0 || r.Height != 0 {
			if !validVDDSize(r.Width, r.Height) {
				return false
			}
		}
		for _, m := range r.Modes {
			if !validVDDSize(m[0], m[1]) {
				return false
			}
		}
		return true
	}
	return r.Count == 0 && len(r.Modes) == 0 && r.Width == 0 && r.Height == 0 && r.GPU == "" && (r.Desk == "control" || r.Desk == "view")
}

// ErrUnsupported: not Windows.
var ErrUnsupported = errors.New("the OpenRemote service runs on Windows only")
