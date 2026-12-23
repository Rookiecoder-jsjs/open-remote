// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include "linux_json.h"
#include <memory>
#include <cstdint>
#include <string>
#include <vector>

namespace openremote_linux {

struct MonitorInfo {
  std::string id;
  std::string name;
  int x = 0;
  int y = 0;
  int width = 0;
  int height = 0;
  bool primary = false;
  int refresh_millihz = 60000;
};

struct CapturedFrame {
  int width = 0;
  int height = 0;
  int stride = 0;
  std::vector<uint8_t> bgra;
  // Wayland lends the completed SHM surface until the next capture operation.
  // Only the synchronous encoder may read it. X11 owns its writable storage.
  const uint8_t* borrowed = nullptr;
  const uint8_t* pixels() const { return borrowed ? borrowed : bgra.data(); }
  void Borrow(const uint8_t* base, int w, int h, int pitch, bool inverted) {
    width = w;
    height = h;
    stride = inverted ? -pitch : pitch;
    borrowed = inverted ? base + static_cast<size_t>(h - 1) * pitch : base;
  }
};

class DesktopCapture {
 public:
  virtual ~DesktopCapture() = default;
  virtual bool Open(const std::string& display_name = {}) = 0;
  virtual const std::string& capture_name() const = 0;
  virtual std::vector<MonitorInfo> Monitors() = 0;
  virtual bool SelectMonitor(const std::string& id) = 0;
  virtual MonitorInfo ActiveMonitor() const = 0;
  virtual bool WaitForDamage(int timeout_ms, bool* layout_changed,
                             bool draw_cursor, bool force) = 0;
  virtual bool Grab(CapturedFrame& out_frame, bool draw_cursor) = 0;
};

class DesktopInput {
 public:
  virtual ~DesktopInput() = default;
  virtual bool Start(const std::string& display_name = {}) = 0;
  virtual void Stop() = 0;
  virtual void SetMonitor(const MonitorInfo& monitor) = 0;
  virtual void SetEnabled(bool enabled) = 0;
  virtual void Handle(const JsonObject& input) = 0;
  virtual void ReleaseAll() = 0;
};

bool IsWaylandSession();
std::unique_ptr<DesktopCapture> CreateCapture();
std::unique_ptr<DesktopInput> CreateInput();

}  // namespace openremote_linux
