// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin.membership
import Foundation

/// Operates only on the current logged-in console session. The login window
/// owns authentication. No credential is written to disk on the host.
final class RemoteUnlock {
  private let active: () -> Bool
  private let release: () -> Void
  private let reply: ([String: Any]) -> Void
  private var busy = false
  private var lastAttempt = DispatchTime(uptimeNanoseconds: 0)

  init(active: @escaping () -> Bool, release: @escaping () -> Void, reply: @escaping ([String: Any]) -> Void) {
    self.active = active
    self.release = release
    self.reply = reply
  }

  private func state() -> (principal: String, locked: Bool)? {
    guard AXIsProcessTrusted(),
          let session = CGSessionCopyCurrentDictionary() as? [String: Any],
          session[kCGSessionOnConsoleKey as String] as? Bool == true,
          let uid = (session[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value,
          uid == getuid(), uid != 0,
          (session[kCGSessionLoginDoneKey as String] as? Bool) == true
    else { return nil }
    var account = UUID().uuid
    guard withUnsafeMutableBytes(of: &account, { mbr_uid_to_uuid(uid, $0.bindMemory(to: UInt8.self).baseAddress) }) == 0 else { return nil }
    let principal = UUID(uuid: account).uuidString
    return (principal, session["CGSSessionScreenIsLocked"] as? Bool == true)
  }

  var consoleIsLocked: Bool? { state()?.locked }

  static func wakeLoginWindow() {
    // A Shift tap can dismiss the screen saver or reveal the password field.
    for down in [true, false] {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: down) else { continue }
      // The privacy screen blocks unmarked input.
      InjectedInput.mark(event)
      event.post(tap: .cghidEventTap)
    }
  }

  func handle(_ request: [String: Any]) {
    guard active(), let id = request["id"] as? String, let action = request["action"] as? String else { return }
    func report(_ status: String, _ fields: [String: Any] = [:]) {
      guard active() else { return }
      var payload = fields
      payload["id"] = id
      payload["status"] = status
      reply(["kind": "unlock-result", "unlock": payload])
    }
    guard !busy else { return report("busy") }
    guard let current = state() else { return report("unsupported") }
    if action == "state" {
      return report(current.locked ? "locked" : "unlocked", ["platform": "macos", "principal": current.principal])
    }
    guard action == "test" || action == "unlock", request["method"] as? String == "password",
          let secret = request["secret"] as? String, !secret.isEmpty, secret.utf8.count <= 384,
          secret.rangeOfCharacter(from: .controlCharacters) == nil
    else { return report("unsupported") }
    guard request["principal"] as? String == current.principal else { return report("changed") }
    if action == "test", current.locked { return report("already-locked") }
    if action == "unlock", !current.locked { return report("already-unlocked") }
    let now = DispatchTime.now()
    guard now.uptimeNanoseconds - lastAttempt.uptimeNanoseconds >= 15_000_000_000 else {
      return report("busy")
    }

    busy = true
    lastAttempt = now
    release()
    if action == "test" { ScreenLock.lockNow() }

    let inputDeadline = now + .seconds(8)
    func finish(_ status: String) {
      busy = false
      report(status)
    }
    func checkResult(until deadline: DispatchTime) {
      guard active() else { busy = false; return }
      guard let next = state(), next.principal == current.principal else { return finish("changed") }
      if !next.locked, let front = NSWorkspace.shared.frontmostApplication,
        front.bundleIdentifier != "com.apple.loginwindow" { return finish("success") }
      guard DispatchTime.now() < deadline else { return finish("timeout") }
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { checkResult(until: deadline) }
    }
    var wokeDisplay = false
    func awaitPasswordField() {
      guard active() else { busy = false; return }
      guard let next = state(), next.principal == current.principal else { return finish("changed") }
      if next.locked {
        if !wokeDisplay {
          wokeDisplay = true
          Self.wakeLoginWindow()
        }
        if focusedLoginWindow() != nil {
          guard submit(secret) else { return finish("manual") }
          return checkResult(until: .now() + .seconds(10))
        }
      }
      guard DispatchTime.now() < inputDeadline else { return finish("manual") }
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: awaitPasswordField)
    }
    awaitPasswordField()
  }

  private func focusedLoginWindow() -> pid_t? {
    var front: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &front) == .success,
          let front, CFGetTypeID(front) == AXUIElementGetTypeID()
    else { return nil }
    let element = unsafeBitCast(front, to: AXUIElement.self)
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success,
          NSRunningApplication(processIdentifier: pid)?.executableURL?.path ==
            "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
    else { return nil }
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
          let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
    else { return nil }
    let field = unsafeBitCast(focused, to: AXUIElement.self)
    var role: CFTypeRef?
    var subrole: CFTypeRef?
    let focusedSecurely = AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role) == .success &&
      role as? String == kAXTextFieldRole &&
      AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole) == .success &&
      subrole as? String == kAXSecureTextFieldSubrole
    return focusedSecurely ? pid : nil
  }

  private func submit(_ secret: String) -> Bool {
    var units = Array(secret.utf16)
    defer { for i in units.indices { units[i] = 0 } }
    guard let textDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
          let textUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false),
          let enterDown = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true),
          let enterUp = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false)
    else { return false }
    units.withUnsafeBufferPointer { chars in
      for event in [textDown, textUp] {
        event.flags = []
        event.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars.baseAddress)
      }
    }
    guard state()?.locked == true, let pid = focusedLoginWindow(), active() else { return false }
    for event in [textDown, textUp, enterDown, enterUp] { event.postToPid(pid) }
    return true
  }
}
