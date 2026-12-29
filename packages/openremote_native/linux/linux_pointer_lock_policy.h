// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Pure state, warp-echo filtering, anchor math, and leading-edge delta
// coalescing for Linux GTK/GDK pointer lock (unit-testable without GTK).
#ifndef OPENREMOTE_LINUX_POINTER_LOCK_POLICY_H_
#define OPENREMOTE_LINUX_POINTER_LOCK_POLICY_H_

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <utility>

namespace openremote_linux {

struct LinuxPointerLockPolicy {
  int64_t coalesce_interval_ms = 8;
  bool locked = false;
  double anchor_x = 0.0;
  double anchor_y = 0.0;
  double last_x = 0.0;
  double last_y = 0.0;
  bool expecting_warp = false;
  double pending_dx = 0.0;
  double pending_dy = 0.0;
  int64_t last_emit_ms = -1000;

  struct MotionOutcome {
    std::optional<std::pair<double, double>> emit;
    bool schedule_flush = false;
    bool recenter = false;
  };

  void BeginLock(double ax, double ay) {
    locked = true;
    anchor_x = ax;
    anchor_y = ay;
    last_x = ax;
    last_y = ay;
    expecting_warp = true;
    pending_dx = 0.0;
    pending_dy = 0.0;
    last_emit_ms = -coalesce_interval_ms;
  }

  void UpdateAnchor(double ax, double ay) {
    anchor_x = ax;
    anchor_y = ay;
    if (locked) {
      last_x = ax;
      last_y = ay;
      expecting_warp = true;
    }
  }

  void EndLock() {
    locked = false;
    expecting_warp = false;
    pending_dx = 0.0;
    pending_dy = 0.0;
  }

  MotionOutcome OnMotion(double root_x, double root_y, int64_t now_ms) {
    if (!locked || !std::isfinite(root_x) || !std::isfinite(root_y)) return {};
    if (expecting_warp &&
        std::abs(root_x - anchor_x) <= 0.75 &&
        std::abs(root_y - anchor_y) <= 0.75) {
      expecting_warp = false;
      last_x = root_x;
      last_y = root_y;
      return {};
    }
    const double dx = root_x - last_x;
    const double dy = root_y - last_y;
    last_x = root_x;
    last_y = root_y;
    if (dx == 0.0 && dy == 0.0) return {};

    // Re-warp to anchor once pointer drifts away from center so it never hits
    // window or screen borders during continuous 360° movement.
    const bool need_recenter =
        std::abs(root_x - anchor_x) >= 1.0 || std::abs(root_y - anchor_y) >= 1.0;
    if (need_recenter) {
      expecting_warp = true;
      last_x = anchor_x;
      last_y = anchor_y;
    }

    pending_dx += dx;
    pending_dy += dy;
    const int64_t elapsed = now_ms - last_emit_ms;
    if (elapsed >= coalesce_interval_ms ||
        std::abs(pending_dx) >= 1000.0 || std::abs(pending_dy) >= 1000.0) {
      const auto out = std::make_pair(pending_dx, pending_dy);
      pending_dx = 0.0;
      pending_dy = 0.0;
      last_emit_ms = now_ms;
      return {out, false, need_recenter};
    }
    return {std::nullopt, true, need_recenter};
  }

  std::optional<std::pair<double, double>> Flush(int64_t now_ms) {
    if (!locked || (pending_dx == 0.0 && pending_dy == 0.0)) return std::nullopt;
    const auto out = std::make_pair(pending_dx, pending_dy);
    pending_dx = 0.0;
    pending_dy = 0.0;
    last_emit_ms = now_ms;
    return out;
  }

  static std::pair<double, double> ComputeAnchor(
      int win_origin_x, int win_origin_y, int win_w, int win_h,
      bool has_rect, double left, double top, double width, double height) {
    if (win_w <= 0 || win_h <= 0) return {static_cast<double>(win_origin_x), static_cast<double>(win_origin_y)};
    if (has_rect && std::isfinite(left) && std::isfinite(top) &&
        std::isfinite(width) && std::isfinite(height) &&
        width > 1.0 && height > 1.0) {
      const double cl = std::clamp(left, 0.0, static_cast<double>(std::max(0, win_w - 1)));
      const double ct = std::clamp(top, 0.0, static_cast<double>(std::max(0, win_h - 1)));
      const double cr = std::clamp(left + width, cl + 1.0, static_cast<double>(win_w));
      const double cb = std::clamp(top + height, ct + 1.0, static_cast<double>(win_h));
      return {
          std::round(static_cast<double>(win_origin_x) + (cl + cr) * 0.5),
          std::round(static_cast<double>(win_origin_y) + (ct + cb) * 0.5),
      };
    }
    return {
        std::round(static_cast<double>(win_origin_x) + static_cast<double>(win_w) * 0.5),
        std::round(static_cast<double>(win_origin_y) + static_cast<double>(win_h) * 0.5),
    };
  }
};

}  // namespace openremote_linux

#endif  // OPENREMOTE_LINUX_POINTER_LOCK_POLICY_H_
