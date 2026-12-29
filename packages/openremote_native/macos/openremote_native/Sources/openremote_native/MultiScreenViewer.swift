// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import AVFoundation
import FlutterMacOS

final class MultiScreenViewer {
  private final class Tile {
    let texture: RemoteVideoTexture
    let decoder: VideoDecoder
    let decodeLock = NSLock()
    init(_ texture: RemoteVideoTexture, picture: @escaping (CVPixelBuffer) -> Void) {
      self.texture = texture
      decoder = VideoDecoder { image in
        texture.publish(image)
        picture(image)
      }
    }
  }

  private let registry: FlutterTextureRegistry
  private let lock = NSLock()
  private var epoch: UInt32 = 0
  private var tiles: [Int: Tile] = [:]
  private var pendingPackets = PendingVideoPacketBuffer()
  private let pendingDecodeQueue = DispatchQueue(label: "org.openremote.multiscreen.pending-decode", qos: .userInteractive)
  private var pending: [Int: CVPixelBuffer] = [:]
  private var scheduled = false
  private var split = false
  private var layout: [[String: Any]] = []
  private var windows: [Int: ScreenWindow] = [:]
  // In-memory front-to-back order of split ScreenWindows, avoiding per-event
  // `NSApp.orderedWindows` synchronous SkyLight IPC during mouse moves/drags.
  private var zOrder: [Int] = []
  // What draws the split windows besides the main picture's own.
  private var videos: [Int: (video: RemoteNativeVideo, size: CGSize)] = [:]
  private var streamTokens: [Int: String] = [:]
  private var mainIsNative = false
  var sessionID: String = ""
  var unifiedWindows: Bool = false
  var onTokensChanged: (([String: String], UInt32) -> Void)?
  /// The main picture's, which publishes to it by itself. nil: it has none.
  var mainVideo: (() -> RemoteNativeVideo?)?
  /// The session shows its displays in Flutter, or stopped doing so.
  var onMerged: ((Bool) -> Void)?
  var sendInput: (([String: Any]) -> Void)?
  var chrome = DetachedSessionChrome()
  var onClosed: ((Int, UInt32) -> Void)?
  var onViewport: (([String: Any]) -> Void)?
  var canControl = false

  private var slot0Detached: Bool { windows[0] != nil || streamTokens[0] != nil }

  init(registry: FlutterTextureRegistry) { self.registry = registry }

  private var smooth = false

  func setSmooth(_ on: Bool) {
    lock.lock()
    smooth = on
    let current = Array(tiles.values)
    lock.unlock()
    for tile in current { tile.texture.setSmooth(on) }
  }

  /// Reader thread: records upcoming multiscreen epoch before `configure` runs asynchronously on main.
  func notePendingConfigure(_ event: [String: Any]) {
    guard let state = event["multiscreen"] as? [String: Any] else { return }
    let generation = (state["epoch"] as? NSNumber)?.uint32Value ?? 0
    let next = state["tiles"] as? [[String: Any]] ?? []
    let slots = next.compactMap { ($0["slot"] as? NSNumber)?.intValue }.filter { $0 > 0 }
    lock.lock()
    pendingPackets.expectShared(epoch: generation, slots: slots)
    lock.unlock()
  }

  func configure(_ event: [String: Any]) -> [String: Any] {
    guard let state = event["multiscreen"] as? [String: Any] else { return event }
    let generation = (state["epoch"] as? NSNumber)?.uint32Value ?? 0
    let next = state["tiles"] as? [[String: Any]] ?? []
    var toDrain: [(Int, Tile)] = []
    if generation != epoch {
      let sameWindows = generation != 0 && next.map { $0["id"] as? String } == layout.map { $0["id"] as? String }
      if !sameWindows { setSplit(false) }
      lock.lock()
      pending.removeAll()
      let old = tiles
      tiles.removeAll()
      epoch = generation
      layout = next
      if generation == 0 { pendingPackets.clear() }
      for tile in next {
        guard let slot = (tile["slot"] as? NSNumber)?.intValue, slot > 0 else { continue }
        // A resize starts a fresh decoder. Reuse the texture for the same
        // display so its last frame remains visible until the new IDR.
        let texture = (sameWindows ? old[slot]?.texture : nil) ?? RemoteVideoTexture(registry: registry)
        texture.setSmooth(smooth)
        let created = Tile(texture) { [weak self] image in self?.picture(slot, image, epoch: generation) }
        tiles[slot] = created
        if pendingPackets.hasPending(slot: slot, epoch: generation) {
          toDrain.append((slot, created))
        }
      }
      lock.unlock()
      for (slot, tile) in old where tiles[slot]?.texture !== tile.texture { tile.texture.dispose() }
      for (slot, tile) in toDrain {
        pendingDecodeQueue.async { [weak self] in
          self?.drainPending(slot: slot, generation: generation, tile: tile)
        }
      }
      for tile in next {
        if let slot = (tile["slot"] as? NSNumber)?.intValue,
          let width = (tile["width"] as? NSNumber)?.doubleValue,
          let height = (tile["height"] as? NSNumber)?.doubleValue, height > 0 {
          windows[slot]?.canvas.aspect = width / height
        }
      }
    }
    var result = event
    onMerged?(generation != 0 && !slot0Detached)
    result["textures"] = Dictionary(uniqueKeysWithValues: tiles.map { (String($0.key), $0.value.texture.textureId) })
    return result
  }

  @discardableResult func decode(_ packet: Data) -> UInt8? {
    guard packet.count > 5, let rawSlot = packet.first else { return nil }
    let slot = Int(rawSlot)
    let generation = packet.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    lock.lock()
    let tile = generation == epoch ? tiles[slot] : nil
    if tile == nil {
      pendingPackets.enqueue(slot: slot, epoch: generation, packet: packet)
      lock.unlock()
      return nil
    }
    lock.unlock()
    guard let tile else { return nil }
    tile.decodeLock.lock()
    lock.lock()
    let queued = pendingPackets.take(slot: slot, epoch: generation)
    lock.unlock()
    let before = tile.texture.publication
    for earlier in queued {
      tile.decoder.decode(Data(earlier.dropFirst(5)))
    }
    tile.decoder.decode(Data(packet.dropFirst(5)))
    let published = tile.texture.publication != before
    tile.decodeLock.unlock()
    return published ? rawSlot : nil
  }

  private func drainPending(slot: Int, generation: UInt32, tile: Tile) {
    tile.decodeLock.lock()
    lock.lock()
    let stillActive = epoch == generation && tiles[slot] === tile
    let queued = stillActive ? pendingPackets.take(slot: slot, epoch: generation) : []
    lock.unlock()
    for packet in queued {
      tile.decoder.decode(Data(packet.dropFirst(5)))
    }
    tile.decodeLock.unlock()
  }

  func picture(_ slot: Int, _ image: CVPixelBuffer, epoch generation: UInt32? = nil) {
    lock.lock()
    defer { lock.unlock() }
    guard split, generation == nil || generation == epoch else { return }
    if slot == 0, mainIsNative { return }
    if let entry = videos[slot] {
      let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
      videos[slot]?.size = size
      entry.video.enqueue(.init(image: image, publication: -slot, submitted: {}), sizeChanged: size != entry.size)
      return
    }
    pending[slot] = image
    if !scheduled {
      scheduled = true
      DispatchQueue.main.async { [weak self] in self?.present() }
    }
  }

  private func present() {
    lock.lock()
    let pictures = pending
    pending.removeAll()
    scheduled = false
    lock.unlock()
    for (slot, image) in pictures { windows[slot]?.canvas.display(image) }
  }

  func stats(_ value: [String:Any]) {
    guard (value["epoch"] as? NSNumber)?.uint32Value == epoch else { return }
    for row in value["screens"] as? [[String:Any]] ?? [] {
      guard let id = row["display"] as? String,
            let i = layout.firstIndex(where: { $0["id"] as? String == id }) else { continue }
      windows[i]?.bar.setStats(fps: (row["fps"] as? NSNumber)?.doubleValue ?? 0, latencyMs:nil, decoder:"")
    }
  }

  private func promoteSlot(_ slot: Int) {
    zOrder.removeAll { $0 == slot }
    zOrder.insert(slot, at: 0)
  }

  private func remove(_ slot: Int) {
    zOrder.removeAll { $0 == slot }
    guard let window = windows.removeValue(forKey:slot) else { return }
    window.delegate = nil
    window.canvas.dropVideo()
    window.close()
    lock.lock()
    let video = videos.removeValue(forKey:slot)
    if slot == 0 { mainIsNative = false }
    lock.unlock()
    video?.video.clear(stop:true)
  }

  private func unregisterUnifiedSlot(_ slot: Int) {
    if let token = streamTokens.removeValue(forKey: slot) {
      NativeVideoRegistry.shared.unregister(token)
    }
    lock.lock()
    let video = videos.removeValue(forKey: slot)
    if slot == 0 { mainIsNative = false }
    lock.unlock()
    video?.video.clear(stop: true)
  }

  private func emitTokens() {
    let payload = Dictionary(uniqueKeysWithValues: streamTokens.map { (String($0.key), $0.value) })
    onTokensChanged?(payload, epoch)
  }

  private func forwardUnifiedInput(slot: Int, displayID: String, command: [String: Any]) {
    guard canControl else { return }
    var event = command
    let kind = command["kind"] as? String ?? ""
    let atPointer = command["atPointer"] as? Bool == true
    if kind != "move-relative" && !atPointer &&
       (kind == "move" || kind == "click" || kind == "wheel") {
      event["targetDisplay"] = displayID
      event["multiScreenEpoch"] = epoch
    }
    sendInput?(event)
  }

  func setSplit(_ show: Bool, options:[String:Any] = [:]) {
    let show = show && !layout.isEmpty
    lock.lock()
    let changed = split != show
    split = show
    pending.removeAll()
    lock.unlock()
    guard changed || show else { return }
    if !show {
      for window in windows.values {
        window.delegate = nil
        window.canvas.dropVideo()
        window.close()
      }
      windows.removeAll()
      let hadTokens = !streamTokens.isEmpty
      for token in streamTokens.values {
        NativeVideoRegistry.shared.unregister(token)
      }
      streamTokens.removeAll()
      zOrder.removeAll()
      lock.lock()
      let ended = videos
      videos.removeAll()
      mainIsNative = false
      lock.unlock()
      for (video, _) in ended.values { video.clear(stop: true) }
      if hadTokens { emitTokens() }
      onMerged?(epoch != 0)
      if canControl { sendInput?(["kind": "release"]) }
      return
    }
    let wanted = Set(options["slots"] as? [Int] ?? [])
    let names = options["titles"] as? [String:String] ?? [:]
    if unifiedWindows {
      for slot in Array(streamTokens.keys) where !wanted.contains(slot) {
        unregisterUnifiedSlot(slot)
      }
      let main = mainVideo?()
      for (index, tile) in layout.enumerated() {
        guard let slot = (tile["slot"] as? NSNumber)?.intValue, wanted.contains(slot), streamTokens[slot] == nil,
              let id = tile["id"] as? String else { continue }
        let name = names[String(slot)] ?? "屏幕 \(index + 1)"
        let video: RemoteNativeVideo?
        if slot == 0 {
          video = main
          lock.lock()
          mainIsNative = video != nil
          lock.unlock()
        } else {
          let created = RemoteNativeVideo()
          video = created
          if let created {
            lock.lock()
            videos[slot] = (created, .zero)
            lock.unlock()
            created.unavailable = { [weak self] in self?.videoFailed(slot) }
          }
        }
        let token = NativeVideoRegistry.shared.register(
          sessionID: sessionID,
          kind: "display",
          slot: slot,
          epoch: epoch,
          video: video,
          chrome: chrome,
          displayID: id,
          title: name,
          sendInput: { [weak self] command in
            self?.forwardUnifiedInput(slot: slot, displayID: id, command: command)
          },
          reportMetrics: { [weak self] width, height, scale in
            guard let self else { return }
            self.onViewport?([
              "kind": "multiscreen-viewport",
              "display": id,
              "slot": slot,
              "epoch": self.epoch,
              "width": width,
              "height": height,
              "scale": scale,
            ])
          },
          onUserClosed: { [weak self] in
            guard let self, self.streamTokens[slot] != nil else { return }
            self.unregisterUnifiedSlot(slot)
            self.emitTokens()
            self.onClosed?(slot, self.epoch)
          }
        )
        streamTokens[slot] = token
        if slot > 0, let image = tiles[slot]?.texture.copyPixelBuffer()?.takeRetainedValue() {
          picture(slot, image)
        }
      }
      emitTokens()
      onMerged?(!wanted.contains(0))
      return
    }
    for slot in Array(windows.keys) where !wanted.contains(slot) { remove(slot) }
    let numbers = options["numbers"] as? [String:Int] ?? [:]
    let tiled = options["tile"] as? Bool == true
    let main = mainVideo?()
    let area = NSScreen.main?.visibleFrame ?? NSRect(x: 80, y: 80, width: 1280, height: 760)
    let gap: CGFloat = 16
    let cols = min(max(layout.count, 1), 2)
    let rows = (layout.count + cols - 1) / cols
    let cellWidth = max(360, (area.width - gap * CGFloat(cols + 1)) / CGFloat(cols))
    let cellHeight = max(240, (area.height - gap * CGFloat(rows + 1)) / CGFloat(rows))
    for (index, tile) in layout.enumerated() {
      guard let slot = (tile["slot"] as? NSNumber)?.intValue, wanted.contains(slot), windows[slot] == nil,
            let id = tile["id"] as? String,
            let width = (tile["width"] as? NSNumber)?.doubleValue,
            let height = (tile["height"] as? NSNumber)?.doubleValue, height > 0 else { continue }
      let name = names[String(slot)] ?? "屏幕 \(index+1)"
      let aspect = width / height
      let titleBar = DetachedToolbar.height
      let maxW = min(880, cellWidth)
      let maxH = max(180, cellHeight - titleBar)
      let contentW = min(maxW, maxH * aspect)
      let contentH = contentW / aspect
      let col = index % cols
      let row = index / cols
      let x = area.minX + gap + CGFloat(col) * (cellWidth + gap) + (cellWidth - contentW) / 2
      let top = area.maxY - gap - CGFloat(row) * (cellHeight + gap)
      let frameH = contentH + titleBar
      let y = top - frameH - (cellHeight - frameH) / 2
      let window = ScreenWindow(name: name, aspect: aspect, slot: slot, contentSize: NSSize(width: contentW, height: contentH), chrome: chrome)
      window.onInput = { [weak self] command, source, point in self?.input(command, source: source, point: point) }
      window.onFront = { [weak self] in self?.promoteSlot(slot) }
      window.onClose = { [weak self, weak window] in
        DispatchQueue.main.async {
          guard let self, let window, self.windows[slot] === window else { return }
          self.remove(slot)
          self.onClosed?(slot, self.epoch)
        }
      }
      window.bar.onReturnFullscreen = { [weak window] in window?.performClose(nil) }
      window.onViewport = { [weak self] width, height, scale in
        guard let self else { return }
        self.onViewport?(["kind": "multiscreen-viewport", "display": id, "slot": slot, "epoch": self.epoch,
                           "width": width, "height": height, "scale": scale])
      }
      windows[slot] = window
      // Without Metal for the main picture there is none for the others.
      if let video = slot == 0 ? main : main.flatMap({ _ in RemoteNativeVideo() }) {
        lock.lock()
        if slot == 0 { mainIsNative = true } else { videos[slot] = (video, .zero) }
        lock.unlock()
        if slot != 0 { video.unavailable = { [weak self] in self?.videoFailed(slot) } }
        window.canvas.show(video)
      }
      window.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
      chrome.install(window,window.bar,title:name,identity:"display-\(numbers[String(slot)] ?? index+1)",
                     monitor: tiled ? wanted.sorted().firstIndex(of:slot) : nil)
      window.orderFront(nil)
      promoteSlot(slot)
      window.reportViewport()
      if let image = tiles[slot]?.texture.copyPixelBuffer()?.takeRetainedValue() { picture(slot, image) }
    }
    if let front = windows[0] ?? windows.values.first {
      front.makeKeyAndOrderFront(nil)
      promoteSlot(front.slot)
    }
    onMerged?(!wanted.contains(0))
  }

  /// Main thread: Metal failed, the window draws decoded pictures itself.
  func videoFailed(_ slot: Int) {
    lock.lock()
    if slot == 0 { mainIsNative = false }
    let ended = videos.removeValue(forKey: slot)
    lock.unlock()
    windows[slot]?.canvas.dropVideo()
    ended?.video.clear(stop: true)
    if let image = tiles[slot]?.texture.copyPixelBuffer()?.takeRetainedValue() { picture(slot, image) }
  }

  private func input(_ command: [String: Any], source: ScreenWindow, point: NSPoint?) {
    guard canControl else { return }
    guard let point else { sendInput?(command); return }
    let target = zOrder.compactMap { windows[$0] }.first { candidate in
      candidate.isVisible && candidate.canvas.videoRect.contains(candidate.canvas.localPoint(point))
    } ?? source
    let rect = target.canvas.videoRect
    guard rect.width > 0, rect.height > 0,
          let tile = layout.first(where: { ($0["slot"] as? NSNumber)?.intValue == target.slot }),
          let id = tile["id"] as? String else { return }
    let local = target.canvas.localPoint(point)
    if !rect.contains(local), command["kind"] as? String == "click", command["down"] as? Bool == true { return }
    var event = command
    event["targetDisplay"] = id
    event["multiScreenEpoch"] = epoch
    event["x"] = min(1, max(0, (local.x - rect.minX) / rect.width))
    event["y"] = min(1, max(0, (rect.maxY - local.y) / rect.height))
    sendInput?(event)
  }

  func close() { _ = configure(["multiscreen": [String: Any]()]) }
}

private final class ScreenWindow: NSWindow, NSWindowDelegate {
  let slot: Int
  let bar = DetachedToolbar(frame:.zero)
  let canvas: ScreenCanvas
  var onInput: (([String: Any], ScreenWindow, NSPoint?) -> Void)?
  var onFront: (() -> Void)?
  var onClose: (() -> Void)?
  var onViewport: ((Double, Double, Double) -> Void)?
  private var keys: Set<UInt16> = []
  private var remotePointerDown = false

  init(name: String, aspect: Double, slot: Int, contentSize: NSSize? = nil, chrome: DetachedSessionChrome) {
    self.slot = slot
    canvas = ScreenCanvas(aspect: aspect, chrome: chrome)
    let size = contentSize ?? {
      let width = min(880, 600 * aspect)
      return NSSize(width: width, height: width / aspect)
    }()
    super.init(contentRect: NSRect(origin: .zero, size: size),
               styleMask: [.titled, .closable, .miniaturizable, .resizable],
               backing: .buffered, defer: false)
    title = name
    contentView = DetachedContainer(toolbar:bar,canvas:canvas)
    acceptsMouseMovedEvents = true
    isReleasedWhenClosed = false
    collectionBehavior = .fullScreenPrimary
    delegate = self
  }

  func windowDidMove(_ notification: Notification) { bar.moved() }
  func windowDidBecomeKey(_ notification: Notification) { onFront?() }
  func windowDidBecomeMain(_ notification: Notification) { onFront?() }
  func windowWillClose(_ notification: Notification) { onClose?() }
  func windowDidResize(_ notification: Notification) { reportViewport() }
  func windowDidChangeBackingProperties(_ notification: Notification) { reportViewport() }

  func reportViewport() {
    let size = canvas.bounds.size
    if size.width > 0, size.height > 0 { onViewport?(size.width, size.height, backingScaleFactor) }
  }

  func windowDidResignKey(_ notification: Notification) {
    remotePointerDown = false
    for key in keys { sendKey(key, down: false) }
    keys.removeAll()
  }

  private func sendKey(_ code: UInt16, down: Bool) {
    if let name = InputInjector.keyCodes.first(where: { $0.value == code })?.key {
      onInput?(["kind": "key", "key": name, "down": down], self, nil)
    }
  }

  private func mouseButton(_ event: NSEvent) -> Int {
    [0, 2, 1, 3, 4][min(4, max(0, event.buttonNumber))]
  }

  override func sendEvent(_ event: NSEvent) {
    if bar.routePanelEvent(event) { return }
    let point = convertPoint(toScreen: event.locationInWindow)
    let hit = canvas.bounds.contains(canvas.localPoint(point))
    switch event.type {
    case .keyDown, .keyUp:
      let down = event.type == .keyDown
      if down { keys.insert(event.keyCode) } else { keys.remove(event.keyCode) }
      sendKey(event.keyCode, down: down)
    case .flagsChanged:
      let down = !keys.contains(event.keyCode)
      if down { keys.insert(event.keyCode) } else { keys.remove(event.keyCode) }
      sendKey(event.keyCode, down: down)
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      if hit || (event.type != .mouseMoved && remotePointerDown) { onInput?(["kind": "move"], self, point) }
      super.sendEvent(event)
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      super.sendEvent(event)
      if hit {
        remotePointerDown = true
        onInput?(["kind": "click", "button": mouseButton(event), "down": true], self, point)
      }
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      if remotePointerDown || hit {
        onInput?(["kind": "click", "button": mouseButton(event), "down": false], self, point)
      }
      if NSEvent.pressedMouseButtons == 0 { remotePointerDown = false }
      super.sendEvent(event)
    case .scrollWheel:
      if hit {
        onInput?(["kind": "wheel", "dx": Int(-event.scrollingDeltaX).clampedScroll,
                 "dy": Int(-event.scrollingDeltaY).clampedScroll], self, point)
      }
    default: super.sendEvent(event)
    }
  }
}

private extension Int {
  var clampedScroll: Int { Swift.min(1200, Swift.max(-1200, self)) }
}

private final class ScreenCanvas: NSView {
  private let output = AVSampleBufferDisplayLayer()  // Without Metal.
  private var surface: NativeVideoSurface?
  private weak var chrome: DetachedSessionChrome?
  private var pointerInside = false
  var aspect: Double { didSet { needsLayout = true } }

  init(aspect: Double, chrome: DetachedSessionChrome) {
    self.aspect = aspect
    self.chrome = chrome
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    output.videoGravity = .resizeAspect
    layer?.addSublayer(output)
    addTrackingArea(NSTrackingArea(
      rect: .zero,
      options: [.cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self,
      userInfo: nil
    ))
    chrome.addCursorListener(self) { [weak self] in self?.applyCursor() }
  }

  deinit { chrome?.removeCursorListener(self) }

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
    guard pointerInside, let cursor = chrome?.activeCursor else {
      NSCursor.arrow.set()
      return
    }
    cursor.set()
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    output.frame = bounds
    surface?.frame = videoRect
  }

  func show(_ video: RemoteNativeVideo) {
    let surface = NativeVideoSurface(video: video)
    self.surface = surface
    surface.frame = videoRect
    addSubview(surface)
  }

  func dropVideo() {
    surface?.resign()
    surface?.removeFromSuperview()
    surface = nil
  }

  var videoRect: NSRect {
    let width = min(bounds.width, bounds.height * aspect)
    let height = width / aspect
    let rect = NSRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
    guard surface != nil, let window else { return rect }
    let pixels = VideoPixelAlignment.rect(window.convertToBacking(convert(rect, to: nil)))
    return convert(window.convertFromBacking(pixels), from: nil)
  }

  func localPoint(_ point: NSPoint) -> NSPoint {
    guard let window else { return .zero }
    return convert(window.convertPoint(fromScreen: point), from: nil)
  }

  func display(_ image: CVPixelBuffer) {
    if output.status == .failed { output.flush() }
    guard output.isReadyForMoreMediaData else { return }
    var format: CMVideoFormatDescription?
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                       formatDescriptionOut: &format) == noErr, let format,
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
