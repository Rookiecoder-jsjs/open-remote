// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Internal platform-thread dispatch, logging, and child-process pipe helpers
// shared across the Windows remote channel translation units.
#ifndef OPENREMOTE_NATIVE_REMOTE_CHANNEL_INTERNAL_H_
#define OPENREMOTE_NATIVE_REMOTE_CHANNEL_INTERNAL_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/encodable_value.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

namespace openremote_native {
namespace channel_internal {

constexpr uint8_t kVideo = 1;
constexpr uint8_t kAudio = 2;
constexpr uint8_t kCommand = 3;
constexpr uint8_t kClipboard = 4;
constexpr uint8_t kVideoAV1 = 5;
constexpr uint8_t kClipboardRich = 6;
constexpr uint8_t kVideoTimed = 8;
constexpr uint8_t kVideoAV1Timed = 9;
constexpr uint8_t kVideoMultiScreen = 10;
constexpr uint8_t kVideoWindow = 11;
constexpr uint8_t kWindowControl = 12;
constexpr size_t kWindowControlMax = 64 * 1024;
constexpr size_t kMaxFrame = 4 * 1024 * 1024;

using EventSink = std::function<void(flutter::EncodableMap)>;

// Call on the platform thread (it pumps the messages).
void InitMainThread();
HWND ClipboardOwner();
void OnMain(std::function<void()> task);

std::wstring Wide(const std::string& utf8);
std::string Utf8(const std::wstring& wide);
std::string NewId();

inline flutter::EncodableValue V(const char* s) { return flutter::EncodableValue(s); }

// `open-remote.exe` next to the app, or OPENREMOTE_HELPER while developing.
std::wstring HelperPath();

struct Process {
  HANDLE process = nullptr;
  HANDLE input = nullptr;   // Our end of its stdin.
  HANDLE output = nullptr;  // Our end of its stdout.
};

std::wstring CodecsArgument(bool hevc, bool av1 = false);

bool Spawn(const std::wstring& arguments, Process* out);
// Call on the platform thread. The callback runs there after the user's setup.
void InstallVirtualMicrophone(std::function<void(const char*)> completion, std::wstring zip = {},
                              std::function<void()> on_install = {}, bool repair = false);
std::string MicrophoneInstallProgress();
// The same for the virtual controller driver. Call from any thread.
void InstallGamepadDriver(std::function<void(const char*)> completion);
bool ReadExactly(HANDLE pipe, uint8_t* data, size_t count);
// Ends [process] if it has not exited within [ms].
void TerminateLater(HANDLE process, DWORD ms);

// Writes to a child's stdin off the platform thread. At most two video
// frames wait; later ones are refused (the encoder then sends a keyframe).
class PipeWriter {
 public:
  explicit PipeWriter(HANDLE pipe);
  ~PipeWriter();
  std::shared_ptr<PipeWriter> Successor();

  bool Send(std::string bytes, bool video = false);
  bool Frame(uint8_t kind, const uint8_t* data, size_t size);
  void FrameJson(const flutter::EncodableMap& value);
  void Line(const flutter::EncodableMap& value);
  // Writes what is queued, then closes the pipe.
  void Close();

 private:
  struct State;
  explicit PipeWriter(std::shared_ptr<State> state) : state_(std::move(state)) {}
  bool retired_ = false;  // under State::mutex
  static void Run(std::shared_ptr<State> state);
  std::shared_ptr<State> state_;
};

// OPENREMOTE_REMOTE_LOG=1: diagnosis lines in %TEMP%\openremote_remote.log.
void LogLine(const char* tag, const char* line);
void RemoteLog(const char* line);

}  // namespace channel_internal
}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_CHANNEL_INTERNAL_H_
