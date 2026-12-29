// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "viewer_picture_output.h"

#include <share.h>

#include <cstdio>
#include <cstdlib>
#include <string>
#include <utility>


namespace openremote_native {
namespace {

using std::chrono::milliseconds;

// How old Flutter's copy under the window may get.
constexpr milliseconds kCopyInterval{100};
constexpr milliseconds kWindowCopyInterval{250};
// Windows can leave HDR under a still picture: present it again now and then.
constexpr milliseconds kHdrInterval{500};
// Without a report by then, an SDR picture counts as shown.
constexpr milliseconds kReportLimit{500};

bool NotOlder(uint32_t serial, uint32_t than) { return static_cast<int32_t>(serial - than) >= 0; }

}  // namespace

bool PictureOutput::SdrWindowEnabled() {
  return true;
}

PictureOutput::PictureOutput(std::shared_ptr<PictureSurface> surface, bool threaded, Events events)
    : surface_(std::move(surface)), threaded_(threaded), events_(std::move(events)) {
  if (threaded_) thread_ = std::thread([this] { Run(); });
}

PictureOutput::~PictureOutput() { Stop(); }

void PictureOutput::Stop() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stopping_ = true;
  }
  changed_.notify_all();
  if (thread_.joinable()) thread_.join();
}

void PictureOutput::StartTrack(std::function<void()> shown, std::function<void()> lost) {
  std::lock_guard<std::mutex> lock(mutex_);
  // The old track's last picture stays up until the new one has a picture.
  pending_ = {};
  ++track_;
  track_shown_ = std::move(shown);
  track_lost_ = std::move(lost);
  await_serial_ = 0;
  await_shown_ = nullptr;
}

uint32_t PictureOutput::Submit(DecodedPicture picture) {
  picture.decoded_at = Clock::now();
  uint32_t serial = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (++serial_ == 0) ++serial_;
    serial = picture.serial = serial_;
    picture.track = track_;
    // The old picture's surface goes back to the pool after the lock.
    std::swap(pending_, picture);
  }
  if (threaded_) {
    changed_.notify_all();
  } else if (Take()) {
    ToTexture(false);
  }
  return serial;
}

void PictureOutput::WhenShown(uint32_t serial, std::function<void()> shown) {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    await_serial_ = serial;
    await_shown_ = std::move(shown);
    wake_ = true;
  }
  if (threaded_) {
    changed_.notify_all();
  } else {
    NotifyShown();
  }
}

void PictureOutput::Wake() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    wake_ = redraw_ = true;
  }
  changed_.notify_all();
}

void PictureOutput::RefreshTexture() {
  if (!threaded_) return;
  std::unique_lock<std::mutex> lock(mutex_);
  refresh_ = wake_ = true;
  changed_.notify_all();
  changed_.wait_for(lock, milliseconds(500), [this] { return !refresh_ || stopping_; });
}

void PictureOutput::Run() {
  const HRESULT com = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  while (true) {
    {
      std::unique_lock<std::mutex> lock(mutex_);
      const auto due = [this] { return stopping_ || wake_ || pending_.texture; };
      if (poll_at_) {
        changed_.wait_until(lock, *poll_at_, due);
      } else {
        changed_.wait(lock, due);
      }
      if (stopping_) break;
      wake_ = false;
      if (std::exchange(redraw_, false)) window_due_ = true;
    }
    poll_at_.reset();
    Step();
  }
  current_ = {};
  active_window_.store(false, std::memory_order_relaxed);
  if (surface_) surface_->Release();
  if (SUCCEEDED(com)) ::CoUninitialize();
}

void PictureOutput::PollIn(milliseconds delay) {
  const auto at = Clock::now() + delay;
  if (!poll_at_ || at < *poll_at_) poll_at_ = at;
}

bool PictureOutput::Take() {
  DecodedPicture old;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!pending_.texture) return false;
    old = std::exchange(current_, std::exchange(pending_, {}));
  }
  window_due_ = texture_due_ = true;
  return true;
}

void PictureOutput::Step() {
  auto place = PictureSurface::Place::kNone;
  if (surface_ && !window_failed_) place = surface_->place();
  bool hdr = current_.hdr, waiting = false, refresh = false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if ((waiting = pending_.texture != nullptr)) hdr = pending_.hdr;
    refresh = refresh_;
  }
  if (!hdr && !SdrWindowEnabled()) place = PictureSurface::Place::kNone;
  const bool window = place == PictureSurface::Place::kWindow || place == PictureSurface::Place::kWindowWithTexture;
  if (window != in_window_) {
    in_window_ = window;
    // Coming back: the window still has the picture from before.
    window_due_ = texture_due_ = true;
  }
  if (window && current_.hdr && Clock::now() - window_at_ >= kHdrInterval) window_due_ = true;
  if (window) {
    if (waiting || window_due_) ToWindow();
  } else {
    Take();
  }
  // ToWindow may have given the window up.
  const bool shows = in_window_ && !window_failed_;
  // Keep texture_due_ set while covered. An overlay, a screenshot or
  // fallback may need this picture even when the desktop goes quiet.
  const bool covered = shows && place == PictureSurface::Place::kWindow;
  if (current_.texture && (refresh || (texture_due_ && !covered))) {
    const bool slow = shows || place == PictureSurface::Place::kMinimized;
    const auto next = texture_at_ + (shows ? kWindowCopyInterval : kCopyInterval);
    const auto now = Clock::now();
    if (!slow || refresh || now >= next) {
      ToTexture(shows);
    } else {
      PollIn(std::chrono::ceil<milliseconds>(next - now));
    }
  }
  if (refresh) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      refresh_ = false;
    }
    changed_.notify_all();
  }
  if (shows) CheckDisplayed();
  // Nothing tells when a minimized window is restored.
  if (place == PictureSurface::Place::kMinimized) PollIn(milliseconds(100));
  if (shows && current_.hdr) PollIn(kHdrInterval);
  active_window_.store(shows, std::memory_order_relaxed);
  NotifyShown();
}

// The remote's size changed while this picture was being converted.
bool PictureOutput::Outdated() {
  std::lock_guard<std::mutex> lock(mutex_);
  return pending_.texture && (pending_.width != current_.width || pending_.height != current_.height);
}

void PictureOutput::ToWindow() {
  switch (surface_->WaitReady()) {
    case PictureSurface::Ready::kYes:
      break;
    case PictureSurface::Ready::kNotYet:
      window_due_ = true;
      PollIn(milliseconds(1));
      return;
    case PictureSurface::Ready::kStuck:
      surface_->Release();
      window_due_ = true;
      PollIn(milliseconds(50));
      return;
  }
  // Only now: a newer picture may have come during the wait.
  Take();
  if (!current_.texture || !window_due_) return;
  window_at_ = Clock::now();
  if (lost_track_ && current_.track == lost_track_) {
    window_due_ = false;
    return;
  }
  const bool fresh = current_.serial != window_serial_;
  const auto result = surface_->Present(current_, [&](ID3D11Texture2D*) {
    if (Outdated()) return false;
    return true;
  });
  switch (result) {
    case PictureSurface::Result::kPresented:
      window_due_ = false;
      failures_ = 0;
      window_serial_ = current_.serial;
      // A new chain counts from one again.
      if (!sent_.empty() && !NotOlder(surface_->present_count(), sent_.back().present_count + 1)) sent_.clear();
      sent_.push_back({surface_->present_count(), current_.serial, current_.track, current_.hdr, window_at_});
      if (sent_.size() > 16) sent_.pop_front();
      if (fresh && events_.presented) events_.presented(current_);
      if (current_.width != width_ || current_.height != height_) {
        width_ = current_.width;
        height_ = current_.height;
        events_.resized(width_, height_);
      }
      break;
    case PictureSurface::Result::kSkipped:
      break;  // The waiting one is next, without a pause.
    case PictureSurface::Result::kBusy:
      PollIn(milliseconds(2));
      break;
    case PictureSurface::Result::kNoHdr:
      // The host sends SDR next. The last picture stays up until then.
      window_due_ = false;
      Lost(current_.track);
      break;
    case PictureSurface::Result::kDeviceLost:
      window_failed_ = true;
      if (!std::exchange(device_lost_, true)) events_.device_lost();
      break;
    case PictureSurface::Result::kFailed:
      if (++failures_ < 3) {
        PollIn(milliseconds(50));
        break;
      }
      // Flutter's texture shows the picture from here on.
      window_failed_ = texture_due_ = true;
      if (current_.hdr) Lost(current_.track);
      events_.window_unavailable();
      break;
  }
}

void PictureOutput::ToTexture(bool copy) {
  if (threaded_ && Outdated()) return;
  texture_due_ = false;
  texture_at_ = Clock::now();
  const uint32_t serial = current_.serial, track = current_.track;
  std::function<void()> taken;
  if (!copy) {
    // HDR counts as shown only in the window.
    std::lock_guard<std::mutex> lock(mutex_);
    if (track == track_ && !current_.hdr) taken = std::exchange(track_shown_, nullptr);
  }
  if (!events_.texture(current_, copy, std::move(taken))) {
    if (!copy && (!current_.hdr || window_failed_)) Lost(track);
    return;
  }
  if (current_.hdr && window_failed_) Lost(track);
  if (copy) return;
  if (current_.width != width_ || current_.height != height_) {
    width_ = current_.width;
    height_ = current_.height;
    events_.resized(width_, height_);
  }
  shown_serial_ = serial;
  if (!threaded_) NotifyShown();
}

void PictureOutput::Shown(uint32_t serial, uint32_t track) {
  shown_serial_ = serial;
  std::function<void()> first;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (track == track_) first = std::exchange(track_shown_, nullptr);
  }
  if (first) first();
}

void PictureOutput::NotifyShown() {
  std::function<void()> shown;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!await_serial_ || !shown_serial_ || !NotOlder(shown_serial_, await_serial_)) return;
    await_serial_ = 0;
    shown = std::exchange(await_shown_, nullptr);
  }
  if (shown) shown();
}

void PictureOutput::Lost(uint32_t track) {
  lost_track_ = track;
  std::function<void()> lost;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (track == track_) {
      lost = std::exchange(track_lost_, nullptr);
      track_shown_ = nullptr;
    }
  }
  if (lost) lost();
}

// What was sent becomes "displayed" when Windows reports its refresh.
void PictureOutput::CheckDisplayed() {
  if (sent_.empty()) return;
  bool wanted = false;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    wanted |= track_shown_ != nullptr || await_serial_ != 0;
  }
  if (!wanted) {
    sent_.erase(sent_.begin(), sent_.end() - 1);  // For a later WhenShown.
    return;
  }
  PictureSurface::Displayed displayed;
  if (surface_->LastDisplayed(&displayed)) {
    while (!sent_.empty() && NotOlder(displayed.present_count, sent_.front().present_count)) {
      const auto sent = sent_.front();
      sent_.pop_front();
      Shown(sent.serial, sent.track);
    }
  }
  while (!sent_.empty() && !sent_.front().hdr && Clock::now() - sent_.front().at > kReportLimit) {
    const auto sent = sent_.front();
    sent_.pop_front();
    Shown(sent.serial, sent.track);
  }
  if (!sent_.empty()) PollIn(milliseconds(2));
}

}  // namespace openremote_native
