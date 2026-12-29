// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import ScreenCaptureKit

/// The process and reader survive a desktop session. All permissions,
/// captures, display state and input handlers belong to one generation.
@available(macOS 12.3, *)
private final class HostAgent {
  let process = Process()
  weak var current: RemoteHostSession?
}

/// Main thread only, except the readers.
@available(macOS 12.3, *)
final class RemoteHostSession {
  enum Failure: Error { case helperMissing, start }

  private let agent: HostAgent
  private var process: Process { agent.process }
  var replace: ((RemoteHostSession) -> Void)?
  private var recycling = false
  private var agentDrained = false
  private var terminating = false
  private var watchdog: Timer?
  private var lastProgress = ProcessInfo.processInfo.systemUptime
  private var overLimit = 0
  let writer: RemoteFrameWriter
  var captureAttempted = false
  var streamer: ScreenStreamer?
  let multiScreen = MultiScreenCapture()
  let windowCapture = WindowCaptureManager()
  var injector: InputInjector?
  var observeInput = false
  var receivedInput = 0
  var dispatchedInput = 0
  var microphone: RemoteAudioPlayer?
  var microphoneEpoch: UInt32?
  var microphoneSetup: Task<Void, Never>?
  var microphoneInputRouted = false
  var microphoneAllowed = false
  var clipboardAllowed = false
  var closed = false
  var ended = false
  var awaitingAnswer = false
  var accepted = false
  // Per-approval only. No stream, pixels or microphone exist at this point.
  var initialContent: SCShareableContent?
  var contentQuery: Task<Void, Never>?
  let awdlSession = UUID()
  let onEvent: ([String: Any]) -> Void

  var isInUse: Bool { !closed && (awaitingAnswer || accepted || streamer != nil) }

  /// [onEvent] runs on the main thread; the last event is `ended`.
  /// This device's defaults (设置 › 安全) for each session.
  let requestID = UUID().uuidString
  var privacyDefault: Bool
  var lockDefault: Bool
  var controls: HostSessionControls?
  var selectedDisplay: CGDirectDisplayID?
  let secondDisplay: SecondDisplaySettings?
  let extensionDisplay = VirtualDisplay()
  var creatingExtension = false
  var captureStarted = false
  var captureOnConnect = false
  var lockCapture: LockCaptureWatch?
  var displayResume: LockedDisplayResume?
  var pairedLAN = false
  var lockTimer: Timer?
  var unlockAvailable = false
  var prepareEvent: [String: Any]?
  var stoppingForCodec = false
  var codecChange: (id: String, codec: String, backend: String)?
  var displayOperation = false
  var formatOperation = false
  var streamPixels = false
  var streamKeyBudget = 0
  var displayChangeTask: Task<Void, Never>?
  private var cleaningDisplays = false
  private var cleanup: HostCleanup?
  var managedDisplays = false
  var displayObserver: NSObjectProtocol?

  /// The viewer's cursor choice; kept for a capture that starts later.
  var remoteCursor = true
  var cursorOverlayActive = false
  var cursorTimer: Timer?

  /// What the capture runs at: limit box, frame rate and bitrate (the
  /// viewer changes them from the control centre).
  var format = (limitWidth: 1280, limitHeight: 720, fps: 30)
  var bitrate = 2_000_000
  var videoPaused = false
  var captureAudio = false
  var systemAudio: SystemAudioRecovery?
  var captureMode = "view"
  lazy var unlock = RemoteUnlock(
    active: { [weak self] in
      guard let self else { return false }
      return !self.closed && !self.ended && self.unlockAvailable
    },
    release: { [weak self] in self?.injector?.releaseAll() },
    reply: { [weak self] in self?.writer.sendJSON($0) }
  )

  /// Codec of the current capture attempt ("h265" or "h264").
  var codec = "h264"
  /// Encoder picked by hand for it; empty is automatic.
  var encoderBackend = ""
  var originalPrimary: CGDirectDisplayID?
  var modeDisplay: CGDirectDisplayID = 0

  init(
    server: String, token: String, deviceID: String, name: String, privacy: Bool = false, lockOnEnd: Bool = false,
    secondDisplay: SecondDisplaySettings? = nil, onEvent: @escaping ([String: Any]) -> Void
  ) throws {
    agent = HostAgent()
    self.secondDisplay = secondDisplay
    privacyDefault = privacy
    lockDefault = lockOnEnd
    guard let helper = RemoteHelper.url else { throw Failure.helperMissing }
    let inputPipe = Pipe()
    let outputPipe = Pipe()
    _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    writer = RemoteFrameWriter(inputPipe.fileHandleForWriting)
    self.onEvent = onEvent
    process.executableURL = helper
    process.arguments = [
      "agent", "-server", server, "-account", "-prepare-video", "-multiscreen", "-window-remote",
      "-h264-hardware=\(RemoteCodecs.canEncodeH264)", "-codecs", RemoteCodecs.argument(hevc: RemoteCodecs.canEncodeHEVC) + Self.captureColorCodecs,
    ]
    if secondDisplay == nil { process.arguments?.append("-resident") }
    agent.current = self
    let owner = agent
    process.environment = RemoteHelper.environment
    process.standardInput = inputPipe
    process.standardOutput = outputPipe
    process.standardError = MainThreadWatchdog.stderr("host")
    process.terminationHandler = { [weak owner] child in
      MainThreadWatchdog.exit(child)
      NSLog("OpenRemote agent pid=%d reason=%ld status=%d", child.processIdentifier,
            child.terminationReason.rawValue, child.terminationStatus)
      DispatchQueue.main.async { owner?.current?.stop() }
    }
    do { try process.run() } catch { throw Failure.start }
    // Credentials go only through the private pipe.
    var registration: [String: Any] = [
      "token": token,
      "takeoverApproval": secondDisplay == nil,
      "device": ["id": deviceID, "name": name, "platform": "macos", "accepts": true],
    ]
    if let secondDisplay {
      registration["displayTarget"] = secondDisplay.target
      registration["displayProfile"] = secondDisplay.profile
    }
    writer.sendJSON(registration)
    if secondDisplay == nil { startWatchdog() }
    let output = outputPipe.fileHandleForReading
    let microphoneSlots = DispatchSemaphore(value: 7)
    DispatchQueue.global(qos: .userInitiated).async { [weak owner] in
      var pending = Data()
      while true {
        // The read loop outlives every session. Drain Foundation's temporary
        // pipe buffers and JSON objects even when the helper never exits.
        let receivedChunk = autoreleasepool { () -> Bool in
          let chunk = output.availableData
          if chunk.isEmpty { return false }
          let previousCount = pending.count
          pending.append(chunk)
          var searchFrom = pending.index(pending.startIndex, offsetBy: previousCount)
          while let newline = pending[searchFrom...].firstIndex(of: 10) {
            let line = Data(pending[pending.startIndex..<newline])
            pending.removeSubrange(pending.startIndex...newline)
            searchFrom = pending.startIndex
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if event["kind"] as? String == "microphone-packet" {
              guard microphoneSlots.wait(timeout: .now()) == .success else { continue }
              let received = DispatchTime.now().uptimeNanoseconds
              DispatchQueue.main.async {
                defer { microphoneSlots.signal() }
                if DispatchTime.now().uptimeNanoseconds - received < 120_000_000 { owner?.current?.receive(event) }
              }
              continue
            }
            // Input is replayed in order straight from here.
            DispatchQueue.main.async { owner?.current?.receive(event) }
          }
          return true
        }
        if !receivedChunk { break }
        if pending.count > RemoteClipboard.frameLimit { break }
      }
      try? output.close()
      DispatchQueue.main.async { owner?.current?.stop() }
    }
  }

  private init(after old: RemoteHostSession) {
    agent = old.agent
    writer = old.writer.successor()
    privacyDefault = old.privacyDefault
    lockDefault = old.lockDefault
    secondDisplay = nil
    onEvent = old.onEvent
    replace = old.replace
    agent.current = self
    startWatchdog()
  }

  private func startWatchdog() {
    watchdog = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] timer in
      guard let self, !self.ended else { timer.invalidate(); return }
      let pid = self.process.processIdentifier
      var info = proc_taskinfo()
      let size = Int32(MemoryLayout<proc_taskinfo>.size)
      let measured = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size
      let descriptors = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0) / Int32(MemoryLayout<proc_fdinfo>.size)
      let high = measured && (info.pti_resident_size > 1024 * 1024 * 1024 || info.pti_threadnum > 256 || descriptors > 2048)
      self.overLimit = high ? self.overLimit + 1 : 0
      if self.overLimit >= 3 || ProcessInfo.processInfo.systemUptime - self.lastProgress > 90 {
        NSLog("OpenRemote agent watchdog pid=%d samples=%d", pid, self.overLimit)
        self.stop()
      }
    }
  }

  static var screenAllowed: Bool { CGPreflightScreenCaptureAccess() }
  static var inputAllowed: Bool { AXIsProcessTrusted() }

  private static var captureColorCodecs: String {
    RemoteCodecs.canEncodeHDR ? ",h265-hdr" : ""
  }

  private func receive(_ event: [String: Any]) {
    guard !ended, let kind = event["kind"] as? String else { return }
    if closed && !(recycling && kind == "session-ended") { return }
    lastProgress = ProcessInfo.processInfo.systemUptime
    switch kind {
    case "heartbeat": break
    case "offline": emit(["kind": "offline"])
    case "session-ended":
      agentDrained = true
      recycling = replace != nil && secondDisplay == nil
      finish(error: nil)
    case "ready":
      emit(["kind": "online"])
    case "request":
      awaitingAnswer = true
      var notice: [String: Any] = [
        "kind": "request", "requestId": requestID,
        "mode": event["mode"] as? String ?? "view",
        "account": event["account"] as? Bool == true,
        "assist": event["assist"] as? Bool == true,
        "verified": event["verified"] as? Bool == true,
        "takeoverId": event["takeoverId"] as? String ?? "",
      ]
      pairedLAN = event["lan"] as? Bool == true
      if let requesterUser = event["requesterUser"] as? String, !requesterUser.isEmpty {
        notice["requesterUser"] = requesterUser
      }
      if let requester = event["requester"] as? [String: Any] {
        notice["name"] = requester["name"]
        notice["platform"] = requester["platform"]
      }
      emit(notice)
    case "prepare-video":
      prepareCapture(event)
    case "connected":
      activateCapture(event)
    case "awdl-risk", "second-display-view-only", "recovering", "recovered":
      emit(event)
    case "microphone-start":
      guard microphoneAllowed, let epoch = (event["epoch"] as? NSNumber)?.uint32Value else { return }
      startMicrophone(epoch: epoch, installDriver: event["installDriver"] as? Bool == true)
    case "microphone-stop":
      if let epoch = (event["epoch"] as? NSNumber)?.uint32Value, epoch == microphoneEpoch { stopMicrophone() }
    case "microphone-packet":
      if let microphone, let epoch = (event["epoch"] as? NSNumber)?.uint32Value, epoch == microphoneEpoch,
        let packet = event["packet"] as? String, packet.count <= 1700, let opus = Data(base64Encoded: packet), !opus.isEmpty
      {
        // Audio arriving means capture is authorized and running on the controller.
        if !microphoneInputRouted {
          microphoneInputRouted = true
          RemoteMicrophoneInputRoute.shared.acquire(for: ObjectIdentifier(self))
        }
        microphone.decode(opus)
      }
    case "keyframe":
      let budget = (event["keyframeBytes"] as? NSNumber)?.intValue ?? 0
      streamer?.requestKeyframe(recoveryBytes: budget)
    case "video-pause", "video-resume":
      videoPaused = kind == "video-pause"
      streamer?.setVideoPaused(videoPaused)
    case "bitrate", "quality-set":
      let id = kind == "quality-set" ? event["id"] as? String : nil
      guard let bitrate = (event["bitrate"] as? NSNumber)?.intValue,
        (300_000...ScreenStreamer.maximumBitrate).contains(bitrate)
      else {
        if let id {
          writer.sendJSON(["kind": "quality-applied", "id": id, "error": "Video bitrate is unavailable"])
        }
        return
      }
      guard let capture = streamer else {
        if let id {
          writer.sendJSON(["kind": "quality-applied", "id": id, "error": "Capture changed", "transient": true])
        }
        return
      }
      capture.setBitrate(bitrate) { [weak self, weak capture] applied in
        guard let self, !self.closed else { return }
        let sameCapture = capture != nil && self.streamer === capture
        let current = applied && sameCapture
        if current { self.bitrate = bitrate }
        if let id {
          let result: [String: Any] = current
            ? ["bitrate": bitrate]
            : sameCapture
              ? ["error": "The encoder rejected this bitrate"]
              : ["error": "Capture changed", "transient": true]
          self.writer.sendJSON(result.merging(["kind": "quality-applied", "id": id]) { $1 })
        }
      }
    case "video-format-set":
      changeFormat(event)
    case "video-codec-prepare":
      if let id = event["id"] as? String, let codec = event["codec"] as? String {
        prepareCodec(id: id, codec: codec, backend: event["backend"] as? String ?? "", bitrate: (event["bitrate"] as? NSNumber)?.intValue)
      }
    case "video-codec-active":
      codecChange = nil
    case "display-mode-set":
      changeMode(event)
    case "display-set", "display-add", "display-remove", "display-config", "display-primary":
      changeDisplay(kind, event)
    case "display-refresh":
      announceDisplays()
    case "session-set":
      if let settings = event["session"] as? [String: Any] { controls?.apply(settings, id: event["id"] as? String) }
    case "cursor-stream-start":
      startCursorStream()
    case "cursor-stream-stop":
      stopCursorStream()
    case "observe-input":
      observeInput = true
      writer.sendJSON(["kind": "native-input-diagnostics", "nativeInput": [
        "received": receivedInput, "toInjector": dispatchedInput, "injectorReady": injector != nil,
      ]])
    case "multiscreen-start", "multiscreen-rate", "multiscreen-format", "multiscreen-stop", "multiscreen-keyframe":
      let slot = (event["slot"] as? NSNumber)?.uint8Value ?? 0
      let epoch = (event["epoch"] as? NSNumber)?.uint32Value ?? 0
      let rate = (event["bitrate"] as? NSNumber)?.intValue ?? 0
      switch kind {
      case "multiscreen-start":
        guard let display = resolveDisplayID(event["display"] as? String) else {
          if epoch != 0 {
            writer.sendJSON(["kind": "multiscreen-worker", "epoch": epoch, "slot": slot, "error": "Display is unavailable"])
          }
          break
        }
        let limitWidth = (event["limitWidth"] as? NSNumber)?.intValue ?? format.limitWidth
        let limitHeight = (event["limitHeight"] as? NSNumber)?.intValue ?? format.limitHeight
        let fps = (event["fps"] as? NSNumber)?.intValue ?? format.fps
        let codec = (event["codec"] as? String) ?? "h264"
        multiScreen.start(slot: slot, epoch: epoch, display: display, limitWidth: limitWidth, limitHeight: limitHeight,
                          fps: fps, codec: codec, bitrate: rate, cursor: remoteCursor, writer: writer,
                          exclusions: { [weak self] in self?.controls?.curtain.windowNumbers ?? [] })
      case "multiscreen-format":
        let limitWidth = (event["limitWidth"] as? NSNumber)?.intValue ?? 0
        let limitHeight = (event["limitHeight"] as? NSNumber)?.intValue ?? 0
        let fps = (event["fps"] as? NSNumber)?.intValue ?? 0
        let codec = event["codec"] as? String
        multiScreen.updateFormat(slot: slot, epoch: epoch, limitWidth: limitWidth, limitHeight: limitHeight,
                                 fps: fps, codec: codec, writer: writer)
      case "multiscreen-rate": multiScreen.rate(slot: slot, epoch: epoch, bitrate: rate, writer: writer)
      case "multiscreen-stop": multiScreen.stop(epoch: epoch)
      default: multiScreen.keyframe(slot)
      }
    case "window-list-request":
      let id = event["id"] as? String ?? ""
      let knownIcons = Set((event["knownIcons"] as? [String]) ?? [])
      Task { @MainActor [weak self] in
        guard let self, !self.closed else { return }
        self.windowCapture.listWindows(id: id, knownIcons: knownIcons, writer: self.writer)
      }
    case "window-start", "window-format", "window-stop", "window-rate", "window-keyframe", "window-resize", "window-focus":
      let slot = (event["slot"] as? NSNumber)?.uint8Value ?? 0
      let epoch = (event["epoch"] as? NSNumber)?.uint32Value ?? 0
      let windowID = CGWindowID((event["windowId"] as? NSNumber)?.uint64Value ?? 0)
      switch kind {
      case "window-start":
        let limitWidth = (event["limitWidth"] as? NSNumber)?.intValue ?? format.limitWidth
        let limitHeight = (event["limitHeight"] as? NSNumber)?.intValue ?? format.limitHeight
        let fps = (event["fps"] as? NSNumber)?.intValue ?? format.fps
        let rate = (event["bitrate"] as? NSNumber)?.intValue ?? 3_000_000
        let codec = (event["codec"] as? String) ?? "h264"
        Task { @MainActor [weak self] in
          guard let self, !self.closed else { return }
          self.windowCapture.start(slot: slot, epoch: epoch, windowID: windowID,
                                   limitWidth: limitWidth, limitHeight: limitHeight,
                                   fps: fps, bitrate: rate, codec: codec, writer: self.writer)
        }
      case "window-format":
        let limitWidth = (event["limitWidth"] as? NSNumber)?.intValue ?? 0
        let limitHeight = (event["limitHeight"] as? NSNumber)?.intValue ?? 0
        let fps = (event["fps"] as? NSNumber)?.intValue ?? 0
        let codec = event["codec"] as? String
        Task { @MainActor [weak self] in
          self?.windowCapture.updateFormat(slot: slot, epoch: epoch,
                                           limitWidth: limitWidth, limitHeight: limitHeight,
                                           fps: fps, codec: codec)
        }
      case "window-stop":
        Task { @MainActor [weak self] in self?.windowCapture.stop(slot: slot, epoch: epoch) }
      case "window-rate":
        windowCapture.rate(slot: slot, epoch: epoch, bitrate: (event["bitrate"] as? NSNumber)?.intValue ?? 2_000_000)
      case "window-keyframe":
        windowCapture.keyframe(slot: slot)
      case "window-resize":
        guard captureMode == "control" else { break }
        let width = (event["width"] as? NSNumber)?.intValue ?? 0
        let height = (event["height"] as? NSNumber)?.intValue ?? 0
        Task { @MainActor [weak self] in self?.windowCapture.resize(slot: slot, epoch: epoch, width: width, height: height) }
      case "window-focus":
        guard captureMode == "control" else { break }
        Task { @MainActor [weak self] in self?.windowCapture.focus(slot: slot, epoch: epoch) }
      default: break
      }
    case "input":
      guard let input = event["input"] as? [String: Any] else { break }
      if secondDisplay != nil, input["kind"] as? String != "release", !extensionIsUsable {
        return finish(error: "second-display-lost")
      }
      if input["kind"] as? String == "cursor" {
        remoteCursor = input["down"] as? Bool == true
        streamer?.setShowsCursor(remoteCursor && !cursorOverlayActive)
        multiScreen.cursor(remoteCursor)
      } else if input["kind"] as? String == "lock-now", captureMode == "control" {
        injector?.releaseAll()
        ScreenLock.lockNow()
      } else {
        let inKind = input["kind"] as? String ?? ""
        let atPointer = input["atPointer"] as? Bool == true
        if displayResume != nil {
          // A wake gesture must not type or click into an unseen desktop.
          if inKind == "move" || inKind == "move-relative" || inKind == "wheel"
            || ((inKind == "key" || inKind == "click") && input["down"] as? Bool == true) {
            resumeLockedDisplay(fromInput: true)
          }
          if inKind != "move" || input["targetWindow"] != nil || input["targetDisplay"] != nil { break }
        }
        if secondDisplay != nil && (inKind == "move-relative" || atPointer) {
          break
        }
        if inKind == "move-relative" && captureMode != "control" {
          break
        }
        if observeInput,
          ["move", "move-relative", "click", "wheel", "key", "text"].contains(inKind) {
          receivedInput += 1
          if injector != nil { dispatchedInput += 1 }
        }
        if let rawWindow = (input["targetWindow"] as? NSNumber)?.uint64Value, rawWindow != 0 {
          let wid = CGWindowID(rawWindow)
          let info = RemoteWindowCatalog.windowBounds(wid)
          guard info.exists else { break }
          let pid = info.pid > 0 ? info.pid : windowCapture.pid(for: wid)
          let targetRect = windowCapture.activeCanvasRect(for: wid) ?? info.frame
          if inKind == "click", input["down"] as? Bool == true {
            let screenPt: CGPoint? = atPointer ? nil : {
              let nx = min(max((input["x"] as? NSNumber)?.doubleValue ?? 0, 0), 1)
              let ny = min(max((input["y"] as? NSNumber)?.doubleValue ?? 0, 0), 1)
              return CGPoint(x: targetRect.minX + nx * max(targetRect.width - 1, 0),
                             y: targetRect.minY + ny * max(targetRect.height - 1, 0))
            }()
            _ = RemoteWindowCatalog.raiseWindow(windowID: wid, pid: pid, atScreenPoint: screenPt)
            Task { @MainActor [weak self] in self?.windowCapture.notifyWindowInteraction(windowID: wid) }
          } else if inKind == "key" || inKind == "text" {
            _ = RemoteWindowCatalog.raiseWindow(windowID: wid, pid: pid, atScreenPoint: nil, forKeyboard: true)
          }
          injector?.handle(input, inWindowRect: targetRect)
        } else if let raw = input["targetDisplay"] as? String {
          guard let display = resolveDisplayID(raw), VirtualDisplay.isUsable(display) else { break }
          injector?.handle(input, on: display)
        } else {
          injector?.handle(input)
        }
      }
    case "unlock-request":
      if let request = event["unlock"] as? [String: Any] { unlock.handle(request) }
    case "launch-app":
      guard captureMode == "control", let id = event["id"] as? String,
            let appID = event["appId"] as? String else { return }
      InstalledApps.launch(appID, authorized: { [weak self] in
        guard let self else { return false }
        return !self.closed && !self.ended && self.captureMode == "control"
      }) { [weak self] status, error in
        guard let self, !self.closed else { return }
        self.writer.sendJSON([
          "kind": "launch-result", "id": id, "appId": appID,
          "ok": error.isEmpty, "status": status, "error": error,
        ])
      }
    case "clipboard":
      if clipboardAllowed, let clip = event["clip"] as? [String: Any] { clipboard(clip) }
    case "clipboard-v2":
      if clipboardAllowed, let clip = event["richClip"] as? [String: Any],
        let reply = RemoteClipboard.reply(to: clip),
        let bytes = try? JSONSerialization.data(withJSONObject: reply, options: .withoutEscapingSlashes)
      { writer.send(RemoteFrame.clipboardRich, bytes) }
    case "route-release":
      injector?.releaseAll()
      if let id = event["id"] as? String { writer.sendJSON(["kind": "route-released", "id": id]) }
    case "error":
      emit(["kind": "error", "error": event["error"] as? String ?? ""])
    default:
      break
    }
  }

  /// The user's answer to the pending request: "control", "view" or "deny".
  /// Control without the Accessibility permission becomes view only.
  func answer(_ mode: String, videoEncoder: String = "") -> String {
    guard !closed, awaitingAnswer else { return "deny" }
    awaitingAnswer = false
    var granted = secondDisplay != nil ? (mode == "second-display" ? mode : "deny") : mode
    if granted != "deny" && !Self.screenAllowed {
      granted = "deny"
      emit(["kind": "error", "error": "permission-screen"])
    } else if granted == "control" && !Self.inputAllowed {
      granted = "view"
      emit(["kind": "error", "error": "permission-input"])
    } else if granted == "second-display" && !Self.inputAllowed {
      granted = "deny"
      emit(["kind": "error", "error": "permission-input"])
    }
    clipboardAllowed = granted == "control"
    microphoneAllowed = granted == "control"
    accepted = granted != "deny"
    writer.sendJSON([
      "mode": granted, "audio": granted != "deny" && secondDisplay == nil, "clipboard": clipboardAllowed, "clipboardV2": clipboardAllowed,
      "microphone": microphoneAllowed, "fileDirectory": "",
      "encoders": RemoteCodecs.encoders, "videoEncoder": videoEncoder,
    ])
    if accepted && secondDisplay == nil {
      // Overlap ScreenCaptureKit enumeration with offer/answer. Only reuse a
      // ready result for the existing headless slot on this first attempt.
      let display = VirtualDisplay.shared.displayID
      if display != 0, VirtualDisplay.needed {
        contentQuery = Task { @MainActor [weak self] in
          let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
          guard !Task.isCancelled, let self, !self.closed, !self.captureStarted,
                display == VirtualDisplay.shared.displayID else { return }
          self.initialContent = content
        }
      }
      // Preparing the desktop capture may have to wait for the console to wake.
      var activity: IOPMAssertionID = 0
      IOPMAssertionDeclareUserActivity("OpenRemote session" as CFString, kIOPMUserActiveLocal, &activity)
    }
    return granted
  }

  func setSecondDisplayViewOnly(_ enabled: Bool) -> Bool {
    guard !closed, accepted, secondDisplay != nil else { return false }
    writer.sendJSON(["kind": "second-display-view-only", "viewOnly": enabled])
    return true
  }

  func emit(_ event: [String: Any]) { onEvent(event) }

  /// Stop injection and capture immediately, even if signaling stalls.
  func endSession() {
    guard accepted, !closed, secondDisplay == nil else { return }
    recycling = true
    writer.sendJSON(["kind": "end-session"])
    finish(error: nil)
  }

  func stop() {
    guard !ended else { return }
    recycling = false
    finish(error: nil)
  }

  func finish(error: String?) {
    guard !ended else { return }
    if !closed {
      if let error, accepted && secondDisplay == nil && !agentDrained {
        recycling = true
        writer.sendJSON(["kind": "end-session", "error": error])
      }
      closed = true
      systemAudio?.stop()
      systemAudio = nil
      if secondDisplay == nil {
        MacAWDL.shared.end(awdlSession)
      }
      multiScreen.stop()
      Task { @MainActor [windowCapture] in windowCapture.stop() }
      cursorTimer?.invalidate()
      cursorTimer = nil
      stopMicrophone()
      if let error { emit(["kind": "error", "error": error]) }
      injector?.releaseAll()
      injector = nil
      controls?.finish()
      controls = nil
      if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
      displayObserver = nil
      stopLockWatch()
      contentQuery?.cancel()
      contentQuery = nil
      initialContent = nil
      let capture = streamer
      streamer = nil
      // Wake an in-flight display settling delay. Its task still drains
      // the old stream and checks closed before restarting capture.
      displayChangeTask?.cancel()
      cleaningDisplays = true
      Task { @MainActor [self] in
        let pending = HostCleanup()
        cleanup = pending
        let lanes = multiScreen
        let winLanes = windowCapture
        let swap = displayChangeTask
        pending.start(drain: {
          await lanes.drain()
          await winLanes.drain()
          await swap?.value
          await capture?.stop()
        }, restore: { [weak self] timedOut in
          guard let self else { return }
          if timedOut { self.recycling = false; NSLog("OpenRemote agent cleanup deadline, restoring displays") }
          Task { @MainActor in await self.restoreAfterHostExit() }
        })
      }
    }
    if !recycling && !terminating {
      terminating = true
      watchdog?.invalidate()
      writer.close()
      let child = process
      if child.isRunning {
        child.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
          if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
      }
    }
    guard !cleaningDisplays, !recycling || agentDrained else { return }
    if recycling, let replace, process.isRunning, !RemoteChannel.isQuitting {
      ended = true
      watchdog?.invalidate()
      let next = RemoteHostSession(after: self)
      replace(next)
      emit(["kind": "session-ended"])
      next.writer.sendJSON(["kind": "host-clean"])
      return
    }
    guard !process.isRunning else { return }
    ended = true
    emit(["kind": "ended"])
  }

  @MainActor
  private func restoreAfterHostExit() async {
    cleanup = nil
    if secondDisplay != nil {
      extensionDisplay.removeAll()
    } else if captureStarted {
      let manager = VirtualDisplay.shared
      if RemoteChannel.isQuitting {
        manager.deferRecovery()
      } else if !(await manager.restoreSession()) {
        recycling = false
        NSLog("OpenRemote display recovery pending")
      }
    }
    originalPrimary = nil
    if recycling && captureStarted && secondDisplay == nil {
      // Screen and encoder teardown can leave hundreds of MiB of freed
      // large allocations resident. Return cached pages between captures,
      // Reclaim only during idle time. This is allocator housekeeping,
      // independent of the session's capture and input cleanup barrier.
      let owner = agent
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak owner] in
        guard let current = owner?.current, !current.closed, !current.awaitingAnswer, !current.accepted else { return }
        DispatchQueue.global(qos: .utility).async { _ = malloc_zone_pressure_relief(nil, 0) }
      }
    }
    cleaningDisplays = false
    finish(error: nil)
  }
}
