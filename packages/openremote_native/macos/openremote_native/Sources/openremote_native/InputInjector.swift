// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import CoreGraphics
import Foundation

/// Replays the viewer's mouse and keyboard on this Mac (needs Accessibility).
final class InputInjector {
  private var pressed = Set<CGKeyCode>()
  private var buttons = Set<Int>()
  private var lastPosition = CGPoint.zero
  private var lastClick: (button: Int, position: CGPoint, time: TimeInterval, count: Int64)?
  private let display: CGDirectDisplayID
  private let source = CGEventSource(stateID: .hidSystemState)

  init(display: CGDirectDisplayID) { self.display = display }

  func handle(_ input: [String: Any], on target: CGDirectDisplayID? = nil, inWindowRect rect: CGRect? = nil) {
    let display = target ?? self.display
    let kind = input["kind"] as? String ?? ""
    let x = (input["x"] as? NSNumber)?.doubleValue ?? 0
    let y = (input["y"] as? NSNumber)?.doubleValue ?? 0
    let atPointer = input["atPointer"] as? Bool == true
    let resolvePoint: () -> CGPoint = {
      if let rect {
        let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
        return CGPoint(
          x: rect.minX + cx * max(rect.width - 1, 0),
          y: rect.minY + cy * max(rect.height - 1, 0)
        )
      }
      return self.point(x, y, on: display)
    }
    switch kind {
    case "move": move(to: resolvePoint())
    case "move-relative":
      let rawDx = (input["dx"] as? NSNumber)?.intValue ?? 0
      let rawDy = (input["dy"] as? NSNumber)?.intValue ?? 0
      guard let (dx, dy) = RelativeCursorGeometry.clampDelta(dx: rawDx, dy: rawDy) else { return }
      let origin = currentPosition
      let targetPos = RelativeCursorGeometry.nextPosition(
        origin: origin,
        dx: dx,
        dy: dy,
        displays: Self.onlineDisplayBounds(),
        fallback: CGDisplayBounds(display)
      )
      move(to: targetPos, delta: (dx, dy))
    case "click":
      let button = (input["button"] as? NSNumber)?.intValue ?? 0
      if (0...4).contains(button) {
        mouse(button, down: input["down"] as? Bool == true, at: atPointer ? currentPosition : resolvePoint())
      }
    case "wheel":
      let pt = atPointer ? currentPosition : resolvePoint()
      if !atPointer { move(to: pt) }
      let dy = (input["dy"] as? NSNumber)?.int32Value ?? 0
      let dx = (input["dx"] as? NSNumber)?.int32Value ?? 0
      let event = CGEvent(
        scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: -dy, wheel2: -dx, wheel3: 0)
      event?.location = pt
      event?.flags = modifiers
      InjectedInput.mark(event)
      event?.post(tap: .cghidEventTap)
    case "key":
      if let name = input["key"] as? String, let code = Self.keyCodes[name] { key(code, down: input["down"] as? Bool == true) }
    case "text":
      if let text = input["text"] as? String { type(text) }
    case "release": releaseAll()
    default: break
    }
  }

  func releaseAll() {
    // Ordinary keys first, then modifiers.
    for code in pressed.sorted(by: { (Self.modifiers[$0] == nil ? 0 : 1) < (Self.modifiers[$1] == nil ? 0 : 1) }) {
      key(code, down: false)
    }
    for button in buttons { mouse(button, down: false, at: lastPosition) }
    lastClick = nil
  }

  private var modifiers: CGEventFlags {
    pressed.reduce(into: CGEventFlags()) { flags, code in
      if let modifier = Self.modifiers[code] { flags.insert(modifier) }
    }
  }

  private func point(_ x: Double, _ y: Double, on display: CGDirectDisplayID) -> CGPoint {
    let bounds = CGDisplayBounds(display)
    let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
    return CGPoint(
      x: bounds.minX + cx * max(bounds.width - 1, 0), y: bounds.minY + cy * max(bounds.height - 1, 0))
  }

  private var currentPosition: CGPoint {
    CGEvent(source: nil)?.location ?? lastPosition
  }

  private static func onlineDisplayBounds() -> [CGRect] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
  }

  private func move(to position: CGPoint, delta: (Int, Int)? = nil) {
    let drag = [0, 2, 1, 3, 4].first(where: buttons.contains)
    let type: CGEventType
    switch drag {
    case 0: type = .leftMouseDragged
    case 2: type = .rightMouseDragged
    case nil: type = .mouseMoved
    default: type = .otherMouseDragged
    }
    post(type, button: drag ?? 0, at: position, delta: delta)
  }

  private func mouse(_ button: Int, down: Bool, at position: CGPoint) {
    guard down != buttons.contains(button) else { return }
    if down { buttons.insert(button) } else { buttons.remove(button) }
    // Synthetic events carry no click count: count double/triple clicks here.
    var count: Int64 = 1
    let now = ProcessInfo.processInfo.systemUptime
    if down {
      if let last = lastClick, last.button == button, now - last.time <= NSEvent.doubleClickInterval,
        abs(last.position.x - position.x) <= 4, abs(last.position.y - position.y) <= 4
      {
        count = min(last.count + 1, 3)
      }
      lastClick = (button, position, now, count)
    } else {
      count = lastClick?.count ?? 1
    }
    let types: [(CGEventType, CGEventType)] = [
      (.leftMouseDown, .leftMouseUp), (.otherMouseDown, .otherMouseUp), (.rightMouseDown, .rightMouseUp),
      (.otherMouseDown, .otherMouseUp), (.otherMouseDown, .otherMouseUp),
    ]
    post(down ? types[button].0 : types[button].1, button: button, at: position, clicks: count)
  }

  private func post(_ type: CGEventType, button: Int, at position: CGPoint, clicks: Int64 = 0, delta: (Int, Int)? = nil) {
    lastPosition = position
    let number: UInt32 = [0, 2, 1, 3, 4][button]
    guard let mouseButton = CGMouseButton(rawValue: number) ?? (number > 2 ? .center : nil) else { return }
    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: mouseButton)
    event?.flags = modifiers
    event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
    if clicks > 0 { event?.setIntegerValueField(.mouseEventClickState, value: clicks) }
    if let (dx, dy) = delta {
      event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
      event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
    }
    InjectedInput.mark(event)
    event?.post(tap: .cghidEventTap)
  }

  private func key(_ code: CGKeyCode, down: Bool) {
    let repeated = down && pressed.contains(code)
    if !down && !pressed.contains(code) { return }
    if down { pressed.insert(code) } else { pressed.remove(code) }
    if code == CapsLockEvent.keyCode {
      guard !repeated else { return }
      let event = CapsLockEvent.make(down: down)
      InjectedInput.mark(event)
      event?.post(tap: .cghidEventTap)
      return
    }
    if repeated && Self.modifiers[code] != nil { return }
    let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
    if Self.modifiers[code] != nil {
      event?.type = .flagsChanged
    } else if repeated {
      event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
    }
    // As a real keyboard sends them: arrows carry the numeric-pad and Fn
    // flags, the other navigation and F keys Fn. System shortcuts such as
    // Mission Control's ⌃←/⌃→/⌃↑ only match with these.
    // The system owns Caps Lock after the auxiliary event, so preserve its
    // current state when posting ordinary keys with our held modifiers.
    var flags = modifiers.union(CGEventSource.flagsState(.combinedSessionState).intersection(.maskAlphaShift))
    if Self.keypadKeys.contains(code) { flags.insert(.maskNumericPad) }
    if Self.arrowKeys.contains(code) { flags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
    if Self.fnKeys.contains(code) { flags.insert(.maskSecondaryFn) }
    event?.flags = flags
    InjectedInput.mark(event)
    event?.post(tap: .cghidEventTap)
  }

  private static let keypadKeys: Set<CGKeyCode> = [65, 67, 69, 71, 75, 76, 78, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
  private static let arrowKeys: Set<CGKeyCode> = [123, 124, 125, 126]
  /// Home, PageUp, forward Delete, End, PageDown, F1–F12.
  private static let fnKeys: Set<CGKeyCode> = [
    115, 116, 117, 119, 121, 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
  ]

  private func type(_ text: String) {
    for character in text {
      if character == "\n" {
        key(36, down: true)
        key(36, down: false)
        continue
      }
      let units = Array(String(character).utf16)
      units.withUnsafeBufferPointer { chars in
        for down in [true, false] {
          let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
          event?.flags = []
          event?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars.baseAddress!)
          InjectedInput.mark(event)
          event?.post(tap: .cghidEventTap)
        }
      }
    }
  }

  private static let modifiers: [CGKeyCode: CGEventFlags] = [
    55: .maskCommand, 54: .maskCommand, 56: .maskShift, 60: .maskShift, 58: .maskAlternate, 61: .maskAlternate,
    59: .maskControl, 62: .maskControl,
  ]

  /// Browser `KeyboardEvent.code` names → macOS virtual key codes.
  static let keyCodes: [String: CGKeyCode] = [
    "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9,
    "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19,
    "Digit3": 20, "Digit4": 21, "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
    "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32, "BracketLeft": 33, "KeyI": 34, "KeyP": 35,
    "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40, "Semicolon": 41, "Backslash": 42, "Comma": 43,
    "Slash": 44, "KeyN": 45, "KeyM": 46, "Period": 47, "Tab": 48, "Space": 49, "Backquote": 50, "Backspace": 51,
    "Escape": 53, "MetaRight": 54, "MetaLeft": 55, "ShiftLeft": 56, "CapsLock": CapsLockEvent.keyCode, "AltLeft": 58, "ControlLeft": 59,
    "ShiftRight": 60, "AltRight": 61, "ControlRight": 62, "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96,
    "F6": 97, "F7": 98, "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111, "Home": 115, "PageUp": 116,
    "Delete": 117, "End": 119, "PageDown": 121, "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125,
    "ArrowUp": 126, "NumpadEnter": 76, "NumLock": 71, "Numpad0": 82, "Numpad1": 83, "Numpad2": 84,
    "Numpad3": 85, "Numpad4": 86, "Numpad5": 87, "Numpad6": 88, "Numpad7": 89, "Numpad8": 91,
    "Numpad9": 92, "NumpadDecimal": 65, "NumpadMultiply": 67, "NumpadAdd": 69,
    "NumpadDivide": 75, "NumpadSubtract": 78,
  ]
}
