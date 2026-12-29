// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import Foundation
import VideoToolbox

/// Structured HEVC 4:4:4 and HDR10 diagnostics for macOS host and viewer.
/// Kept separate from `RemoteVideo.swift` so headless bench tools can compile
/// `RemoteVideo.swift` without AppKit or `VirtualDisplay`.
enum RemoteColorDiagnostics {
  private static let chipName: String = {
    for key in ["machdep.cpu.brand_string", "hw.model"] {
      var size = 0
      if sysctlbyname(key, nil, &size, nil, 0) == 0, size > 1 {
        var buffer = [CChar](repeating: 0, count: size)
        if sysctlbyname(key, &buffer, &size, nil, 0) == 0 {
          let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
          if !value.isEmpty { return value }
        }
      }
    }
    return ""
  }()

  private static let osVersionString = "macOS " + ProcessInfo.processInfo.operatingSystemVersionString

  private static func displayEDRInfo(displayID: CGDirectDisplayID?) -> (state: String, detail: String, hasEDR: Bool) {
    let query: () -> (state: String, detail: String, hasEDR: Bool) = {
      let screens = NSScreen.screens
      if let displayID, displayID != 0 {
        if VirtualDisplay.shared.contains(displayID) {
          let name = VirtualDisplay.shared.name(displayID) ?? "CGVirtualDisplay"
          let pot = screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
          }?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
          if pot > 1.0 {
            return ("enabled", String(format: "%@ (EDR %.2fx)", name, pot), true)
          }
          return ("virtual_unsupported", "\(name) (CGVirtualDisplay SDR only)", false)
        }
        if let match = screens.first(where: {
          ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }) {
          let pot = match.maximumPotentialExtendedDynamicRangeColorComponentValue
          return (pot > 1.0 ? "enabled" : "unsupported",
                  String(format: "%@ (EDR %.2fx)", match.localizedName, pot), pot > 1.0)
        }
      }
      if let best = screens.max(by: {
        $0.maximumPotentialExtendedDynamicRangeColorComponentValue < $1.maximumPotentialExtendedDynamicRangeColorComponentValue
      }) {
        let pot = best.maximumPotentialExtendedDynamicRangeColorComponentValue
        return (pot > 1.0 ? "enabled" : "unsupported",
                String(format: "%@ (EDR %.2fx)", best.localizedName, pot), pot > 1.0)
      }
      return ("headless", "No active NSScreen", false)
    }
    return Thread.isMainThread ? query() : DispatchQueue.main.sync(execute: query)
  }

  static func host(displayID: CGDirectDisplayID?) -> [String: Any] {
    let hdrDisplay = displayEDRInfo(displayID: displayID)
    let hdrCap: [String: Any]
    #if !arch(arm64)
    hdrCap = ["supported": false, "reason": "arch_unsupported", "detail": "Intel Mac (\(chipName))"]
    #else
    if #available(macOS 15, *) {
      if !RemoteCodecs.canEncodeHDR {
        hdrCap = ["supported": false, "reason": "hw_encode_unsupported", "detail": "VideoToolbox Main 10 probe failed"]
      } else if !hdrDisplay.hasEDR {
        let reason: String
        switch hdrDisplay.state {
        case "virtual_unsupported": reason = "virtual_display_no_hdr"
        case "headless": reason = "headless_no_hdr_output"
        default: reason = "display_no_edr"
        }
        hdrCap = ["supported": false, "reason": reason, "detail": hdrDisplay.detail]
      } else {
        hdrCap = ["supported": true, "reason": "ok", "detail": "VideoToolbox HEVC Main 10 (GPU) · \(hdrDisplay.detail)"]
      }
    } else {
      hdrCap = ["supported": false, "reason": "os_too_old", "detail": osVersionString]
    }
    #endif
    return [
      "h264": [
        "supported": true,
        "reason": "ok",
        "detail": "VideoToolbox H.264 (GPU)",
      ],
      "h265": [
        "supported": true,
        "reason": "ok",
        "detail": "VideoToolbox H.265 (GPU)",
      ],
      "av1": [
        "supported": false,
        "reason": "hw_encode_unsupported",
        "detail": "macOS VideoToolbox does not expose AV1 hardware encoding",
      ],
      "hevc444": [
        "supported": false,
        "reason": "macos_no_hw_444_encode",
        "detail": "VTCompressionProperties.h exposes no HEVC 4:4:4 hardware profile",
      ],
      "hevcHdr": hdrCap,
      "env": [
        "role": "host",
        "os": "macos",
        "osVersion": osVersionString,
        "chip": chipName,
        "displayHdrState": hdrDisplay.state,
        "displayHdrDetail": hdrDisplay.detail,
        "softwareDecode": false,
        "nativeVideo": false,
      ],
    ]
  }

  static func viewer(software: Bool, hasNativeVideo: Bool) -> [String: Any] {
    let hdrDisplay = displayEDRInfo(displayID: nil)
    let cap444: [String: Any]
    let capHdr: [String: Any]
    if software {
      cap444 = ["supported": false, "reason": "software_decode_enabled", "detail": "CPU decode selected"]
      capHdr = ["supported": false, "reason": "software_decode_enabled", "detail": "CPU decode selected"]
    } else {
      let p444 = VideoDecoder.probeColor("h265-444")
      cap444 = ["supported": p444.supported, "reason": p444.reason, "detail": p444.detail]
      if !hasNativeVideo {
        capHdr = ["supported": false, "reason": "no_native_surface", "detail": "Metal NativeVideoSurface unavailable"]
      } else if !hdrDisplay.hasEDR {
        capHdr = ["supported": false, "reason": "display_no_edr", "detail": hdrDisplay.detail]
      } else {
        let pHdr = VideoDecoder.probeColor("h265-hdr")
        capHdr = ["supported": pHdr.supported, "reason": pHdr.reason, "detail": pHdr.detail]
      }
    }
    let hwH264 = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
    let hwH265 = RemoteCodecs.canDecodeHEVC
    let hwAv1 = AV1VideoDecoder.supported
    let capH264: [String: Any] = software
      ? ["supported": true, "reason": "software_only", "detail": "CPU decode selected"]
      : ["supported": true, "reason": hwH264 ? "ok" : "software_only", "detail": hwH264 ? "VideoToolbox H.264 (GPU)" : "VideoToolbox H.264 (CPU)"]
    let capH265: [String: Any] = software
      ? ["supported": hwH265, "reason": hwH265 ? "software_only" : "hw_decode_unsupported", "detail": hwH265 ? "CPU decode selected" : "HEVC unsupported"]
      : ["supported": hwH265, "reason": hwH265 ? "ok" : "hw_decode_unsupported", "detail": hwH265 ? "VideoToolbox H.265 (GPU)" : "VideoToolbox HEVC hardware decode unavailable"]
    let capAv1: [String: Any] = software
      ? ["supported": false, "reason": "software_decode_enabled", "detail": "CPU decode selected"]
      : ["supported": hwAv1, "reason": hwAv1 ? "ok" : "hw_decode_unsupported", "detail": hwAv1 ? "VideoToolbox AV1 (GPU)" : "AV1 hardware decode requires Apple M3 or newer"]
    return [
      "h264": capH264,
      "h265": capH265,
      "av1": capAv1,
      "hevc444": cap444,
      "hevcHdr": capHdr,
      "env": [
        "role": "viewer",
        "os": "macos",
        "osVersion": osVersionString,
        "chip": chipName,
        "displayHdrState": hdrDisplay.state,
        "displayHdrDetail": hdrDisplay.detail,
        "softwareDecode": software,
        "nativeVideo": hasNativeVideo,
      ],
    ]
  }
}
