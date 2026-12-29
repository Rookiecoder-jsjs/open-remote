// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// The virtual display on Windows (Virtual Display Driver, MttVDD, installed
// by `open-remote service vdd-install`): the OpenRemote service enables its device
// while a session wants it. Individual outputs can join or leave the extended desktop.
#ifndef OPENREMOTE_NATIVE_REMOTE_DISPLAY_H_
#define OPENREMOTE_NATIVE_REMOTE_DISPLAY_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <cfgmgr32.h>
#include <cfg.h>
#include <setupapi.h>
#pragma comment(lib, "setupapi.lib")
#pragma comment(lib, "cfgmgr32.lib")

#include "remote_display_query.h"
#include "remote_service.h"

#include <algorithm>
#include <cwctype>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace openremote_native {
namespace virtual_display {

// OpenRemote's own device is installed (see internal/winsvc/vdd_windows.go).
inline bool Recorded() {
  wchar_t value[128] = {};
  DWORD size = sizeof(value);
  if (::RegGetValueW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\OpenRemote\\VirtualDisplay", L"Instance", RRF_RT_REG_SZ, nullptr,
                     value, &size) != ERROR_SUCCESS) {
    return false;
  }
  return IsDisplayInstance(value);
}

inline bool SettingsPathReady() {
  wchar_t value[1024] = {}, base[1024] = {};
  DWORD bytes = sizeof(value);
  const DWORD count = ::GetEnvironmentVariableW(L"ProgramData", base, 1024);
  if (count >= 1024 ||
      ::RegGetValueW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver", L"VDDPATH",
                     RRF_RT_REG_SZ, nullptr, value, &bytes) != ERROR_SUCCESS) return false;
  std::wstring expected(count ? base : L"C:\\ProgramData");
  expected += L"\\OpenRemote\\VirtualDisplay";
  std::wstring actual(value);
  std::replace(actual.begin(), actual.end(), L'/', L'\\');
  while (!actual.empty() && actual.back() == L'\\') actual.pop_back();
  return _wcsicmp(expected.c_str(), actual.c_str()) == 0;
}

// Mirror winsvc.displayHealth for frequent status queries. The full preflight
// (foreign adapters, package hashes, architecture) runs once per checklist.
inline bool Installed() {
  if (!Recorded() || !SettingsPathReady()) return false;
  HKEY pending = nullptr;
  if (::RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\OpenRemote\\VDDPendingRestart", 0, KEY_READ,
                       &pending) == ERROR_SUCCESS) {
    ::RegCloseKey(pending);
    return false;
  }
  std::wstring id(kDisplayInstance);
  DEVINST node = 0;
  ULONG status = 0, problem = 0;
  if (::CM_Locate_DevNodeW(&node, id.data(), CM_LOCATE_DEVNODE_NORMAL) != CR_SUCCESS ||
      ::CM_Get_DevNode_Status(&status, &problem, node, 0) != CR_SUCCESS ||
      ((status & DN_HAS_PROBLEM) ? problem != CM_PROB_DISABLED : !(status & DN_STARTED))) return false;
  wchar_t driver[256] = {}, ids[512] = {};
  ULONG size = sizeof(driver);
  if (::CM_Get_DevNode_Registry_PropertyW(node, CM_DRP_DRIVER, nullptr, driver, &size, 0) != CR_SUCCESS ||
      !driver[0]) return false;
  size = sizeof(ids) - sizeof(wchar_t);
  if (::CM_Get_DevNode_Registry_PropertyW(node, CM_DRP_HARDWAREID, nullptr, ids, &size, 0) != CR_SUCCESS) return false;
  for (auto ptr = ids; ptr < ids + sizeof(ids) / sizeof(*ids) && *ptr; ptr += wcslen(ptr) + 1) {
    if (!_wcsicmp(ptr, L"Root\\MttVDD") || !_wcsicmp(ptr, L"MttVDD")) return true;
  }
  return false;
}

inline bool ValidSize(int width, int height) {
  if (width < 320 || height < 240) return false;
  const int long_side = (std::max)(width, height);
  const int short_side = (std::min)(width, height);
  return long_side <= 7680 && short_side <= 4320;
}

// Preferred GPU friendly name for MttVDD ("auto" = prefer discrete GPU on
// multi-GPU PCs; empty/"default" = OS default; specific DXGI adapter name =
// bind to that GPU when currently online, else safely fall back to default).
inline std::mutex& PreferredGpuMutex() {
  static std::mutex mu;
  return mu;
}

inline std::string& PreferredGpuStorage() {
  static std::string gpu = "auto";
  return gpu;
}

inline void SetPreferredGpu(const std::string& gpu) {
  std::lock_guard<std::mutex> lock(PreferredGpuMutex());
  PreferredGpuStorage() = gpu.empty() ? "auto" : gpu;
}

inline std::string PreferredGpu() {
  std::lock_guard<std::mutex> lock(PreferredGpuMutex());
  return PreferredGpuStorage();
}

// Implemented in remote_video_encoder.cpp using live DXGI hardware adapter
// enumeration so offline GPUs (e.g. Eco/iGPU-only mode) fall back to default.
std::string ResolveConfiguredVirtualDisplayGpu();

inline std::string JsonEscapeGpu(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (unsigned char c : s) {
    if (c == '"' || c == '\\') {
      out.push_back('\\');
      out.push_back(static_cast<char>(c));
    } else if (c >= 0x20 && c != 0x7f) {
      out.push_back(static_cast<char>(c));
    }
  }
  return out;
}

// Asks the service to turn the device on (width×height preferred) or off.
inline bool Request(bool on, int width, int height, std::string* error, int count = 0,
                    const std::vector<std::pair<int, int>>& modes = {}) {
  std::string request = std::string("{\"display\":\"") + (on ? "on" : "off") +
                        "\",\"width\":" + std::to_string(width) + ",\"height\":" + std::to_string(height) +
                        ",\"count\":" + std::to_string(count);
  if (on && !modes.empty()) {
    request += ",\"modes\":[";
    bool first = true;
    int added = 0;
    for (const auto& [mw, mh] : modes) {
      if (!ValidSize(mw, mh) || added >= 8) continue;
      if (!first) request += ",";
      first = false;
      request += "[" + std::to_string(mw) + "," + std::to_string(mh) + "]";
      ++added;
    }
    request += "]";
  }
  if (on) {
    const std::string gpu = ResolveConfiguredVirtualDisplayGpu();
    if (!gpu.empty()) {
      request += ",\"gpu\":\"" + JsonEscapeGpu(gpu) + "\"";
    }
  }
  service_pipe::Issue issue = service_pipe::Issue::Absent;
  const auto reply = service_pipe::Call(request + "}", nullptr, !on, {}, &issue);
  if (reply.empty()) {
    if (error) {
      if (issue == service_pipe::Issue::DisplayNotReady) *error = "Recheck the virtual display driver on the Windows host";
      else if (issue == service_pipe::Issue::DisplayChange) *error = "Windows could not switch the virtual display. Check the driver on the host";
      else *error = "Check the Windows system helper and reconnect";
    }
    return false;
  }
  return true;
}

struct Configuration {
  std::vector<DISPLAYCONFIG_PATH_INFO> paths;
  std::vector<DISPLAYCONFIG_MODE_INFO> modes;
};

inline Configuration Query(UINT32 flags, bool* succeeded = nullptr) {
  if (succeeded) *succeeded = false;
  // The path count can change between calls when a monitor arrives.
  for (int attempt = 0; attempt < 3; ++attempt) {
    UINT32 paths = 0, modes = 0;
    if (::GetDisplayConfigBufferSizes(flags, &paths, &modes) != ERROR_SUCCESS) break;
    Configuration config;
    const LONG result = ReadDisplayConfig(paths, modes, config.paths, config.modes,
        [flags](auto* np, auto* p, auto* nm, auto* m) {
          return ::QueryDisplayConfig(flags, np, p, nm, m, nullptr);
        });
    if (result == ERROR_INSUFFICIENT_BUFFER) continue;
    if (result != ERROR_SUCCESS) break;
    if (succeeded) *succeeded = true;
    return config;
  }
  return {};
}

template <class Info>
void DeviceInfo(Info& info, DISPLAYCONFIG_DEVICE_INFO_TYPE type, LUID adapter, UINT32 id) {
  info.header.type = type;
  info.header.size = sizeof(info);
  info.header.adapterId = adapter;
  info.header.id = id;
}

inline std::wstring SourceName(const DISPLAYCONFIG_PATH_SOURCE_INFO& source) {
  DISPLAYCONFIG_SOURCE_DEVICE_NAME info{};
  DeviceInfo(info, DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, source.adapterId, source.id);
  return ::DisplayConfigGetDeviceInfo(&info.header) == ERROR_SUCCESS ? info.viewGdiDeviceName : L"";
}

// Resolve the target's opaque adapter path to its actual PnP device. Never
// infer ownership from a display name, driver family, substring or GDI index.
inline bool IsOwnedAdapter(LUID adapter) {
  DISPLAYCONFIG_ADAPTER_NAME name{};
  DeviceInfo(name, DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME, adapter, 0);
  if (::DisplayConfigGetDeviceInfo(&name.header) != ERROR_SUCCESS || !name.adapterDevicePath[0]) return false;
  const auto set = ::SetupDiCreateDeviceInfoList(nullptr, nullptr);
  if (set == INVALID_HANDLE_VALUE) return false;
  SP_DEVICE_INTERFACE_DATA link{sizeof(link)};
  SP_DEVINFO_DATA device{sizeof(device)};
  wchar_t instance[MAX_DEVICE_ID_LEN]{};
  DWORD required = 0;
  // A size-only query fills SP_DEVINFO_DATA and reports insufficient buffer.
  const bool found = ::SetupDiOpenDeviceInterfaceW(set, name.adapterDevicePath, 0, &link) &&
                     !::SetupDiGetDeviceInterfaceDetailW(set, &link, nullptr, 0, &required, &device) &&
                     ::GetLastError() == ERROR_INSUFFICIENT_BUFFER &&
                     ::CM_Get_Device_IDW(device.DevInst, instance, MAX_DEVICE_ID_LEN, 0) == CR_SUCCESS;
  ::SetupDiDestroyDeviceInfoList(set);
  return found && IsDisplayInstance(instance);
}

// Cache only for the current topology snapshot. A driver restart can assign
// another adapter LUID, and Windows can reuse a GDI display name.
class DisplayOwnership {
 public:
  bool recorded() const { return recorded_; }

  bool OwnsSource(const DISPLAYCONFIG_PATH_INFO& path, const Configuration& active) {
    return OwnsDisplaySource(path, active.paths, [&](const auto& other) { return Owns(other); });
  }

  bool Owns(const DISPLAYCONFIG_PATH_INFO& path) {
    if (!recorded_) return false;
    const auto id = path.targetInfo.adapterId;
    for (const auto& [key, owned] : adapters_) {
      if (key.HighPart == id.HighPart && key.LowPart == id.LowPart) return owned;
    }
    return adapters_.emplace_back(id, IsOwnedAdapter(id)).second;
  }

 private:
  bool recorded_ = Recorded();
  std::vector<std::pair<LUID, bool>> adapters_;
};

inline std::vector<std::wstring> ManagedDevices() {
  std::vector<std::wstring> managed;
  DisplayOwnership ownership;
  if (!ownership.recorded()) return managed;
  const auto active = Query(QDC_ONLY_ACTIVE_PATHS);
  for (const auto& path : active.paths) {
    if (!ownership.OwnsSource(path, active)) continue;
    const auto device = SourceName(path.sourceInfo);
    if (!device.empty()) managed.push_back(device);
  }
  return managed;
}

// Name heuristics are only for distinguishing virtual from physical outputs.
inline bool IsVirtualAdapter(const DISPLAY_DEVICEW& adapter) {
  std::wstring id = adapter.DeviceID;
  for (auto& c : id) c = static_cast<wchar_t>(std::towupper(c));
  return id.find(L"MTTVDD") != std::wstring::npos || wcscmp(adapter.DeviceString, L"Virtual Display Driver") == 0;
}

inline bool IsAnyVirtualAdapter(const DISPLAY_DEVICEW& adapter) {
  std::wstring name = adapter.DeviceString;
  std::transform(name.begin(), name.end(), name.begin(), [](wchar_t c) { return std::towupper(c); });
  return IsVirtualAdapter(adapter) || name.find(L"VIRTUAL DISPLAY") != std::wstring::npos;
}

// A monitor is really there: an output stays attached to the desktop with
// no monitor behind it once the cable is pulled (Windows keeps the layout).
inline bool HasMonitor(const DISPLAY_DEVICEW& adapter) {
  DISPLAY_DEVICEW monitor{sizeof(monitor)};
  for (DWORD i = 0; ::EnumDisplayDevicesW(adapter.DeviceName, i, &monitor, 0); ++i, monitor = DISPLAY_DEVICEW{sizeof(monitor)}) {
    if (monitor.StateFlags & DISPLAY_DEVICE_ACTIVE) return true;
  }
  return false;
}

inline bool IsVirtualDevice(const std::wstring& device, bool managed_only = true) {
  if (managed_only) {
    const auto devices = ManagedDevices();
    return std::find(devices.begin(), devices.end(), device) != devices.end();
  }
  DISPLAY_DEVICEW adapter{sizeof(adapter)};
  for (DWORD i = 0; ::EnumDisplayDevicesW(nullptr, i, &adapter, 0); ++i, adapter = DISPLAY_DEVICEW{sizeof(adapter)}) {
    if (device == adapter.DeviceName) return IsAnyVirtualAdapter(adapter);
  }
  return false;
}

struct Screen {
  std::string id;
  std::wstring device;
  HMONITOR monitor;
  RECT rect;
  bool primary;
  bool virtual_screen;
  bool managed;
};

inline std::vector<Screen> Screens(bool identify_managed = true) {
  std::vector<Screen> screens;
  ::EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR monitor, HDC, LPRECT, LPARAM out) -> BOOL {
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!::GetMonitorInfoW(monitor, &info)) return TRUE;
    const std::wstring name(info.szDevice);
    const auto digit = name.find_last_not_of(L"0123456789");
    if (digit == std::wstring::npos || digit + 1 == name.size()) return TRUE;
    const auto number = name.substr(digit + 1);
    auto& list = *reinterpret_cast<std::vector<Screen>*>(out);
    list.push_back({"win-" + std::string(number.begin(), number.end()), name, monitor, info.rcMonitor,
                    (info.dwFlags & MONITORINFOF_PRIMARY) != 0, IsVirtualDevice(name, false), false});
    return TRUE;
  }, reinterpret_cast<LPARAM>(&screens));
  if (identify_managed && !screens.empty()) {
    const auto managed = ManagedDevices();
    for (auto& screen : screens) {
      screen.managed = std::find(managed.begin(), managed.end(), screen.device) != managed.end();
      if (screen.managed) screen.virtual_screen = true;
    }
  }
  std::stable_sort(screens.begin(), screens.end(), [](const Screen& a, const Screen& b) {
    if (a.virtual_screen != b.virtual_screen) return !a.virtual_screen;
    if (a.primary != b.primary) return a.primary;
    return a.device.size() == b.device.size() ? a.device < b.device : a.device.size() < b.device.size();
  });
  return screens;
}

inline std::optional<Screen> FindScreen(const std::wstring& device) {
  for (const auto& screen : Screens()) {
    if (device.empty() ? screen.primary : screen.device == device) return screen;
  }
  return std::nullopt;
}

inline std::optional<Screen> FindManagedScreen(const std::wstring& device) {
  if (device.empty()) return std::nullopt;
  const auto screen = FindScreen(device);
  return screen && screen->managed ? screen : std::nullopt;
}

inline bool Bounds(const std::wstring& device, RECT* rect, HMONITOR* monitor = nullptr) {
  if (device.empty()) {
    *rect = {0, 0, ::GetSystemMetrics(SM_CXSCREEN), ::GetSystemMetrics(SM_CYSCREEN)};
    if (monitor) *monitor = ::MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
    return rect->right > 0 && rect->bottom > 0;
  }
  struct Search { const std::wstring& device; RECT* rect; HMONITOR* monitor; bool found; };
  Search target{device, rect, monitor, false};
  ::EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR m, HDC, LPRECT, LPARAM data) -> BOOL {
    auto& target = *reinterpret_cast<Search*>(data);
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!::GetMonitorInfoW(m, &info) || target.device != info.szDevice) return TRUE;
    *target.rect = info.rcMonitor;
    if (target.monitor) *target.monitor = m;
    target.found = true;
    return FALSE;
  }, reinterpret_cast<LPARAM>(&target));
  return target.found;
}

// The virtual screen's device name (\\.\DISPLAYn) while it is on the
// desktop, else empty.
inline std::wstring Device() {
  const auto devices = ManagedDevices();
  return devices.empty() ? std::wstring{} : devices.front();
}

inline std::optional<Screen> PreferredPhysicalScreen() {
  // Screens are already sorted with the physical primary first.
  DISPLAY_DEVICEW adapter{sizeof(adapter)};
  std::vector<std::wstring> connected;
  for (DWORD i = 0; ::EnumDisplayDevicesW(nullptr, i, &adapter, 0); ++i, adapter = DISPLAY_DEVICEW{sizeof(adapter)}) {
    if ((adapter.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) && !IsAnyVirtualAdapter(adapter) && HasMonitor(adapter))
      connected.emplace_back(adapter.DeviceName);
  }
  for (const auto& screen : Screens()) {
    if (!screen.virtual_screen && std::find(connected.begin(), connected.end(), screen.device) != connected.end())
      return screen;
  }
  return std::nullopt;
}

inline bool AnyPhysicalScreen() { return PreferredPhysicalScreen().has_value(); }

// Operations on the service-owned driver's extended desktop outputs.
// Caller holds the host topology mutex, including during startup recovery.
bool SaveDesktop();
bool RecoverDesktop(const std::function<bool()>& close_managed);
int Capacity();
std::optional<Screen> OpenScreen(int width, int height, bool provision_headless = false,
                                 std::string* error = nullptr);
bool CloseScreen(const std::wstring& device);
std::optional<Screen> OpenSecondScreen(int width, int height, bool* provisioned);
bool PlaceSecondScreenOnRight(const std::wstring& device);
bool CloseSecondScreen(const std::wstring& device, bool provisioned);
bool SetPrimary(const std::wstring& device);
bool SetSize(const std::wstring& device, int width, int height, int refresh_millihz = 0);
// Applies preloaded modes via ChangeDisplaySettingsExW with zero reload. For
// uncommon custom sizes not in vdd_settings.xml, reloads MttVDD via the service
// only when a physical monitor is present (never disables a sole headless
// display, which causes a 15 s PnP veto and loses DXGI).
std::optional<Screen> AddScreenWithMode(int width, int height, int scale, bool provision_headless,
                                        std::wstring* next_device = nullptr,
                                        const std::function<void()>& before_reload = {},
                                        std::string* error = nullptr);
bool ConfigureScreen(const Screen& screen, int width, int height, int refresh_millihz, int scale,
                     std::wstring* next_device, const std::function<void()>& before_reload = {});

struct ScaleOptions {
  int current = 0;
  int recommended = 0;
  std::vector<int> choices;
};
ScaleOptions Scales(const std::wstring& device);
bool SetScale(const std::wstring& device, int scale);
bool SetScaleBestEffort(const std::wstring& device, int scale);

}  // namespace virtual_display
}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_DISPLAY_H_
