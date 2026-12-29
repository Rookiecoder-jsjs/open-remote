// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import FlutterMacOS
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement
import openremote_native

/// Mac-only preferences owned by the process that applies them.
final class MacAppPreferences {
  private enum CloseAction: String { case hide, quit }
  private enum WakeMode: String { case system, pluggedIn, always }

  private let defaults = UserDefaults.standard
  private let closeKey = "openremote.mac.closeAction"
  private let wakeKey = "openremote.mac.wakeMode"
  private var powerSource: CFRunLoopSource?
  private var assertion: IOPMAssertionID = 0

  private var closeAction: CloseAction {
    defaults.string(forKey: closeKey).flatMap(CloseAction.init(rawValue:)) ?? .hide
  }

  private var wakeMode: WakeMode {
    defaults.string(forKey: wakeKey).flatMap(WakeMode.init(rawValue:)) ?? .system
  }

  var closeQuits: Bool { closeAction == .quit }

  func start() {
    if !apply(wakeMode) {
      NSLog("Open Remote could not apply its saved keep-awake preference")
    }
  }

  func stop() {
    stopPowerMonitoring()
    releaseAssertion()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "preferences":
      break
    case "setCloseAction":
      guard let raw = call.arguments as? String, let action = CloseAction(rawValue: raw) else {
        return result(FlutterError(code: "invalid_preference", message: nil, details: nil))
      }
      defaults.set(action.rawValue, forKey: closeKey)
    case "setWakeMode":
      guard let raw = call.arguments as? String, let mode = WakeMode(rawValue: raw) else {
        return result(FlutterError(code: "invalid_preference", message: nil, details: nil))
      }
      guard apply(mode) else {
        _ = apply(wakeMode)
        return result(FlutterError(code: "keep_awake_failed", message: nil, details: nil))
      }
      defaults.set(mode.rawValue, forKey: wakeKey)
    case "setLaunchAtLogin":
      guard #available(macOS 13.0, *), let enabled = call.arguments as? Bool else {
        return result(FlutterError(code: "login_item_unavailable", message: nil, details: nil))
      }
      let service = SMAppService.mainApp
      do {
        switch (enabled, service.status) {
        case (true, .enabled):
          break
        case (true, .requiresApproval):
          SMAppService.openSystemSettingsLoginItems()
        case (true, _):
          try service.register()
        case (false, .notRegistered), (false, .notFound):
          break
        case (false, _):
          try service.unregister()
        }
      } catch {
        // macOS can report a registration error while awaiting approval.
        if enabled && service.status == .enabled {
          // A concurrent registration has already reached the requested state.
          break
        } else if enabled && service.status == .requiresApproval {
          SMAppService.openSystemSettingsLoginItems()
        } else {
          let native = error as NSError
          return result(FlutterError(
            code: "login_item_failed", message: error.localizedDescription,
            details: ["domain": native.domain, "code": native.code]))
        }
      }
    case "openLoginItems":
      if #available(macOS 13.0, *) { SMAppService.openSystemSettingsLoginItems() }
    case "setPauseAWDL", "removeAWDLHelper":
      guard let args = call.arguments as? [String: Any], let prompt = args["prompt"] as? String else {
        return result(FlutterError(code: "invalid_preference", message: nil, details: nil))
      }
      let removing = call.method == "removeAWDLHelper"
      OpenRemoteNativePlugin.configureAWDL(enabled: !removing && args["enabled"] as? Bool == true,
        removing: removing, prompt: prompt) { outcome in
        switch outcome {
        case .success: result(self.snapshot())
        case .failure: result(FlutterError(code: "awdl_helper_failed", message: nil, details: nil))
        }
      }
      return
    default:
      return result(FlutterMethodNotImplemented)
    }
    result(snapshot())
  }

  private func snapshot() -> [String: Any] {
    var values = OpenRemoteNativePlugin.awdlPreferences
    values["closeAction"] = closeAction.rawValue
    values["wakeMode"] = wakeMode.rawValue
    values["loginStatus"] = loginStatus
    return values
  }

  private var loginStatus: String {
    guard #available(macOS 13.0, *) else { return "unsupported" }
    switch SMAppService.mainApp.status {
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notRegistered: return "disabled"
    case .notFound: return "unavailable"
    @unknown default: return "unavailable"
    }
  }

  private func apply(_ mode: WakeMode) -> Bool {
    if mode == .pluggedIn {
      if powerSource == nil {
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
          guard let context else { return }
          let preferences = Unmanaged<MacAppPreferences>.fromOpaque(context).takeUnretainedValue()
          _ = preferences.updateAssertion(for: .pluggedIn)
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        powerSource = source
      }
    } else {
      stopPowerMonitoring()
    }
    return updateAssertion(for: mode)
  }

  private func updateAssertion(for mode: WakeMode) -> Bool {
    let onAC: Bool
    if mode == .pluggedIn, let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
      onAC = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPSACPowerValue
    } else {
      onAC = false
    }
    guard mode == .always || onAC else {
      releaseAssertion()
      return true
    }
    if assertion != 0 { return true }
    return IOPMAssertionCreateWithName(
      kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "Open Remote is keeping this Mac available" as CFString, &assertion) == kIOReturnSuccess
  }

  private func stopPowerMonitoring() {
    if let powerSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes)
      self.powerSource = nil
    }
  }

  private func releaseAssertion() {
    if assertion != 0 { IOPMAssertionRelease(assertion) }
    assertion = 0
  }
}
