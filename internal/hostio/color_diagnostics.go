// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

// Canonical reason codes reported by either endpoint for h265-444 and h265-hdr.
// Keep values stable and ASCII-only so older/newer peers can map them safely.
const (
	ColorReasonOK                   = "ok"
	ColorReasonMacOSNoHW444Encode   = "macos_no_hw_444_encode"
	ColorReasonHWEncodeUnsupported  = "hw_encode_unsupported"
	ColorReasonHWDecodeUnsupported  = "hw_decode_unsupported"
	ColorReasonOSTooOld             = "os_too_old"
	ColorReasonArchUnsupported      = "arch_unsupported"
	ColorReasonSoftwareDecode       = "software_decode_enabled"
	ColorReasonDisplayHDROff        = "display_hdr_off"
	ColorReasonDisplayNoEDR         = "display_no_edr"
	ColorReasonDisplayNoHDR10       = "display_no_hdr10"
	ColorReasonVirtualDisplayNoHDR  = "virtual_display_no_hdr"
	ColorReasonHeadlessNoHDROutput  = "headless_no_hdr_output"
	ColorReasonD3DUnavailable       = "d3d_unavailable"
	ColorReasonDXVAUnsupported      = "dxva_unsupported"
	ColorReasonProbeFailed          = "probe_failed"
	ColorReasonProbeTimeout         = "probe_timeout"
	ColorReasonProbeChromaSubsample = "probe_chroma_subsampled"
	ColorReasonNoNativeSurface      = "no_native_surface"
	ColorReasonHeadroomUnavailable  = "headroom_unavailable"
	ColorReasonPlatformUnsupported  = "platform_unsupported"
	ColorReasonSoftwareOnly         = "software_only"
)

// DisplayHDRState describes the active output/display HDR state on an endpoint.
const (
	DisplayHDRStateEnabled            = "enabled"
	DisplayHDRStateDisabled           = "disabled"
	DisplayHDRStateUnsupported        = "unsupported"
	DisplayHDRStateVirtualUnsupported = "virtual_unsupported"
	DisplayHDRStateHeadless           = "headless"
	DisplayHDRStateUnknown            = "unknown"
)

// ColorCapability reports whether one endpoint can encode (host) or decode and
// present (viewer) an advanced HEVC color stream, plus the precise reason code.
type ColorCapability struct {
	Supported bool   `json:"supported"`
	Reason    string `json:"reason,omitempty"`
	Detail    string `json:"detail,omitempty"`
}

// ColorEnvironment summarizes the hardware, OS, and display HDR state relevant
// to HEVC 4:4:4 and HDR10 negotiation on one endpoint.
type ColorEnvironment struct {
	Role             string `json:"role,omitempty"`
	OS               string `json:"os,omitempty"`
	OSVersion        string `json:"osVersion,omitempty"`
	Chip             string `json:"chip,omitempty"`
	DriverVersion    string `json:"driverVersion,omitempty"`
	DisplayHDRState  string `json:"displayHdrState,omitempty"`
	DisplayHDRDetail string `json:"displayHdrDetail,omitempty"`
	SoftwareDecode   bool   `json:"softwareDecode,omitempty"`
	NativeVideo      bool   `json:"nativeVideo,omitempty"`
}

// ColorDiagnostics carries structured, backward-compatible codec and HEVC
// 4:4:4 / HDR10 capability diagnostics from one endpoint.
type ColorDiagnostics struct {
	H264    *ColorCapability `json:"h264,omitempty"`
	H265    *ColorCapability `json:"h265,omitempty"`
	AV1     *ColorCapability `json:"av1,omitempty"`
	HEVC444 ColorCapability  `json:"hevc444"`
	HEVCHDR ColorCapability  `json:"hevcHdr"`
	Env     ColorEnvironment `json:"env"`
}

func validColorReason(reason string) string {
	switch reason {
	case ColorReasonOK,
		ColorReasonMacOSNoHW444Encode,
		ColorReasonHWEncodeUnsupported,
		ColorReasonHWDecodeUnsupported,
		ColorReasonOSTooOld,
		ColorReasonArchUnsupported,
		ColorReasonSoftwareDecode,
		ColorReasonDisplayHDROff,
		ColorReasonDisplayNoEDR,
		ColorReasonDisplayNoHDR10,
		ColorReasonVirtualDisplayNoHDR,
		ColorReasonHeadlessNoHDROutput,
		ColorReasonD3DUnavailable,
		ColorReasonDXVAUnsupported,
		ColorReasonProbeFailed,
		ColorReasonProbeTimeout,
		ColorReasonProbeChromaSubsample,
		ColorReasonNoNativeSurface,
		ColorReasonHeadroomUnavailable,
		ColorReasonPlatformUnsupported,
		ColorReasonSoftwareOnly:
		return reason
	default:
		return ""
	}
}

func validDisplayHDRState(state string) string {
	switch state {
	case DisplayHDRStateEnabled,
		DisplayHDRStateDisabled,
		DisplayHDRStateUnsupported,
		DisplayHDRStateVirtualUnsupported,
		DisplayHDRStateHeadless,
		DisplayHDRStateUnknown:
		return state
	default:
		return ""
	}
}

func validColorRole(role string) string {
	switch role {
	case "host", "viewer":
		return role
	default:
		return ""
	}
}

// SanitizeColorDiagnostics validates reason/state enums and strips control
// characters and oversized fields so diagnostics remain safe on the wire.
func SanitizeColorDiagnostics(in *ColorDiagnostics) *ColorDiagnostics {
	if in == nil {
		return nil
	}
	cleanCap := func(c ColorCapability) ColorCapability {
		reason := validColorReason(c.Reason)
		if c.Supported && reason == "" {
			reason = ColorReasonOK
		}
		return ColorCapability{
			Supported: c.Supported,
			Reason:    reason,
			Detail:    SanitizeTelemetryText(c.Detail, 160),
		}
	}
	cleanOpt := func(c *ColorCapability) *ColorCapability {
		if c == nil {
			return nil
		}
		cleaned := cleanCap(*c)
		return &cleaned
	}
	return &ColorDiagnostics{
		H264:    cleanOpt(in.H264),
		H265:    cleanOpt(in.H265),
		AV1:     cleanOpt(in.AV1),
		HEVC444: cleanCap(in.HEVC444),
		HEVCHDR: cleanCap(in.HEVCHDR),
		Env: ColorEnvironment{
			Role:             validColorRole(in.Env.Role),
			OS:               SanitizeTelemetryText(in.Env.OS, 32),
			OSVersion:        SanitizeTelemetryText(in.Env.OSVersion, 96),
			Chip:             SanitizeTelemetryText(in.Env.Chip, 128),
			DriverVersion:    SanitizeTelemetryText(in.Env.DriverVersion, 64),
			DisplayHDRState:  validDisplayHDRState(in.Env.DisplayHDRState),
			DisplayHDRDetail: SanitizeTelemetryText(in.Env.DisplayHDRDetail, 160),
			SoftwareDecode:   in.Env.SoftwareDecode,
			NativeVideo:      in.Env.NativeVideo,
		},
	}
}
