// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Cocoa
import CoreGraphics
import FlutterMacOS

/// `openremote_native/pointer_lock` (`ORPointerLock` on the Dart side):
/// captures the macOS pointer inside the remote session window via
/// `CGAssociateMouseAndMouseCursorPosition(false)` and streams relative
/// `deltaX`/`deltaY` motion events without edge clamping.
///
/// Automatically releases synchronously whenever the window resigns key,
/// the app resigns active, the window miniaturizes or closes, or the plugin
/// detaches. Main thread only.
final class PointerLockChannel: NSObject {
  private let channel: FlutterMethodChannel
  private let windowProvider: () -> (window: NSWindow?, view: NSView?)
  private let controller = PointerLockController(coalesceIntervalMs: 8)
  private var viewportRect: CGRect?
  private var savedCursorCG: CGPoint?
  private var savedAcceptsMouseMoved: Bool?
  private var monitor: Any?
  private var flushTimer: DispatchSourceTimer?
  private var observers: [NSObjectProtocol] = []

  /// Only one window in the process can hold global cursor disassociation at a time.
  private static weak var owner: PointerLockChannel?

  init(
    registrar: FlutterPluginRegistrar,
    windowProvider: @escaping () -> (window: NSWindow?, view: NSView?)
  ) {
    self.windowProvider = windowProvider
    channel = FlutterMethodChannel(
      name: "openremote_native/pointer_lock",
      binaryMessenger: registrar.messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  func shutdown() {
    releaseAll(reason: "closed", notifyDart: false)
    channel.setMethodCallHandler(nil)
  }

  func releaseAll(reason: String = "manual", notifyDart: Bool = true) {
    unlock(reason: reason, notifyDart: notifyDart)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "lock":
      viewportRect = Self.parseRect(args)
      result(lock())
    case "updateRect":
      viewportRect = Self.parseRect(args)
      if controller.locked {
        recenterCursorIfFocused()
      }
      result(nil)
    case "unlock":
      unlock(reason: "manual", notifyDart: false)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func parseRect(_ args: [String: Any]?) -> CGRect? {
    guard let args,
          let left = (args["left"] as? NSNumber)?.doubleValue,
          let top = (args["top"] as? NSNumber)?.doubleValue,
          let width = (args["width"] as? NSNumber)?.doubleValue,
          let height = (args["height"] as? NSNumber)?.doubleValue,
          width > 1, height > 1
    else { return nil }
    return CGRect(x: left, y: top, width: width, height: height)
  }

  private static func nowMs() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
  }

  private func computeAnchorCG(for window: NSWindow) -> CGPoint? {
    guard let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
    let targetView = windowProvider().view ?? window.contentView
    let contentRectInWindow = targetView.map { $0.convert($0.bounds, to: nil) } ?? window.contentLayoutRect
    let contentInScreen = window.convertToScreen(contentRectInWindow)
    guard contentInScreen.width > 1, contentInScreen.height > 1 else { return nil }
    return PointerLockController.anchorPointCG(
      contentFrameInScreen: contentInScreen,
      primaryScreenHeight: primaryHeight,
      viewportRect: viewportRect
    )
  }

  private func lock() -> Bool {
    guard let window = windowProvider().window,
          NSApp.isActive,
          window.isVisible,
          !window.isMiniaturized,
          window.isKeyWindow,
          let anchor = computeAnchorCG(for: window)
    else { return false }

    if let other = Self.owner, other !== self {
      other.unlock(reason: "focus_lost", notifyDart: true)
    }

    if controller.locked {
      CGWarpMouseCursorPosition(anchor)
      return true
    }

    guard controller.beginLock() else { return false }
    Self.owner = self
    savedCursorCG = CGEvent(source: nil)?.location
    savedAcceptsMouseMoved = window.acceptsMouseMovedEvents
    window.acceptsMouseMovedEvents = true

    // Warp to viewport center first, then disassociate so the cursor stays
    // pinned inside the remote picture without triggering local event suppression.
    CGWarpMouseCursorPosition(anchor)
    let status = CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
    if status != .success {
      _ = controller.endLock()
      Self.owner = nil
      restoreWindowMouseMoved(window)
      return false
    }
    NSCursor.hide()
    installObservers(for: window)
    installMonitor(for: window)
    return true
  }

  private func recenterCursorIfFocused() {
    guard controller.locked,
          let window = windowProvider().window,
          NSApp.isActive,
          window.isVisible,
          !window.isMiniaturized,
          window.isKeyWindow
    else {
      unlock(reason: "focus_lost", notifyDart: true)
      return
    }
    if let anchor = computeAnchorCG(for: window) {
      CGWarpMouseCursorPosition(anchor)
    }
  }

  private func unlock(reason: String, notifyDart: Bool) {
    cancelFlushTimer()
    removeMonitor()
    removeObservers()

    let (wasLocked, shouldUnhide) = controller.endLock()
    guard wasLocked else { return }

    if Self.owner === self {
      Self.owner = nil
    }
    if let window = windowProvider().window {
      restoreWindowMouseMoved(window)
      // On manual unlock, restore cursor inside our window before re-associating
      // so local mouse motion resumes immediately with zero suppression delay.
      if reason == "manual", window.isVisible, !window.isMiniaturized,
         let restore = restorePointCG(for: window) {
        CGWarpMouseCursorPosition(restore)
      }
    }
    CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
    if shouldUnhide {
      NSCursor.unhide()
    }
    savedCursorCG = nil
    if notifyDart {
      channel.invokeMethod("event", arguments: [
        "kind": "state",
        "locked": false,
        "reason": reason,
      ])
    }
  }

  private func restorePointCG(for window: NSWindow) -> CGPoint? {
    if let saved = savedCursorCG,
       let primaryHeight = NSScreen.screens.first?.frame.height {
      let cocoaSaved = CGPoint(x: saved.x, y: primaryHeight - saved.y)
      if window.frame.contains(cocoaSaved) {
        return saved
      }
    }
    return computeAnchorCG(for: window)
  }

  private func restoreWindowMouseMoved(_ window: NSWindow) {
    if let saved = savedAcceptsMouseMoved {
      window.acceptsMouseMovedEvents = saved
      savedAcceptsMouseMoved = nil
    }
  }

  private func installObservers(for window: NSWindow) {
    removeObservers()
    let nc = NotificationCenter.default
    observers = [
      nc.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) {
        [weak self] _ in self?.unlock(reason: "focus_lost", notifyDart: true)
      },
      nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) {
        [weak self] _ in self?.unlock(reason: "focus_lost", notifyDart: true)
      },
      nc.addObserver(forName: NSWindow.willMiniaturizeNotification, object: window, queue: .main) {
        [weak self] _ in self?.unlock(reason: "minimized", notifyDart: true)
      },
      nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
        [weak self] _ in self?.unlock(reason: "closed", notifyDart: true)
      },
      nc.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) {
        [weak self] _ in self?.recenterCursorIfFocused()
      },
      nc.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) {
        [weak self] _ in self?.recenterCursorIfFocused()
      },
      nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) {
        [weak self] _ in self?.recenterCursorIfFocused()
      },
      nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) {
        [weak self] _ in self?.recenterCursorIfFocused()
      },
    ]
  }

  private func removeObservers() {
    observers.forEach(NotificationCenter.default.removeObserver)
    observers.removeAll()
  }

  private func installMonitor(for window: NSWindow) {
    removeMonitor()
    let mask: NSEvent.EventTypeMask = [
      .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
      .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
      .otherMouseDown, .otherMouseUp, .scrollWheel,
    ]
    monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self, weak window] event in
      guard let self, let window, self.controller.locked else { return event }
      guard NSApp.isActive, window.isKeyWindow else {
        self.unlock(reason: "focus_lost", notifyDart: true)
        return event
      }
      if let evWin = event.window, evWin !== window {
        return event
      }
      switch event.type {
      case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        let dx = Double(event.deltaX)
        let dy = Double(event.deltaY)
        if dx != 0 || dy != 0 {
          let (emitNow, scheduleFlush) = self.controller.pushDelta(dx: dx, dy: dy, nowMs: Self.nowMs())
          if let (ex, ey) = emitNow {
            self.cancelFlushTimer()
            self.emitDelta(ex, ey)
          } else if scheduleFlush {
            self.ensureFlushTimer()
          }
        }
        // Consume hover-only motion so Flutter does not churn hover hits; keep
        // drag events flowing so Flutter's pointer button state remains balanced.
        return event.type == .mouseMoved ? nil : event
      case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
           .otherMouseDown, .otherMouseUp, .scrollWheel:
        self.flushNow()
        return event
      default:
        return event
      }
    }
  }

  private func removeMonitor() {
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
  }

  private func ensureFlushTimer() {
    guard flushTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + .milliseconds(Int(controller.coalesceIntervalMs)))
    timer.setEventHandler { [weak self] in
      self?.flushNow()
    }
    flushTimer = timer
    timer.resume()
  }

  private func cancelFlushTimer() {
    flushTimer?.cancel()
    flushTimer = nil
  }

  private func flushNow() {
    cancelFlushTimer()
    if let (dx, dy) = controller.flush(nowMs: Self.nowMs()) {
      emitDelta(dx, dy)
    }
  }

  private func emitDelta(_ dx: Double, _ dy: Double) {
    channel.invokeMethod("event", arguments: [
      "kind": "delta",
      "dx": dx,
      "dy": dy,
    ])
  }
}
