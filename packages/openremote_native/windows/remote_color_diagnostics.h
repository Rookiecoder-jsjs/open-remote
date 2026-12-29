// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <dxgi1_6.h>
#include <flutter/encodable_value.h>
#include <wrl/client.h>

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "remote_display.h"

namespace openremote_native {

struct ColorCapReport {
  bool supported = false;
  std::string reason;
  std::string detail;
};

struct DisplayHdrReport {
  std::string state = "unknown";  // enabled | disabled | unsupported | virtual_unsupported | headless | unknown
  std::string detail;
  bool any_attached = false;
  bool is_virtual = false;
  bool hdr_enabled = false;
};

struct ColorDiagnosticsReport {
  std::optional<ColorCapReport> h264;
  std::optional<ColorCapReport> h265;
  std::optional<ColorCapReport> av1;
  ColorCapReport hevc444;
  ColorCapReport hevc_hdr;
  std::string role;  // "host" | "viewer"
  std::string os = "windows";
  std::string os_version;
  std::string chip;
  std::string driver_version;
  std::string display_hdr_state = "unknown";
  std::string display_hdr_detail;
  bool software_decode = false;
  bool native_video = false;
};

namespace color_diag_internal {

inline std::string WideToUtf8(const wchar_t* text) {
  if (!text || !text[0]) return {};
  const int needed = ::WideCharToMultiByte(CP_UTF8, 0, text, -1, nullptr, 0, nullptr, nullptr);
  if (needed <= 1) return {};
  std::string out(static_cast<size_t>(needed - 1), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, text, -1, out.data(), needed, nullptr, nullptr);
  while (!out.empty() && (out.back() == ' ' || out.back() == '\t')) out.pop_back();
  return out;
}

}  // namespace color_diag_internal

struct HardwareGpuInfo {
  std::string name;
  std::string vendor;  // "nvidia" | "amd" | "intel" | "other"
  uint32_t vendor_id = 0;
  uint64_t dedicated_vram_bytes = 0;
  bool discrete = false;
  LUID luid{};
};

// Enumerates currently online hardware DXGI adapters (excluding software/WARP),
// sorted with recommended discrete GPUs (NVIDIA, then higher dedicated VRAM) first.
inline std::vector<HardwareGpuInfo> EnumerateHardwareGpus() {
  std::vector<HardwareGpuInfo> gpus;
  Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
  if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return gpus;
  for (UINT i = 0;; ++i) {
    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(i, &adapter))) break;
    DXGI_ADAPTER_DESC1 desc{};
    if (FAILED(adapter->GetDesc1(&desc))) continue;
    if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) continue;
    const std::string name = color_diag_internal::WideToUtf8(desc.Description);
    if (name.empty()) continue;
    const bool dup = std::any_of(gpus.begin(), gpus.end(), [&](const HardwareGpuInfo& g) {
      return g.luid.HighPart == desc.AdapterLuid.HighPart &&
             g.luid.LowPart == desc.AdapterLuid.LowPart;
    });
    if (dup) continue;
    HardwareGpuInfo info;
    info.name = name;
    info.vendor_id = desc.VendorId;
    info.vendor = desc.VendorId == 0x10de ? "nvidia"
                : desc.VendorId == 0x1002 ? "amd"
                : desc.VendorId == 0x8086 ? "intel"
                : "other";
    info.dedicated_vram_bytes = static_cast<uint64_t>(desc.DedicatedVideoMemory);
    constexpr uint64_t kOneGiB = 1024ULL * 1024ULL * 1024ULL;
    info.discrete = desc.VendorId == 0x10de ||
                    (desc.VendorId == 0x1002 && info.dedicated_vram_bytes >= kOneGiB) ||
                    info.dedicated_vram_bytes >= 2ULL * kOneGiB;
    info.luid = desc.AdapterLuid;
    gpus.push_back(std::move(info));
  }
  std::stable_sort(gpus.begin(), gpus.end(), [](const HardwareGpuInfo& a, const HardwareGpuInfo& b) {
    if (a.discrete != b.discrete) return a.discrete;
    const bool a_nv = a.vendor_id == 0x10de;
    const bool b_nv = b.vendor_id == 0x10de;
    if (a_nv != b_nv) return a_nv;
    if (a.dedicated_vram_bytes != b.dedicated_vram_bytes) return a.dedicated_vram_bytes > b.dedicated_vram_bytes;
    return a.name < b.name;
  });
  return gpus;
}

// Resolves the MttVDD friendlyname to request for a virtual display.
// Returns empty string to use OS "default" (always on single-GPU PCs or if the
// requested GPU is currently offline, e.g. laptop Eco/iGPU-only mode).
inline std::string ResolveVirtualDisplayGpu(const std::string& preference,
                                            const std::vector<HardwareGpuInfo>& gpus) {
  if (gpus.size() < 2) return {};
  auto trim = [](std::string s) {
    while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.erase(s.begin());
    while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.pop_back();
    return s;
  };
  auto lower = [](std::string s) {
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
  };
  const std::string pref = trim(preference);
  const std::string pref_lower = lower(pref);
  if (pref_lower == "default") return {};
  if (pref.empty() || pref_lower == "auto") return gpus.front().name;
  for (const auto& gpu : gpus) {
    if (lower(gpu.name) == pref_lower) return gpu.name;
  }
  return {};
}

// Finds the DXGI adapter that owns the target display output (matching the
// exact adapter StartDxgi() creates its capture D3D11Device on).
inline Microsoft::WRL::ComPtr<IDXGIAdapter1> FindDisplayAdapter(
    const std::wstring& device = {}, HMONITOR monitor = nullptr) {
  Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
  if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return {};
  if (device.empty() && !monitor) {
    RECT rect{};
    virtual_display::Bounds({}, &rect, &monitor);
  }
  Microsoft::WRL::ComPtr<IDXGIAdapter1> first_attached;
  Microsoft::WRL::ComPtr<IDXGIAdapter1> first_hardware;
  for (UINT i = 0;; ++i) {
    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(i, &adapter))) break;
    DXGI_ADAPTER_DESC1 adesc{};
    if (SUCCEEDED(adapter->GetDesc1(&adesc)) &&
        (adesc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0 && !first_hardware) {
      first_hardware = adapter;
    }
    for (UINT j = 0;; ++j) {
      Microsoft::WRL::ComPtr<IDXGIOutput> output;
      if (FAILED(adapter->EnumOutputs(j, &output))) break;
      DXGI_OUTPUT_DESC odesc{};
      if (FAILED(output->GetDesc(&odesc)) || !odesc.AttachedToDesktop) continue;
      if (!first_attached) first_attached = adapter;
      const bool match_monitor = monitor != nullptr && odesc.Monitor == monitor;
      const bool match_device = !device.empty() && device == odesc.DeviceName;
      if (match_monitor || match_device) return adapter;
    }
  }
  return first_attached ? first_attached : first_hardware;
}

// Queries DXGI_OUTPUT_DESC1 for the target display (or primary/any attached output).
// Also checks whether the output belongs to a virtual display driver (e.g. MttVDD)
// and whether Windows HDR (BT.2020 PQ) is currently active on it.
inline DisplayHdrReport QueryDisplayHdrStatus(const std::wstring& device = {}, HMONITOR monitor = nullptr,
                                              bool service_helper = false) {
  DisplayHdrReport report;
  Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
  if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
    report.state = service_helper ? "headless" : "unknown";
    report.detail = service_helper ? "DXGI unavailable in current session" : "CreateDXGIFactory1 failed";
    return report;
  }

  bool found_match = false;
  bool found_any = false;
  DisplayHdrReport fallback;

  for (UINT i = 0;; ++i) {
    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(i, &adapter))) break;
    for (UINT j = 0;; ++j) {
      Microsoft::WRL::ComPtr<IDXGIOutput> output;
      if (FAILED(adapter->EnumOutputs(j, &output))) break;
      Microsoft::WRL::ComPtr<IDXGIOutput6> output6;
      DXGI_OUTPUT_DESC1 desc{};
      if (FAILED(output.As(&output6)) || FAILED(output6->GetDesc1(&desc)) || !desc.AttachedToDesktop) {
        continue;
      }
      found_any = true;
      const std::wstring dev_name(desc.DeviceName);
      const bool is_virtual = virtual_display::IsVirtualDevice(dev_name, /*managed_only=*/false);
      const bool is_hdr = desc.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;

      DisplayHdrReport candidate;
      candidate.any_attached = true;
      candidate.is_virtual = is_virtual;
      candidate.hdr_enabled = is_hdr;
      candidate.detail = color_diag_internal::WideToUtf8(desc.DeviceName) + (is_virtual ? " (virtual)" : "");
      if (is_hdr) {
        candidate.state = "enabled";
      } else if (is_virtual) {
        candidate.state = "virtual_unsupported";
        candidate.detail = color_diag_internal::WideToUtf8(desc.DeviceName) + " (virtual display, HDR off)";
      } else if (desc.MaxLuminance > 100.0f) {
        candidate.state = "disabled";
        candidate.detail = color_diag_internal::WideToUtf8(desc.DeviceName) + " (Windows HDR off)";
      } else {
        candidate.state = "unsupported";
        candidate.detail = color_diag_internal::WideToUtf8(desc.DeviceName) + " (SDR output)";
      }

      const bool matches_monitor = monitor != nullptr && desc.Monitor == monitor;
      const bool matches_device = !device.empty() && dev_name == device;
      if (matches_monitor || matches_device) {
        report = candidate;
        found_match = true;
        break;
      }
      if (!fallback.any_attached || (candidate.hdr_enabled && !fallback.hdr_enabled)) {
        fallback = candidate;
      }
    }
    if (found_match) break;
  }

  if (found_match) return report;
  if (found_any) return fallback;
  report.state = service_helper ? "headless" : "unsupported";
  report.detail = service_helper ? "Headless / service mode (no attached display)" : "No attached display output";
  return report;
}

inline flutter::EncodableMap ColorCapToEncodable(const ColorCapReport& cap) {
  using flutter::EncodableValue;
  return {
      {EncodableValue("supported"), EncodableValue(cap.supported)},
      {EncodableValue("reason"), EncodableValue(cap.supported && cap.reason.empty() ? "ok" : cap.reason)},
      {EncodableValue("detail"), EncodableValue(cap.detail)},
  };
}

inline void FillHostCodecCapsFromEncoders(ColorDiagnosticsReport& diag,
                                          const std::vector<std::string>& encoders) {
  auto find_cap = [&](const std::string& prefix, const char* name) {
    bool has_hw = false;
    bool has_sw = false;
    std::string first_hw;
    for (const auto& entry : encoders) {
      if (entry == prefix) {
        has_hw = true;
        if (first_hw.empty()) first_hw = entry;
      } else if (entry.size() > prefix.size() && entry.compare(0, prefix.size(), prefix) == 0 &&
                 entry[prefix.size()] == ':') {
        const std::string backend = entry.substr(prefix.size() + 1);
        if (backend == "software") {
          has_sw = true;
        } else {
          has_hw = true;
          if (first_hw.empty()) first_hw = backend;
        }
      }
    }
    ColorCapReport cap;
    if (has_hw) {
      cap.supported = true;
      cap.reason = "ok";
      cap.detail = std::string(name) + " (" + first_hw + ")";
    } else if (has_sw) {
      cap.supported = true;
      cap.reason = "software_only";
      cap.detail = std::string(name) + " (CPU software)";
    } else {
      cap.supported = false;
      cap.reason = "hw_encode_unsupported";
      cap.detail = std::string(name) + " hardware encoder unavailable";
    }
    return cap;
  };
  diag.h264 = find_cap("h264", "H.264");
  diag.h265 = find_cap("h265", "H.265");
  diag.av1 = find_cap("av1", "AV1");
}

inline flutter::EncodableMap ColorDiagnosticsToEncodable(const ColorDiagnosticsReport& report) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  EncodableMap env{
      {EncodableValue("role"), EncodableValue(report.role)},
      {EncodableValue("os"), EncodableValue(report.os)},
      {EncodableValue("osVersion"), EncodableValue(report.os_version)},
      {EncodableValue("chip"), EncodableValue(report.chip)},
      {EncodableValue("driverVersion"), EncodableValue(report.driver_version)},
      {EncodableValue("displayHdrState"), EncodableValue(report.display_hdr_state)},
      {EncodableValue("displayHdrDetail"), EncodableValue(report.display_hdr_detail)},
      {EncodableValue("softwareDecode"), EncodableValue(report.software_decode)},
      {EncodableValue("nativeVideo"), EncodableValue(report.native_video)},
  };
  EncodableMap out{
      {EncodableValue("hevc444"), EncodableValue(ColorCapToEncodable(report.hevc444))},
      {EncodableValue("hevcHdr"), EncodableValue(ColorCapToEncodable(report.hevc_hdr))},
      {EncodableValue("env"), EncodableValue(std::move(env))},
  };
  if (report.h264) out[EncodableValue("h264")] = EncodableValue(ColorCapToEncodable(*report.h264));
  if (report.h265) out[EncodableValue("h265")] = EncodableValue(ColorCapToEncodable(*report.h265));
  if (report.av1) out[EncodableValue("av1")] = EncodableValue(ColorCapToEncodable(*report.av1));
  return out;
}

}  // namespace openremote_native
