// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreGraphics
import Foundation

/// Pure geometry and delta bounds for macOS host `move-relative` injection.
enum RelativeCursorGeometry {
  static let maxDelta = 1200

  /// Clamps a relative motion delta to protocol bounds. Returns nil when zero.
  static func clampDelta(dx: Int, dy: Int) -> (dx: Int, dy: Int)? {
    let cx = min(maxDelta, max(-maxDelta, dx))
    let cy = min(maxDelta, max(-maxDelta, dy))
    guard cx != 0 || cy != 0 else { return nil }
    return (cx, cy)
  }

  /// Computes the next cursor position within online displays while keeping the
  /// full relative `(dx, dy)` available for `CGEventField.mouseEventDeltaX/Y`.
  ///
  /// If `origin + (dx, dy)` lands inside any online display, returns that point
  /// so multi-monitor cursor movement flows naturally across display edges.
  /// Otherwise clamps to the display currently containing `origin` (or the
  /// nearest display / `fallback`) so out-of-desktop coordinates are never posted.
  static func nextPosition(
    origin: CGPoint,
    dx: Int,
    dy: Int,
    displays: [CGRect],
    fallback: CGRect
  ) -> CGPoint {
    let candidate = CGPoint(x: origin.x + CGFloat(dx), y: origin.y + CGFloat(dy))
    let validDisplays = displays.filter { $0.width > 0 && $0.height > 0 }
    if validDisplays.contains(where: { containsPoint($0, candidate) }) {
      return candidate
    }
    let anchorRect =
      validDisplays.first(where: { containsPoint($0, origin) })
      ?? nearestDisplay(to: candidate, among: validDisplays)
      ?? fallback
    return clampPoint(candidate, to: anchorRect)
  }

  private static func containsPoint(_ rect: CGRect, _ point: CGPoint) -> Bool {
    guard rect.width > 0 && rect.height > 0 else { return false }
    let maxX = rect.minX + max(rect.width - 1, 0)
    let maxY = rect.minY + max(rect.height - 1, 0)
    return point.x >= rect.minX && point.x <= maxX && point.y >= rect.minY && point.y <= maxY
  }

  private static func clampPoint(_ point: CGPoint, to rect: CGRect) -> CGPoint {
    guard rect.width > 0 && rect.height > 0 else { return point }
    let maxX = rect.minX + max(rect.width - 1, 0)
    let maxY = rect.minY + max(rect.height - 1, 0)
    return CGPoint(
      x: min(max(point.x, rect.minX), maxX),
      y: min(max(point.y, rect.minY), maxY)
    )
  }

  private static func nearestDisplay(to point: CGPoint, among displays: [CGRect]) -> CGRect? {
    var best: CGRect?
    var bestDistSq = CGFloat.greatestFiniteMagnitude
    for rect in displays {
      let clamped = clampPoint(point, to: rect)
      let dx = point.x - clamped.x
      let dy = point.y - clamped.y
      let distSq = dx * dx + dy * dy
      if distSq < bestDistSq {
        bestDistSq = distSq
        best = rect
      }
    }
    return best
  }
}
