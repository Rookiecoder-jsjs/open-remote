// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import "math"

const (
	MinVideoBitrate     = 300_000
	DefaultVideoBitrate = 30_000_000
	MaxVideoBitrate     = 500_000_000
)

const SecondDisplayViewOnly = "second-display-view-only"

const (
	ObserveStreamHealth = "observe-stream-health"
	StreamHealthSample  = "stream-health"
	ErrQualityBusy      = "quality_busy"
)

// StreamHealth is a sender snapshot for diagnosing changes in video throughput.
// A missing estimate or sent rate means that the sender has no measurement yet.
type StreamHealth struct {
	PathStats map[string]int `json:"pathStats,omitempty"`
	// Health snapshots share ordered quality-v1 with frame timing. These
	// cumulative counters distinguish local suppression from delayed delivery.
	HealthSequence       uint64 `json:"healthSequence"`
	QualityBufferedBytes uint64 `json:"qualityBufferedBytes"`
	HealthQueueSkips     uint64 `json:"healthQueueSkips"`
	QualitySendErrors    uint64 `json:"qualitySendErrors"`
	// Successful video RTP departures including repairs and estimated overhead.
	PacedVideoBps      *int     `json:"pacedVideoBps,omitempty"`
	CaptureFPS         *float64 `json:"captureFps,omitempty"`
	EncodeFPS          *float64 `json:"encodeFps,omitempty"`
	SentFPS            *float64 `json:"sentFps,omitempty"`
	LargestSendGapMs   *float64 `json:"largestSendGapMs,omitempty"`
	Width              int      `json:"width,omitempty"`
	Height             int      `json:"height,omitempty"`
	Codec              string   `json:"codec,omitempty"`
	GCCUsage           string   `json:"gccUsage,omitempty"`
	ApplicationLimited *bool    `json:"applicationLimited,omitempty"`
	// Cumulative RTCP message counts per peer; loss is the active SSRC's RR total.
	NACK             uint64 `json:"nackCount"`
	PLI              uint64 `json:"pliCount"`
	FIR              uint64 `json:"firCount"`
	KeyframeRequests uint64 `json:"keyframeRequests"`
	PacketsLost      uint32 `json:"packetsLost"`
	EstimateBps      *int   `json:"estimateBps,omitempty"`
	EncoderTargetBps int    `json:"encoderTargetBps"`
	TargetConfirmed  bool   `json:"targetConfirmed"`
	CeilingBps       int    `json:"ceilingBps"`
	PendingTargetBps int    `json:"pendingTargetBps,omitempty"`
	SentVideoBps     *int   `json:"sentVideoBps,omitempty"`
	PacerBps         int64  `json:"pacerBps,omitempty"`
	PacerQueueBytes  int64  `json:"pacerQueueBytes"`
	LossPermille     int    `json:"lossPermille"`
	EstimateStale    bool   `json:"estimateStale"`
	CapturePaused    bool   `json:"capturePaused"`
	ChangingVideo    bool   `json:"changingVideo"`
}

// HostEnvironment describes the host machine, build, and active network
// interface for session diagnostics.
// Every field is optional so older hosts remain fully compatible.
type HostEnvironment struct {
	OS               string `json:"os,omitempty"`
	OSVersion        string `json:"osVersion,omitempty"`
	Model            string `json:"model,omitempty"`
	AppVersion       string `json:"appVersion,omitempty"`
	GitVersion       string `json:"gitVersion,omitempty"`
	NicName          string `json:"nicName,omitempty"`
	NicType          string `json:"nicType,omitempty"`
	GPUName          string `json:"gpuName,omitempty"`
	GPUDriverVersion string `json:"gpuDriverVersion,omitempty"`
}

const AWDLRisk = "awdl-risk"

// Host-to-viewer transitions only. No OS error text crosses the data channel.
const (
	SystemAudioUnavailable = "system-audio-unavailable"
	SystemAudioRestored    = "system-audio-restored"
)

// QualityMessage is exchanged over the optional, versioned quality-v1 data channel.
// VideoFormat is advertised only by capture workers that implement format changes.
// LimitWidth/LimitHeight are an aspect-fit bounding box, not a display-mode change.
type QualityMessage struct {
	StreamEncoderProbe bool          `json:"streamEncoderProbe,omitempty"`
	StreamBlocks       []StreamBlock `json:"streamBlocks,omitempty"`
	StreamCapsVersion  int           `json:"streamCapsVersion,omitempty"`
	StreamModes        []StreamMode  `json:"streamModes,omitempty"`
	StreamID           string        `json:"streamId,omitempty"`
	NativePixels       bool          `json:"nativePixels,omitempty"`
	AdaptationNotice   bool          `json:"adaptationNotice,omitempty"`
	AWDLRisk           *bool         `json:"awdlRisk,omitempty"`
	Codec              string        `json:"codec,omitempty"`
	Preference         string        `json:"preference,omitempty"`
	// The encoder backend chosen together with Preference; empty is automatic.
	PreferredBackend string             `json:"preferredBackend,omitempty"`
	Codecs           []VideoCodecOption `json:"codecs,omitempty"`
	Kind             string             `json:"kind"`
	// Clock probes are optional and contain Unix microseconds (not RTP time).
	ClockClientUs   int64  `json:"clockClientUs,omitempty"`
	ClockHostRecvUs int64  `json:"clockHostRecvUs,omitempty"`
	ClockHostSendUs int64  `json:"clockHostSendUs,omitempty"`
	ClockHostWorkUs int64  `json:"clockHostWorkUs,omitempty"`
	Version         int    `json:"version,omitempty"`
	ID              string `json:"id,omitempty"`
	Bitrate         int    `json:"bitrate,omitempty"`
	AutoBitrate     bool   `json:"autoBitrate,omitempty"`
	Target          int    `json:"target,omitempty"`
	MaxBitrate      int    `json:"maxBitrate,omitempty"`
	Error           string `json:"error,omitempty"`
	ErrorCode       string `json:"errorCode,omitempty"`
	// On quality-applied, marks a capture-lifecycle abort (e.g. display swap)
	// rather than the active encoder rejecting the requested bitrate.
	Transient     bool `json:"transient,omitempty"`
	VideoFormat   bool `json:"videoFormat,omitempty"`
	FixedSize     bool `json:"fixedSize,omitempty"`
	ExtendedSizes bool `json:"extendedSizes,omitempty"`
	// NativeTouch is advertised in quality-ready/capabilities by hosts that
	// inject multi-touch contacts directly (Windows). Kept separate from
	// SessionSettings.Supports so older peers never reject session-state.
	NativeTouch bool `json:"nativeTouch,omitempty"`
	// On quality-ready, the worker orders format acknowledgements before new
	// pictures. On video-format-applied, the reference chain stayed intact.
	LiveCadence         bool  `json:"liveCadence,omitempty"`
	FreshFormatKeyframe bool  `json:"freshFormatKeyframe,omitempty"`
	FormatUnchanged     bool  `json:"formatUnchanged,omitempty"`
	LimitWidth          int   `json:"limitWidth,omitempty"`
	LimitHeight         int   `json:"limitHeight,omitempty"`
	Width               int   `json:"width,omitempty"`
	Height              int   `json:"height,omitempty"`
	FPS                 int   `json:"fps,omitempty"`
	Fatal               bool  `json:"fatal,omitempty"`
	ViewOnly            *bool `json:"viewOnly,omitempty"`
	// The host screen's display modes (resolution and scaling) and the
	// one in use; set-mode picks another.
	Modes []DisplayMode `json:"modes,omitempty"`
	Mode  string        `json:"mode,omitempty"`
	// What the host encodes and captures with, for the viewer's stats
	// ("H.264 · AMD", "WGC"). Display only.
	Encoder               string `json:"encoder,omitempty"`
	Capture               string `json:"capture,omitempty"`
	EncoderBackend        string `json:"encoderBackend,omitempty"`
	EncoderFallback       bool   `json:"encoderFallback,omitempty"`
	EncoderFallbackReason string `json:"encoderFallbackReason,omitempty"`
	GPUName               string `json:"gpuName,omitempty"`
	GPUDriverVersion      string `json:"gpuDriverVersion,omitempty"`
	// CaptureFlow is advertised by workers that can pause encoder submissions.
	CaptureFlow bool `json:"captureFlow,omitempty"`
	// frame-stats, once a second: average milliseconds a frame spent in
	// capture (OS presentation/update to capture receipt), encode, and send
	// (capture pipe to WebRTC plus an estimated pacer queue). A nil capture
	// is unknown; a pointer to zero is a valid measurement. Display only.
	CaptureMs     *float64 `json:"captureMs,omitempty"`
	CaptureSource string   `json:"captureSource,omitempty"`
	// Native worker to sender only. Count VT callbacks, including rate-control drops.
	VTAttempts int      `json:"vtAttempts,omitempty"`
	VTDrops    int      `json:"vtDrops,omitempty"`
	EncodeMs   float64  `json:"encodeMs,omitempty"`
	SendMs     float64  `json:"sendMs,omitempty"`
	PresentFPS *float64 `json:"presentFps,omitempty"`
	// SenderIntervalMs combines the encoder's measured average, the agent's
	// measured pipe-to-WebRTC average and an estimated pacer queue delay.
	// It is a windowed estimate, not a same-frame physical measurement.
	SenderIntervalMs      *float64 `json:"senderIntervalMs,omitempty"`
	SenderIntervalVersion int      `json:"senderIntervalVersion,omitempty"`
	// set-session / session-state (see SessionSettings).
	Session          *SessionSettings        `json:"session,omitempty"`
	Startup          *StartupTiming          `json:"startup,omitempty"`
	InputDiagnostics *HostInputDiagnostics   `json:"inputDiagnostics,omitempty"`
	NativeInput      *NativeInputDiagnostics `json:"nativeInput,omitempty"`
	StreamHealth     *StreamHealth           `json:"streamHealth,omitempty"`
	HostEnv          *HostEnvironment        `json:"hostEnv,omitempty"`
	ColorDiagnostics *ColorDiagnostics       `json:"colorDiagnostics,omitempty"`
	Paused           *bool                   `json:"paused,omitempty"`
}

// ValidPresentFPS preserves zero and rejects unknown, negative or corrupt values.
func ValidPresentFPS(fps *float64) *float64 {
	if fps == nil || math.IsNaN(*fps) || math.IsInf(*fps, 0) || *fps < 0 || *fps >= 2000 {
		return nil
	}
	return fps
}

// SanitizeHostEnv trims control characters and oversized strings from a host
// environment report, returning nil if no fields are present.
func SanitizeHostEnv(env *HostEnvironment) *HostEnvironment {
	if env == nil {
		return nil
	}
	clean := func(s string) string {
		if len(s) > 128 {
			s = s[:128]
		}
		out := make([]rune, 0, len(s))
		for _, r := range s {
			if r >= 0x20 && r != 0x7f {
				out = append(out, r)
			}
		}
		return string(out)
	}
	res := HostEnvironment{
		OS:               clean(env.OS),
		OSVersion:        clean(env.OSVersion),
		Model:            clean(env.Model),
		AppVersion:       clean(env.AppVersion),
		GitVersion:       clean(env.GitVersion),
		NicName:          clean(env.NicName),
		NicType:          clean(env.NicType),
		GPUName:          clean(env.GPUName),
		GPUDriverVersion: clean(env.GPUDriverVersion),
	}
	if res == (HostEnvironment{}) {
		return nil
	}
	return &res
}

// ValidEncoderBackend allowlists canonical encoder backend identifiers.
func ValidEncoderBackend(backend string) string {
	switch backend {
	case "nvenc-sdk", "amf", "ffmpeg-amf", "ffmpeg-nvenc", "ffmpeg-qsv",
		"mft", "software", "videotoolbox", "mediacodec", "vaapi":
		return backend
	default:
		return ""
	}
}

// SanitizeTelemetryText strips control characters and bounds string length.
func SanitizeTelemetryText(s string, maxLen int) string {
	if maxLen <= 0 || s == "" {
		return ""
	}
	if len(s) > maxLen {
		s = s[:maxLen]
	}
	out := make([]rune, 0, len(s))
	for _, r := range s {
		if r >= 0x20 && r != 0x7f {
			out = append(out, r)
		}
	}
	return string(out)
}

// ValidCaptureMs preserves zero and rejects unknown, stale or corrupt values.
func ValidCaptureMs(ms *float64) *float64 {
	if ms == nil || math.IsNaN(*ms) || math.IsInf(*ms, 0) || *ms < 0 || *ms >= 2000 {
		return nil
	}
	return ms
}

func ValidCaptureSource(source string, ms *float64) string {
	if ms != nil && (source == "sck" || source == "dxgi" || source == "wgc") {
		return source
	}
	return ""
}

// DisplayMode is one resolution of the host screen: its size in points
// and in pixels (twice the points for a HiDPI mode).
type DisplayMode struct {
	ID           string `json:"id"`
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	PixelWidth   int    `json:"pixelWidth"`
	PixelHeight  int    `json:"pixelHeight"`
	RefreshRates []int  `json:"refreshRates,omitempty"`
}

// ValidModeID accepts the host's mode IDs ("1470x956@2").
func ValidModeID(id string) bool {
	if len(id) < 3 || len(id) > 24 {
		return false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c == 'x' || c == '@' || c == '.') {
			return false
		}
	}
	return true
}

func ValidModeRequest(m QualityMessage) bool {
	return m.Kind == "set-mode" && ValidQualityID(m.ID) && ValidModeID(m.Mode)
}

func ValidQualityRequest(m QualityMessage) bool {
	return m.Kind == "set" && ValidQualityID(m.ID) &&
		m.Bitrate >= MinVideoBitrate && m.Bitrate <= MaxVideoBitrate
}

// ValidVideoFormat is intentionally a small, interoperable, bounded set.
func ValidVideoFormat(m QualityMessage) bool {
	if m.Kind != "set-video" || !ValidQualityID(m.ID) {
		return false
	}
	if !ValidStreamFPS(m.FPS) {
		return false
	}
	if m.NativePixels {
		return m.FixedSize && LargeStream(m.LimitWidth, m.LimitHeight)
	}
	w, h := m.LimitWidth, m.LimitHeight
	if w < h {
		w, h = h, w
	}
	switch {
	case w == 2560 && h == 1440, w == 3840 && h == 2160:
		return true
	case w == 640 && h == 360,
		w == 960 && h == 540,
		w == 1280 && h == 720,
		w == 1920 && h == 1080,
		// Boxes for 16:10 screens, and "original" (no practical limit).
		w == 1280 && h == 800,
		w == 1920 && h == 1200,
		w == 2560 && h == 1600,
		w == 3840 && h == 2400,
		w == 7680 && h == 4320:
		return true
	}
	return false
}

func ValidVideoState(m QualityMessage) bool {
	return m.Width >= 2 && m.Height >= 2 && m.Width <= m.LimitWidth && m.Height <= m.LimitHeight && m.Width%2 == 0 && m.Height%2 == 0 && ValidVideoFormat(QualityMessage{Kind: "set-video", ID: "state", NativePixels: m.NativePixels, FixedSize: m.NativePixels, LimitWidth: m.LimitWidth, LimitHeight: m.LimitHeight, FPS: m.FPS})
}

const MediaPause = "media-pause"

func ValidQualityID(id string) bool {
	if len(id) < 1 || len(id) > 48 {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}
