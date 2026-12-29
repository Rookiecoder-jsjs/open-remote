// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// XTest keyboard and mouse input injector on a dedicated X11 connection/thread.
#pragma once

#include "linux_json.h"
#include "linux_x11_capture.h"

#include <cstdint>
#include <string>

namespace openremote_linux {

class X11Input {
 public:
  X11Input();
  ~X11Input();

  X11Input(const X11Input&) = delete;
  X11Input& operator=(const X11Input&) = delete;

  bool Start(const std::string& display_name = {});
  void Stop();

  void SetMonitor(const MonitorInfo& monitor);
  void SetEnabled(bool enabled);
  void Handle(const JsonObject& input);
  void ReleaseAll();

 private:
  struct Impl;
  Impl* impl_ = nullptr;
};

// Pure helpers exposed for unit tests.
uint32_t BrowserCodeToX11KeySym(const std::string& code);
int OpenRemoteButtonToX11(int button);
uint32_t UnicodeCodepointToKeySym(uint32_t cp);
std::pair<int, int> ClampRelativeDelta(double dx, double dy);
bool TryCoalesceRelativeDelta(int cur_dx, int cur_dy, int add_dx, int add_dy, int& out_dx, int& out_dy);

struct WheelAccumulator {
  double x = 0.0;
  double y = 0.0;

  // Returns (horizontal_notches, vertical_notches). Positive vertical scrolls down (X11 button 5).
  std::pair<int, int> Push(int dx, int dy);
};

}  // namespace openremote_linux
