// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package proto

import (
	"net"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/pepedd864/open-remote/internal/devicetools"
	"github.com/pepedd864/open-remote/internal/hostio"
)

const (
	ModeView     = "view"
	ModeControl  = "control"
	ModeFiles    = "files"
	ModeTerminal = "terminal"
	ModeDisplay  = "second-display"
	MessageLimit = 96 << 10
)

// Stable machine-readable error codes returned on signaling errors and
// viewer/agent events so clients do not match localized error text.
const (
	ErrSessionTimeout     = "session_timeout"
	ErrSignalDisconnected = "signal_disconnected"
	ErrDeviceOffline      = "device_offline"
	ErrIncomingSession    = "incoming_session"
	ErrQualityBusy        = "quality_busy"
	ErrRecoveryFailed     = "recovery_failed"
	ErrNoICEPath          = "no_ice_path"
	// Both sides failed to reach each other and the server offers no relay.
	ErrRelayDisabled = "relay_disabled"
	// The server answered the WebSocket upgrade with an HTTP error.
	ErrServerFull        = "server_full"
	ErrServerUnavailable = "server_unavailable"
	// Why a paired device on the local network could not be controlled.
	ErrLANUnreachable = "lan_unreachable"
	ErrLANNoAnswer    = "lan_no_answer"
	ErrDeclined       = "declined"

	// Why a session ended, carried by the "end" message.
	ErrHostClosed       = "host_closed"
	ErrHostFailed       = "host_failed"
	ErrHostDisconnected = "host_disconnected"
	ErrTakenOver        = "taken_over"
	ErrAdminEnded       = "admin_ended"
	ErrSessionLimit     = "session_limit"
	ErrAuthInvalidated  = "auth_invalidated"
)

// EndReason keeps the part of a host's "end" that its viewer may see.
func EndReason(m Message) Message {
	end := Message{Kind: "end"}
	switch m.ErrorCode {
	case ErrHostFailed:
		end.Error = m.Error
		if text := []rune(m.Error); len(text) > 200 {
			end.Error = string(text[:200])
		}
		fallthrough
	case ErrHostClosed, ErrRecoveryFailed:
		end.ErrorCode = m.ErrorCode
	}
	return end
}

type ICEServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}

// HasTURN reports whether the server offered a relay.
func HasTURN(servers []ICEServer) bool {
	for _, server := range servers {
		for _, raw := range server.URLs {
			lower := strings.ToLower(raw)
			if strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:") {
				return true
			}
		}
	}
	return false
}

// DirectOnly reports a session through a server that offers no relay, where a
// failed direct connection has nothing to fall back to.
func DirectOnly(accepted Message) bool {
	return !accepted.LAN && !HasTURN(accepted.ICEServers)
}

// DirectOnlyFailure is what the user reads when such a connection fails.
const DirectOnlyFailure = "无法建立直连，且服务器没有开启中转。请换个网络，或让两台设备连到同一个局域网后重试"

// OnlyLoopbackTURN reports whether every URL is a TURN endpoint on 127.0.0.1
// with an explicit port. An empty list is valid for a local session without TURN.
func OnlyLoopbackTURN(servers []ICEServer) bool {
	for _, server := range servers {
		for _, raw := range server.URLs {
			if !strings.HasPrefix(strings.ToLower(raw), "turn:") {
				return false
			}
			address, _, _ := strings.Cut(raw[len("turn:"):], "?")
			host, port, err := net.SplitHostPort(address)
			n, numberErr := strconv.Atoi(port)
			if err != nil || host != "127.0.0.1" || numberErr != nil || n < 1 || n > 65535 {
				return false
			}
		}
	}
	return true
}

type DeviceLabel struct {
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

type Credentials struct {
	User     string `json:"user"`
	Password string `json:"password"`
	Code     string `json:"code,omitempty"`
	// Device is the client signing in. Signing in on a device binds it to
	// the account; it stays bound through sign-out and going offline until
	// it is deleted, which also ends its sessions.
	Device *LoginDevice `json:"device,omitempty"`
}

// LoginDevice identifies the client in sign-in requests.
type LoginDevice struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

type AccountSession struct {
	User    string `json:"user"`
	Token   string `json:"token"`
	Expires int64  `json:"expires"`
}

// DeviceDetails is the latest hardware and OS report from this installation.
// All fields are optional, including the report itself for older clients.
type DeviceDetails struct {
	CPU         string `json:"cpu,omitempty"`
	Network     string `json:"network,omitempty"`
	MemoryBytes int64  `json:"memoryBytes,omitempty"`
	OSVersion   string `json:"osVersion,omitempty"`
	GPU         string `json:"gpu,omitempty"`
	Mainboard   string `json:"mainboard,omitempty"`
}

func (d *DeviceDetails) Cleaned() *DeviceDetails {
	if d == nil {
		return nil
	}
	details := DeviceDetails{
		CPU:         cleanDetail(d.CPU),
		Network:     cleanDetail(d.Network),
		MemoryBytes: max(0, d.MemoryBytes),
		OSVersion:   cleanDetail(d.OSVersion),
		GPU:         cleanDetail(d.GPU),
		Mainboard:   cleanDetail(d.Mainboard),
	}
	if details == (DeviceDetails{}) {
		return nil
	}
	return &details
}

func cleanDetail(value string) string {
	value = strings.TrimSpace(value)
	if utf8.RuneCountInString(value) > 160 || strings.IndexFunc(value, unicode.IsControl) >= 0 {
		return ""
	}
	return value
}

type Device struct {
	ID           string `json:"id"`
	AssistID     string `json:"assistId,omitempty"`
	Name         string `json:"name"`
	Platform     string `json:"platform"`
	AppVersion   string `json:"appVersion,omitempty"`
	AppBuild     string `json:"appBuild,omitempty"`
	Protocol     int    `json:"protocol,omitempty"`
	CanUpdate    bool   `json:"canUpdate,omitempty"`
	AutoUpdate   bool   `json:"autoUpdate,omitempty"`
	UpdateFailed bool   `json:"updateFailed,omitempty"`
	Accepts      bool   `json:"accepts"`
	Online       bool   `json:"online"`
	FilesOnline  bool   `json:"filesOnline,omitempty"`
	DisplayReady bool   `json:"displayReady,omitempty"`
	LANBusy      bool   `json:"lanBusy,omitempty"` // Live only. No LAN identity or address.
	Busy         bool   `json:"busy"`
	LastSeen     int64  `json:"lastSeen"`
	Wallpaper    string `json:"wallpaper,omitempty"`
	QuickLaunch  string `json:"quickLaunch,omitempty"`

	Details        *DeviceDetails              `json:"details,omitempty"`
	Tools          bool                        `json:"tools,omitempty"`
	WakeInterfaces []devicetools.WakeInterface `json:"wakeInterfaces,omitempty"`
	CanWake        bool                        `json:"canWake,omitempty"`
	// Renamed marks a name set from the account (PATCH); the device's own
	// registrations then keep it instead of reporting their host name.
	Renamed bool `json:"renamed,omitempty"`
	// While Busy, the device on the account that is in the session with it
	// (listing only, never stored).
	ControllerID string       `json:"controllerId,omitempty"`
	Controller   *DeviceLabel `json:"controller,omitempty"`
}

type DisplayInvitation struct {
	ID      string `json:"id"`
	Host    string `json:"host"`
	Name    string `json:"name"`
	Profile string `json:"profile"`
	Expires int64  `json:"expires"`
}

type ToolEvent struct {
	ID        string                     `json:"id"`
	Operation string                     `json:"operation"`
	Port      int                        `json:"port,omitempty"`
	Tunnel    string                     `json:"tunnel,omitempty"`
	From      *DeviceLabel               `json:"from,omitempty"`
	Wake      *devicetools.WakeInterface `json:"wake,omitempty"`
	Expires   int64                      `json:"expires,omitempty"`
}

type DeviceUpdate struct {
	ID        string       `json:"id"`
	Phase     string       `json:"phase"`
	Forced    bool         `json:"forced,omitempty"`
	Minimum   string       `json:"minimum,omitempty"`
	Version   string       `json:"version,omitempty"`
	Progress  *int         `json:"progress,omitempty"`
	RestartAt int64        `json:"restartAt,omitempty"`
	Error     string       `json:"error,omitempty"`
	Requester *DeviceLabel `json:"requester,omitempty"`
}

// PathReport contains no candidate identifiers or addresses. Bytes are interval deltas.
type PathReport struct {
	Path      string `json:"path"`
	UpBps     int64  `json:"upBps"`
	DownBps   int64  `json:"downBps"`
	RTT       int64  `json:"rttMs"`
	UpBytes   uint64 `json:"upBytes"`
	DownBytes uint64 `json:"downBytes"`
}

type Message struct {
	PathReports bool        `json:"pathReports,omitempty"`
	PathReport  *PathReport `json:"pathReport,omitempty"`
	// Issued by the authenticated loopback adapter, never by the account server.
	LAN               bool               `json:"lan,omitempty"`
	LANIP             string             `json:"lanIp,omitempty"`
	GatherMs          *int64             `json:"gatherMs,omitempty"`
	RelayMs           *int64             `json:"relayMs,omitempty"`
	Resident          bool               `json:"resident,omitempty"`
	TakeoverApproval  bool               `json:"takeoverApproval,omitempty"`
	ReplacePresence   bool               `json:"replacePresence,omitempty"`
	LANBusySupported  bool               `json:"lanBusySupported,omitempty"`
	LANBusy           bool               `json:"lanBusy,omitempty"`
	Trickle           bool               `json:"trickle,omitempty"`
	Candidate         string             `json:"candidate,omitempty"`
	Handoff           bool               `json:"handoff,omitempty"`
	ResumeID          string             `json:"resumeId,omitempty"`
	ICERestart        bool               `json:"iceRestart,omitempty"`
	Generation        uint64             `json:"generation,omitempty"`
	Kind              string             `json:"kind"`
	RequestID         string             `json:"requestId,omitempty"`
	Device            *Device            `json:"device,omitempty"`
	Target            string             `json:"target,omitempty"`
	AssistTarget      string             `json:"assistTarget,omitempty"`
	VerifyCode        string             `json:"verifyCode,omitempty"`
	UseFavoriteCode   bool               `json:"useFavoriteCode,omitempty"`
	SaveFavoriteCode  bool               `json:"saveFavoriteCode,omitempty"`
	Source            string             `json:"source,omitempty"`
	Token             string             `json:"token,omitempty"`
	Requester         *DeviceLabel       `json:"requester,omitempty"`
	RequesterUser     string             `json:"requesterUser,omitempty"`
	Account           bool               `json:"account,omitempty"`
	Assist            bool               `json:"assist,omitempty"`
	Verified          bool               `json:"verified,omitempty"`
	Code              string             `json:"code,omitempty"`
	Mode              string             `json:"mode,omitempty"`
	Expires           int64              `json:"expires,omitempty"`
	SDP               string             `json:"sdp,omitempty"`
	ICEServers        []ICEServer        `json:"iceServers,omitempty"`
	RelayOnly         bool               `json:"relayOnly,omitempty"`
	RelayVideoBitrate int                `json:"relayVideoBitrate,omitempty"`
	Audio             bool               `json:"audio,omitempty"`
	Profile           string             `json:"profile,omitempty"`
	Clipboard         bool               `json:"clipboard,omitempty"`
	Files             bool               `json:"files,omitempty"`
	Error             string             `json:"error,omitempty"`
	ErrorCode         string             `json:"errorCode,omitempty"`
	DisplayID         string             `json:"displayId,omitempty"`
	DisplayReady      bool               `json:"displayReady,omitempty"`
	DisplayInvite     *DisplayInvitation `json:"displayInvite,omitempty"`
	Tool              *ToolEvent         `json:"tool,omitempty"`
	Update            *DeviceUpdate      `json:"update,omitempty"`
}

type Profile struct{ Width, Height, FPS, InitialBitrate, MaxBitrate int }

func VideoProfile(name string) (Profile, bool) {
	switch name {
	case "high":
		// Native resolution (Retina pixels), 60 fps. The sender starts with the default bitrate ceiling.
		// Start at 16 Mbps to avoid low frame rates while GCC ramps up.
		return Profile{7680, 4320, 60, 16_000_000, hostio.MaxVideoBitrate}, true
	case "uhd":
		// As high, within 4K: Windows' H.264 decoder stops at 4096x2304.
		return Profile{3840, 2400, 60, 16_000_000, hostio.MaxVideoBitrate}, true
	case "balanced":
		return Profile{1280, 720, 30, 2_500_000, 3_500_000}, true
	case "smooth":
		return Profile{960, 540, 30, 1_400_000, 2_500_000}, true
	case "low":
		return Profile{960, 540, 15, 800_000, 1_600_000}, true
	default:
		return Profile{}, false
	}
}

// ReasonHeader names why the server refused a WebSocket upgrade, so a client
// can tell a full server from a proxy's own 503.
const ReasonHeader = "X-OpenRemote-Reason"
