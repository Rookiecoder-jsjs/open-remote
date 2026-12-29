// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import FlutterMacOS
import Foundation

/// The session page's SDR picture.
private final class NativeVideoViewFactory: NSObject, FlutterPlatformViewFactory {
  private let lookup: (String) -> RemoteNativeVideo?
  init(lookup: @escaping (String) -> RemoteNativeVideo?) { self.lookup = lookup }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? { FlutterStandardMessageCodec.sharedInstance() }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let token: String
    if let raw = args as? String {
      token = raw
    } else if let dict = args as? [String: Any], let streamToken = dict["streamToken"] as? String {
      token = streamToken
    } else {
      token = ""
    }
    return NativeVideoSurface(video: lookup(token))
  }
}

/// `openremote_native/remote`: remote sessions for one Flutter engine. Session
/// windows run viewers (their textures belong to that engine); the main
/// window runs the host.
final class RemoteChannel {
  static var isQuitting = false

  /// Held from the first host session on (see hostStart).
  private static var hostActivity: NSObjectProtocol?
  private let channel: FlutterMethodChannel
  private let textures: FlutterTextureRegistry
  private weak var ownerView: NSView?
  private var viewers: [String: RemoteViewerSession] = [:]
  private var hosts: [String: AnyObject] = [:]
  private var headlessDisplayObserver: NSObjectProtocol?
  private var attachedStreamToken: String?
  private var activeCursorToken: String?
  private weak var activeCursorChrome: DetachedSessionChrome?
  private let streamCursorTracker = RemoteCursorTracker()

  init(registrar: FlutterPluginRegistrar) {
    channel = FlutterMethodChannel(name: "openremote_native/remote", binaryMessenger: registrar.messenger)
    textures = registrar.textures
    ownerView = registrar.view
    // Restore any display state left behind by an earlier run.
    registrar.register(
      NativeVideoViewFactory { [weak self] id in
        self?.viewers[id]?.texture.nativeVideo ?? NativeVideoRegistry.shared.video(for: id)
      },
      withId: "openremote_native/native-video"
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  private func error(_ code: String, _ message: String? = nil) -> FlutterError {
    FlutterError(code: code, message: message, details: nil)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let id = args["id"] as? String ?? ""
    switch call.method {
    case "pairingServiceSupported":
      if #available(macOS 13.0, *) {
        result(Bundle.main.url(forAuxiliaryExecutable: "openremote-pairing") != nil)
      } else {
        result(false)
      }
    case "pairingServiceAdopt", "pairingServiceRestore", "pairingServiceCertificate", "pairingServiceSign":
      if #available(macOS 13.0, *) {
        PairingService.handle(call.method, args) { result($0) }
      } else {
        result(nil)
      }
    case "unlockVaultBiometrics", "unlockVaultWrite", "unlockVaultRead", "unlockVaultDelete":
      UnlockVault.handle(call.method, args) { result($0) }
    case "available":
      var hosting = false
      if #available(macOS 12.3, *) { hosting = true }
      result(["helper": RemoteHelper.url != nil, "host": hosting])

    case "viewerStart":
      guard !Self.isQuitting else { return result(error("app_quitting")) }
      let target = args["target"] as? String ?? ""
      let assistTarget = args["assistTarget"] as? String ?? ""
      guard let server = args["server"] as? String, let token = args["token"] as? String,
        let source = args["source"] as? String, (!target.isEmpty || !assistTarget.isEmpty)
      else { return result(error("invalid_request")) }
      VideoDecoder.software = args["softwareDecode"] as? Bool == true
      let sessionID = UUID().uuidString
      let unifiedDetachedWindows = true
        && (args["unifiedDetachedWindows"] as? Bool ?? true)
      do {
        let session = try RemoteViewerSession(
          sessionID: sessionID,
          registry: textures, server: server, token: token, source: source, target: target,
          assistTarget: assistTarget, verifyCode: args["verifyCode"] as? String ?? "",
          useFavoriteCode: args["useFavoriteCode"] as? Bool == true,
          saveFavoriteCode: args["saveFavoriteCode"] as? Bool == true,
          mode: args["mode"] as? String ?? "control", profile: args["profile"] as? String ?? "high",
          observeStreamHealth: args["observeStreamHealth"] as? Bool == true,
          allowNativeVideo: args["allowNativeVideo"] as? Bool == true,
          unifiedDetachedWindows: unifiedDetachedWindows
        ) { [weak self] event in
          guard let self else { return }
          if event["kind"] as? String == "ended" {
            self.viewers[sessionID] = nil
            if self.viewers.isEmpty {
              (self.ownerView?.window?.delegate as? SessionFullScreenDelegate)?.confirmClose = false
            }
          }
          self.channel.invokeMethod("viewerEvent", arguments: ["id": sessionID, "event": event])
        }
        session.chrome.main = ownerView?.window
        (ownerView?.window?.delegate as? SessionFullScreenDelegate)?.confirmClose = true
        viewers[sessionID] = session
        result(["id": sessionID, "textureId": session.texture.textureId,
                "nativeVideo": session.texture.nativeVideo != nil,
                "unifiedDetachedWindows": unifiedDetachedWindows])
      } catch RemoteViewerSession.Failure.helperMissing {
        result(error("helper_missing"))
      } catch {
        result(self.error("start_failed"))
      }
    case "viewerSmooth":
      viewers[id]?.setSmooth(args["on"] as? Bool == true)
      result(nil)
    case "viewerInput":
      if let input = args["input"] as? [String: Any] { viewers[id]?.input(input) }
      result(nil)
    case "streamInput":
      if let token = args["token"] as? String, let input = args["input"] as? [String: Any] {
        NativeVideoRegistry.shared.sendInput(for: token, input: input)
      }
      result(nil)
    case "streamMetrics":
      if let token = args["token"] as? String,
         let width = (args["width"] as? NSNumber)?.doubleValue,
         let height = (args["height"] as? NSNumber)?.doubleValue {
        let scale = (args["scale"] as? NSNumber)?.doubleValue
          ?? Double(ownerView?.window?.backingScaleFactor ?? 1.0)
        NativeVideoRegistry.shared.reportMetrics(for: token, width: width, height: height, scale: scale)
      }
      result(nil)
    case "streamAttachWindow":
      if let token = args["token"] as? String, !token.isEmpty, let window = ownerView?.window {
        if let prev = attachedStreamToken, prev != token {
          NativeVideoRegistry.shared.detachWindow(for: prev)
        }
        attachedStreamToken = token
        NativeVideoRegistry.shared.attachWindow(window, for: token)
        result(true)
      } else {
        result(false)
      }
    case "streamDetachWindow":
      let token = args["token"] as? String ?? attachedStreamToken ?? ""
      if attachedStreamToken == token { attachedStreamToken = nil }
      if !token.isEmpty { NativeVideoRegistry.shared.detachWindow(for: token) }
      if activeCursorToken == token { clearStreamCursor() }
      result(nil)
    case "streamCheckDockDrop":
      if let token = args["token"] as? String, !token.isEmpty {
        result(NativeVideoRegistry.shared.isPointerOverMainTabStrip(for: token))
      } else {
        result(false)
      }
    case "streamCursorActive":
      let token = args["token"] as? String ?? ""
      let active = args["active"] as? Bool == true
      if active, !token.isEmpty {
        setStreamCursorActive(token: token)
      } else if token.isEmpty || activeCursorToken == token {
        clearStreamCursor()
      }
      result(nil)
    case "streamResizeWindow":
      if let window = ownerView?.window,
         !window.styleMask.contains(.fullScreen),
         let width = (args["width"] as? NSNumber)?.doubleValue,
         let height = (args["height"] as? NSNumber)?.doubleValue,
         width > 0, height > 0 {
        let barHeight = (args["barHeight"] as? NSNumber)?.doubleValue ?? 46.0
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetContent = NSSize(
          width: min(max(320, CGFloat(width)), visible.width - 24),
          height: min(max(180, CGFloat(height) + CGFloat(barHeight)), visible.height - 24)
        )
        let targetFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContent)).size
        let current = window.frame
        let nextX = min(max(visible.minX, current.origin.x), max(visible.minX, visible.maxX - targetFrameSize.width))
        let nextY = min(max(visible.minY, current.maxY - targetFrameSize.height), max(visible.minY, visible.maxY - targetFrameSize.height))
        window.setFrame(NSRect(x: nextX, y: nextY, width: targetFrameSize.width, height: targetFrameSize.height), display: true)
      }
      result(nil)
    case "viewerClipboard":
      if let clip = args["clip"] as? [String: Any] { viewers[id]?.clipboard(clip) }
      result(nil)
    case "localClipboardRevision":
      result(RemoteClipboard.revision)
    case "localClipboardRead":
      result(RemoteClipboard.read())
    case "localClipboardWrite":
      result(RemoteClipboard.write(args))
    case "viewerLaunch":
      if let request = args["requestId"] as? String, let appID = args["appId"] as? String {
        viewers[id]?.launchApp(request, appID)
      }
      result(nil)
    case "viewerQuality":
      if let command = args["command"] as? [String: Any] { viewers[id]?.quality(command) }
      result(nil)
    case "viewerMute":
      viewers[id]?.setMuted(args["muted"] as? Bool == true)
      result(nil)
    case "viewerRegionLuma":
      let video = viewers[id]?.texture.nativeVideo ?? NativeVideoRegistry.shared.video(for: id)
      let frame = video?.statsFrame
      ViewerRegionLuma.read(frame?.image, hdr: frame?.hdr == true, crop: args["crop"], result: result)
    case "viewerScreenshot":
      guard let session = viewers[id] else { return result(error("no_session", "Session not found")) }
      let slot = (args["slot"] as? NSNumber)?.intValue ?? 0
      if slot > 0 {
        session.windowScreenshot(slot: slot) { shot in
          guard let shot else { return result(self.error("no_frame", "No decoded window frame yet")) }
          result([
            "png": FlutterStandardTypedData(bytes: shot.data),
            "width": shot.width,
            "height": shot.height,
          ])
        }
      } else {
        session.screenshot { shot in
          guard let shot else { return result(self.error("no_frame", "No decoded frame yet")) }
          result([
            "png": FlutterStandardTypedData(bytes: shot.data),
            "width": shot.width,
            "height": shot.height,
          ])
        }
      }
    case "viewerWindowFrames":
      guard let session = viewers[id] else { return result([]) }
      result(session.windowFrames())
    case "viewerMicrophone":
      guard let viewer = viewers[id] else { return result(error("invalid_request")) }
      viewer.setMicrophone(
        args["enabled"] as? Bool == true, inputUID: args["inputUid"] as? String,
        installDriver: args["installDriver"] as? Bool == true)
      result(nil)
    case "microphoneInputs":
      result(RemoteMicrophoneDevice.inputs())
    case "hostMicrophoneSetupIssue":
      guard #available(macOS 12.3, *) else { return result(nil) }
      Task { @MainActor in result(RemoteMicrophoneSetup.issue) }
    case "installHostMicrophone":
      Task { @MainActor in
        do {
          _ = try await RemoteMicrophoneSetup.prepare()
          result(nil)
        } catch {
          let code = (error as? RemoteMicrophoneSetup.Failure)?.rawValue ?? "virtual-device-install-failed"
          result(FlutterError(code: code, message: nil, details: nil))
        }
      }
    case "viewerStop":
      viewers[id]?.stop()
      result(nil)

    case "videoCapabilities":
      // Opening the encoders takes a moment.
      DispatchQueue.global(qos: .userInitiated).async {
        let list = ["encoders": RemoteCodecs.encoders, "decoders": RemoteCodecs.decoders]
        DispatchQueue.main.async { result(list) }
      }
    case "localColorDiagnostics":
      let software = (args["softwareDecode"] as? Bool) ?? VideoDecoder.software
      DispatchQueue.global(qos: .userInitiated).async {
        let viewer = RemoteColorDiagnostics.viewer(software: software, hasNativeVideo: true)
        let host = RemoteColorDiagnostics.host(displayID: CGMainDisplayID())
        DispatchQueue.main.async { result(["viewer": viewer, "host": host]) }
      }
    case "hostStart":
      guard !Self.isQuitting else { return result(error("app_quitting")) }
      guard #available(macOS 12.3, *) else { return result(error("unsupported")) }
      // A host must answer while nobody looks at it (locked, screen off,
      // window hidden): no App Nap, which would stall the timers that
      // bring the next session's helper up.
      if Self.hostActivity == nil {
        Self.hostActivity = ProcessInfo.processInfo.beginActivity(
          options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "OpenRemote accepts remote sessions")
      }
      guard let server = args["server"] as? String, let token = args["token"] as? String,
        let device = args["device"] as? String, let name = args["name"] as? String
      else { return result(error("invalid_request")) }
      let settings = (args["secondDisplay"] as? [String: Any]).flatMap(SecondDisplaySettings.init)
      if args["secondDisplay"] != nil && settings == nil { return result(error("invalid_request")) }
      if settings != nil {
        guard RemoteHostSession.screenAllowed else { return result(error("permission-screen")) }
        guard RemoteHostSession.inputAllowed else { return result(error("permission-input")) }
      } else {
        VirtualDisplay.shared.recoverOrPrepare()
        if headlessDisplayObserver == nil {
          headlessDisplayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
          ) { [weak self] _ in
            guard let self else { return }
            let busy = self.hosts.values.contains {
              guard let session = $0 as? RemoteHostSession else { return false }
              return session.isInUse || (session.captureStarted && !session.closed)
            }
            if !busy && !VirtualDisplay.shared.restoring && !VirtualDisplay.shared.sessionActive && !VirtualDisplay.needed && VirtualDisplay.shared.displayID != 0 {
              VirtualDisplay.shared.removeAll()
            }
          }
        }
      }
      let sessionID = UUID().uuidString
      do {
        let session = try RemoteHostSession(
          server: server, token: token, deviceID: device, name: name, privacy: args["privacy"] as? Bool == true,
          lockOnEnd: args["lockOnEnd"] as? Bool == true, secondDisplay: settings
        ) {
          [weak self] event in
          guard let self else { return }
          if event["kind"] as? String == "ended" { self.hosts[sessionID] = nil }
          self.channel.invokeMethod("hostEvent", arguments: ["id": sessionID, "event": event])
        }
        session.replace = { [weak self] next in self?.hosts[sessionID] = next }
        hosts[sessionID] = session
        result(sessionID)
      } catch RemoteHostSession.Failure.helperMissing {
        result(error("helper_missing"))
      } catch {
        result(self.error("start_failed"))
      }
    case "hostAnswer":
      guard #available(macOS 12.3, *), let session = hosts[id] as? RemoteHostSession else { return result("deny") }
      guard session.secondDisplay != nil || args["requestId"] as? String == session.requestID else { return result("deny") }
      session.privacyDefault = args["privacy"] as? Bool ?? session.privacyDefault
      session.lockDefault = args["lockOnEnd"] as? Bool ?? session.lockDefault
      result(session.answer(args["mode"] as? String ?? "deny", videoEncoder: args["videoEncoder"] as? String ?? ""))
    case "hostSecondDisplayViewOnly":
      guard #available(macOS 12.3, *), let session = hosts[id] as? RemoteHostSession,
        let enabled = args["viewOnly"] as? Bool else { return result(false) }
      result(session.setSecondDisplayViewOnly(enabled))
    case "openDisplaySettings":
      let pane: String
      if #available(macOS 13.0, *) {
        pane = "com.apple.Displays-Settings.extension"
      } else {
        pane = "com.apple.preference.displays"
      }
      guard let url = URL(string: "x-apple.systempreferences:\(pane)") else { return result(false) }
      result(NSWorkspace.shared.open(url))
    case "hostEndSession":
      if #available(macOS 12.3, *), let session = hosts[id] as? RemoteHostSession,
         args["requestId"] as? String == session.requestID { session.endSession() }
      result(nil)
    case "hostStop":
      if #available(macOS 12.3, *) { (hosts[id] as? RemoteHostSession)?.stop() }
      result(nil)
    case "hostPermissions":
      guard #available(macOS 12.3, *) else {
        return result(["screen": false, "input": false, "fullDisk": Self.fullDiskAllowed])
      }
      let screen = RemoteHostSession.screenAllowed
      result([
        "screen": screen,
        "input": RemoteHostSession.inputAllowed,
        "fullDisk": Self.fullDiskAllowed,
        "screenPending": !screen && Self.screenGrantedSinceLaunch,
      ])
    case "openPermissionSettings":
      let paneArg = args["pane"] as? String ?? "input"
      let kind: PermissionGuidePanel.Kind
      let pane: String
      switch paneArg {
      case "screen":
        kind = .screen
        pane = "Privacy_ScreenCapture"
      case "fullDisk", "full_disk":
        kind = .fullDisk
        pane = "Privacy_AllFiles"
      default:
        kind = .input
        pane = "Privacy_Accessibility"
      }
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        NSWorkspace.shared.open(url)
      }
      Task { @MainActor in
        PermissionGuidePanel.shared.show(kind: kind)
      }
      result(nil)
    case "relaunch":
      Self.relaunchApp()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  static func relaunchApp() {
    // Screen Recording applies from the next launch.
    let bundle = Bundle.main.bundlePath
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    task.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; open \"$0\"", bundle]
    task.environment = RemoteHelper.environment
    try? task.run()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
  }

  /// Full Disk Access check via TCC database read-only probe. Opening these
  /// files never triggers a TCC prompt: it succeeds only when Full Disk Access
  /// is granted and fails with EPERM/EACCES otherwise.
  static var fullDiskAllowed: Bool {
    let candidates = [
      (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db"),
      "/Library/Application Support/com.apple.TCC/TCC.db",
    ]
    for path in candidates {
      let fd = Darwin.open(path, O_RDONLY)
      if fd >= 0 {
        Darwin.close(fd)
        return true
      }
      if errno == EPERM || errno == EACCES {
        return false
      }
    }
    return false
  }

  /// Screen Recording switched on after this launch. The preflight check
  /// keeps answering no until the app restarts, but other apps' window
  /// titles become readable at once (without permission they are hidden).
  static var screenGrantedSinceLaunch: Bool {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return false }
    let me = ProcessInfo.processInfo.processIdentifier
    // System UI shows its titles regardless.
    let system: Set<String> = ["Dock", "Window Server", "SystemUIServer", "Control Center", "控制中心", "Notification Center", "通知中心"]
    for window in windows {
      guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != me,
        let owner = window[kCGWindowOwnerName as String] as? String, !system.contains(owner),
        let name = window[kCGWindowName as String] as? String, !name.isEmpty
      else { continue }
      return true
    }
    return false
  }

  private func setStreamCursorActive(token: String) {
    if activeCursorToken != token {
      clearStreamCursor()
      activeCursorToken = token
      if let chrome = NativeVideoRegistry.shared.chrome(for: token) {
        activeCursorChrome = chrome
        chrome.addCursorListener(self) { [weak self] in
          DispatchQueue.main.async { self?.applyStreamCursor() }
        }
      }
    }
    applyStreamCursor()
  }

  private func applyStreamCursor() {
    if let chrome = activeCursorChrome, chrome.localCursorEnabled, let cursor = chrome.activeCursor {
      if let view = ownerView { streamCursorTracker.attach(to: view) }
      streamCursorTracker.activeCursor = cursor
      cursor.set()
    } else if streamCursorTracker.activeCursor != nil {
      streamCursorTracker.detach()
      NSCursor.arrow.set()
    }
  }

  private func clearStreamCursor() {
    activeCursorChrome?.removeCursorListener(self)
    activeCursorChrome = nil
    activeCursorToken = nil
    if streamCursorTracker.activeCursor != nil {
      streamCursorTracker.detach()
      NSCursor.arrow.set()
    }
  }

  /// Called when this engine's window is closing. If a unified detached stream
  /// was still attached (user clicked the native close button), notify the
  /// owning viewer session immediately even if the child engine tears down.
  func handleWindowWillClose() {
    clearStreamCursor()
    if let token = attachedStreamToken {
      attachedStreamToken = nil
      NativeVideoRegistry.shared.notifyUserClosed(for: token)
    }
  }

  /// The window showing these sessions closed.
  func stopViewers() {
    for session in Array(viewers.values) { session.stop() }
  }

  var hasActiveSessions: Bool {
    if !viewers.isEmpty { return true }
    if #available(macOS 12.3, *) {
      return hosts.values.contains { ($0 as? RemoteHostSession)?.isInUse == true }
    }
    return false
  }

  var hasSessionsToClose: Bool { !viewers.isEmpty || !hosts.isEmpty }

  func stopSessions() {
    stopViewers()
    if #available(macOS 12.3, *) {
      for case let session as RemoteHostSession in Array(hosts.values) { session.stop() }
    }
    if Self.isQuitting && headlessDisplayObserver != nil {
      VirtualDisplay.shared.removeAll()
    }
  }

  /// The engine is going away (a session window closed): end its sessions.
  func shutdown() {
    clearStreamCursor()
    if let token = attachedStreamToken {
      attachedStreamToken = nil
      NativeVideoRegistry.shared.detachWindow(for: token)
    }
    stopSessions()
    if let observer = headlessDisplayObserver {
      NotificationCenter.default.removeObserver(observer)
      headlessDisplayObserver = nil
      VirtualDisplay.shared.removeAll()
    }
    channel.setMethodCallHandler(nil)
  }
}
