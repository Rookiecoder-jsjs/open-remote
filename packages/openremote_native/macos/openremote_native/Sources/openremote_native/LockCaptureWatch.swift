// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation

/// One recovery per side of the lock boundary. No idle timer on a healthy
/// still picture. Time out missing pictures even when SCK never reports a stop.
struct LockCaptureWatch {
  enum Action { case wait, observe, restart, finish }
  private(set) var locked = true
  private(set) var generation = 0
  private var due: DispatchTime?
  private var retried = false
  private var expires: DispatchTime?

  mutating func arm(at now: DispatchTime) {
    generation += 1
    due = now + .seconds(2)
    if expires == nil { expires = now + .seconds(25) }
  }

  mutating func confirm(_ id: Int) {
    guard id == generation else { return }
    due = nil
    expires = nil
  }

  mutating func update(locked current: Bool?, at now: DispatchTime, failed: Bool = false) -> Action {
    if let current, current != locked {
      locked = current
      retried = false
      expires = nil
      arm(at: now)
      if !failed { return .observe }
    }
    if let expires, now >= expires { return .finish }
    guard failed || (due.map { now >= $0 } ?? false) else { return .wait }
    due = nil
    if expires == nil { expires = now + .seconds(25) }
    if retried { return locked ? .wait : .finish }
    generation += 1
    retried = true
    return .restart
  }
}
