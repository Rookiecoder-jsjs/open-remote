// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Outgoing remote viewer session for Windows: spawns `open-remote viewer`, decodes
// video/audio, publishes frames to Flutter's TextureRegistrar, and forwards
// input/clipboard/quality commands.
#ifndef OPENREMOTE_NATIVE_REMOTE_VIEWER_SESSION_H_
#define OPENREMOTE_NATIVE_REMOTE_VIEWER_SESSION_H_

#include <dxgi.h>
#include <flutter/texture_registrar.h>
#include <wrl/client.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <string>

#include "remote_channel_internal.h"
#include "remote_cursor_win.h"

namespace openremote_native {

class VideoTexture;
class PictureOutput;
class PictureSurface;
class MultiScreenWindows;
class WindowRemoteViewer;
class MicrophoneCapture;

// One outgoing session: `open-remote viewer` negotiates with the remote host
// and sends back its screen; we forward mouse, keyboard and clipboard.
// JSON lines go in; framed media and events come out. Platform thread,
// except the reader.
class ViewerSession : public std::enable_shared_from_this<ViewerSession> {
 public:
  ViewerSession(flutter::TextureRegistrar* textures, IDXGIAdapter* adapter, HWND window, channel_internal::EventSink sink);
  ~ViewerSession();

  int64_t texture_id() const;
  // 播放被控端声音 off: the remote's sound keeps arriving but is not played.
  void SetMuted(bool muted) { *muted_ = muted; }
  bool Start(const std::string& server, const flutter::EncodableMap& connect);
  // The picture has a window of its own for SDR too (after Start).
  bool native_video() const;
  // Where the picture window goes, and what of Flutter's lies over it. Empty
  // [bounds]: Flutter covers it all, and its texture shows the picture.
  void PictureViewport(const RECT& bounds, const std::vector<RECT>& exclusions);
  void Input(const flutter::EncodableMap& input);
  void Clipboard(const flutter::EncodableMap& clip);
  // Smooth playback (流畅优先): every decoded picture in order, one per vsync.
  void SetSmooth(bool on);
  void LaunchApp(const std::string& request, const std::string& app_id);
  void Quality(flutter::EncodableMap command);
  void SetMicrophone(bool enabled, const std::string& input_uid, bool install_driver);
  // Encodes the latest decoded frame off the platform thread and replies on main.
  void Screenshot(std::function<void(std::vector<uint8_t>, int, int)> done);
  void WindowScreenshot(int slot, std::function<void(std::vector<uint8_t>, int, int)> done);
  flutter::EncodableList WindowFrames();
  // Idempotent; the helper exits and `ended` follows.
  void Stop();

 private:
  void OpenPictureOutput();
  // Reader thread: 4:4:4 or HDR pictures follow.
  static void StartColorTrack(std::weak_ptr<ViewerSession> weak, PictureOutput& pictures, const std::string& codec,
                              const std::string& request);
  // The other displays of a multi-display session, each with its own decoder
  // and the same way to the screen as the main one.
  struct Screen;
  struct Screens;
  std::shared_ptr<Screen> OpenScreen(int slot);
  static void Retire(std::shared_ptr<Screen> screen);
  void Host(int slot, HWND window, const RECT& picture);
  static void ScreenFailed(std::weak_ptr<ViewerSession> weak);
  static void ReadLoop(std::weak_ptr<ViewerSession> weak, std::shared_ptr<VideoTexture> texture,
                       std::shared_ptr<PictureOutput> pictures, HANDLE output, std::shared_ptr<std::atomic<bool>> muted,
                       std::shared_ptr<Screens> screens,
                       std::shared_ptr<WindowRemoteViewer> window_viewer);
  void ReceiveEvent(flutter::EncodableMap event);
  void WaitForMicrophone(uint32_t epoch, UINT timeout_ms, std::string error);
  void CancelMicrophoneTimer();
  void StartMicrophoneCapture(uint32_t epoch);
  void StopMicrophone(const std::string& error = "", bool notify = true);
  void Emit(flutter::EncodableMap event);
  void Finish();

  std::shared_ptr<VideoTexture> texture_;
  flutter::TextureRegistrar* textures_;
  Microsoft::WRL::ComPtr<IDXGIAdapter> adapter_;
  std::shared_ptr<Screens> screens_;
  std::shared_ptr<MultiScreenWindows> multiscreen_windows_;
  std::shared_ptr<WindowRemoteViewer> window_viewer_;
  flutter::EncodableMap multiscreen_state_;
  bool can_control_ = false;
  bool local_cursor_stream_ = false;
  RemoteCursorCache detached_cursors_;
  channel_internal::EventSink sink_;
  HWND window_;
  // Both set once in Start; null without a usable GPU (or window).
  std::shared_ptr<PictureSurface> surface_;
  std::shared_ptr<PictureOutput> output_;
  bool hdr_ = false;
  channel_internal::Process process_;
  std::unique_ptr<channel_internal::PipeWriter> writer_;
  std::shared_ptr<std::atomic<bool>> muted_ = std::make_shared<std::atomic<bool>>(false);
  std::atomic<bool> smooth_{false};
  bool mic_available_ = false;
  uint32_t mic_sequence_ = 0;
  uint32_t mic_epoch_ = 0;
  std::string mic_input_uid_;
  UINT_PTR mic_timer_ = 0;
  std::unique_ptr<MicrophoneCapture> microphone_;
  std::shared_ptr<std::atomic<int>> mic_inflight_ = std::make_shared<std::atomic<int>>(0);
  bool closed_ = false;
  bool ended_ = false;
  bool retain_picture_ = false;
  bool waiting_for_release_ = false;
  bool native_ready_logged_ = false;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_VIEWER_SESSION_H_
