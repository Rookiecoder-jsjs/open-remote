// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import ApplicationServices
import Cocoa
import FlutterMacOS

/// `openremote_native/keyboard` (ORKeyboardHook on the Dart side): while a
/// session window controls a remote with 发送系统快捷键到被控端 on, an event
/// tap takes key presses before the system's own shortcuts (⌘Space, ⌘Tab,
/// ⌃←/→, ⌘Q …) and hands them to that window's engine instead.
///
/// Key down/up and Caps Lock's auxiliary events are taken. Changes to
/// Shift/Control/Option/Command still reach Flutter, so a taken ⌘Space arrives as
/// Command through Flutter and Space through here. Exceptions are left to
/// the system. The tap is only enabled while the window is the key window
/// of the active app: losing the front lets go at once and tells Dart
/// (`active: false`) so the remote releases every key.
///
/// An active (filtering) tap needs Accessibility. Main thread only.
final class KeyboardHookChannel: NSObject {
  private let channel: FlutterMethodChannel
  private weak var flutterView: NSView?
  private weak var ownedWindow: NSWindow?
  private var exceptions: [(mods: Int, key: String)] = []
  /// Keys whose press went to the system: their release does too.
  private var passed = Set<CGKeyCode>()
  private var wanted = false
  private var active = false
  private var observers: [NSObjectProtocol] = []

  /// The engine whose window takes the keys (one at a time).
  private static weak var owner: KeyboardHookChannel?
  private static var tap: CFMachPort?
  private static let tapController = KeyboardHookTapController()

  init(registrar: FlutterPluginRegistrar) {
    self.flutterView = registrar.view
    self.ownedWindow = registrar.view?.window
    channel = FlutterMethodChannel(name: "openremote_native/keyboard", binaryMessenger: registrar.messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  func shutdown() {
    stop()
    channel.setMethodCallHandler(nil)
  }

  private var window: NSWindow? {
    if let w = flutterView?.window {
      ownedWindow = w
      return w
    }
    return ownedWindow
  }

  private var inFront: Bool {
    guard let window else { return false }
    return NSApp.isActive && NSApp.keyWindow === window
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "start":
      let args = call.arguments as? [String: Any]
      exceptions = (args?["exceptions"] as? [[String: Any]] ?? []).compactMap { e in
        guard let mods = e["mods"] as? Int, let key = e["key"] as? String else { return nil }
        return (mods, key)
      }
      guard AXIsProcessTrusted(), Self.makeTap() else {
        result("permission")
        return
      }
      if let other = Self.owner, other !== self { other.stop() }
      Self.owner = self
      wanted = true
      observe()
      update()
      result("ok")
    case "stop":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func stop() {
    wanted = false
    observers.forEach(NotificationCenter.default.removeObserver)
    observers.removeAll()
    passed.removeAll()
    active = false
    if Self.owner === self {
      Self.owner = nil
      Self.tapController.sync(shouldEnable: false) { enabled in
        if let tap = Self.tap { CGEvent.tapEnable(tap: tap, enable: enabled) }
      }
    }
  }

  private func observe() {
    guard observers.isEmpty else { return }
    let names: [Notification.Name] = [
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
      NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
    ]
    observers = names.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.update()
      }
    }
  }

  private var shouldEnableTap: Bool {
    wanted && Self.owner === self && inFront
  }

  private func notifyActiveChanged(_ on: Bool) {
    guard on != active else { return }
    active = on
    if !on { passed.removeAll() }
    channel.invokeMethod("event", arguments: ["kind": "active", "active": on])
  }

  /// Enables the tap only while the window is in front.
  private func update() {
    let on = shouldEnableTap
    Self.tapController.sync(shouldEnable: on) { enabled in
      if let tap = Self.tap { CGEvent.tapEnable(tap: tap, enable: enabled) }
    }
    notifyActiveChanged(on)
  }

  private static func makeTap() -> Bool {
    if tap != nil { return true }
    let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CapsLockEvent.type)
    guard let port = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: CGEventMask(mask), callback: callback, userInfo: nil)
    else { return false }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: false)
    tapController.reset(enabled: false)
    tap = port
    return true
  }

  private static let callback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      let owner = KeyboardHookChannel.owner
      let shouldEnable = owner?.shouldEnableTap ?? false
      KeyboardHookChannel.tapController.handleSystemDisabled(
        byTimeout: type == .tapDisabledByTimeout,
        shouldEnable: shouldEnable,
        isTapCurrentlyEnabled: {
          guard let tap = KeyboardHookChannel.tap else { return false }
          return CGEvent.tapIsEnabled(tap: tap)
        },
        setTapEnabled: { enabled in
          if let tap = KeyboardHookChannel.tap {
            CGEvent.tapEnable(tap: tap, enable: enabled)
          }
        }
      )
      if let owner, !shouldEnable {
        owner.notifyActiveChanged(false)
      }
      return Unmanaged.passUnretained(event)
    }
    guard let owner = KeyboardHookChannel.owner, owner.take(event, type: type)
    else { return Unmanaged.passUnretained(event) }
    return nil
  }

  /// Whether the event is taken (sent to Dart, hidden from the system).
  private func take(_ event: CGEvent, type: CGEventType) -> Bool {
    guard wanted, inFront else { return false }
    let code: CGKeyCode
    let name: String
    let down: Bool
    let repeating: Bool
    if type.rawValue == CapsLockEvent.type {
      guard event.getIntegerValueField(.eventSourceUserData) != InjectedInput.marker,
        let transition = CapsLockEvent.transition(event)
      else { return false }
      code = CapsLockEvent.keyCode
      name = "CapsLock"
      (down, repeating) = (transition.down, transition.repeating)
    } else {
      guard type == .keyDown || type == .keyUp else { return false }
      code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
      guard let key = Self.names[code] else { return false }
      name = key
      down = type == .keyDown
      repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    }
    if !down, passed.remove(code) != nil { return false }
    let flags = event.flags
    var mods = 0
    if flags.contains(.maskControl) { mods |= 1 }
    if flags.contains(.maskAlternate) { mods |= 2 }
    if flags.contains(.maskShift) { mods |= 4 }
    if flags.contains(.maskCommand) { mods |= 8 }
    if down, passed.contains(code) { return false }
    if down, !repeating, exceptions.contains(where: { $0.mods == mods && $0.key == name }) {
      passed.insert(code)
      return false
    }
    channel.invokeMethod("event", arguments: [
      "kind": "key", "code": name, "down": down, "repeat": repeating, "mods": mods,
    ])
    return true
  }

  /// macOS virtual key codes → `KeyboardEvent.code` names (the keys the
  /// hosts understand; see remote_keys.dart). Modifiers are not taken.
  private static let names: [CGKeyCode: String] = [
    0: "KeyA", 1: "KeyS", 2: "KeyD", 3: "KeyF", 4: "KeyH", 5: "KeyG", 6: "KeyZ", 7: "KeyX", 8: "KeyC", 9: "KeyV",
    11: "KeyB", 12: "KeyQ", 13: "KeyW", 14: "KeyE", 15: "KeyR", 16: "KeyY", 17: "KeyT", 18: "Digit1", 19: "Digit2",
    20: "Digit3", 21: "Digit4", 22: "Digit6", 23: "Digit5", 24: "Equal", 25: "Digit9", 26: "Digit7", 27: "Minus",
    28: "Digit8", 29: "Digit0", 30: "BracketRight", 31: "KeyO", 32: "KeyU", 33: "BracketLeft", 34: "KeyI", 35: "KeyP",
    36: "Enter", 37: "KeyL", 38: "KeyJ", 39: "Quote", 40: "KeyK", 41: "Semicolon", 42: "Backslash", 43: "Comma",
    44: "Slash", 45: "KeyN", 46: "KeyM", 47: "Period", 48: "Tab", 49: "Space", 50: "Backquote", 51: "Backspace",
    53: "Escape", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9",
    109: "F10", 103: "F11", 111: "F12", 115: "Home", 116: "PageUp", 117: "Delete", 119: "End", 121: "PageDown",
    123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp", 76: "NumpadEnter",
    82: "Numpad0", 83: "Numpad1", 84: "Numpad2", 85: "Numpad3", 86: "Numpad4", 87: "Numpad5",
    88: "Numpad6", 89: "Numpad7", 91: "Numpad8", 92: "Numpad9", 65: "NumpadDecimal",
    67: "NumpadMultiply", 69: "NumpadAdd", 75: "NumpadDivide", 78: "NumpadSubtract", 71: "NumLock",
  ]
}
