// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Pure state, raw-mouse delta extraction, viewport rect clamping, and
// leading-edge coalescing policy for Windows pointer lock (unit-testable
// without Win32 UI dependencies).
#ifndef OPENREMOTE_NATIVE_POINTER_LOCK_POLICY_H_
#define OPENREMOTE_NATIVE_POINTER_LOCK_POLICY_H_

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <utility>

namespace openremote_native {

struct LogicalViewportRect {
  double left = 0;
  double top = 0;
  double width = 0;
  double height = 0;

  bool Valid() const {
    return std::isfinite(left) && std::isfinite(top) &&
           std::isfinite(width) && std::isfinite(height) &&
           width > 1.0 && height > 1.0;
  }
};

struct PixelRect {
  int32_t left = 0;
  int32_t top = 0;
  int32_t right = 0;
  int32_t bottom = 0;

  bool Valid() const { return right > left && bottom > top; }
};

class PointerLockPolicy {
 public:
  explicit PointerLockPolicy(int64_t coalesce_interval_ms = 8)
      : coalesce_interval_ms_(std::max<int64_t>(1, coalesce_interval_ms)) {}

  bool locked() const { return locked_; }
  int64_t coalesce_interval_ms() const { return coalesce_interval_ms_; }

  void BeginLock() {
    locked_ = true;
    pending_dx_ = 0;
    pending_dy_ = 0;
    last_emit_ms_ = -coalesce_interval_ms_;
    has_last_abs_ = false;
  }

  void EndLock() {
    locked_ = false;
    pending_dx_ = 0;
    pending_dy_ = 0;
    has_last_abs_ = false;
  }

  struct PushResult {
    std::optional<std::pair<int32_t, int32_t>> emit;
    bool schedule_flush = false;
  };

  // Processes a WM_INPUT RAWMOUSE sample.
  // [absolute] corresponds to (RAWMOUSE::usFlags & MOUSE_MOVE_ABSOLUTE) != 0.
  // [desktop_w/h] are pixel dimensions used only when [absolute] is true.
  PushResult PushRawMouse(bool absolute, int32_t last_x, int32_t last_y,
                          int32_t desktop_w, int32_t desktop_h, int64_t now_ms) {
    if (!locked_) return {};
    int32_t dx = 0;
    int32_t dy = 0;
    if (!absolute) {
      has_last_abs_ = false;
      dx = last_x;
      dy = last_y;
    } else {
      if (desktop_w < 2 || desktop_h < 2) return {};
      const double px = static_cast<double>(last_x) * static_cast<double>(desktop_w - 1) / 65535.0;
      const double py = static_cast<double>(last_y) * static_cast<double>(desktop_h - 1) / 65535.0;
      if (!has_last_abs_) {
        has_last_abs_ = true;
        last_abs_x_ = px;
        last_abs_y_ = py;
        return {};
      }
      dx = static_cast<int32_t>(std::llround(px - last_abs_x_));
      dy = static_cast<int32_t>(std::llround(py - last_abs_y_));
      last_abs_x_ = px;
      last_abs_y_ = py;
    }
    if (dx == 0 && dy == 0) return {};

    pending_dx_ += dx;
    pending_dy_ += dy;
    const int64_t elapsed = now_ms - last_emit_ms_;
    if (elapsed >= coalesce_interval_ms_ || std::abs(pending_dx_) >= 1000 ||
        std::abs(pending_dy_) >= 1000) {
      const auto out = std::make_pair(pending_dx_, pending_dy_);
      pending_dx_ = 0;
      pending_dy_ = 0;
      last_emit_ms_ = now_ms;
      return {out, false};
    }
    return {std::nullopt, true};
  }

  std::optional<std::pair<int32_t, int32_t>> Flush(int64_t now_ms) {
    if (!locked_ || (pending_dx_ == 0 && pending_dy_ == 0)) return std::nullopt;
    const auto out = std::make_pair(pending_dx_, pending_dy_);
    pending_dx_ = 0;
    pending_dy_ = 0;
    last_emit_ms_ = now_ms;
    return out;
  }

  // Computes the client-space pixel rect to pass to ClientToScreen + ClipCursor,
  // clamped strictly inside [client_w] x [client_h].
  static PixelRect ComputeClientClipRect(int32_t client_w, int32_t client_h,
                                         double scale,
                                         std::optional<LogicalViewportRect> viewport) {
    if (client_w <= 0 || client_h <= 0) return {};
    const double effective_scale = (std::isfinite(scale) && scale > 0.0) ? scale : 1.0;
    if (!viewport || !viewport->Valid()) {
      return {0, 0, client_w, client_h};
    }
    const int32_t left = std::clamp(
        static_cast<int32_t>(std::floor(viewport->left * effective_scale)),
        0, std::max<int32_t>(0, client_w - 1));
    const int32_t top = std::clamp(
        static_cast<int32_t>(std::floor(viewport->top * effective_scale)),
        0, std::max<int32_t>(0, client_h - 1));
    const int32_t right = std::clamp(
        static_cast<int32_t>(std::ceil((viewport->left + viewport->width) * effective_scale)),
        left + 1, client_w);
    const int32_t bottom = std::clamp(
        static_cast<int32_t>(std::ceil((viewport->top + viewport->height) * effective_scale)),
        top + 1, client_h);
    return {left, top, right, bottom};
  }

 private:
  int64_t coalesce_interval_ms_;
  bool locked_ = false;
  int32_t pending_dx_ = 0;
  int32_t pending_dy_ = 0;
  int64_t last_emit_ms_ = -1000;
  bool has_last_abs_ = false;
  double last_abs_x_ = 0;
  double last_abs_y_ = 0;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_POINTER_LOCK_POLICY_H_
