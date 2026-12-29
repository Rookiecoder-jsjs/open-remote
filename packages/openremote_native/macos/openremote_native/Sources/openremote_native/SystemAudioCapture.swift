// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Foundation
import ScreenCaptureKit

/// One attempt. Only audio output is subscribed. The primary screen stream
/// keeps its own configuration, queue, lifetime and failure handler.
@available(macOS 13.0, *)
final class SystemAudioCapture: NSObject, SystemAudioSource, SCStreamDelegate, SCStreamOutput {
  private let display: SCDisplay
  private let send: (Data) -> Bool
  private let queue = DispatchQueue(label: "org.openremote.app.audio", qos: .userInitiated)
  private let lock = NSLock()
  private var cancelled = false
  // Audio queue only, including creation and disposal of the encoder.
  private var stream: SCStream?
  private var encoder: OpusEncoder?
  private var event: ((SystemAudioEvent) -> Void)?
  private var sent = false

  init(display: SCDisplay, send: @escaping (Data) -> Bool) {
    self.display = display
    self.send = send
  }

  func start(_ event: @escaping (SystemAudioEvent) -> Void) {
    queue.async { [weak self] in
      guard let self, !self.lock.withLock({ self.cancelled }) else { return }
      self.event = event
      do {
        self.encoder = try OpusEncoder { [weak self] in self?.packet($0) }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // SCK still requires a display filter. Do not request another
        // full-resolution picture or install a second screen callback.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        let filter = SCContentFilter(display: self.display, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.queue)
        self.stream = capture
        guard !self.lock.withLock({ self.cancelled }) else { return }
        capture.startCapture { [weak self, weak capture] error in
          guard let self, !self.lock.withLock({ self.cancelled }) else {
            if error == nil { capture?.stopCapture { _ in } }
            return
          }
          DispatchQueue.main.async { event(error == nil ? .started : .failed) }
        }
      } catch {
        DispatchQueue.main.async { event(.failed) }
      }
    }
  }

  func stop() {
    lock.withLock { cancelled = true }
    queue.async { [self] in
      event = nil
      encoder = nil
      let old = stream
      stream = nil
      try? old?.removeStreamOutput(self, type: .audio)
      old?.stopCapture { _ in }
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    queue.async { [weak self] in
      guard let self, self.stream === stream, let event = self.event else { return }
      DispatchQueue.main.async { event(.failed) }
    }
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    guard stream === self.stream, type == .audio, sample.isValid else { return }
    encoder?.consume(sample)
  }

  private func packet(_ data: Data) {
    // The writer enqueues without blocking. Fence old callbacks before the
    // resident host hands its pipe over to a new session.
    guard lock.withLock({ !cancelled && send(data) }), !sent, let event else { return }
    sent = true
    DispatchQueue.main.async { event(.sending) }
  }
}
