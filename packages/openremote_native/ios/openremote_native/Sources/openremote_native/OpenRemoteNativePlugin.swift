// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AVFoundation
import CoreText
import Flutter
import Metal
import QuartzCore
import UIKit

/// iOS side of openremote_native: OS info and the system tab bar as a platform
/// view (`openremote_native/tabbar`). On iOS 26 a plain `UITabBar` renders with
/// Liquid Glass; earlier versions get the classic bar.
public class OpenRemoteNativePlugin: NSObject, FlutterPlugin {
  static let preferredRefreshRateDidChangeNotification = Notification.Name(
    "OpenRemotePreferredRefreshRateDidChange"
  )
  private static let liveRateLock = NSLock()
  private static var _preferredSessionHz: Float = 0
  private static var _liveRefreshHz: Double = 0
  private static var _liveRefreshAtNs: UInt64 = 0

  static var preferredSessionHz: Float {
    get {
      liveRateLock.lock()
      defer { liveRateLock.unlock() }
      return _preferredSessionHz
    }
    set {
      liveRateLock.lock()
      _preferredSessionHz = newValue
      liveRateLock.unlock()
    }
  }

  static func recordLiveRefreshHz(_ hz: Double) {
    guard hz.isFinite, hz >= 10, hz <= 500 else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    liveRateLock.lock()
    _liveRefreshHz = hz
    _liveRefreshAtNs = now
    liveRateLock.unlock()
  }

  static func clearLiveRefreshHz() {
    liveRateLock.lock()
    _liveRefreshHz = 0
    _liveRefreshAtNs = 0
    liveRateLock.unlock()
  }

  static func currentLiveRefreshHz() -> Double? {
    let now = DispatchTime.now().uptimeNanoseconds
    liveRateLock.lock()
    let hz = _liveRefreshHz
    let at = _liveRefreshAtNs
    liveRateLock.unlock()
    guard hz > 0, at > 0, now >= at, now - at <= 2_000_000_000 else { return nil }
    return hz
  }

  private var channel: FlutterMethodChannel?
  private var remote: RemoteChannel?
  private var glassBarButtons = false
  private var refreshLink: CADisplayLink?
  private var requestedHz: Float = 0
  private var lastLoggedRefreshRequest: (Float, Float)?
  private var lastRefreshTickTimestamp: CFTimeInterval = 0
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var cutoutObservers: [NSObjectProtocol] = []
  private var lastCutout: [String: Double]?
  private var observingOrientation = false

  public static func register(with registrar: FlutterPluginRegistrar) {
    MainThreadWatchdog.shared.start()
    let channel = FlutterMethodChannel(name: "openremote_native", binaryMessenger: registrar.messenger())
    let instance = OpenRemoteNativePlugin()
    instance.channel = channel
    instance.remote = RemoteChannel(registrar: registrar)
    registrar.addMethodCallDelegate(instance, channel: channel)
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      registrar.register(GlassBarButtonFactory(messenger: registrar.messenger()), withId: "openremote_native/bar_button")
      registrar.register(NativeSwitchFactory(messenger: registrar.messenger()), withId: "openremote_native/switch")
      instance.glassBarButtons = true
    }
    #endif
    registrar.register(TabBarFactory(messenger: registrar.messenger()), withId: "openremote_native/tabbar")
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "diagnosticMic":
      switch AVCaptureDevice.authorizationStatus(for: .audio) {
      case .authorized: result("granted")
      case .denied: result("denied")
      case .restricted: result("restricted")
      case .notDetermined: result("prompt")
      @unknown default: result("unknown")
      }
    case "logDirectory": result(MainThreadWatchdog.directory.path)
    case "terminalFonts":
      result(UIFont.familyNames.filter { family in
        UIFont.fontNames(forFamilyName: family).contains { name in
          UIFont(name: name, size: 14)?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true
        }
      }.sorted())
    case "info":
      let v = ProcessInfo.processInfo.operatingSystemVersion
      result(["os": "ios", "major": v.majorVersion, "minor": v.minorVersion, "build": 0, "glassBarButtons": glassBarButtons])
    case "computerName":
      // The simulator shares the Mac's hostname. Use the mobile device model.
      #if targetEnvironment(simulator)
        result(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? UIDevice.current.model)
      #else
        result(UIDevice.current.model)
      #endif
    case "deviceDetails":
      let process = ProcessInfo.processInfo
      let v = process.operatingSystemVersion
      var details: [String: Any] = ["osVersion": "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"]
      #if !targetEnvironment(simulator)
      details["memoryBytes"] = Int64(process.physicalMemory)
      if let gpu = MTLCreateSystemDefaultDevice() { details["gpu"] = gpu.name }
      #endif
      result(details)
    case "setDark", "enableBackdrop", "startDrag":
      // Window backdrops are a desktop feature; ORNativeTabBar tracks app
      // light/dark appearance directly via its own platform view channel.
      result(call.method == "enableBackdrop" ? "none" : nil)
    case "maxRefreshRate":
      result(Double(Self.activeMaxRefreshRate()))
    case "preferRefreshRate":
      let hz = ((call.arguments as? [String: Any])?["hz"] as? NSNumber)?.floatValue ?? 0
      result(Double(applyRefreshRate(hz)))
    case "displayCutoutInsets":
      installCutoutObservers()
      let insets = Self.displayCutoutInsets()
      lastCutout = insets
      result(insets)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Single-side physical display cutout insets (Dynamic Island / notch only,
  /// never the symmetric opposite-side inset or bottom home indicator).
  private static func displayCutoutInsets() -> [String: Double] {
    guard UIDevice.current.userInterfaceIdiom != .pad else {
      return ["left": 0, "top": 0, "right": 0, "bottom": 0]
    }
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    guard let scene else {
      return ["left": 0, "top": 0, "right": 0, "bottom": 0]
    }
    let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
    let safe = window?.safeAreaInsets ?? .zero
    let orientation: UIInterfaceOrientation
    if #available(iOS 16.0, *) {
      orientation = scene.effectiveGeometry.interfaceOrientation
    } else {
      orientation = scene.interfaceOrientation
    }
    let windowLandscape = (window?.bounds.width ?? 0) > (window?.bounds.height ?? 0)
    var left = 0.0
    var top = 0.0
    var right = 0.0
    switch orientation {
    case .landscapeRight:
      // Home bar on right => top of device (Dynamic Island / notch) on left.
      left = Double(safe.left)
    case .landscapeLeft:
      // Home bar on left => top of device (Dynamic Island / notch) on right.
      right = Double(safe.right)
    case .portrait:
      // Ignore plain 20-24 pt status bars and transient mid-rotation frames.
      if !windowLandscape && safe.top > 28 { top = Double(safe.top) }
    default:
      break
    }
    return ["left": left, "top": top, "right": right, "bottom": 0]
  }

  private func installCutoutObservers() {
    guard cutoutObservers.isEmpty else { return }
    if !observingOrientation {
      observingOrientation = true
      UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }
    let center = NotificationCenter.default
    let notify = { [weak self] (_: Notification) in
      // UIWindowScene.interfaceOrientation can settle one runloop turn after
      // UIDevice.orientationDidChangeNotification (especially on 180° flips).
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
        guard let self else { return }
        let next = Self.displayCutoutInsets()
        if self.lastCutout != next {
          self.lastCutout = next
          self.channel?.invokeMethod("displayCutoutInsetsChanged", arguments: next)
        }
      }
    }
    cutoutObservers.append(
      center.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main, using: notify)
    )
    cutoutObservers.append(
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main, using: notify)
    )
  }

  private static func activeMaxRefreshRate() -> Int {
    let sceneRate = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first(where: { $0.activationState == .foregroundActive })?
      .screen.maximumFramesPerSecond
    return sceneRate ?? UIScreen.main.maximumFramesPerSecond
  }

  /// Keeps ProMotion OLED panels at 120 Hz during active high-FPS remote
  /// sessions (iOS otherwise idles CAMetalLayer / Flutter presentation at 60 Hz
  /// when untouched). Stops cleanly when [hz] <= 60 or the app backgrounds.
  private func applyRefreshRate(_ hz: Float) -> Float {
    requestedHz = hz
    Self.preferredSessionHz = hz
    NotificationCenter.default.post(name: Self.preferredRefreshRateDidChangeNotification, object: nil)
    installLifecycleObservers()
    let maxHz = Float(Self.activeMaxRefreshRate())
    let applied: Float
    if hz <= 60 || maxHz <= 60 {
      stopRefreshLink()
      applied = hz > 0 ? min(hz, maxHz) : 0
    } else {
      let target = min(hz, maxHz)
      startRefreshLink(target: target, maxHz: maxHz)
      applied = target
    }
    if lastLoggedRefreshRequest?.0 != hz || lastLoggedRefreshRequest?.1 != applied {
      lastLoggedRefreshRequest = (hz, applied)
      NSLog("OpenRemote refresh-rate request=%.1f applied=%.1f max=%.1f", hz, applied, maxHz)
    }
    return applied
  }

  private func startRefreshLink(target: Float, maxHz: Float) {
    if UIApplication.shared.applicationState != .active {
      refreshLink?.isPaused = true
      lastRefreshTickTimestamp = 0
      return
    }
    let link: CADisplayLink
    if let existing = refreshLink {
      link = existing
    } else {
      link = CADisplayLink(target: self, selector: #selector(onProMotionTick(_:)))
      link.add(to: .main, forMode: .common)
      refreshLink = link
    }
    if #available(iOS 15.0, *) {
      // Pin minimum == preferred so ProMotion stays locked even when fingers
      // leave the screen; iPhone panels lack a 90 Hz step (only 120/80/60), so
      // snap targets above 80 Hz up to maxHz to avoid 80↔120 hunting.
      let lockHz: Float = target > 80 ? maxHz : target
      link.preferredFrameRateRange = CAFrameRateRange(minimum: lockHz, maximum: maxHz, preferred: lockHz)
    } else {
      link.preferredFramesPerSecond = Int(target.rounded())
    }
    if link.isPaused { lastRefreshTickTimestamp = 0 }
    link.isPaused = false
  }

  private func stopRefreshLink() {
    refreshLink?.invalidate()
    refreshLink = nil
    lastRefreshTickTimestamp = 0
    Self.clearLiveRefreshHz()
  }

  @objc private func onProMotionTick(_ link: CADisplayLink) {
    let nowTs = link.timestamp
    var hz = 0.0
    if lastRefreshTickTimestamp > 0 {
      let dt = nowTs - lastRefreshTickTimestamp
      if dt >= 0.002 && dt <= 0.25 { hz = 1.0 / dt }
    }
    lastRefreshTickTimestamp = nowTs
    if hz == 0 {
      let dt = link.targetTimestamp - nowTs
      if dt >= 0.002 && dt <= 0.25 { hz = 1.0 / dt }
    }
    if hz > 0 { Self.recordLiveRefreshHz(hz) }
  }

  private func installLifecycleObservers() {
    guard lifecycleObservers.isEmpty else { return }
    let center = NotificationCenter.default
    lifecycleObservers.append(
      center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.refreshLink?.isPaused = true
        self?.lastRefreshTickTimestamp = 0
      }
    )
    lifecycleObservers.append(
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        guard let self, self.requestedHz > 60 else { return }
        let maxHz = Float(Self.activeMaxRefreshRate())
        if maxHz > 60 {
          self.startRefreshLink(target: min(self.requestedHz, maxHz), maxHz: maxHz)
        }
      }
    )
  }

  deinit {
    stopRefreshLink()
    for obs in lifecycleObservers { NotificationCenter.default.removeObserver(obs) }
    for obs in cutoutObservers { NotificationCenter.default.removeObserver(obs) }
    if observingOrientation {
      UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }
  }
}

final class TabBarFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    TabBarView(frame: frame, viewId: viewId, args: args as? [String: Any] ?? [:], messenger: messenger)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class TabBarView: NSObject, FlutterPlatformView, UITabBarDelegate {
  private let container: UIView
  private let tabBar = UITabBar()
  private let channel: FlutterMethodChannel

  init(frame: CGRect, viewId: Int64, args: [String: Any], messenger: FlutterBinaryMessenger) {
    container = UIView(frame: frame)
    container.backgroundColor = .clear
    channel = FlutterMethodChannel(name: "openremote_native/tabbar_\(viewId)", binaryMessenger: messenger)
    super.init()

    tabBar.delegate = self
    tabBar.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(tabBar)
    NSLayoutConstraint.activate([
      tabBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      tabBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      tabBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      tabBar.topAnchor.constraint(equalTo: container.topAnchor),
    ])

    setItems(args["items"] as? [[String: Any]] ?? [])
    select(args["index"] as? Int ?? 0)
    if let argb = args["tint"] as? Int { setTint(argb) }
    setDark(args["dark"] as? Bool)

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "setIndex":
        self.select(call.arguments as? Int ?? 0)
        result(nil)
      case "setTint":
        if let argb = call.arguments as? Int { self.setTint(argb) }
        result(nil)
      case "setDark":
        self.setDark(call.arguments as? Bool)
        result(nil)
      case "setItems":
        let current = self.tabBar.selectedItem?.tag ?? 0
        self.setItems(call.arguments as? [[String: Any]] ?? [])
        self.select(current)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }

  func view() -> UIView { container }

  // Load the same bundled (possibly tree-shaken) font as Flutter. UIKit
  // supplies tint and Liquid Glass selection effects for template images.
  private static let tabFont: CTFont? = {
    let key = FlutterDartProject.lookupKey(forAsset: "assets/CupertinoIcons.ttf", fromPackage: "cupertino_icons")
    guard let path = Bundle.main.path(forResource: key, ofType: nil),
          let provider = CGDataProvider(url: URL(fileURLWithPath: path) as CFURL),
          let font = CGFont(provider) else { return nil }
    return CTFontCreateWithGraphicsFont(font, 24, nil, nil)
  }()

  private static func icon(_ value: Any?) -> UIImage? {
    guard let font = tabFont, let code = value as? Int, let scalar = UniChar(exactly: code) else { return nil }
    var character = scalar
    var glyph: CGGlyph = 0
    guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1),
          let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return nil }
    let bounds = path.boundingBoxOfPath
    return UIGraphicsImageRenderer(size: CGSize(width: 28, height: 28)).image { renderer in
      let context = renderer.cgContext
      context.translateBy(x: 14 - bounds.midX, y: 14 + bounds.midY)
      context.scaleBy(x: 1, y: -1)
      context.addPath(path)
      context.fillPath()
    }.withRenderingMode(.alwaysTemplate)
  }

  private func setItems(_ items: [[String: Any]]) {
    tabBar.items = items.enumerated().map { index, item in
      let title = item["label"] as? String ?? ""
      let tab = UITabBarItem(title: title, image: Self.icon(item["icon"]),
                             selectedImage: Self.icon(item["selectedIcon"]))
      tab.tag = index
      return tab
    }
  }

  private func setTint(_ argb: Int) {
    let v = UInt32(truncatingIfNeeded: argb)
    tabBar.tintColor = UIColor(
      red: CGFloat((v >> 16) & 0xFF) / 255,
      green: CGFloat((v >> 8) & 0xFF) / 255,
      blue: CGFloat(v & 0xFF) / 255,
      alpha: CGFloat((v >> 24) & 0xFF) / 255)
  }

  private func setDark(_ dark: Bool?) {
    let style: UIUserInterfaceStyle
    switch dark {
    case true: style = .dark
    case false: style = .light
    case nil: style = .unspecified
    }
    container.overrideUserInterfaceStyle = style
    tabBar.overrideUserInterfaceStyle = style
  }

  private func select(_ index: Int) {
    guard let items = tabBar.items, index >= 0, index < items.count else { return }
    tabBar.selectedItem = items[index]
  }

  func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
    channel.invokeMethod("selected", arguments: item.tag)
  }
}
