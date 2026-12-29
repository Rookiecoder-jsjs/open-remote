// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import CoreVideo
import Foundation

@available(macOS 12.3, *)
extension RemoteHostSession {
  func modeState(_ display: CGDirectDisplayID) -> [String: Any] {
    let list = DisplayModes.list(display)
    return ["modes": list.modes, "mode": list.current]
  }

  /// The viewer picked another screen resolution: switch this screen to it,
  /// then capture again at the new size.
  func changeMode(_ event: [String: Any]) {
    guard let id = event["id"] as? String, let mode = event["mode"] as? String else { return }
    guard let old = streamer, !displayOperation, !formatOperation else {
      writer.sendJSON(["kind": "mode-error", "id": id, "error": "显示器不可用或切换正在进行"])
      return
    }
    let display = modeDisplay
    let previous = DisplayModes.current(display)
    guard DisplayModes.apply(mode, on: display) else {
      writer.sendJSON(["kind": "mode-error", "id": id, "error": "无法切换到该分辨率"])
      return
    }
    streamer = nil
    Task { @MainActor [weak self] in
      await old.stop()
      // Let the screen settle into its new mode.
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard let self, !self.closed else { return }
      self.capture { [weak self] capture in
        guard let self else { return }
        self.announceDisplays()
        self.writer.sendJSON(
          [
            "kind": "mode-applied", "id": id, "width": capture.size.0, "height": capture.size.1,
            "encoder": capture.encoderName, "capture": "ScreenCaptureKit",
          ]
            .merging(self.modeState(display)) { $1 })
      } failed: { [weak self] error in
        guard let self else { return }
        if let previous { DisplayModes.apply(previous, on: display) }
        self.writer.sendJSON(["kind": "mode-error", "id": id, "error": error])
        self.finish(error: error)
      }
    }
  }

  private func displayWireID(_ display: CGDirectDisplayID) -> String {
    VirtualDisplay.shared.identifier(display) ?? String(display)
  }

  func resolveDisplayID(_ raw: String?) -> CGDirectDisplayID? {
    guard let raw, !raw.isEmpty else { return nil }
    if let virtual = VirtualDisplay.shared.displayID(for: raw) { return virtual }
    return CGDirectDisplayID(raw)
  }

  // The link is never started, so the "actual" period is usually unavailable
  // and this falls back to the nominal period: a sanity check of the mode,
  // not of compositor pacing (frame-stats presentFps measures delivery).
  private func measuredRefreshMilliHz(_ display: CGDirectDisplayID) -> Int? {
    var link: CVDisplayLink?
    guard CVDisplayLinkCreateWithCGDisplay(display, &link) == kCVReturnSuccess, let link else { return nil }
    var period = CVDisplayLinkGetActualOutputVideoRefreshPeriod(link)
    if !(period.isFinite && period > 0) {
      let nominal = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
      if (nominal.flags & Int32(CVTimeFlags.isIndefinite.rawValue)) == 0, nominal.timeScale > 0, nominal.timeValue > 0 {
        period = Double(nominal.timeValue) / Double(nominal.timeScale)
      }
    }
    guard period.isFinite, period > 0 else { return nil }
    let mhz = Int((1000.0 / period).rounded())
    return (1000...1_000_000).contains(mhz) ? mhz : nil
  }

  func announceDisplays() {
    guard let current = streamer?.display, current != 0 else { return }
    let manager = VirtualDisplay.shared
    let online = VirtualDisplay.online.filter(VirtualDisplay.isUsable)
    let physical = online.filter { !manager.contains($0) }
    let ids = Array((physical + manager.ids.filter(online.contains)).prefix(32))
    guard ids.contains(current) else { return }
    let canSetPrimary = captureMode == "control" && DisplayModes.canChangePrimary(online)
    let screens = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
      (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        .map { ($0.uint32Value, screen.localizedName) }
    })
    let displays: [[String: Any]] = ids.map { id in
      let bounds = CGDisplayBounds(id)
      let mode = CGDisplayCopyDisplayMode(id)
      let config = manager.configuration(id)
      let name = manager.name(id) ?? screens[id] ?? ""
      let pixelWidth = max(1, mode?.pixelWidth ?? Int(bounds.width))
      let pixelHeight = max(1, mode?.pixelHeight ?? Int(bounds.height))
      let pointWidth = max(1, mode?.width ?? Int(bounds.width))
      let pointHeight = max(1, mode?.height ?? Int(bounds.height))
      var info: [String: Any] = [
        "id": displayWireID(id), "name": name.isEmpty ? "Display" : name,
        "primary": id == CGMainDisplayID(), "virtual": config != nil,
        "canSetPrimary": canSetPrimary,
        "width": max(1, config?.width ?? mode?.pixelWidth ?? Int(bounds.width)),
        "height": max(1, config?.height ?? mode?.pixelHeight ?? Int(bounds.height)),
        "pixelWidth": pixelWidth,
        "pixelHeight": pixelHeight,
        "pointWidth": pointWidth,
        "pointHeight": pointHeight,
        "desktop": ["x": Int(bounds.minX), "y": Int(bounds.minY),
                    "width": Int(bounds.width), "height": Int(bounds.height)],
        "hiDPI": pixelWidth > pointWidth || pixelHeight > pointHeight,
      ]
      if let mode, let timing = DisplayModes.Timing(mode) {
        info["refreshMilliHz"] = timing.refreshMilliHz
      }
      if let actualRefresh = measuredRefreshMilliHz(id) {
        info["actualRefreshMilliHz"] = actualRefresh
      }
      if let config {
        info["canRemove"] = ids.count > 1
        info["canResize"] = true
        if let scale = VirtualDisplayGeometry.systemScale(
          pixels: (pixelWidth, pixelHeight), points: (pointWidth, pointHeight)) {
          info["systemScale"] = scale
        }
        info["scale"] = config.scale
        info["recommendedScale"] = 100
        info["scales"] = VirtualDisplay.scales
        info["modeBackingScale"] = config.backingScale
        if id == current {
          info.merge(DisplayModes.virtualTimings(id, advertisedRatesMilliHz: VirtualDisplay.advertisedRatesMilliHz)) { $1 }
        }
      } else if let mode {
        info["modeId"] = DisplayModes.id(mode)
      }
      return info
    }
    writer.sendJSON([
      "kind": "display-list", "version": 1, "current": displayWireID(current), "displays": displays,
      "maxVirtual": VirtualDisplay.available && captureMode == "control" ? VirtualDisplay.capacity : 0,
    ])
  }

  func changeDisplay(_ kind: String, _ event: [String: Any]) {
    guard let requestID = event["id"] as? String else { return }
    let manager = VirtualDisplay.shared
    let display = resolveDisplayID(event["display"] as? String)
    let width = (event["width"] as? NSNumber)?.intValue ?? 0
    let height = (event["height"] as? NSNumber)?.intValue ?? 0
    let scale = (event["scale"] as? NSNumber)?.intValue ?? 0
    let systemScale = (event["systemScale"] as? NSNumber)?.intValue ?? 0
    let refreshMilliHz = (event["refreshMilliHz"] as? NSNumber)?.intValue ?? 0
    let sizeValid = (320...VirtualDisplay.maximumDimension).contains(width) &&
      (240...VirtualDisplay.maximumDimension).contains(height)
    func reject(_ message: String) {
      writer.sendJSON(["kind": "display-rejected", "id": requestID, "error": message])
    }
    guard kind == "display-set" || captureMode == "control" else {
      return reject("观看模式无法更改显示器设置")
    }
    guard !displayOperation, !formatOperation, let old = streamer else {
      return reject("屏幕采集正在切换，请稍后重试")
    }
    if refreshMilliHz != 0 && (kind != "display-config" || !sizeValid || scale != 0 ||
        !(1000...1_000_000).contains(refreshMilliHz)) {
      return reject("无效的虚拟屏模式")
    }
    let previous = old.display
    let online = VirtualDisplay.online.filter(VirtualDisplay.isUsable)
    var target = previous
    var remove: CGDirectDisplayID?
    var addSpec: (width: Int, height: Int, systemScale: Int)?
    var configuration: VirtualDisplay.Configuration?
    var priorConfiguration: VirtualDisplay.Configuration?
    switch kind {
    case "display-set":
      guard let display, online.contains(display), display != previous else { return reject("显示器不可用") }
      target = display
    case "display-add":
      guard sizeValid, manager.ids.count < VirtualDisplay.capacity else { return reject("无法新增虚拟屏") }
      if systemScale != 0 {
        guard VirtualDisplayGeometry.canRepresent(width, height, systemScale: systemScale) else {
          return reject("该缩放比例不支持此虚拟屏像素尺寸")
        }
      }
      addSpec = (width, height, systemScale)
    case "display-remove":
      guard let display, manager.contains(display) else { return reject("虚拟屏已移除") }
      let remaining = online.filter { $0 != display }
      guard !remaining.isEmpty else { return reject("需要保留至少一块可用显示屏") }
      remove = display
      if display == previous {
        let alternatives = manager.ids.filter { remaining.contains($0) }
        target = alternatives.last ?? remaining.first(where: { $0 == CGMainDisplayID() }) ?? remaining[0]
      }
    case "display-config":
      guard let display, display == previous, var config = manager.configuration(display),
        sizeValid || (width == 0 && height == 0 && (scale != 0 || systemScale != 0)),
        scale == 0 || VirtualDisplay.scales.contains(scale)
      else { return reject("该显示器不支持此设置") }
      priorConfiguration = config
      if systemScale != 0 {
        guard scale == 0, let mode = manager.extent(display) else {
          return reject("无法读取虚拟屏当前模式")
        }
        let pixels = sizeValid ? (width, height) : (mode.pixelWidth, mode.pixelHeight)
        guard VirtualDisplayGeometry.canRepresent(pixels.0, pixels.1, systemScale: systemScale) else {
          return reject("该缩放比例不支持此虚拟屏像素尺寸")
        }
        config = VirtualDisplay.Configuration(width: pixels.0, height: pixels.1, scale: systemScale,
          refreshMilliHz: refreshMilliHz == 0 ? config.refreshMilliHz : refreshMilliHz)
      } else if refreshMilliHz != 0 {
        guard let timing = manager.configuration(display, pixelWidth: width, pixelHeight: height,
                                                 refreshMilliHz: refreshMilliHz)
        else { return reject("该缩放比例不支持此虚拟屏像素尺寸") }
        config = timing
      } else if sizeValid {
        config.width = width
        config.height = height
      }
      if scale != 0 { config.scale = scale }
      configuration = config
    case "display-primary":
      guard let display, display == previous, online.contains(display), display != CGMainDisplayID(),
        DisplayModes.canChangePrimary(online)
      else { return reject("无法将该显示器设为主显示器") }
    default: return reject("未知的显示器操作")
    }
    managedDisplays = true
    swapDisplay(target: target, previous: previous, requestID: requestID, addSpec: addSpec,
                remove: remove, configuration: configuration, priorConfiguration: priorConfiguration,
                makePrimary: kind == "display-primary")
  }

  @discardableResult
  func restorePrimary(excluding removed: CGDirectDisplayID? = nil) -> Bool {
    guard let originalPrimary else { return true }
    let online = VirtualDisplay.online.filter(VirtualDisplay.isUsable)
    let remaining = online.filter { $0 != removed }
    let physical = remaining.filter { !VirtualDisplay.shared.contains($0) }
    let choices = physical.isEmpty && removed != nil ? remaining : physical
    let target = choices.first(where: { $0 == originalPrimary })
      ?? choices.first(where: { $0 == CGMainDisplayID() }) ?? choices.first
    guard let target else { return true }
    return DisplayModes.setPrimary(target, among: online)
  }

  func swapDisplay(
    target initialTarget: CGDirectDisplayID, previous: CGDirectDisplayID, requestID: String?,
    addSpec: (width: Int, height: Int, systemScale: Int)? = nil, remove: CGDirectDisplayID? = nil,
    configuration: VirtualDisplay.Configuration? = nil, priorConfiguration: VirtualDisplay.Configuration? = nil,
    makePrimary: Bool = false, done: @escaping () -> Void = {}
  ) {
    guard let old = streamer else { return done() }
    displayOperation = true
    injector?.releaseAll()
    injector = nil
    streamer = nil
    let manager = VirtualDisplay.shared
    displayChangeTask = Task { @MainActor [weak self] in
      await old.stop()
      guard let self else { return done() }
      await self.multiScreen.drain()
      guard !self.closed else { return done() }
      var target = initialTarget
      var added: CGDirectDisplayID?
      var priorPrimary: CGDirectDisplayID?
      let subject = previous
      var configuredDisplay = subject
      var appliedConfiguration = false
      var wasPrimaryBeforeConfig = false
      func finishSwap(_ capture: ScreenStreamer, error: String? = nil) {
        self.selectedDisplay = capture.display
        self.modeDisplay = capture.display
        if self.captureMode == "control" { self.injector = InputInjector(display: capture.display) }
        self.displayOperation = false
        self.announceDisplays()
        if let requestID {
          if let error {
            self.writer.sendJSON(["kind": "display-rejected", "id": requestID, "error": error])
          } else {
            self.writer.sendJSON(["kind": "display-applied", "id": requestID, "display": self.displayWireID(capture.display)])
          }
        }
        self.writer.sendJSON(
          [
            "kind": "mode-applied", "id": requestID ?? "virtual-display",
            "width": capture.size.0, "height": capture.size.1,
            "encoder": capture.encoderName, "capture": "ScreenCaptureKit",
          ]
            .merging(self.modeState(capture.display)) { $1 })
        self.writer.sendJSON([
          "kind": "color-diagnostics",
          "colorDiagnostics": RemoteColorDiagnostics.host(displayID: capture.display),
        ])
        capture.requestKeyframe()
        done()
      }
      func recover(_ error: String) {
        if let added { manager.remove(added) }
        if let priorPrimary,
          !DisplayModes.setPrimary(priorPrimary, among: VirtualDisplay.online.filter(VirtualDisplay.isUsable)),
          self.originalPrimary == nil {
          self.originalPrimary = priorPrimary
        }
        var restoredDisplay = previous
        var recreatedInRecover = false
        var restoredSubject = subject
        if appliedConfiguration, let priorConfiguration {
          let restored = manager.configure(configuredDisplay, priorConfiguration, persistHeadless: false) ?? configuredDisplay
          recreatedInRecover = restored != configuredDisplay
          if self.originalPrimary == configuredDisplay { self.originalPrimary = restored }
          restoredSubject = restored
          restoredDisplay = restored
          if !recreatedInRecover { _ = manager.selectConfiguredMode(restored) }
        }
        Task { @MainActor in
          // Let WindowServer restore the original desktop before reopening it.
          if recreatedInRecover {
            try? await Task.sleep(nanoseconds: 400_000_000)
          } else if added != nil || remove != nil || priorConfiguration != nil || priorPrimary != nil {
            try? await Task.sleep(nanoseconds: 150_000_000)
          }
          guard !self.closed else { return done() }
          if recreatedInRecover {
            for _ in 0..<8 {
              if manager.selectConfiguredMode(restoredSubject) { break }
              try? await Task.sleep(nanoseconds: 150_000_000)
              guard !self.closed else { return done() }
            }
          }
          if wasPrimaryBeforeConfig, restoredSubject != subject, CGMainDisplayID() != restoredSubject {
            _ = DisplayModes.setPrimary(restoredSubject, among: VirtualDisplay.online.filter(VirtualDisplay.isUsable))
          }
          self.selectedDisplay = VirtualDisplay.isUsable(restoredDisplay) ? restoredDisplay : nil
          self.capture { finishSwap($0, error: error) } failed: { reason in
            if let requestID {
              self.writer.sendJSON(["kind": "display-applied", "id": requestID, "display": self.displayWireID(target), "error": reason])
            }
            self.finish(error: reason)
            done()
          }
        }
      }
      // Creating a virtual display can invalidate even the physical display's
      // SCStream. Change the topology only once the old stream has stopped.
      if let addSpec {
        let display = manager.add(width: addSpec.width, height: addSpec.height, systemScale: addSpec.systemScale)
        guard display != 0 else { return recover("系统无法创建虚拟屏") }
        added = display
        target = display
      }
      if let configuration {
        wasPrimaryBeforeConfig = subject == CGMainDisplayID()
        guard let next = manager.configure(subject, configuration, persistHeadless: false)
        else { return recover("无法应用虚拟屏设置") }
        appliedConfiguration = true
        configuredDisplay = next
        target = next
        if self.originalPrimary == subject { self.originalPrimary = next }
      }
      if makePrimary {
        priorPrimary = CGMainDisplayID()
        guard DisplayModes.setPrimary(target, among: VirtualDisplay.online.filter(VirtualDisplay.isUsable))
        else { return recover("系统未应用主显示器设置") }
        if self.originalPrimary == nil { self.originalPrimary = priorPrimary }
      }
      if let remove {
        guard remove != CGMainDisplayID() || self.restorePrimary(excluding: remove)
        else { return recover("无法切回其余显示器的主屏") }
        manager.remove(remove)
      }
      if added != nil || remove != nil || configuration != nil || makePrimary {
        try? await Task.sleep(nanoseconds: 400_000_000)
      }
      guard !self.closed else { return done() }
      if added != nil || configuration != nil {
        let modeDisplay = configuration == nil ? target : configuredDisplay
        var configured = false
        for _ in 0..<8 {
          if manager.selectConfiguredMode(modeDisplay) {
            configured = true
            break
          }
          try? await Task.sleep(nanoseconds: 150_000_000)
          guard !self.closed else { return done() }
        }
        guard configured else { return recover("系统没有应用请求的虚拟屏模式或缩放") }
        if wasPrimaryBeforeConfig, modeDisplay != subject, CGMainDisplayID() != modeDisplay {
          _ = DisplayModes.setPrimary(modeDisplay, among: VirtualDisplay.online.filter(VirtualDisplay.isUsable))
        }
      }
      self.selectedDisplay = target
      self.capture { finishSwap($0) } failed: { error in recover(error) }
    }
  }

  /// Compatibility for viewers that only know the single-screen switch.
  func switchVirtualDisplay(_ on: Bool, done: @escaping () -> Void) {
    guard !managedDisplays, !displayOperation, !formatOperation, let current = streamer?.display else { return done() }
    let manager = VirtualDisplay.shared
    if on {
      let display = manager.displayID
      guard display != current else { return done() }
      swapDisplay(target: display == 0 ? current : display, previous: current, requestID: nil,
                  addSpec: display == 0 ? (1920, 1080, 0) : nil, done: done)
    } else {
      let alternatives = VirtualDisplay.online.filter { VirtualDisplay.isUsable($0) && !manager.contains($0) }
      guard let target = alternatives.first(where: { $0 == CGMainDisplayID() }) ?? alternatives.first else { return done() }
      swapDisplay(target: target, previous: current, requestID: nil, remove: manager.displayID, done: done)
    }
  }
}
