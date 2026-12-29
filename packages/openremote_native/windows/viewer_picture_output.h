// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Where the viewer's decoded pictures go: the picture window, or Flutter's
// texture while the window cannot show them.
#ifndef OPENREMOTE_NATIVE_VIEWER_PICTURE_OUTPUT_H_
#define OPENREMOTE_NATIVE_VIEWER_PICTURE_OUTPUT_H_

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>

#include "decoded_picture.h"
#include "remote_picture_surface.h"

namespace openremote_native {

// One picture is being presented and at most one newer one waits. Replacing a
// waiting picture does not skip any decoder input.
//
// SDR and HDR take the same way: the presenting thread waits until the window
// takes another picture, picks the newest and presents it. Flutter's texture
// gets every picture while a menu covers the window (or there is none).
// Only visible cutouts and the initial handoff need a slow copy. While
// fully covered, keep the latest decoded picture for on-demand refresh.
class PictureOutput {
 public:
  // All on the presenting thread.
  struct Events {
    // Converts for Flutter's texture. [copy]: the window shows the picture.
    // [taken] runs when Flutter takes it.
    std::function<bool(const DecodedPicture&, bool copy, std::function<void()> taken)> texture;
    // Handed to the window.
    std::function<void(const DecodedPicture&)> presented;
    std::function<void(int width, int height)> resized;
    std::function<void()> window_unavailable;  // For good.
    std::function<void()> device_lost;
  };

  // [surface] null: Flutter's texture only. [threaded] false: the decoder's
  // thread converts, and there is no window either.
  PictureOutput(std::shared_ptr<PictureSurface> surface, bool threaded, Events events);
  ~PictureOutput();
  PictureOutput(const PictureOutput&) = delete;
  PictureOutput& operator=(const PictureOutput&) = delete;

  // Off: SDR goes through Flutter's texture, as before the window showed it.
  static bool SdrWindowEnabled();
  // The window can be tried (it may still fail to open).
  bool has_window() const { return surface_ && threaded_; }
  // True while the native picture window is actively presenting frames.
  bool in_window() const { return active_window_.load(std::memory_order_relaxed); }

  // Decoder's thread. Pictures submitted from here on belong to a new video
  // track. [shown]: the first one is visible; [lost]: it cannot be shown.
  void StartTrack(std::function<void()> shown, std::function<void()> lost);
  uint32_t Submit(DecodedPicture picture);
  // [shown] runs once picture [serial] or a newer one is visible; replaces the
  // last request.
  void WhenShown(uint32_t serial, std::function<void()> shown);

  // Any thread: where the picture goes may have changed.
  void Wake();
  // Any thread but the presenting one: brings Flutter's texture up to date.
  void RefreshTexture();
  // Joins the thread and gives up the swap chain.
  void Stop();

 private:
  using Clock = std::chrono::steady_clock;

  void Run();
  void Step();
  bool Take();  // The waiting picture becomes the current one.
  bool Outdated();
  void ToWindow();
  void ToTexture(bool copy);
  void Shown(uint32_t serial, uint32_t track);
  void NotifyShown();
  void Lost(uint32_t track);
  void CheckDisplayed();
  void PollIn(std::chrono::milliseconds delay);

  const std::shared_ptr<PictureSurface> surface_;
  const bool threaded_;
  const Events events_;
  std::atomic<bool> active_window_{false};

  std::mutex mutex_;
  std::condition_variable changed_;
  DecodedPicture pending_;
  bool wake_ = false, redraw_ = false, refresh_ = false, stopping_ = false;
  uint32_t serial_ = 0, track_ = 0;
  std::function<void()> track_shown_, track_lost_;
  uint32_t await_serial_ = 0;
  std::function<void()> await_shown_;

  // Presenting thread only.
  DecodedPicture current_;
  bool window_due_ = false, texture_due_ = false;
  bool in_window_ = false, window_failed_ = false, device_lost_ = false;
  uint32_t window_serial_ = 0;  // The last one given to the window.
  uint32_t shown_serial_ = 0;
  uint32_t lost_track_ = 0;
  Clock::time_point window_at_{};
  int failures_ = 0;
  int width_ = 0, height_ = 0;
  Clock::time_point texture_at_{};
  std::optional<Clock::time_point> poll_at_;
  struct Sent {
    UINT present_count;
    uint32_t serial, track;
    bool hdr;
    Clock::time_point at;
  };
  std::deque<Sent> sent_;  // To the window, not reported on the screen yet.

  std::thread thread_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_VIEWER_PICTURE_OUTPUT_H_
