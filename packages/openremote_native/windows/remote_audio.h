// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Windows system sound and playback to speakers or a virtual microphone.
#ifndef OPENREMOTE_NATIVE_REMOTE_AUDIO_H_
#define OPENREMOTE_NATIVE_REMOTE_AUDIO_H_

#include <atomic>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace openremote_native {
bool MicrophoneConsentDenied();

const char* VirtualMicrophoneIssue();
void MarkCableRestart();

struct MicrophoneInputDevice {
  std::string uid;
  std::string name;
};

// Active Windows capture endpoints, sorted by display name.
std::vector<MicrophoneInputDevice> ListMicrophoneInputs();

// Captures a local WASAPI microphone (system default when [input_uid] is empty)
// and hands 20 ms 48 kHz stereo Opus packets (48 kbps) to [on_packet].
class MicrophoneCapture {
 public:
  enum class Error { kNone, kPermissionDenied, kInputUnavailable, kCaptureFailed };
  using OnPacket = std::function<void(const uint8_t* data, size_t size)>;
  using OnStarted = std::function<void(Error error)>;
  using OnError = std::function<void(Error error)>;

  static const char* ErrorCode(Error error);

  MicrophoneCapture(std::string input_uid, OnPacket on_packet, OnStarted on_started, OnError on_error);
  ~MicrophoneCapture();  // Stops and joins.
  MicrophoneCapture(const MicrophoneCapture&) = delete;
  MicrophoneCapture& operator=(const MicrophoneCapture&) = delete;

 private:
  void Run();
  std::string input_uid_;
  OnPacket on_packet_;
  OnStarted on_started_;
  OnError on_error_;
  std::atomic<bool> stop_{false};
  void* stop_event_ = nullptr;  // HANDLE
  std::thread thread_;
};

// Captures what the default playback device plays (WASAPI loopback) and
// hands 20 ms Opus packets to [send] on its own thread. Silence sends
// nothing. Still captures while the device is muted (the mute applies after
// the loopback point on Windows 10+; checked in Start).
class SystemAudioCapture {
 public:
  using Send = std::function<void(const uint8_t* data, size_t size)>;
  explicit SystemAudioCapture(Send send);
  ~SystemAudioCapture();  // Stops and joins.
  SystemAudioCapture(const SystemAudioCapture&) = delete;
  SystemAudioCapture& operator=(const SystemAudioCapture&) = delete;

  // Packets sent so far (diagnostics).
  uint64_t packets() const { return packets_; }

 private:
  void Run();
  Send send_;
  std::atomic<bool> stop_{false};
  std::atomic<uint64_t> packets_{0};
  std::thread thread_;
};

// Plays Opus on a WASAPI render thread. Feed packets from one thread.
class RemoteAudioPlayer {
 public:
  enum class MicrophoneStatus { kReady, kMissing, kDefaultOutput, kFailed };
  using OnMicrophoneStatus = std::function<void(MicrophoneStatus)>;

  RemoteAudioPlayer();
  // Opens only VB-CABLE. The render thread reports readiness or failure.
  explicit RemoteAudioPlayer(OnMicrophoneStatus microphone_status);
  ~RemoteAudioPlayer();
  RemoteAudioPlayer(const RemoteAudioPlayer&) = delete;
  RemoteAudioPlayer& operator=(const RemoteAudioPlayer&) = delete;

  void Decode(const uint8_t* data, size_t size);
  void SetMuted(bool muted) { muted_ = muted; }

 private:
  void Run();
  struct Decoder;
  std::unique_ptr<Decoder> decoder_;
  std::mutex mutex_;
  std::deque<float> pending_;  // Interleaved stereo.
  std::atomic<bool> muted_{false};
  std::atomic<bool> stop_{false};
  OnMicrophoneStatus microphone_status_;
  std::thread thread_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_AUDIO_H_
