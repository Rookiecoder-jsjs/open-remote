// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation

protocol SystemAudioSource: AnyObject {
  func start(_ event: @escaping (SystemAudioEvent) -> Void)
  func stop()
}

enum SystemAudioEvent { case started, sending, failed }

/// Owned by one host session, on the main queue. Neither video startup nor
/// teardown waits for a response from the audio capture service.
final class SystemAudioRecovery {
  typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void
  private let make: () -> SystemAudioSource?
  private let changed: (Bool) -> Void
  private let schedule: Schedule
  private var source: SystemAudioSource?
  private var generation = 0
  private var starting = false
  private var interrupted = false
  private var delay: TimeInterval = 2
  private var closed = false

  init(make: @escaping () -> SystemAudioSource?, changed: @escaping (Bool) -> Void,
       schedule: @escaping Schedule = { seconds, work in
         DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
       }) {
    self.make = make
    self.changed = changed
    self.schedule = schedule
  }

  func start() {
    guard generation == 0, !closed else { return }
    attempt()
  }

  func stop() {
    closed = true
    generation += 1
    source?.stop()
    source = nil
  }

  private func attempt() {
    generation += 1
    let id = generation
    guard let next = make() else { return retry() }
    source = next
    starting = true
    next.start { [weak self] event in
      guard let self, self.generation == id else { return }
      switch event {
      case .failed: self.retry()
      case .started: self.starting = false
      case .sending:
        self.starting = false
        self.delay = 2
        // An accepted start request alone is not evidence of resumed sound.
        if self.interrupted {
          self.interrupted = false
          self.changed(true)
        }
      }
    }
    // A cold CoreAudio start can take ~14s. Report the delay, but don't
    // stack new requests on top of a still-pending activation.
    schedule(3) { [weak self] in
      guard let self, self.generation == id, self.starting else { return }
      self.reportInterruption()
    }
    schedule(20) { [weak self] in
      guard let self, self.generation == id, self.starting else { return }
      self.retry()
    }
  }

  private func reportInterruption() {
    guard !interrupted else { return }
    interrupted = true
    changed(false)
  }

  private func retry() {
    generation += 1
    let id = generation
    source?.stop()
    source = nil
    reportInterruption()
    schedule(delay) { [weak self] in
      guard let self, self.generation == id, !self.closed else { return }
      self.attempt()
    }
    delay = min(delay * 2, 30)
  }
}
