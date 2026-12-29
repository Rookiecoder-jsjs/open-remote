// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_host_session.h"
#include "remote_clipboard.h"

#include <wincrypt.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "remote_audio.h"
#include "remote_channel_internal.h"
#include "remote_cursor_codec.h"
#include "remote_desk_link.h"
#include "remote_display.h"
#include "remote_json.h"
#include "remote_media.h"

namespace openremote_native {

using channel_internal::kClipboard;
using channel_internal::OnMain;
using channel_internal::V;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

constexpr size_t kMicrophonePacketBytes = 1275;
constexpr size_t kMicrophonePacketEncoded = (kMicrophonePacketBytes + 2) / 3 * 4;

// Window timers and sessions are both owned by the platform thread.
std::map<UINT_PTR, std::function<void()>> cursor_timers;

void CALLBACK CursorTimerCallback(HWND, UINT, UINT_PTR timer, DWORD) {
  if (auto it = cursor_timers.find(timer); it != cursor_timers.end()) {
    auto tick = it->second;
    tick();
  }
}

std::string EncodeBgraCursorPng(IWICImagingFactory* wic, IWICBitmapSource* src, UINT src_w, UINT src_h) {
  using Microsoft::WRL::ComPtr;
  for (const UINT limit : {64u, 48u, 32u}) {
    ComPtr<IWICBitmapSource> scaled = src;
    UINT w = src_w, h = src_h;
    if (w > limit || h > limit) {
      const double ratio = (std::min)(static_cast<double>(limit) / w, static_cast<double>(limit) / h);
      w = (std::max)(1u, static_cast<UINT>(std::lround(w * ratio)));
      h = (std::max)(1u, static_cast<UINT>(std::lround(h * ratio)));
      ComPtr<IWICBitmapScaler> scaler;
      if (FAILED(wic->CreateBitmapScaler(&scaler)) ||
          FAILED(scaler->Initialize(src, w, h, WICBitmapInterpolationModeFant))) {
        continue;
      }
      scaled = scaler;
    }
    ComPtr<IWICFormatConverter> rgba;
    ComPtr<IStream> stream;
    ComPtr<IWICBitmapEncoder> encoder;
    ComPtr<IWICBitmapFrameEncode> frame;
    if (FAILED(wic->CreateFormatConverter(&rgba)) ||
        FAILED(rgba->Initialize(scaled.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0,
                                WICBitmapPaletteTypeCustom)) ||
        FAILED(::CreateStreamOnHGlobal(nullptr, TRUE, &stream)) ||
        FAILED(wic->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) ||
        FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
        FAILED(encoder->CreateNewFrame(&frame, nullptr)) || FAILED(frame->Initialize(nullptr)) ||
        FAILED(frame->WriteSource(rgba.Get(), nullptr)) || FAILED(frame->Commit()) || FAILED(encoder->Commit())) {
      continue;
    }
    STATSTG stat{};
    if (FAILED(stream->Stat(&stat, STATFLAG_NONAME)) || stat.cbSize.QuadPart <= 0 || stat.cbSize.QuadPart > 5500 ||
        FAILED(stream->Seek({}, STREAM_SEEK_SET, nullptr))) {
      continue;
    }
    std::vector<uint8_t> bytes(static_cast<size_t>(stat.cbSize.QuadPart));
    ULONG read = 0;
    if (FAILED(stream->Read(bytes.data(), static_cast<ULONG>(bytes.size()), &read)) || read != bytes.size()) {
      continue;
    }
    const DWORD flags = CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF;
    DWORD count = 0;
    if (!::CryptBinaryToStringA(bytes.data(), read, flags, nullptr, &count) || count < 2) continue;
    std::string base64(count, '\0');
    if (!::CryptBinaryToStringA(bytes.data(), read, flags, base64.data(), &count)) continue;
    base64.resize(count);
    return base64;
  }
  return {};
}

// Reads top-down 32-bit BGRA pixels from an HBITMAP via GetDIBits.
bool ReadBitmapTopDown32(HBITMAP bitmap, LONG width, LONG height, std::vector<uint32_t>* out) {
  if (!bitmap || !out || width <= 0 || height <= 0) return false;
  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = width;
  bmi.bmiHeader.biHeight = -height;  // top-down
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;
  out->assign(static_cast<size_t>(width) * static_cast<size_t>(height), 0);
  HDC dc = ::GetDC(nullptr);
  const int rows = dc ? ::GetDIBits(dc, bitmap, 0, static_cast<UINT>(height), out->data(), &bmi, DIB_RGB_COLORS) : 0;
  if (dc) ::ReleaseDC(nullptr, dc);
  return rows == height;
}

bool WicBitmapHasVisibleAlpha(IWICImagingFactory* wic, IWICBitmapSource* source) {
  using Microsoft::WRL::ComPtr;
  if (!wic || !source) return false;
  UINT w = 0, h = 0;
  if (FAILED(source->GetSize(&w, &h)) || w == 0 || h == 0 ||
      w > static_cast<UINT>(cursor_codec::kMaxCursorDimension) ||
      h > static_cast<UINT>(cursor_codec::kMaxCursorDimension)) {
    return false;
  }
  ComPtr<IWICFormatConverter> converter;
  if (FAILED(wic->CreateFormatConverter(&converter)) ||
      FAILED(converter->Initialize(source, GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0,
                                   WICBitmapPaletteTypeCustom))) {
    return false;
  }
  const UINT stride = w * 4;
  std::vector<uint8_t> pixels(static_cast<size_t>(stride) * h);
  if (FAILED(converter->CopyPixels(nullptr, stride, static_cast<UINT>(pixels.size()), pixels.data()))) {
    return false;
  }
  return cursor_codec::HasVisibleAlpha(pixels.data(), static_cast<size_t>(w) * h);
}

std::string CaptureCursorPng(HCURSOR cursor, SIZE* dimensions, POINT* hotspot) {
  using Microsoft::WRL::ComPtr;
  ICONINFO info{};
  if (!::GetIconInfo(cursor, &info)) return {};
  struct IconGuard {
    ICONINFO* info;
    ~IconGuard() {
      if (info->hbmColor) ::DeleteObject(info->hbmColor);
      if (info->hbmMask) ::DeleteObject(info->hbmMask);
    }
  } icon_guard{&info};

  BITMAP bitmap{};
  const bool color = info.hbmColor != nullptr;
  const bool have_bitmap = ::GetObject(color ? info.hbmColor : info.hbmMask, sizeof(bitmap), &bitmap) != 0;
  if (!have_bitmap || (!color && (bitmap.bmHeight < 2 || (bitmap.bmHeight % 2) != 0))) return {};
  const LONG width = bitmap.bmWidth;
  const LONG height = color ? bitmap.bmHeight : bitmap.bmHeight / 2;
  if (width <= 0 || height <= 0 || width > cursor_codec::kMaxCursorDimension ||
      height > cursor_codec::kMaxCursorDimension) {
    return {};
  }

  std::vector<uint8_t> rendered_bgra;
  std::vector<uint32_t> color_raw;
  bool use_rendered = false;
  bool color_has_alpha = false;
  if (!color) {
    // Classic 1-bpp monochrome AND/XOR cursor (e.g. Win32 IDC_IBEAM):
    // top half = AND mask, bottom half = XOR mask. Never fall back to
    // CreateBitmapFromHICON which outputs an all-zero-alpha bitmap for XOR strokes.
    std::vector<uint32_t> raw_and_xor;
    if (!ReadBitmapTopDown32(info.hbmMask, width, height * 2, &raw_and_xor) ||
        !cursor_codec::RasterizeMonochromeCursor(raw_and_xor.data(), width, height, &rendered_bgra)) {
      return {};
    }
    use_rendered = true;
  } else {
    if (ReadBitmapTopDown32(info.hbmColor, width, height, &color_raw)) {
      color_has_alpha = cursor_codec::HasVisibleAlpha32(color_raw.data(), color_raw.size());
      if (!color_has_alpha) {
        // Non-alpha / masked-color cursor (hbmColor != NULL, all alpha == 0,
        // e.g. DPI-scaled / accessibility / masked-color IDC_IBEAM): combine
        // hbmColor with the AND plane of hbmMask like WebRTC's cursor capture.
        BITMAP mask_bm{};
        std::vector<uint32_t> mask_raw;
        if (!info.hbmMask || ::GetObject(info.hbmMask, sizeof(mask_bm), &mask_bm) == 0 ||
            mask_bm.bmWidth != width || mask_bm.bmHeight < height ||
            mask_bm.bmHeight > cursor_codec::kMaxCursorDimension * 2 ||
            !ReadBitmapTopDown32(info.hbmMask, width, mask_bm.bmHeight, &mask_raw) ||
            !cursor_codec::RasterizeMaskedColorCursor(color_raw.data(), mask_raw.data(), width, height,
                                                      &rendered_bgra)) {
          return {};
        }
        use_rendered = true;
      }
    }
  }

  const HRESULT com_result = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  struct Apartment {
    HRESULT status;
    ~Apartment() { if (SUCCEEDED(status)) ::CoUninitialize(); }
  } apartment{com_result};
  if (FAILED(com_result) && com_result != RPC_E_CHANGED_MODE) return {};
  ComPtr<IWICImagingFactory> wic;
  ComPtr<IWICBitmap> image;
  if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&wic)))) {
    return {};
  }
  if (use_rendered) {
    if (FAILED(wic->CreateBitmapFromMemory(static_cast<UINT>(width), static_cast<UINT>(height),
                                           GUID_WICPixelFormat32bppBGRA, static_cast<UINT>(width) * 4,
                                           static_cast<UINT>(rendered_bgra.size()), rendered_bgra.data(), &image))) {
      return {};
    }
  } else {
    const bool wic_ok = SUCCEEDED(wic->CreateBitmapFromHICON(cursor, &image)) &&
                        WicBitmapHasVisibleAlpha(wic.Get(), image.Get());
    if (!wic_ok) {
      image.Reset();
      if (!color_has_alpha ||
          FAILED(wic->CreateBitmapFromMemory(static_cast<UINT>(width), static_cast<UINT>(height),
                                             GUID_WICPixelFormat32bppBGRA, static_cast<UINT>(width) * 4,
                                             static_cast<UINT>(color_raw.size() * 4),
                                             reinterpret_cast<BYTE*>(color_raw.data()), &image))) {
        return {};
      }
    }
  }
  std::string base64 = EncodeBgraCursorPng(wic.Get(), image.Get(), static_cast<UINT>(width), static_cast<UINT>(height));
  if (base64.empty()) return {};
  *dimensions = {width, height};
  *hotspot = {static_cast<LONG>(info.xHotspot), static_cast<LONG>(info.yHotspot)};
  return base64;
}

}  // namespace

void HostSession::ReceiveMicrophone(const std::string& kind, const EncodableMap& event) {
  if (!microphone_allowed_) return;
  const auto* value = json::Field(event, "epoch");
  if (!value) return;
  const auto* int32 = std::get_if<int32_t>(value);
  const auto* int64 = std::get_if<int64_t>(value);
  const int64_t number = int32 ? *int32 : int64 ? *int64 : 0;
  if (number <= 0 || number > UINT32_MAX) return;
  const auto epoch = static_cast<uint32_t>(number);

  if (kind == "microphone-start") {
    StartMicrophone(epoch, json::Bool(event, "installDriver"));
    return;
  }
  if (epoch != microphone_epoch_) return;
  if (kind == "microphone-stop") {
    StopMicrophone();
    return;
  }
  if (!microphone_) return;
  const auto encoded = json::Str(event, "packet");
  if (encoded.empty() || encoded.size() > kMicrophonePacketEncoded) return;
  std::array<uint8_t, kMicrophonePacketBytes> packet;
  DWORD bytes = static_cast<DWORD>(packet.size());
  if (::CryptStringToBinaryA(encoded.data(), static_cast<DWORD>(encoded.size()),
                             CRYPT_STRING_BASE64 | CRYPT_STRING_STRICT, packet.data(), &bytes, nullptr, nullptr)) {
    microphone_->Decode(packet.data(), bytes);
  }
}

void HostSession::StartMicrophone(uint32_t epoch, bool install_driver) {
  StopMicrophone();
  microphone_epoch_ = epoch;
  microphone_ = std::make_unique<RemoteAudioPlayer>([weak = weak_from_this(), epoch, install_driver](auto status) {
    OnMain([weak, epoch, install_driver, status] {
      const auto self = weak.lock();
      if (!self || self->closed_ || self->microphone_epoch_ != epoch) return;
      using Status = RemoteAudioPlayer::MicrophoneStatus;
      if (status == Status::kMissing && install_driver) {
        self->microphone_.reset();
        self->writer_->FrameJson({{V("kind"), V("microphone-setup")}, {V("stage"), V("download")},
                                  {V("epoch"), EncodableValue(static_cast<int64_t>(epoch))}});
        channel_internal::InstallVirtualMicrophone([weak, epoch](const char* error) {
          const auto session = weak.lock();
          if (!session || session->closed_ || session->microphone_epoch_ != epoch) return;
          if (error) session->ReportMicrophone(epoch, error);
          else session->StartMicrophone(epoch, false);
        }, {}, [weak, epoch] {
          const auto session = weak.lock();
          if (!session || session->closed_ || session->microphone_epoch_ != epoch) return;
          session->writer_->FrameJson({{V("kind"), V("microphone-setup")}, {V("stage"), V("install")},
                                       {V("epoch"), EncodableValue(static_cast<int64_t>(epoch))}});
        });
        return;
      }
      switch (status) {
        case Status::kReady: self->ReportMicrophone(epoch, nullptr); break;
        case Status::kMissing: {
          const auto issue = VirtualMicrophoneIssue();
          self->ReportMicrophone(epoch, issue ? issue : "windows-virtual-device-failed");
          break;
        }
        case Status::kDefaultOutput: self->ReportMicrophone(epoch, "windows-virtual-device-default-output"); break;
        case Status::kFailed: self->ReportMicrophone(epoch, "windows-virtual-device-failed"); break;
      }
    });
  });
}

void HostSession::ReportMicrophone(uint32_t epoch, const char* error) {
  EncodableMap result{{V("kind"), V(error ? "microphone-error" : "microphone-ready")},
                      {V("epoch"), EncodableValue(static_cast<int64_t>(epoch))}};
  if (error) {
    StopMicrophone();
    if (std::string(error).rfind("mic-", 0) == 0) {
      result[V("error")] = V("virtual-device-install-failed");
      if (std::string(error) != "mic-local-file") result[V("detail")] = V(error);
    } else {
      result[V("error")] = V(error);
    }
  }
  writer_->FrameJson(result);
}

void HostSession::StopMicrophone() {
  microphone_epoch_ = 0;
  microphone_.reset();
}

void HostSession::PrepareCodec(const EncodableMap& event) {
  const auto id = json::Str(event, "id");
  const auto codec = json::Str(event, "codec");
  if (id.empty() || (codec != "av1" && codec != "h265" && codec != "h264" && codec != "h265-444" && codec != "h265-hdr") || changing_display_) {
    writer_->FrameJson({{V("kind"), V("codec-prepare-failed")}, {V("id"), EncodableValue(id)},
                        {V("codec"), EncodableValue(codec)}});
    return;
  }
  const auto requested = json::Num(event, "bitrate");
  if (requested >= kMinVideoBitrate && requested <= kMaxVideoBitrate) {
    bitrate_ = static_cast<int>(requested);
  }
  codec_change_event_ = event;
  if (stopping_for_codec_) return;
  if (streamer_) {
    stopping_for_codec_ = true;
    StopCapture(0, [this] {
      stopping_for_codec_ = false;
      StartCodecChange();
    });
    return;
  }
  StartCodecChange();
}

void HostSession::StartCodecChange() {
  if (codec_change_event_.empty()) return;
  const auto id = json::Str(codec_change_event_, "id");
  const auto codec = json::Str(codec_change_event_, "codec");
  format_.hevc = codec == "h265" || codec == "h265-444" || codec == "h265-hdr";
  format_.av1 = codec == "av1";
  format_.encoder = json::Str(codec_change_event_, "backend");
  format_.color = codec == "h265-444" ? 1 : codec == "h265-hdr" ? 2 : 0;
  std::weak_ptr<HostSession> weak = shared_from_this();
  Capture(
      [weak, id, codec](int, int) {
        const auto self = weak.lock();
        if (!self || json::Str(self->codec_change_event_, "id") != id) return;
        self->writer_->FrameJson({{V("kind"), V("codec-prepared")}, {V("id"), EncodableValue(id)},
                                  {V("codec"), EncodableValue(codec)},
                                  {V("encoder"), EncodableValue(self->streamer_->encoder_name())},
                                  {V("capture"), EncodableValue(self->streamer_->capture_name())}});
        self->streamer_->RequestKeyframe();
      },
      [weak, id, codec](const std::string& error) {
        const auto self = weak.lock();
        if (!self) return;
        if (self->codec_change_event_.empty()) {
          if (codec == "h265-444" || codec == "h265-hdr") {
            self->writer_->FrameJson({{V("kind"), V("color-lost")}, {V("codec"), EncodableValue(codec)},
                                      {V("error"), EncodableValue(error)}});
          } else {
            self->Finish(error);
          }
        } else if (json::Str(self->codec_change_event_, "id") == id) {
          self->writer_->FrameJson({{V("kind"), V("codec-prepare-failed")}, {V("id"), EncodableValue(id)},
                                    {V("codec"), EncodableValue(codec)}, {V("error"), EncodableValue(error)}});
        }
      });
}

void HostSession::ChangeFormat(const EncodableMap& event, bool allow_cadence) {
  const std::string id = json::Str(event, "id");
  if (id.empty() || !streamer_ || changing_display_ || !json::Has(event, "limitWidth") || !json::Has(event, "limitHeight") ||
      !json::Has(event, "fps")) {
    return;
  }
  const bool automatic = json::Bool(event, "automaticFormat");
  const CaptureFormat previous = format_;
  const int width = static_cast<int>(json::Num(event, "limitWidth"));
  const int height = static_cast<int>(json::Num(event, "limitHeight"));
  const int fps = static_cast<int>(json::Num(event, "fps"));
  // A high-rate UHD request can exceed the encoder's hardware capabilities.
  const bool native_pixels = json::Bool(event, "nativePixels") && format_.hevc && !format_.color && !format_.av1;
  const bool restore_on_failure = automatic || native_pixels || previous.native_pixels ||
      ((std::max)(width, height) >= 3840 && (std::min)(width, height) >= 2160 && fps >= 120);
  std::weak_ptr<HostSession> weak = shared_from_this();
  if (allow_cadence && automatic && width == previous.limit_width && height == previous.limit_height &&
      streamer_->SupportsVideoCadence()) {
    const auto generation = generation_;
    streamer_->SetVideoCadence(fps, [weak, event, id, fps, generation](bool applied) {
      OnMain([weak, event, id, fps, generation, applied] {
        auto self = weak.lock();
        if (!self || self->closed_ || self->generation_ != generation) return;
        if (!applied) {
          self->ChangeFormat(event, false);
          return;
        }
        self->format_.fps = fps;
        auto state = self->FormatState("video-format-applied", self->size_.first, self->size_.second);
        state[V("id")] = EncodableValue(id);
        state[V("liveCadence")] = EncodableValue(true);
        self->writer_->FrameJson(state);
      });
    });
    return;
  }
  format_.native_pixels = native_pixels;
  format_.limit_width = width;
  format_.limit_height = height;
  format_.fps = fps;
  StopCapture(0, [weak, id, previous, restore_on_failure] {
    auto self = weak.lock();
    if (!self) return;
    self->Capture(
        [weak, id](int width, int height) {
          auto self = weak.lock();
          if (!self) return;
          auto state = self->FormatState("video-format-applied", width, height);
          state[V("id")] = EncodableValue(id);
          self->writer_->FrameJson(state);
        },
        [weak, id, previous, restore_on_failure](const std::string& error) {
          auto self = weak.lock();
          if (!self) return;
          self->format_ = previous;
          const auto fatal = [weak, id](const std::string& message) {
            auto self = weak.lock();
            if (!self) return;
            self->writer_->FrameJson({{V("kind"), V("video-format-applied")},
                                    {V("id"), EncodableValue(id)},
                                    {V("error"), EncodableValue(message)},
                                      {V("fatal"), EncodableValue(true)}});
            self->Finish(message);
          };
          if (!restore_on_failure) {
            fatal(error);
            return;
          }
          self->StopCapture(0, [weak, id, error, fatal] {
            auto self = weak.lock();
            if (!self) return;
            self->Capture([weak, id, error](int width, int height) {
              auto self = weak.lock();
              if (!self) return;
              auto state = self->FormatState("video-format-applied", width, height);
              state[V("id")] = EncodableValue(id);
              state[V("error")] = EncodableValue(error);
              self->writer_->FrameJson(state);
            }, fatal);
          });
        });
  });
}

void HostSession::ChangeMode(const EncodableMap& event) {
  const std::string id = json::Str(event, "id");
  const std::string mode = json::Str(event, "mode");
  if (id.empty() || mode.empty()) return;
  const auto reject = [&](const std::string& error) {
    writer_->FrameJson({{V("kind"), V("mode-error")},
                        {V("id"), EncodableValue(id)},
                        {V("error"), EncodableValue(error)}});
  };
  const auto screen = virtual_display::FindScreen(format_.display);
  if (!streamer_ || changing_display_ || !screen) {
    reject("Display mode is unavailable while the screen is changing");
    return;
  }
  const auto device = screen->device;
  const std::string previous = display_modes::Current(device, true);
  if (!display_modes::Apply(mode, device)) {
    reject("Windows could not apply the requested display mode");
    return;
  }
  std::weak_ptr<HostSession> weak = shared_from_this();
  // Let the screen settle into its new mode.
  StopCapture(700, [weak, id, previous, device] {
    auto self = weak.lock();
    if (!self) return;
    self->Capture(
        [weak, id](int width, int height) {
          auto self = weak.lock();
          if (!self) return;
          self->AnnounceDisplays();
          EncodableMap reply{{V("kind"), V("mode-applied")},
                             {V("id"), EncodableValue(id)},
                             {V("width"), EncodableValue(width)},
                             {V("height"), EncodableValue(height)}};
          if (self->streamer_) {
            if (const auto encoder = self->streamer_->encoder_name(); !encoder.empty()) {
              reply[V("encoder")] = EncodableValue(encoder);
            }
            if (const auto capture = self->streamer_->capture_name(); !capture.empty()) {
              reply[V("capture")] = EncodableValue(capture);
            }
          }
          for (auto& [k, v] : self->ModeState()) reply[k] = v;
          self->writer_->FrameJson(reply);
        },
        [weak, id, previous, device](const std::string& error) {
          auto self = weak.lock();
          if (!self) return;
          display_modes::Apply(previous, device);
          self->writer_->FrameJson(
              {{V("kind"), V("mode-error")}, {V("id"), EncodableValue(id)}, {V("error"), EncodableValue(error)}});
          self->Finish(error);
        });
  });
}

void HostSession::Clipboard(const EncodableMap& message) {
  const std::string action = json::Str(message, "action");
  EncodableMap reply;
  if (action == "read") {
    const std::string text = remote_clipboard::ReadText();
    if (!text.empty() && text.size() <= 4096) {
      reply = {{V("action"), V("text")}, {V("text"), EncodableValue(text)}};
    } else {
      reply = {{V("action"), V("unavailable")}};
    }
  } else if (action == "write") {
    const std::string text = json::Str(message, "text");
    if (text.size() > 4096) return;
    reply = {{V("action"), V(remote_clipboard::WriteText(text) ? "written" : "unavailable")}};
  } else {
    return;
  }
  const std::string body = json::Stringify(EncodableValue(reply));
  writer_->Frame(kClipboard, reinterpret_cast<const uint8_t*>(body.data()), body.size());
}

void HostSession::StartCursorStream() {
  if (cursor_timer_) return;
  cursor_timer_ = ::SetTimer(nullptr, 0, 33, CursorTimerCallback);
  if (!cursor_timer_) return;
  cursor_timers[cursor_timer_] = [weak = weak_from_this()] {
    if (const auto self = weak.lock()) self->SendCursorState();
  };
}

void HostSession::StopCursorStream() {
  if (cursor_timer_) {
    ::KillTimer(nullptr, cursor_timer_);
    cursor_timers.erase(cursor_timer_);
    cursor_timer_ = 0;
  }
  if (cursor_overlay_active_ && streamer_) streamer_->SetShowsCursor(remote_cursor_);
  cursor_overlay_active_ = false;
  cursor_shape_ = nullptr;
  cursor_png_.clear();
  last_cursor_state_.clear();
}

void HostSession::SendCursorState() {
  RECT bounds{};
  CURSORINFO cursor{sizeof(CURSORINFO)};
  // The SYSTEM worker continues to handle its own cursor on the secure desktop.
  const bool sampled = streamer_ && !changing_display_ &&
      (!desk_ || InputDesktopName() == "Default") &&
      virtual_display::Bounds(format_.display, &bounds, nullptr) &&
      bounds.right > bounds.left && bounds.bottom > bounds.top && ::GetCursorInfo(&cursor);
  const bool visible = sampled && (cursor.flags & CURSOR_SHOWING) && ::PtInRect(&bounds, cursor.ptScreenPos);
  if (sampled && cursor.hCursor && cursor.hCursor != cursor_shape_) {
    cursor_shape_ = cursor.hCursor;
    cursor_png_ = CaptureCursorPng(cursor.hCursor, &cursor_size_, &cursor_hotspot_);
  }
  const bool has_shape = sampled && !cursor_png_.empty();
  const bool available = sampled && (!visible || has_shape);
  if (available != cursor_overlay_active_) {
    cursor_overlay_active_ = available;
    if (streamer_) streamer_->SetShowsCursor(remote_cursor_ && !available);
  }
  const bool showing = available && visible;
  EncodableMap state{{V("available"), EncodableValue(available)}, {V("visible"), EncodableValue(showing)}};
  if (showing) {
    const double width = bounds.right - bounds.left, height = bounds.bottom - bounds.top;
    state[V("x")] = EncodableValue((cursor.ptScreenPos.x - bounds.left) / width);
    state[V("y")] = EncodableValue((cursor.ptScreenPos.y - bounds.top) / height);
  }
  if (has_shape) {
    const double width = bounds.right - bounds.left, height = bounds.bottom - bounds.top;
    const UINT sys_dpi = ::GetDpiForSystem();
    const double host_scale = sys_dpi > 0 ? static_cast<double>(sys_dpi) / 96.0 : 1.0;
    state[V("width")] = EncodableValue(cursor_size_.cx / width);
    state[V("height")] = EncodableValue(cursor_size_.cy / height);
    state[V("logicalWidth")] = EncodableValue(cursor_size_.cx / host_scale);
    state[V("logicalHeight")] = EncodableValue(cursor_size_.cy / host_scale);
    state[V("hotX")] = EncodableValue(std::clamp(static_cast<double>(cursor_hotspot_.x) / cursor_size_.cx, 0.0, 1.0));
    state[V("hotY")] = EncodableValue(std::clamp(static_cast<double>(cursor_hotspot_.y) / cursor_size_.cy, 0.0, 1.0));
    state[V("png")] = EncodableValue(cursor_png_);
  }
  auto body = json::Stringify(EncodableValue(EncodableMap{
      {V("kind"), V("cursor-state")}, {V("cursor"), EncodableValue(std::move(state))}}));
  const auto now = std::chrono::steady_clock::now();
  if (body == last_cursor_state_ && now - last_cursor_sent_ < std::chrono::milliseconds(500)) return;
  last_cursor_sent_ = now;
  last_cursor_state_ = body;
  if (writer_) writer_->Frame(channel_internal::kCommand, reinterpret_cast<const uint8_t*>(body.data()), body.size());
}

}  // namespace openremote_native
