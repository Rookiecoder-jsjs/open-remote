// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include <winsock2.h>
#include <ws2tcpip.h>

#include "openremote_native_plugin.h"

#include <thread>

#include "remote_apps.h"

// This must be included before many other Windows headers.
#include <windows.h>

#include <commctrl.h>
#include <dwmapi.h>
#include <dxgi.h>
#include <iphlpapi.h>
#include <wlanapi.h>
#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <algorithm>
#include <memory>
#include <string>
#include <variant>
#include <vector>

#include "remote_channel_internal.h"
#include "../environment_log.h"
#include "remote_audio.h"
#include <set>

namespace openremote_native {

namespace {
int CALLBACK CollectTerminalFont(const LOGFONTW* face, const TEXTMETRICW* metrics,
                                 DWORD, LPARAM context) {
  // TMPF_FIXED_PITCH is set for variable-pitch faces (Win32 legacy convention).
  if (!(metrics->tmPitchAndFamily & TMPF_FIXED_PITCH) && face->lfFaceName[0] != L'@') {
    reinterpret_cast<std::set<std::wstring>*>(context)->insert(face->lfFaceName);
  }
  return 1;
}


// Values from dwmapi.h on newer SDKs; defined here so older SDKs compile.
constexpr DWORD kUseImmersiveDarkMode = 20;  // DWMWA_USE_IMMERSIVE_DARK_MODE
constexpr DWORD kCaptionColor = 35;          // DWMWA_CAPTION_COLOR
constexpr DWORD kSystemBackdropType = 38;    // DWMWA_SYSTEMBACKDROP_TYPE
constexpr int kBackdropMainWindow = 2;       // DWMSBT_MAINWINDOW (Mica)
constexpr DWORD kColorDefault = 0xFFFFFFFF;  // DWMWA_COLOR_DEFAULT
constexpr DWORD kColorNone = 0xFFFFFFFE;     // DWMWA_COLOR_NONE

constexpr UINT kTrayCallbackMessage = WM_APP + 0x42;
constexpr UINT kTrayIconId = 1;
constexpr UINT_PTR kTrayMenuOpen = 1001;
constexpr UINT_PTR kTrayMenuQuit = 1002;
constexpr UINT_PTR kTrayMenuSettings = 1003;
constexpr UINT_PTR kTrayMenuAbout = 1004;
constexpr wchar_t kRunRegKey[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kRunValueName[] = L"OpenRemote";

std::wstring CurrentExeQuoted() {
  std::wstring path(MAX_PATH, L'\0');
  for (;;) {
    const DWORD len = ::GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (len == 0) return {};
    if (len < path.size()) {
      path.resize(len);
      return L"\"" + path + L"\"";
    }
    path.resize(path.size() * 2);
  }
}

bool ReadLaunchAtLogin() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunRegKey, 0, KEY_QUERY_VALUE, &key) != ERROR_SUCCESS) {
    return false;
  }
  DWORD type = 0;
  DWORD size = 0;
  const LONG status = ::RegQueryValueExW(key, kRunValueName, nullptr, &type, nullptr, &size);
  ::RegCloseKey(key);
  return status == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ) && size > sizeof(wchar_t);
}

bool WriteLaunchAtLogin(bool enabled) {
  HKEY key = nullptr;
  const DWORD access = KEY_SET_VALUE | KEY_QUERY_VALUE;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kRunRegKey, 0, nullptr, 0, access, nullptr, &key, nullptr) !=
      ERROR_SUCCESS) {
    return false;
  }
  bool ok = false;
  if (enabled) {
    const std::wstring cmd = CurrentExeQuoted();
    if (!cmd.empty()) {
      const DWORD bytes = static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t));
      ok = ::RegSetValueExW(key, kRunValueName, 0, REG_SZ,
                            reinterpret_cast<const BYTE*>(cmd.c_str()), bytes) == ERROR_SUCCESS;
    }
  } else {
    const LONG status = ::RegDeleteValueW(key, kRunValueName);
    ok = status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  ::RegCloseKey(key);
  return ok;
}

struct OsVersion {
  DWORD major = 0;
  DWORD minor = 0;
  DWORD build = 0;
};

// GetVersionEx lies without a manifest; RtlGetVersion does not.
OsVersion QueryVersion() {
  OsVersion v;
  using RtlGetVersionFn = LONG(WINAPI*)(PRTL_OSVERSIONINFOW);
  HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll");
  if (!ntdll) return v;
  auto fn = reinterpret_cast<RtlGetVersionFn>(::GetProcAddress(ntdll, "RtlGetVersion"));
  if (!fn) return v;
  RTL_OSVERSIONINFOW info{};
  info.dwOSVersionInfoSize = sizeof(info);
  if (fn(&info) == 0) {
    v.major = info.dwMajorVersion;
    v.minor = info.dwMinorVersion;
    v.build = info.dwBuildNumber;
  }
  return v;
}

std::string ReadComputerName() {
  auto query_ex = [](COMPUTER_NAME_FORMAT format) -> std::wstring {
    DWORD size = 0;
    ::GetComputerNameExW(format, nullptr, &size);
    if (size <= 1) return {};
    std::wstring buf(size, L'\0');
    if (!::GetComputerNameExW(format, buf.data(), &size)) return {};
    buf.resize(size);
    return buf;
  };
  std::wstring wide = query_ex(ComputerNamePhysicalDnsHostname);
  if (wide.empty()) {
    wchar_t buf[MAX_COMPUTERNAME_LENGTH + 1]{};
    DWORD size = MAX_COMPUTERNAME_LENGTH + 1;
    if (::GetComputerNameW(buf, &size) && size > 0) {
      wide.assign(buf, size);
    }
  }
  while (!wide.empty() && (wide.back() == L' ' || wide.back() == L'\t' || wide.back() == L'\r' || wide.back() == L'\n')) {
    wide.pop_back();
  }
  size_t start = 0;
  while (start < wide.size() && (wide[start] == L' ' || wide[start] == L'\t' || wide[start] == L'\r' || wide[start] == L'\n')) {
    ++start;
  }
  if (start > 0) wide.erase(0, start);
  return wide.empty() ? std::string() : channel_internal::Utf8(wide);
}

std::wstring ReadDeviceRegistryString(const wchar_t* key, const wchar_t* name) {
  wchar_t value[256]{};
  DWORD size = sizeof(value);
  if (::RegGetValueW(HKEY_LOCAL_MACHINE, key, name, RRF_RT_REG_SZ,
                     nullptr, value, &size) != ERROR_SUCCESS) {
    return {};
  }
  std::wstring text(value);
  if (text == L"To be filled by O.E.M." || text == L"Default string" ||
      text == L"System Product Name" || text == L"System manufacturer" ||
      text == L"Not Applicable") {
    return {};
  }
  return text;
}

void AddDeviceName(std::wstring& list, const wchar_t* name) {
  if (!name[0]) return;
  const std::wstring item(name);
  if (list == item || list.size() + item.size() + 2 > 160) return;
  if (!list.empty()) list += L", ";
  list += item;
}

flutter::EncodableMap ReadDeviceDetails() {
  using flutter::EncodableValue;
  flutter::EncodableMap details;
  auto setText = [&](const char* key, const std::wstring& value) {
    if (!value.empty()) details.emplace(EncodableValue(key), EncodableValue(channel_internal::Utf8(value)));
  };

  const OsVersion version = QueryVersion();
  if (version.major > 0) {
    const auto release = version.major == 10 && version.build >= 22000 ? 11 : version.major;
    const std::wstring number = std::to_wstring(release) +
        (version.minor ? L"." + std::to_wstring(version.minor) : L"");
    setText("osVersion", L"Windows " + number + L" (build " + std::to_wstring(version.build) + L")");
  }

  MEMORYSTATUSEX memory{};
  memory.dwLength = sizeof(memory);
  if (::GlobalMemoryStatusEx(&memory)) {
    details.emplace(EncodableValue("memoryBytes"), EncodableValue(static_cast<int64_t>(memory.ullTotalPhys)));
  }

  setText("cpu", ReadDeviceRegistryString(L"HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0",
                                          L"ProcessorNameString"));
  constexpr wchar_t bios[] = L"HARDWARE\\DESCRIPTION\\System\\BIOS";
  std::wstring board = ReadDeviceRegistryString(bios, L"BaseBoardManufacturer");
  AddDeviceName(board, ReadDeviceRegistryString(bios, L"BaseBoardProduct").c_str());
  setText("mainboard", board);

  Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
  std::wstring graphics;
  if (SUCCEEDED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
    for (UINT i = 0; ; ++i) {
      Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
      if (FAILED(factory->EnumAdapters1(i, &adapter))) break;
      DXGI_ADAPTER_DESC1 descriptor{};
      if (SUCCEEDED(adapter->GetDesc1(&descriptor)) &&
          !(descriptor.Flags & DXGI_ADAPTER_FLAG_SOFTWARE)) {
        AddDeviceName(graphics, descriptor.Description);
      }
    }
  }
  setText("gpu", graphics);

  PMIB_IF_TABLE2 interfaces = nullptr;
  std::wstring network;
  if (::GetIfTable2(&interfaces) == NO_ERROR) {
    for (ULONG i = 0; i < interfaces->NumEntries; ++i) {
      const auto& adapter = interfaces->Table[i];
      if (adapter.InterfaceAndOperStatusFlags.HardwareInterface &&
          (adapter.Type == IF_TYPE_ETHERNET_CSMACD || adapter.Type == IF_TYPE_IEEE80211)) {
        AddDeviceName(network, adapter.Description);
      }
    }
    ::FreeMibTable(interfaces);
  }
  setText("network", network);
  return details;
}

bool ReadDark(const flutter::EncodableValue* args) {
  if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {
    auto it = map->find(flutter::EncodableValue("dark"));
    if (it != map->end()) {
      if (const auto* b = std::get_if<bool>(&it->second)) return *b;
    }
  }
  return false;
}

void ApplyDark(HWND hwnd, bool dark) {
  BOOL value = dark ? TRUE : FALSE;
  ::DwmSetWindowAttribute(hwnd, kUseImmersiveDarkMode, &value, sizeof(value));
}

std::vector<std::string> ExtractDropPaths(HDROP hDrop) {
  std::vector<std::string> out;
  if (!hDrop) return out;
  const UINT count = ::DragQueryFileW(hDrop, 0xFFFFFFFF, nullptr, 0);
  out.reserve(count);
  for (UINT i = 0; i < count; ++i) {
    const UINT len = ::DragQueryFileW(hDrop, i, nullptr, 0);
    if (len == 0) continue;
    std::wstring buf(len + 1, L'\0');
    if (::DragQueryFileW(hDrop, i, buf.data(), len + 1) > 0) {
      buf.resize(len);
      out.push_back(channel_internal::Utf8(buf));
    }
  }
  return out;
}

std::vector<std::string> ExtractDataObjectPaths(IDataObject* data) {
  std::vector<std::string> out;
  if (!data) return out;
  FORMATETC fmt{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  STGMEDIUM stg{};
  if (SUCCEEDED(data->GetData(&fmt, &stg))) {
    out = ExtractDropPaths(reinterpret_cast<HDROP>(stg.hGlobal));
    ::ReleaseStgMedium(&stg);
  }
  return out;
}

class FileDropTarget final : public IDropTarget {
 public:
  FileDropTarget(HWND hwnd, flutter::MethodChannel<flutter::EncodableValue>* channel)
      : hwnd_(hwnd), channel_(channel) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppv = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override {
    ULONG n = --refs_;
    if (n == 0) delete this;
    return n;
  }

  void Disable() { channel_ = nullptr; }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL pt, DWORD* effect) override {
    current_paths_ = ExtractDataObjectPaths(data);
    has_files_ = !current_paths_.empty();
    if (!has_files_) {
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }
    Emit("entered", pt, current_paths_);
    if (effect) *effect = DROPEFFECT_COPY;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL pt, DWORD* effect) override {
    if (!has_files_) {
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }
    Emit("updated", pt, current_paths_);
    if (effect) *effect = DROPEFFECT_COPY;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (has_files_) {
      has_files_ = false;
      current_paths_.clear();
      Emit("exited", POINTL{0, 0}, {});
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL pt, DWORD* effect) override {
    auto paths = ExtractDataObjectPaths(data);
    has_files_ = false;
    current_paths_.clear();
    if (paths.empty()) {
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }
    Emit("dropped", pt, paths);
    if (effect) *effect = DROPEFFECT_COPY;
    return S_OK;
  }

 private:
  void Emit(const char* phase, POINTL pt, const std::vector<std::string>& paths) {
    if (!channel_ || !::IsWindow(hwnd_)) return;
    POINT client{pt.x, pt.y};
    ::ScreenToClient(hwnd_, &client);
    const double scale = (std::max)(1.0, ::GetDpiForWindow(hwnd_) / 96.0);
    flutter::EncodableList list;
    list.reserve(paths.size());
    for (const auto& p : paths) list.push_back(flutter::EncodableValue(p));
    channel_->InvokeMethod(
        "externalFileDrop",
        std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
            {flutter::EncodableValue("phase"), flutter::EncodableValue(phase)},
            {flutter::EncodableValue("x"), flutter::EncodableValue(static_cast<double>(client.x) / scale)},
            {flutter::EncodableValue("y"), flutter::EncodableValue(static_cast<double>(client.y) / scale)},
            {flutter::EncodableValue("paths"), flutter::EncodableValue(std::move(list))},
        }));
  }

  std::atomic<ULONG> refs_{1};
  HWND hwnd_;
  flutter::MethodChannel<flutter::EncodableValue>* channel_;
  bool has_files_ = false;
  std::vector<std::string> current_paths_;
};

}  // namespace

// Register once on a worker. Never inspect notification payloads (SSID,
// BSSID and profile names). A missing WLAN service is normal on desktops.
static void WINAPI DiagnosticWifi(PWLAN_NOTIFICATION_DATA data, PVOID) {
  if (!data || data->NotificationSource != WLAN_NOTIFICATION_SOURCE_ACM) return;
  if (data->NotificationCode == wlan_notification_acm_connection_complete)
    or_log::Observe(or_log::Change::Wifi);
  if (data->NotificationCode == wlan_notification_acm_disconnected)
    or_log::Observe(or_log::Change::Offline);
}

static void ObserveWifi() {
  DWORD version = 0;
  HANDLE client = nullptr;
  if (WlanOpenHandle(2, nullptr, &version, &client) != ERROR_SUCCESS) return;
  // Like the native watchdog, this subscription has process lifetime.
  if (WlanRegisterNotification(client, WLAN_NOTIFICATION_SOURCE_ACM, TRUE,
        DiagnosticWifi, nullptr, nullptr, nullptr) != ERROR_SUCCESS)
    WlanCloseHandle(client, nullptr);
}

// static
void OpenRemoteNativePlugin::RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar) {
  static std::once_flag wifi;
  std::call_once(wifi, [] { std::thread(ObserveWifi).detach(); });
  registrar->AddPlugin(std::make_unique<OpenRemoteNativePlugin>(registrar));
}

OpenRemoteNativePlugin::OpenRemoteNativePlugin(flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar),
      chinese_(PRIMARYLANGID(::GetUserDefaultUILanguage()) == LANG_CHINESE) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      registrar->messenger(), "openremote_native", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleMethodCall(call, std::move(result));
  });
  proc_delegate_id_ = registrar->RegisterTopLevelWindowProcDelegate(
      [this](HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
        return HandleWindowProc(hwnd, message, wparam, lparam);
      });
  remote_ = std::make_unique<RemoteChannel>(registrar);
  keyboard_ = std::make_unique<KeyboardHook>(registrar);
  pointer_lock_ = std::make_unique<PointerLock>(registrar);
}

OpenRemoteNativePlugin::~OpenRemoteNativePlugin() {
  RemoveTrayIcon();
  if (drop_enabled_) {
    if (HWND hwnd = Window()) {
      if (drop_target_) {
        ::RevokeDragDrop(hwnd);
      } else {
        ::DragAcceptFiles(hwnd, FALSE);
      }
    }
    if (drop_target_) {
      auto* dt = static_cast<FileDropTarget*>(drop_target_);
      dt->Disable();
      dt->Release();
      drop_target_ = nullptr;
    }
    drop_enabled_ = false;
  }
  if (drop_ole_initialized_) ::OleUninitialize();
  DetachCursorSubclass();
  cursor_cache_.Clear();
  pointer_lock_.reset();
  keyboard_.reset();
  remote_.reset();
  if (proc_delegate_id_ >= 0) registrar_->UnregisterTopLevelWindowProcDelegate(proc_delegate_id_);
}

void OpenRemoteNativePlugin::AttachCursorSubclass() {
  auto* view = registrar_->GetView();
  HWND view_hwnd = view ? view->GetNativeWindow() : nullptr;
  if (!view_hwnd || view_hwnd == cursor_view_hwnd_) return;
  DetachCursorSubclass();
  if (::SetWindowSubclass(view_hwnd, CursorSubclassProc, 0x4F524355, reinterpret_cast<DWORD_PTR>(this))) {
    cursor_view_hwnd_ = view_hwnd;
  }
}

void OpenRemoteNativePlugin::DetachCursorSubclass() {
  if (cursor_view_hwnd_) {
    ::RemoveWindowSubclass(cursor_view_hwnd_, CursorSubclassProc, 0x4F524355);
    cursor_view_hwnd_ = nullptr;
  }
  active_remote_cursor_ = nullptr;
}

LRESULT CALLBACK OpenRemoteNativePlugin::CursorSubclassProc(
    HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam, UINT_PTR, DWORD_PTR ref_data) {
  auto* self = reinterpret_cast<OpenRemoteNativePlugin*>(ref_data);
  if (message == WM_SETCURSOR && LOWORD(lparam) == HTCLIENT && self && self->active_remote_cursor_) {
    ::SetCursor(self->active_remote_cursor_);
    return TRUE;
  }
  if (message == WM_NCDESTROY && self) {
    self->cursor_view_hwnd_ = nullptr;
    self->active_remote_cursor_ = nullptr;
  }
  return ::DefSubclassProc(hwnd, message, wparam, lparam);
}

namespace {

// Resize border thickness for the window's DPI.
void FrameThickness(HWND hwnd, int* x, int* y) {
  const UINT dpi = ::GetDpiForWindow(hwnd);
  const int padded = ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  *x = ::GetSystemMetricsForDpi(SM_CXFRAME, dpi) + padded;
  *y = ::GetSystemMetricsForDpi(SM_CYFRAME, dpi) + padded;
}

}  // namespace

const wchar_t* OpenRemoteNativePlugin::AppNameW() const {
  return chinese_ ? L"\u5f00\u6e90\u8fdc\u63a7" : L"Open Remote";
}

void OpenRemoteNativePlugin::UpdateTrayTip() {
  if (!tray_hwnd_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = tray_hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_TIP;
  const std::wstring tip = terminal_peers_.empty()
      ? std::wstring(AppNameW())
      : (std::wstring(AppNameW()) + (chinese_ ? L" - \u7ec8\u7aef: " : L" - Terminal: ") +
         channel_internal::Wide(terminal_peers_));
  wcsncpy_s(nid.szTip, tip.c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void OpenRemoteNativePlugin::EnsureTrayIcon(HWND hwnd) {
  if (!hwnd || tray_hwnd_ != nullptr) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kTrayCallbackMessage;
  HICON icon = reinterpret_cast<HICON>(::SendMessageW(hwnd, WM_GETICON, ICON_SMALL, 0));
  if (!icon) icon = reinterpret_cast<HICON>(::GetClassLongPtrW(hwnd, GCLP_HICONSM));
  if (!icon) icon = reinterpret_cast<HICON>(::GetClassLongPtrW(hwnd, GCLP_HICON));
  if (!icon) icon = ::LoadIconW(nullptr, IDI_APPLICATION);
  nid.hIcon = icon;
  wcsncpy_s(nid.szTip, AppNameW(), _TRUNCATE);
  if (::Shell_NotifyIconW(NIM_ADD, &nid)) {
    tray_hwnd_ = hwnd;
    if (!terminal_peers_.empty()) UpdateTrayTip();
  }
}

void OpenRemoteNativePlugin::RemoveTrayIcon() {
  if (!tray_hwnd_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = tray_hwnd_;
  nid.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  tray_hwnd_ = nullptr;
}

void OpenRemoteNativePlugin::ShowTrayHint(const std::wstring& title, const std::wstring& body) {
  if (!tray_hwnd_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = tray_hwnd_;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = NIIF_INFO;
  wcsncpy_s(nid.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(nid.szInfo, body.c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void OpenRemoteNativePlugin::ShowFromTray(HWND hwnd) {
  if (!hwnd) return;
  ::ShowWindow(hwnd, ::IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(hwnd);
  RemoveTrayIcon();
}

void OpenRemoteNativePlugin::ShowTrayMenu(HWND hwnd) {
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kTrayMenuOpen, AppNameW());
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kTrayMenuSettings, chinese_ ? L"\u8bbe\u7f6e" : L"Settings");
  ::AppendMenuW(menu, MF_STRING, kTrayMenuAbout, chinese_ ? L"\u5173\u4e8e" : L"About");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kTrayMenuQuit, chinese_ ? L"\u9000\u51fa" : L"Quit");
  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  const UINT cmd = ::TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_NONOTIFY | TPM_RETURNCMD,
                                    pt.x, pt.y, 0, hwnd, nullptr);
  ::DestroyMenu(menu);
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  if (cmd == kTrayMenuOpen) {
    ShowFromTray(hwnd);
  } else if (cmd == kTrayMenuSettings) {
    ShowFromTray(hwnd);
    channel_->InvokeMethod("trayAction", std::make_unique<flutter::EncodableValue>("openSettings"));
  } else if (cmd == kTrayMenuAbout) {
    ShowFromTray(hwnd);
    channel_->InvokeMethod("trayAction", std::make_unique<flutter::EncodableValue>("openAbout"));
  } else if (cmd == kTrayMenuQuit) {
    allow_close_ = true;
    RemoveTrayIcon();
    ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
}

std::optional<LRESULT> OpenRemoteNativePlugin::HandleWindowProc(HWND hwnd, UINT message, WPARAM wparam,
                                                           LPARAM lparam) {
  if (message == WM_DISPLAYCHANGE) {
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    if (EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &mode)) {
      or_log::Observe(or_log::Change::Mode, mode.dmPelsWidth, mode.dmPelsHeight, mode.dmDisplayFrequency * 1000LL);
    }
    static int screens = -1;
    const int count = GetSystemMetrics(SM_CMONITORS);
    if (screens >= 0 && screens != count) or_log::Observe(count > screens ? or_log::Change::Plug : or_log::Change::Unplug);
    screens = count;
  }
  if (message == WM_POWERBROADCAST) {
    if (wparam == PBT_APMSUSPEND) or_log::Observe(or_log::Change::Sleep);
    if (wparam == PBT_APMRESUMEAUTOMATIC) or_log::Observe(or_log::Change::Wake);
    if (wparam == PBT_APMPOWERSTATUSCHANGE) {
      SYSTEM_POWER_STATUS status{};
      if (GetSystemPowerStatus(&status)) or_log::Observe(status.SystemStatusFlag ? or_log::Change::Low : or_log::Change::Normal);
    }
    if (wparam == PBT_APMSUSPEND) or_log::asleep.store(true);
    if (wparam == PBT_APMRESUMEAUTOMATIC || wparam == PBT_APMRESUMESUSPEND) or_log::asleep.store(false);
  }
  // The runner of a second launch asks the running one to come back.
  static const UINT show_message = ::RegisterWindowMessageW(L"OpenRemote.ShowMainWindow");
  static const UINT taskbar_created = ::RegisterWindowMessageW(L"TaskbarCreated");
  if (message == show_message) {
    ShowFromTray(hwnd);
    return 0;
  }
  if (message == taskbar_created && tray_hwnd_) {
    // Explorer restarted and dropped every icon.
    tray_hwnd_ = nullptr;
    EnsureTrayIcon(hwnd);
  }
  // Installers (Restart Manager) and signing out must be able to end the app.
  if (message == WM_QUERYENDSESSION) allow_close_ = true;
  if (message == WM_ENDSESSION) {
    allow_close_ = wparam != 0;
    if (wparam && (lparam & ENDSESSION_CLOSEAPP)) ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
  if (message == WM_CLOSE && close_to_tray_ && !allow_close_) {
    EnsureTrayIcon(hwnd);
    if (!tray_hwnd_) {
      ::ShowWindow(hwnd, SW_MINIMIZE);
      return 0;
    }
    ::ShowWindow(hwnd, SW_HIDE);
    channel_->InvokeMethod("trayAction", std::make_unique<flutter::EncodableValue>("hidden"));
    return 0;
  }
  if (message == WM_DESTROY) {
    RemoveTrayIcon();
  }
  if (message == WM_SETICON && wparam == ICON_SMALL && tray_hwnd_ == hwnd && lparam != 0) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = tray_hwnd_;
    nid.uID = kTrayIconId;
    nid.uFlags = NIF_ICON;
    nid.hIcon = reinterpret_cast<HICON>(lparam);
    ::Shell_NotifyIconW(NIM_MODIFY, &nid);
  }
  if (message == kTrayCallbackMessage) {
    const UINT evt = LOWORD(lparam);
    if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK) {
      ShowFromTray(hwnd);
      return 0;
    }
    if (evt == WM_RBUTTONUP || evt == WM_CONTEXTMENU) {
      ShowTrayMenu(hwnd);
      return 0;
    }
  }
  if (message == WM_DROPFILES && drop_enabled_) {
    HDROP hDrop = reinterpret_cast<HDROP>(wparam);
    POINT pt{};
    ::DragQueryPoint(hDrop, &pt);
    auto paths = ExtractDropPaths(hDrop);
    ::DragFinish(hDrop);
    if (!paths.empty()) {
      const double scale = (std::max)(1.0, ::GetDpiForWindow(hwnd) / 96.0);
      flutter::EncodableList list;
      list.reserve(paths.size());
      for (const auto& p : paths) list.push_back(flutter::EncodableValue(p));
      channel_->InvokeMethod(
          "externalFileDrop",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
              {flutter::EncodableValue("phase"), flutter::EncodableValue("dropped")},
              {flutter::EncodableValue("x"), flutter::EncodableValue(static_cast<double>(pt.x) / scale)},
              {flutter::EncodableValue("y"), flutter::EncodableValue(static_cast<double>(pt.y) / scale)},
              {flutter::EncodableValue("paths"), flutter::EncodableValue(std::move(list))},
          }));
    }
    return 0;
  }
  if (message == WM_GETMINMAXINFO && (min_width_ > 0 || (!resizable_ && max_width_ > 0))) {
    const double scale = ::GetDpiForWindow(hwnd) / 96.0;
    auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
    if (min_width_ > 0) {
      info->ptMinTrackSize.x = static_cast<LONG>(min_width_ * scale);
      info->ptMinTrackSize.y = static_cast<LONG>(min_height_ * scale);
    }
    if (!resizable_ && max_width_ > 0) {
      info->ptMaxTrackSize.x = static_cast<LONG>(max_width_ * scale);
      info->ptMaxTrackSize.y = static_cast<LONG>(max_height_ * scale);
    }
    return 0;
  }
  if (fullscreen_ && message == WM_NCCALCSIZE && wparam) return 0;  // All client area.
  if (!immersive_) return std::nullopt;
  switch (message) {
    case WM_NCCALCSIZE: {
      if (!wparam) return std::nullopt;
      if (!resizable_) return 0;  // Fixed utility window: no resize border inset.
      // Keep the side and bottom resize borders; drop the caption. A
      // maximized window hangs over the screen edge by the frame size, so
      // inset the top too.
      auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
      int fx = 0, fy = 0;
      FrameThickness(hwnd, &fx, &fy);
      params->rgrc[0].left += fx;
      params->rgrc[0].right -= fx;
      params->rgrc[0].bottom -= fy;
      if (::IsZoomed(hwnd)) params->rgrc[0].top += fy;
      return 0;
    }
    case WM_SIZE: {
      const bool maximized = wparam == SIZE_MAXIMIZED;
      if (maximized != was_maximized_ && (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED)) {
        was_maximized_ = maximized;
        channel_->InvokeMethod("maximized", std::make_unique<flutter::EncodableValue>(maximized));
      }
      return std::nullopt;
    }
  }
  return std::nullopt;
}

namespace {

using Microsoft::WRL::ComPtr;

// Encodes [source] as JPEG at [quality] (0-1) into [out].
bool EncodeJpeg(IWICImagingFactory* factory, IWICBitmapSource* source, float quality, std::vector<uint8_t>& out) {
  ComPtr<IStream> stream;
  if (FAILED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream))) return false;
  ComPtr<IWICBitmapEncoder> encoder;
  if (FAILED(factory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, &encoder)) ||
      FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache))) {
    return false;
  }
  ComPtr<IWICBitmapFrameEncode> frame;
  ComPtr<IPropertyBag2> options;
  if (FAILED(encoder->CreateNewFrame(&frame, &options))) return false;
  PROPBAG2 option = {};
  option.pstrName = const_cast<LPOLESTR>(L"ImageQuality");
  VARIANT value;
  ::VariantInit(&value);
  value.vt = VT_R4;
  value.fltVal = quality;
  options->Write(1, &option, &value);
  UINT width = 0, height = 0;
  source->GetSize(&width, &height);
  WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
  if (FAILED(frame->Initialize(options.Get())) || FAILED(frame->SetSize(width, height)) ||
      FAILED(frame->SetPixelFormat(&format)) || FAILED(frame->WriteSource(source, nullptr)) ||
      FAILED(frame->Commit()) || FAILED(encoder->Commit())) {
    return false;
  }
  HGLOBAL memory = nullptr;
  if (FAILED(::GetHGlobalFromStream(stream.Get(), &memory))) return false;
  STATSTG stat = {};
  stream->Stat(&stat, STATFLAG_NONAME);
  const auto size = static_cast<size_t>(stat.cbSize.QuadPart);
  const void* bytes = ::GlobalLock(memory);
  if (!bytes) return false;
  out.assign(static_cast<const uint8_t*>(bytes), static_cast<const uint8_t*>(bytes) + size);
  ::GlobalUnlock(memory);
  return true;
}

// Path and last-write time of the wallpaper file, to notice a change
// without decoding it; empty when there is none.
std::string WallpaperStamp() {
  wchar_t path[MAX_PATH] = {};
  if (!::SystemParametersInfoW(SPI_GETDESKWALLPAPER, MAX_PATH, path, 0) || path[0] == L'\0') return "";
  WIN32_FILE_ATTRIBUTE_DATA data = {};
  ::GetFileAttributesExW(path, GetFileExInfoStandard, &data);
  const int size = ::WideCharToMultiByte(CP_UTF8, 0, path, -1, nullptr, 0, nullptr, nullptr);
  std::string utf8(size > 0 ? size - 1 : 0, '\0');
  if (size > 0) ::WideCharToMultiByte(CP_UTF8, 0, path, -1, utf8.data(), size, nullptr, nullptr);
  return utf8 + "|" + std::to_string(data.ftLastWriteTime.dwHighDateTime) + ":" +
         std::to_string(data.ftLastWriteTime.dwLowDateTime);
}

// The desktop wallpaper as a JPEG of at most 96 KiB (the server's limit),
// or an error message.
std::variant<std::vector<uint8_t>, std::string> WallpaperJpeg() {
  wchar_t path[MAX_PATH] = {};
  if (!::SystemParametersInfoW(SPI_GETDESKWALLPAPER, MAX_PATH, path, 0) || path[0] == L'\0') {
    return std::string("no wallpaper (solid colour)");
  }
  ComPtr<IWICImagingFactory> factory;
  if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)))) {
    return std::string("WIC unavailable");
  }
  ComPtr<IWICBitmapDecoder> decoder;
  ComPtr<IWICBitmapFrameDecode> frame;
  if (FAILED(factory->CreateDecoderFromFilename(path, nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand,
                                                &decoder)) ||
      FAILED(decoder->GetFrame(0, &frame))) {
    return std::string("cannot read wallpaper file");
  }
  UINT width = 0, height = 0;
  frame->GetSize(&width, &height);
  if (width == 0 || height == 0) return std::string("empty wallpaper");
  constexpr size_t kLimit = 96 * 1024;
  for (const UINT maximum : {960u, 720u}) {
    const double scale = (std::min)(1.0, static_cast<double>(maximum) / (std::max)(width, height));
    const UINT w = (std::max)(1u, static_cast<UINT>(width * scale));
    const UINT h = (std::max)(1u, static_cast<UINT>(height * scale));
    ComPtr<IWICBitmapScaler> scaler;
    ComPtr<IWICFormatConverter> converter;
    if (FAILED(factory->CreateBitmapScaler(&scaler)) ||
        FAILED(scaler->Initialize(frame.Get(), w, h, WICBitmapInterpolationModeFant)) ||
        FAILED(factory->CreateFormatConverter(&converter)) ||
        FAILED(converter->Initialize(scaler.Get(), GUID_WICPixelFormat24bppBGR, WICBitmapDitherTypeNone, nullptr, 0,
                                     WICBitmapPaletteTypeCustom))) {
      return std::string("cannot scale wallpaper");
    }
    for (const float quality : {0.75f, 0.57f, 0.39f}) {
      std::vector<uint8_t> jpeg;
      if (EncodeJpeg(factory.Get(), converter.Get(), quality, jpeg) && !jpeg.empty() && jpeg.size() <= kLimit) {
        return jpeg;
      }
    }
  }
  return std::string("wallpaper too large to compress");
}

}  // namespace

HWND OpenRemoteNativePlugin::Window() const {
  auto* view = registrar_->GetView();
  if (!view) return nullptr;
  return ::GetAncestor(view->GetNativeWindow(), GA_ROOT);
}

void OpenRemoteNativePlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();

  if (method == "diagnosticMic") {
    result->Success(flutter::EncodableValue(std::string(MicrophoneConsentDenied() ? "denied" : "unknown")));
    return;
  }
  if (method == "computerName") {
    const std::string name = ReadComputerName();
    if (name.empty()) {
      result->Success();
    } else {
      result->Success(flutter::EncodableValue(name));
    }
    return;
  }

  if (method == "terminalFonts") {
    std::set<std::wstring> families;
    if (HDC dc = ::GetDC(nullptr)) {
      LOGFONTW filter{};
      filter.lfCharSet = DEFAULT_CHARSET;
      ::EnumFontFamiliesExW(dc, &filter, CollectTerminalFont, reinterpret_cast<LPARAM>(&families), 0);
      ::ReleaseDC(nullptr, dc);
    }
    flutter::EncodableList names;
    for (const auto& name : families) names.emplace_back(channel_internal::Utf8(name));
    result->Success(flutter::EncodableValue(names));
    return;
  }

  if (method == "info") {
    const OsVersion v = QueryVersion();
    // Windows 11 still reports major 10; the build number tells them apart.
    flutter::EncodableMap map{
        {flutter::EncodableValue("os"), flutter::EncodableValue("windows")},
        {flutter::EncodableValue("major"), flutter::EncodableValue(v.build >= 22000 ? 11 : static_cast<int>(v.major))},
        {flutter::EncodableValue("minor"), flutter::EncodableValue(static_cast<int>(v.minor))},
        {flutter::EncodableValue("build"), flutter::EncodableValue(static_cast<int>(v.build))},
    };
    result->Success(flutter::EncodableValue(map));
    return;
  }

  if (method == "deviceDetails") {
    result->Success(flutter::EncodableValue(ReadDeviceDetails()));
    return;
  }

  if (method == "setDark") {
    if (HWND hwnd = Window()) ApplyDark(hwnd, ReadDark(call.arguments()));
    result->Success();
    return;
  }

  if (method == "enableBackdrop") {
    HWND hwnd = Window();
    // OPENREMOTE_NO_BACKDROP=1 keeps the classic opaque window (diagnostics).
    wchar_t flag[8] = {};
    const bool disabled = ::GetEnvironmentVariableW(L"OPENREMOTE_NO_BACKDROP", flag, 8) > 0;
    if (!hwnd || disabled || QueryVersion().build < 22621) {
      result->Success(flutter::EncodableValue("none"));
      return;
    }
    ApplyDark(hwnd, ReadDark(call.arguments()));
    double bar_height = 0;
    if (const auto* map = std::get_if<flutter::EncodableMap>(call.arguments())) {
      if (auto it = map->find(flutter::EncodableValue("barHeight")); it != map->end()) {
        if (const auto* d = std::get_if<double>(&it->second)) bar_height = *d;
        else if (const auto* i = std::get_if<int32_t>(&it->second)) bar_height = *i;
      }
    }
    // Extend the DWM frame over the title bar (or whole client area) so transparent
    // Flutter pixels reveal the system Mica backdrop.
    MARGINS margins{-1, -1, -1, -1};
    if (bar_height > 0) {
      const UINT dpi = ::GetDpiForWindow(hwnd);
      const int px = ::MulDiv(static_cast<int>(std::lround(bar_height)), dpi ? dpi : 96, 96);
      margins = MARGINS{0, 0, px, 0};
    }
    ::DwmExtendFrameIntoClientArea(hwnd, &margins);
    int type = kBackdropMainWindow;
    const HRESULT hr = ::DwmSetWindowAttribute(hwnd, kSystemBackdropType, &type, sizeof(type));
    // Windows 11 22H2+ still paints the caption band with the system accent
    // color when "Show accent color on title bars and window borders" is on,
    // even over Mica. Hand the caption back to the material; the border keeps
    // its system default.
    const DWORD caption = SUCCEEDED(hr) ? kColorNone : kColorDefault;
    ::DwmSetWindowAttribute(hwnd, kCaptionColor, &caption, sizeof(caption));
    result->Success(flutter::EncodableValue(SUCCEEDED(hr) ? "mica" : "none"));
    return;
  }

  if (method == "setRemoteCursor") {
    if (const auto* map = std::get_if<flutter::EncodableMap>(call.arguments())) {
      const auto bytes_it = map->find(flutter::EncodableValue("bytes"));
      if (bytes_it != map->end()) {
        if (const auto* bytes = std::get_if<std::vector<uint8_t>>(&bytes_it->second)) {
          auto read_num = [&](const char* key) -> double {
            auto it = map->find(flutter::EncodableValue(key));
            if (it == map->end()) return 0.0;
            if (const auto* d = std::get_if<double>(&it->second)) return *d;
            if (const auto* i = std::get_if<int32_t>(&it->second)) return *i;
            if (const auto* l = std::get_if<int64_t>(&it->second)) return static_cast<double>(*l);
            return 0.0;
          };
          HWND hwnd = Window();
          const UINT dpi = hwnd ? ::GetDpiForWindow(hwnd) : ::GetDpiForSystem();
          HCURSOR cursor = cursor_cache_.GetOrCreate(
              bytes->data(), bytes->size(),
              read_num("logicalWidth"), read_num("logicalHeight"),
              read_num("hotX"), read_num("hotY"), dpi);
          if (cursor) {
            AttachCursorSubclass();
            active_remote_cursor_ = cursor;
            ::SetCursor(cursor);
          } else if (active_remote_cursor_) {
            active_remote_cursor_ = nullptr;
            ::SetCursor(::LoadCursor(nullptr, IDC_ARROW));
          }
        }
      }
    }
    result->Success();
    return;
  }

  if (method == "resetRemoteCursor") {
    if (active_remote_cursor_) {
      active_remote_cursor_ = nullptr;
      ::SetCursor(::LoadCursor(nullptr, IDC_ARROW));
    }
    result->Success();
    return;
  }

  if (method == "enableImmersiveTitleBar") {
    HWND hwnd = Window();
    if (!hwnd) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    immersive_ = true;
    was_maximized_ = ::IsZoomed(hwnd) != FALSE;
    // A frame margin keeps the DWM shadow once the caption is gone (Mica
    // already extended it over the whole window).
    if (QueryVersion().build < 22621) {
      MARGINS margins{0, 0, 1, 0};
      ::DwmExtendFrameIntoClientArea(hwnd, &margins);
    }
    // With the frame extended (Mica), DWM would still paint its own caption
    // buttons over our title bar; they only appear for WS_SYSMENU windows.
    // Minimize from the taskbar, snapping and Alt+F4 keep working.
    ::SetWindowLongPtr(hwnd, GWL_STYLE, ::GetWindowLongPtr(hwnd, GWL_STYLE) & ~WS_SYSMENU);
    ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                   SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "startDrag" || method == "startResizeTop") {
    if (HWND hwnd = Window()) {
      ::ReleaseCapture();
      // SC_MOVE / SC_SIZE + direction: Windows runs its own move/size loop.
      const WPARAM command = method == "startDrag" ? (SC_MOVE | HTCAPTION) : (SC_SIZE | 3 /* WMSZ_TOP */);
      ::PostMessage(hwnd, WM_SYSCOMMAND, command, 0);
    }
    result->Success();
    return;
  }

  if (method == "toggleFullScreen") {
    HWND hwnd = Window();
    if (!hwnd) {
      result->Success();
      return;
    }
    if (!fullscreen_) {
      saved_style_ = ::GetWindowLongPtr(hwnd, GWL_STYLE);
      saved_placement_.length = sizeof(WINDOWPLACEMENT);
      ::GetWindowPlacement(hwnd, &saved_placement_);
      MONITORINFO monitor{sizeof(MONITORINFO)};
      ::GetMonitorInfo(::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &monitor);
      fullscreen_ = true;
      ::SetWindowLongPtr(hwnd, GWL_STYLE, (saved_style_ & ~(WS_OVERLAPPEDWINDOW | WS_MAXIMIZE)) | WS_POPUP);
      const RECT r = monitor.rcMonitor;
      ::SetWindowPos(hwnd, HWND_TOP, r.left, r.top, r.right - r.left, r.bottom - r.top,
                     SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    } else {
      fullscreen_ = false;
      ::SetWindowLongPtr(hwnd, GWL_STYLE, saved_style_);
      ::SetWindowPlacement(hwnd, &saved_placement_);
      ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
    }
    channel_->InvokeMethod("fullScreen", std::make_unique<flutter::EncodableValue>(fullscreen_));
    result->Success();
    return;
  }

  if (method == "monitorCount") {
    result->Success(flutter::EncodableValue(::GetSystemMetrics(SM_CMONITORS)));
    return;
  }
  if (method == "isFullScreen") {
    result->Success(flutter::EncodableValue(fullscreen_));
    return;
  }

  if (method == "minimize") {
    if (HWND hwnd = Window()) ::ShowWindow(hwnd, SW_MINIMIZE);
    result->Success();
    return;
  }

  if (method == "toggleMaximize") {
    if (HWND hwnd = Window()) ::ShowWindow(hwnd, ::IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
    result->Success();
    return;
  }

  if (method == "isMaximized") {
    HWND hwnd = Window();
    result->Success(flutter::EncodableValue(hwnd && ::IsZoomed(hwnd)));
    return;
  }

  if (method == "setWindowTitle") {
    HWND hwnd = Window();
    if (hwnd) {
      if (const auto* text = std::get_if<std::string>(call.arguments())) {
        const int len = ::MultiByteToWideChar(CP_UTF8, 0, text->c_str(), -1, nullptr, 0);
        if (len > 0) {
          std::wstring wide(len, L'\0');
          ::MultiByteToWideChar(CP_UTF8, 0, text->c_str(), -1, wide.data(), len);
          ::SetWindowTextW(hwnd, wide.c_str());
        }
      }
    }
    result->Success();
    return;
  }

  if (method == "configureWindow") {
    HWND hwnd = Window();
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (hwnd && args) {
      auto number = [args](const char* key, double fallback) {
        auto it = args->find(flutter::EncodableValue(key));
        if (it == args->end()) return fallback;
        if (const auto* d = std::get_if<double>(&it->second)) return *d;
        if (const auto* i = std::get_if<int32_t>(&it->second)) return static_cast<double>(*i);
        return fallback;
      };
      auto title = args->find(flutter::EncodableValue("title"));
      if (title != args->end()) {
        if (const auto* text = std::get_if<std::string>(&title->second)) {
          const int len = ::MultiByteToWideChar(CP_UTF8, 0, text->c_str(), -1, nullptr, 0);
          std::wstring wide(len, L'\0');
          ::MultiByteToWideChar(CP_UTF8, 0, text->c_str(), -1, wide.data(), len);
          ::SetWindowTextW(hwnd, wide.c_str());
        }
      }
      auto boolean = [args](const char* key, bool fallback) {
        auto it = args->find(flutter::EncodableValue(key));
        if (it == args->end()) return fallback;
        if (const auto* b = std::get_if<bool>(&it->second)) return *b;
        return fallback;
      };
      const bool resizable = boolean("resizable", true);
      const bool close_only = boolean("closeOnly", false);
      resizable_ = resizable;
      LONG_PTR style = ::GetWindowLongPtr(hwnd, GWL_STYLE);
      if (!resizable) {
        style &= ~(WS_THICKFRAME | WS_MAXIMIZEBOX);
      } else {
        style |= WS_THICKFRAME | WS_MAXIMIZEBOX;
      }
      if (close_only) {
        style &= ~(WS_MINIMIZEBOX | WS_MAXIMIZEBOX);
      } else {
        style |= WS_MINIMIZEBOX;
      }
      ::SetWindowLongPtr(hwnd, GWL_STYLE, style);
      const double logical_w = number("width", 1280);
      const double logical_h = number("height", 800);
      min_width_ = static_cast<int>(number("minWidth", 640));
      min_height_ = static_cast<int>(number("minHeight", 400));
      max_width_ = resizable ? 0 : static_cast<int>(logical_w);
      max_height_ = resizable ? 0 : static_cast<int>(logical_h);
      // Size in logical pixels, fitted to the work area of the monitor the
      // user is working on, centred. Child windows are separate processes
      // that start on the primary monitor, so centring on their own monitor
      // put the message center and sessions away from the main window when
      // it lived on a second display. The pointer is on the monitor where
      // the user just clicked to open this window.
      POINT cursor{};
      HMONITOR target = ::GetCursorPos(&cursor)
                            ? ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)
                            : ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      MONITORINFO monitor{sizeof(MONITORINFO)};
      ::GetMonitorInfo(target, &monitor);
      const RECT work = monitor.rcWork;
      if (::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) != target) {
        // Move first so a DPI change between monitors is handled before the
        // final size is applied in the target monitor's scale.
        ::SetWindowPos(hwnd, nullptr, work.left + 16, work.top + 16, 0, 0,
                       SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOSIZE);
      }
      const double scale = ::GetDpiForWindow(hwnd) / 96.0;
      const int work_w = work.right - work.left, work_h = work.bottom - work.top;
      const int w = (std::min)(static_cast<int>(number("width", 1280) * scale), work_w - static_cast<int>(40 * scale));
      const int h = (std::min)(static_cast<int>(number("height", 800) * scale), work_h - static_cast<int>(24 * scale));
      ::SetWindowPos(hwnd, nullptr, work.left + (work_w - w) / 2, work.top + (work_h - h) / 2, w, h,
                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }
    result->Success();
    return;
  }

  if (method == "listInstalledApps") {
    auto reply = std::shared_ptr(std::move(result));
    std::thread([reply] {
      auto apps = remote_apps::Catalog();
      channel_internal::OnMain([reply, apps = std::move(apps)] {
        reply->Success(flutter::EncodableValue(apps));
      });
    }).detach();
    return;
  }

  if (method == "wallpaperStamp") {
    const std::string stamp = WallpaperStamp();
    result->Success(stamp.empty() ? flutter::EncodableValue() : flutter::EncodableValue(stamp));
    return;
  }

  if (method == "wallpaper") {
    auto jpeg = WallpaperJpeg();
    if (auto* bytes = std::get_if<std::vector<uint8_t>>(&jpeg)) {
      result->Success(flutter::EncodableValue(*bytes));
    } else {
      result->Error("unavailable", std::get<std::string>(jpeg));
    }
    return;
  }

  if (method == "helperInfo") {
    const std::wstring path = channel_internal::HelperPath();
    if (path.empty()) {
      result->Success();
      return;
    }
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("path"), flutter::EncodableValue(channel_internal::Utf8(path))},
    }));
    return;
  }

  if (method == "revealInFileManager") {
    std::string utf8_path;
    if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
      auto it = args->find(flutter::EncodableValue("path"));
      if (it != args->end()) {
        if (const auto* s = std::get_if<std::string>(&it->second)) utf8_path = *s;
      }
    }
    if (utf8_path.empty()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    std::wstring wide = channel_internal::Wide(utf8_path);
    // Dart joins paths with '/', which the shell cannot parse.
    std::replace(wide.begin(), wide.end(), L'/', L'\\');
    bool ok = false;
    if (PIDLIST_ABSOLUTE pidl = ::ILCreateFromPathW(wide.c_str())) {
      ok = SUCCEEDED(::SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0));
      ::ILFree(pidl);
    }
    if (!ok) {
      const std::wstring arg = L"/select,\"" + wide + L"\"";
      HINSTANCE h = ::ShellExecuteW(nullptr, L"open", L"explorer.exe", arg.c_str(), nullptr, SW_SHOWNORMAL);
      ok = reinterpret_cast<INT_PTR>(h) > 32;
    }
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "pickDirectory" || method == "pickCablePackage") {
    std::wstring title;
    std::wstring initial;
    if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
      auto read = [args](const char* key) {
        auto it = args->find(flutter::EncodableValue(key));
        if (it == args->end()) return std::wstring();
        const auto* s = std::get_if<std::string>(&it->second);
        return s ? channel_internal::Wide(*s) : std::wstring();
      };
      title = read("title");
      initial = read("initial");
    }
    ComPtr<IFileOpenDialog> dialog;
    if (FAILED(::CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER,
                                  IID_PPV_ARGS(&dialog)))) {
      result->Error("unavailable", "folder picker unavailable");
      return;
    }
    DWORD options = 0;
    dialog->GetOptions(&options);
    const bool package = method == "pickCablePackage";
    dialog->SetOptions(options | (package ? FOS_FILEMUSTEXIST : FOS_PICKFOLDERS) |
                       FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST);
    if (package) {
      const COMDLG_FILTERSPEC filter{L"VB-CABLE (*.zip)", L"*.zip"};
      dialog->SetFileTypes(1, &filter);
    }
    if (!title.empty()) dialog->SetTitle(title.c_str());
    if (!initial.empty()) {
      ComPtr<IShellItem> folder;
      if (SUCCEEDED(::SHCreateItemFromParsingName(initial.c_str(), nullptr,
                                                  IID_PPV_ARGS(&folder)))) {
        dialog->SetFolder(folder.Get());
      }
    }
    if (FAILED(dialog->Show(Window()))) {
      result->Success();
      return;
    }
    ComPtr<IShellItem> picked;
    PWSTR path = nullptr;
    if (FAILED(dialog->GetResult(&picked)) ||
        FAILED(picked->GetDisplayName(SIGDN_FILESYSPATH, &path)) || !path) {
      result->Success();
      return;
    }
    const std::string utf8 = channel_internal::Utf8(path);
    ::CoTaskMemFree(path);
    result->Success(flutter::EncodableValue(utf8));
    return;
  }

  if (method == "enableExternalFileDrop") {
    bool enabled = false;
    if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
      auto it = args->find(flutter::EncodableValue("enabled"));
      if (it != args->end()) {
        if (const auto* b = std::get_if<bool>(&it->second)) enabled = *b;
      }
    }
    HWND hwnd = Window();
    if (!hwnd) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    if (enabled && !drop_enabled_) {
      if (!drop_ole_initialized_) {
        drop_ole_initialized_ = SUCCEEDED(::OleInitialize(nullptr));
      }
      auto* dt = new FileDropTarget(hwnd, channel_.get());
      if (drop_ole_initialized_ && SUCCEEDED(::RegisterDragDrop(hwnd, dt))) {
        drop_target_ = dt;
      } else {
        dt->Release();
        ::DragAcceptFiles(hwnd, TRUE);
      }
      drop_enabled_ = true;
    } else if (!enabled && drop_enabled_) {
      if (drop_target_) {
        ::RevokeDragDrop(hwnd);
        auto* dt = static_cast<FileDropTarget*>(drop_target_);
        dt->Disable();
        dt->Release();
        drop_target_ = nullptr;
      } else {
        ::DragAcceptFiles(hwnd, FALSE);
      }
      drop_enabled_ = false;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "showWindow") {
    if (HWND hwnd = Window()) {
      ::ShowWindow(hwnd, ::IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
      ::SetForegroundWindow(hwnd);
    }
    result->Success();
    return;
  }

  if (method == "allowSessionForeground") {
    if (const auto* pid = std::get_if<int32_t>(call.arguments())) {
      ::AllowSetForegroundWindow(static_cast<DWORD>(*pid));
    }
    result->Success();
    return;
  }

  if (method == "winPreferences") {
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("launchAtLogin"), flutter::EncodableValue(ReadLaunchAtLogin())},
    }));
    return;
  }

  if (method == "winSetLaunchAtLogin") {
    const auto* enabled = std::get_if<bool>(call.arguments());
    if (!enabled) {
      result->Error("bad_args", "expected bool");
      return;
    }
    if (!WriteLaunchAtLogin(*enabled)) {
      result->Error("registry_failed", "failed to update startup registry key");
      return;
    }
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("launchAtLogin"), flutter::EncodableValue(ReadLaunchAtLogin())},
    }));
    return;
  }

  if (method == "setLanguage") {
    if (const auto* lang = std::get_if<std::string>(call.arguments())) {
      chinese_ = (*lang == "zh");
      UpdateTrayTip();
    }
    result->Success();
    return;
  }

  if (method == "terminalPeers") {
    const auto* peers = std::get_if<std::string>(call.arguments());
    if (peers && !peers->empty()) {
      terminal_peers_ = *peers;
      EnsureTrayIcon(Window());
      UpdateTrayTip();
    } else {
      terminal_peers_.clear();
      RemoveTrayIcon();
      if (close_to_tray_ && !::IsWindowVisible(Window())) EnsureTrayIcon(Window());
    }
    result->Success();
    return;
  }

  if (method == "showTrayHint") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    auto text = [&](const char* key) -> std::wstring {
      if (!args) return {};
      const auto it = args->find(flutter::EncodableValue(key));
      const auto* value = it == args->end() ? nullptr : std::get_if<std::string>(&it->second);
      return value ? channel_internal::Wide(*value) : std::wstring();
    };
    ShowTrayHint(text("title"), text("body"));
    result->Success();
    return;
  }

  if (method == "setCloseAction") {
    const auto* action = std::get_if<std::string>(call.arguments());
    if (!action || (*action != "tray" && *action != "quit")) {
      result->Error("bad_args", "expected tray or quit");
      return;
    }
    close_to_tray_ = (*action == "tray");
    if (!close_to_tray_) RemoveTrayIcon();
    result->Success();
    return;
  }

  if (method == "close") {
    // Same as the system close button: the main window follows the
    // close-to-tray preference, other windows never set it.
    if (HWND hwnd = Window()) ::PostMessage(hwnd, WM_CLOSE, 0, 0);
    result->Success();
    return;
  }

  result->NotImplemented();
}

}  // namespace openremote_native
