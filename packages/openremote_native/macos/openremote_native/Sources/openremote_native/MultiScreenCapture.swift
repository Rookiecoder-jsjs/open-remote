// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreGraphics
import Foundation

@available(macOS 12.3, *)
final class MultiScreenCapture {
  private final class Lane {
    let epoch: UInt32
    let display: CGDirectDisplayID
    var limitWidth: Int
    var limitHeight: Int
    var fps: Int
    var codec: String
    var bitrate: Int
    var cursor: Bool
    var exclusions: () -> [CGWindowID]
    var capture: ScreenStreamer?
    var task: Task<Void, Never>?

    init(epoch: UInt32, display: CGDirectDisplayID, limitWidth: Int, limitHeight: Int,
         fps: Int, codec: String, bitrate: Int, cursor: Bool, exclusions: @escaping () -> [CGWindowID]) {
      self.epoch = epoch
      self.display = display
      self.limitWidth = limitWidth
      self.limitHeight = limitHeight
      self.fps = fps
      self.codec = codec
      self.bitrate = bitrate
      self.cursor = cursor
      self.exclusions = exclusions
    }
  }

  private var stopping: Task<Void, Never>?
  private var lanes: [UInt8: Lane] = [:]

  func start(slot: UInt8, epoch: UInt32, display: CGDirectDisplayID, limitWidth: Int = 7680, limitHeight: Int = 4320,
             fps: Int, codec: String = "h264", bitrate: Int, cursor: Bool, writer: RemoteFrameWriter,
             exclusions: @escaping () -> [CGWindowID]) {
    guard (1...3).contains(slot), epoch != 0, lanes[slot] == nil else { return }
    let primaryWidth = (320...7680).contains(limitWidth) ? limitWidth : 7680
    let primaryHeight = (240...7680).contains(limitHeight) ? limitHeight : 4320
    let primaryFPS = min(max(fps, 15), 240)
    let targetCodec = codec == "h265" ? "h265" : "h264"
    let lane = Lane(epoch: epoch, display: display, limitWidth: primaryWidth, limitHeight: primaryHeight,
                    fps: primaryFPS, codec: targetCodec, bitrate: bitrate, cursor: cursor, exclusions: exclusions)
    lanes[slot] = lane
    launch(slot: slot, lane: lane, writer: writer)
  }

  private func launch(slot: UInt8, lane: Lane, writer: RemoteFrameWriter) {
    let epoch = lane.epoch
    let display = lane.display
    var wireEpoch = epoch.bigEndian
    var header = Data([slot])
    withUnsafeBytes(of: &wireEpoch) { header.append(contentsOf: $0) }
    let prefix = header
    let failed: (String) -> Void = {
      writer.sendJSON(["kind": "multiscreen-worker", "epoch": epoch, "slot": slot, "error": $0])
    }
    let primaryWidth = lane.limitWidth
    let primaryHeight = lane.limitHeight
    let primaryFPS = lane.fps
    let primaryCodec = lane.codec
    var attempts: [(String, Int, Int, Int)] = [(primaryCodec, primaryWidth, primaryHeight, primaryFPS)]
    if primaryCodec == "h265" {
      attempts.append(("h264", primaryWidth, primaryHeight, primaryFPS))
    }
    attempts.append(("h264", 1280, 720, min(primaryFPS, 12)))
    let prior = stopping
    lane.task = Task { @MainActor [weak self, weak lane] in
      guard let self, let lane else { return }
      await prior?.value
      for (codec, width, height, targetFPS) in attempts {
        if Task.isCancelled || self.lanes[slot] !== lane { return }
        let capture = ScreenStreamer { [weak self, weak lane] capture, error in
          guard let self, let lane, self.lanes[slot] === lane, lane.capture === capture else { return }
          failed(error.localizedDescription)
        }
        lane.capture = capture
        capture.setShowsCursor(lane.cursor)
        capture.excludedWindows = lane.exclusions
        do {
          guard VirtualDisplay.isUsable(display) else { throw RemoteMediaError.noDisplay }
          try await capture.start(
            codec: codec, limitWidth: width, limitHeight: height,
            fps: targetFPS, bitrate: max(300_000, lane.bitrate), display: display,
            video: { writer.send(RemoteFrame.multiscreen, prefix + $0) },
            reportFrameAverages: { _, _, _, _, _ in })
          if Task.isCancelled || self.lanes[slot] !== lane {
            await capture.stop()
          } else {
            writer.sendJSON([
              "kind": "multiscreen-worker", "epoch": epoch, "slot": slot,
              "encoder": capture.encoderName, "capture": "ScreenCaptureKit",
            ])
            self.apply(lane, failed: failed)
          }
          return
        } catch {
          await capture.stop()
        }
      }
      if !Task.isCancelled, self.lanes[slot] === lane { failed("auxiliary encoder unavailable") }
    }
  }

  func updateFormat(slot: UInt8, epoch: UInt32, limitWidth: Int, limitHeight: Int, fps: Int, codec: String?,
                    writer: RemoteFrameWriter) {
    guard let lane = lanes[slot], lane.epoch == epoch else { return }
    let nextW = (320...7680).contains(limitWidth) ? limitWidth : lane.limitWidth
    let nextH = (240...7680).contains(limitHeight) ? limitHeight : lane.limitHeight
    let nextFPS = fps > 0 ? min(max(fps, 15), 240) : lane.fps
    let nextCodec = (codec == "h265" || codec == "h264") ? codec! : lane.codec
    guard nextW != lane.limitWidth || nextH != lane.limitHeight || nextFPS != lane.fps || nextCodec != lane.codec else {
      return
    }
    lane.limitWidth = nextW
    lane.limitHeight = nextH
    lane.fps = nextFPS
    lane.codec = nextCodec
    let oldTask = lane.task
    let oldCapture = lane.capture
    oldTask?.cancel()
    lane.capture = nil
    let prior = stopping
    stopping = Task { @MainActor in
      await prior?.value
      await oldCapture?.stop()
      await oldTask?.value
    }
    launch(slot: slot, lane: lane, writer: writer)
  }

  private func apply(_ lane: Lane, failed: @escaping (String) -> Void) {
    lane.capture?.setVideoPaused(lane.bitrate == 0)
    guard lane.bitrate > 0 else { return }
    lane.capture?.setBitrate(lane.bitrate) { [weak lane] ok in
      if !ok, lane != nil { failed("auxiliary bitrate rejected") }
    }
  }

  func rate(slot: UInt8, epoch: UInt32, bitrate: Int, writer: RemoteFrameWriter) {
    guard let lane = lanes[slot], lane.epoch == epoch else { return }
    lane.bitrate = bitrate
    guard lane.task?.isCancelled == false else { return }
    if let capture = lane.capture, capture.display != 0 {
      apply(lane) {
        writer.sendJSON(["kind": "multiscreen-worker", "epoch": epoch, "slot": slot, "error": $0])
      }
    }
  }

  func keyframe(_ slot: UInt8) { lanes[slot]?.capture?.requestKeyframe() }

  func cursor(_ show: Bool) {
    for lane in lanes.values {
      lane.cursor = show
      lane.capture?.setShowsCursor(show)
    }
  }

  func updateExclusions(_ done: @escaping () -> Void = {}) {
    let captures = lanes.values.compactMap(\.capture)
    guard !captures.isEmpty else { return done() }
    let group = DispatchGroup()
    for capture in captures {
      group.enter()
      capture.updateExclusions { group.leave() }
    }
    group.notify(queue: .main, execute: done)
  }

  func drain() async { await stopping?.value }

  func stop(epoch: UInt32? = nil) {
    for (slot, lane) in Array(lanes) where epoch == nil || epoch == lane.epoch {
      lanes.removeValue(forKey: slot)
      lane.task?.cancel()
      let prior = stopping
      stopping = Task { @MainActor in
        await prior?.value
        await lane.capture?.stop()
        await lane.task?.value
      }
    }
  }
}
