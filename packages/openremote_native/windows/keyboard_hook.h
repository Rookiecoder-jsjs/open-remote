// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// openremote_native/keyboard (ORKeyboardHook on the Dart side): while a session
// controls a remote with 发送系统快捷键到被控端 on, a low-level keyboard hook
// takes keys before the system's own shortcuts (Win, Alt+Tab, Ctrl+Esc,
// Alt+F4 …) and hands them to Dart instead.
//
// Shift, Ctrl and Alt themselves still reach the window (Flutter tracks
// them); Win and every other key are taken. Exceptions are left to the
// system; one that needs Win (Win+D) gets an injected Win press first, as
// Win itself was taken. The hook is only installed while the window is in
// front: losing it unhooks at once and tells Dart (`active: false`) so the
// remote releases every key. Platform thread only.
#ifndef OPENREMOTE_NATIVE_KEYBOARD_HOOK_H_
#define OPENREMOTE_NATIVE_KEYBOARD_HOOK_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

namespace openremote_native {

class KeyboardHook {
 public:
  explicit KeyboardHook(flutter::PluginRegistrarWindows* registrar) : registrar_(registrar) {
    channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        registrar->messenger(), "openremote_native/keyboard", &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler([this](const auto& call, auto result) { Handle(call, std::move(result)); });
    proc_id_ = registrar->RegisterTopLevelWindowProcDelegate(
        [this](HWND, UINT message, WPARAM wparam, LPARAM) -> std::optional<LRESULT> {
          if (message == WM_ACTIVATE) {
            front_ = LOWORD(wparam) != WA_INACTIVE;
            Update();
          }
          return std::nullopt;
        });
  }

  ~KeyboardHook() {
    Stop();
    registrar_->UnregisterTopLevelWindowProcDelegate(proc_id_);
    // Owned by the engine registrar. Its messenger is already shutting down
    // here, so calling FlutterDesktopMessengerSetCallback is unsafe.
  }

  KeyboardHook(const KeyboardHook&) = delete;
  KeyboardHook& operator=(const KeyboardHook&) = delete;

 private:
  using Value = flutter::EncodableValue;
  using Map = flutter::EncodableMap;

  struct Exception {
    int mods;
    std::string key;
  };

  void Handle(const flutter::MethodCall<Value>& call, std::unique_ptr<flutter::MethodResult<Value>> result) {
    if (call.method_name() == "start") {
      exceptions_.clear();
      if (const auto* args = std::get_if<Map>(call.arguments())) {
        const auto it = args->find(Value("exceptions"));
        if (it != args->end()) {
          if (const auto* list = std::get_if<flutter::EncodableList>(&it->second)) {
            for (const auto& item : *list) {
              const auto* e = std::get_if<Map>(&item);
              if (!e) continue;
              const auto mods = e->find(Value("mods"));
              const auto key = e->find(Value("key"));
              if (mods == e->end() || key == e->end()) continue;
              const auto* m = std::get_if<int32_t>(&mods->second);
              const auto* k = std::get_if<std::string>(&key->second);
              if (m && k) exceptions_.push_back({*m, *k});
            }
          }
        }
      }
      wanted_ = true;
      front_ = ::GetForegroundWindow() == Window();
      Update();
      result->Success(Value("ok"));
    } else if (call.method_name() == "stop") {
      Stop();
      result->Success();
    } else {
      result->NotImplemented();
    }
  }

  void Stop() {
    wanted_ = false;
    Update();
  }

  HWND Window() const {
    auto* view = registrar_->GetView();
    return view ? ::GetAncestor(view->GetNativeWindow(), GA_ROOT) : nullptr;
  }

  // Hooked only while wanted and in front.
  void Update() {
    const bool on = wanted_ && front_;
    if (on && !hook_) {
      current_ = this;
      hook_ = ::SetWindowsHookExW(WH_KEYBOARD_LL, Proc, ::GetModuleHandleW(nullptr), 0);
      if (!hook_) current_ = nullptr;
    } else if (!on && hook_) {
      ::UnhookWindowsHookEx(hook_);
      hook_ = nullptr;
      if (current_ == this) current_ = nullptr;
      down_.clear();
      passed_.clear();
      win_injected_ = false;
    }
    const bool active = hook_ != nullptr;
    if (active != active_) {
      active_ = active;
      Emit(Map{{Value("kind"), Value("active")}, {Value("active"), Value(active)}});
    }
  }

  void Emit(Map event) { channel_->InvokeMethod("event", std::make_unique<Value>(std::move(event))); }

  static LRESULT CALLBACK Proc(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION && current_ && current_->Take(wparam, *reinterpret_cast<KBDLLHOOKSTRUCT*>(lparam))) {
      return 1;
    }
    return ::CallNextHookEx(nullptr, code, wparam, lparam);
  }

  static bool IsWin(DWORD vk) { return vk == VK_LWIN || vk == VK_RWIN; }

  // Ctrl, Alt, Shift (and the generic codes): left to the window.
  static bool IsPlainModifier(DWORD vk) {
    switch (vk) {
      case VK_SHIFT: case VK_LSHIFT: case VK_RSHIFT:
      case VK_CONTROL: case VK_LCONTROL: case VK_RCONTROL:
      case VK_MENU: case VK_LMENU: case VK_RMENU:
        return true;
    }
    return false;
  }

  int Mods() const {
    int mods = 0;
    if (::GetAsyncKeyState(VK_CONTROL) & 0x8000) mods |= 1;
    if (::GetAsyncKeyState(VK_MENU) & 0x8000) mods |= 2;
    if (::GetAsyncKeyState(VK_SHIFT) & 0x8000) mods |= 4;
    if (down_.count(VK_LWIN) || down_.count(VK_RWIN) || win_injected_) mods |= 8;
    return mods;
  }

  bool Excepted(int mods, const std::string& name) const {
    const bool win = name.rfind("Meta", 0) == 0;
    for (const auto& e : exceptions_) {
      if (win && e.key.rfind("Meta", 0) == 0 && e.mods == (mods & ~8)) return true;
      if (!win && e.key == name && e.mods == mods) return true;
    }
    return false;
  }

  // Whether the key is taken (sent to Dart, hidden from the system).
  bool Take(WPARAM wparam, const KBDLLHOOKSTRUCT& k) {
    if (k.flags & LLKHF_INJECTED) return false;
    if (::GetForegroundWindow() != Window()) return false;
    const DWORD vk = k.vkCode;
    if (IsPlainModifier(vk)) return false;
    const std::string name = Name(vk, (k.flags & LLKHF_EXTENDED) != 0);
    if (name.empty()) return false;
    const bool down = wparam == WM_KEYDOWN || wparam == WM_SYSKEYDOWN;
    if (!down && passed_.erase(vk)) return false;
    if (down && passed_.count(vk)) return false;
    if (IsWin(vk) && !down && win_injected_) {
      // The system got an injected Win press for an exception: it gets
      // the release too.
      win_injected_ = false;
      down_.erase(vk);
      return false;
    }
    const bool repeat = down && down_.count(vk) > 0;
    if (down && !repeat) {
      const int mods = Mods() & ~(IsWin(vk) ? 8 : 0);
      if (Excepted(mods, name)) {
        passed_.insert(vk);
        if (!IsWin(vk) && (mods & 8) && !win_injected_) {
          // Win was taken: give the system Win and then this key, in order.
          INPUT in[2]{};
          in[0].type = INPUT_KEYBOARD;
          in[0].ki.wVk = VK_LWIN;
          in[0].ki.dwFlags = KEYEVENTF_EXTENDEDKEY;
          in[1].type = INPUT_KEYBOARD;
          in[1].ki.wVk = static_cast<WORD>(vk);
          in[1].ki.wScan = static_cast<WORD>(k.scanCode);
          in[1].ki.dwFlags = (k.flags & LLKHF_EXTENDED) ? KEYEVENTF_EXTENDEDKEY : 0;
          win_injected_ = true;
          ::SendInput(2, in, sizeof(INPUT));
          return true;
        }
        return false;
      }
    }
    const int current_mods = Mods() & ~(IsWin(vk) ? 8 : 0);
    if (down) {
      down_.insert(vk);
    } else {
      down_.erase(vk);
    }
    Emit(Map{{Value("kind"), Value("key")},
             {Value("code"), Value(name)},
             {Value("down"), Value(down)},
             {Value("repeat"), Value(repeat)},
             {Value("mods"), Value(current_mods)}});
    return true;
  }

  // Virtual key → `KeyboardEvent.code` name (the keys the hosts know).
  static std::string Name(DWORD vk, bool extended) {
    if (vk >= 'A' && vk <= 'Z') return std::string("Key") + static_cast<char>(vk);
    if (vk >= '0' && vk <= '9') return std::string("Digit") + static_cast<char>(vk);
    if (vk >= VK_F1 && vk <= VK_F12) return "F" + std::to_string(vk - VK_F1 + 1);
    if (vk >= VK_NUMPAD0 && vk <= VK_NUMPAD9) return "Numpad" + std::to_string(vk - VK_NUMPAD0);
    if (vk == VK_RETURN) return extended ? "NumpadEnter" : "Enter";
    // Num Lock is not taken: this side must toggle too, because its state decides
    // whether the keypad arrives here as digits or as arrows. The window sends it.
    static const std::map<DWORD, const char*> names{
        {VK_ESCAPE, "Escape"}, {VK_SPACE, "Space"}, {VK_BACK, "Backspace"}, {VK_TAB, "Tab"},
        {VK_UP, "ArrowUp"}, {VK_DOWN, "ArrowDown"}, {VK_LEFT, "ArrowLeft"}, {VK_RIGHT, "ArrowRight"},
        {VK_LWIN, "MetaLeft"}, {VK_RWIN, "MetaRight"}, {VK_HOME, "Home"}, {VK_END, "End"},
        {VK_PRIOR, "PageUp"}, {VK_NEXT, "PageDown"}, {VK_DELETE, "Delete"}, {VK_CAPITAL, "CapsLock"},
        {VK_OEM_COMMA, "Comma"}, {VK_OEM_PERIOD, "Period"}, {VK_OEM_MINUS, "Minus"}, {VK_OEM_PLUS, "Equal"},
        {VK_OEM_3, "Backquote"}, {VK_OEM_1, "Semicolon"}, {VK_OEM_2, "Slash"}, {VK_OEM_4, "BracketLeft"},
        {VK_OEM_5, "Backslash"}, {VK_OEM_6, "BracketRight"}, {VK_OEM_7, "Quote"},
        {VK_APPS, "ContextMenu"}, {VK_INSERT, "Insert"}, {VK_SNAPSHOT, "PrintScreen"},
        {VK_ADD, "NumpadAdd"}, {VK_SUBTRACT, "NumpadSubtract"}, {VK_MULTIPLY, "NumpadMultiply"},
        {VK_DIVIDE, "NumpadDivide"}, {VK_DECIMAL, "NumpadDecimal"},
        {VK_SCROLL, "ScrollLock"}, {VK_PAUSE, "Pause"},
    };
    const auto it = names.find(vk);
    return it == names.end() ? std::string() : it->second;
  }

  static inline KeyboardHook* current_ = nullptr;

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<flutter::MethodChannel<Value>> channel_;
  int proc_id_ = -1;
  HHOOK hook_ = nullptr;
  bool wanted_ = false;
  bool front_ = false;
  bool active_ = false;
  bool win_injected_ = false;
  std::vector<Exception> exceptions_;
  std::set<DWORD> down_;
  std::set<DWORD> passed_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_KEYBOARD_HOOK_H_
