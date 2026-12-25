// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_display.h"

#include <array>
#include <utility>

#include "remote_channel_internal.h"
#include "remote_display_query.h"
#include "remote_media.h"
#include "../environment_log.h"

namespace openremote_native::virtual_display {
namespace {

struct Configuration {
  std::vector<DISPLAYCONFIG_PATH_INFO> paths;
  std::vector<DISPLAYCONFIG_MODE_INFO> modes;
};

Configuration Query(UINT32 flags, bool* succeeded = nullptr) {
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

std::wstring SourceName(const DISPLAYCONFIG_PATH_SOURCE_INFO& source) {
  DISPLAYCONFIG_SOURCE_DEVICE_NAME info{};
  DeviceInfo(info, DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, source.adapterId, source.id);
  return ::DisplayConfigGetDeviceInfo(&info.header) == ERROR_SUCCESS ? info.viewGdiDeviceName : L"";
}

bool SameAdapter(LUID a, LUID b) { return a.HighPart == b.HighPart && a.LowPart == b.LowPart; }

bool SameTarget(const DISPLAYCONFIG_PATH_TARGET_INFO& a, const DISPLAYCONFIG_PATH_TARGET_INFO& b) {
  return a.id == b.id && SameAdapter(a.adapterId, b.adapterId);
}

bool IsOwned(const DISPLAYCONFIG_PATH_INFO& path, bool require_openremote_instance = false) {
  DISPLAYCONFIG_ADAPTER_NAME adapter{};
  DeviceInfo(adapter, DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME, path.targetInfo.adapterId, 0);
  if (::DisplayConfigGetDeviceInfo(&adapter.header) == ERROR_SUCCESS) {
    std::wstring instance = adapter.adapterDevicePath;
    std::transform(instance.begin(), instance.end(), instance.begin(),
                   [](wchar_t c) { return static_cast<wchar_t>(std::towupper(c)); });
    if (instance.find(L"OPENREMOTEVIRTUALDISPLAY") != std::wstring::npos) return true;
  }
  return !require_openremote_instance && IsVirtualDevice(SourceName(path.sourceInfo));
}

// The signed driver provisions connectors together. Windows desktop paths
// join and leave independently; keep the driver's unused outputs detached.
std::vector<DISPLAYCONFIG_PATH_INFO> Available(bool require_openremote_instance = false) {
  std::vector<DISPLAYCONFIG_PATH_INFO> result;
  for (const auto& path : Query(QDC_ALL_PATHS).paths) {
    if (path.targetInfo.targetAvailable && IsOwned(path, require_openremote_instance)) result.push_back(path);
  }
  return result;
}

DisplayTargets Targets(const std::vector<DISPLAYCONFIG_PATH_INFO>& paths) {
  DisplayTargets targets;
  for (const auto& path : paths) {
    const auto& t = path.targetInfo;
    targets.emplace(t.adapterId.HighPart, t.adapterId.LowPart, t.id);
  }
  return targets;
}

bool Apply(Configuration& config) {
  if (config.paths.empty()) return false;
  return ::SetDisplayConfig(static_cast<UINT32>(config.paths.size()), config.paths.data(),
                            static_cast<UINT32>(config.modes.size()), config.modes.data(),
                            SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES) == ERROR_SUCCESS;
}

std::optional<Screen> Attach(const std::vector<DISPLAYCONFIG_PATH_INFO>& possible, int width, int height,
                             bool only_if_idle = false) {
  bool queried = false;
  auto active = Query(QDC_ONLY_ACTIVE_PATHS, &queried);
  if (!queried) return std::nullopt;
  // A late PnP activation can race the poll. Never add another screen to it.
  if (only_if_idle && std::any_of(active.paths.begin(), active.paths.end(),
                                 [](const auto& path) { return IsOwned(path); })) return std::nullopt;
  for (auto path : possible) {
    const auto used = [&path](const DISPLAYCONFIG_PATH_INFO& other) {
      return SameTarget(path.targetInfo, other.targetInfo) ||
             (path.sourceInfo.id == other.sourceInfo.id && SameAdapter(path.sourceInfo.adapterId, other.sourceInfo.adapterId));
    };
    if (std::any_of(active.paths.begin(), active.paths.end(), used)) continue;
    const std::wstring device = SourceName(path.sourceInfo);
    if (device.empty()) continue;
    // Preserve the existing arrangement and place the new display to its right.
    POINTL origin{};
    for (const auto& screen : Screens()) {
      if (screen.rect.right > origin.x) origin = {screen.rect.right, screen.rect.top};
    }
    DISPLAYCONFIG_MODE_INFO source{};
    source.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
    source.id = path.sourceInfo.id;
    source.adapterId = path.sourceInfo.adapterId;
    source.sourceMode.width = static_cast<UINT32>(width);
    source.sourceMode.height = static_cast<UINT32>(height);
    source.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
    source.sourceMode.position = origin;
    path.flags |= DISPLAYCONFIG_PATH_ACTIVE;
    path.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
    auto next = active;
    path.sourceInfo.modeInfoIdx = static_cast<UINT32>(next.modes.size());
    next.modes.push_back(source);
    next.paths.push_back(path);
    if (!Apply(next)) {
      if (only_if_idle) return std::nullopt;
      continue;
    }
    for (int attempt = 0; attempt < 20; ++attempt) {
      if (auto screen = FindScreen(device)) return screen;
      ::Sleep(75);
    }
    Apply(active);
    if (only_if_idle) return std::nullopt;
  }
  return std::nullopt;
}

constexpr int kScales[] = {100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500};

struct DpiScaleGet {
  DISPLAYCONFIG_DEVICE_INFO_HEADER header;
  int minimum;
  int current;
  int maximum;
};

struct DpiScaleSet {
  DISPLAYCONFIG_DEVICE_INFO_HEADER header;
  int scale;
};

std::optional<DpiScaleGet> QueryScale(const std::wstring& device) {
  for (const auto& path : Query(QDC_ONLY_ACTIVE_PATHS).paths) {
    if (SourceName(path.sourceInfo) != device) continue;
    DpiScaleGet info{};
    DeviceInfo(info, static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3), path.sourceInfo.adapterId, path.sourceInfo.id);
    if (::DisplayConfigGetDeviceInfo(&info.header) != ERROR_SUCCESS) return std::nullopt;
    const int limit = static_cast<int>(std::size(kScales)) - 1;
    if (info.minimum < -limit || info.minimum > 0 || info.maximum < 0 || info.maximum > limit + info.minimum)
      return std::nullopt;
    // Windows persists current as a relative offset from the recommended scale
    // and can leave it outside [minimum, maximum] after resolution changes while
    // clamping the applied DPI to [minimum, maximum].
    if (info.current < info.minimum) {
      info.current = info.minimum;
    } else if (info.current > info.maximum) {
      info.current = info.maximum;
    }
    return info;
  }
  return std::nullopt;
}

std::optional<UINT> EffectiveDpi(const std::wstring& device) {
  // GetDpiForWindow reports effective monitor DPI for a per-monitor-aware
  // window, including on rotated and virtual outputs. The probe stays hidden.
  const auto previous = ::SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  if (!previous) return std::nullopt;
  RECT rect{};
  HMONITOR monitor{};
  UINT dpi = 0;
  if (Bounds(device, &rect, &monitor) && monitor) {
    const int x = rect.left + (rect.right - rect.left) / 2;
    const int y = rect.top + (rect.bottom - rect.top) / 2;
    const auto probe = ::CreateWindowExW(WS_EX_TOOLWINDOW, L"STATIC", L"", WS_POPUP,
                                         x, y, 1, 1, nullptr, nullptr, ::GetModuleHandleW(nullptr), nullptr);
    if (probe) {
      if (::MonitorFromWindow(probe, MONITOR_DEFAULTTONULL) == monitor) dpi = ::GetDpiForWindow(probe);
      ::DestroyWindow(probe);
    }
  }
  ::SetThreadDpiAwarenessContext(previous);
  return dpi != 0 ? std::make_optional(dpi) : std::nullopt;
}

}  // namespace

int Capacity() {
  if (!Installed()) return 0;
  const auto paths = Available();
  if (paths.empty()) return 4;  // The device is disabled until the first request.
  return (std::min)(4, static_cast<int>(Targets(paths).size()));
}

bool CloseScreen(const std::wstring& device) {
  auto config = Query(QDC_ONLY_ACTIVE_PATHS);
  const auto found = std::find_if(config.paths.begin(), config.paths.end(), [&](const auto& path) {
    return IsOwned(path) && SourceName(path.sourceInfo) == device;
  });
  if (found == config.paths.end() || config.paths.size() < 2) return false;
  const auto source = found->sourceInfo.modeInfoIdx;
  const bool primary = source < config.modes.size() &&
                       config.modes[source].sourceMode.position.x == 0 &&
                       config.modes[source].sourceMode.position.y == 0;
  config.paths.erase(found);
  if (primary) {
    const auto replacement = config.paths.front().sourceInfo.modeInfoIdx;
    if (replacement >= config.modes.size()) return false;
    const POINTL origin = config.modes[replacement].sourceMode.position;
    for (auto& mode : config.modes) {
      if (mode.infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) continue;
      mode.sourceMode.position.x -= origin.x;
      mode.sourceMode.position.y -= origin.y;
    }
  }
  if (!Apply(config)) return false;
  or_log::Observe(or_log::Change::Removed);
  return true;
}

bool SetPrimary(const std::wstring& device) {
  const auto screen = FindScreen(device);
  if (!screen) return false;
  if (screen->primary) return true;
  auto config = Query(QDC_ONLY_ACTIVE_PATHS);
  for (const auto& path : config.paths) {
    if (SourceName(path.sourceInfo) != device) continue;
    const auto source = path.sourceInfo.modeInfoIdx;
    if (source >= config.modes.size() || config.modes[source].infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
      return false;
    // The source at (0, 0) is primary. Move the entire desktop together.
    const POINTL origin = config.modes[source].sourceMode.position;
    for (auto& mode : config.modes) {
      if (mode.infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) continue;
      mode.sourceMode.position.x -= origin.x;
      mode.sourceMode.position.y -= origin.y;
    }
    if (!Apply(config)) return false;
    const auto updated = FindScreen(device);
    return updated && updated->primary;
  }
  return false;
}

std::optional<Screen> OpenScreen(int width, int height, bool provision_headless) {
  if (!Installed() || !ValidSize(width, height)) return std::nullopt;
  auto available = Available();
  const bool provision = available.empty();
  if (provision) {
    const auto started = ::GetTickCount64();
    if (!Request(true, width, height, nullptr, 4)) return std::nullopt;
    const auto enabled = ::GetTickCount64();
    IdleDisplayOutputs idle_outputs;
    int last_owned_active = -1;
    int stable_checks = 0;
    for (int attempt = 0; attempt < 40; ++attempt) {
      available = Available();
      const auto targets = Targets(available);
      int owned_active = 0;
      bool active_known = false;
      for (const auto& path : Query(QDC_ONLY_ACTIVE_PATHS, &active_known).paths) {
        if (IsOwned(path, true)) ++owned_active;
      }
      if (owned_active == last_owned_active) {
        ++stable_checks;
      } else {
        last_owned_active = owned_active;
        stable_checks = 0;
      }
      // Wait for all provisioned connectors to settle in active paths so late
      // PnP arrivals do not re-expand the desktop after we prune to one screen.
      if (provision_headless && idle_outputs.ShouldAttach(targets, active_known && owned_active == 0) &&
          std::all_of(available.begin(), available.end(), [](const auto& path) { return IsOwned(path, true); })) {
        const auto attaching = ::GetTickCount64();
        const auto attached = Attach(available, width, height, true);
        channel_internal::RemoteLog(("virtual display idle attach wait_ms=" + std::to_string(attaching - enabled) +
            " apply_ms=" + std::to_string(::GetTickCount64() - attaching) +
            " ready=" + std::to_string(attached.has_value())).c_str());
        // Run the normal stabilization and pruning checks even on success.
      }
      if (targets.size() >= 4) {
        if (owned_active >= 4) break;
        if (attempt >= 6 && stable_checks >= 2 && (!provision_headless || owned_active >= 1)) break;
      } else if (!available.empty() && attempt >= 6 && stable_checks >= 2) {
        break;
      }
      ::Sleep(150);
    }
    channel_internal::RemoteLog(("virtual display enable_ms=" + std::to_string(enabled - started) +
        " topology_ms=" + std::to_string(::GetTickCount64() - enabled) +
        " active=" + std::to_string(last_owned_active)).c_str());
    // Four connectors are provisioned together. Keep the primary path in
    // one topology transaction instead of three separate DWM reconfigurations.
    // Only use this fast path for an exclusively OpenRemote headless desktop.
    if (provision_headless) {
      auto active = Query(QDC_ONLY_ACTIVE_PATHS);
      if (active.paths.size() >= 2 && std::all_of(active.paths.begin(), active.paths.end(),
          [](const auto& path) { return IsOwned(path, true); })) {
        auto primary = std::find_if(active.paths.begin(), active.paths.end(), [&](const auto& path) {
          const auto index = path.sourceInfo.modeInfoIdx;
          return index < active.modes.size() && active.modes[index].sourceMode.position.x == 0 &&
                 active.modes[index].sourceMode.position.y == 0;
        });
        if (primary == active.paths.end()) primary = active.paths.begin();
        const auto keep = *primary;
        const auto name = SourceName(keep.sourceInfo);
        active.paths = {keep};
        if (!name.empty() && Apply(active)) {
          if (auto screen = FindScreen(name)) return screen;
        }
      }
    }
    auto screens = Screens();
    std::optional<Screen> first;
    for (const auto& screen : screens) {
      if (!screen.managed) continue;
      if (!first) {
        first = screen;
      } else if (!CloseScreen(screen.device)) {
        // Clean up an incomplete provisioning when a real screen is usable.
        if (!provision_headless) Request(false, 0, 0, nullptr);
        return std::nullopt;
      }
    }
    if (first) return FindScreen(first->device);
  }
  auto screen = Attach(available, width, height);
  if (!screen && provision && !provision_headless) Request(false, 0, 0, nullptr);
  return screen;
}

std::optional<Screen> OpenSecondScreen(int width, int height, bool* provisioned) {
  if (!Installed() || !AnyPhysicalScreen()) return std::nullopt;
  auto paths = Available(true);
  if (!paths.empty()) return Attach(paths, width, height);
  // Start just one connector when the OpenRemote driver is inactive.
  if (!Device().empty() || !Request(true, width, height, nullptr, 1)) return std::nullopt;
  *provisioned = true;
  for (int attempt = 0; attempt < 40; ++attempt) {
    for (const auto& active : Query(QDC_ONLY_ACTIVE_PATHS).paths) {
      if (IsOwned(active, true)) {
        if (auto screen = FindScreen(SourceName(active.sourceInfo)); screen && screen->managed) return screen;
      }
    }
    paths = Available(true);
    if (!paths.empty() && attempt >= 6) return Attach(paths, width, height);
    ::Sleep(150);
  }
  return std::nullopt;
}

bool PlaceSecondScreenOnRight(const std::wstring& device) {
  const auto screen = FindScreen(device);
  if (!screen || !screen->managed || screen->primary) return false;
  auto screens = Screens();
  screens.erase(std::remove_if(screens.begin(), screens.end(), [&](const auto& other) {
    return other.device == device;
  }), screens.end());
  const auto edge = std::max_element(screens.begin(), screens.end(), [](const auto& a, const auto& b) {
    return a.rect.right < b.rect.right;
  });
  if (edge == screens.end()) return false;
  const POINTL position{edge->rect.right, edge->rect.top};

  auto config = Query(QDC_ONLY_ACTIVE_PATHS);
  for (const auto& path : config.paths) {
    if (!IsOwned(path, true) || SourceName(path.sourceInfo) != device) continue;
    const auto index = path.sourceInfo.modeInfoIdx;
    if (index >= config.modes.size() || config.modes[index].infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
      return false;
    config.modes[index].sourceMode.position = position;
    if (!Apply(config)) return false;
    const auto moved = FindScreen(device);
    return moved && moved->rect.left == position.x && moved->rect.top == position.y;
  }
  return false;
}

bool CloseSecondScreen(const std::wstring& device, bool provisioned) {
  if (!device.empty() && FindScreen(device)) CloseScreen(device);
  bool disabled = !provisioned;
  if (provisioned) {
    const auto active = Query(QDC_ONLY_ACTIVE_PATHS);
    const bool other_owned = std::any_of(active.paths.begin(), active.paths.end(), [&](const auto& path) {
      return IsOwned(path, true) && SourceName(path.sourceInfo) != device;
    });
    disabled = other_owned || Request(false, 0, 0, nullptr);
  }
  if (!disabled) return false;
  for (int attempt = 0; attempt < 20; ++attempt) {
    if (device.empty() || !FindScreen(device)) return true;
    ::Sleep(50);
  }
  return false;
}

ScaleOptions Scales(const std::wstring& device) {
  ScaleOptions result;
  if (const auto dpi = QueryScale(device)) {
    result.current = kScales[dpi->current - dpi->minimum];
    result.recommended = kScales[-dpi->minimum];
    const auto actual = EffectiveDpi(device);
    const auto expected = static_cast<UINT>(result.current * 96 / 100);
    if (actual && *actual != expected) {
      // DWM can still report the previous DPI just after a scale or topology
      // change. Suppress choices only when both independent readings are stable.
      ::Sleep(75);
      const auto latest = QueryScale(device);
      if (latest && SameAdapter(latest->header.adapterId, dpi->header.adapterId) &&
          latest->header.id == dpi->header.id && latest->current == dpi->current &&
          latest->minimum == dpi->minimum && EffectiveDpi(device) == actual) {
        return result;
      }
    }
    for (int i = 0; i <= dpi->maximum - dpi->minimum; ++i) result.choices.push_back(kScales[i]);
  }
  return result;
}

bool SetScale(const std::wstring& device, int scale) {
  const auto dpi = QueryScale(device);
  if (!dpi) return false;
  for (int i = 0; i <= dpi->maximum - dpi->minimum; ++i) {
    if (kScales[i] != scale) continue;
    DpiScaleSet value{};
    DeviceInfo(value, static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4), dpi->header.adapterId, dpi->header.id);
    value.scale = i + dpi->minimum;
    return ::DisplayConfigSetDeviceInfo(&value.header) == ERROR_SUCCESS;
  }
  return false;
}

bool SetScaleBestEffort(const std::wstring& device, int desired_scale) {
  if (desired_scale <= 0) return true;
  ScaleOptions options;
  for (int attempt = 0; attempt < 5; ++attempt) {
    options = Scales(device);
    if (!options.choices.empty()) break;
    ::Sleep(75);
  }
  if (options.choices.empty()) return false;
  if (options.current == desired_scale) return true;
  if (std::find(options.choices.begin(), options.choices.end(), desired_scale) != options.choices.end()) {
    return SetScale(device, desired_scale);
  }
  // Pick the highest offered scale <= desired_scale, falling back to the smallest offered scale.
  int best = options.choices.front();
  for (const int c : options.choices) {
    if (c <= desired_scale) best = c;
  }
  return options.current == best || SetScale(device, best);
}

bool SetSize(const std::wstring& device, int width, int height, int refresh_millihz) {
  const std::string mode = std::to_string(width) + "x" + std::to_string(height) + "@1";
  const int current_refresh = display_modes::CurrentRefreshMilliHz(device);
  if (display_modes::Current(device) == mode && (refresh_millihz == 0 || current_refresh == refresh_millihz)) {
    return true;
  }
  if (refresh_millihz != 0) return display_modes::Apply(mode, device, refresh_millihz);
  // A size-only request keeps the current rate when that size offers it.
  if (current_refresh != 0 && display_modes::Apply(mode, device, current_refresh)) return true;
  if (current_refresh != 60000 && display_modes::Apply(mode, device, 60000)) return true;
  return display_modes::Apply(mode, device);
}


namespace {

struct ManagedSpec {
  int width = 1920;
  int height = 1080;
  int refresh_millihz = 60000;
  int scale = 0;
  bool primary = false;
};

std::vector<Screen> ManagedScreens() {
  auto screens = Screens();
  screens.erase(std::remove_if(screens.begin(), screens.end(), [](const Screen& screen) {
    return !screen.managed;
  }), screens.end());
  return screens;
}

bool ReloadableRate(int refresh) {
  constexpr std::array rates{60000, 90000, 120000, 144000, 165000, 240000};
  return std::find(rates.begin(), rates.end(), refresh) != rates.end();
}

ManagedSpec SnapshotSpec(const Screen& screen) {
  ManagedSpec spec;
  spec.width = static_cast<int>(screen.rect.right - screen.rect.left);
  spec.height = static_cast<int>(screen.rect.bottom - screen.rect.top);
  const int current_rate = display_modes::CurrentRefreshMilliHz(screen.device);
  spec.refresh_millihz = ReloadableRate(current_rate) ? current_rate : 60000;
  spec.scale = Scales(screen.device).current;
  spec.primary = screen.primary;
  return spec;
}

// Disables MttVDD, writes all required resolutions to vdd_settings.xml via the
// SYSTEM service, re-enables the driver without reinstalling it, and re-attaches
// every spec in [specs]. Returns the reopened target screen at [target_index].
std::optional<Screen> ReloadManagedScreens(const std::vector<ManagedSpec>& specs, size_t target_index,
                                           bool provision_headless,
                                           const std::function<void()>& before_reload = {}) {
  // Never disable the sole headless MttVDD display during an active session:
  // Windows PnP vetoes removal of the last active display for ~15 s and breaks DXGI.
  if (provision_headless || !AnyPhysicalScreen()) return std::nullopt;
  if (!Installed() || specs.empty() || target_index >= specs.size() || specs.size() > 4) return std::nullopt;
  const auto& target = specs[target_index];
  if (!ValidSize(target.width, target.height)) return std::nullopt;
  std::vector<std::pair<int, int>> extra_modes;
  for (size_t i = 0; i < specs.size(); ++i) {
    if (i == target_index) continue;
    if (ValidSize(specs[i].width, specs[i].height)) {
      extra_modes.emplace_back(specs[i].width, specs[i].height);
    }
  }
  if (before_reload) before_reload();
  bool disabled = false;
  for (int pass = 0; pass < 2 && !disabled; ++pass) {
    if (!Request(false, 0, 0, nullptr)) return std::nullopt;
    for (int attempt = 0; attempt < 25; ++attempt) {
      if (Available(true).empty()) {
        disabled = true;
        break;
      }
      ::Sleep(75);
    }
  }
  if (!disabled || !Available(true).empty()) return std::nullopt;

  const int count = (specs.size() == 1 && provision_headless) ? 1 : 4;
  if (!Request(true, target.width, target.height, nullptr, count, extra_modes)) return std::nullopt;

  // Wait for the driver's outputs to appear and for DWM to finish auto-attaching
  // headless displays before mutating display paths.
  std::vector<DISPLAYCONFIG_PATH_INFO> available;
  for (int attempt = 0; attempt < 45; ++attempt) {
    available = Available(true);
    const auto active_now = ManagedScreens();
    const bool ready = count == 1
                           ? (!available.empty() && (!provision_headless || !active_now.empty()))
                           : (!available.empty() && Capacity() >= static_cast<int>(specs.size()) &&
                              (provision_headless
                                   ? (active_now.size() >= specs.size() || (attempt >= 10 && !active_now.empty()))
                                   : attempt >= 6));
    if (ready) break;
    ::Sleep(150);
  }
  ::Sleep(250);

  // Match active managed outputs to specs.size(): trim extras atomically when
  // possible, or attach additional connectors up to specs.size().
  std::vector<Screen> active = ManagedScreens();
  if (provision_headless && active.size() > specs.size()) {
    auto config = Query(QDC_ONLY_ACTIVE_PATHS);
    if (config.paths.size() == active.size() &&
        std::all_of(config.paths.begin(), config.paths.end(), [](const auto& path) { return IsOwned(path, true); })) {
      std::vector<DISPLAYCONFIG_PATH_INFO> kept;
      kept.reserve(specs.size());
      for (const auto& path : config.paths) {
        const auto index = path.sourceInfo.modeInfoIdx;
        if (index < config.modes.size() && config.modes[index].sourceMode.position.x == 0 &&
            config.modes[index].sourceMode.position.y == 0) {
          kept.push_back(path);
          break;
        }
      }
      for (const auto& path : config.paths) {
        if (kept.size() >= specs.size()) break;
        if (!kept.empty() && SameTarget(path.targetInfo, kept.front().targetInfo)) continue;
        kept.push_back(path);
      }
      if (kept.size() == specs.size()) {
        config.paths = std::move(kept);
        Apply(config);
        ::Sleep(200);
        active = ManagedScreens();
      }
    }
  }
  while (active.size() > specs.size()) {
    if (!CloseScreen(active.back().device)) break;
    ::Sleep(100);
    active = ManagedScreens();
  }
  if (active.empty()) {
    if (auto first = Attach(Available(true), specs[0].width, specs[0].height)) {
      active.push_back(*first);
    }
  }
  while (active.size() < specs.size()) {
    const auto& next_spec = specs[active.size()];
    auto attached = Attach(Available(true), next_spec.width, next_spec.height);
    if (!attached) break;
    active.push_back(*attached);
  }
  if (active.size() < specs.size()) return std::nullopt;

  // Put the target spec on the screen slot that matches its index, applying
  // exact resolution, refresh rate, primary flag, and DPI scale for each output.
  std::optional<Screen> target_screen;
  for (size_t i = 0; i < specs.size(); ++i) {
    const auto& spec = specs[i];
    const std::wstring dev = active[i].device;
    const int rate = ReloadableRate(spec.refresh_millihz) ? spec.refresh_millihz : 60000;
    if (!SetSize(dev, spec.width, spec.height, rate) && !SetSize(dev, spec.width, spec.height, 0)) {
      if (i == target_index) return std::nullopt;
    }
    if (spec.primary && !active[i].primary) SetPrimary(dev);
    if (spec.scale > 0) SetScaleBestEffort(dev, spec.scale);
    if (i == target_index) target_screen = FindScreen(dev);
  }
  return target_screen;
}

}  // namespace

std::optional<Screen> AddScreenWithMode(int width, int height, int scale, bool provision_headless,
                                        std::wstring* next_device,
                                        const std::function<void()>& before_reload) {
  if (!Installed() || !ValidSize(width, height)) return std::nullopt;
  // Snapshot existing managed screens first in case a physical-monitor host
  // needs to reload MttVDD to register an uncommon custom resolution.
  const auto existing = ManagedScreens();
  auto output = OpenScreen(width, height, provision_headless);
  if (output && SetSize(output->device, width, height)) {
    if (scale > 0) SetScaleBestEffort(output->device, scale);
    auto refreshed = FindScreen(output->device);
    if (refreshed && next_device) *next_device = refreshed->device;
    or_log::Observe(or_log::Change::Created, width, height);
    return refreshed ? refreshed : output;
  }
  if (output) CloseScreen(output->device);

  // Never reload MttVDD on a headless host (no physical display to keep DWM alive).
  if (provision_headless || !AnyPhysicalScreen()) return std::nullopt;

  // Driver was already active without this mode in vdd_settings.xml: reload
  // MttVDD via the service with all active screens' modes plus the new one.
  if (existing.size() >= 4) return std::nullopt;
  std::vector<ManagedSpec> specs;
  specs.reserve(existing.size() + 1);
  for (const auto& s : existing) specs.push_back(SnapshotSpec(s));
  ManagedSpec added;
  added.width = width;
  added.height = height;
  added.refresh_millihz = 60000;
  added.scale = scale;
  added.primary = false;
  specs.push_back(added);
  auto reloaded = ReloadManagedScreens(specs, specs.size() - 1, false, before_reload);
  if (reloaded) {
    if (next_device) *next_device = reloaded->device;
    or_log::Observe(or_log::Change::Created, width, height);
    return reloaded;
  }
  // Roll back existing managed screens if reloading for the new mode failed.
  if (!existing.empty()) {
    std::vector<ManagedSpec> previous_specs;
    previous_specs.reserve(existing.size());
    for (const auto& s : existing) previous_specs.push_back(SnapshotSpec(s));
    ReloadManagedScreens(previous_specs, 0, false);
  }
  return std::nullopt;
}

bool ConfigureScreen(const Screen& screen, int width, int height, int refresh_millihz, int scale,
                     std::wstring* next_device, const std::function<void()>& before_reload) {
  if (next_device) *next_device = screen.device;
  if (!ValidSize(width, height)) return false;
  // Zero-reload path: preloaded ratios/portrait modes switch via ChangeDisplaySettingsExW.
  if (SetSize(screen.device, width, height, refresh_millihz)) {
    or_log::Observe(or_log::Change::Mode, width, height, refresh_millihz);
    if (scale > 0) SetScaleBestEffort(screen.device, scale);
    return true;
  }
  if (!screen.managed) return false;
  if (refresh_millihz != 0 && !ReloadableRate(refresh_millihz)) return false;
  // Never disable the sole headless MttVDD display to reload an unadvertised mode.
  if (!AnyPhysicalScreen()) return false;

  const auto managed = ManagedScreens();
  std::vector<ManagedSpec> previous_specs;
  std::vector<ManagedSpec> next_specs;
  size_t target_index = managed.size();
  for (size_t i = 0; i < managed.size(); ++i) {
    ManagedSpec spec = SnapshotSpec(managed[i]);
    previous_specs.push_back(spec);
    if (managed[i].device == screen.device) {
      target_index = i;
      spec.width = width;
      spec.height = height;
      if (refresh_millihz != 0) spec.refresh_millihz = refresh_millihz;
      if (scale > 0) spec.scale = scale;
    }
    next_specs.push_back(spec);
  }
  if (target_index >= next_specs.size()) return false;

  if (auto updated = ReloadManagedScreens(next_specs, target_index, false, before_reload)) {
    or_log::Observe(or_log::Change::Mode, width, height, refresh_millihz);
    if (next_device) *next_device = updated->device;
    return true;
  }
  // Roll back to previous configuration if the requested mode could not apply.
  if (auto restored = ReloadManagedScreens(previous_specs, target_index, false)) {
    if (next_device) *next_device = restored->device;
  }
  return false;
}

}  // namespace openremote_native::virtual_display

namespace openremote_native::virtual_display {
namespace {

// One registry value commits the entire pre-session CCD configuration.
// Never use the registry's default mode as a substitute for the live mode.
constexpr wchar_t kDesktopKey[] = L"Software\\OpenRemote\\DisplayRecovery";
struct Desktop {
  UINT32 count;
  UINT32 mode_count;
  DISPLAYCONFIG_PATH_INFO paths[32];
  DISPLAYCONFIG_MODE_INFO modes[64];
  int dpi[32];
  DWORD managed[32];
  WCHAR monitor[32][128];
};

std::wstring JournalName() {
  wchar_t exe[32768]{};
  const DWORD length = ::GetModuleFileNameW(nullptr, exe, 32768);
  return length && length < 32768 ? L"v1-" + std::wstring(exe, length) : L"";
}

std::wstring MonitorPath(const DISPLAYCONFIG_PATH_TARGET_INFO& target) {
  DISPLAYCONFIG_TARGET_DEVICE_NAME info{};
  DeviceInfo(info, DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME, target.adapterId, target.id);
  return ::DisplayConfigGetDeviceInfo(&info.header) == ERROR_SUCCESS ? info.monitorDevicePath : L"";
}

bool MatchesDesktop(const Desktop& saved, const Configuration& live, bool set_scale) {
  if (live.paths.size() != saved.count) return false;
  bool ready = true;
  for (UINT32 i = 0; i < saved.count; ++i) {
    const auto& path = saved.paths[i];
    const auto found = std::find_if(live.paths.begin(), live.paths.end(), [&](const auto& p) {
      return SameTarget(path.targetInfo, p.targetInfo);
    });
    if (found == live.paths.end() || found->sourceInfo.modeInfoIdx >= live.modes.size()) return false;
    const auto& a = saved.modes[path.sourceInfo.modeInfoIdx].sourceMode;
    const auto& b = live.modes[found->sourceInfo.modeInfoIdx].sourceMode;
    const auto& rate = path.targetInfo.refreshRate;
    const auto& actual = found->targetInfo.refreshRate;
    if (a.width != b.width || a.height != b.height || a.position.x != b.position.x ||
        a.position.y != b.position.y || rate.Numerator != actual.Numerator ||
        rate.Denominator != actual.Denominator) return false;
    const auto device = SourceName(found->sourceInfo);
    if (saved.dpi[i] && Scales(device).current != saved.dpi[i]) {
      if (set_scale) SetScale(device, saved.dpi[i]);
      ready = false;
    }
  }
  return ready;
}

bool RestoreDesktop(Desktop& saved, const std::function<bool()>& close_managed) {
  if (saved.count > 32 || saved.mode_count > 64) return false;
  std::vector<std::pair<int, int>> sizes;
  for (UINT32 i = 0; i < saved.count; ++i) {
    const auto& path = saved.paths[i];
    if (path.sourceInfo.modeInfoIdx >= saved.mode_count || saved.monitor[i][127] ||
        (path.targetInfo.modeInfoIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID &&
         path.targetInfo.modeInfoIdx >= saved.mode_count)) return false;
    if (saved.managed[i]) {
      const auto& mode = saved.modes[path.sourceInfo.modeInfoIdx].sourceMode;
      sizes.emplace_back(static_cast<int>(mode.width), static_cast<int>(mode.height));
    }
  }
  if (sizes.empty()) {
    if (!Device().empty() && !close_managed()) return false;
  } else if (Available(true).empty()) {
    if (!Request(true, sizes.front().first, sizes.front().second, nullptr, 4, sizes)) return false;
    for (int n = 0; n < 20 && Available(true).empty(); ++n) ::Sleep(100);
  }
  // Re-enumeration can change the adapter LUID. Resolve the original
  // connector, never restore to an unrelated monitor with a reused GDI name.
  const auto available = Query(QDC_ALL_PATHS);
  for (UINT32 i = 0; i < saved.count; ++i) {
    auto& path = saved.paths[i];
    const auto match = std::find_if(available.paths.begin(), available.paths.end(), [&](const auto& candidate) {
      if (candidate.sourceInfo.id != path.sourceInfo.id || candidate.targetInfo.id != path.targetInfo.id) return false;
      if (saved.managed[i]) return IsOwned(candidate, true);
      if (!saved.monitor[i][0]) return SameTarget(candidate.targetInfo, path.targetInfo);
      return MonitorPath(candidate.targetInfo) == saved.monitor[i];
    });
    if (match == available.paths.end()) return false;
    path.sourceInfo.adapterId = match->sourceInfo.adapterId;
    path.targetInfo.adapterId = match->targetInfo.adapterId;
    saved.modes[path.sourceInfo.modeInfoIdx].adapterId = path.sourceInfo.adapterId;
    if (path.targetInfo.modeInfoIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID)
      saved.modes[path.targetInfo.modeInfoIdx].adapterId = path.targetInfo.adapterId;
  }
  bool queried = false;
  const auto live = Query(QDC_ONLY_ACTIVE_PATHS, &queried);
  if (!queried) return false;
  if (MatchesDesktop(saved, live, false)) return true;
  if (!saved.count) return false;
  for (const auto& path : live.paths) {
    if (!IsOwned(path) && std::none_of(saved.paths, saved.paths + saved.count, [&](const auto& old) {
          return SameTarget(path.targetInfo, old.targetInfo);
        })) return false;
  }
  if (::SetDisplayConfig(saved.count, saved.paths, saved.mode_count, saved.modes,
                         SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG) != ERROR_SUCCESS) return false;
  for (int n = 0; n < 12; ++n) {
    if (MatchesDesktop(saved, Query(QDC_ONLY_ACTIVE_PATHS), true)) return true;
    ::Sleep(100);
  }
  return false;
}

}  // namespace

bool SaveDesktop() {
  const auto name = JournalName();
  bool queried = false;
  const auto active = Query(QDC_ONLY_ACTIVE_PATHS, &queried);
  if (!queried || name.empty() || active.paths.size() > 32 || active.modes.size() > 64 ||
      (active.paths.empty() && !Screens().empty())) return false;
  Desktop saved{};
  saved.count = static_cast<UINT32>(active.paths.size());
  saved.mode_count = static_cast<UINT32>(active.modes.size());
  std::copy(active.paths.begin(), active.paths.end(), saved.paths);
  std::copy(active.modes.begin(), active.modes.end(), saved.modes);
  for (UINT32 i = 0; i < saved.count; ++i) {
    const auto& path = saved.paths[i];
    if (path.sourceInfo.modeInfoIdx >= saved.mode_count) return false;
    saved.dpi[i] = Scales(SourceName(path.sourceInfo)).current;
    saved.managed[i] = IsOwned(path, true) ? 1 : 0;
    if (!saved.managed[i] && IsOwned(path)) return false;
    const auto monitor = MonitorPath(path.targetInfo);
    if (monitor.size() >= 128) return false;
    std::copy(monitor.begin(), monitor.end(), saved.monitor[i]);
  }
  return ::RegSetKeyValueW(HKEY_CURRENT_USER, kDesktopKey, name.c_str(), REG_BINARY, &saved,
                           sizeof(saved)) == ERROR_SUCCESS;
}

bool RecoverDesktop(const std::function<bool()>& close_managed) {
  const auto name = JournalName();
  if (name.empty()) return false;
  Desktop saved{};
  DWORD size = sizeof(saved);
  const auto result = ::RegGetValueW(HKEY_CURRENT_USER, kDesktopKey, name.c_str(), RRF_RT_REG_BINARY,
                                     nullptr, &saved, &size);
  if (result == ERROR_FILE_NOT_FOUND) return true;
  if (result != ERROR_SUCCESS || size != sizeof(saved) || !RestoreDesktop(saved, close_managed)) return false;
  return ::RegDeleteKeyValueW(HKEY_CURRENT_USER, kDesktopKey, name.c_str()) == ERROR_SUCCESS;
}

}  // namespace openremote_native::virtual_display
