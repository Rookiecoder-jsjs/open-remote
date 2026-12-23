// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// X11 RandR monitor enumeration + XDamage + MIT-SHM capture (with GetImage fallback).
#pragma once

#include "linux_desktop.h"

namespace openremote_linux {

class X11Capture final : public DesktopCapture {
 public:
  X11Capture();
  ~X11Capture();

  X11Capture(const X11Capture&) = delete;
  X11Capture& operator=(const X11Capture&) = delete;

  bool Open(const std::string& display_name = {}) override;
  void Close();

  bool IsOpen() const;
  const std::string& capture_name() const override { return capture_name_; }

  std::vector<MonitorInfo> Monitors() override;
  bool SelectMonitor(const std::string& id) override;
  MonitorInfo ActiveMonitor() const override;

  // Waits up to timeout_ms for XDamage/RandR events on the X11 socket.
  // Returns true if damage or layout change arrived (or DAMAGE is unavailable).
  bool WaitForDamage(int timeout_ms, bool* layout_changed = nullptr,
                     bool draw_cursor = false, bool force = false) override;

  // Grabs the active monitor into out_frame (32-bit BGRA).
  // When draw_cursor is true, composites the current XFixes cursor onto the image.
  bool Grab(CapturedFrame& out_frame, bool draw_cursor) override;

 private:
  struct Impl;
  Impl* impl_ = nullptr;
  std::string capture_name_ = "X11";
};

std::string SanitizeDisplayId(const std::string& raw, int fallback_index);

}  // namespace openremote_linux
