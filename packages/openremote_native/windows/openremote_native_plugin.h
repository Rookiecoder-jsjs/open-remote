// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef FLUTTER_PLUGIN_OPENREMOTE_NATIVE_PLUGIN_H_
#define FLUTTER_PLUGIN_OPENREMOTE_NATIVE_PLUGIN_H_

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>

#include <memory>
#include <optional>
#include <string>

#include "keyboard_hook.h"
#include "pointer_lock.h"
#include "remote_channel.h"
#include "remote_cursor_win.h"

namespace openremote_native {

// Windows side of openremote_native: reports the OS build, applies the Windows 11
// Mica backdrop, and can hide the system caption (immersive title bar) so
// Flutter draws its own, with native minimize / maximize / close / drag.
class OpenRemoteNativePlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit OpenRemoteNativePlugin(flutter::PluginRegistrarWindows* registrar);
  virtual ~OpenRemoteNativePlugin();

  OpenRemoteNativePlugin(const OpenRemoteNativePlugin&) = delete;
  OpenRemoteNativePlugin& operator=(const OpenRemoteNativePlugin&) = delete;

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  HWND Window() const;

  void EnsureTrayIcon(HWND hwnd);
  void UpdateTrayTip();
  void RemoveTrayIcon();
  void ShowFromTray(HWND hwnd);
  void ShowTrayHint(const std::wstring& title, const std::wstring& body);
  void ShowTrayMenu(HWND hwnd);
  const wchar_t* AppNameW() const;

  // Top-level window messages; handles the hidden caption and tray behavior.
  std::optional<LRESULT> HandleWindowProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam);
  void AttachCursorSubclass();
  void DetachCursorSubclass();
  static LRESULT CALLBACK CursorSubclassProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam,
                                             UINT_PTR subclass_id, DWORD_PTR ref_data);

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  int proc_delegate_id_ = -1;
  HWND cursor_view_hwnd_ = nullptr;
  HCURSOR active_remote_cursor_ = nullptr;
  RemoteCursorCache cursor_cache_;
  bool immersive_ = false;
  bool was_maximized_ = false;
  // Minimum/maximum window size in logical pixels (configureWindow); 0 = none.
  bool resizable_ = true;
  int min_width_ = 0;
  int min_height_ = 0;
  int max_width_ = 0;
  int max_height_ = 0;
  // Borderless full screen over the window's monitor, and what to restore.
  bool fullscreen_ = false;
  LONG_PTR saved_style_ = 0;
  WINDOWPLACEMENT saved_placement_{sizeof(WINDOWPLACEMENT)};
  bool drop_enabled_ = false;
  bool drop_ole_initialized_ = false;
  void* drop_target_ = nullptr;
  // Close-to-tray preference and active shell notification icon.
  bool close_to_tray_ = false;
  bool allow_close_ = false;
  bool chinese_ = true;
  std::string terminal_peers_;
  HWND tray_hwnd_ = nullptr;
  // openremote_native/remote: remote sessions of this engine.
  std::unique_ptr<RemoteChannel> remote_;
  // openremote_native/keyboard: system shortcuts for a controlled remote.
  std::unique_ptr<KeyboardHook> keyboard_;
  // openremote_native/pointer_lock: relative mouse capture for 被控端鼠标 mode.
  std::unique_ptr<PointerLock> pointer_lock_;
};

}  // namespace openremote_native

#endif  // FLUTTER_PLUGIN_OPENREMOTE_NATIVE_PLUGIN_H_
