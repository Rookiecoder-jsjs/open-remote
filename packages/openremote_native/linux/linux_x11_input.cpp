// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "linux_x11_input.h"

#include <X11/XKBlib.h>
#include <X11/Xlib.h>
#include <X11/extensions/XTest.h>
#include <X11/keysym.h>
#include <X11/XF86keysym.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <thread>
#include <vector>

namespace openremote_linux {

uint32_t BrowserCodeToX11KeySym(const std::string& key) {
  if (key.size() == 4 && key.compare(0, 3, "Key") == 0 && key[3] >= 'A' && key[3] <= 'Z') {
    return static_cast<uint32_t>(XK_a + (key[3] - 'A'));
  }
  if (key.size() == 6 && key.compare(0, 5, "Digit") == 0 && key[5] >= '0' && key[5] <= '9') {
    return static_cast<uint32_t>(XK_0 + (key[5] - '0'));
  }
  if (key.size() == 7 && key.compare(0, 6, "Numpad") == 0 && key[6] >= '0' && key[6] <= '9') {
    return static_cast<uint32_t>(XK_KP_0 + (key[6] - '0'));
  }
  if (key.size() >= 2 && key.size() <= 3 && key[0] == 'F') {
    char* end = nullptr;
    const long n = std::strtol(key.c_str() + 1, &end, 10);
    if (end && *end == '\0' && n >= 1 && n <= 24) {
      return static_cast<uint32_t>(XK_F1 + (n - 1));
    }
  }
  static const std::map<std::string, uint32_t> kMap{
      {"Escape", XK_Escape},
      {"Space", XK_space},
      {"Enter", XK_Return},
      {"NumpadEnter", XK_KP_Enter},
      {"Backspace", XK_BackSpace},
      {"Tab", XK_Tab},
      {"ArrowUp", XK_Up},
      {"ArrowDown", XK_Down},
      {"ArrowLeft", XK_Left},
      {"ArrowRight", XK_Right},
      {"ShiftLeft", XK_Shift_L},
      {"ShiftRight", XK_Shift_R},
      {"ControlLeft", XK_Control_L},
      {"ControlRight", XK_Control_R},
      {"AltLeft", XK_Alt_L},
      {"AltRight", XK_Alt_R},
      {"MetaLeft", XK_Super_L},
      {"MetaRight", XK_Super_R},
      {"ContextMenu", XK_Menu},
      {"Home", XK_Home},
      {"End", XK_End},
      {"PageUp", XK_Page_Up},
      {"PageDown", XK_Page_Down},
      {"Insert", XK_Insert},
      {"Delete", XK_Delete},
      {"CapsLock", XK_Caps_Lock},
      {"NumLock", XK_Num_Lock},
      {"ScrollLock", XK_Scroll_Lock},
      {"Pause", XK_Pause},
      {"PrintScreen", XK_Print},
      {"Comma", XK_comma},
      {"Period", XK_period},
      {"Minus", XK_minus},
      {"Equal", XK_equal},
      {"Backquote", XK_grave},
      {"Semicolon", XK_semicolon},
      {"Slash", XK_slash},
      {"BracketLeft", XK_bracketleft},
      {"Backslash", XK_backslash},
      {"BracketRight", XK_bracketright},
      {"Quote", XK_apostrophe},
      {"IntlBackslash", XK_less},
      {"NumpadAdd", XK_KP_Add},
      {"NumpadSubtract", XK_KP_Subtract},
      {"NumpadMultiply", XK_KP_Multiply},
      {"NumpadDivide", XK_KP_Divide},
      {"NumpadDecimal", XK_KP_Decimal},
      {"AudioVolumeMute", XF86XK_AudioMute},
      {"AudioVolumeDown", XF86XK_AudioLowerVolume},
      {"AudioVolumeUp", XF86XK_AudioRaiseVolume},
  };
  const auto it = kMap.find(key);
  return it == kMap.end() ? 0u : it->second;
}

int OpenRemoteButtonToX11(int button) {
  switch (button) {
    case 0: return 1;  // Left
    case 1: return 2;  // Middle
    case 2: return 3;  // Right
    case 3: return 8;  // X1 / Back
    case 4: return 9;  // X2 / Forward
    default: return 0;
  }
}

uint32_t UnicodeCodepointToKeySym(uint32_t cp) {
  if (cp == '\n' || cp == '\r') return XK_Return;
  if (cp == '\t') return XK_Tab;
  if (cp == '\b') return XK_BackSpace;
  if (cp < 0x20 || (cp >= 0x7f && cp < 0xa0)) return 0;
  if (cp <= 0xff) return cp;
  if (cp <= 0x10ffff) return 0x01000000u | cp;
  return 0;
}

std::pair<int, int> ClampRelativeDelta(double dx, double dy) {
  auto clamp_axis = [](double v) -> int {
    if (!std::isfinite(v)) return 0;
    return static_cast<int>(std::llround(std::clamp(v, -1200.0, 1200.0)));
  };
  return {clamp_axis(dx), clamp_axis(dy)};
}

bool TryCoalesceRelativeDelta(int cur_dx, int cur_dy, int add_dx, int add_dy, int& out_dx, int& out_dy) {
  const int sum_x = cur_dx + add_dx;
  const int sum_y = cur_dy + add_dy;
  if (sum_x < -1200 || sum_x > 1200 || sum_y < -1200 || sum_y > 1200) return false;
  out_dx = sum_x;
  out_dy = sum_y;
  return true;
}

std::pair<int, int> WheelAccumulator::Push(int dx, int dy) {
  // Open Remote sends pixel deltas where ~60 units correspond to one mouse notch
  // (matching packages/openremote_native/windows/remote_input.h: -dy * 2 vs 120).
  auto delta_to_notches = [](int delta) -> double {
    if (delta == 0) return 0.0;
    const double mag = std::abs(static_cast<double>(delta));
    if (mag >= 60.0) return static_cast<double>(delta) / 60.0;
    if (mag >= 15.0) return delta > 0 ? 1.0 : -1.0;
    return static_cast<double>(delta) / 30.0;
  };
  x = std::clamp(x + delta_to_notches(dx), -64.0, 64.0);
  y = std::clamp(y + delta_to_notches(dy), -64.0, 64.0);
  const int hx = static_cast<int>(std::trunc(x));
  const int vy = static_cast<int>(std::trunc(y));
  x -= hx;
  y -= vy;
  return {hx, vy};
}

namespace {

bool IsModifierKeySym(uint32_t ks) {
  switch (ks) {
    case XK_Shift_L:
    case XK_Shift_R:
    case XK_Control_L:
    case XK_Control_R:
    case XK_Alt_L:
    case XK_Alt_R:
    case XK_Super_L:
    case XK_Super_R:
    case XK_Meta_L:
    case XK_Meta_R:
      return true;
    default:
      return false;
  }
}

std::vector<uint32_t> DecodeUtf8(const std::string& utf8) {
  std::vector<uint32_t> out;
  size_t i = 0;
  while (i < utf8.size()) {
    const unsigned char c = static_cast<unsigned char>(utf8[i]);
    if (c < 0x80) {
      out.push_back(c);
      ++i;
    } else if ((c & 0xe0) == 0xc0 && i + 1 < utf8.size()) {
      out.push_back(((c & 0x1fu) << 6) | (static_cast<unsigned char>(utf8[i + 1]) & 0x3fu));
      i += 2;
    } else if ((c & 0xf0) == 0xe0 && i + 2 < utf8.size()) {
      out.push_back(((c & 0x0fu) << 12) | ((static_cast<unsigned char>(utf8[i + 1]) & 0x3fu) << 6) |
                    (static_cast<unsigned char>(utf8[i + 2]) & 0x3fu));
      i += 3;
    } else if ((c & 0xf8) == 0xf0 && i + 3 < utf8.size()) {
      out.push_back(((c & 0x07u) << 18) | ((static_cast<unsigned char>(utf8[i + 1]) & 0x3fu) << 12) |
                    ((static_cast<unsigned char>(utf8[i + 2]) & 0x3fu) << 6) |
                    (static_cast<unsigned char>(utf8[i + 3]) & 0x3fu));
      i += 4;
    } else {
      ++i;
    }
  }
  return out;
}

}  // namespace

struct X11Input::Impl {
  std::mutex mu;
  std::condition_variable cv;
  std::deque<JsonObject> queue;
  MonitorInfo monitor;
  bool stop = false;
  bool enabled = false;
  std::thread worker;
  bool started = false;

  void Run(const std::string& display_name) {
    Display* dpy = XOpenDisplay(display_name.empty() ? nullptr : display_name.c_str());
    if (!dpy) {
      std::fprintf(stderr, "x11_input: XOpenDisplay failed\n");
      return;
    }
    int ev = 0, err = 0, maj = 0, min = 0;
    if (!XTestQueryExtension(dpy, &ev, &err, &maj, &min)) {
      std::fprintf(stderr, "x11_input: XTEST extension unavailable\n");
      XCloseDisplay(dpy);
      return;
    }
    XTestGrabControl(dpy, True);

    int min_kc = 0, max_kc = 0;
    XDisplayKeycodes(dpy, &min_kc, &max_kc);
    KeyCode spare_kc = FindSpareKeyCode(dpy, min_kc, max_kc);
    KeyCode shift_kc = XKeysymToKeycode(dpy, XK_Shift_L);

    std::map<KeyCode, uint32_t> held_keys;  // keycode -> keysym
    std::set<int> held_buttons;
    WheelAccumulator wheel;

    auto release_all = [&]() {
      // Release ordinary keys first, then modifiers, then buttons.
      std::vector<KeyCode> normal, mods;
      for (const auto& [kc, ks] : held_keys) {
        if (IsModifierKeySym(ks)) mods.push_back(kc);
        else normal.push_back(kc);
      }
      for (KeyCode kc : normal) XTestFakeKeyEvent(dpy, kc, False, CurrentTime);
      for (KeyCode kc : mods) XTestFakeKeyEvent(dpy, kc, False, CurrentTime);
      held_keys.clear();
      for (int b : held_buttons) XTestFakeButtonEvent(dpy, static_cast<unsigned>(b), False, CurrentTime);
      held_buttons.clear();
      XFlush(dpy);
    };

    auto type_keysym = [&](uint32_t ks) {
      if (ks == 0) return;
      // Look up in the live keyboard map (level 0 or 1).
      int per = 0;
      KeySym* syms = XGetKeyboardMapping(dpy, static_cast<KeyCode>(min_kc), max_kc - min_kc + 1, &per);
      KeyCode found_kc = 0;
      int found_level = 0;
      if (syms && per > 0) {
        for (int kc = min_kc; kc <= max_kc && !found_kc; ++kc) {
          const int row = (kc - min_kc) * per;
          for (int lvl = 0; lvl < std::min(per, 2); ++lvl) {
            if (syms[row + lvl] == ks) {
              found_kc = static_cast<KeyCode>(kc);
              found_level = lvl;
              break;
            }
          }
        }
        XFree(syms);
      }
      if (found_kc != 0) {
        const bool need_shift = (found_level == 1) && shift_kc != 0 && held_keys.count(shift_kc) == 0;
        if (need_shift) XTestFakeKeyEvent(dpy, shift_kc, True, CurrentTime);
        XTestFakeKeyEvent(dpy, found_kc, True, CurrentTime);
        XTestFakeKeyEvent(dpy, found_kc, False, CurrentTime);
        if (need_shift) XTestFakeKeyEvent(dpy, shift_kc, False, CurrentTime);
        XFlush(dpy);
        return;
      }
      // Fallback: temporarily map spare keycode to the Unicode/KeySym value.
      if (spare_kc != 0) {
        KeySym ks_val = static_cast<KeySym>(ks);
        KeySym zero = NoSymbol;
        XChangeKeyboardMapping(dpy, spare_kc, 1, &ks_val, 1);
        XSync(dpy, False);
        XTestFakeKeyEvent(dpy, spare_kc, True, CurrentTime);
        XTestFakeKeyEvent(dpy, spare_kc, False, CurrentTime);
        XSync(dpy, False);
        XChangeKeyboardMapping(dpy, spare_kc, 1, &zero, 1);
        XSync(dpy, False);
      }
    };

    while (true) {
      JsonObject cmd;
      MonitorInfo mon;
      bool is_enabled = false;
      {
        std::unique_lock<std::mutex> lock(mu);
        cv.wait(lock, [&]() { return stop || !queue.empty(); });
        if (stop) break;
        cmd = std::move(queue.front());
        queue.pop_front();
        mon = monitor;
        is_enabled = enabled;
      }
      const std::string kind = json::Str(cmd, "kind");
      if (kind == "release") {
        release_all();
        continue;
      }
      if (!is_enabled) continue;

      if (kind == "key") {
        const uint32_t ks = BrowserCodeToX11KeySym(json::Str(cmd, "key"));
        const bool down = json::Flag(cmd, "down");
        if (ks == 0) continue;
        const KeyCode kc = XKeysymToKeycode(dpy, static_cast<KeySym>(ks));
        if (kc == 0) {
          if (down) type_keysym(ks);
          continue;
        }
        if (down) {
          if (held_keys.count(kc) == 0) {
            XTestFakeKeyEvent(dpy, kc, True, CurrentTime);
            held_keys[kc] = ks;
          }
        } else {
          if (held_keys.erase(kc) > 0) {
            XTestFakeKeyEvent(dpy, kc, False, CurrentTime);
          }
        }
        XFlush(dpy);
      } else if (kind == "text") {
        const std::string text = json::Str(cmd, "text");
        for (uint32_t cp : DecodeUtf8(text)) {
          if (cp == '\r') continue;
          type_keysym(UnicodeCodepointToKeySym(cp));
        }
      } else if (kind == "move-relative") {
        const auto [dx, dy] = ClampRelativeDelta(json::Num(cmd, "dx"), json::Num(cmd, "dy"));
        if (dx != 0 || dy != 0) {
          XTestFakeRelativeMotionEvent(dpy, dx, dy, CurrentTime);
          XFlush(dpy);
        }
      } else if (kind == "move" || kind == "click" || kind == "wheel") {
        if (kind == "move" || !json::Flag(cmd, "atPointer")) {
          const double nx = std::clamp(json::Num(cmd, "x"), 0.0, 1.0);
          const double ny = std::clamp(json::Num(cmd, "y"), 0.0, 1.0);
          const int mw = std::max(1, mon.width);
          const int mh = std::max(1, mon.height);
          const int px = mon.x + static_cast<int>(std::lround(nx * static_cast<double>(mw - 1)));
          const int py = mon.y + static_cast<int>(std::lround(ny * static_cast<double>(mh - 1)));
          XTestFakeMotionEvent(dpy, DefaultScreen(dpy), px, py, CurrentTime);
        }
        if (kind == "click") {
          const int xb = OpenRemoteButtonToX11(json::Int(cmd, "button"));
          const bool down = json::Flag(cmd, "down");
          if (xb > 0) {
            if (down && held_buttons.insert(xb).second) {
              XTestFakeButtonEvent(dpy, static_cast<unsigned>(xb), True, CurrentTime);
            } else if (!down && held_buttons.erase(xb) > 0) {
              XTestFakeButtonEvent(dpy, static_cast<unsigned>(xb), False, CurrentTime);
            }
          }
        } else if (kind == "wheel") {
          const int dx = std::clamp(json::Int(cmd, "dx"), -1200, 1200);
          const int dy = std::clamp(json::Int(cmd, "dy"), -1200, 1200);
          const auto [hx, vy] = wheel.Push(dx, dy);
          for (int i = 0; i < std::abs(vy); ++i) {
            const unsigned btn = vy > 0 ? 5u : 4u;
            XTestFakeButtonEvent(dpy, btn, True, CurrentTime);
            XTestFakeButtonEvent(dpy, btn, False, CurrentTime);
          }
          for (int i = 0; i < std::abs(hx); ++i) {
            const unsigned btn = hx > 0 ? 7u : 6u;
            XTestFakeButtonEvent(dpy, btn, True, CurrentTime);
            XTestFakeButtonEvent(dpy, btn, False, CurrentTime);
          }
        }
        XFlush(dpy);
      }
    }

    release_all();
    XCloseDisplay(dpy);
  }

  static KeyCode FindSpareKeyCode(Display* dpy, int min_kc, int max_kc) {
    int per = 0;
    KeySym* syms = XGetKeyboardMapping(dpy, static_cast<KeyCode>(min_kc), max_kc - min_kc + 1, &per);
    if (!syms || per <= 0) {
      if (syms) XFree(syms);
      return 0;
    }
    XModifierKeymap* mods = XGetModifierMapping(dpy);
    std::set<KeyCode> mod_codes;
    if (mods) {
      for (int i = 0; i < 8 * mods->max_keypermod; ++i) {
        if (mods->modifiermap[i] != 0) mod_codes.insert(mods->modifiermap[i]);
      }
      XFreeModifiermap(mods);
    }
    KeyCode spare = 0;
    for (int kc = max_kc; kc >= min_kc; --kc) {
      if (mod_codes.count(static_cast<KeyCode>(kc)) > 0) continue;
      bool empty = true;
      for (int j = 0; j < per; ++j) {
        if (syms[(kc - min_kc) * per + j] != NoSymbol) {
          empty = false;
          break;
        }
      }
      if (empty) {
        spare = static_cast<KeyCode>(kc);
        break;
      }
    }
    XFree(syms);
    return spare;
  }
};

X11Input::X11Input() : impl_(new Impl()) {}
X11Input::~X11Input() {
  Stop();
  delete impl_;
}

bool X11Input::Start(const std::string& display_name) {
  Stop();
  {
    std::lock_guard<std::mutex> lock(impl_->mu);
    impl_->stop = false;
    impl_->queue.clear();
  }
  impl_->worker = std::thread([this, display_name]() { impl_->Run(display_name); });
  impl_->started = true;
  return true;
}

void X11Input::Stop() {
  if (!impl_ || !impl_->started) return;
  {
    std::lock_guard<std::mutex> lock(impl_->mu);
    impl_->stop = true;
  }
  impl_->cv.notify_all();
  if (impl_->worker.joinable()) impl_->worker.join();
  impl_->started = false;
}

void X11Input::SetMonitor(const MonitorInfo& monitor) {
  std::lock_guard<std::mutex> lock(impl_->mu);
  impl_->monitor = monitor;
}

void X11Input::SetEnabled(bool enabled) {
  {
    std::lock_guard<std::mutex> lock(impl_->mu);
    impl_->enabled = enabled;
    if (!enabled) impl_->queue.push_back(JsonObject{{"kind", "release"}});
  }
  impl_->cv.notify_one();
}

void X11Input::Handle(const JsonObject& input) {
  {
    std::lock_guard<std::mutex> lock(impl_->mu);
    const std::string kind = json::Str(input, "kind");
    if (kind != "release" && (!impl_->started || !impl_->enabled)) return;
    if (kind == "move-relative") {
      const auto [add_dx, add_dy] = ClampRelativeDelta(json::Num(input, "dx"), json::Num(input, "dy"));
      if (add_dx == 0 && add_dy == 0) return;
      if (!impl_->queue.empty() && json::Str(impl_->queue.back(), "kind") == "move-relative") {
        const auto [cur_dx, cur_dy] = ClampRelativeDelta(
            json::Num(impl_->queue.back(), "dx"), json::Num(impl_->queue.back(), "dy"));
        int merged_x = 0, merged_y = 0;
        if (TryCoalesceRelativeDelta(cur_dx, cur_dy, add_dx, add_dy, merged_x, merged_y)) {
          impl_->queue.back()["dx"] = merged_x;
          impl_->queue.back()["dy"] = merged_y;
          return;
        }
      }
      if (impl_->queue.size() > 512) return;
      impl_->queue.push_back(JsonObject{{"kind", "move-relative"}, {"dx", add_dx}, {"dy", add_dy}});
    } else {
      if (impl_->queue.size() > 512 && kind == "move") return;  // Drop stale absolute motion on backlog.
      impl_->queue.push_back(input);
    }
  }
  impl_->cv.notify_one();
}

void X11Input::ReleaseAll() {
  Handle(JsonObject{{"kind", "release"}});
}

}  // namespace openremote_linux
