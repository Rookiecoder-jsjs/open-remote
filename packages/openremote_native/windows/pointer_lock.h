// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// openremote_native/pointer_lock (ORPointerLock on the Dart side):
// Captures the Windows pointer inside the remote viewport via ClipCursor and
// reads raw hardware relative mouse deltas via WM_INPUT (RID_INPUT).
//
// Automatically releases synchronously on focus loss (WM_ACTIVATE/WA_INACTIVE,
// WM_ACTIVATEAPP), minimize (SIZE_MINIMIZED), window destruction, or teardown.
// Supports both the primary session window (viewId == 0) and detached
// multi-view windows (SessionViewportHost, viewId != 0). Platform thread only.
#ifndef OPENREMOTE_NATIVE_POINTER_LOCK_H_
#define OPENREMOTE_NATIVE_POINTER_LOCK_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <commctrl.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

#include "pointer_lock_policy.h"

namespace openremote_native {

class PointerLock {
 public:
  explicit PointerLock(flutter::PluginRegistrarWindows* registrar)
      : registrar_(registrar) {
    channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        registrar->messenger(), "openremote_native/pointer_lock",
        &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler([this](const auto& call, auto result) {
      Handle(call, std::move(result));
    });
  }

  ~PointerLock() {
    Unlock("closed", /*notify_dart=*/false);
    // Messenger may already be tearing down; do not call SetMethodCallHandler(nullptr).
  }

  PointerLock(const PointerLock&) = delete;
  PointerLock& operator=(const PointerLock&) = delete;

 private:
  using Value = flutter::EncodableValue;
  using Map = flutter::EncodableMap;

  static constexpr UINT_PTR kTopSubclassId = 0x4F52504C;   // 'ORPL'
  static constexpr UINT_PTR kViewSubclassId = 0x4F52504D;  // 'ORPM'
  static constexpr UINT_PTR kFlushTimerId = 0x4F525054;    // 'ORPT'
  static constexpr USHORT kUsagePageGeneric = 0x01;
  static constexpr USHORT kUsageGenericMouse = 0x02;

  static std::optional<double> ReadDouble(const Map& map, const char* key) {
    auto it = map.find(Value(key));
    if (it == map.end()) return std::nullopt;
    if (const auto* d = std::get_if<double>(&it->second)) return *d;
    if (const auto* i = std::get_if<int32_t>(&it->second)) return static_cast<double>(*i);
    if (const auto* l = std::get_if<int64_t>(&it->second)) return static_cast<double>(*l);
    return std::nullopt;
  }

  static std::optional<int64_t> ReadInt64(const Map& map, const char* key) {
    auto it = map.find(Value(key));
    if (it == map.end()) return std::nullopt;
    if (const auto* i = std::get_if<int32_t>(&it->second)) return static_cast<int64_t>(*i);
    if (const auto* l = std::get_if<int64_t>(&it->second)) return *l;
    return std::nullopt;
  }

  static std::optional<LogicalViewportRect> ParseRect(const Map* args) {
    if (!args) return std::nullopt;
    auto l = ReadDouble(*args, "left");
    auto t = ReadDouble(*args, "top");
    auto w = ReadDouble(*args, "width");
    auto h = ReadDouble(*args, "height");
    if (!l || !t || !w || !h) return std::nullopt;
    LogicalViewportRect r{*l, *t, *w, *h};
    return r.Valid() ? std::optional<LogicalViewportRect>(r) : std::nullopt;
  }

  struct WindowPair {
    HWND top = nullptr;
    HWND view = nullptr;
  };

  WindowPair ResolveTarget(std::optional<int64_t> view_id) const {
    auto* primary_view = registrar_->GetView();
    HWND primary_view_hwnd = primary_view ? primary_view->GetNativeWindow() : nullptr;
    HWND primary_top = primary_view_hwnd ? ::GetAncestor(primary_view_hwnd, GA_ROOT) : nullptr;
    if (!view_id.has_value() || *view_id == 0) {
      return {primary_top, primary_view_hwnd ? primary_view_hwnd : primary_top};
    }
    HWND fg = ::GetForegroundWindow();
    if (!fg || !::IsWindow(fg)) return {};
    DWORD fg_pid = 0;
    ::GetWindowThreadProcessId(fg, &fg_pid);
    if (fg_pid != ::GetCurrentProcessId()) return {};
    HWND child = ::FindWindowExW(fg, nullptr, L"FLUTTERVIEW", nullptr);
    return {fg, child ? child : fg};
  }

  void Handle(const flutter::MethodCall<Value>& call,
              std::unique_ptr<flutter::MethodResult<Value>> result) {
    const auto* args = std::get_if<Map>(call.arguments());
    const auto view_id = args ? ReadInt64(*args, "viewId") : std::nullopt;
    const auto& method = call.method_name();

    if (method == "lock") {
      result->Success(Value(Lock(view_id, ParseRect(args))));
    } else if (method == "updateRect") {
      if (policy_.locked() && (!view_id.has_value() || !view_id_.has_value() || *view_id == *view_id_)) {
        viewport_rect_ = ParseRect(args);
        ApplyClip(/*recenter=*/false);
      }
      result->Success();
    } else if (method == "unlock") {
      if (!view_id.has_value() || !view_id_.has_value() || *view_id == *view_id_) {
        Unlock("manual", /*notify_dart=*/false);
      }
      result->Success();
    } else {
      result->NotImplemented();
    }
  }

  bool Lock(std::optional<int64_t> view_id, std::optional<LogicalViewportRect> rect) {
    const WindowPair target = ResolveTarget(view_id);
    if (!target.top || !::IsWindow(target.top) || !::IsWindowVisible(target.top) ||
        ::IsIconic(target.top) || ::GetForegroundWindow() != target.top) {
      return false;
    }

    if (policy_.locked()) {
      if (top_hwnd_ != target.top || view_hwnd_ != target.view) {
        Unlock("focus_lost", /*notify_dart=*/true);
      } else {
        viewport_rect_ = rect;
        view_id_ = view_id;
        return ApplyClip(/*recenter=*/false);
      }
    }

    top_hwnd_ = target.top;
    view_hwnd_ = target.view ? target.view : target.top;
    view_id_ = view_id;
    viewport_rect_ = rect;

    if (!::SetWindowSubclass(top_hwnd_, TopSubclassProc, kTopSubclassId,
                             reinterpret_cast<DWORD_PTR>(this))) {
      top_hwnd_ = nullptr;
      view_hwnd_ = nullptr;
      return false;
    }
    top_subclassed_ = true;

    if (view_hwnd_ != top_hwnd_) {
      if (::SetWindowSubclass(view_hwnd_, ViewSubclassProc, kViewSubclassId,
                              reinterpret_cast<DWORD_PTR>(this))) {
        view_subclassed_ = true;
      }
    }

    RAWINPUTDEVICE rid{};
    rid.usUsagePage = kUsagePageGeneric;
    rid.usUsage = kUsageGenericMouse;
    rid.dwFlags = 0;  // Foreground only.
    rid.hwndTarget = top_hwnd_;
    if (!::RegisterRawInputDevices(&rid, 1, sizeof(rid))) {
      CleanupNative(/*restore_cursor=*/false);
      return false;
    }
    raw_registered_ = true;

    policy_.BeginLock();
    if (!ApplyClip(/*recenter=*/true)) {
      policy_.EndLock();
      CleanupNative(/*restore_cursor=*/false);
      return false;
    }

    if (!cursor_hidden_) {
      ::ShowCursor(FALSE);
      cursor_hidden_ = true;
    }
    ::SetCursor(nullptr);
    return true;
  }

  bool ApplyClip(bool recenter) {
    if (!top_hwnd_ || !::IsWindow(top_hwnd_) || !view_hwnd_ || !::IsWindow(view_hwnd_)) {
      return false;
    }
    if (::GetForegroundWindow() != top_hwnd_ || ::IsIconic(top_hwnd_)) {
      Unlock(::IsIconic(top_hwnd_) ? "minimized" : "focus_lost", /*notify_dart=*/true);
      return false;
    }

    RECT client{};
    if (!::GetClientRect(view_hwnd_, &client)) return false;
    const UINT dpi = ::GetDpiForWindow(view_hwnd_);
    const double scale = dpi >= 96 ? static_cast<double>(dpi) / 96.0 : 1.0;
    const PixelRect px = PointerLockPolicy::ComputeClientClipRect(
        client.right - client.left, client.bottom - client.top, scale, viewport_rect_);
    if (!px.Valid()) return false;

    POINT tl{px.left, px.top};
    POINT br{px.right, px.bottom};
    if (!::ClientToScreen(view_hwnd_, &tl) || !::ClientToScreen(view_hwnd_, &br)) {
      return false;
    }
    RECT screen_rect{tl.x, tl.y, br.x, br.y};

    MONITORINFO monitor{sizeof(MONITORINFO)};
    if (::GetMonitorInfoW(::MonitorFromWindow(top_hwnd_, MONITOR_DEFAULTTONEAREST), &monitor)) {
      RECT clipped{};
      if (::IntersectRect(&clipped, &screen_rect, &monitor.rcMonitor)) {
        screen_rect = clipped;
      }
    }
    if (screen_rect.right <= screen_rect.left || screen_rect.bottom <= screen_rect.top) {
      return false;
    }

    if (recenter) {
      POINT cur{};
      const int margin = (std::min)(8L, (std::min)(screen_rect.right - screen_rect.left,
                                                    screen_rect.bottom - screen_rect.top) / 4);
      const bool safely_inside =
          ::GetCursorPos(&cur) &&
          cur.x >= screen_rect.left + margin && cur.x < screen_rect.right - margin &&
          cur.y >= screen_rect.top + margin && cur.y < screen_rect.bottom - margin;
      if (!safely_inside) {
        ::SetCursorPos((screen_rect.left + screen_rect.right) / 2,
                       (screen_rect.top + screen_rect.bottom) / 2);
      }
    }

    return ::ClipCursor(&screen_rect) != FALSE;
  }

  void CleanupNative(bool restore_cursor) {
    if (timer_active_ && top_hwnd_ && ::IsWindow(top_hwnd_)) {
      ::KillTimer(top_hwnd_, kFlushTimerId);
    }
    timer_active_ = false;

    ::ClipCursor(nullptr);

    if (raw_registered_) {
      RAWINPUTDEVICE rid{};
      rid.usUsagePage = kUsagePageGeneric;
      rid.usUsage = kUsageGenericMouse;
      rid.dwFlags = RIDEV_REMOVE;
      rid.hwndTarget = nullptr;
      ::RegisterRawInputDevices(&rid, 1, sizeof(rid));
      raw_registered_ = false;
    }

    if (view_subclassed_ && view_hwnd_ && ::IsWindow(view_hwnd_)) {
      ::RemoveWindowSubclass(view_hwnd_, ViewSubclassProc, kViewSubclassId);
    }
    view_subclassed_ = false;

    if (top_subclassed_ && top_hwnd_ && ::IsWindow(top_hwnd_)) {
      ::RemoveWindowSubclass(top_hwnd_, TopSubclassProc, kTopSubclassId);
    }
    top_subclassed_ = false;

    if (cursor_hidden_) {
      ::ShowCursor(TRUE);
      cursor_hidden_ = false;
    }
    if (restore_cursor) {
      ::SetCursor(::LoadCursorW(nullptr, IDC_ARROW));
    }

    top_hwnd_ = nullptr;
    view_hwnd_ = nullptr;
  }

  void Unlock(const char* reason, bool notify_dart) {
    const bool was_locked = policy_.locked();
    const auto prev_view = view_id_;
    policy_.EndLock();
    CleanupNative(/*restore_cursor=*/was_locked);
    view_id_.reset();
    if (was_locked && notify_dart && channel_) {
      Map event{
          {Value("kind"), Value("state")},
          {Value("locked"), Value(false)},
          {Value("reason"), Value(reason)},
      };
      if (prev_view.has_value()) {
        event.emplace(Value("viewId"), Value(*prev_view));
      }
      channel_->InvokeMethod("event", std::make_unique<Value>(std::move(event)));
    }
  }

  void EmitDelta(int32_t dx, int32_t dy) {
    if (!channel_ || (dx == 0 && dy == 0)) return;
    Map event{
        {Value("kind"), Value("delta")},
        {Value("dx"), Value(static_cast<double>(dx))},
        {Value("dy"), Value(static_cast<double>(dy))},
    };
    if (view_id_.has_value()) {
      event.emplace(Value("viewId"), Value(*view_id_));
    }
    channel_->InvokeMethod("event", std::make_unique<Value>(std::move(event)));
  }

  void FlushPending() {
    if (timer_active_ && top_hwnd_ && ::IsWindow(top_hwnd_)) {
      ::KillTimer(top_hwnd_, kFlushTimerId);
    }
    timer_active_ = false;
    if (const auto delta = policy_.Flush(static_cast<int64_t>(::GetTickCount64()))) {
      EmitDelta(delta->first, delta->second);
    }
  }

  void HandleRawInput(HRAWINPUT handle) {
    if (!policy_.locked()) return;
    if (!top_hwnd_ || ::GetForegroundWindow() != top_hwnd_) {
      Unlock("focus_lost", /*notify_dart=*/true);
      return;
    }
    UINT size = 0;
    if (::GetRawInputData(handle, RID_INPUT, nullptr, &size, sizeof(RAWINPUTHEADER)) != 0 ||
        size < sizeof(RAWINPUTHEADER) + sizeof(RAWMOUSE) || size > 1024) {
      return;
    }
    alignas(RAWINPUT) uint8_t buffer[1024];
    if (::GetRawInputData(handle, RID_INPUT, buffer, &size, sizeof(RAWINPUTHEADER)) != size) {
      return;
    }
    const auto* raw = reinterpret_cast<const RAWINPUT*>(buffer);
    if (raw->header.dwType != RIM_TYPEMOUSE) return;
    const RAWMOUSE& mouse = raw->data.mouse;
    const bool absolute = (mouse.usFlags & MOUSE_MOVE_ABSOLUTE) != 0;
    int32_t desk_w = 0;
    int32_t desk_h = 0;
    if (absolute) {
      const bool vdesk = (mouse.usFlags & MOUSE_VIRTUAL_DESKTOP) != 0;
      desk_w = ::GetSystemMetrics(vdesk ? SM_CXVIRTUALSCREEN : SM_CXSCREEN);
      desk_h = ::GetSystemMetrics(vdesk ? SM_CYVIRTUALSCREEN : SM_CYSCREEN);
    }
    const auto res = policy_.PushRawMouse(
        absolute, mouse.lLastX, mouse.lLastY, desk_w, desk_h,
        static_cast<int64_t>(::GetTickCount64()));
    if (res.emit.has_value()) {
      if (timer_active_ && top_hwnd_) {
        ::KillTimer(top_hwnd_, kFlushTimerId);
        timer_active_ = false;
      }
      EmitDelta(res.emit->first, res.emit->second);
    } else if (res.schedule_flush && !timer_active_ && top_hwnd_) {
      if (::SetTimer(top_hwnd_, kFlushTimerId,
                     static_cast<UINT>(policy_.coalesce_interval_ms()), nullptr) != 0) {
        timer_active_ = true;
      }
    }
  }

  static bool IsFlushTriggerButtonOrWheel(UINT msg) {
    switch (msg) {
      case WM_LBUTTONDOWN:
      case WM_LBUTTONUP:
      case WM_RBUTTONDOWN:
      case WM_RBUTTONUP:
      case WM_MBUTTONDOWN:
      case WM_MBUTTONUP:
      case WM_XBUTTONDOWN:
      case WM_XBUTTONUP:
      case WM_MOUSEWHEEL:
      case WM_MOUSEHWHEEL:
        return true;
      default:
        return false;
    }
  }

  static LRESULT CALLBACK TopSubclassProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam,
                                          UINT_PTR, DWORD_PTR ref_data) {
    auto* self = reinterpret_cast<PointerLock*>(ref_data);
    if (!self) return ::DefSubclassProc(hwnd, msg, wparam, lparam);
    switch (msg) {
      case WM_INPUT:
        self->HandleRawInput(reinterpret_cast<HRAWINPUT>(lparam));
        break;
      case WM_TIMER:
        if (wparam == kFlushTimerId) {
          self->FlushPending();
          return 0;
        }
        break;
      case WM_SETCURSOR:
        if (self->policy_.locked() && LOWORD(lparam) == HTCLIENT) {
          ::SetCursor(nullptr);
          return TRUE;
        }
        break;
      case WM_ACTIVATE:
        if (LOWORD(wparam) == WA_INACTIVE) {
          self->Unlock("focus_lost", /*notify_dart=*/true);
        }
        break;
      case WM_ACTIVATEAPP:
        if (wparam == FALSE) {
          self->Unlock("focus_lost", /*notify_dart=*/true);
        }
        break;
      case WM_SIZE:
        if (wparam == SIZE_MINIMIZED) {
          self->Unlock("minimized", /*notify_dart=*/true);
        } else if (self->policy_.locked()) {
          self->ApplyClip(/*recenter=*/false);
        }
        break;
      case WM_MOVE:
      case WM_DPICHANGED:
      case WM_DISPLAYCHANGE:
        if (self->policy_.locked()) {
          self->ApplyClip(/*recenter=*/false);
        }
        break;
      case WM_DESTROY:
      case WM_NCDESTROY:
        self->Unlock("closed", /*notify_dart=*/true);
        break;
      default:
        if (self->policy_.locked() && IsFlushTriggerButtonOrWheel(msg)) {
          self->FlushPending();
        }
        break;
    }
    return ::DefSubclassProc(hwnd, msg, wparam, lparam);
  }

  static LRESULT CALLBACK ViewSubclassProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam,
                                           UINT_PTR, DWORD_PTR ref_data) {
    auto* self = reinterpret_cast<PointerLock*>(ref_data);
    if (self && self->policy_.locked()) {
      if (msg == WM_SETCURSOR && LOWORD(lparam) == HTCLIENT) {
        ::SetCursor(nullptr);
        return TRUE;
      }
      if (IsFlushTriggerButtonOrWheel(msg)) {
        self->FlushPending();
      }
    }
    if (msg == WM_NCDESTROY && self) {
      self->view_subclassed_ = false;
      self->view_hwnd_ = nullptr;
    }
    return ::DefSubclassProc(hwnd, msg, wparam, lparam);
  }

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<flutter::MethodChannel<Value>> channel_;
  PointerLockPolicy policy_{8};
  HWND top_hwnd_ = nullptr;
  HWND view_hwnd_ = nullptr;
  std::optional<int64_t> view_id_;
  std::optional<LogicalViewportRect> viewport_rect_;
  bool top_subclassed_ = false;
  bool view_subclassed_ = false;
  bool raw_registered_ = false;
  bool cursor_hidden_ = false;
  bool timer_active_ = false;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_POINTER_LOCK_H_
