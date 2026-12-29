// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Independent local Win32 windows for per-window remote streaming (slots 1..8),
// using the same DXVA/D3D11 VideoSurfaces + PictureSurface (SwapChain) GPU pipeline
// as fullscreen sessions, with a lightweight top toolbar and IME support.
#ifndef OPENREMOTE_NATIVE_REMOTE_WINDOW_VIEWER_H_
#define OPENREMOTE_NATIVE_REMOTE_WINDOW_VIEWER_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <windowsx.h>
#include <dxgi.h>
#include <imm.h>
#include <objbase.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "decoded_picture.h"
#include "remote_channel_internal.h"
#include "remote_json.h"
#include "detached_session_window.h"
#include "remote_media.h"
#include "remote_picture_surface.h"
#include "viewer_picture_output.h"

namespace openremote_native {

class WindowRemoteViewer : public std::enable_shared_from_this<WindowRemoteViewer> {
 public:
  static constexpr size_t kMaxWindowSlots = 8;

  using InputFn = std::function<void(const flutter::EncodableMap&)>;
  using CommandFn = std::function<void(const flutter::EncodableMap&)>;
  using EventFn = std::function<void(flutter::EncodableMap)>;

  struct ViewTexture {
    int64_t id = -1;
    std::shared_ptr<VideoSurfaces> surfaces;
    std::function<void(const DecodedPicture&, bool, std::function<void()>)> converted;
    std::function<void(std::shared_ptr<RgbaFrame>)> publish;
    std::function<void()> dispose;
  };
  std::function<ViewTexture(bool)> create_texture;
  DetachedSessionWindow::Session session;
  WindowRemoteViewer() = default;
  ~WindowRemoteViewer() { CloseAll(); }
  WindowRemoteViewer(const WindowRemoteViewer&) = delete;
  WindowRemoteViewer& operator=(const WindowRemoteViewer&) = delete;

  void SetMainWindow(HWND main_window) {
    main_window_ = main_window;
  }

  void SetCallbacks(InputFn input, CommandFn command, EventFn event) {
    input_ = std::move(input);
    command_ = std::move(command);
    event_ = std::move(event);
  }

  void SetCanControl(bool can_control) { can_control_.store(can_control); }

  void SetSmooth(bool on) {
    smooth_.store(on);
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& entry : slots_) {
      if (entry && entry->surfaces) entry->surfaces->SetSmooth(on);
    }
  }

  void FocusMainWindow() {
    if (!main_window_ || !::IsWindow(main_window_)) return;
    if (::IsIconic(main_window_)) ::ShowWindow(main_window_, SW_RESTORE);
    ::SetWindowPos(main_window_, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    ::SetForegroundWindow(main_window_);
  }

  // Main thread: reconciles open local Win32 windows with host `window-state`.
  void ConfigureState(const flutter::EncodableMap& state) {
    using channel_internal::V;
    using channel_internal::Wide;
    const auto* streams_val = json::Field(state, "streams");
    const auto* streams = streams_val ? std::get_if<flutter::EncodableList>(streams_val) : nullptr;
    std::set<int> active_slots;

    if (streams && Register()) {
      HINSTANCE instance = ::GetModuleHandleW(nullptr);
      for (const auto& item : *streams) {
        const auto* map = std::get_if<flutter::EncodableMap>(&item);
        if (!map) continue;
        const int slot_num = static_cast<int>(json::Num(*map, "slot"));
        const uint32_t epoch = static_cast<uint32_t>(json::Num(*map, "epoch"));
        const uint64_t wid = ReadUint64(*map, "windowId");
        if (slot_num < 1 || slot_num > static_cast<int>(kMaxWindowSlots) || epoch == 0 || wid == 0) continue;
        active_slots.insert(slot_num);

        std::string app_name = json::Str(*map, "appName");
        if (app_name.empty()) app_name = "Window";
        const std::string title = json::Str(*map, "title");
        const int lw = (std::max)(160, static_cast<int>(std::lround(json::Num(*map, "width", 800))));
        const int lh = (std::max)(120, static_cast<int>(std::lround(json::Num(*map, "height", 600))));
        const int cw = (std::max)(lw, static_cast<int>(std::lround(json::Num(*map, "canvasWidth", lw))));
        const int ch = (std::max)(lh, static_cast<int>(std::lround(json::Num(*map, "canvasHeight", lh))));
        const int cx = (std::max)(0, static_cast<int>(std::lround(json::Num(*map, "contentX", 0))));
        const int cy = (std::max)(0, static_cast<int>(std::lround(json::Num(*map, "contentY", 0))));
        const bool minimized = json::Bool(*map, "minimized");
        const std::string st_name = json::Str(*map, "state");
        const bool secure = st_name == "secure-desktop" || st_name == "locked";

        Slot* existing = nullptr;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          existing = slots_[slot_num - 1].get();
        }
        if (existing && existing->epoch == epoch && existing->window_id == wid) {
          const bool text_changed = existing->app_name != app_name || existing->title != title;
          existing->app_name = app_name;
          existing->title = title;
          const bool overlay_changed = existing->minimized != minimized || existing->secure_desktop != secure;
          existing->minimized = minimized;
          existing->secure_desktop = secure;

          if (existing->handle) {
            if (text_changed) {
              existing->chrome.SetTitle(session.Title(title.empty()?app_name:title));
            }
            if (overlay_changed) {
              UpdateSurfaceBounds(*existing);
              ::InvalidateRect(existing->handle, nullptr, FALSE);
            }
          }

          const bool canvas_changed = existing->canvas_w != cw || existing->canvas_h != ch ||
                                      existing->content_x != cx || existing->content_y != cy;
          const bool size_changed = std::abs(existing->logical_w - lw) >= 2 || std::abs(existing->logical_h - lh) >= 2;
          existing->logical_w = lw;
          existing->logical_h = lh;
          existing->canvas_w = cw;
          existing->canvas_h = ch;
          existing->content_x = cx;
          existing->content_y = cy;
          existing->aspect = static_cast<double>(cw) / (std::max)(1, ch);

          if (canvas_changed || size_changed) {
            const bool is_expanded = cw > lw || ch > lh || cx > 0 || cy > 0;
            if (is_expanded) {
              ApplyExpandedCanvas(*existing, cw, ch, cx, cy);
            } else if (existing->canvas_expanded) {
              RestoreFromExpandedCanvas(*existing);
            } else if (size_changed && std::chrono::steady_clock::now() >= existing->suppress_remote_resize_until) {
              ApplyRemoteClientSize(*existing, lw, lh);
            }
            UpdateSurfaceBounds(*existing);
            if (existing->handle) ::InvalidateRect(existing->handle, nullptr, FALSE);
          }
          continue;
        }

        if (existing) {
          CloseSlot(slot_num, false);
        }

        auto entry = std::make_unique<Slot>();
        entry->owner = this;
        entry->slot = slot_num;
        entry->epoch = epoch;
        entry->window_id = wid;
        entry->app_name = app_name;
        entry->title = title;
        entry->logical_w = lw;
        entry->logical_h = lh;
        entry->canvas_w = cw;
        entry->canvas_h = ch;
        entry->content_x = cx;
        entry->content_y = cy;
        entry->aspect = static_cast<double>(cw) / (std::max)(1, ch);
        entry->minimized = minimized;
        entry->secure_desktop = secure;
        entry->stats_at = std::chrono::steady_clock::now();

        RECT work{0, 0, 1440, 900};
        ::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
        const UINT sys_dpi = ::GetDpiForSystem();
        const double scale = sys_dpi > 0 ? static_cast<double>(sys_dpi) / 96.0 : 1.0;
        const int tb_px = static_cast<int>(std::lround(kToolbarDip * scale));
        const int max_client_w = (std::max)(320, static_cast<int>(work.right - work.left) - 100);
        const int max_client_h = (std::max)(240, static_cast<int>(work.bottom - work.top) - 120);
        const int desired_px_w = static_cast<int>(std::lround(cw * scale));
        const int desired_px_h = static_cast<int>(std::lround(ch * scale));
        const double clamp_ratio = (std::min)(
            1.0, (std::min)(static_cast<double>(max_client_w) / (std::max)(1, desired_px_w),
                            static_cast<double>(max_client_h - tb_px) / (std::max)(1, desired_px_h)));
        const int client_w = (std::max)(280, static_cast<int>(std::lround(desired_px_w * clamp_ratio)));
        const int client_h = (std::max)(140, static_cast<int>(std::lround(desired_px_h * clamp_ratio))) + tb_px;
        RECT win_rect{0, 0, client_w, client_h};
        ::AdjustWindowRectExForDpi(&win_rect, DetachedSessionWindow::Style, FALSE, 0, sys_dpi ? sys_dpi : 96);
        const int win_w = win_rect.right - win_rect.left;
        const int win_h = win_rect.bottom - win_rect.top;
        const int cascade_x = ((slot_num - 1) % 4) * (std::min)(360, static_cast<int>((work.right - work.left) / 4));
        const int cascade_y = ((slot_num - 1) / 4) * 64 + ((slot_num - 1) % 4) * 28;
        const int pos_x = (std::max)(static_cast<int>(work.left) + 24,
                                     (std::min)(static_cast<int>(work.right) - win_w - 24,
                                                static_cast<int>(work.left) + 48 + cascade_x));
        const int pos_y = (std::max)(static_cast<int>(work.top) + 24,
                                     (std::min)(static_cast<int>(work.bottom) - win_h - 24,
                                                static_cast<int>(work.top) + 48 + cascade_y));

        entry->programmatic_resize = true;
        entry->handle = ::CreateWindowExW(
            0, ClassName(), session.Title(title.empty()?app_name:title).c_str(), DetachedSessionWindow::Style,
            pos_x, pos_y, win_w, win_h, nullptr, nullptr, instance, entry.get());
        entry->programmatic_resize = false;
        if (!entry->handle) continue;

        ::SetPropW(entry->handle, L"OpenRemote.Slot", reinterpret_cast<HANDLE>(static_cast<ULONG_PTR>(slot_num)));
        ::SetPropW(entry->handle, L"OpenRemote.WindowId", reinterpret_cast<HANDLE>(static_cast<ULONG_PTR>(wid)));
        InitGpuPipeline(*entry);
        entry->chrome.Install(entry->handle,session,"app-"+app_name+"-"+std::to_string(slot_num),
                              session.Title(title.empty()?app_name:title));

        HWND created = entry->handle;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          slots_[slot_num - 1] = std::move(entry);
        }
        ::ShowWindow(created, SW_SHOWNORMAL);
        ::SetWindowPos(created, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
        ::SetForegroundWindow(created);

        // Place child PictureSurface once visible.
        {
          std::lock_guard<std::mutex> lock(mutex_);
          if (auto& stored = slots_[slot_num - 1]; stored && stored->handle == created) {
            UpdateSurfaceBounds(*stored);
          }
        }
        // Request a fresh keyframe in case the initial IDR raced ahead of async OnMain ConfigureState.
        if (!minimized && !secure && command_) {
          command_({{V("kind"), V("window-keyframe")},
                    {V("slot"), flutter::EncodableValue(slot_num)},
                    {V("epoch"), flutter::EncodableValue(int64_t{epoch})}});
        }
      }
    }

    for (int slot_num = 1; slot_num <= static_cast<int>(kMaxWindowSlots); ++slot_num) {
      if (active_slots.count(slot_num) == 0) {
        CloseSlot(slot_num, false);
      }
    }
  }

  // Reader thread: decodes a `kVideoWindow` packet `[slot:1][epoch:4][bitstream...]`.
  void Decode(const uint8_t* packet, size_t size) {
    if (!packet || size <= 5) return;
    const int slot_num = packet[0];
    if (slot_num < 1 || slot_num > static_cast<int>(kMaxWindowSlots)) return;
    const uint32_t epoch = (uint32_t{packet[1]} << 24) | (uint32_t{packet[2]} << 16) |
                           (uint32_t{packet[3]} << 8) | packet[4];
    if (epoch == 0) return;

    uint64_t window_id = 0;
    std::shared_ptr<VideoSurfaces> surfaces;
    std::shared_ptr<PictureOutput> output;
    bool gpu_ready = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto& entry = slots_[slot_num - 1];
      if (!entry || entry->epoch != epoch) {
        // Buffer the initial packet if kVideoWindow beat async OnMain ConfigureState.
        if (size <= (4u << 20)) {
          pending_packets_[slot_num - 1] = {epoch, std::vector<uint8_t>(packet, packet + size)};
        }
        return;
      }
      pending_packets_[slot_num - 1].epoch = 0;
      pending_packets_[slot_num - 1].data.clear();
      ++entry->received_count;
      window_id = entry->window_id;
      if (entry->surfaces && entry->output && !entry->surface_failed) {
        surfaces = entry->surfaces;
        output = entry->output;
        gpu_ready = true;
      }
    }

    const size_t idx = static_cast<size_t>(slot_num - 1);
    const bool mode_changed = (decoder_surfaces_[idx] != nullptr) != gpu_ready ||
                              (gpu_ready && decoder_surfaces_[idx] != surfaces);
    if (!decoders_[idx] || decoder_epochs_[idx] != epoch || mode_changed) {
      decoders_[idx].reset();
      decoder_outputs_[idx].reset();
      decoder_surfaces_[idx].reset();
      decoder_epochs_[idx] = epoch;
      if (gpu_ready) {
        decoder_surfaces_[idx] = surfaces;
        decoder_outputs_[idx] = output;
        decoders_[idx] = std::make_unique<VideoDecoder>(
            surfaces.get(),
            [weak = weak_from_this(), output, idx, epoch](DecodedPicture&& picture) {
              if (auto self = weak.lock()) {
                std::lock_guard<std::mutex> lock(self->mutex_);
                auto& slot = self->slots_[idx];
                if (!slot || slot->epoch != epoch) return;
                ++slot->decoded_count;
              }
              output->Submit(std::move(picture));
            });
      } else {
        std::weak_ptr<WindowRemoteViewer> weak = weak_from_this();
        decoders_[idx] = std::make_unique<VideoDecoder>(
            [](int, int) { return std::make_shared<RgbaFrame>(); },
            [weak, slot_num, epoch](std::shared_ptr<RgbaFrame> rgba, std::optional<FrameLatencyAnchor> timing) {
              if (auto self = weak.lock()) {
                self->OnDecodedCpuFrame(slot_num, epoch, std::move(rgba), std::move(timing));
              }
            });
      }
    }

    const auto started = std::chrono::steady_clock::now();
    const bool ok = decoders_[idx]->Decode(packet + 5, size - 5, false, 0);
    const auto finished = std::chrono::steady_clock::now();
    const double decode_ms = std::chrono::duration<double, std::milli>(finished - started).count();
    if (!ok) {
      decoders_[idx].reset();
      decoder_outputs_[idx].reset();
      decoder_surfaces_[idx].reset();
      decoder_epochs_[idx] = 0;
      return;
    }

    const std::string dec_name =
        std::string(decoders_[idx]->hevc() ? "H.265 \xC2\xB7 " : "H.264 \xC2\xB7 ") +
        (decoder_surfaces_[idx]
             ? (decoders_[idx]->hardware() ? "D3D11 (GPU)" : "CPU \xE2\x86\x92 GPU")
             : "CPU");

    std::optional<flutter::EncodableMap> stats_payload;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto& entry = slots_[idx];
      if (entry && entry->epoch == epoch) {
        entry->decoder_name = dec_name;
        entry->decode_total_ms += decode_ms;
        entry->decode_count += 1;
        const auto elapsed = finished - entry->stats_at;
        const bool first_frame = !entry->emitted_first_stats && (entry->output_count > 0 || entry->decoded_count > 0);
        if (first_frame || elapsed >= std::chrono::seconds(1)) {
          entry->emitted_first_stats = true;
          using channel_internal::V;
          using flutter::EncodableValue;
          const double seconds = (std::max)(0.05, std::chrono::duration<double>(elapsed).count());
          const double out_fps = first_frame && elapsed < std::chrono::milliseconds(500)
              ? static_cast<double>((std::max)(entry->output_count, entry->decoded_count))
              : entry->output_count / seconds;
          flutter::EncodableMap stats{
              {V("kind"), V("window-local-stats")},
              {V("slot"), EncodableValue(slot_num)},
              {V("epoch"), EncodableValue(int64_t{epoch})},
              {V("windowId"), EncodableValue(static_cast<int64_t>(window_id))},
              {V("decodeMs"), EncodableValue(entry->decode_total_ms / (std::max)(entry->decode_count, 1))},
              {V("receiveFps"), EncodableValue(entry->received_count / seconds)},
              {V("decodeFps"), EncodableValue(entry->decoded_count / seconds)},
              {V("outputFps"), EncodableValue(out_fps)},
              {V("decoder"), EncodableValue(dec_name)},
          };
          if (entry->video_w > 0 && entry->video_h > 0) {
            stats[V("videoWidth")] = EncodableValue(entry->video_w);
            stats[V("videoHeight")] = EncodableValue(entry->video_h);
          }
          if (entry->latency_count > 0) {
            const double lat = entry->latency_total_ms / entry->latency_count;
            stats[V("frameLatencyMs")] = EncodableValue(lat);
            entry->last_latency_ms = lat;
          }
          if (!first_frame) {
            entry->decode_total_ms = 0;
            entry->decode_count = 0;
            entry->received_count = entry->decoded_count = 0;
            entry->output_count = 0;
            entry->latency_total_ms = 0;
            entry->latency_count = 0;
            entry->stats_at = finished;
          }
          stats_payload = std::move(stats);
        }
      }
    }
    if (stats_payload) {
      std::weak_ptr<WindowRemoteViewer> weak = weak_from_this();
      channel_internal::OnMain([weak, stats = std::move(*stats_payload)]() mutable {
        if (auto self = weak.lock()) {
          if (self->event_) self->event_(std::move(stats));
        }
      });
    }
  }

  // Reader thread: replays any buffered initial packet once ConfigureState creates the slot.
  void ReplayPendingIfReady() {
    std::array<std::vector<uint8_t>, kMaxWindowSlots> ready;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (size_t i = 0; i < kMaxWindowSlots; ++i) {
        if (pending_packets_[i].epoch != 0 && !pending_packets_[i].data.empty() &&
            slots_[i] && slots_[i]->epoch == pending_packets_[i].epoch) {
          ready[i] = std::move(pending_packets_[i].data);
          pending_packets_[i].epoch = 0;
        }
      }
    }
    for (auto& pkt : ready) {
      if (!pkt.empty()) Decode(pkt.data(), pkt.size());
    }
  }

  // Reader thread: release Media Foundation decoders before CoUninitialize().
  void ReleaseDecoders() {
    for (size_t i = 0; i < kMaxWindowSlots; ++i) {
      decoders_[i].reset();
      decoder_outputs_[i].reset();
      decoder_surfaces_[i].reset();
    }
    decoder_epochs_.fill(0);
  }

  // Main thread: ctl resize helper.
  bool ResizeFromCtl(int slot_num, int width, int height) {
    using channel_internal::V;
    using flutter::EncodableValue;
    if (slot_num < 1 || slot_num > static_cast<int>(kMaxWindowSlots)) return false;
    Slot* entry = nullptr;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      entry = slots_[slot_num - 1].get();
    }
    if (!entry || !entry->handle) return false;
    const int target_w = std::clamp(width, 160, 7680);
    const int target_h = std::clamp(height, 120, 4320);
    entry->logical_w = target_w;
    entry->logical_h = target_h;
    entry->canvas_w = target_w;
    entry->canvas_h = target_h;
    entry->content_x = 0;
    entry->content_y = 0;
    entry->canvas_expanded = false;
    entry->aspect = static_cast<double>(target_w) / (std::max)(1, target_h);
    entry->suppress_remote_resize_until = std::chrono::steady_clock::now() + std::chrono::milliseconds(700);
    ApplyRemoteClientSize(*entry, target_w, target_h);
    UpdateSurfaceBounds(*entry);
    if (command_) {
      command_({{V("kind"), V("window-resize")},
                {V("slot"), EncodableValue(slot_num)},
                {V("epoch"), EncodableValue(int64_t{entry->epoch})},
                {V("width"), EncodableValue(target_w)},
                {V("height"), EncodableValue(target_h)}});
    }
    return true;
  }

  // Any thread: encodes the latest decoded frame for [slot_num] as PNG (GPU ReadFrame or CPU fallback).
  bool SnapshotPng(int slot_num, std::vector<uint8_t>* png, int* width, int* height) {
    if (slot_num < 1 || slot_num > static_cast<int>(kMaxWindowSlots) || !png || !width || !height) return false;
    std::shared_ptr<VideoSurfaces> surfaces;
    std::shared_ptr<PictureOutput> output;
    std::shared_ptr<RgbaFrame> bgra;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto& entry = slots_[slot_num - 1];
      if (!entry) return false;
      if (!entry->surface_failed) surfaces = entry->surfaces;
      output = entry->output;
      bgra = entry->latest_rgba;
    }

    std::vector<uint8_t> pixels;
    int w = 0, h = 0;
    if (surfaces) {
      if (output) output->RefreshTexture();
      if (!surfaces->ReadFrame(&pixels, &w, &h)) return false;
    } else if (bgra && bgra->width > 0 && bgra->height > 0 &&
               bgra->pixels.size() >= static_cast<size_t>(bgra->width) * static_cast<size_t>(bgra->height) * 4) {
      w = bgra->width;
      h = bgra->height;
      pixels = bgra->pixels;
      for (size_t i = 0; i + 3 < pixels.size(); i += 4) std::swap(pixels[i], pixels[i + 2]);
    } else {
      return false;
    }

    const HRESULT com_hr = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool com_init = SUCCEEDED(com_hr);
    bool ok = false;
    {
      using Microsoft::WRL::ComPtr;
      ComPtr<IWICImagingFactory> factory;
      ComPtr<IStream> stream;
      ComPtr<IWICBitmapEncoder> encoder;
      ComPtr<IWICBitmapFrameEncode> frame_encode;
      WICPixelFormatGUID format = GUID_WICPixelFormat32bppBGRA;
      const UINT uw = static_cast<UINT>(w);
      const UINT uh = static_cast<UINT>(h);
      const UINT stride = uw * 4;
      const UINT bytes_len = stride * uh;
      if (SUCCEEDED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                                       IID_PPV_ARGS(&factory))) &&
          SUCCEEDED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream)) &&
          SUCCEEDED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) &&
          SUCCEEDED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) &&
          SUCCEEDED(encoder->CreateNewFrame(&frame_encode, nullptr)) &&
          SUCCEEDED(frame_encode->Initialize(nullptr)) &&
          SUCCEEDED(frame_encode->SetSize(uw, uh)) &&
          SUCCEEDED(frame_encode->SetPixelFormat(&format)) &&
          SUCCEEDED(frame_encode->WritePixels(uh, stride, bytes_len, pixels.data())) &&
          SUCCEEDED(frame_encode->Commit()) &&
          SUCCEEDED(encoder->Commit())) {
        STATSTG stat{};
        HGLOBAL hmem = nullptr;
        if (SUCCEEDED(stream->Stat(&stat, STATFLAG_NONAME)) &&
            stat.cbSize.QuadPart > 0 && stat.cbSize.QuadPart <= (64ULL << 20) &&
            SUCCEEDED(::GetHGlobalFromStream(stream.Get(), &hmem)) && hmem) {
          const size_t n = static_cast<size_t>(stat.cbSize.QuadPart);
          if (const void* ptr = ::GlobalLock(hmem)) {
            png->assign(static_cast<const uint8_t*>(ptr), static_cast<const uint8_t*>(ptr) + n);
            ::GlobalUnlock(hmem);
            *width = w;
            *height = h;
            ok = !png->empty();
          }
        }
      }
    }
    if (com_init) ::CoUninitialize();
    return ok;
  }

  // Main thread: returns geometry/title/decoder metadata of currently open local windows.
  flutter::EncodableList WindowFrames() {
    using channel_internal::V;
    using flutter::EncodableMap;
    using flutter::EncodableValue;
    flutter::EncodableList out;
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& entry : slots_) {
      if (!entry || !entry->handle || !::IsWindow(entry->handle)) continue;
      RECT wr{}, cr{};
      ::GetWindowRect(entry->handle, &wr);
      ::GetClientRect(entry->handle, &cr);
      const double scale = WindowScale(entry->handle);
      const int tb_px = ToolbarHeightPx(entry->handle);
      const int video_h = (std::max)(1, static_cast<int>(cr.bottom) - tb_px);
      out.emplace_back(EncodableMap{
          {V("slot"), EncodableValue(entry->slot)},
          {V("epoch"), EncodableValue(int64_t{entry->epoch})},
          {V("windowId"), EncodableValue(static_cast<int64_t>(entry->window_id))},
          {V("appName"), EncodableValue(entry->app_name)},
          {V("title"), EncodableValue(entry->title.empty() ? entry->app_name : entry->title)},
          {V("decoder"), EncodableValue(entry->decoder_name)},
          {V("x"), EncodableValue(static_cast<int>(wr.left))},
          {V("y"), EncodableValue(static_cast<int>(wr.top))},
          {V("width"), EncodableValue(static_cast<int>(std::lround(cr.right / scale)))},
          {V("height"), EncodableValue(static_cast<int>(std::lround(video_h / scale)))},
      });
    }
    return out;
  }

  // Main thread: destroys all open windows.
  void CloseAll() {
    for (int slot_num = 1; slot_num <= static_cast<int>(kMaxWindowSlots); ++slot_num) {
      CloseSlot(slot_num, false);
    }
  }

 private:
  static constexpr UINT_PTR kResizeTimerId = 1;
  static constexpr double kToolbarDip = 46.0;

  struct Slot {
    DetachedSessionWindow chrome;
    WindowRemoteViewer* owner = nullptr;
    HWND handle = nullptr;
    int slot = 0;
    uint32_t epoch = 0;
    uint64_t window_id = 0;
    std::string app_name;
    std::string title;
    std::string decoder_name;
    int logical_w = 800;
    int logical_h = 600;
    int canvas_w = 800;
    int canvas_h = 600;
    int content_x = 0;
    int content_y = 0;
    bool canvas_expanded = false;
    RECT pre_expand_rect{};
    int video_w = 0;
    int video_h = 0;
    double aspect = 4.0 / 3.0;
    bool minimized = false;
    bool secure_desktop = false;
    bool programmatic_resize = false;
    bool in_size_move = false;
    bool closing = false;
    int pending_resize_w = 0;
    int pending_resize_h = 0;
    std::chrono::steady_clock::time_point suppress_remote_resize_until{};
    std::chrono::steady_clock::time_point last_resize_sent{};

    // GPU presentation pipeline (DXVA/D3D11 + DXGI SwapChain).
    std::shared_ptr<VideoSurfaces> surfaces;
    std::shared_ptr<PictureSurface> surface;
    std::shared_ptr<PictureOutput> output;
    ViewTexture texture;
    bool surface_failed = false;

    // CPU fallback frames (only used when no D3D11 GPU is available).
    std::shared_ptr<RgbaFrame> latest_rgba;

    double decode_total_ms = 0;
    int decode_count = 0;
    int received_count = 0;
    int decoded_count = 0;
    int output_count = 0;
    bool emitted_first_stats = false;
    double latency_total_ms = 0;
    int latency_count = 0;
    double last_latency_ms = -1.0;
    std::chrono::steady_clock::time_point stats_at{};

    std::set<std::string> keys;
    std::set<int> buttons;
  };

  static const wchar_t* ClassName() { return L"OpenRemoteAppWindow"; }

  static bool Register() {
    static const bool ok = [] {
      WNDCLASSW info{};
      info.style = CS_DBLCLKS;
      info.lpfnWndProc = Dispatch;
      info.hInstance = ::GetModuleHandleW(nullptr);
      info.hCursor = ::LoadCursor(nullptr, IDC_ARROW);
      info.lpszClassName = ClassName();
      return ::RegisterClassW(&info) != 0 || ::GetLastError() == ERROR_CLASS_ALREADY_EXISTS;
    }();
    return ok;
  }

  static uint64_t ReadUint64(const flutter::EncodableMap& map, const char* key) {
    const auto* v = json::Field(map, key);
    if (!v) return 0;
    if (const auto* i = std::get_if<int32_t>(v)) return *i > 0 ? static_cast<uint64_t>(*i) : 0;
    if (const auto* l = std::get_if<int64_t>(v)) return *l > 0 ? static_cast<uint64_t>(*l) : 0;
    if (const auto* d = std::get_if<double>(v)) return (*d > 0 && std::isfinite(*d)) ? static_cast<uint64_t>(*d) : 0;
    return 0;
  }

  static double WindowScale(HWND hwnd) {
    const UINT dpi = hwnd ? ::GetDpiForWindow(hwnd) : ::GetDpiForSystem();
    return dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
  }

  static int ToolbarHeightPx(HWND hwnd) {
    return DetachedSessionWindow::Height(hwnd);
  }

  void InitGpuPipeline(Slot& entry) {
    entry.texture = create_texture(true);
    ::SetPropW(entry.handle, L"OpenRemote.Texture", reinterpret_cast<HANDLE>(entry.texture.id));
    auto surfaces = entry.texture.surfaces;
    if (!surfaces) return;
    surfaces->SetSmooth(smooth_.load());
    const int slot_num = entry.slot;
    const uint32_t epoch = entry.epoch;
    std::weak_ptr<WindowRemoteViewer> weak = weak_from_this();
    // SetBounds can notify synchronously while the caller holds mutex_.
    // Bind the wake-up to this output, never look it up by reusable slot.
    auto wake = std::make_shared<std::weak_ptr<PictureOutput>>();
    auto surface = std::make_shared<PictureSurface>(entry.handle, [wake] {
      if (auto output = wake->lock()) output->Wake();
    });

    PictureOutput::Events events;
    events.texture = [surfaces, converted = entry.texture.converted](
        const DecodedPicture& picture, bool copy, std::function<void()> taken) {
      if (!surfaces->Present(picture, copy)) return false;
      converted(picture, copy, std::move(taken));
      return true;
    };
    events.presented = [weak, slot_num, epoch](const DecodedPicture& picture) {
      auto self = weak.lock();
      if (!self) return;
      std::optional<double> lat;
      if (picture.timing) lat = picture.timing->Milliseconds(std::chrono::steady_clock::now());
      bool size_changed = false;
      {
        std::lock_guard<std::mutex> lock(self->mutex_);
        auto& s = self->slots_[slot_num - 1];
        if (!s || s->epoch != epoch) return;
        s->output_count += 1;
        if (lat) {
          s->latency_total_ms += *lat;
          s->latency_count += 1;
        }
        if (picture.width > 0 && picture.height > 0 &&
            (s->video_w != picture.width || s->video_h != picture.height)) {
          s->video_w = picture.width;
          s->video_h = picture.height;
          size_changed = true;
        }
      }
      if (size_changed) {
        channel_internal::OnMain([weak, slot_num, epoch] {
          if (auto self2 = weak.lock()) {
            std::lock_guard<std::mutex> lock(self2->mutex_);
            if (auto& s = self2->slots_[slot_num - 1]; s && s->epoch == epoch) {
              self2->UpdateSurfaceBounds(*s);
            }
          }
        });
      }
    };
    events.resized = [weak, slot_num, epoch](int w, int h) {
      channel_internal::OnMain([weak, slot_num, epoch, w, h] {
        if (auto self = weak.lock()) {
          std::lock_guard<std::mutex> lock(self->mutex_);
          if (auto& s = self->slots_[slot_num - 1]; s && s->epoch == epoch) {
            s->video_w = w;
            s->video_h = h;
            self->UpdateSurfaceBounds(*s);
          }
        }
      });
    };
    // An unavailable child HWND still has a working Flutter texture.
    events.window_unavailable = [] {};
    events.device_lost = [weak, slot_num, epoch] {
      channel_internal::OnMain([weak, slot_num, epoch] {
        auto self = weak.lock();
        if (!self) return;
        HWND host;
        ViewTexture old;
        {
          std::lock_guard<std::mutex> lock(self->mutex_);
          auto& s = self->slots_[slot_num - 1];
          if (!s || s->epoch != epoch || s->surface_failed) return;
          s->surface_failed = true;
          old = std::move(s->texture);
          s->texture = self->create_texture(false);
          host = s->handle;
          ::SetPropW(host, L"OpenRemote.Texture", reinterpret_cast<HANDLE>(s->texture.id));
          s->surface->SetBounds({}, {});
        }
        ::SendMessageW(host, WM_APP + 0x45a, 0, 0);
        old.dispose();
      });
    };

    entry.surfaces = std::move(surfaces);
    entry.surface = std::move(surface);
    entry.output = std::make_shared<PictureOutput>(entry.surface, true, std::move(events));
    *wake = entry.output;
  }

  void UpdateSurfaceBounds(Slot& slot) {
    if (!slot.surface || !slot.handle || !::IsWindow(slot.handle)) return;
    if (slot.surface_failed || !slot.chrome.picture || slot.minimized || slot.secure_desktop || ::IsIconic(slot.handle)) {
      slot.surface->SetBounds({}, {});
      return;
    }
    const RECT pic = Picture(slot);
    if (pic.right <= pic.left || pic.bottom <= pic.top) {
      slot.surface->SetBounds({}, {});
      return;
    }
    slot.surface->SetBounds(pic, {});
  }

  void ReturnToFullscreen(int slot_num) {
    using channel_internal::V;
    using flutter::EncodableValue;
    FocusMainWindow();
    if (event_) {
      event_({{V("kind"), V("window-return-fullscreen")}, {V("slot"), EncodableValue(slot_num)}});
    }
  }

  void CloseSlot(int slot_num, bool notify_remote) {
    using channel_internal::V;
    using flutter::EncodableValue;
    std::unique_ptr<Slot> removed;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      removed = std::move(slots_[slot_num - 1]);
    }
    if (!removed) return;
    removed->closing = true;
    if (removed->texture.dispose) removed->texture.dispose();
    if (removed->handle) ::RemovePropW(removed->handle, L"OpenRemote.Texture");
    const uint32_t epoch = removed->epoch;
    auto surface = std::move(removed->surface);
    auto output = std::move(removed->output);
    auto surfaces = std::move(removed->surfaces);
    if (surface) surface->Close();
    if (removed->handle) {
      ::KillTimer(removed->handle, kResizeTimerId);
      ::SetWindowLongPtrW(removed->handle, GWLP_USERDATA, 0);
      ::DestroyWindow(removed->handle);
      removed->handle = nullptr;
    }
    if (output || surface || surfaces) {
      // Never block the platform thread joining the presenting thread (DXGI messages).
      std::thread([output = std::move(output), surface = std::move(surface), surfaces = std::move(surfaces)]() mutable {
        if (output) output->Stop();
        output.reset();
        surface.reset();
        surfaces.reset();
      }).detach();
    }
    if (notify_remote && command_) {
      command_({{V("kind"), V("window-close")},
                {V("slot"), EncodableValue(slot_num)},
                {V("epoch"), EncodableValue(int64_t{epoch})}});
    }
  }

  void OnDecodedCpuFrame(int slot_num, uint32_t epoch, std::shared_ptr<RgbaFrame> frame,
                         std::optional<FrameLatencyAnchor> timing) {
    if (!frame || frame->width <= 0 || frame->height <= 0) return;
    std::optional<double> latency_ms;
    if (timing) latency_ms = timing->Milliseconds(std::chrono::steady_clock::now());

    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto& entry = slots_[slot_num - 1];
      if (!entry || entry->epoch != epoch) return;
      ++entry->decoded_count;
      entry->latest_rgba = frame;
      if (entry->texture.publish) entry->texture.publish(std::move(frame));
      entry->output_count += 1;
      if (latency_ms) {
        entry->latency_total_ms += *latency_ms;
        entry->latency_count += 1;
      }
    }
  }

  static RECT Picture(const Slot& slot) {
    RECT client{};
    ::GetClientRect(slot.handle, &client);
    const int tb_px = ToolbarHeightPx(slot.handle);
    const int avail_w = client.right;
    const int avail_h = (std::max)(0, static_cast<int>(client.bottom) - tb_px);
    if (avail_w <= 0 || avail_h <= 0) return {0, tb_px, 0, tb_px};
    double aspect = slot.aspect;
    if (slot.video_w > 0 && slot.video_h > 0) {
      aspect = static_cast<double>(slot.video_w) / slot.video_h;
    }
    if (aspect <= 0.01) aspect = 1.0;
    const LONG width = static_cast<LONG>((std::min)(static_cast<double>(avail_w), avail_h * aspect));
    const LONG height = static_cast<LONG>(width / aspect);
    const LONG left = (avail_w - width) / 2;
    const LONG top = tb_px + (avail_h - height) / 2;
    return {left, top, left + width, top + height};
  }

  static void ApplyRemoteClientSize(Slot& slot, int logical_w, int logical_h) {
    if (!slot.handle || !::IsWindow(slot.handle) || ::IsIconic(slot.handle) || ::IsZoomed(slot.handle)) return;
    const UINT dpi = ::GetDpiForWindow(slot.handle);
    const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
    const int tb_px = ToolbarHeightPx(slot.handle);
    MONITORINFO mi{sizeof(mi)};
    RECT work{0, 0, 1440, 900};
    if (::GetMonitorInfoW(::MonitorFromWindow(slot.handle, MONITOR_DEFAULTTONEAREST), &mi)) {
      work = mi.rcWork;
    }
    const int max_w = (std::max)(320, static_cast<int>(work.right - work.left) - 80);
    const int max_h = (std::max)(240, static_cast<int>(work.bottom - work.top) - 100);
    const int target_cw = std::clamp(static_cast<int>(std::lround(logical_w * scale)), 200, max_w);
    const int target_ch = std::clamp(static_cast<int>(std::lround(logical_h * scale)) + tb_px, 140 + tb_px, max_h);
    RECT cur_client{};
    ::GetClientRect(slot.handle, &cur_client);
    if (std::abs(cur_client.right - target_cw) < 2 && std::abs(cur_client.bottom - target_ch) < 2) return;
    RECT win_rect{0, 0, target_cw, target_ch};
    const DWORD style = static_cast<DWORD>(::GetWindowLongPtrW(slot.handle, GWL_STYLE));
    const DWORD ex_style = static_cast<DWORD>(::GetWindowLongPtrW(slot.handle, GWL_EXSTYLE));
    ::AdjustWindowRectExForDpi(&win_rect, style, FALSE, ex_style, dpi ? dpi : 96);
    slot.programmatic_resize = true;
    ::SetWindowPos(slot.handle, nullptr, 0, 0,
                   win_rect.right - win_rect.left, win_rect.bottom - win_rect.top,
                   SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    slot.programmatic_resize = false;
  }

  static void ApplyExpandedCanvas(Slot& slot, int cw, int ch, int cx, int cy) {
    if (!slot.handle || !::IsWindow(slot.handle) || ::IsIconic(slot.handle) || ::IsZoomed(slot.handle)) return;
    RECT cur_win{};
    if (!::GetWindowRect(slot.handle, &cur_win)) return;
    if (!slot.canvas_expanded) {
      slot.pre_expand_rect = cur_win;
      slot.canvas_expanded = true;
    }
    const UINT dpi = ::GetDpiForWindow(slot.handle);
    const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
    const int tb_px = ToolbarHeightPx(slot.handle);
    MONITORINFO mi{sizeof(mi)};
    RECT work{0, 0, 1440, 900};
    if (::GetMonitorInfoW(::MonitorFromWindow(slot.handle, MONITOR_DEFAULTTONEAREST), &mi)) {
      work = mi.rcWork;
    }
    const int target_cw = std::clamp(static_cast<int>(std::lround(cw * scale)), 200,
                                     (std::max)(320, static_cast<int>(work.right - work.left) - 16));
    const int target_ch = std::clamp(static_cast<int>(std::lround(ch * scale)) + tb_px, 140 + tb_px,
                                     (std::max)(240, static_cast<int>(work.bottom - work.top) - 16));
    RECT win_rect{0, 0, target_cw, target_ch};
    const DWORD style = static_cast<DWORD>(::GetWindowLongPtrW(slot.handle, GWL_STYLE));
    const DWORD ex_style = static_cast<DWORD>(::GetWindowLongPtrW(slot.handle, GWL_EXSTYLE));
    ::AdjustWindowRectExForDpi(&win_rect, style, FALSE, ex_style, dpi ? dpi : 96);
    const int win_w = win_rect.right - win_rect.left;
    const int win_h = win_rect.bottom - win_rect.top;
    const int target_x = std::clamp(
        static_cast<int>(slot.pre_expand_rect.left) - static_cast<int>(std::lround(cx * scale)),
        static_cast<int>(work.left), (std::max)(static_cast<int>(work.left), static_cast<int>(work.right) - win_w));
    const int target_y = std::clamp(
        static_cast<int>(slot.pre_expand_rect.top) - static_cast<int>(std::lround(cy * scale)),
        static_cast<int>(work.top), (std::max)(static_cast<int>(work.top), static_cast<int>(work.bottom) - win_h));
    slot.programmatic_resize = true;
    ::SetWindowPos(slot.handle, nullptr, target_x, target_y, win_w, win_h, SWP_NOZORDER | SWP_NOACTIVATE);
    slot.programmatic_resize = false;
  }

  static void RestoreFromExpandedCanvas(Slot& slot) {
    if (!slot.canvas_expanded || !slot.handle || !::IsWindow(slot.handle)) return;
    slot.canvas_expanded = false;
    const RECT r = slot.pre_expand_rect;
    if (r.right > r.left && r.bottom > r.top) {
      slot.programmatic_resize = true;
      ::SetWindowPos(slot.handle, nullptr, r.left, r.top, r.right - r.left, r.bottom - r.top,
                     SWP_NOZORDER | SWP_NOACTIVATE);
      slot.programmatic_resize = false;
    }
  }

  void SendLocalResize(Slot& slot, bool live) {
    using channel_internal::V;
    using flutter::EncodableValue;
    if (!can_control_.load() || !slot.handle || slot.canvas_expanded) return;
    RECT client{};
    if (!::GetClientRect(slot.handle, &client) || client.right <= 0 || client.bottom <= 0) return;
    const double scale = WindowScale(slot.handle);
    const int tb_px = ToolbarHeightPx(slot.handle);
    const int video_h_px = (std::max)(1, static_cast<int>(client.bottom) - tb_px);
    const int lw = std::clamp(static_cast<int>(std::lround(client.right / scale)), 120, 7680);
    const int lh = std::clamp(static_cast<int>(std::lround(video_h_px / scale)), 80, 4320);
    slot.logical_w = lw;
    slot.logical_h = lh;
    slot.canvas_w = lw;
    slot.canvas_h = lh;
    slot.aspect = static_cast<double>(lw) / (std::max)(1, lh);
    const auto now = std::chrono::steady_clock::now();
    slot.suppress_remote_resize_until = now + std::chrono::milliseconds(700);

    const bool send_now = !live || (now - slot.last_resize_sent >= std::chrono::milliseconds(100));
    if (send_now) {
      ::KillTimer(slot.handle, kResizeTimerId);
      slot.last_resize_sent = now;
      slot.pending_resize_w = 0;
      slot.pending_resize_h = 0;
      if (command_) {
        command_({{V("kind"), V("window-resize")},
                  {V("slot"), EncodableValue(slot.slot)},
                  {V("epoch"), EncodableValue(int64_t{slot.epoch})},
                  {V("width"), EncodableValue(lw)},
                  {V("height"), EncodableValue(lh)}});
      }
      return;
    }
    slot.pending_resize_w = lw;
    slot.pending_resize_h = lh;
    ::SetTimer(slot.handle, kResizeTimerId, 100, nullptr);
  }

  void SendFocus(Slot& slot) {
    using channel_internal::V;
    using flutter::EncodableValue;
    if (!can_control_.load() || !command_) return;
    command_({{V("kind"), V("window-focus")},
              {V("slot"), EncodableValue(slot.slot)},
              {V("epoch"), EncodableValue(int64_t{slot.epoch})}});
  }

  static void Paint(Slot& slot) {
    PAINTSTRUCT paint{};
    HDC dc = ::BeginPaint(slot.handle, &paint);
    ::FillRect(dc, &paint.rcPaint, reinterpret_cast<HBRUSH>(::GetStockObject(BLACK_BRUSH)));
    ::EndPaint(slot.handle, &paint);
  }

  static std::string KeyName(WPARAM key, LPARAM flags) {
    if (key >= 'A' && key <= 'Z') return "Key" + std::string(1, static_cast<char>(key));
    if (key >= '0' && key <= '9') return "Digit" + std::string(1, static_cast<char>(key));
    if (key >= VK_F1 && key <= VK_F24) return "F" + std::to_string(key - VK_F1 + 1);
    if (key >= VK_NUMPAD0 && key <= VK_NUMPAD9) return "Numpad" + std::to_string(key - VK_NUMPAD0);
    const bool extended = (flags & (1 << 24)) != 0;
    if (key == VK_CONTROL) return extended ? "ControlRight" : "ControlLeft";
    if (key == VK_MENU) return extended ? "AltRight" : "AltLeft";
    if (key == VK_SHIFT)
      return ::MapVirtualKeyW((flags >> 16) & 255, MAPVK_VSC_TO_VK_EX) == VK_RSHIFT ? "ShiftRight" : "ShiftLeft";
    if (key == VK_RETURN) return extended ? "NumpadEnter" : "Enter";
    static const std::map<WPARAM, const char*> names{
        {VK_ESCAPE, "Escape"}, {VK_BACK, "Backspace"}, {VK_SPACE, "Space"}, {VK_TAB, "Tab"},
        {VK_LEFT, "ArrowLeft"}, {VK_RIGHT, "ArrowRight"}, {VK_UP, "ArrowUp"}, {VK_DOWN, "ArrowDown"},
        {VK_HOME, "Home"}, {VK_END, "End"}, {VK_PRIOR, "PageUp"}, {VK_NEXT, "PageDown"},
        {VK_INSERT, "Insert"}, {VK_DELETE, "Delete"}, {VK_LWIN, "MetaLeft"}, {VK_RWIN, "MetaRight"},
        {VK_CAPITAL, "CapsLock"}, {VK_NUMLOCK, "NumLock"}, {VK_APPS, "ContextMenu"},
        {VK_OEM_1, "Semicolon"}, {VK_OEM_PLUS, "Equal"}, {VK_OEM_COMMA, "Comma"}, {VK_OEM_MINUS, "Minus"},
        {VK_OEM_PERIOD, "Period"}, {VK_OEM_2, "Slash"}, {VK_OEM_3, "Backquote"}, {VK_OEM_4, "BracketLeft"},
        {VK_OEM_5, "Backslash"}, {VK_OEM_6, "BracketRight"}, {VK_OEM_7, "Quote"}, {VK_OEM_102, "IntlBackslash"},
        {VK_DIVIDE, "NumpadDivide"}, {VK_MULTIPLY, "NumpadMultiply"}, {VK_SUBTRACT, "NumpadSubtract"},
        {VK_ADD, "NumpadAdd"}, {VK_DECIMAL, "NumpadDecimal"}, {VK_SNAPSHOT, "PrintScreen"}};
    const auto it = names.find(key);
    return it == names.end() ? std::string() : std::string(it->second);
  }

  void SendKey(const Slot& slot, const std::string& name, bool down) {
    using channel_internal::V;
    using flutter::EncodableValue;
    if (!can_control_.load() || !input_) return;
    input_({{V("kind"), V("key")},
            {V("key"), EncodableValue(name)},
            {V("down"), EncodableValue(down)},
            {V("targetWindow"), EncodableValue(static_cast<int64_t>(slot.window_id))},
            {V("windowEpoch"), EncodableValue(int64_t{slot.epoch})}});
  }

  void SendText(const Slot& slot, const std::string& text) {
    using channel_internal::V;
    using flutter::EncodableValue;
    if (!can_control_.load() || !input_ || text.empty()) return;
    input_({{V("kind"), V("text")},
            {V("text"), EncodableValue(text)},
            {V("targetWindow"), EncodableValue(static_cast<int64_t>(slot.window_id))},
            {V("windowEpoch"), EncodableValue(int64_t{slot.epoch})}});
  }

  bool SendPointer(const Slot& slot, POINT client_pt, flutter::EncodableMap command, bool strict) {
    using channel_internal::V;
    using flutter::EncodableValue;
    if (!can_control_.load() || !input_) return false;
    const RECT rect = Picture(slot);
    if (rect.right <= rect.left || rect.bottom <= rect.top) return false;
    if (strict && !::PtInRect(&rect, client_pt)) return false;
    command[V("x")] = EncodableValue(
        std::clamp(static_cast<double>(client_pt.x - rect.left) / (rect.right - rect.left), 0.0, 1.0));
    command[V("y")] = EncodableValue(
        std::clamp(static_cast<double>(client_pt.y - rect.top) / (rect.bottom - rect.top), 0.0, 1.0));
    command[V("targetWindow")] = EncodableValue(static_cast<int64_t>(slot.window_id));
    command[V("windowEpoch")] = EncodableValue(int64_t{slot.epoch});
    input_(command);
    return true;
  }

  static LRESULT CALLBACK Dispatch(HWND handle, UINT msg, WPARAM wp, LPARAM lp) {
    using channel_internal::Utf8;
    using channel_internal::V;
    using flutter::EncodableValue;
    if (msg == WM_NCCREATE) {
      const auto* created = reinterpret_cast<CREATESTRUCTW*>(lp);
      ::SetWindowLongPtrW(handle, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(created->lpCreateParams));
      return TRUE;
    }
    auto* slot = reinterpret_cast<Slot*>(::GetWindowLongPtrW(handle, GWLP_USERDATA));
    if (!slot || slot->closing || !slot->owner) return ::DefWindowProcW(handle, msg, wp, lp);
    if(auto reply=slot->chrome.Handle(msg,wp,lp)) return *reply;
    auto& owner = *slot->owner;
    POINT point{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};

    switch (msg) {
      case DetachedSessionWindow::kMsgPicture:
        slot->chrome.picture = wp != 0;
        owner.UpdateSurfaceBounds(*slot);
        return 0;
      case WM_ERASEBKGND:
        return 1;
      case WM_PAINT:
        Paint(*slot);
        return 0;
      case WM_GETMINMAXINFO: {
        auto* mmi = reinterpret_cast<MINMAXINFO*>(lp);
        const double scale = WindowScale(handle);
        mmi->ptMinTrackSize.x = static_cast<LONG>(std::lround(220 * scale));
        mmi->ptMinTrackSize.y = static_cast<LONG>(std::lround(172 * scale));
        return 0;
      }
      case WM_ENTERSIZEMOVE:
        slot->in_size_move = true;
        return 0;
      case WM_EXITSIZEMOVE:
        slot->in_size_move = false;
        if (!slot->programmatic_resize) owner.SendLocalResize(*slot, false);
        return 0;
      case WM_SIZE:
        owner.UpdateSurfaceBounds(*slot);
        ::InvalidateRect(handle, nullptr, FALSE);
        if (!slot->programmatic_resize && wp != SIZE_MINIMIZED) {
          owner.SendLocalResize(*slot, slot->in_size_move);
        }
        return 0;
      case WM_TIMER:
        if (wp == kResizeTimerId) {
          ::KillTimer(handle, kResizeTimerId);
          if (slot->pending_resize_w > 0 && slot->pending_resize_h > 0 && owner.command_) {
            slot->last_resize_sent = std::chrono::steady_clock::now();
            owner.command_({{V("kind"), V("window-resize")},
                            {V("slot"), EncodableValue(slot->slot)},
                            {V("epoch"), EncodableValue(int64_t{slot->epoch})},
                            {V("width"), EncodableValue(slot->pending_resize_w)},
                            {V("height"), EncodableValue(slot->pending_resize_h)}});
          }
          slot->pending_resize_w = 0;
          slot->pending_resize_h = 0;
          return 0;
        }
        break;
      case WM_DPICHANGED: {
        const auto* r = reinterpret_cast<const RECT*>(lp);
        slot->programmatic_resize = true;
        ::SetWindowPos(handle, nullptr, r->left, r->top, r->right - r->left, r->bottom - r->top,
                       SWP_NOZORDER | SWP_NOACTIVATE);
        slot->programmatic_resize = false;
        owner.UpdateSurfaceBounds(*slot);
        ::InvalidateRect(handle, nullptr, FALSE);
        return 0;
      }
      case WM_ACTIVATE:
        if (LOWORD(wp) != WA_INACTIVE && slot->minimized && !slot->secure_desktop) {
          owner.SendFocus(*slot);
        }
        break;
      case WM_CLOSE: {
        const int closing_slot = slot->slot;
        channel_internal::OnMain([weak = owner.weak_from_this(), closing_slot] {
          if (auto self = weak.lock()) self->CloseSlot(closing_slot, true);
        });
        return 0;
      }
      case WM_IME_COMPOSITION: {
        if ((lp & GCS_RESULTSTR) != 0 && owner.can_control_.load() && !slot->minimized && !slot->secure_desktop) {
          if (HIMC himc = ::ImmGetContext(handle)) {
            const LONG bytes = ::ImmGetCompositionStringW(himc, GCS_RESULTSTR, nullptr, 0);
            if (bytes > 0 && bytes < 8192) {
              std::wstring committed(static_cast<size_t>(bytes) / sizeof(wchar_t), L'\0');
              ::ImmGetCompositionStringW(himc, GCS_RESULTSTR, committed.data(), static_cast<DWORD>(bytes));
              owner.SendText(*slot, Utf8(committed));
            }
            ::ImmReleaseContext(handle, himc);
          }
          return 0;
        }
        break;
      }
      case WM_KEYDOWN:
      case WM_SYSKEYDOWN:
      case WM_KEYUP:
      case WM_SYSKEYUP: {
        if (wp == VK_PROCESSKEY) break;  // Let IME handle composition keys.
        const bool down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
        const std::string name = KeyName(wp, lp);
        if (!owner.can_control_.load() || name.empty()) break;
        if (down) {
          slot->keys.insert(name);
        } else if (slot->keys.erase(name) == 0) {
          return 0;
        }
        owner.SendKey(*slot, name, down);
        return 0;
      }
      case WM_KILLFOCUS:
        for (const auto& name : slot->keys) owner.SendKey(*slot, name, false);
        slot->keys.clear();
        break;
      case WM_CAPTURECHANGED:
        if (!slot->buttons.empty() && owner.input_) {
          owner.input_({{V("kind"), V("release")},
                        {V("targetWindow"), EncodableValue(static_cast<int64_t>(slot->window_id))},
                        {V("windowEpoch"), EncodableValue(int64_t{slot->epoch})}});
        }
        slot->buttons.clear();
        break;
      case WM_SETCURSOR: {
        if (LOWORD(lp) == HTCLIENT && !slot->minimized && !slot->secure_desktop) {
          POINT cursor_pt{};
          if (::GetCursorPos(&cursor_pt) && ::ScreenToClient(handle, &cursor_pt) &&
              cursor_pt.y >= ToolbarHeightPx(handle)) {
            if (HCURSOR c = owner.session.active_cursor ? owner.session.active_cursor->load() : nullptr) {
              ::SetCursor(c);
              return TRUE;
            }
          }
        }
        break;
      }
      case WM_MOUSEMOVE: {
        if (point.y < ToolbarHeightPx(handle)) return 0;
        if (!slot->minimized && !slot->secure_desktop) {
          owner.SendPointer(*slot, point, {{V("kind"), V("move")}}, slot->buttons.empty());
        }
        return 0;
      }
      case WM_MOUSEWHEEL:
      case WM_MOUSEHWHEEL: {
        if (slot->minimized || slot->secure_desktop) return 0;
        ::ScreenToClient(handle, &point);
        if (point.y < ToolbarHeightPx(handle)) return 0;
        const int delta = -GET_WHEEL_DELTA_WPARAM(wp) / 2;
        owner.SendPointer(*slot, point,
                          {{V("kind"), V("wheel")},
                           {V("dx"), EncodableValue(msg == WM_MOUSEHWHEEL ? delta : 0)},
                           {V("dy"), EncodableValue(msg == WM_MOUSEWHEEL ? delta : 0)}},
                          true);
        return 0;
      }
      case WM_LBUTTONDOWN:
      case WM_MBUTTONDOWN:
      case WM_RBUTTONDOWN:
      case WM_LBUTTONDBLCLK:
      case WM_MBUTTONDBLCLK:
      case WM_RBUTTONDBLCLK:
      case WM_LBUTTONUP:
      case WM_MBUTTONUP:
      case WM_RBUTTONUP: {
        const int button = (msg == WM_LBUTTONDOWN || msg == WM_LBUTTONUP || msg == WM_LBUTTONDBLCLK) ? 0
                         : (msg == WM_MBUTTONDOWN || msg == WM_MBUTTONUP || msg == WM_MBUTTONDBLCLK) ? 1 : 2;
        const bool down = msg != WM_LBUTTONUP && msg != WM_MBUTTONUP && msg != WM_RBUTTONUP;
        if (point.y < ToolbarHeightPx(handle)) return 0;
        if (slot->secure_desktop) {
          if (button == 0 && down) owner.ReturnToFullscreen(slot->slot);
          return 0;
        }
        if (slot->minimized) {
          if (down) owner.SendFocus(*slot);
          return 0;
        }
        if (!down && slot->buttons.erase(button) == 0) break;
        if (owner.SendPointer(*slot, point,
                              {{V("kind"), V("click")},
                               {V("button"), EncodableValue(button)},
                               {V("down"), EncodableValue(down)}},
                              down) &&
            down) {
          slot->buttons.insert(button);
          ::SetCapture(handle);
        }
        if (!down && slot->buttons.empty() && ::GetCapture() == handle) ::ReleaseCapture();
        return 0;
      }
    }
    return ::DefWindowProcW(handle, msg, wp, lp);
  }

  HWND main_window_ = nullptr;
  std::mutex mutex_;
  struct PendingPacket {
    uint32_t epoch = 0;
    std::vector<uint8_t> data;
  };
  std::array<PendingPacket, kMaxWindowSlots> pending_packets_;
  std::array<std::unique_ptr<Slot>, kMaxWindowSlots> slots_;
  std::atomic<bool> can_control_{false};
  std::atomic<bool> smooth_{false};
  InputFn input_;
  CommandFn command_;
  EventFn event_;

  // Reader-thread-only state (created and destroyed under reader COM init).
  std::array<std::unique_ptr<VideoDecoder>, kMaxWindowSlots> decoders_;
  std::array<std::shared_ptr<VideoSurfaces>, kMaxWindowSlots> decoder_surfaces_;
  std::array<std::shared_ptr<PictureOutput>, kMaxWindowSlots> decoder_outputs_;
  std::array<uint32_t, kMaxWindowSlots> decoder_epochs_{};
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_WINDOW_VIEWER_H_
