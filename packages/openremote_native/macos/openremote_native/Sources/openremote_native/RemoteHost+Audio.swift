// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AppKit
import Foundation

@available(macOS 12.3, *)
extension RemoteHostSession {
  func startMicrophone(epoch: UInt32, installDriver: Bool) {
    stopMicrophone()
    microphoneEpoch = epoch
    if let device = RemoteMicrophoneDevice.blackHole() {
      playMicrophone(device: device, epoch: epoch)
      return
    }
    guard installDriver else {
      microphoneFailed(epoch: epoch, error: "no-virtual-device")
      return
    }
    writer.sendJSON(["kind": "microphone-setup", "epoch": epoch, "stage": "download"])
    microphoneSetup = Task { @MainActor [weak self] in
      do {
        let device = try await RemoteMicrophoneSetup.prepare {
          guard let self, self.microphoneEpoch == epoch else { return }
          self.writer.sendJSON(["kind": "microphone-setup", "epoch": epoch, "stage": "install"])
        }
        guard let self, !Task.isCancelled, self.microphoneEpoch == epoch else { return }
        self.microphoneSetup = nil
        self.playMicrophone(device: device, epoch: epoch)
      } catch {
        guard !Task.isCancelled else { return }
        self?.microphoneFailed(epoch: epoch,
          error: (error as? RemoteMicrophoneSetup.Failure)?.rawValue ?? "virtual-device-install-failed")
      }
    }
  }

  func playMicrophone(device: UInt32, epoch: UInt32) {
    let player = RemoteAudioPlayer(device: device) { [weak self] in
      DispatchQueue.main.async { self?.microphoneFailed(epoch: epoch) }
    }
    microphone = player
    MicrophoneStartGate.shared.start(open: { player.start(completion: $0) }) { [weak self, weak player] started in
      guard let self, let player, self.microphone === player, self.microphoneEpoch == epoch else { return }
      if started {
        self.writer.sendJSON(["kind": "microphone-ready", "epoch": epoch])
      } else {
        self.microphoneFailed(epoch: epoch)
      }
    }
  }

  func microphoneFailed(epoch: UInt32, error: String = "virtual-device-failed") {
    guard microphoneEpoch == epoch else { return }
    stopMicrophone()
    if error.hasPrefix("mic-") {
      writer.sendJSON(["kind": "microphone-error", "epoch": epoch, "error": "virtual-device-install-failed", "detail": error])
    } else {
      writer.sendJSON(["kind": "microphone-error", "epoch": epoch, "error": error])
    }
  }

  func stopMicrophone() {
    microphoneEpoch = nil
    microphoneSetup?.cancel()
    microphoneSetup = nil
    microphone?.stop()
    microphone = nil
    if microphoneInputRouted {
      microphoneInputRouted = false
      RemoteMicrophoneInputRoute.shared.release(for: ObjectIdentifier(self))
    }
  }

  func startCursorStream() {
    guard cursorTimer == nil else { return }
    let sampler = RemoteCursorSampler()
    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
      guard let self, !self.closed,
        let state = sampler.sample(
          display: self.streamer?.display ?? 0, now: ProcessInfo.processInfo.systemUptime
        ) else { return }
      let available = state["available"] as? Bool == true
      if self.cursorOverlayActive != available {
        self.cursorOverlayActive = available
        self.streamer?.setShowsCursor(self.remoteCursor && !available)
      }
      self.writer.sendJSON(["kind": "cursor-state", "cursor": state])
    }
    cursorTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func stopCursorStream() {
    cursorTimer?.invalidate()
    cursorTimer = nil
    cursorOverlayActive = false
    streamer?.setShowsCursor(remoteCursor)
  }

  func clipboard(_ message: [String: Any]) {
    let pasteboard = NSPasteboard.general
    let reply: [String: Any]
    switch message["action"] as? String {
    case "read":
      if let text = pasteboard.string(forType: .string), text.utf8.count <= 4096 {
        reply = ["action": "text", "text": text]
      } else {
        reply = ["action": "unavailable"]
      }
    case "write":
      let text = message["text"] as? String ?? ""
      guard text.utf8.count <= 4096 else { return }
      pasteboard.clearContents()
      reply = ["action": pasteboard.setString(text, forType: .string) ? "written" : "unavailable"]
    default:
      return
    }
    if let data = try? JSONSerialization.data(withJSONObject: reply) { writer.send(RemoteFrame.clipboard, data) }
  }
}
