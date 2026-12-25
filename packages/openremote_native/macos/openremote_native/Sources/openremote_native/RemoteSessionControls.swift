// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Marks the input the host injects for the viewer, so the privacy
/// screen's event tap can tell it from the local keyboard and mouse.
enum InjectedInput {
  static let marker: Int64 = 0x4F52_4952  // "ORIR"

  static func mark(_ event: CGEvent?) { event?.setIntegerValueField(.eventSourceUserData, value: marker) }
}

/// 防窥模式 on this Mac while it is controlled: the local screens go black
/// (or show a frosted veil) and the local keyboard and mouse stop working;
/// the viewer still sees and controls the real screen.
///
/// - Black: every display's gamma table is set to zero (applied after the
///   frame buffer, so capture is unaffected; the system restores it when the
///   process exits, even after a crash), plus an opaque window over each
///   screen in case the gamma does not take (AirPlay, DisplayLink).
/// - Blur: a full-screen frosted window per screen.
/// - The cover windows are left out of the capture (see [windowNumbers]).
/// - An event tap at the head of the HID stream drops local input; our own
///   injected events carry [InjectedInput.marker] and pass. Key and button
///   releases pass so nothing stays held. Needs Accessibility (as control
///   does). Typing into a password field (secure input) bypasses taps.
///
/// Main thread.
final class PrivacyCurtain {
  enum Style: String { case black, blur }

  private(set) var style: Style?
  private var covers: [CGDirectDisplayID: NSWindow] = [:]
  private var gammaTimer: Timer?
  private var tap: InputBlocker?
  private var screenObserver: NSObjectProtocol?

  /// Called when the cover windows change: the capture must exclude them,
  /// then call the completion to show them (they stay transparent until
  /// then, so they never appear in the picture).
  var onCoversChanged: ((@escaping () -> Void) -> Void)?

  private func coversChanged() {
    guard let onCoversChanged else { return reveal() }
    onCoversChanged { [weak self] in DispatchQueue.main.async { self?.reveal() } }
  }

  private func reveal() {
    for window in covers.values { window.alphaValue = 1 }
  }

  /// The cover windows' numbers, for SCContentFilter's excludingWindows.
  var windowNumbers: [CGWindowID] { covers.values.map { CGWindowID($0.windowNumber) } }

  /// Whether input can be blocked (Accessibility).
  static var canBlockInput: Bool { AXIsProcessTrusted() }

  func set(_ new: Style?) {
    guard new != style else { return }
    let wasOn = style != nil
    style = new
    if new == nil {
      tap?.stop()
      tap = nil
      gammaTimer?.invalidate()
      gammaTimer = nil
      if wasOn { CGDisplayRestoreColorSyncSettings() }
      for window in covers.values { window.orderOut(nil) }
      covers.removeAll()
      if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
      screenObserver = nil
      onCoversChanged?({})
      return
    }
    if tap == nil { tap = InputBlocker() }
    for window in covers.values { window.orderOut(nil) }
    covers.removeAll()
    if new == .black {
      blacken()
      gammaTimer?.invalidate()
      // The system puts the gamma back on display changes and wake.
      gammaTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
        self?.blacken()
        self?.raise()
      }
    } else {
      gammaTimer?.invalidate()
      gammaTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.raise() }
      if wasOn { CGDisplayRestoreColorSyncSettings() }
    }
    if screenObserver == nil {
      screenObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in self?.raise() }
    }
    raise()
  }

  /// One cover per screen, in front of everything; re-placed when screens change.
  private func raise() {
    guard let style else { return }
    var seen = Set<CGDirectDisplayID>()
    var changed = false
    for screen in NSScreen.screens {
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
        continue
      }
      let id = number.uint32Value
      // Our own virtual display: nobody is looking at it.
      if VirtualDisplay.shared.contains(id) { continue }
      seen.insert(id)
      if let window = covers[id] {
        if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
        window.orderFrontRegardless()
      } else {
        let window = Self.cover(frame: screen.frame, style: style)
        window.orderFrontRegardless()
        covers[id] = window
        changed = true
      }
    }
    for (id, window) in covers where !seen.contains(id) {
      window.orderOut(nil)
      covers[id] = nil
      changed = true
    }
    if changed { coversChanged() }
  }

  private static func cover(frame: NSRect, style: Style) -> NSWindow {
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.hasShadow = false
    window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
    window.ignoresMouseEvents = true
    window.canHide = false
    window.isExcludedFromWindowsMenu = true
    window.animationBehavior = .none
    window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    // Shown once the capture leaves it out (see coversChanged).
    window.alphaValue = 0
    if style == .black {
      window.isOpaque = true
      window.backgroundColor = .black
    } else {
      window.isOpaque = false
      window.backgroundColor = .clear
      let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
      blur.autoresizingMask = [.width, .height]
      blur.material = .fullScreenUI
      blur.blendingMode = .behindWindow
      blur.state = .active
      window.contentView = blur
    }
    return window
  }

  private func blacken() {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return }
    let zeros = [CGGammaValue](repeating: 0, count: 256)
    for id in ids.prefix(Int(count)) where !VirtualDisplay.shared.contains(id) {
      var red = [CGGammaValue](repeating: 1, count: 256), green = red, blue = red
      var got: UInt32 = 0
      if CGGetDisplayTransferByTable(id, 256, &red, &green, &blue, &got) == .success, got > 0,
        red.prefix(Int(got)).allSatisfy({ $0 == 0 }), blue.prefix(Int(got)).allSatisfy({ $0 == 0 })
      {
        continue
      }
      CGSetDisplayTransferByTable(id, 256, zeros, zeros, zeros)
    }
  }

  deinit {
    if style != nil { CGDisplayRestoreColorSyncSettings() }
  }
}

/// Drops the local keyboard, mouse and trackpad on its own thread's run loop
/// (it must not wait on the main thread: injected input passes through it
/// too). Only the worker owns the Mach port and its callback context.
private final class InputBlocker {
  private let loop = PrivacyInputLoop()

  init() {
    let ready = DispatchSemaphore(value: 0)
    let thread = Thread { [loop] in Self.run(loop, ready: ready) }
    thread.name = "org.openremote.privacy-input"
    thread.qualityOfService = .userInteractive
    thread.start()
    _ = ready.wait(timeout: .now() + 2)
  }

  func stop() { loop.stop() }

  deinit { stop() }

  private static let blocked: [CGEventType] = [
    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .mouseMoved, .leftMouseDragged,
    .rightMouseDragged, .keyDown, .keyUp, .flagsChanged, .scrollWheel, .otherMouseDown, .otherMouseUp,
    .otherMouseDragged,
  ]
  private static let releases: Set<UInt32> = [
    CGEventType.leftMouseUp.rawValue, CGEventType.rightMouseUp.rawValue, CGEventType.otherMouseUp.rawValue,
    CGEventType.keyUp.rawValue,
  ]

  private static func run(_ loop: PrivacyInputLoop, ready: DispatchSemaphore) {
    guard !loop.isStopped else { ready.signal(); return }
    var mask: CGEventMask = 0
    for type in Self.blocked { mask |= CGEventMask(1) << CGEventMask(type.rawValue) }
    // Gestures, magnify, rotate, swipe and other NSEvent-only types (29–32).
    for raw in [29, 30, 31, 32] as [UInt64] { mask |= CGEventMask(1) << raw }
    let callback: CGEventTapCallBack = { _, type, event, info in
      guard let info else { return Unmanaged.passUnretained(event) }
      let loop = Unmanaged<PrivacyInputLoop>.fromOpaque(info).takeUnretainedValue()
      // Forward immediately on stop, including events queued before teardown.
      guard !loop.isStopped else { return Unmanaged.passUnretained(event) }
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port = loop.port {
          CGEvent.tapEnable(tap: port, enable: true)
        }
        return Unmanaged.passUnretained(event)
      }
      if event.getIntegerValueField(.eventSourceUserData) == InjectedInput.marker { return Unmanaged.passUnretained(event) }
      if InputBlocker.releases.contains(type.rawValue) { return Unmanaged.passUnretained(event) }
      // Modifier releases (flagsChanged with fewer flags) pass too.
      if type == .flagsChanged && event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]).isEmpty {
        return Unmanaged.passUnretained(event)
      }
      return nil
    }
    guard let tapPort = CGEvent.tapCreate(
      tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
      callback: callback, userInfo: Unmanaged.passUnretained(loop).toOpaque())
    else {
      ready.signal()
      return
    }
    defer {
      loop.port = nil
      CGEvent.tapEnable(tap: tapPort, enable: false)
      CFMachPortInvalidate(tapPort)
      withExtendedLifetime(loop) {}
    }
    guard !loop.isStopped, let source = CFMachPortCreateRunLoopSource(nil, tapPort, 0) else {
      ready.signal()
      return
    }
    loop.port = tapPort
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    loop.run(ready: ready)
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
  }
}

/// Locks this Mac (the lock screen, as ⌃⌘Q does).
enum ScreenLock {
  private typealias LockFn = @convention(c) () -> Int32
  private static let lockImmediate: LockFn? = {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
      let symbol = dlsym(handle, "SACLockScreenImmediate")
    else { return nil }
    return unsafeBitCast(symbol, to: LockFn.self)
  }()

  static func lockNow() {
    if let lockImmediate {
      _ = lockImmediate()
      return
    }
    // Fallback: sleep the displays (locks when a password is required on wake).
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    task.arguments = ["displaysleepnow"]
    try? task.run()
  }
}

/// The default output device's volume and mute (CoreAudio).
enum SystemSound {
  private static func device() -> AudioObjectID? {
    var id = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
      id != 0
    else { return nil }
    return id
  }

  // The main volume, else channel 1 and 2 (devices without a main control).
  private static let volumeElements: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2]

  /// 0–100, nil when the device has no volume control.
  static var volume: Int? {
    guard let device = device() else { return nil }
    var values = [Float32]()
    for element in volumeElements {
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
      guard AudioObjectHasProperty(device, &address) else { continue }
      var value = Float32(0)
      var size = UInt32(MemoryLayout<Float32>.size)
      if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr { values.append(value) }
      if element == kAudioObjectPropertyElementMain && !values.isEmpty { break }
    }
    guard let top = values.max() else { return nil }
    return Int((top * 100).rounded())
  }

  @discardableResult static func setVolume(_ percent: Int) -> Bool {
    guard let device = device() else { return false }
    var value = Float32(min(max(percent, 0), 100)) / 100
    var done = false
    for element in volumeElements {
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
      var settable: DarwinBoolean = false
      guard AudioObjectHasProperty(device, &address),
        AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue
      else { continue }
      if AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr {
        done = true
      }
      if element == kAudioObjectPropertyElementMain && done { break }
    }
    return done
  }

  static var canMute: Bool {
    guard let device = device() else { return false }
    for element in volumeElements {
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
      var settable: DarwinBoolean = false
      if AudioObjectHasProperty(device, &address)
        && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
      {
        return true
      }
    }
    return false
  }

  static var muted: Bool? {
    guard let device = device() else { return nil }
    var values = [Bool]()
    for element in volumeElements {
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
      guard AudioObjectHasProperty(device, &address) else { continue }
      var value = UInt32(0)
      var size = UInt32(MemoryLayout<UInt32>.size)
      if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr {
        values.append(value != 0)
      }
      if element == kAudioObjectPropertyElementMain && !values.isEmpty { break }
    }
    guard !values.isEmpty else { return nil }
    return values.allSatisfy { $0 }
  }

  @discardableResult static func setMuted(_ muted: Bool) -> Bool {
    guard let device = device() else { return false }
    var value = UInt32(muted ? 1 : 0)
    var done = false
    for element in volumeElements {
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
      var settable: DarwinBoolean = false
      guard AudioObjectHasProperty(device, &address),
        AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue
      else { continue }
      if AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr {
        done = true
      }
      if element == kAudioObjectPropertyElementMain && done { break }
    }
    return done
  }
}

/// The host side of a session's privacy screen, lock-on-end and sound
/// (hostio.SessionSettings). Main thread.
final class HostSessionControls {
  let curtain = PrivacyCurtain()
  private(set) var privacy = "off"
  private(set) var lockOnEnd: Bool
  private(set) var muted = false
  private(set) var restoreSound = true
  /// The sound as the session found it, restored at the end.
  private var originalSound: (volume: Int?, muted: Bool?)?
  private var lastReported: [String: Any]?
  private var poll: Timer?
  private let report: ([String: Any]) -> Void
  /// Keeps the display awake during capture.
  private var awake: IOPMAssertionID = 0

  /// The viewer wants the virtual screen captured (true) or the real one:
  /// the session recaptures, then calls the completion.
  var onVirtualDisplay: ((Bool, @escaping () -> Void) -> Void)?

  /// [privacy] and [lockOnEnd]: this device's own defaults (设置 › 安全).
  init(privacy: Bool, lockOnEnd: Bool, report: @escaping ([String: Any]) -> Void) {
    self.lockOnEnd = lockOnEnd
    self.report = report
    muted = SystemSound.muted ?? false
    initialPrivacy = privacy
  }

  private let initialPrivacy: Bool

  var supports: [String] {
    var list = ["lock", "lock-now", "relative-mouse"]
    if PrivacyCurtain.canBlockInput { list += ["privacy", "blur"] }
    if SystemSound.canMute { list.append("mute") }
    if SystemSound.volume != nil { list.append("volume") }
    if VirtualDisplay.available && onVirtualDisplay != nil { list.append("virtual-display") }
    return list
  }

  var state: [String: Any] {
    [
      "privacy": privacy, "lockOnEnd": lockOnEnd, "muted": SystemSound.muted ?? muted, "restoreSound": restoreSound,
      "volume": SystemSound.volume ?? -1, "virtualDisplay": VirtualDisplay.shared.displayID != 0,
      "supports": supports,
    ]
  }

  /// The session started: report, and keep reporting local volume changes.
  func start() {
    IOPMAssertionCreateWithName(
      kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "OpenRemote session" as CFString, &awake)
    // After the session wired the capture to leave the covers out.
    if initialPrivacy && PrivacyCurtain.canBlockInput { setPrivacy("black") }
    send(id: nil)
    poll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
      guard let self else { return }
      let now = self.state
      if !NSDictionary(dictionary: now).isEqual(to: self.lastReported ?? [:]) { self.send(id: nil) }
    }
  }

  private func send(id: String?) {
    let now = state
    lastReported = now
    var message: [String: Any] = ["kind": "session-state", "session": now]
    if let id { message["id"] = id }
    report(message)
  }

  private func setPrivacy(_ value: String) {
    let style = PrivacyCurtain.Style(rawValue: value)
    guard style == nil || PrivacyCurtain.canBlockInput else { return }
    privacy = style == nil ? "off" : value
    curtain.set(style)
  }

  private func rememberSound() {
    if originalSound == nil { originalSound = (SystemSound.volume, SystemSound.muted) }
  }

  /// The viewer's set-session.
  func apply(_ request: [String: Any], id: String?) {
    if let p = request["privacy"] as? String, ["off", "black", "blur"].contains(p) { setPrivacy(p) }
    lockOnEnd = request["lockOnEnd"] as? Bool == true
    restoreSound = request["restoreSound"] as? Bool == true
    let wantMuted = request["muted"] as? Bool == true
    let currentMuted = SystemSound.muted ?? muted
    if wantMuted != currentMuted, SystemSound.canMute {
      rememberSound()
      if SystemSound.setMuted(wantMuted) { muted = wantMuted }
    } else {
      muted = currentMuted
    }
    if let want = request["virtualDisplay"] as? Bool, want != (VirtualDisplay.shared.displayID != 0),
      let onVirtualDisplay
    {
      // Answered once the capture moved.
      onVirtualDisplay(want) { [weak self] in self?.send(id: id) }
      applySound(request)
      return
    }
    applySound(request)
    send(id: id)
  }

  private func applySound(_ request: [String: Any]) {
    if let volume = (request["volume"] as? NSNumber)?.intValue, (0...100).contains(volume) {
      rememberSound()
      SystemSound.setVolume(volume)
      // Raising the volume from the viewer means "let me hear it here".
      if volume > 0, muted == false, SystemSound.muted == true { SystemSound.setMuted(false) }
    }
  }

  /// The session ended: lift the curtain, put the sound back, lock.
  func finish() {
    poll?.invalidate()
    poll = nil
    if awake != 0 { IOPMAssertionRelease(awake) }
    awake = 0
    curtain.set(nil)
    if let original = originalSound, restoreSound {
      if let v = original.volume { SystemSound.setVolume(v) }
      if let m = original.muted { SystemSound.setMuted(m) }
    }
    originalSound = nil
    if lockOnEnd { ScreenLock.lockNow() }
  }
}
