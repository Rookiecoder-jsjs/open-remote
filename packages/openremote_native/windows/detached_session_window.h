// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include <dwmapi.h>
#include <windowsx.h>
#include <atomic>
#include <algorithm>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "remote_channel_internal.h"
#include "remote_cursor_win.h"
#include "remote_json.h"

namespace openremote_native {

// The two video sinks own different decoders but share all non-video UI.
struct DetachedSessionWindow {
  struct Session {
    HWND main = nullptr;
    std::function<void(HWND)> mount;
    std::string device = "Remote", key, lang;
    std::optional<bool> dark;
    int accent = 0;
    int profile = -1;
    ULONGLONG started = ::GetTickCount64();
    int rtt = -1;
    std::shared_ptr<std::atomic<HCURSOR>> active_cursor = std::make_shared<std::atomic<HCURSOR>>(nullptr);

    void Configure(HWND parent, const flutter::EncodableMap& value) {
      main = ::GetAncestor(parent, GA_ROOT);
      device = json::Str(value, "device", "Remote");
      key = json::Str(value, "deviceKey");
      rtt = static_cast<int>(json::Num(value, "rtt", -1));
      if (json::Has(value, "dark")) dark = json::Bool(value, "dark");
      if (json::Has(value, "accent")) accent = static_cast<int>(json::Num(value, "accent"));
      if (json::Has(value, "lang")) lang = json::Str(value, "lang");
      if (json::Has(value, "profile")) profile = static_cast<int>(json::Num(value, "profile", -1));
    }
    std::wstring Title(const std::string& name) const {
      return channel_internal::Wide(device) + L" \u00b7 " +
          channel_internal::Wide(name.empty() || name.find("OpenRemote Virtual Display")==0 ? "Remote" : name);
    }
  };
  Session* session = nullptr;
  std::wstring storage, caption;
  HWND hwnd = nullptr;
  RECT previous{};
  bool full = false;
  bool app = false;
  bool picture = true;
  static constexpr UINT kMsgPicture = WM_APP + 0x459;
  bool native_backdrop = false;
  static constexpr DWORD Style = WS_POPUP | WS_THICKFRAME | WS_SYSMENU | WS_MAXIMIZEBOX |
                                 WS_MINIMIZEBOX | WS_CLIPCHILDREN;
  static constexpr UINT kMsgToggleFull = WM_APP + 0x457;
  static constexpr UINT kMsgSetDark = WM_APP + 0x458;
  static int Dip(HWND h, int n) { return ::MulDiv(n, ::GetDpiForWindow(h), 96); }
  static int Height(HWND h) { return ::GetPropW(h, L"OpenRemote.Full") ? 0 : Dip(h, 46); }

  static DWORD WindowsBuild() {
    using RtlGetVersionFn = LONG(WINAPI*)(OSVERSIONINFOW*);
    static const DWORD build = []() -> DWORD {
      if (HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll")) {
        if (auto fn = reinterpret_cast<RtlGetVersionFn>(::GetProcAddress(ntdll, "RtlGetVersion"))) {
          OSVERSIONINFOW info{sizeof(info)};
          if (fn(&info) == 0) return info.dwBuildNumber;
        }
      }
      return 0;
    }();
    return build;
  }

  void ApplyBackdrop(bool dark) {
    if (!hwnd) return;
    constexpr DWORD kUseImmersiveDarkMode = 20;
    constexpr DWORD kCaptionColor = 35;
    constexpr DWORD kSystemBackdropType = 38;
    constexpr int kBackdropMainWindow = 2;
    constexpr DWORD kColorDefault = 0xFFFFFFFF;
    constexpr DWORD kColorNone = 0xFFFFFFFE;
    const BOOL dark_flag = dark ? TRUE : FALSE;
    ::DwmSetWindowAttribute(hwnd, kUseImmersiveDarkMode, &dark_flag, sizeof(dark_flag));
    if (WindowsBuild() >= 22621) {
      MARGINS margins{0, 0, Height(hwnd), 0};
      ::DwmExtendFrameIntoClientArea(hwnd, &margins);
      int type = kBackdropMainWindow;
      native_backdrop = SUCCEEDED(::DwmSetWindowAttribute(hwnd, kSystemBackdropType, &type, sizeof(type)));
      // Hand the caption band back to Mica instead of the system accent
      // color, keeping the default border color.
      const DWORD caption = native_backdrop ? kColorNone : kColorDefault;
      ::DwmSetWindowAttribute(hwnd, kCaptionColor, &caption, sizeof(caption));
    } else {
      native_backdrop = false;
    }
    ::SetPropW(hwnd, L"OpenRemote.Backdrop",
               reinterpret_cast<HANDLE>(ULONG_PTR{native_backdrop ? 1u : 0u}));
  }

  static BOOL CALLBACK Collect(HMONITOR m, HDC, LPRECT, LPARAM data) {
    reinterpret_cast<std::vector<HMONITOR>*>(data)->push_back(m);
    return TRUE;
  }
  void Toggle(HMONITOR monitor = nullptr) {
    // Preserve visibility and the current system state across style changes.
    const auto style = ::GetWindowLongPtrW(hwnd, GWL_STYLE);
    if (!full) {
      if (!monitor) monitor = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      MONITORINFO info{sizeof(info)};
      if (!::GetMonitorInfoW(monitor, &info)) return;
      ::GetWindowRect(hwnd, &previous);
      const RECT r = info.rcMonitor;
      full = true;
      ::SetPropW(hwnd,L"OpenRemote.Full",reinterpret_cast<HANDLE>(ULONG_PTR{1}));
      ::SetWindowLongPtrW(hwnd, GWL_STYLE, style & ~static_cast<LONG_PTR>(WS_THICKFRAME));
      ::SetWindowPos(hwnd, HWND_TOP, r.left,r.top,r.right-r.left,r.bottom-r.top, SWP_FRAMECHANGED);
    } else {
      full = false;
      ::RemovePropW(hwnd,L"OpenRemote.Full");
      ::SetWindowLongPtrW(hwnd, GWL_STYLE, style | WS_THICKFRAME);
      ::SetWindowPos(hwnd, HWND_TOP, previous.left, previous.top, previous.right-previous.left,
                     previous.bottom-previous.top, SWP_FRAMECHANGED);
    }
  }
  static constexpr auto path = L"Software\\OpenRemote\\DetachedWindows";
  void SetTitle(std::wstring title) {
    caption = std::move(title);
    ::SetWindowTextW(hwnd,caption.c_str());
  }
  void Install(HWND h, Session& owner, const std::string& identity, const std::wstring& title, int index = -1) {
    hwnd = h;
    session = &owner;
    app = identity.rfind("app-", 0) == 0;
    SetTitle(title);
    ApplyBackdrop(owner.dark.value_or(false));
    if (!owner.key.empty() && owner.key != "temporary") {
      storage = std::to_wstring(std::hash<std::string>{}(owner.key + "/" + identity));
      RECT r{};
      DWORD size = sizeof(r);
      if (::RegGetValueW(HKEY_CURRENT_USER,path,storage.c_str(),RRF_RT_REG_BINARY,nullptr,&r,&size)==ERROR_SUCCESS &&
          size==sizeof(r) && r.right>r.left && r.bottom>r.top && ::MonitorFromRect(&r,MONITOR_DEFAULTTONULL)) {
        ::SetWindowPos(h,nullptr,r.left,r.top,r.right-r.left,r.bottom-r.top,SWP_NOACTIVATE|SWP_NOZORDER);
      }
    }
    if (index >= 0) {
      std::vector<HMONITOR> displays;
      ::EnumDisplayMonitors(nullptr,nullptr,Collect,reinterpret_cast<LPARAM>(&displays));
      const auto main = ::MonitorFromWindow(owner.main,MONITOR_DEFAULTTOPRIMARY);
      for (auto m : displays) if (m != main && index-- == 0) { Toggle(m); break; }
    }
    if (owner.mount) owner.mount(h);
  }
  void Save() {
    if (storage.empty() || full || ::IsIconic(hwnd) || ::IsZoomed(hwnd)) return;
    RECT r{};
    if (::GetWindowRect(hwnd,&r))
      ::RegSetKeyValueW(HKEY_CURRENT_USER,path,storage.c_str(),REG_BINARY,&r,sizeof(r));
  }
  std::optional<LRESULT> Handle(UINT msg, WPARAM wp, LPARAM lp) {
    if (!session) return {};
    if (msg==WM_DESTROY) {
      ::RemovePropW(hwnd,L"OpenRemote.Full");
      ::RemovePropW(hwnd,L"OpenRemote.Backdrop");
      ::RemovePropW(hwnd,L"OpenRemote.Slot");
      ::RemovePropW(hwnd,L"OpenRemote.WindowId");
    }
    if (msg==kMsgToggleFull) {
      Toggle();
      return 0;
    }
    if (msg==kMsgSetDark) {
      ApplyBackdrop(wp != 0);
      return 0;
    }
    if (msg==WM_DPICHANGED && native_backdrop) {
      MARGINS margins{0, 0, Height(hwnd), 0};
      ::DwmExtendFrameIntoClientArea(hwnd, &margins);
    }
    if (msg==WM_EXITSIZEMOVE) {
      Save();
      if (!app) {
        POINT p{};
        RECT main{};
        if (::GetCursorPos(&p) && ::GetWindowRect(session->main,&main)) {
          main.bottom=main.top+Dip(session->main, 48);
          if (::PtInRect(&main,p)) ::PostMessageW(hwnd,WM_CLOSE,0,0);
        }
      }
    }
    if (msg==WM_KEYDOWN && (wp==VK_F11 || (wp==VK_ESCAPE && full))) {
      if (!(lp & (1L<<30))) Toggle();
      return 0;
    }
    return {};
  }
};
}  // namespace openremote_native
