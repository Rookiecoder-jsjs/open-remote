// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AVFoundation
import Cocoa
import ObjectiveC
import FlutterMacOS
import SystemConfiguration

/// macOS side of openremote_native.
///
/// `enableBackdrop` makes the window and the Flutter view transparent and
/// inserts a native material view underneath:
/// * macOS 26+: `NSGlassEffectView` (Liquid Glass)
/// * macOS 15 and earlier: `NSVisualEffectView` with the sidebar material.
/// Flutter keeps painting content opaquely; only the pixels it leaves
/// transparent (sidebar, title bar) show the material.
public class OpenRemoteNativePlugin: NSObject, FlutterPlugin {
  private let messengerId: ObjectIdentifier
  private weak var flutterView: NSView?
  private weak var ownedWindow: NSWindow?
  private var ownedHelperPids = Set<Int32>()
  private var backdrop: NSView?
  private var backdropBarHeight: CGFloat = 0
  private var blurPanels: [BlurBackdropView] = []
  private var pendingBlurSpecs: [BlurPanelSpec] = []
  private var blurRetryWork: DispatchWorkItem?
  private let cursorTracker = RemoteCursorTracker()

  init(registrar: FlutterPluginRegistrar) {
    self.messengerId = ObjectIdentifier(registrar.messenger as AnyObject)
    self.flutterView = registrar.view
    self.ownedWindow = registrar.view?.window
  }

  public static func bind(controller: FlutterViewController) {
    let targetId = ObjectIdentifier(controller.engine.binaryMessenger as AnyObject)
    var matched = false
    for instance in instances.allObjects
    where instance.messengerId == targetId || instance.flutterView === controller.view {
      instance.flutterView = controller.view
      instance.ownedWindow = controller.view.window
      matched = true
    }
    if !matched, let recent = lastRegistered {
      recent.flutterView = controller.view
      recent.ownedWindow = controller.view.window
    }
    lastRegistered = nil
  }

  private func terminateOwnedHelpers() {
    let pids = ownedHelperPids
    ownedHelperPids.removeAll()
    for pid in pids where pid > 0 {
      kill(pid, SIGTERM)
    }
  }

  private var resolvedWindow: NSWindow? {
    if let w = flutterView?.window {
      ownedWindow = w
      return w
    }
    return ownedWindow
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    MainThreadWatchdog.shared.start()
    let channel = FlutterMethodChannel(name: "openremote_native", binaryMessenger: registrar.messenger)
    let instance = OpenRemoteNativePlugin(registrar: registrar)
    instance.channel = channel
    registrar.addMethodCallDelegate(instance, channel: channel)
    instances.add(instance)
    lastRegistered = instance
    instance.remote = RemoteChannel(registrar: registrar)
    instance.keyboard = KeyboardHookChannel(registrar: registrar)
    instance.pointerLock = PointerLockChannel(registrar: registrar) { [weak instance] in
      (instance?.window, instance?.flutterView)
    }
    instance.windowDrag.onEnded = { [weak instance] in
      instance?.channel?.invokeMethod("windowDragEnded", arguments: nil)
    }
    registrar.register(
      TerminalWebViewFactory(messenger: registrar.messenger),
      withId: "openremote/terminal_webview"
    )
    // Closing a session window leaves its engine running: end the window's
    // remote sessions with it, or they would stay connected unseen.
    instance.closeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: nil, queue: .main
    ) { [weak instance] note in
      guard let instance, let window = note.object as? NSWindow,
            let owned = instance.resolvedWindow, window === owned else { return }
      instance.clearBlurPanels()
      instance.pointerLock?.releaseAll(reason: "closed")
      instance.remote?.handleWindowWillClose()
      instance.remote?.stopViewers()
      instance.terminateOwnedHelpers()
      instance.channel?.invokeMethod("windowClosing", arguments: nil)
    }
    // Full screen in or out: the session hides its bar for a floating ball.
    instance.fullScreenObservers = [
      (NSWindow.willEnterFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false),
    ].map { name, entering in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak instance] note in
        guard let instance, let window = note.object as? NSWindow,
              let owned = instance.resolvedWindow, window === owned else { return }
        if instance.backdropBarHeight > 0 {
          instance.backdrop?.isHidden = entering
        }
        instance.channel?.invokeMethod("fullScreen", arguments: entering)
      }
    }
    installEditShortcuts()
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    clearBlurPanels()
    cleanupObservers()
    cursorTracker.detach()
    _ = setExternalFileDrop(enabled: false)
    sessionFullScreenDelegate?.stop()
    sessionFullScreenDelegate = nil
    remote?.shutdown()
    remote = nil
    terminateOwnedHelpers()
    pointerLock?.shutdown()
    pointerLock = nil
    keyboard?.shutdown()
    keyboard = nil
  }

  deinit {
    terminateOwnedHelpers()
    cleanupObservers()
  }

  private func cleanupObservers() {
    if let closeObserver {
      NotificationCenter.default.removeObserver(closeObserver)
      self.closeObserver = nil
    }
    for observer in fullScreenObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    fullScreenObservers.removeAll()
    for observer in layoutObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    layoutObservers.removeAll()
    if let eventLog {
      NSEvent.removeMonitor(eventLog)
      self.eventLog = nil
    }
    if let keyLog {
      NSEvent.removeMonitor(keyLog)
      self.keyLog = nil
    }
  }

  private var channel: FlutterMethodChannel?
  private var remote: RemoteChannel?
  private var keyboard: KeyboardHookChannel?
  private var pointerLock: PointerLockChannel?
  private var closeObserver: NSObjectProtocol?
  private var fullScreenObservers: [NSObjectProtocol] = []
  private static var dropBridgeKey: UInt8 = 0
  private static var dropHandlersInstalled = false
  /// One instance per Flutter engine (main window, session windows).
  private static let instances = NSHashTable<OpenRemoteNativePlugin>.weakObjects()
  private static weak var lastRegistered: OpenRemoteNativePlugin?
  private static var editShortcutMonitor: Any?
  private var sessionFullScreenDelegate: SessionFullScreenDelegate?

  public static var hasActiveRemoteSessions: Bool {
    instances.allObjects.contains { $0.remote?.hasActiveSessions == true }
  }

  public static var hasRemoteSessionsToClose: Bool {
    RemoteMicrophoneInputRoute.shared.hasPendingRestore ||
      instances.allObjects.contains { $0.remote?.hasSessionsToClose == true }
  }

  public static func stopRemoteSessionsForQuit() {
    MacAWDL.shared.stop()
    RemoteChannel.isQuitting = true
    for instance in instances.allObjects {
      instance.pointerLock?.releaseAll(reason: "closed", notifyDart: false)
      instance.remote?.stopSessions()
      instance.terminateOwnedHelpers()
    }
  }

  public static var awdlPreferences: [String: Any] {
    ["pauseAWDL": MacAWDL.shared.enabled, "awdlExplained": MacAWDL.shared.explained,
     "awdlHelper": AWDLHelper.installation.rawValue]
  }

  public static func configureAWDL(enabled: Bool, removing: Bool, prompt: String,
    done: @escaping (Result<Void, Error>) -> Void) {
    MacAWDL.shared.configure(enabled: enabled, removing: removing, prompt: prompt, done: done)
  }

  /// ⌘V/⌘C/⌘X/⌘A/⌘Z/⇧⌘Z in Flutter text fields.
  ///
  /// With a text field focused, AppKit receives these but they did not reach
  /// Flutter's keyboard pipeline here (an input method such as Doubao sits
  /// in between), so paste and select-all did nothing. Take them before
  /// AppKit dispatches them and ask that window's engine to run the edit on
  /// its focused field (`editShortcut` → OpenRemoteNative on the Dart side).
  private static func installEditShortcuts() {
    guard editShortcutMonitor == nil else { return }
    editShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      guard flags.contains(.command), flags.isDisjoint(with: [.control, .option]),
        let key = event.charactersIgnoringModifiers?.lowercased(),
        let window = event.window, let responder = window.firstResponder,
        String(describing: type(of: responder)) == "FlutterTextInputPlugin",
        let target = instances.allObjects.first(where: { $0.window === window }),
        let channel = target.channel
      else { return event }
      let shift = flags.contains(.shift)
      let action: String
      switch key {
      case "v" where !shift: action = "paste"
      case "c" where !shift: action = "copy"
      case "x" where !shift: action = "cut"
      case "a" where !shift: action = "selectAll"
      case "z": action = shift ? "redo" : "undo"
      default: return event
      }
      channel.invokeMethod("editShortcut", arguments: action)
      return nil
    }
  }

  private var window: NSWindow? {
    resolvedWindow
      ?? NSApp.windows.first { $0.contentViewController is FlutterViewController }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "diagnosticMic":
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: result("granted")
      case .denied: result("denied")
      case .restricted: result("restricted")
      case .notDetermined: result("prompt")
      @unknown default: result("unknown")
      }
    case "registerHelperPid":
      _ = resolvedWindow
      if let pid = (call.arguments as? NSNumber)?.int32Value, pid > 0 {
        ownedHelperPids.insert(pid)
      }
      result(nil)
    case "unregisterHelperPid":
      if let pid = (call.arguments as? NSNumber)?.int32Value, pid > 0 {
        ownedHelperPids.remove(pid)
      }
      result(nil)
    case "computerName":
      let dynamicName = (SCDynamicStoreCopyComputerName(nil, nil) as String?)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if let dynamicName, !dynamicName.isEmpty {
        result(dynamicName)
      } else {
        let localized = Host.current().localizedName?
          .trimmingCharacters(in: .whitespacesAndNewlines)
        result((localized?.isEmpty == false) ? localized : nil)
      }
    case "terminalFonts":
      let manager = NSFontManager.shared
      result(manager.availableFontFamilies.filter { family in
        guard let font = manager.font(withFamily: family, traits: [], weight: 5, size: 14) else { return false }
        return font.isFixedPitch || manager.traits(of: font).contains(.fixedPitchFontMask)
      }.sorted())
    case "info":
      let v = ProcessInfo.processInfo.operatingSystemVersion
      result(["os": "macos", "major": v.majorVersion, "minor": v.minorVersion, "build": 0])
    case "deviceDetails":
      result(DeviceDetails.read())
    case "setDark":
      applyAppearance(dark: args?["dark"] as? Bool ?? false)
      result(nil)
    case "enableBackdrop":
      let barH = (args?["barHeight"] as? NSNumber)?.doubleValue ?? 0
      result(enableBackdrop(dark: args?["dark"] as? Bool ?? false, barHeight: CGFloat(barH)))
    case "setBlurPanels":
      setBlurPanels(call.arguments as? [[String: Any]] ?? [])
      result(nil)
    case "setRemoteCursor":
      if let typed = args?["bytes"] as? FlutterStandardTypedData {
        let lw = (args?["logicalWidth"] as? NSNumber)?.doubleValue ?? 0
        let lh = (args?["logicalHeight"] as? NSNumber)?.doubleValue ?? 0
        let hx = (args?["hotX"] as? NSNumber)?.doubleValue ?? 0
        let hy = (args?["hotY"] as? NSNumber)?.doubleValue ?? 0
        if let cursor = RemoteCursorCache.shared.cursor(
          png: typed.data, logicalWidth: lw, logicalHeight: lh, hotX: hx, hotY: hy
        ) {
          if let view = flutterView { cursorTracker.attach(to: view) }
          cursorTracker.activeCursor = cursor
          cursor.set()
        } else if cursorTracker.activeCursor != nil {
          cursorTracker.detach()
          NSCursor.arrow.set()
        }
      }
      result(nil)
    case "resetRemoteCursor":
      if cursorTracker.activeCursor != nil {
        cursorTracker.detach()
        NSCursor.arrow.set()
      }
      result(nil)
    case "startDrag":
      windowDrag.start(window)
      result(nil)
    case "minimize":
      window?.miniaturize(nil)
      result(nil)
    case "toggleMaximize":
      window?.zoom(nil)
      result(nil)
    case "toggleFullScreen":
      window?.toggleFullScreen(nil)
      result(nil)
    case "monitorCount": result(NSScreen.screens.count)
    case "isFullScreen":
      result(window?.styleMask.contains(.fullScreen) ?? false)
    case "isMaximized":
      result(window?.isZoomed ?? false)
    case "listInstalledApps":
      InstalledApps.catalog { result($0) }
    case "wallpaperStamp":
      result(Wallpaper.stamp())
    case "wallpaper":
      Wallpaper.jpeg { data, problem in
        DispatchQueue.main.async {
          if let data = data {
            result(FlutterStandardTypedData(bytes: data))
          } else {
            result(FlutterError(code: "unavailable", message: problem, details: nil))
          }
        }
      }
    case "enableKeyLog":
      enableKeyLog()
      result(nil)
    case "hideTitleBar":
      let height = (args?["height"] as? NSNumber)?.doubleValue ?? 0
      let immersiveFullScreen = args?["immersiveFullScreen"] as? Bool == true
      result(hideTitleBar(barHeight: CGFloat(height), immersiveFullScreen: immersiveFullScreen))
    case "configureWindow":
      configureWindow(call.arguments as? [String: Any] ?? [:])
      result(nil)
    case "setWindowTitle":
      if let title = call.arguments as? String {
        window?.title = title
      }
      result(nil)
    case "helperInfo":
      if let url = RemoteHelper.url {
        result(["path": url.path, "environment": RemoteHelper.environment])
      } else {
        result(nil)
      }
    case "revealInFileManager":
      if let path = args?["path"] as? String, !path.isEmpty {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        result(true)
      } else {
        result(false)
      }
    case "pickDirectory":
      let panel = NSOpenPanel()
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      panel.canCreateDirectories = true
      panel.allowsMultipleSelection = false
      if let title = args?["title"] as? String, !title.isEmpty { panel.message = title }
      if let initial = args?["initial"] as? String, !initial.isEmpty {
        panel.directoryURL = URL(fileURLWithPath: initial, isDirectory: true)
      }
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        result(response == .OK ? panel.url?.path : nil)
      }
      if let window {
        panel.beginSheetModal(for: window, completionHandler: finish)
      } else {
        finish(panel.runModal())
      }
    case "enableExternalFileDrop":
      result(setExternalFileDrop(enabled: args?["enabled"] as? Bool == true))
    case "close":
      if sessionFullScreenDelegate != nil { window?.close() } else { window?.performClose(nil) }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func applyAppearance(dark: Bool) {
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window?.appearance = appearance
    for view in blurPanels {
      view.appearance = appearance
    }
  }

  private func enableBackdrop(dark: Bool, barHeight: CGFloat = 0) -> String {
    guard let window = window, let controller = window.contentViewController as? FlutterViewController else {
      return "none"
    }
    applyAppearance(dark: dark)
    installEventLog()

    // Content extends under a transparent title bar.
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.styleMask.insert(.fullSizeContentView)
    // Otherwise the (invisible) title bar strip keeps eating clicks meant for
    // Flutter buttons drawn under it. Flutter's drag areas call startDrag.
    window.isMovable = false

    // Transparent window and Flutter view over a native material.
    window.isOpaque = false
    window.backgroundColor = .clear
    controller.backgroundColor = .clear
    keepClicksInFlutter()

    // The material goes underneath the Flutter view inside Flutter's own
    // wrapper view. The Flutter view itself is never moved: re-parenting it
    // (or adding views to the window frame) cut clicks off from Flutter
    // while hover kept working.
    let (material, name) = Self.makeMaterialView(titleBar: barHeight > 0)
    let wrapper = controller.view
    backdrop?.removeFromSuperview()
    backdropBarHeight = max(0, barHeight)
    if barHeight > 0 {
      material.frame = NSRect(x: 0, y: max(0, wrapper.bounds.height - barHeight),
                              width: wrapper.bounds.width, height: barHeight)
      material.autoresizingMask = [.width, .minYMargin]
      material.isHidden = window.styleMask.contains(.fullScreen)
    } else {
      material.frame = wrapper.bounds
      material.autoresizingMask = [.width, .height]
    }
    wrapper.addSubview(material, positioned: .below, relativeTo: wrapper.subviews.first)
    backdrop = material
    return name
  }

  private struct BlurPanelSpec {
    let rect: CGRect
    let radius: CGFloat
    let corners: CACornerMask
    let opacity: CGFloat
  }

  private final class BlurBackdropView: NSVisualEffectView {
    var targetZPosition: CGFloat = 0
    var panel: BlurPanelSpec?
    override var isFlipped: Bool { true } // Same top-left origin as Flutter.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { false }
    override func layout() {
      super.layout()
      applyShape()
    }

    func applyShape() {
      guard let panel else { return }
      layer?.masksToBounds = true
      // ClipRRect uses circular arcs, not the longer continuous corner curve.
      layer?.cornerCurve = .circular
      layer?.maskedCorners = panel.corners
      layer?.cornerRadius = panel.radius
      layer?.zPosition = targetZPosition
    }
  }

  private func setBlurPanels(_ rawPanels: [[String: Any]]) {
    blurRetryWork?.cancel()
    blurRetryWork = nil
    pendingBlurSpecs = rawPanels.compactMap { item in
      guard let x = (item["x"] as? NSNumber)?.doubleValue,
        let y = (item["y"] as? NSNumber)?.doubleValue,
        let w = (item["width"] as? NSNumber)?.doubleValue,
        let h = (item["height"] as? NSNumber)?.doubleValue,
        w > 0.5, h > 0.5
      else { return nil }
      let radius = max(0, (item["radius"] as? NSNumber)?.doubleValue ?? 12)
      var corners: CACornerMask = []
      if (item["radiusTL"] as? NSNumber)?.doubleValue != 0 { corners.insert(.layerMinXMinYCorner) }
      if (item["radiusTR"] as? NSNumber)?.doubleValue != 0 { corners.insert(.layerMaxXMinYCorner) }
      if (item["radiusBR"] as? NSNumber)?.doubleValue != 0 { corners.insert(.layerMaxXMaxYCorner) }
      if (item["radiusBL"] as? NSNumber)?.doubleValue != 0 { corners.insert(.layerMinXMaxYCorner) }
      let opacity = min(1, max(0, (item["opacity"] as? NSNumber)?.doubleValue ?? 1))
      guard opacity > 0.01 else { return nil }
      return BlurPanelSpec(
        rect: CGRect(x: x, y: y, width: w, height: h),
        radius: CGFloat(radius),
        corners: corners,
        opacity: CGFloat(opacity)
      )
    }
    applyBlurPanels(attempt: 0)
  }

  private func clearBlurPanels() {
    blurRetryWork?.cancel()
    blurRetryWork = nil
    pendingBlurSpecs.removeAll()
    removeAllBlurPanels()
  }

  private func removeAllBlurPanels() {
    guard !blurPanels.isEmpty else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for view in blurPanels {
      view.removeFromSuperview()
    }
    blurPanels.removeAll()
    CATransaction.commit()
  }

  private static func collectPlatformViews(in root: NSView) -> [NSView] {
    var result: [NSView] = []
    var stack: [NSView] = [root]
    while let view = stack.popLast() {
      if view is BlurBackdropView || view.isHidden { continue }
      let name = String(describing: type(of: view))
      if name.contains("FlutterMutatorView") || view is NativeVideoSurface {
        if !view.frame.isEmpty { result.append(view) }
        continue
      }
      stack.append(contentsOf: view.subviews)
    }
    return result
  }

  private func blurHostAndPlatformViews() -> (host: NSView, pvViews: [NSView])? {
    guard let root = flutterView ?? window?.contentViewController?.view ?? window?.contentView else {
      return nil
    }
    let found = Self.collectPlatformViews(in: root)
    if let firstHost = found.first?.superview {
      let siblings = found.filter { $0.superview === firstHost }
      return (firstHost, siblings)
    }
    return nil
  }

  private static func layerIntersects(_ layer: CALayer, in root: CALayer, frameA: CGRect, frameB: CGRect) -> Bool {
    guard !layer.isHidden, layer.opacity > 0 else { return false }
    if !layer.bounds.isEmpty {
      let rect = root.convert(layer.bounds, from: layer)
      if rect.intersects(frameA) || rect.intersects(frameB) {
        return true
      }
    }
    for sub in layer.sublayers ?? [] {
      if layerIntersects(sub, in: root, frameA: frameA, frameB: frameB) {
        return true
      }
    }
    return false
  }

  private static func layerHasContent(_ layer: CALayer) -> Bool {
    guard !layer.isHidden, layer.opacity > 0 else { return false }
    if !layer.bounds.isEmpty { return true }
    return (layer.sublayers ?? []).contains(where: layerHasContent)
  }

  private func applyBlurPanels(attempt: Int) {
    guard !pendingBlurSpecs.isEmpty else {
      removeAllBlurPanels()
      return
    }
    guard let (host, pvViews) = blurHostAndPlatformViews(), !pvViews.isEmpty, let hostLayer = host.layer else {
      removeAllBlurPanels()
      if attempt < 6 {
        scheduleBlurRetry(attempt: attempt)
      }
      return
    }
    let maxPvZ = pvViews.compactMap { $0.layer?.zPosition }.max() ?? 1.0
    let ownLayers = Set(blurPanels.compactMap { $0.layer.map(ObjectIdentifier.init) })
    let pvLayers = Set(pvViews.compactMap { $0.layer.map(ObjectIdentifier.init) })
    // Flutter macOS hosts overlay surfaces inside a zero-bounds container CALayer
    // whose zPosition > maxPvZ (e.g. z=2.0) and whose sublayers hold the actual
    // overlay IOSurface frames. Check recursive sublayer content rather than the
    // container's own bounds.
    let overlayLayers = (hostLayer.sublayers ?? []).filter { layer in
      let id = ObjectIdentifier(layer)
      return !ownLayers.contains(id) &&
        !pvLayers.contains(id) &&
        !layer.isHidden &&
        layer.opacity > 0 &&
        layer.zPosition > maxPvZ
    }
    let minOverlayZ = overlayLayers.map(\.zPosition).min()
    let viewFlipped = host.isFlipped
    let pvUnion = pvViews.reduce(NSRect.null) { $0.union($1.frame) }

    guard let minOverlayZ else {
      if attempt < 8 {
        scheduleBlurRetry(attempt: attempt)
      }
      return
    }
    let blurZ = (maxPvZ + minOverlayZ) * 0.5
    let anyOverlayGeometry = overlayLayers.contains(where: Self.layerHasContent)

    var visible: [(frame: NSRect, panel: BlurPanelSpec)] = []
    var waitingForOverlay = false
    for spec in pendingBlurSpecs {
      let viewFrame = NSRect(
        x: spec.rect.origin.x,
        y: viewFlipped ? spec.rect.origin.y : host.bounds.height - spec.rect.maxY,
        width: spec.rect.width,
        height: spec.rect.height
      )
      guard viewFrame.intersects(pvUnion) else {
        continue
      }
      let altFrame = CGRect(
        x: spec.rect.origin.x,
        y: viewFlipped ? host.bounds.height - spec.rect.maxY : spec.rect.origin.y,
        width: spec.rect.width,
        height: spec.rect.height
      )
      // If Flutter's z=2 container layer exists (even with zero-bounds container
      // whose backing IOSurface is attached internally), place the blur between
      // the video platform view (z=1) and the overlay layer (z=2).
      let covered = !anyOverlayGeometry || overlayLayers.contains {
        Self.layerIntersects($0, in: hostLayer, frameA: viewFrame, frameB: altFrame)
      }
      if covered {
        visible.append((viewFrame, spec))
      } else {
        waitingForOverlay = true
      }
    }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    while blurPanels.count > visible.count {
      blurPanels.removeLast().removeFromSuperview()
    }
    let appearance = window?.appearance
    for (i, item) in visible.enumerated() {
      let effect: BlurBackdropView
      if i < blurPanels.count {
        effect = blurPanels[i]
        if effect.superview !== host {
          host.addSubview(effect, positioned: .above, relativeTo: pvViews.last)
        }
      } else {
        effect = BlurBackdropView(frame: item.frame)
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        host.addSubview(effect, positioned: .above, relativeTo: pvViews.last)
        blurPanels.append(effect)
      }
      effect.appearance = appearance
      effect.panel = item.panel
      effect.targetZPosition = blurZ
      effect.frame = item.frame
      effect.alphaValue = item.panel.opacity
      effect.applyShape()
    }
    CATransaction.commit()

    if waitingForOverlay && attempt < 8 {
      scheduleBlurRetry(attempt: attempt)
    }
  }

  private func scheduleBlurRetry(attempt: Int) {
    let retry = DispatchWorkItem { [weak self] in
      self?.applyBlurPanels(attempt: attempt + 1)
    }
    blurRetryWork = retry
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: retry)
  }

  /// Immersive title bar for an opaque window (e.g. a remote session):
  /// content runs under a transparent title bar with only the traffic
  /// lights left; Flutter's drag areas call startDrag.
  private func hideTitleBar(barHeight: CGFloat, immersiveFullScreen: Bool) -> Bool {
    guard let window = window else { return false }
    if immersiveFullScreen && window.delegate == nil {
      let delegate = SessionFullScreenDelegate(window: window)
      delegate.onRequestClose = { [weak self] in
        self?.channel?.invokeMethod("windowCloseRequested", arguments: nil)
      }
      sessionFullScreenDelegate = delegate
      window.delegate = delegate
    }
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.styleMask.insert(.fullSizeContentView)
    window.isMovable = false
    if #available(macOS 11.0, *) { window.titlebarSeparatorStyle = .none }
    keepClicksInFlutter()
    self.barHeight = barHeight
    if barHeight > 0 && layoutObservers.isEmpty {
      // AppKit lays the title bar out again on these; re-centre each time.
      let names: [Notification.Name] = [
        NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
        NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
      ]
      layoutObservers = names.map {
        NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
          self?.centreTrafficLights()
        }
      }
    }
    centreTrafficLights()
    return true
  }

  /// Height of the Flutter-drawn bar the traffic lights sit in (0 = leave
  /// them where AppKit puts them).
  private var barHeight: CGFloat = 0
  private var layoutObservers: [NSObjectProtocol] = []

  /// Centres the traffic lights in the Flutter bar: the title bar
  /// container stays pinned to the window top (moving it drags AppKit's top
  /// highlight line down with it) and grows to the bar height; the buttons
  /// are centred inside it.
  private func centreTrafficLights() {
    guard let window else { return }
    Self.centreTrafficLights(window, barHeight: barHeight, closeButtonOnly: closeButtonOnly)
  }

  static func centreTrafficLights(_ window: NSWindow, barHeight: CGFloat, closeButtonOnly: Bool = false) {
    guard barHeight > 0, !window.styleMask.contains(.fullScreen),
      let close = window.standardWindowButton(.closeButton),
      let titlebar = close.superview,
      let container = titlebar.superview
    else { return }
    let top = window.frame.height
    container.frame = NSRect(x: container.frame.minX, y: top - barHeight, width: container.frame.width, height: barHeight)
    titlebar.frame = container.bounds
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      guard let button = window.standardWindowButton(kind) else { continue }
      if closeButtonOnly && kind != .closeButton {
        button.isHidden = true
      }
      var frame = button.frame
      frame.origin.y = ((barHeight - frame.height) / 2).rounded()
      button.frame = frame
    }
  }

  private var closeButtonOnly = false

  private let windowDrag = SessionWindowDrag()

  /// A transparent view answers `mouseDownCanMoveWindow` with YES, so once
  /// the Flutter view is clear AppKit treats clicks on it as window drags
  /// and never delivers them. Make Flutter's views say NO.
  private func keepClicksInFlutter() {
    let block: @convention(block) (AnyObject) -> Bool = { _ in false }
    let imp = imp_implementationWithBlock(block)
    let selector = #selector(getter: NSView.mouseDownCanMoveWindow)
    for name in ["FlutterView", "FlutterViewWrapper"] {
      guard let cls = NSClassFromString(name),
        let method = class_getInstanceMethod(NSView.self, selector)
      else { continue }
      if !class_addMethod(cls, selector, imp, method_getTypeEncoding(method)) {
        class_replaceMethod(cls, selector, imp, method_getTypeEncoding(method))
      }
    }
  }
  private var eventLog: Any?
  private var keyLog: Any?

  private func enableKeyLog() {
    guard keyLog == nil else { return }
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("openremote_events.log")
    func write(_ line: String) {
      guard let data = "\(Date()) native \(line)\n".data(using: .utf8) else { return }
      if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
      } else {
        FileManager.default.createFile(atPath: path, contents: data)
      }
    }
    let paste = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] }.first { $0.action == NSSelectorFromString("paste:") }
    write("menu paste item: \(paste.map { "present key=\($0.keyEquivalent) enabled=\($0.isEnabled)" } ?? "missing")")
    keyLog = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
      if event.modifierFlags.contains(.command) {
        let responder = event.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        write("keyDown ⌘\(event.charactersIgnoringModifiers ?? "?") key=\(event.window?.isKeyWindow ?? false) firstResponder=\(responder)")
      }
      return event
    }
  }

  /// OPENREMOTE_DEBUG_EVENTS=1: logs which view AppKit hit-tests for each click.
  private func installEventLog() {
    guard eventLog == nil, ProcessInfo.processInfo.environment["OPENREMOTE_DEBUG_EVENTS"] != nil else { return }
    eventLog = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
      let win = event.window
      let p = event.locationInWindow
      let frameView = win?.contentView?.superview
      let hit = frameView?.hitTest(frameView?.convert(p, from: nil) ?? p)
      var chain: [String] = []
      var v: NSView? = hit
      while let view = v, chain.count < 6 { chain.append(String(describing: type(of: view))); v = view.superview }
      print("[openremote] \(event.type == .leftMouseDown ? "down" : "up") at \(p) key=\(win?.isKeyWindow ?? false) pressed=\(NSEvent.pressedMouseButtons) evButton=\(event.buttonNumber) clicks=\(event.clickCount) first=\(String(describing: win?.firstResponder.map { type(of: $0) })) hit=\(chain.joined(separator: " < "))")
      fflush(stdout)
      return event
    }
  }

  static func makeMaterialView(titleBar: Bool = false) -> (NSView, String) {
    #if compiler(>=6.2)
      // NSGlassEffectView ships with the macOS 26 SDK (Xcode 26 / Swift 6.2).
      if #available(macOS 26.0, *) {
        let glass = NSGlassEffectView()
        glass.cornerRadius = 0
        return (glass, "liquidGlass")
      }
    #endif
    let effect = NSVisualEffectView()
    effect.material = titleBar ? .headerView : .sidebar
    effect.blendingMode = .behindWindow
    effect.state = titleBar ? .active : .followsWindowActiveState
    return (effect, "vibrancy")
  }

  /// The screen a newly configured child window (message center, session,
  /// file transfer) should open on. A new window starts on the primary
  /// display, so using its own screen put popups away from the main window
  /// whenever the app lived on a second display. Prefer the window the user
  /// just clicked in, then the display under the pointer.
  static func anchorScreen(for window: NSWindow) -> NSScreen? {
    for candidate in [NSApp.mainWindow, NSApp.keyWindow] {
      if let candidate, candidate !== window, candidate.isVisible, let screen = candidate.screen {
        return screen
      }
    }
    let mouse = NSEvent.mouseLocation
    return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? window.screen ?? NSScreen.main
  }

  private func configureWindow(_ args: [String: Any]) {
    guard let window = window else { return }
    func num(_ key: String, _ fallback: Double) -> CGFloat {
      CGFloat((args[key] as? NSNumber)?.doubleValue ?? fallback)
    }
    let resizable = (args["resizable"] as? Bool) ?? true
    let closeOnly = (args["closeOnly"] as? Bool) ?? false
    closeButtonOnly = closeOnly
    window.title = args["title"] as? String ?? window.title
    let visible = Self.anchorScreen(for: window)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let size = NSSize(width: min(num("width", 1280), visible.width - 40), height: min(num("height", 800), visible.height - 24))
    if resizable {
      window.styleMask.insert(.resizable)
      window.minSize = NSSize(width: num("minWidth", 640), height: num("minHeight", 400))
      window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    } else {
      window.styleMask.remove(.resizable)
      window.minSize = size
      window.maxSize = size
      window.collectionBehavior.remove(.fullScreenPrimary)
      window.collectionBehavior.insert(.fullScreenNone)
    }
    if closeOnly {
      window.styleMask.remove(.miniaturizable)
      window.standardWindowButton(.miniaturizeButton)?.isHidden = true
      window.standardWindowButton(.zoomButton)?.isHidden = true
    } else {
      window.styleMask.insert(.miniaturizable)
      window.standardWindowButton(.miniaturizeButton)?.isHidden = false
      window.standardWindowButton(.zoomButton)?.isHidden = false
    }
    window.setFrame(
      NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height),
      display: true)
  }

  private final class FileDropBridge: NSObject {
    weak var channel: FlutterMethodChannel?
    init(channel: FlutterMethodChannel?) { self.channel = channel }

    func emit(phase: String, view: NSView, sender: NSDraggingInfo?) {
      guard let channel else { return }
      var x: Double = 0
      var y: Double = 0
      var paths: [String] = []
      if let sender {
        let p = view.convert(sender.draggingLocation, from: nil)
        x = Double(p.x)
        y = Double(view.isFlipped ? p.y : view.bounds.height - p.y)
        let urls = sender.draggingPasteboard.readObjects(
          forClasses: [NSURL.self],
          options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        paths = urls.map(\.path)
      }
      channel.invokeMethod("externalFileDrop", arguments: [
        "phase": phase,
        "x": x,
        "y": y,
        "paths": paths,
      ])
    }
  }

  private func setExternalFileDrop(enabled: Bool) -> Bool {
    guard let view = flutterView else { return false }
    if !enabled {
      objc_setAssociatedObject(view, &Self.dropBridgeKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
      view.unregisterDraggedTypes()
      return true
    }
    Self.installDropHandlers(on: type(of: view))
    let bridge = FileDropBridge(channel: channel)
    objc_setAssociatedObject(view, &Self.dropBridgeKey, bridge, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    view.registerForDraggedTypes([.fileURL])
    return true
  }

  private static func installDropHandlers(on cls: AnyClass) {
    guard !dropHandlersInstalled else { return }
    dropHandlersInstalled = true

    func add(_ sel: Selector, types: String, block: Any) {
      let imp = imp_implementationWithBlock(block)
      let desc = protocol_getMethodDescription(NSDraggingDestination.self, sel, false, true)
      types.withCString { fallback in
        let enc = desc.types.map { UnsafePointer($0) } ?? fallback
        if !class_addMethod(cls, sel, imp, enc) {
          class_replaceMethod(cls, sel, imp, enc)
        }
      }
    }

    func pathsOf(_ sender: NSDraggingInfo) -> [String] {
      let urls = sender.draggingPasteboard.readObjects(
        forClasses: [NSURL.self],
        options: [.urlReadingFileURLsOnly: true]
      ) as? [URL] ?? []
      return urls.map(\.path)
    }

    let enteredBlock: @convention(block) (AnyObject, NSDraggingInfo) -> UInt = { obj, sender in
      guard let view = obj as? NSView,
        let bridge = objc_getAssociatedObject(view, &Self.dropBridgeKey) as? FileDropBridge
      else { return 0 }
      if pathsOf(sender).isEmpty { return 0 }
      bridge.emit(phase: "entered", view: view, sender: sender)
      return NSDragOperation.copy.rawValue
    }
    add(#selector(NSDraggingDestination.draggingEntered(_:)), types: "Q@:@", block: enteredBlock)

    let updatedBlock: @convention(block) (AnyObject, NSDraggingInfo) -> UInt = { obj, sender in
      guard let view = obj as? NSView,
        let bridge = objc_getAssociatedObject(view, &Self.dropBridgeKey) as? FileDropBridge
      else { return 0 }
      if pathsOf(sender).isEmpty { return 0 }
      bridge.emit(phase: "updated", view: view, sender: sender)
      return NSDragOperation.copy.rawValue
    }
    add(#selector(NSDraggingDestination.draggingUpdated(_:)), types: "Q@:@", block: updatedBlock)

    let exitedBlock: @convention(block) (AnyObject, NSDraggingInfo?) -> Void = { obj, sender in
      guard let view = obj as? NSView,
        let bridge = objc_getAssociatedObject(view, &Self.dropBridgeKey) as? FileDropBridge
      else { return }
      bridge.emit(phase: "exited", view: view, sender: sender)
    }
    add(#selector(NSDraggingDestination.draggingExited(_:)), types: "v@:@", block: exitedBlock)

    let performBlock: @convention(block) (AnyObject, NSDraggingInfo) -> Bool = { obj, sender in
      guard let view = obj as? NSView,
        let bridge = objc_getAssociatedObject(view, &Self.dropBridgeKey) as? FileDropBridge
      else { return false }
      let paths = pathsOf(sender)
      guard !paths.isEmpty else { return false }
      bridge.emit(phase: "dropped", view: view, sender: sender)
      return true
    }
    add(#selector(NSDraggingDestination.performDragOperation(_:)), types: "B@:@", block: performBlock)
  }

}

final class SessionWindowDrag {
  var onEnded: (() -> Void)?
  private static var mouseDownMonitor: Any?
  private static weak var lastMouseDownWindow: NSWindow?
  private static var lastMouseDownEvent: NSEvent?
  private static weak var activeMovableWindow: NSWindow?

  private var dragMonitor: Any?
  private var restoreWork: DispatchWorkItem?
  private weak var movableWindow: NSWindow?

  init() {
    if Self.mouseDownMonitor == nil {
      Self.mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
        if let active = Self.activeMovableWindow {
          active.isMovable = false
          Self.activeMovableWindow = nil
        }
        Self.lastMouseDownWindow = event.window
        Self.lastMouseDownEvent = event
        return event
      }
    }
  }

  deinit { cancel() }

  private func cancel() {
    if let dragMonitor {
      NSEvent.removeMonitor(dragMonitor)
      self.dragMonitor = nil
    }
    restoreWork?.cancel()
    restoreWork = nil
    if let win = movableWindow {
      win.isMovable = false
      if Self.activeMovableWindow === win { Self.activeMovableWindow = nil }
      movableWindow = nil
    }
  }

  private func scheduleRestoreMovable(for window: NSWindow) {
    restoreWork?.cancel()
    let work = DispatchWorkItem { [weak self, weak window] in
      guard let self, let window else { return }
      if NSEvent.pressedMouseButtons & 1 != 0 {
        self.scheduleRestoreMovable(for: window)
        return
      }
      if self.movableWindow === window { window.isMovable = false }
      if Self.activeMovableWindow === window { Self.activeMovableWindow = nil }
      if self.movableWindow === window { self.movableWindow = nil }
      self.restoreWork = nil
      self.onEnded?()
    }
    restoreWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
  }

  /// Moves the window with the mouse until the button is released. Temporarily
  /// enables `isMovable` and delegates to AppKit/WindowServer's native
  /// `performDrag(with:)` using the originating mouse-down event so motion runs
  /// in WindowServer without per-event synchronous `setFrameOrigin` IPC or
  /// per-event `NSUserDefaults` frame persistence.
  func start(_ window: NSWindow?) {
    guard let window = window, NSEvent.pressedMouseButtons & 1 == 1 else { return }
    guard !window.styleMask.contains(.fullScreen) else { return }
    cancel()

    let originatingDown: NSEvent? = {
      if Self.lastMouseDownWindow === window, let ev = Self.lastMouseDownEvent {
        return ev
      }
      if let cur = NSApp.currentEvent, cur.window === window {
        if cur.type == .leftMouseDown { return cur }
        if cur.type == .leftMouseDragged {
          return NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: cur.locationInWindow,
            modifierFlags: cur.modifierFlags,
            timestamp: cur.timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: cur.eventNumber,
            clickCount: 1,
            pressure: 1.0
          )
        }
      }
      return nil
    }()

    if let event = originatingDown {
      let wasMovable = window.isMovable
      if !wasMovable {
        window.isMovable = true
        movableWindow = window
        Self.activeMovableWindow = window
      }
      window.performDrag(with: event)
      if NSEvent.pressedMouseButtons & 1 == 0 {
        if !wasMovable {
          window.isMovable = false
          if Self.activeMovableWindow === window { Self.activeMovableWindow = nil }
          movableWindow = nil
        }
        onEnded?()
      } else {
        scheduleRestoreMovable(for: window)
      }
      return
    }

    // Fallback when no originating mouse event is available; consume drag
    // events so Flutter / split windows do not also process them as remote input.
    let startMouse = NSEvent.mouseLocation
    let startOrigin = window.frame.origin
    dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) {
      [weak self, weak window] event in
      guard let self = self, let window = window else { return event }
      if event.type == .leftMouseUp {
        if let monitor = self.dragMonitor { NSEvent.removeMonitor(monitor) }
        self.dragMonitor = nil
        self.onEnded?()
        return event
      }
      let p = NSEvent.mouseLocation
      window.setFrameOrigin(NSPoint(x: startOrigin.x + p.x - startMouse.x, y: startOrigin.y + p.y - startMouse.y))
      return nil
    }
  }

}
