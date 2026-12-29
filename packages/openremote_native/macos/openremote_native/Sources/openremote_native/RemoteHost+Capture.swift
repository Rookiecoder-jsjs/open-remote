// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import Foundation

@available(macOS 12.3, *)
extension RemoteHostSession {
  func prepareCapture(_ event: [String: Any]) {
    prepareEvent = event
    guard !stoppingForCodec else { return }
    if let old = streamer {
      streamer = nil
      stoppingForCodec = true
      Task { @MainActor [weak self] in
        await old.stop()
        guard let self, !self.closed else { return }
        self.stoppingForCodec = false
        self.startPreparedCapture()
      }
    } else {
      startPreparedCapture()
    }
  }

  func startPreparedCapture() {
    guard let event = prepareEvent, let id = event["id"] as? String,
          let codec = event["codec"] as? String else { return }
    if let secondDisplay, selectedDisplay == nil {
      if !creatingExtension { createExtension(secondDisplay) }
      return
    }
    guard codec == "h265" || codec == "h264" else {
      writer.sendJSON(["kind": "video-prepare-failed", "id": id, "codec": codec, "error": "Unsupported encoder"])
      return
    }
    captureMode = event["mode"] as? String ?? "view"
    unlockAvailable = captureMode == "control" && event["account"] as? Bool == true
    if !captureStarted && secondDisplay == nil && VirtualDisplay.shared.restoring {
      // WindowServer may still be enumerating the recovered slots.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        guard let self, !self.closed, self.prepareEvent?["id"] as? String == id else { return }
        self.startPreparedCapture()
      }
      return
    }
    if !captureStarted {
      captureStarted = true
      if secondDisplay == nil {
        guard VirtualDisplay.shared.beginSession() else {
          captureStarted = false
          writer.sendJSON(["kind": "video-prepare-failed", "id": id, "codec": codec,
                           "error": "Display recovery pending or snapshot unavailable"])
          return
        }
        VirtualDisplay.shared.alignCaptureRate((event["fps"] as? NSNumber)?.intValue ?? 30)
      }
      // Powering on the display can leave the screen saver or login window up.
      if unlockAvailable, unlock.consoleIsLocked == true {
        RemoteUnlock.wakeLoginWindow()
      }
    }
    format = (
      (event["width"] as? NSNumber)?.intValue ?? 1920, (event["height"] as? NSNumber)?.intValue ?? 1080,
      (event["fps"] as? NSNumber)?.intValue ?? 30
    )
    if let secondDisplay, secondDisplay.height > secondDisplay.width {
      (format.limitWidth, format.limitHeight) = (format.limitHeight, format.limitWidth)
    }
    bitrate = (event["bitrate"] as? NSNumber)?.intValue ?? 2_000_000
    captureAudio = event["audio"] as? Bool == true
    self.codec = codec
    encoderBackend = event["backend"] as? String ?? ""
    captureOnConnect = false
    contentQuery?.cancel()
    contentQuery = nil
    defer { initialContent = nil }
    if prepareAtLockScreen(id: id, codec: codec) { return }
    capture { [weak self] capture in
      guard let self else { return }
      self.selectedDisplay = capture.display
      self.writer.sendJSON(["kind": "video-prepared", "id": id, "codec": codec])
    } failed: { [weak self] error in
      guard let self, self.prepareEvent?["id"] as? String == id else { return }
      if !self.prepareAtLockScreen(id: id, codec: codec) {
        self.writer.sendJSON(["kind": "video-prepare-failed", "id": id, "codec": codec, "error": error])
      }
    }
  }

  func createExtension(_ settings: SecondDisplaySettings) {
    creatingExtension = true
    guard VirtualDisplay.online.contains(where: VirtualDisplay.isUsable) else {
      return finish(error: "second-display-create-failed")
    }
    let id = extensionDisplay.add(
      width: settings.width, height: settings.height, label: "Open Remote Wireless Display", fixedMode: true)
    guard id != 0 else { return finish(error: "second-display-create-failed") }
    Task { @MainActor [weak self] in
      for _ in 0..<20 {
        guard let self, !self.closed else { return }
        if CGDisplayIsActive(id) != 0, self.extensionDisplay.selectConfiguredMode(id),
          SecondDisplaySettings.placeOnRight(id)
        {
          self.selectedDisplay = id
          self.creatingExtension = false
          self.startPreparedCapture()
          return
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      self?.finish(error: "second-display-create-failed")
    }
  }

  var extensionIsUsable: Bool {
    guard let selectedDisplay, extensionDisplay.contains(selectedDisplay) else { return false }
    return VirtualDisplay.isUsable(selectedDisplay) && selectedDisplay != CGMainDisplayID() &&
      CGDisplayMirrorsDisplay(selectedDisplay) == kCGNullDirectDisplay
  }

  func prepareAtLockScreen(id: String, codec: String) -> Bool {
    guard unlockAvailable, unlock.consoleIsLocked == true else { return false }
    // H.265 uses the regular first-IDR check. The helper services unlock-v1
    // during that check. Keep the legacy H.264 path usable without a picture.
    guard codec == "h264" else { return false }
    captureOnConnect = true
    writer.sendJSON(["kind": "video-prepared", "id": id, "codec": codec])
    return true
  }

  func activateCapture(_ event: [String: Any]) {
    prepareEvent = nil
    if let bitrate = (event["bitrate"] as? NSNumber)?.intValue, bitrate != self.bitrate {
      self.bitrate = bitrate
      streamer?.setBitrate(bitrate)
    }
    if let capture = streamer {
      activateStream(capture)
      return
    }
    let error = "The prepared desktop capture is unavailable"
    if captureOnConnect {
      captureOnConnect = false
      startLockWatch()
      startSessionStream()
    } else if !recoverLockCapture(error) {
      finish(error: error)
    }
  }

  func startSessionStream() {
    capture { [weak self] capture in
      self?.activateStream(capture)
    } failed: { [weak self] error in
      guard let self else { return }
      if !self.recoverLockCapture(error) { self.finish(error: error) }
    }
  }

  func activateStream(_ capture: ScreenStreamer) {
    displayResume = nil
    selectedDisplay = capture.display
    if captureMode == "control" || captureMode == "second-display" {
      injector?.releaseAll()
      injector = InputInjector(display: capture.display)
    }
    if controls == nil { emit(["kind": "connected", "mode": captureMode]) }
    if secondDisplay == nil && controls == nil {
      MacAWDL.shared.start(awdlSession) { [weak self] risk in
        self?.emit(["kind": "local-awdl-risk", "awdlRisk": risk])
        self?.writer.sendJSON(["kind": "awdl-risk", "awdlRisk": risk])
      }
    }
    if secondDisplay != nil {
      displayObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in
        guard let self, !self.closed, !self.extensionIsUsable else { return }
        self.finish(error: "second-display-lost")
      }
      writer.sendJSON(formatState(kind: "quality-ready", capture: capture))
      return
    }
    startControls()
    modeDisplay = capture.display
    announceDisplays()
    if displayObserver == nil {
      displayObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in
        guard let self, !self.displayOperation else { return }
        self.announceDisplays()
      }
    }
    writer.sendJSON(
      formatState(kind: "quality-ready", capture: capture).merging(modeState(capture.display)) { $1 }
        .merging(["videoFormat": true, "liveCadence": true]) { $1 })
    startSystemAudio()
  }

  /// H1/H3: only the active main session owns system sound. Replacing video
  /// for a format change must not create another system audio stream.
  private func startSystemAudio() {
    guard #available(macOS 13.0, *), captureAudio, secondDisplay == nil,
          systemAudio == nil, !closed else { return }
    let writer = self.writer
    let audio = SystemAudioRecovery(make: { [weak self] in
      guard let self, !self.closed, self.captureAudio, let display = self.streamer?.target else { return nil }
      return SystemAudioCapture(display: display) { writer.send(RemoteFrame.audio, $0) }
    }, changed: { [weak self] available in
      guard let self, !self.closed else { return }
      writer.sendJSON(["kind": available ? "system-audio-restored" : "system-audio-unavailable"])
    })
    systemAudio = audio
    audio.start()
  }

  /// Privacy screen, lock-on-end and sound for this session. The privacy
  /// screen only makes sense when the viewer controls (it locks the local
  /// input); view-only sessions get lock and sound.
  func startControls() {
    guard controls == nil else { return }
    let writer = self.writer
    let controls = HostSessionControls(
      privacy: privacyDefault && captureMode == "control", lockOnEnd: lockDefault
    ) { writer.sendJSON($0) }
    controls.curtain.onCoversChanged = { [weak self] done in
      guard let self, let streamer = self.streamer else { return done() }
      self.multiScreen.updateExclusions {
        streamer.updateExclusions(done)
      }
    }
    controls.onVirtualDisplay = { [weak self] on, done in self?.switchVirtualDisplay(on, done: done) }
    self.controls = controls
    controls.start()
  }

  /// Starts a capture with [format] and [bitrate].
  func capture(holdVideo: Bool = false, _ started: @escaping (ScreenStreamer) -> Void,
               failed: @escaping (String) -> Void) {
    if captureAttempted { MainThreadWatchdog.shared.capture("restart") }
    captureAttempted = true
    var startedCapture = false
    let failStartup: (ScreenStreamer, Error) -> Void = { [weak self] capture, error in
      guard let self, !self.closed, self.streamer === capture else { return }
      self.streamer = nil
      Task { @MainActor [weak self] in
        await capture.stop()
        guard let self, !self.closed, self.streamer == nil else { return }
        failed(error.localizedDescription)
      }
    }
    let capture = ScreenStreamer { [weak self] capture, error in
      // ScreenCaptureKit may report the old stream's stop during a swap.
      guard let self, !self.closed, self.streamer === capture else { return }
      let failure = error as NSError
      NSLog("OpenRemote capture stopped domain=%@ code=%ld", failure.domain, failure.code)
      if startedCapture, self.prepareEvent == nil, self.codecChange == nil {
        if self.codec == "h265-hdr" {
          self.writer.sendJSON(["kind": "color-lost", "codec": self.codec, "error": error.localizedDescription])
          return
        }
        if self.waitForLockedDisplay(failure, capture: capture) { return }
        if self.recoverLockCapture(error.localizedDescription) { return }
        self.finish(error: error.localizedDescription)
      } else {
        failStartup(capture, error)
      }
    }
    capture.setShowsCursor(remoteCursor && !cursorOverlayActive)
    capture.setVideoPaused(videoPaused)
    capture.excludedWindows = { [weak self] in self?.controls?.curtain.windowNumbers ?? [] }
    streamer = capture
    if unlockAvailable && secondDisplay == nil && (lockCapture != nil || unlock.consoleIsLocked == true) {
      startLockWatch()
      watchFreshPicture(capture)
    }
    let writer = self.writer
    let content = initialContent
    let format = self.format, bitrate = self.bitrate, codec = self.codec, display = selectedDisplay
    let software = encoderBackend == "software"
    let nativePixels = streamPixels, keyBudget = streamKeyBudget
    Task { @MainActor [weak self] in
      guard self?.streamer === capture, self?.closed == false else { return }
      do {
        try await capture.start(
          codec: codec, software: software, limitWidth: format.limitWidth, limitHeight: format.limitHeight, fps: format.fps,
          bitrate: bitrate, display: display, holdVideo: holdVideo, initialContent: content,
          nativePixels: nativePixels, keyBudget: keyBudget,
          video: { writer.send(RemoteFrame.video, $0) },
          reportFrameAverages: { capture, encode, presentFps, attempts, drops in
            var stats: [String: Any] = ["kind": "frame-stats", "vtAttempts": attempts, "vtDrops": drops]
            if let capture { stats["captureMs"] = capture; stats["captureSource"] = "sck" }
            if let encode { stats["encodeMs"] = encode }
            if let presentFps { stats["presentFps"] = presentFps }
            writer.sendJSON(stats)
          })
        guard let self, !self.closed, self.streamer === capture else {
          await capture.stop()
          return
        }
        startedCapture = true
        started(capture)
      } catch {
        failStartup(capture, error)
      }
    }
  }

  private static let hostEnvironment: [String: String] = {
    var env: [String: String] = [
      "os": "macos",
      "osVersion": "macOS " + ProcessInfo.processInfo.operatingSystemVersionString,
    ]
    var size = 0
    if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 {
      var buffer = [CChar](repeating: 0, count: size)
      if sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 {
        env["model"] = String(cString: buffer)
      }
    }
    if let shortVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !shortVer.isEmpty {
      let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
      env["appVersion"] = build.isEmpty ? shortVer : "\(shortVer)+\(build)"
    }
    return env
  }()

  func formatState(kind: String, capture: ScreenStreamer) -> [String: Any] {
    var state: [String: Any] = [
      "kind": kind, "limitWidth": format.limitWidth, "limitHeight": format.limitHeight,
      "width": capture.size.0, "height": capture.size.1, "fps": format.fps,
      "encoder": capture.encoderName, "capture": "ScreenCaptureKit", "captureFlow": true,
      "maxBitrate": ScreenStreamer.maximumBitrate,
    ]
    if kind == "quality-ready" {
      state["hostEnv"] = Self.hostEnvironment
      state["colorDiagnostics"] = RemoteColorDiagnostics.host(displayID: capture.display)
      if secondDisplay == nil && RemoteCodecs.canEncodeHEVC { state["streamCapsVersion"] = 1 }
    }
    return state
  }

  func prepareCodec(id: String, codec: String, backend: String, bitrate: Int?) {
    guard ["h265", "h264", "h265-hdr"].contains(codec), !displayOperation, !formatOperation else {
      writer.sendJSON(["kind": "codec-prepare-failed", "id": id, "codec": codec])
      return
    }
    if let bitrate, (300_000...ScreenStreamer.maximumBitrate).contains(bitrate) { self.bitrate = bitrate }
    codecChange = (id, codec, backend)
    guard !stoppingForCodec else { return }
    if let old = streamer {
      streamer = nil
      stoppingForCodec = true
      Task { @MainActor [weak self] in
        await old.stop()
        guard let self, !self.closed else { return }
        self.stoppingForCodec = false
        self.startCodecChange()
      }
    } else {
      startCodecChange()
    }
  }

  func startCodecChange() {
    guard let change = codecChange else { return }
    codec = change.codec
    encoderBackend = change.backend
    capture { [weak self] capture in
      guard let self, self.codecChange?.id == change.id else { return }
      self.writer.sendJSON([
        "kind": "codec-prepared", "id": change.id, "codec": change.codec,
        "encoder": capture.encoderName, "capture": "ScreenCaptureKit",
      ])
      capture.requestKeyframe()
    } failed: { [weak self] error in
      guard let self, self.codecChange?.id == change.id else { return }
      if change.codec == "h265-hdr" {
        self.writer.sendJSON([
          "kind": "color-diagnostics",
          "colorDiagnostics": RemoteColorDiagnostics.host(displayID: self.selectedDisplay),
        ])
      }
      self.writer.sendJSON(["kind": "codec-prepare-failed", "id": change.id, "codec": change.codec, "error": error])
    }
  }

  /// Apply a format on the current display, keeping sound and capture attached.
  func changeFormat(_ event: [String: Any]) {
    guard let id = event["id"] as? String, let old = streamer, !displayOperation, !formatOperation,
      let width = (event["limitWidth"] as? NSNumber)?.intValue,
      let height = (event["limitHeight"] as? NSNumber)?.intValue,
      let fps = (event["fps"] as? NSNumber)?.intValue
    else { return }

    if !managedDisplays, secondDisplay == nil, selectedDisplay == VirtualDisplay.shared.ids.first {
      VirtualDisplay.shared.alignCaptureRate(fps)
    }
    let previous = format
    let previousPixels = streamPixels, previousBudget = streamKeyBudget
    let native = event["nativePixels"] as? Bool == true && codec == "h265"
    streamPixels = native
    streamKeyBudget = native ? (event["keyframeBytes"] as? NSNumber)?.intValue ?? 0 : 0
    let writer = self.writer
    formatOperation = true
    // Manual changes retain the original restart path and its failure policy.
    if event["automaticFormat"] as? Bool != true {
      format = (width, height, fps)
      let recoverable = native || previousPixels || (max(width, height) >= 3840 && min(width, height) >= 2160 && fps >= 120)
      restartFormat(old, id: id, previous: previous, previousPixels: previousPixels, previousBudget: previousBudget, restoreOnFailure: recoverable)
      return
    }
    Task { @MainActor [weak self] in
      guard let self, !self.closed else { return }
      guard self.streamer === old else { self.formatOperation = false; return }
      let result = await old.updateFormat(
        codec: self.codec, limitWidth: width, limitHeight: height,
        sameLimits: width == previous.limitWidth && height == previous.limitHeight,
        fps: fps, bitrate: self.bitrate, output: { writer.send(RemoteFrame.video, $0) })
      guard !self.closed else { return }
      guard self.streamer === old else { self.formatOperation = false; return }
      if case .restart = result {
        self.format = (width, height, fps)
        self.restartFormat(old, id: id, previous: previous, previousPixels: previousPixels, previousBudget: previousBudget)
        return
      }
      var fields: [String: Any] = ["id": id]
      switch result {
      case .cadence:
        self.format = (width, height, fps)
        fields["liveCadence"] = true
      case .resized:
        self.format = (width, height, fps)
        fields["freshFormatKeyframe"] = true
      case .rejected(let error):
        self.streamPixels = previousPixels
        self.streamKeyBudget = previousBudget
        fields["error"] = error
        fields["formatUnchanged"] = true
      case .restart:
        break
      }
      writer.sendJSON(self.formatState(kind: "video-format-applied", capture: old).merging(fields) { $1 })
      if case .resized = result { old.releaseFormatVideo() }
      self.formatOperation = false
    }
  }

  /// Some drivers require a restart. Keep the previous format recoverable and
  /// put the acknowledgement in the pipe before releasing the new picture.
  private func restartFormat(
    _ old: ScreenStreamer, id: String, previous: (limitWidth: Int, limitHeight: Int, fps: Int),
    previousPixels: Bool, previousBudget: Int, restoreOnFailure: Bool = true
  ) {
    streamer = nil
    Task { @MainActor [weak self] in
      await old.stop()
      guard let self, !self.closed else { return }
      self.capture(holdVideo: true) { [weak self] capture in
        guard let self else { return }
        self.writer.sendJSON(self.formatState(kind: "video-format-applied", capture: capture).merging(
          ["id": id, "freshFormatKeyframe": true]) { $1 })
        capture.releaseFormatVideo()
        self.formatOperation = false
      } failed: { [weak self] error in
        guard let self else { return }
        self.format = previous
        self.streamPixels = previousPixels
        self.streamKeyBudget = previousBudget
        guard restoreOnFailure else {
          self.writer.sendJSON(["kind": "video-format-applied", "id": id, "error": error, "fatal": true])
          self.finish(error: error)
          return
        }
        self.capture(holdVideo: true) { [weak self] capture in
          guard let self else { return }
          self.writer.sendJSON(self.formatState(kind: "video-format-applied", capture: capture).merging(
            ["id": id, "error": error, "freshFormatKeyframe": true]) { $1 })
          capture.releaseFormatVideo()
          self.formatOperation = false
        } failed: { [weak self] restoreError in
          guard let self else { return }
          self.writer.sendJSON(["kind": "video-format-applied", "id": id, "error": restoreError, "fatal": true])
          self.finish(error: restoreError)
        }
      }
    }
  }
}
