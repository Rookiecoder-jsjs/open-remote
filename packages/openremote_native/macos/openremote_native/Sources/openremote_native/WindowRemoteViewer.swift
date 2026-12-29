// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import FlutterMacOS
import AppKit
import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// Manages independent local macOS windows for remote per-window streaming (slots 1..8),
/// decoding via VideoToolbox GPU into AVSampleBufferDisplayLayer with a lightweight top
/// toolbar and NSTextInputClient IME composition passthrough.
final class WindowRemoteViewer {
  var chrome = DetachedSessionChrome()
  var sessionID: String = ""
  var unifiedWindows: Bool = false
  private final class Slot {
    let slot: Int
    let epoch: UInt32
    let windowID: UInt64
    var appName: String
    var title: String
    var logicalSize: CGSize
    var canvasSize: CGSize
    var contentOrigin: CGPoint
    var minimized: Bool
    var secureDesktop: Bool
    var decoderName: String = ""
    let decoder: VideoDecoder
    let decodeLock = NSLock()
    var window: RemoteAppWindow?
    var nativeVideo: RemoteNativeVideo?
    var nativeVideoSize: CGSize = .zero
    var streamToken: String?
    var latest: CVPixelBuffer?
    var pending: CVPixelBuffer?
    var suppressRemoteResizeUntil = DispatchTime(uptimeNanoseconds: 0)
    var pendingResizeWork: DispatchWorkItem?
    var lastResizeSent = DispatchTime(uptimeNanoseconds: 0)
    var decodeTotalMs = 0.0
    var decodeCount = 0
    var outputCount = 0
    var emittedFirstStats = false
    var latencyTotalMs = 0.0
    var latencyCount = 0
    var statsAt = DispatchTime.now()

    init(slot: Int, epoch: UInt32, windowID: UInt64, appName: String, title: String,
         logicalSize: CGSize, canvasSize: CGSize, contentOrigin: CGPoint,
         minimized: Bool, secureDesktop: Bool, onImage: @escaping (CVPixelBuffer) -> Void) {
      self.slot = slot
      self.epoch = epoch
      self.windowID = windowID
      self.appName = appName
      self.title = title
      self.logicalSize = logicalSize
      self.canvasSize = canvasSize
      self.contentOrigin = contentOrigin
      self.minimized = minimized
      self.secureDesktop = secureDesktop
      self.decoder = VideoDecoder(colorCodec: "", requireHardware: false, onImage: onImage)
    }
  }

  private let lock = NSLock()
  private var slots: [Int: Slot] = [:]
  private var pendingPackets = PendingVideoPacketBuffer()
  private let pendingDecodeQueue = DispatchQueue(label: "org.openremote.window.pending-decode", qos: .userInteractive)
  private var scheduledPresent = false
  private var statsTimer: Timer?

  var canControl = false
  var sendInput: (([String: Any]) -> Void)?
  var sendCommand: (([String: Any]) -> Void)?
  var onEvent: (([String: Any]) -> Void)?

  func focusMainWindow() {
    DispatchQueue.main.async { [weak self] in
      let mainWin = self?.chrome.main
      if let mainWin {
        if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
        mainWin.makeKeyAndOrderFront(nil)
      }
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  /// Reader thread: records upcoming slot epochs before `configureState` runs asynchronously on main.
  func notePendingState(_ event: [String: Any]) {
    let streams = event["streams"] as? [[String: Any]] ?? []
    var epochs: [Int: UInt32] = [:]
    for item in streams {
      guard let slotNum = (item["slot"] as? NSNumber)?.intValue, (1...8).contains(slotNum),
            let epoch = (item["epoch"] as? NSNumber)?.uint32Value, epoch != 0,
            let windowID = (item["windowId"] as? NSNumber)?.uint64Value, windowID != 0
      else { continue }
      epochs[slotNum] = epoch
    }
    lock.lock()
    pendingPackets.expect(epochs: epochs)
    lock.unlock()
  }

  /// Main thread: reconciles open local windows with host `window-state`.
  /// In unified mode, registers per-slot Metal surfaces in `NativeVideoRegistry`
  /// and returns an enriched event carrying `streamTokens`.
  @discardableResult
  func configureState(_ event: [String: Any]) -> [String: Any] {
    let streams = event["streams"] as? [[String: Any]] ?? []
    var activeKeys = Set<Int>()
    var streamTokens: [String: String] = [:]

    for item in streams {
      guard let slotNum = (item["slot"] as? NSNumber)?.intValue, (1...8).contains(slotNum),
            let epoch = (item["epoch"] as? NSNumber)?.uint32Value, epoch != 0,
            let windowID = (item["windowId"] as? NSNumber)?.uint64Value, windowID != 0
      else { continue }
      activeKeys.insert(slotNum)
      let appName = (item["appName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Window"
      let title = item["title"] as? String ?? ""
      let rawW = max(160, (item["width"] as? NSNumber)?.doubleValue ?? 800)
      let rawH = max(120, (item["height"] as? NSNumber)?.doubleValue ?? 600)
      let logicalSize = CGSize(width: rawW, height: rawH)
      let canvasW = max(rawW, (item["canvasWidth"] as? NSNumber)?.doubleValue ?? rawW)
      let canvasH = max(rawH, (item["canvasHeight"] as? NSNumber)?.doubleValue ?? rawH)
      let canvasSize = CGSize(width: canvasW, height: canvasH)
      let contentX = max(0, (item["contentX"] as? NSNumber)?.doubleValue ?? 0)
      let contentY = max(0, (item["contentY"] as? NSNumber)?.doubleValue ?? 0)
      let contentOrigin = CGPoint(x: contentX, y: contentY)
      let minimized = item["minimized"] as? Bool == true
      let stateStr = item["state"] as? String ?? ""
      let secureDesktop = stateStr == "secure-desktop" || stateStr == "locked"

      lock.lock()
      let existing = slots[slotNum]
      lock.unlock()

      if let existing, existing.epoch == epoch, existing.windowID == windowID {
        existing.appName = appName
        existing.title = title
        existing.minimized = minimized
        existing.secureDesktop = secureDesktop
        if let token = existing.streamToken {
          NativeVideoRegistry.shared.updateWindowInfo(for: token, appName: appName, title: title)
          streamTokens[String(slotNum)] = token
        }
        existing.window?.title = chrome.title(title.isEmpty ? appName : title)
        existing.window?.canvas.setOverlay(minimized: minimized, secureDesktop: secureDesktop)

        let canvasChanged = abs(existing.canvasSize.width - canvasSize.width) >= 2 ||
          abs(existing.canvasSize.height - canvasSize.height) >= 2 ||
          abs(existing.contentOrigin.x - contentOrigin.x) >= 2 ||
          abs(existing.contentOrigin.y - contentOrigin.y) >= 2
        let sizeChanged = abs(existing.logicalSize.width - logicalSize.width) >= 2 ||
          abs(existing.logicalSize.height - logicalSize.height) >= 2
        existing.logicalSize = logicalSize
        existing.canvasSize = canvasSize
        existing.contentOrigin = contentOrigin
        existing.window?.canvas.aspect = canvasSize.width / max(1, canvasSize.height)

        let isExpanded = canvasSize.width > logicalSize.width + 1 ||
          canvasSize.height > logicalSize.height + 1 ||
          contentOrigin.x > 0 || contentOrigin.y > 0
        if canvasChanged || sizeChanged {
          if isExpanded {
            existing.window?.applyExpandedCanvas(canvasSize: canvasSize, contentOrigin: contentOrigin, mainSize: logicalSize)
          } else if existing.window?.isCanvasExpanded == true {
            existing.window?.restoreFromExpandedCanvas()
          } else if sizeChanged && DispatchTime.now() >= existing.suppressRemoteResizeUntil {
            existing.window?.applyRemoteContentSize(logicalSize)
          }
        }
        continue
      }

      if let existing {
        closeSlotWindow(existing)
      }

      let entry = Slot(
        slot: slotNum, epoch: epoch, windowID: windowID,
        appName: appName, title: title, logicalSize: logicalSize,
        canvasSize: canvasSize, contentOrigin: contentOrigin,
        minimized: minimized, secureDesktop: secureDesktop
      ) { [weak self] image in
        self?.handleDecodedImage(slot: slotNum, epoch: epoch, image: image)
      }

      if unifiedWindows {
        let video = RemoteNativeVideo()
        let token = NativeVideoRegistry.shared.register(
          sessionID: sessionID,
          kind: "window",
          slot: slotNum,
          epoch: epoch,
          video: video,
          chrome: chrome,
          windowID: windowID,
          appName: appName,
          title: title,
          sendInput: { [weak self] cmd in
            self?.forwardUnifiedInput(slot: slotNum, epoch: epoch, windowID: windowID, command: cmd)
          },
          reportMetrics: { [weak self] width, height, _ in
            self?.handleLocalResize(slot: slotNum, epoch: epoch, size: CGSize(width: width, height: height), live: false)
          },
          onUserClosed: { [weak self] in
            self?.handleLocalClose(slot: slotNum, epoch: epoch)
          }
        )
        entry.nativeVideo = video
        entry.streamToken = token
        streamTokens[String(slotNum)] = token
        lock.lock()
        slots[slotNum] = entry
        let hasPending = pendingPackets.hasPending(slot: slotNum, epoch: epoch)
        lock.unlock()
        if hasPending {
          pendingDecodeQueue.async { [weak self] in
            self?.drainPending(entry: entry)
          }
        }
        ensureStatsTimer()
      } else {
        let win = RemoteAppWindow(
          slot: slotNum, epoch: epoch, windowID: windowID,
          appName: appName, remoteTitle: title, logicalSize: canvasSize,
          minimized: minimized, secureDesktop: secureDesktop, chrome: chrome
        )
        win.onInput = { [weak self] cmd, point in
          self?.forwardInput(slot: slotNum, epoch: epoch, windowID: windowID, command: cmd, point: point)
        }
        win.onLocalResize = { [weak self] size, live in
          self?.handleLocalResize(slot: slotNum, epoch: epoch, size: size, live: live)
        }
        win.onLocalClose = { [weak self] in
          self?.handleLocalClose(slot: slotNum, epoch: epoch)
        }
        win.onFocusRequest = { [weak self] in
          self?.sendCommand?(["kind": "window-focus", "slot": slotNum, "epoch": epoch])
        }
        win.onReturnFullscreen = { [weak self] in
          self?.focusMainWindow()
          self?.onEvent?(["kind": "window-return-fullscreen", "slot": slotNum])
        }
        entry.window = win
        lock.lock()
        slots[slotNum] = entry
        let hasPending = pendingPackets.hasPending(slot: slotNum, epoch: epoch)
        lock.unlock()
        if hasPending {
          pendingDecodeQueue.async { [weak self] in
            self?.drainPending(entry: entry)
          }
        }

        positionWindow(win, slot: slotNum)
        chrome.install(win, win.windowToolbar, title: title.isEmpty ? appName : title,
                       identity: "app-\(appName)-\(slotNum)", slot: slotNum, windowID: windowID)
        win.windowToolbar.onCloseWindow = { [weak win] in win?.performClose(nil) }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        ensureStatsTimer()
      }
      if !minimized && !secureDesktop {
        sendCommand?(["kind": "window-keyframe", "slot": slotNum, "epoch": epoch])
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
          guard let self else { return }
          self.lock.lock()
          let needs = self.slots[slotNum]?.epoch == epoch && self.slots[slotNum]?.latest == nil
          self.lock.unlock()
          if needs {
            self.sendCommand?(["kind": "window-keyframe", "slot": slotNum, "epoch": epoch])
          }
        }
      }
    }

    // Close any local windows no longer in host streams.
    lock.lock()
    let removed = slots.filter { !activeKeys.contains($0.key) }.map { $0.value }
    for entry in removed { slots.removeValue(forKey: entry.slot) }
    let empty = slots.isEmpty
    lock.unlock()
    for entry in removed { closeSlotWindow(entry) }
    if empty {
      statsTimer?.invalidate()
      statsTimer = nil
    }
    if unifiedWindows {
      var enriched = event
      enriched["streamTokens"] = streamTokens
      return enriched
    }
    return event
  }

  private func ensureStatsTimer() {
    guard statsTimer == nil else { return }
    let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
      self?.flushPeriodicStats()
    }
    statsTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func flushPeriodicStats() {
    var updates: [(RemoteAppWindow?, Double, Double?, String, Int, Int, [String: Any])] = []
    let now = DispatchTime.now()
    lock.lock()
    for entry in slots.values {
      let elapsedNs = now.uptimeNanoseconds - entry.statsAt.uptimeNanoseconds
      guard elapsedNs >= 950_000_000 else { continue }
      let seconds = max(0.1, Double(elapsedNs) / 1e9)
      let outFps = Double(entry.outputCount) / seconds
      guard entry.outputCount > 0 || entry.decodeCount > 0 || entry.latest != nil else { continue }
      let decName = entry.decoderName.isEmpty ? "VideoToolbox" : entry.decoderName
      var stats: [String: Any] = [
        "kind": "window-local-stats",
        "slot": entry.slot,
        "epoch": entry.epoch,
        "windowId": entry.windowID,
        "decodeMs": entry.decodeCount > 0 ? entry.decodeTotalMs / Double(entry.decodeCount) : 0.0,
        "outputFps": outFps,
        "decoder": decName,
      ]
      var vw = 0, vh = 0
      if let latest = entry.latest {
        vw = CVPixelBufferGetWidth(latest)
        vh = CVPixelBufferGetHeight(latest)
        stats["videoWidth"] = vw
        stats["videoHeight"] = vh
      }
      var lat: Double?
      if entry.latencyCount > 0 {
        lat = entry.latencyTotalMs / Double(entry.latencyCount)
        stats["frameLatencyMs"] = lat
      }
      entry.decodeTotalMs = 0
      entry.decodeCount = 0
      entry.outputCount = 0
      entry.latencyTotalMs = 0
      entry.latencyCount = 0
      entry.statsAt = now
      if entry.window != nil || entry.nativeVideo != nil {
        updates.append((entry.window, outFps, lat, decName, vw, vh, stats))
      }
    }
    lock.unlock()
    for (win, fps, lat, dec, vw, vh, payload) in updates {
      win?.updateToolbarStats(fps: fps, latencyMs: lat, decoder: dec, width: vw, height: vh)
      onEvent?(payload)
    }
  }

  /// Reader thread: decodes a `RemoteFrame.windowVideo` packet `[slot:1][epoch:4][bitstream...]`.
  func decode(_ packet: Data) {
    guard packet.count > 5, let rawSlot = packet.first else { return }
    let slotNum = Int(rawSlot)
    let epoch = packet.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    lock.lock()
    let existing = slots[slotNum]
    let entry = existing?.epoch == epoch ? existing : nil
    if entry == nil {
      pendingPackets.enqueue(slot: slotNum, epoch: epoch, packet: packet)
      lock.unlock()
      return
    }
    lock.unlock()
    guard let entry else { return }

    entry.decodeLock.lock()
    lock.lock()
    let queued = pendingPackets.take(slot: slotNum, epoch: epoch)
    lock.unlock()
    for earlier in queued {
      decodePacket(entry: entry, packet: earlier)
    }
    decodePacket(entry: entry, packet: packet)
    entry.decodeLock.unlock()
  }

  private func drainPending(entry: Slot) {
    entry.decodeLock.lock()
    lock.lock()
    let stillActive = slots[entry.slot] === entry
    let queued = stillActive ? pendingPackets.take(slot: entry.slot, epoch: entry.epoch) : []
    lock.unlock()
    for packet in queued {
      decodePacket(entry: entry, packet: packet)
    }
    entry.decodeLock.unlock()
  }

  private func decodePacket(entry: Slot, packet: Data) {
    let slotNum = entry.slot
    let epoch = entry.epoch
    let bitstream = Data(packet.dropFirst(5))
    let beforeWall = DispatchTime.now().uptimeNanoseconds
    let wallUs = Int64(Date().timeIntervalSince1970 * 1_000_000)
    let afterWall = DispatchTime.now().uptimeNanoseconds
    let timing = afterWall >= beforeWall && afterWall - beforeWall <= 1_000_000
      ? FrameLatencyAnchor.read(bitstream, wallUs: wallUs, now: beforeWall) : nil
    let started = DispatchTime.now()
    entry.decoder.decode(bitstream, onFrame: { [weak self] image in
      if let timing, let ms = timing.milliseconds(now: DispatchTime.now().uptimeNanoseconds) {
        self?.recordLatency(slot: slotNum, epoch: epoch, ms: ms)
      }
      self?.handleDecodedImage(slot: slotNum, epoch: epoch, image: image)
    })
    let tookMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
    let decName: String
    if entry.decoder.isActive {
      let codecLabel = entry.decoder.hevc ? "H.265" : "H.264"
      decName = entry.decoder.usingHardware ? "\(codecLabel) · VideoToolbox (GPU)" : "\(codecLabel) · VideoToolbox"
    } else {
      decName = "unavailable"
    }
    recordDecodeAndMaybeEmitStats(entry: entry, decodeMs: tookMs, decoderName: decName)
  }

  func resizeFromCtl(slot slotNum: Int, width: Int, height: Int) -> Bool {
    lock.lock()
    let entry = slots[slotNum]
    lock.unlock()
    guard let entry else { return false }
    let target = CGSize(width: max(160, width), height: max(120, height))
    entry.suppressRemoteResizeUntil = .now() + .milliseconds(700)
    entry.logicalSize = target
    entry.canvasSize = target
    entry.contentOrigin = .zero
    if let window = entry.window {
      window.restoreFromExpandedCanvas(applyNewSize: target)
    } else if let token = entry.streamToken,
              let attached = NativeVideoRegistry.shared.attachedWindow(for: token) {
      let frame = attached.frame
      let newContent = NSSize(width: target.width, height: target.height + 46)
      let newSize = attached.frameRect(forContentRect: NSRect(origin: .zero, size: newContent)).size
      attached.setFrame(
        NSRect(x: frame.origin.x, y: frame.maxY - newSize.height, width: newSize.width, height: newSize.height),
        display: true
      )
    } else if !unifiedWindows {
      return false
    }
    sendCommand?(["kind": "window-resize", "slot": slotNum, "epoch": entry.epoch,
                  "width": Int(target.width.rounded()), "height": Int(target.height.rounded())])
    return true
  }

  func snapshotPNG(slot slotNum: Int) -> (data: Data, width: Int, height: Int)? {
    lock.lock()
    let buffer = slots[slotNum]?.latest
    lock.unlock()
    guard let buffer else { return nil }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard width > 0, height > 0 else { return nil }
    let ciImage = CIImage(cvPixelBuffer: buffer)
    let context = CIContext(options: nil)
    guard let cgImage = context.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height)) else {
      return nil
    }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return (out as Data, width, height)
  }

  func windowFrames() -> [[String: Any]] {
    lock.lock()
    let current = Array(slots.values)
    let decoders = Dictionary(uniqueKeysWithValues: current.map { ($0.slot, $0.decoderName) })
    lock.unlock()
    if unifiedWindows {
      return NativeVideoRegistry.shared.windowFrames(sessionID: sessionID, kind: "window").map { row in
        var enriched = row
        if let slot = (row["slot"] as? NSNumber)?.intValue,
           let dec = decoders[slot], !dec.isEmpty {
          enriched["decoder"] = dec
        }
        return enriched
      }
    }
    return current.compactMap { entry in
      guard let w = entry.window else { return nil }
      let frame = w.frame
      let videoSize = w.videoContentSize
      return [
        "slot": entry.slot,
        "epoch": entry.epoch,
        "windowId": entry.windowID,
        "appName": entry.appName,
        "title": entry.title.isEmpty ? entry.appName : entry.title,
        "decoder": entry.decoderName,
        "x": Int(frame.origin.x.rounded()),
        "y": Int(frame.origin.y.rounded()),
        "width": Int(videoSize.width.rounded()),
        "height": Int(videoSize.height.rounded()),
      ]
    }
  }

  func closeAll() {
    statsTimer?.invalidate()
    statsTimer = nil
    lock.lock()
    let all = Array(slots.values)
    slots.removeAll()
    pendingPackets.clear()
    lock.unlock()
    for entry in all { closeSlotWindow(entry) }
  }

  private func closeSlotWindow(_ entry: Slot) {
    entry.pendingResizeWork?.cancel()
    entry.pendingResizeWork = nil
    if let token = entry.streamToken {
      entry.streamToken = nil
      NativeVideoRegistry.shared.unregister(token)
    }
    if let video = entry.nativeVideo {
      entry.nativeVideo = nil
      video.clear(stop: true)
    }
    guard let win = entry.window else { return }
    entry.window = nil
    win.delegate = nil
    win.onLocalClose = nil
    win.close()
  }

  private func positionWindow(_ window: RemoteAppWindow, slot: Int) {
    let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let frameSize = window.frame.size
    let col = (slot - 1) % 4
    let row = (slot - 1) / 4
    let x = min(visible.maxX - frameSize.width, max(visible.minX + 40, visible.minX + 40 + CGFloat(col) * min(380, visible.width / 4)))
    let y = max(visible.minY + 40, visible.maxY - frameSize.height - 40 - CGFloat(row * 60 + col * 24))
    window.setFrameOrigin(NSPoint(x: x, y: y))
  }

  private func handleDecodedImage(slot: Int, epoch: UInt32, image: CVPixelBuffer) {
    lock.lock()
    guard let entry = slots[slot], entry.epoch == epoch else {
      lock.unlock()
      return
    }
    entry.latest = image
    entry.outputCount += 1
    if let video = entry.nativeVideo {
      let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
      let changed = size != entry.nativeVideoSize
      entry.nativeVideoSize = size
      let pub = entry.outputCount
      lock.unlock()
      video.enqueue(.init(image: image, publication: pub, submitted: {}), sizeChanged: changed)
      return
    }
    entry.pending = image
    let needSchedule = !scheduledPresent
    scheduledPresent = true
    lock.unlock()
    if needSchedule {
      DispatchQueue.main.async { [weak self] in self?.presentPending() }
    }
  }

  private func recordLatency(slot: Int, epoch: UInt32, ms: Double) {
    lock.lock()
    if let entry = slots[slot], entry.epoch == epoch {
      entry.latencyTotalMs += ms
      entry.latencyCount += 1
    }
    lock.unlock()
  }

  private func recordDecodeAndMaybeEmitStats(entry: Slot, decodeMs: Double, decoderName: String) {
    var payload: [String: Any]?
    var toolbarUpdate: (RemoteAppWindow, Double, Double?, String, Int, Int)?
    lock.lock()
    entry.decoderName = decoderName
    entry.decodeTotalMs += decodeMs
    entry.decodeCount += 1
    let now = DispatchTime.now()
    let elapsedNs = now.uptimeNanoseconds - entry.statsAt.uptimeNanoseconds
    let firstFrame = !entry.emittedFirstStats && entry.outputCount > 0 && entry.latest != nil
    if firstFrame || elapsedNs >= 1_000_000_000 {
      entry.emittedFirstStats = true
      let seconds = max(0.05, Double(elapsedNs) / 1e9)
      let outFps = firstFrame && elapsedNs < 500_000_000
        ? Double(entry.outputCount)
        : Double(entry.outputCount) / seconds
      var stats: [String: Any] = [
        "kind": "window-local-stats",
        "slot": entry.slot,
        "epoch": entry.epoch,
        "windowId": entry.windowID,
        "decodeMs": entry.decodeTotalMs / Double(max(entry.decodeCount, 1)),
        "outputFps": outFps,
        "decoder": decoderName,
      ]
      var vw = 0, vh = 0
      if let latest = entry.latest {
        vw = CVPixelBufferGetWidth(latest)
        vh = CVPixelBufferGetHeight(latest)
        stats["videoWidth"] = vw
        stats["videoHeight"] = vh
      }
      var lat: Double?
      if entry.latencyCount > 0 {
        lat = entry.latencyTotalMs / Double(entry.latencyCount)
        stats["frameLatencyMs"] = lat
      }
      if !firstFrame {
        entry.decodeTotalMs = 0
        entry.decodeCount = 0
        entry.outputCount = 0
        entry.latencyTotalMs = 0
        entry.latencyCount = 0
        entry.statsAt = now
      }
      payload = stats
      if let win = entry.window {
        toolbarUpdate = (win, outFps, lat, decoderName, vw, vh)
      }
    }
    lock.unlock()
    if let payload {
      DispatchQueue.main.async { [weak self] in
        if let (win, fps, lat, dec, vw, vh) = toolbarUpdate {
          win.updateToolbarStats(fps: fps, latencyMs: lat, decoder: dec, width: vw, height: vh)
        }
        self?.onEvent?(payload)
      }
    }
  }

  private func presentPending() {
    lock.lock()
    var work: [(RemoteAppWindow, CVPixelBuffer)] = []
    for entry in slots.values {
      if let img = entry.pending, let win = entry.window {
        entry.pending = nil
        work.append((win, img))
      }
    }
    scheduledPresent = false
    lock.unlock()
    for (win, img) in work {
      win.canvas.display(img)
    }
  }

  private func handleLocalResize(slot: Int, epoch: UInt32, size: CGSize, live: Bool) {
    guard canControl else { return }
    lock.lock()
    guard let entry = slots[slot], entry.epoch == epoch else {
      lock.unlock()
      return
    }
    entry.logicalSize = size
    entry.canvasSize = size
    entry.contentOrigin = .zero
    entry.suppressRemoteResizeUntil = .now() + .milliseconds(700)
    entry.pendingResizeWork?.cancel()
    let targetW = min(7680, max(120, Int(size.width.rounded())))
    let targetH = min(4320, max(80, Int(size.height.rounded())))
    let sendNow = !live || DispatchTime.now() >= entry.lastResizeSent + .milliseconds(100)
    if sendNow {
      entry.lastResizeSent = .now()
      entry.pendingResizeWork = nil
      lock.unlock()
      sendCommand?(["kind": "window-resize", "slot": slot, "epoch": epoch, "width": targetW, "height": targetH])
      return
    }
    let work = DispatchWorkItem { [weak self] in
      self?.lock.lock()
      self?.slots[slot]?.lastResizeSent = .now()
      self?.slots[slot]?.pendingResizeWork = nil
      self?.lock.unlock()
      self?.sendCommand?(["kind": "window-resize", "slot": slot, "epoch": epoch, "width": targetW, "height": targetH])
    }
    entry.pendingResizeWork = work
    lock.unlock()
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
  }

  private func handleLocalClose(slot: Int, epoch: UInt32) {
    lock.lock()
    let entry = slots[slot]
    if entry?.epoch == epoch { slots.removeValue(forKey: slot) }
    lock.unlock()
    guard let entry, entry.epoch == epoch else { return }
    entry.pendingResizeWork?.cancel()
    entry.pendingResizeWork = nil
    if let token = entry.streamToken {
      entry.streamToken = nil
      NativeVideoRegistry.shared.unregister(token)
    }
    if let video = entry.nativeVideo {
      entry.nativeVideo = nil
      video.clear(stop: true)
    }
    entry.window = nil
    sendCommand?(["kind": "window-close", "slot": slot, "epoch": epoch])
  }

  private func forwardUnifiedInput(slot: Int, epoch: UInt32, windowID: UInt64, command: [String: Any]) {
    guard canControl else { return }
    lock.lock()
    let matches = slots[slot]?.epoch == epoch
    lock.unlock()
    guard matches else { return }
    var event = command
    let kind = command["kind"] as? String ?? ""
    let atPointer = command["atPointer"] as? Bool == true
    if kind != "move-relative" && !atPointer {
      event["targetWindow"] = windowID
      event["windowEpoch"] = epoch
    }
    sendInput?(event)
  }

  private func forwardInput(slot: Int, epoch: UInt32, windowID: UInt64, command: [String: Any], point: NSPoint?) {
    guard canControl else { return }
    lock.lock()
    let entry = slots[slot]
    lock.unlock()
    guard let entry, entry.epoch == epoch, let window = entry.window else { return }
    var event = command
    event["targetWindow"] = windowID
    event["windowEpoch"] = epoch
    if let point {
      let rect = window.canvas.videoRect
      guard rect.width > 0, rect.height > 0 else { return }
      let local = window.canvas.localPoint(point)
      if !rect.contains(local), command["kind"] as? String == "click", command["down"] as? Bool == true {
        return
      }
      event["x"] = min(1.0, max(0.0, (local.x - rect.minX) / rect.width))
      event["y"] = min(1.0, max(0.0, (rect.maxY - local.y) / rect.height))
    }
    sendInput?(event)
  }
}

// Both screen and application windows belong to one viewer. Never infer the
// owner from NSApp.keyWindow: another connected device may have focus.
final class DetachedSessionChrome {
  weak var main: NSWindow?
  var device = "远程设备"
  var key = ""
  var port = ""
  var rtt: Int?
  var dark: Bool?
  var accent: Int?
  var lang: String?
  var profile: Int?
  private(set) var localCursorEnabled = false
  private(set) var activeCursor: NSCursor?
  private var cursorListeners: [ObjectIdentifier: () -> Void] = [:]
  let started = Date()

  func addCursorListener(_ owner: AnyObject, _ cb: @escaping () -> Void) {
    cursorListeners[ObjectIdentifier(owner)] = cb
  }

  func removeCursorListener(_ owner: AnyObject) {
    cursorListeners.removeValue(forKey: ObjectIdentifier(owner))
  }

  private func notifyCursorChanged() {
    for cb in cursorListeners.values { cb() }
  }

  func setLocalCursorEnabled(_ enabled: Bool) {
    localCursorEnabled = enabled
    if !enabled {
      activeCursor = nil
      notifyCursorChanged()
    }
  }

  func updateCursor(_ payload: [String: Any]?) {
    guard localCursorEnabled, let payload, payload["available"] as? Bool == true,
          let encoded = payload["png"] as? String, !encoded.isEmpty,
          let data = Data(base64Encoded: encoded) else {
      if activeCursor != nil {
        activeCursor = nil
        notifyCursorChanged()
      }
      return
    }
    let lw = (payload["logicalWidth"] as? NSNumber)?.doubleValue ?? 0
    let lh = (payload["logicalHeight"] as? NSNumber)?.doubleValue ?? 0
    let hx = (payload["hotX"] as? NSNumber)?.doubleValue ?? 0
    let hy = (payload["hotY"] as? NSNumber)?.doubleValue ?? 0
    if let cursor = RemoteCursorCache.shared.cursor(
      png: data, logicalWidth: lw, logicalHeight: lh, hotX: hx, hotY: hy
    ) {
      activeCursor = cursor
      notifyCursorChanged()
    } else if activeCursor != nil {
      activeCursor = nil
      notifyCursorChanged()
    }
  }

  func title(_ detail: String) -> String {
    let label = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    return device + " · " + (label.isEmpty || label.hasPrefix("OpenRemote Virtual Display") ? "远程窗口" : label)
  }

  func install(_ win: NSWindow, _ bar: DetachedToolbar, title label: String,
               identity: String, slot: Int = 0, windowID: UInt64 = 0, monitor: Int? = nil) {
    let isApp = identity.hasPrefix("app-")
    win.styleMask.insert(.fullSizeContentView)
    win.titleVisibility = .hidden
    win.titlebarAppearsTransparent = true
    win.isMovable = false
    win.titlebarSeparatorStyle = .none
    // Seamless borderless-style chrome: custom window controls live in the slim 32px Flutter bar.
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      win.standardWindowButton(kind)?.isHidden = true
    }
    // Real OS behind-window blur lives on DetachedContainer's top bar strip; canvas stays opaque.
    win.isOpaque = false
    win.backgroundColor = .clear
    if let dark {
      win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    } else if let mainAppearance = main?.appearance {
      win.appearance = mainAppearance
    }
    win.title = title(label)
    win.minSize = NSSize(width: isApp ? 280 : 360, height: 152)
    bar.chrome = self
    bar.mount(app: isApp, slot: slot, windowID: windowID)
    if !key.isEmpty && key != "temporary" {
      let name = "Detached-" + key + "-" + identity
      _ = win.setFrameUsingName(name)
      _ = win.setFrameAutosaveName(name)
    }
    if let monitor, let primary = main?.screen {
      let others = NSScreen.screens.filter { $0 != primary }
      if others.indices.contains(monitor) {
        win.setFrame(others[monitor].visibleFrame, display: true)
        DispatchQueue.main.async { [weak win] in
          if let win, win.isVisible && !win.styleMask.contains(.fullScreen) { win.toggleFullScreen(nil) }
        }
      }
    }
  }
}

final class DetachedToolbar: NSView {
  weak var chrome: DetachedSessionChrome?
  private let windowDrag = SessionWindowDrag()
  var onReturnFullscreen: (() -> Void)?
  var onCloseWindow: (() -> Void)?
  private var isApp = false
  private var slot = 0
  private var windowID: UInt64 = 0
  private var fps = 0.0
  private var latencyMs: Double?
  private var decoderName = ""
  private var videoWidth = 0
  private var videoHeight = 0
  private var controller: FlutterViewController?
  private var channel: FlutterMethodChannel?
  private(set) var expanded = false
  private var glass: [NSVisualEffectView] = []
  private var fullScreenObservers: [NSObjectProtocol] = []

  func dismissPanel() {
    updateGlass([])
    panelPress = false
    if expanded {
      expanded = false
      superview?.needsLayout = true
    }
    channel?.invokeMethod("collapse", arguments: nil)
  }

  private func installFullScreenObservers() {
    fullScreenObservers.forEach(NotificationCenter.default.removeObserver)
    fullScreenObservers.removeAll()
    guard let win = window else { return }
    let names: [Notification.Name] = [
      NSWindow.willEnterFullScreenNotification,
      NSWindow.willExitFullScreenNotification,
    ]
    fullScreenObservers = names.map { name in
      NotificationCenter.default.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
        self?.dismissPanel()
      }
    }
  }

  // Flutter receives tracking-area hover independently of AppKit hit testing.
  // An expanded panel covers the native canvas. Deliver the gesture to the
  // owning controller exactly once, including the up after a resize/collapse.
  private var panelPress = false
  func routePanelEvent(_ event: NSEvent) -> Bool {
    guard let controller else { return false }
    switch event.type {
    case .leftMouseDragged where panelPress:
      controller.mouseDragged(with: event)
      return true
    case .leftMouseUp where panelPress:
      panelPress = false
      controller.mouseUp(with: event)
      return true
    case .leftMouseDown, .scrollWheel, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
         .otherMouseDown, .otherMouseUp, .otherMouseDragged:
      guard expanded else { return false }
      let p = convert(event.locationInWindow, from: nil)
      guard bounds.contains(p), p.y < bounds.maxY - Self.height else { return false }
      if event.type == .leftMouseDown {
        window?.makeKey()
        panelPress = true
        controller.mouseDown(with: event)
      } else if event.type == .scrollWheel {
        controller.scrollWheel(with: event)
      }
      return true
    default: return false
    }
  }

  private func updateGlass(_ panels: [[Int]]) {
    while glass.count > panels.count { glass.removeLast().removeFromSuperview() }
    for (i, r) in panels.enumerated() where r.count == 4 {
      if i == glass.count {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        addSubview(effect, positioned: .below, relativeTo: controller?.view)
        glass.append(effect)
      }
      glass[i].frame = NSRect(x: CGFloat(r[0]), y: bounds.height - CGFloat(r[3]),
                              width: CGFloat(r[2]-r[0]), height: CGFloat(r[3]-r[1]))
    }
  }

  func mount(app: Bool, slot: Int = 0, windowID: UInt64 = 0) {
    self.isApp = app
    self.slot = slot
    self.windowID = windowID
    let engine = FlutterEngine(name: "DetachedToolbar", project: nil, allowHeadlessExecution: false)
    let vc = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    // A non-headless engine requires a registered controller before run.
    guard engine.run(withEntrypoint: "detachedToolbarMain") else { return }
    controller = vc
    let bridge = FlutterMethodChannel(name: "openremote_native/toolbar", binaryMessenger: engine.binaryMessenger)
    channel = bridge
    bridge.setMethodCallHandler { [weak self] call, result in
      guard let self, let win = self.window else { result(nil); return }
      switch call.method {
      case "state":
        var state: [String: Any] = [
          "port": self.chrome?.port ?? "",
          "title": win.title,
          "device": self.chrome?.device ?? "",
          "fps": self.fps,
          "decoder": self.decoderName,
          "videoWidth": self.videoWidth,
          "videoHeight": self.videoHeight,
          "app": app,
          "slot": self.slot,
          "windowId": self.windowID,
          "nativeBackdrop": true,
          "full": win.styleMask.contains(.fullScreen),
          "maximized": win.isZoomed,
        ]
        if let lat = self.latencyMs { state["frameLatencyMs"] = lat }
        if let dark = self.chrome?.dark { state["dark"] = dark }
        if let accent = self.chrome?.accent { state["accent"] = accent }
        if let lang = self.chrome?.lang { state["lang"] = lang }
        if let profile = self.chrome?.profile { state["profile"] = profile }
        result(state)
        return
      case "setDark":
        if let dark = (call.arguments as? [String: Any])?["dark"] as? Bool {
          win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }
      case "panels":
        self.updateGlass(call.arguments as? [[Int]] ?? [])
      case "expand", "collapse", "sheet":
        self.updateGlass([])
        self.expanded = call.method != "collapse"
        self.superview?.needsLayout = true
      case "drag": self.windowDrag.start(win)
      case "full":
        self.dismissPanel()
        self.superview?.layoutSubtreeIfNeeded()
        result(nil)
        DispatchQueue.main.async { [weak win] in
          win?.toggleFullScreen(nil)
        }
        return
      case "maximize":
        self.dismissPanel()
        win.zoom(nil)
      case "minimize":
        self.dismissPanel()
        win.miniaturize(nil)
      case "close":
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          if let onClose = self.onCloseWindow {
            onClose()
          } else {
            self.onReturnFullscreen?()
          }
        }
      default: result(FlutterMethodNotImplemented); return
      }
      result(nil)
    }
    // Attach before sizing. A view sized before it joins a Retina window
    // can report backing pixels with a stale 1x layer until the next resize.
    vc.backgroundColor = .clear
    addSubview(vc.view)
    vc.view.autoresizingMask = [.width, .height]
    syncScale()
    vc.view.frame = bounds
    installFullScreenObservers()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    installFullScreenObservers()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    syncScale()
  }

  private func syncScale() {
    guard let view = controller?.view, let scale = window?.backingScaleFactor else { return }
    view.layer?.contentsScale = scale
    for child in view.subviews {
      child.layer?.contentsScale = scale
      child.viewDidChangeBackingProperties()
    }
  }

  deinit {
    fullScreenObservers.forEach(NotificationCenter.default.removeObserver)
    channel?.setMethodCallHandler(nil)
  }

  // AppKit can handle title-bar drags itself and performDrag returns before
  // mouse-up. Observe movement of the actual window, then test the drop point.
  private var trackingMove = false
  func moved() {
    guard !trackingMove, NSEvent.pressedMouseButtons & 1 != 0 else { return }
    trackingMove = true
    finishMove()
  }

  private func finishMove() {
    guard window?.isVisible == true else { trackingMove = false; return }
    if NSEvent.pressedMouseButtons & 1 != 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in self?.finishMove() }
      return
    }
    trackingMove = false
    if !isApp, let main = chrome?.main, main.isVisible {
      let f = main.frame
      if NSRect(x:f.minX,y:f.maxY-48,width:f.width,height:48).contains(NSEvent.mouseLocation) {
        onReturnFullscreen?()
      }
    }
  }
  static let height: CGFloat = 32
  func setStats(fps: Double, latencyMs: Double?, decoder: String, width: Int = 0, height: Int = 0) {
    self.fps = fps
    self.latencyMs = latencyMs
    self.decoderName = decoder
    if width > 0 && height > 0 {
      self.videoWidth = width
      self.videoHeight = height
    }
  }
}

final class DetachedContainer: NSView {
  let toolbar: DetachedToolbar
  let canvas: NSView
  private let barBackdrop: NSView

  init(toolbar: DetachedToolbar, canvas: NSView) {
    self.toolbar = toolbar
    self.canvas = canvas
    let (material, _) = OpenRemoteNativePlugin.makeMaterialView(titleBar: true)
    self.barBackdrop = material
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(canvas)
    addSubview(barBackdrop)
    addSubview(toolbar)
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    let tbH = DetachedToolbar.height
    let panel = min(bounds.height, toolbar.expanded ? bounds.height : tbH)
    barBackdrop.frame = NSRect(x: 0, y: max(0, bounds.height - tbH), width: bounds.width, height: tbH)
    toolbar.frame = NSRect(x: 0, y: bounds.height - panel, width: bounds.width, height: panel)
    canvas.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - tbH))
  }
}

private final class RemoteAppWindow: NSWindow, NSWindowDelegate {
  let slot: Int
  let epoch: UInt32
  let windowID: UInt64
  let windowToolbar: DetachedToolbar
  let canvas: RemoteAppCanvas
  var onInput: (([String: Any], NSPoint?) -> Void)?
  var onLocalResize: ((CGSize, Bool) -> Void)?
  var onLocalClose: (() -> Void)?
  var onFocusRequest: (() -> Void)?
  var onReturnFullscreen: (() -> Void)? {
    didSet {
      windowToolbar.onReturnFullscreen = onReturnFullscreen
      canvas.onReturnFullscreen = onReturnFullscreen
    }
  }
  private(set) var isCanvasExpanded = false
  private var preExpandFrame: NSRect = .zero
  private var keys = Set<UInt16>()
  private var imeConsumedKeys = Set<UInt16>()
  private var programmaticResize = false
  private var liveResizing = false

  var videoContentSize: CGSize {
    let content = contentRect(forFrameRect: frame).size
    return CGSize(width: max(1, content.width), height: max(1, content.height - DetachedToolbar.height))
  }

  init(slot: Int, epoch: UInt32, windowID: UInt64, appName: String, remoteTitle: String,
       logicalSize: CGSize, minimized: Bool, secureDesktop: Bool, chrome: DetachedSessionChrome) {
    self.slot = slot
    self.epoch = epoch
    self.windowID = windowID
    let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let tbH = DetachedToolbar.height
    let maxW = max(320, screen.width - 80)
    let maxH = max(240, screen.height - 100 - tbH)
    let scale = min(1.0, min(maxW / max(1, logicalSize.width), maxH / max(1, logicalSize.height)))
    let initSize = CGSize(
      width: max(280, logicalSize.width * scale),
      height: max(120, logicalSize.height * scale) + tbH
    )
    windowToolbar = DetachedToolbar(frame: .zero)
    canvas = RemoteAppCanvas(aspect: logicalSize.width / max(1, logicalSize.height), chrome: chrome)
    canvas.setOverlay(minimized: minimized, secureDesktop: secureDesktop)
    let container = DetachedContainer(toolbar: windowToolbar, canvas: canvas)
    super.init(
      contentRect: NSRect(origin: .zero, size: initSize),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false
    )
    self.title = appName
    contentView = container
    acceptsMouseMovedEvents = true
    isReleasedWhenClosed = false
    collectionBehavior = .fullScreenPrimary
    minSize = NSSize(width: 280, height: 152)
    delegate = self
    canvas.onRestore = { [weak self] in self?.onFocusRequest?() }
    canvas.onCommitText = { [weak self] text in
      self?.onInput?(["kind": "text", "text": text], nil)
    }
  }


  func updateToolbarStats(fps: Double, latencyMs: Double?, decoder: String, width: Int = 0, height: Int = 0) {
    windowToolbar.setStats(fps: fps, latencyMs: latencyMs, decoder: decoder, width: width, height: height)
  }

  func applyRemoteContentSize(_ logicalSize: CGSize) {
    let screen = (self.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let tbH = DetachedToolbar.height
    let clampedW = min(max(220, logicalSize.width), max(320, screen.width - 60))
    let clampedH = min(max(120, logicalSize.height), max(240, screen.height - 80 - tbH)) + tbH
    let currentContent = contentRect(forFrameRect: frame)
    if abs(currentContent.width - clampedW) < 2 && abs(currentContent.height - clampedH) < 2 { return }
    let oldTop = frame.maxY
    let oldLeft = frame.minX
    let newFrameRect = frameRect(forContentRect: NSRect(x: 0, y: 0, width: clampedW, height: clampedH))
    let adjusted = NSRect(x: oldLeft, y: oldTop - newFrameRect.height, width: newFrameRect.width, height: newFrameRect.height)
    programmaticResize = true
    setFrame(adjusted, display: true)
    programmaticResize = false
  }

  func applyExpandedCanvas(canvasSize: CGSize, contentOrigin: CGPoint, mainSize: CGSize) {
    let screen = (self.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    if !isCanvasExpanded {
      preExpandFrame = frame
      isCanvasExpanded = true
    }
    let tbH = DetachedToolbar.height
    let targetW = min(max(220, canvasSize.width), max(320, screen.width - 16))
    let targetH = min(max(120, canvasSize.height), max(240, screen.height - 16 - tbH)) + tbH
    let newFrameRect = frameRect(forContentRect: NSRect(x: 0, y: 0, width: targetW, height: targetH))
    // Keep main window visually anchored while popup extends outward (AppKit Y grows upward).
    let bottomExtra = max(0, canvasSize.height - mainSize.height - contentOrigin.y)
    let targetX = min(max(screen.minX, preExpandFrame.minX - contentOrigin.x), max(screen.minX, screen.maxX - newFrameRect.width))
    let targetY = min(max(screen.minY, preExpandFrame.minY - bottomExtra), max(screen.minY, screen.maxY - newFrameRect.height))
    programmaticResize = true
    setFrame(NSRect(x: targetX, y: targetY, width: newFrameRect.width, height: newFrameRect.height), display: true)
    programmaticResize = false
  }

  func restoreFromExpandedCanvas(applyNewSize: CGSize? = nil) {
    if isCanvasExpanded {
      isCanvasExpanded = false
      if let applyNewSize {
        applyRemoteContentSize(applyNewSize)
      } else if preExpandFrame.width > 0 && preExpandFrame.height > 0 {
        programmaticResize = true
        setFrame(preExpandFrame, display: true)
        programmaticResize = false
      }
    } else if let applyNewSize {
      applyRemoteContentSize(applyNewSize)
    }
  }

  func windowDidMove(_ notification: Notification) { windowToolbar.moved() }
  func windowWillClose(_ notification: Notification) { onLocalClose?() }

  func windowWillStartLiveResize(_ notification: Notification) { liveResizing = true }

  func windowDidEndLiveResize(_ notification: Notification) {
    liveResizing = false
    guard !programmaticResize, !isCanvasExpanded else { return }
    let size = videoContentSize
    canvas.aspect = size.width / max(1, size.height)
    onLocalResize?(size, false)
  }

  func windowDidResize(_ notification: Notification) {
    guard !programmaticResize, !isCanvasExpanded else { return }
    let size = videoContentSize
    canvas.aspect = size.width / max(1, size.height)
    onLocalResize?(size, liveResizing)
  }

  func windowDidBecomeKey(_ notification: Notification) {
    makeFirstResponder(canvas)
    if canvas.minimized && !canvas.secureDesktop { onFocusRequest?() }
  }

  func windowDidResignKey(_ notification: Notification) {
    canvas.clearComposition()
    for code in keys { sendKey(code, down: false) }
    keys.removeAll()
    imeConsumedKeys.removeAll()
  }

  private func sendKey(_ code: UInt16, down: Bool) {
    if let name = InputInjector.keyCodes.first(where: { $0.value == code })?.key {
      onInput?(["kind": "key", "key": name, "down": down], nil)
    }
  }

  private func mouseButton(_ event: NSEvent) -> Int {
    [0, 2, 1, 3, 4][min(4, max(0, event.buttonNumber))]
  }

  private func shouldUseIME(for event: NSEvent) -> Bool {
    if canvas.hasMarkedText() { return true }
    let mods = event.modifierFlags.intersection([.command, .control, .option])
    if !mods.isEmpty { return false }
    guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty else { return false }
    // Printable scalars (letters, numbers, punctuation, space) route through NSTextInputClient
    // so macOS CJK/dead-key IME can intercept them cleanly.
    return chars.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
  }

  override func sendEvent(_ event: NSEvent) {
    if windowToolbar.routePanelEvent(event) { return }
    let point = convertPoint(toScreen: event.locationInWindow)
    let localCanvas = canvas.localPoint(point)
    let hitCanvas = canvas.bounds.contains(localCanvas)
    switch event.type {
    case .keyDown:
      if canvas.isOverlayActive { return }
      if firstResponder !== canvas { makeFirstResponder(canvas) }
      if shouldUseIME(for: event) {
        let result = canvas.processKeyDownWithIME(event)
        switch result {
        case .handledByIME:
          imeConsumedKeys.insert(event.keyCode)
          return
        case .fallbackRawKey:
          break
        }
      }
      keys.insert(event.keyCode)
      sendKey(event.keyCode, down: true)
    case .keyUp:
      if imeConsumedKeys.remove(event.keyCode) != nil { return }
      if keys.remove(event.keyCode) != nil {
        sendKey(event.keyCode, down: false)
      }
    case .flagsChanged:
      let down = !keys.contains(event.keyCode)
      if down { keys.insert(event.keyCode) } else { keys.remove(event.keyCode) }
      sendKey(event.keyCode, down: down)
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      if hitCanvas || event.type != .mouseMoved { onInput?(["kind": "move"], point) }
      super.sendEvent(event)
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      super.sendEvent(event)
      if hitCanvas {
        makeFirstResponder(canvas)
        if canvas.secureDesktop {
          onReturnFullscreen?()
        } else if canvas.minimized {
          onFocusRequest?()
        } else {
          onInput?(["kind": "click", "button": mouseButton(event), "down": true], point)
        }
      }
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      if hitCanvas && !canvas.isOverlayActive {
        onInput?(["kind": "click", "button": mouseButton(event), "down": false], point)
      }
      super.sendEvent(event)
    case .scrollWheel:
      if hitCanvas && !canvas.isOverlayActive {
        let dx = min(1200, max(-1200, Int(-event.scrollingDeltaX)))
        let dy = min(1200, max(-1200, Int(-event.scrollingDeltaY)))
        onInput?(["kind": "wheel", "dx": dx, "dy": dy], point)
      }
    default:
      super.sendEvent(event)
    }
  }
}

private enum IMEKeyOutcome {
  case handledByIME
  case fallbackRawKey
}

private final class RemoteAppCanvas: NSView, NSTextInputClient {
  private let output = AVSampleBufferDisplayLayer()
  private let overlay = NSView()
  private let label = NSTextField(labelWithString: "")
  private let actionButton = NSButton(title: "切回整屏", target: nil, action: nil)
  private let imePill = NSTextField(labelWithString: "")
  private weak var chrome: DetachedSessionChrome?
  private var pointerInside = false
  private var cursorArea: NSTrackingArea?
  private var lastImage: CVPixelBuffer?
  private var pendingRetry: DispatchWorkItem?
  var onRestore: (() -> Void)?
  var onReturnFullscreen: (() -> Void)?
  var onCommitText: ((String) -> Void)?
  private(set) var minimized = false
  private(set) var secureDesktop = false
  var isOverlayActive: Bool { minimized || secureDesktop }
  var aspect: Double { didSet { needsLayout = true } }

  // NSTextInputClient IME state.
  private var markedText = ""
  private var markedSelectedRange = NSRange(location: 0, length: 0)
  private var imeCommittedInPass: String?
  private var imeMarkedInPass = false
  private var imeCommandInPass = false

  override var acceptsFirstResponder: Bool { true }

  init(aspect: Double, chrome: DetachedSessionChrome) {
    self.aspect = aspect
    self.chrome = chrome
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    output.videoGravity = .resize
    layer?.addSublayer(output)

    let tracking = NSTrackingArea(
      rect: .zero,
      options: [.cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(tracking)
    cursorArea = tracking
    chrome.addCursorListener(self) { [weak self] in self?.applyCursor() }

    overlay.wantsLayer = true
    overlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
    overlay.isHidden = true
    label.textColor = .white
    label.font = .systemFont(ofSize: 14, weight: .medium)
    label.alignment = .center
    actionButton.bezelStyle = .rounded
    actionButton.controlSize = .regular
    actionButton.target = self
    actionButton.action = #selector(overlayActionTapped)
    actionButton.isHidden = true
    overlay.addSubview(label)
    overlay.addSubview(actionButton)
    addSubview(overlay)

    imePill.wantsLayer = true
    imePill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
    imePill.layer?.cornerRadius = 6
    imePill.textColor = .white
    imePill.font = .systemFont(ofSize: 13, weight: .medium)
    imePill.isHidden = true
    addSubview(imePill)
  }

  required init?(coder: NSCoder) { nil }
  deinit { chrome?.removeCursorListener(self) }

  @objc private func overlayActionTapped() {
    if secureDesktop {
      onReturnFullscreen?()
    } else if minimized {
      onRestore?()
    }
  }

  func setOverlay(minimized: Bool, secureDesktop: Bool) {
    self.minimized = minimized
    self.secureDesktop = secureDesktop
    overlay.isHidden = !(minimized || secureDesktop)
    if secureDesktop {
      label.stringValue = "远端处于锁屏或 UAC 安全桌面，请切回整屏操作"
      actionButton.title = "切回整屏"
      actionButton.isHidden = false
    } else if minimized {
      label.stringValue = "远端窗口已最小化，点击恢复"
      actionButton.isHidden = true
    }
    needsLayout = true
  }

  func clearComposition() {
    markedText = ""
    markedSelectedRange = NSRange(location: 0, length: 0)
    imePill.isHidden = true
    inputContext?.discardMarkedText()
  }

  func processKeyDownWithIME(_ event: NSEvent) -> IMEKeyOutcome {
    let wasComposing = !markedText.isEmpty
    imeCommittedInPass = nil
    imeMarkedInPass = false
    imeCommandInPass = false
    interpretKeyEvents([event])

    if imeMarkedInPass || !markedText.isEmpty {
      return .handledByIME
    }
    if let committed = imeCommittedInPass, !committed.isEmpty {
      let isPlainSingleAscii = !wasComposing && committed.unicodeScalars.count == 1 &&
        (committed.unicodeScalars.first?.value ?? 0) < 0x80
      if isPlainSingleAscii {
        // Let ordinary single ASCII keys flow as raw key events for full app/shortcut fidelity.
        return .fallbackRawKey
      }
      onCommitText?(committed)
      return .handledByIME
    }
    if wasComposing && imeCommandInPass {
      // Esc / Backspace / Arrow used to dismiss or navigate IME candidates.
      return .handledByIME
    }
    return .fallbackRawKey
  }

  // MARK: - NSTextInputClient

  func insertText(_ string: Any, replacementRange: NSRange) {
    let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    markedText = ""
    markedSelectedRange = NSRange(location: 0, length: 0)
    imePill.isHidden = true
    imeCommittedInPass = text
  }

  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    markedText = text
    markedSelectedRange = selectedRange
    imeMarkedInPass = true
    if text.isEmpty {
      imePill.isHidden = true
    } else {
      imePill.stringValue = "  \(text)  "
      imePill.isHidden = false
      needsLayout = true
    }
  }

  func unmarkText() {
    markedText = ""
    markedSelectedRange = NSRange(location: 0, length: 0)
    imePill.isHidden = true
  }

  func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
  func markedRange() -> NSRange {
    markedText.isEmpty ? NSRange(location: NSNotFound, length: 0)
                       : NSRange(location: 0, length: (markedText as NSString).length)
  }
  func hasMarkedText() -> Bool { !markedText.isEmpty }
  func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
  func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
  func characterIndex(for point: NSPoint) -> Int { NSNotFound }

  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    guard let window else { return .zero }
    let localRect = NSRect(x: 16, y: 36, width: 120, height: 22)
    let winRect = convert(localRect, to: nil)
    return window.convertToScreen(winRect)
  }

  override func doCommand(by selector: Selector) {
    imeCommandInPass = true
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    output.frame = videoRect
    CATransaction.commit()
    overlay.frame = bounds
    label.sizeToFit()
    let centerY = bounds.height / 2
    if actionButton.isHidden {
      label.frame = NSRect(
        x: (bounds.width - label.frame.width) / 2,
        y: centerY - label.frame.height / 2,
        width: label.frame.width,
        height: label.frame.height
      )
    } else {
      label.frame = NSRect(
        x: (bounds.width - label.frame.width) / 2,
        y: centerY + 6,
        width: label.frame.width,
        height: label.frame.height
      )
      actionButton.sizeToFit()
      let bw = max(96, actionButton.frame.width + 16)
      actionButton.frame = NSRect(
        x: (bounds.width - bw) / 2,
        y: centerY - actionButton.frame.height - 8,
        width: bw,
        height: actionButton.frame.height
      )
    }
    if !imePill.isHidden {
      imePill.sizeToFit()
      imePill.frame = NSRect(x: 14, y: 12, width: min(bounds.width - 28, imePill.frame.width + 8), height: 24)
    }
    if bounds.width > 1 && bounds.height > 1, let last = lastImage {
      enqueueImage(last)
    }
  }

  override func mouseEntered(with event: NSEvent) {
    pointerInside = true
    applyCursor()
  }

  override func mouseExited(with event: NSEvent) {
    pointerInside = false
    NSCursor.arrow.set()
  }

  override func cursorUpdate(with event: NSEvent) {
    applyCursor()
  }

  func applyCursor() {
    guard pointerInside, !isOverlayActive, let cursor = chrome?.activeCursor else {
      NSCursor.arrow.set()
      return
    }
    cursor.set()
  }

  var videoRect: NSRect { bounds }

  func localPoint(_ point: NSPoint) -> NSPoint {
    guard let window else { return .zero }
    return convert(window.convertPoint(fromScreen: point), from: nil)
  }

  func display(_ image: CVPixelBuffer) {
    lastImage = image
    pendingRetry?.cancel()
    pendingRetry = nil
    enqueueImage(image)
  }

  private func enqueueImage(_ image: CVPixelBuffer) {
    if output.status == .failed { output.flush() }
    if #available(macOS 11.0, *), output.requiresFlushToResumeDecoding {
      output.flush()
    }
    if !output.isReadyForMoreMediaData {
      output.flush()
    }
    guard output.isReadyForMoreMediaData else {
      let work = DispatchWorkItem { [weak self] in
        guard let self, let last = self.lastImage else { return }
        self.enqueueImage(last)
      }
      pendingRetry = work
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: work)
      return
    }
    var format: CMVideoFormatDescription?
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format) == noErr,
          let format,
          CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
                                                   sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
          let sample else { return }
    if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
      let attachment = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(attachment, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                           Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    output.enqueue(sample)
  }
}
