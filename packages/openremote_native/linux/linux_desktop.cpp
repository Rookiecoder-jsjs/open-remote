// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "linux_desktop.h"
#include "linux_x11_capture.h"
#include "linux_x11_input.h"

#include <cstdlib>
#include <string_view>

namespace openremote_linux {

#ifdef OPENREMOTE_WAYLAND
std::unique_ptr<DesktopCapture> WaylandCapture();
std::unique_ptr<DesktopInput> WaylandInput();
#endif

bool IsWaylandSession() {
  const char* type = std::getenv("XDG_SESSION_TYPE");
  if (type && std::string_view(type) == "x11") return false;
  const char* socket = std::getenv("WAYLAND_DISPLAY");
  return (type && std::string_view(type) == "wayland") || (socket && *socket);
}

std::unique_ptr<DesktopCapture> CreateCapture() {
  if (!IsWaylandSession()) return std::make_unique<X11Capture>();
#ifdef OPENREMOTE_WAYLAND
  return WaylandCapture();
#else
  return nullptr;  // XWayland cannot capture the compositor's desktop.
#endif
}

std::unique_ptr<DesktopInput> CreateInput() {
  if (!IsWaylandSession()) return std::make_unique<X11Input>();
#ifdef OPENREMOTE_WAYLAND
  return WaylandInput();
#else
  return nullptr;
#endif
}

}  // namespace openremote_linux
