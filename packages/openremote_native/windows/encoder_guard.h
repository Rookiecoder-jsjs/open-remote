// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

namespace openremote_native::media_internal {

enum class GpuVendor : uint32_t {
  Unknown = 0,
  Amd = 0x1002,
  Nvidia = 0x10de,
  Intel = 0x8086,
};

inline GpuVendor GpuVendorFromId(uint32_t vendor_id) {
  switch (vendor_id) {
    case 0x1002: return GpuVendor::Amd;
    case 0x10de: return GpuVendor::Nvidia;
    case 0x8086: return GpuVendor::Intel;
    default: return GpuVendor::Unknown;
  }
}

enum class EncoderBackend {
  Unknown,
  NvencSdk,
  Amf,
  FfmpegAmf,
  FfmpegNvenc,
  FfmpegQsv,
  Mft,
  Software,
};

inline const char* EncoderBackendName(EncoderBackend backend) {
  switch (backend) {
    case EncoderBackend::NvencSdk: return "nvenc-sdk";
    case EncoderBackend::Amf: return "amf";
    case EncoderBackend::FfmpegAmf: return "ffmpeg-amf";
    case EncoderBackend::FfmpegNvenc: return "ffmpeg-nvenc";
    case EncoderBackend::FfmpegQsv: return "ffmpeg-qsv";
    case EncoderBackend::Mft: return "mft";
    case EncoderBackend::Software: return "software";
    case EncoderBackend::Unknown: return "";
  }
  return "";
}

inline EncoderBackend EncoderBackendFromName(std::string_view name) {
  for (const auto backend : {EncoderBackend::NvencSdk, EncoderBackend::Amf, EncoderBackend::FfmpegAmf,
                             EncoderBackend::FfmpegNvenc, EncoderBackend::FfmpegQsv, EncoderBackend::Mft,
                             EncoderBackend::Software}) {
    if (name == EncoderBackendName(backend)) return backend;
  }
  return EncoderBackend::Unknown;
}

inline bool IsHardwareBackend(EncoderBackend backend) {
  return backend != EncoderBackend::Software && backend != EncoderBackend::Unknown;
}

inline bool IsDirectBackend(EncoderBackend backend) {
  switch (backend) {
    case EncoderBackend::NvencSdk:
    case EncoderBackend::Amf:
    case EncoderBackend::FfmpegAmf:
    case EncoderBackend::FfmpegNvenc:
    case EncoderBackend::FfmpegQsv:
      return true;
    default:
      return false;
  }
}

inline bool IsFfmpegBackend(EncoderBackend backend) {
  return backend == EncoderBackend::FfmpegAmf ||
         backend == EncoderBackend::FfmpegNvenc ||
         backend == EncoderBackend::FfmpegQsv;
}

// The encoders a user may pick by hand for H.264 or H.265 on this GPU. NVENC and
// Quick Sync through FFmpeg have not run on real cards: never automatic.
inline std::vector<EncoderBackend> SelectableBackends(GpuVendor vendor, bool hevc) {
  std::vector<EncoderBackend> list;
  if (vendor == GpuVendor::Amd) list = {EncoderBackend::Amf, EncoderBackend::FfmpegAmf};
  if (vendor == GpuVendor::Nvidia) list = {EncoderBackend::FfmpegNvenc};
  if (vendor == GpuVendor::Intel) list = {EncoderBackend::FfmpegQsv};
  list.push_back(EncoderBackend::Mft);
  if (!hevc) list.push_back(EncoderBackend::Software);
  return list;
}

// Prefer the AMD SDK and FFmpeg on D3D, then fall back to system encoders.
// A [preferred] encoder that suits this GPU goes first, before the same chain.
inline std::vector<EncoderBackend> PlanEncoderBackends(GpuVendor vendor, bool hevc, bool av1, uint8_t color,
                                                       bool hardware, bool has_d3d_device,
                                                       EncoderBackend preferred = EncoderBackend::Unknown) {
  if (!hardware) {
    if (!hevc && !av1) return {EncoderBackend::Software};
    return {};
  }
  if (av1) return {EncoderBackend::Mft};
  if (color == 1) {
    // HEVC 4:4:4: try NVENC SDK directly on NVIDIA before MFT; AMD VCN/AMF
    // exposes no 4:4:4 HEVC profile, so leave MFT as the sole probe.
    std::vector<EncoderBackend> chain;
    if (has_d3d_device && vendor == GpuVendor::Nvidia) {
      chain.push_back(EncoderBackend::NvencSdk);
    }
    chain.push_back(EncoderBackend::Mft);
    return chain;
  }
  if (color == 2) {
    // HEVC Main 10 HDR10 (P010): try vendor direct SDK before MFT.
    std::vector<EncoderBackend> chain;
    if (has_d3d_device && vendor == GpuVendor::Amd) {
      chain.push_back(EncoderBackend::Amf);
    } else if (has_d3d_device && vendor == GpuVendor::Nvidia) {
      chain.push_back(EncoderBackend::NvencSdk);
    }
    chain.push_back(EncoderBackend::Mft);
    return chain;
  }

  std::vector<EncoderBackend> chain;
  if (has_d3d_device && vendor == GpuVendor::Amd) {
    chain.push_back(EncoderBackend::Amf);
    chain.push_back(EncoderBackend::FfmpegAmf);
  }
  chain.push_back(EncoderBackend::Mft);
  if (!hevc) chain.push_back(EncoderBackend::Software);
  const auto selectable = SelectableBackends(vendor, hevc);
  if (std::find(selectable.begin(), selectable.end(), preferred) != selectable.end()) {
    chain.erase(std::remove(chain.begin(), chain.end(), preferred), chain.end());
    chain.insert(chain.begin(), preferred);
  }
  return chain;
}

// Records every backend attempt / runtime downgrade for telemetry and logs.
class FallbackHistory {
 public:
  void Reset(EncoderBackend primary) {
    primary_ = primary;
    active_ = EncoderBackend::Unknown;
    events_.clear();
  }

  void RecordFailure(EncoderBackend backend, std::string_view reason) {
    std::string item = EncoderBackendName(backend);
    if (!item.empty()) {
      item.push_back(':');
      AppendSanitized(item, reason);
      if (events_.size() < 8) events_.push_back(std::move(item));
    }
  }

  void RecordActive(EncoderBackend backend) { active_ = backend; }

  EncoderBackend active() const { return active_; }
  EncoderBackend primary() const { return primary_; }
  bool fell_back() const {
    return active_ != EncoderBackend::Unknown &&
           (active_ != primary_ || !events_.empty());
  }

  std::string summary() const {
    if (!fell_back()) return {};
    std::string out;
    for (size_t i = 0; i < events_.size(); ++i) {
      if (i > 0) out.push_back(',');
      out += events_[i];
    }
    if (active_ != EncoderBackend::Unknown) {
      if (!out.empty()) out += "->";
      out += EncoderBackendName(active_);
    }
    if (out.size() > 120) out.resize(120);
    return out;
  }

 private:
  static void AppendSanitized(std::string& dst, std::string_view src) {
    for (char c : src) {
      const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.';
      dst.push_back(ok ? c : '_');
    }
  }

  EncoderBackend primary_ = EncoderBackend::Unknown;
  EncoderBackend active_ = EncoderBackend::Unknown;
  std::vector<std::string> events_;
};

// Dedicated worker thread with a per-operation watchdog timeout.
// If a synchronous vendor SDK call blocks past the timeout (e.g., hung GPU driver),
// the worker thread and its owned context are detached safely so the capture thread
// never deadlocks and can rebuild or downgrade immediately.
class WatchdogWorker {
 public:
  enum class Status {
    Ok,
    Failed,
    Timeout,
    Abandoned,
  };

  WatchdogWorker() : state_(std::make_shared<State>()) {
    auto state = state_;
    thread_ = std::thread([state = std::move(state)] { Loop(state); });
  }

  ~WatchdogWorker() { Stop(std::chrono::milliseconds(500)); }

  WatchdogWorker(const WatchdogWorker&) = delete;
  WatchdogWorker& operator=(const WatchdogWorker&) = delete;

  // Keeps an opaque owner (e.g. shared_ptr<DirectEncoder>) alive for the worker's
  // entire lifetime, even if the worker has to be detached after a watchdog timeout.
  void HoldOwner(std::shared_ptr<void> owner) {
    std::lock_guard<std::mutex> lock(state_->mutex);
    state_->owner = std::move(owner);
  }

  Status Run(std::function<bool()> task, std::chrono::milliseconds timeout) {
    std::unique_lock<std::mutex> lock(state_->mutex);
    if (abandoned_ || state_->abandoned || state_->stopping) return Status::Abandoned;
    const uint64_t id = ++state_->submitted_id;
    state_->task = std::move(task);
    state_->last_ok = false;
    state_->cv.notify_one();
    const bool done = state_->cv.wait_for(lock, timeout, [&] { return state_->completed_id >= id; });
    if (!done) {
      state_->abandoned = true;
      abandoned_ = true;
      lock.unlock();
      if (thread_.joinable()) thread_.detach();
      return Status::Timeout;
    }
    return state_->last_ok ? Status::Ok : Status::Failed;
  }

  void Stop(std::chrono::milliseconds wait_budget = std::chrono::milliseconds(500)) {
    std::unique_lock<std::mutex> lock(state_->mutex);
    if (abandoned_) return;
    state_->stopping = true;
    state_->cv.notify_one();
    const bool exited = state_->cv.wait_for(lock, wait_budget, [&] { return state_->exited; });
    if (!exited) {
      state_->abandoned = true;
      abandoned_ = true;
      lock.unlock();
      if (thread_.joinable()) thread_.detach();
      return;
    }
    lock.unlock();
    if (thread_.joinable()) thread_.join();
  }

  bool abandoned() const { return abandoned_; }

 private:
  struct State {
    std::mutex mutex;
    std::condition_variable cv;
    std::shared_ptr<void> owner;
    std::function<bool()> task;
    uint64_t submitted_id = 0;
    uint64_t completed_id = 0;
    bool last_ok = false;
    bool stopping = false;
    bool abandoned = false;
    bool exited = false;
  };

  static void Loop(std::shared_ptr<State> state) {
    uint64_t seen = 0;
    while (true) {
      std::function<bool()> task;
      uint64_t id = 0;
      {
        std::unique_lock<std::mutex> lock(state->mutex);
        state->cv.wait(lock, [&] { return state->stopping || state->abandoned || state->submitted_id > seen; });
        if (state->abandoned || (state->stopping && state->submitted_id <= seen)) {
          state->owner.reset();
          state->exited = true;
          state->cv.notify_all();
          return;
        }
        id = state->submitted_id;
        task = std::move(state->task);
        seen = id;
      }
      const bool ok = task ? task() : false;
      {
        std::lock_guard<std::mutex> lock(state->mutex);
        state->last_ok = ok;
        state->completed_id = id;
        state->cv.notify_all();
        if (state->abandoned) {
          state->owner.reset();
          state->exited = true;
          state->cv.notify_all();
          return;
        }
      }
    }
  }

  std::shared_ptr<State> state_;
  std::thread thread_;
  bool abandoned_ = false;
};

// Decides whether a failing direct encoder should be rebuilt once or downgraded
// to the next backend in the fallback chain.
enum class HealthAction {
  None,
  RebuildSame,
  Downgrade,
};

class EncoderHealthGuard {
 public:
  using Clock = std::chrono::steady_clock;

  struct Config {
    int max_rebuilds_per_backend = 1;
    int consecutive_failures_to_downgrade = 2;
    int healthy_frames_to_clear_streak = 30;
    std::chrono::seconds rebuild_reset_after{60};
  };

  EncoderHealthGuard() : config_() {}
  explicit EncoderHealthGuard(Config config) : config_(config) {}

  void ResetForBackend() {
    consecutive_failures_ = 0;
    rebuilds_on_backend_ = 0;
    healthy_streak_ = 0;
    last_rebuild_at_ = {};
  }

  void RecordSuccess(Clock::time_point now) {
    consecutive_failures_ = 0;
    ++healthy_streak_;
    if (rebuilds_on_backend_ > 0 && last_rebuild_at_ != Clock::time_point{} &&
        now - last_rebuild_at_ >= config_.rebuild_reset_after &&
        healthy_streak_ >= config_.healthy_frames_to_clear_streak) {
      rebuilds_on_backend_ = 0;
    }
  }

  HealthAction RecordFailure(bool is_timeout, Clock::time_point now) {
    healthy_streak_ = 0;
    ++consecutive_failures_;
    if (consecutive_failures_ >= config_.consecutive_failures_to_downgrade ||
        rebuilds_on_backend_ >= config_.max_rebuilds_per_backend) {
      return HealthAction::Downgrade;
    }
    // Single timeout or single hard encode error gets one rebuild attempt.
    (void)is_timeout;
    ++rebuilds_on_backend_;
    last_rebuild_at_ = now;
    return HealthAction::RebuildSame;
  }

  int consecutive_failures() const { return consecutive_failures_; }
  int rebuilds_on_backend() const { return rebuilds_on_backend_; }

 private:
  Config config_;
  int consecutive_failures_ = 0;
  int rebuilds_on_backend_ = 0;
  int healthy_streak_ = 0;
  Clock::time_point last_rebuild_at_{};
};

// Verifies that actual encoded output tracks a new target bitrate within 1-2s.
// Avoids false triggers on static/low-motion desktops with 0% filler.
enum class BitrateAction {
  None,
  ReopenWithIdr,
};

class BitrateComplianceMonitor {
 public:
  using Clock = std::chrono::steady_clock;

  struct Config {
    std::chrono::milliseconds settle_delay{250};
    std::chrono::milliseconds measure_window{1500};
    std::chrono::milliseconds reopen_cooldown{5000};
    int min_frames_for_overshoot = 10;
    int min_frames_for_stuck_low = 20;
    double overshoot_ratio = 1.45;
    double overshoot_min_excess_bps = 400000.0;
    double raise_check_ratio = 1.80;
    double saturated_floor_ratio = 0.85;
    double stuck_old_cap_ceiling = 1.15;
  };

  BitrateComplianceMonitor() : config_() {}
  explicit BitrateComplianceMonitor(Config config) : config_(config) {}

  void Reset(int initial_target_bps, Clock::time_point now) {
    target_bps_ = initial_target_bps;
    previous_target_bps_ = 0;
    previous_saturated_ = false;
    check_armed_ = false;
    window_bytes_ = 0;
    window_frames_ = 0;
    rolling_start_ = now;
    rolling_bytes_ = 0;
    rolling_frames_ = 0;
    last_window_bps_ = 0.0;
    last_window_frames_ = 0;
    last_reopen_at_ = {};
  }

  // Called after reopening the encoder with the new target bitrate.
  void OnReopened(int target_bps, Clock::time_point now) {
    target_bps_ = target_bps;
    previous_target_bps_ = 0;
    previous_saturated_ = false;
    check_armed_ = false;
    window_bytes_ = 0;
    window_frames_ = 0;
    rolling_start_ = now;
    rolling_bytes_ = 0;
    rolling_frames_ = 0;
    last_window_bps_ = 0.0;
    last_window_frames_ = 0;
    last_reopen_at_ = now;
  }

  BitrateAction OnBitrateRequested(int new_target_bps, bool driver_accepted, Clock::time_point now) {
    if (new_target_bps <= 0) return BitrateAction::None;
    const bool in_cooldown = last_reopen_at_ != Clock::time_point{} &&
                             now - last_reopen_at_ < config_.reopen_cooldown;
    const int old_target = target_bps_;
    int recent_frames = 0;
    const double recent_bps = CurrentRollingBps(now, &recent_frames);
    const bool was_saturated = old_target > 0 && recent_frames >= config_.min_frames_for_overshoot &&
                               recent_bps >= old_target * config_.saturated_floor_ratio;

    target_bps_ = new_target_bps;
    if (!driver_accepted) {
      check_armed_ = false;
      if (!in_cooldown) {
        last_reopen_at_ = now;
        return BitrateAction::ReopenWithIdr;
      }
      return BitrateAction::None;
    }

    if (old_target == new_target_bps) return BitrateAction::None;
    previous_target_bps_ = old_target;
    previous_saturated_ = was_saturated;
    check_armed_ = true;
    window_start_ = now + config_.settle_delay;
    window_end_ = window_start_ + config_.measure_window;
    window_bytes_ = 0;
    window_frames_ = 0;
    return BitrateAction::None;
  }

  BitrateAction OnEncodedFrame(size_t bytes, bool is_keyframe, Clock::time_point now) {
    // Track rolling 1s rate for saturation awareness prior to bitrate raises.
    if (rolling_start_ == Clock::time_point{}) rolling_start_ = now;
    if (now - rolling_start_ >= std::chrono::seconds(1)) {
      const double secs = std::chrono::duration<double>(now - rolling_start_).count();
      if (secs > 0.1) {
        last_window_bps_ = static_cast<double>(rolling_bytes_) * 8.0 / secs;
        last_window_frames_ = rolling_frames_;
      }
      rolling_start_ = now;
      rolling_bytes_ = 0;
      rolling_frames_ = 0;
    }
    rolling_bytes_ += bytes;
    ++rolling_frames_;

    if (!check_armed_ || now < window_start_) return BitrateAction::None;
    // Exclude a solitary forced/recovery keyframe spike from overshoot math if we
    // haven't seen inter frames yet, while still counting non-keyframe output.
    if (!is_keyframe || window_frames_ > 0) {
      window_bytes_ += bytes;
      ++window_frames_;
    }

    if (now < window_end_) return BitrateAction::None;

    check_armed_ = false;
    const bool in_cooldown = last_reopen_at_ != Clock::time_point{} &&
                             now - last_reopen_at_ < config_.reopen_cooldown;
    if (in_cooldown || target_bps_ <= 0) return BitrateAction::None;

    const double secs = std::chrono::duration<double>(now - window_start_).count();
    if (secs <= 0.1) return BitrateAction::None;
    const double actual_bps = static_cast<double>(window_bytes_) * 8.0 / secs;

    // 1) Overshoot check (driver ignored a downward rate change or stays wildly over target).
    if (window_frames_ >= config_.min_frames_for_overshoot &&
        actual_bps > static_cast<double>(target_bps_) * config_.overshoot_ratio &&
        actual_bps - static_cast<double>(target_bps_) >= config_.overshoot_min_excess_bps) {
      last_reopen_at_ = now;
      return BitrateAction::ReopenWithIdr;
    }

    // 2) Stuck-at-old-low-cap check (driver ignored a large upward rate change while
    //    source content was actively saturating the previous lower cap).
    if (previous_saturated_ && previous_target_bps_ > 0 &&
        window_frames_ >= config_.min_frames_for_stuck_low &&
        static_cast<double>(target_bps_) >= static_cast<double>(previous_target_bps_) * config_.raise_check_ratio &&
        actual_bps >= static_cast<double>(previous_target_bps_) * config_.saturated_floor_ratio &&
        actual_bps <= static_cast<double>(previous_target_bps_) * config_.stuck_old_cap_ceiling) {
      last_reopen_at_ = now;
      return BitrateAction::ReopenWithIdr;
    }

    return BitrateAction::None;
  }

  bool armed() const { return check_armed_; }
  int target_bps() const { return target_bps_; }

 private:
  double CurrentRollingBps(Clock::time_point now, int* frames_out) const {
    const double secs = std::chrono::duration<double>(now - rolling_start_).count();
    if (secs >= 0.4 && rolling_frames_ >= 5) {
      if (frames_out) *frames_out = rolling_frames_;
      return static_cast<double>(rolling_bytes_) * 8.0 / secs;
    }
    if (frames_out) *frames_out = last_window_frames_;
    return last_window_bps_;
  }

  Config config_;
  int target_bps_ = 0;
  int previous_target_bps_ = 0;
  bool previous_saturated_ = false;
  bool check_armed_ = false;
  Clock::time_point window_start_{};
  Clock::time_point window_end_{};
  size_t window_bytes_ = 0;
  int window_frames_ = 0;
  Clock::time_point rolling_start_{};
  size_t rolling_bytes_ = 0;
  int rolling_frames_ = 0;
  double last_window_bps_ = 0.0;
  int last_window_frames_ = 0;
  Clock::time_point last_reopen_at_{};
};

}  // namespace openremote_native::media_internal
