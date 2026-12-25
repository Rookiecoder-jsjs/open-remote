// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation

/// The event thread may outlive the curtain, including when tap creation is slow.
/// It retains only this cancellation state, never the owner that calls stop().
final class PrivacyInputLoop {
  // Accessed only on the event thread, including the tap-disabled callback.
  var port: CFMachPort?

  private let lock = NSLock()
  private var stopped = false
  private var loop: CFRunLoop?

  var isStopped: Bool {
    lock.lock()
    defer { lock.unlock() }
    return stopped
  }

  /// Called on the event thread after installing its source.
  func run(ready: DispatchSemaphore) {
    lock.lock()
    guard !stopped else {
      lock.unlock()
      ready.signal()
      return
    }
    loop = CFRunLoopGetCurrent()
    lock.unlock()
    ready.signal()
    CFRunLoopRun()
    lock.lock()
    loop = nil
    stopped = true
    lock.unlock()
  }

  func stop() {
    lock.lock()
    stopped = true
    let current = loop
    loop = nil
    lock.unlock()
    guard let current else { return }
    // A direct CFRunLoopStop between ready.signal() and CFRunLoopRun() is lost.
    // Queue the stop on the tap's own thread, even if it hasn't started pumping.
    CFRunLoopPerformBlock(current, CFRunLoopMode.defaultMode.rawValue) {
      CFRunLoopStop(CFRunLoopGetCurrent())
    }
    CFRunLoopWakeUp(current)
  }
}
