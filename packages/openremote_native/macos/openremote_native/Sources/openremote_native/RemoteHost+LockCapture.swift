// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation

@available(macOS 12.3, *)
extension RemoteHostSession {
  func startLockWatch() {
    guard lockCapture == nil else { return }
    lockCapture = LockCaptureWatch()
    lockTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
      guard let self, !self.closed else { timer.invalidate(); return }
      self.checkLockCapture()
    }
  }

  func stopLockWatch() {
    lockTimer?.invalidate()
    lockTimer = nil
    lockCapture = nil
  }

  func watchFreshPicture(_ capture: ScreenStreamer) {
    lockCapture?.arm(at: .now())
    guard let generation = lockCapture?.generation else { return }
    capture.confirmFreshPicture { [weak self, weak capture] in
      guard let self, let capture, self.streamer === capture,
            self.lockCapture?.generation == generation else { return }
      self.lockCapture?.confirm(generation)
      if self.lockCapture?.locked == false { self.stopLockWatch() }
    }
  }

  func recoverLockCapture(_ error: String) -> Bool {
    guard unlockAvailable, secondDisplay == nil,
          lockCapture != nil || unlock.consoleIsLocked == true else { return false }
    startLockWatch()
    checkLockCapture(failure: error)
    return true
  }

  private func checkLockCapture(failure: String? = nil) {
    guard !closed, lockCapture != nil else { return }
    if failure == nil && (videoPaused || stoppingForCodec || displayOperation || formatOperation || codecChange != nil) {
      return
    }
    let locked = unlock.consoleIsLocked
    guard let action = lockCapture?.update(locked: locked, at: .now(), failed: failure != nil) else { return }
    switch action {
    case .wait:
      // A stopped stream has no future samples. A merely slow one can still
      // confirm its keyframe during the remaining lock-screen grace period.
      if failure != nil, let old = streamer {
        streamer = nil
        Task { await old.stop() }
      }
    case .finish:
      finish(error: failure ?? "Screen capture did not produce a new picture")
    case .observe:
      if let capture = streamer {
        watchFreshPicture(capture)
      } else if prepareEvent == nil {
        startSessionStream()
      }
    case .restart:
      if locked == true { RemoteUnlock.wakeLoginWindow() }
      if let display = selectedDisplay, !VirtualDisplay.isUsable(display) { selectedDisplay = nil }
      // Keep the negotiated transport and original approval. During HEVC
      // preparation the same attempt still has to produce its first IDR.
      if let pending = prepareEvent {
        prepareCapture(pending)
        return
      }
      let old = streamer
      streamer = nil
      Task { @MainActor [weak self] in
        await old?.stop()
        guard let self, !self.closed, self.streamer == nil, self.prepareEvent == nil,
              self.codecChange == nil else { return }
        self.startSessionStream()
      }
    }
  }
}
