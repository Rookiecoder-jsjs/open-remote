// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreGraphics
import Foundation

/// Pure state, geometry, and delta coalescing logic for macOS pointer lock.
/// Kept free of AppKit/Flutter dependencies so standalone Swift tests can
/// verify every transition deterministically.
final class PointerLockController {
  private(set) var locked = false
  private(set) var cursorHidden = false
  private(set) var pendingDx: Double = 0
  private(set) var pendingDy: Double = 0
  private(set) var lastEmitTimeMs: Int64 = -1000
  let coalesceIntervalMs: Int64

  init(coalesceIntervalMs: Int64 = 8) {
    self.coalesceIntervalMs = max(1, coalesceIntervalMs)
  }

  /// Transitions to locked if not already locked. Returns true when OS lock
  /// actions (`CGWarpMouseCursorPosition`, `CGAssociateMouseAndMouseCursorPosition(false)`,
  /// `NSCursor.hide`) should be executed.
  func beginLock() -> Bool {
    guard !locked else { return false }
    locked = true
    cursorHidden = true
    pendingDx = 0
    pendingDy = 0
    lastEmitTimeMs = -coalesceIntervalMs
    return true
  }

  /// Transitions to unlocked. Returns `(wasLocked, shouldUnhideCursor, flushedDelta)`.
  func endLock() -> (wasLocked: Bool, shouldUnhideCursor: Bool) {
    let wasLocked = locked
    let shouldUnhide = cursorHidden
    locked = false
    cursorHidden = false
    pendingDx = 0
    pendingDy = 0
    return (wasLocked, shouldUnhide)
  }

  /// Records a raw relative delta at monotonic timestamp `nowMs`.
  /// Returns `(emitNow, scheduleTimer)`:
  /// - `emitNow` is non-nil when leading-edge emission or threshold flush triggers immediately.
  /// - `scheduleTimer` is true when delta remains queued for the next flush tick.
  func pushDelta(dx: Double, dy: Double, nowMs: Int64) -> (emit: (Double, Double)?, scheduleFlush: Bool) {
    guard locked, dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else {
      return (nil, false)
    }
    pendingDx += dx
    pendingDy += dy
    let elapsed = nowMs - lastEmitTimeMs
    if elapsed >= coalesceIntervalMs || abs(pendingDx) >= 1000 || abs(pendingDy) >= 1000 {
      let out = (pendingDx, pendingDy)
      pendingDx = 0
      pendingDy = 0
      lastEmitTimeMs = nowMs
      return (out, false)
    }
    return (nil, true)
  }

  /// Flushes any accumulated delta immediately (e.g. on flush timer or right
  /// before a mouse button press/release or scroll event).
  func flush(nowMs: Int64) -> (Double, Double)? {
    guard locked, pendingDx != 0 || pendingDy != 0 else { return nil }
    let out = (pendingDx, pendingDy)
    pendingDx = 0
    pendingDy = 0
    lastEmitTimeMs = nowMs
    return out
  }

  /// Converts a top-left logical viewport rect inside a window's content area
  /// into a CoreGraphics global display anchor point (top-left origin on the
  /// primary screen).
  ///
  /// - `contentFrameInScreen`: `window.convertToScreen(contentView.frame)` in Cocoa coordinates (bottom-left origin).
  /// - `primaryScreenHeight`: height of `NSScreen.screens.first!.frame`.
  /// - `viewportRect`: optional top-left logical rect inside `contentView` (from Flutter).
  static func anchorPointCG(
    contentFrameInScreen: CGRect,
    primaryScreenHeight: CGFloat,
    viewportRect: CGRect?
  ) -> CGPoint {
    let localRect: CGRect
    if let vp = viewportRect, vp.width > 1, vp.height > 1 {
      let clampedLeft = min(max(0, vp.minX), max(0, contentFrameInScreen.width - 1))
      let clampedTop = min(max(0, vp.minY), max(0, contentFrameInScreen.height - 1))
      let clampedRight = min(max(clampedLeft + 1, vp.maxX), contentFrameInScreen.width)
      let clampedBottom = min(max(clampedTop + 1, vp.maxY), contentFrameInScreen.height)
      localRect = CGRect(
        x: clampedLeft,
        y: clampedTop,
        width: clampedRight - clampedLeft,
        height: clampedBottom - clampedTop
      )
    } else {
      localRect = CGRect(origin: .zero, size: contentFrameInScreen.size)
    }
    // Flutter uses top-left origin inside contentView; Cocoa screen coordinates
    // use bottom-left origin; CoreGraphics global coordinates use top-left origin
    // relative to the primary display.
    let centerXScreen = contentFrameInScreen.minX + localRect.midX
    let centerYCocoa = contentFrameInScreen.maxY - localRect.midY
    let centerYCG = primaryScreenHeight - centerYCocoa
    return CGPoint(x: centerXScreen.rounded(), y: centerYCG.rounded())
  }
}
