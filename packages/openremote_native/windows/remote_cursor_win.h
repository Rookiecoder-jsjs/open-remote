// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_CURSOR_WIN_H_
#define OPENREMOTE_NATIVE_REMOTE_CURSOR_WIN_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <wincrypt.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include "remote_cursor_codec.h"

namespace openremote_native {

// Decodes PNG cursor snapshots into DPI-scaled Win32 HCURSOR handles with LRU eviction.
class RemoteCursorCache {
 public:
  RemoteCursorCache() = default;
  ~RemoteCursorCache() { Clear(); }
  RemoteCursorCache(const RemoteCursorCache&) = delete;
  RemoteCursorCache& operator=(const RemoteCursorCache&) = delete;

  void Clear() {
    for (auto& e : entries_) {
      if (e.cursor) ::DestroyIcon(e.cursor);
    }
    entries_.clear();
  }

  HCURSOR GetOrCreate(const uint8_t* png, size_t len, double logical_w, double logical_h,
                      double hot_x, double hot_y, UINT dpi) {
    if (!png || len == 0 || len > 16384) return nullptr;
    const double scale = dpi > 0 ? static_cast<double>(dpi) / 96.0 : 1.0;
    const int key_dpi = dpi ? static_cast<int>(dpi) : 96;
    const int key_w = static_cast<int>(std::lround(logical_w * 10.0));
    const int key_h = static_cast<int>(std::lround(logical_h * 10.0));
    const int key_hx = static_cast<int>(std::lround(hot_x * 1000.0));
    const int key_hy = static_cast<int>(std::lround(hot_y * 1000.0));

    for (size_t i = 0; i < entries_.size(); ++i) {
      auto& e = entries_[i];
      if (e.dpi == key_dpi && e.key_w == key_w && e.key_h == key_h &&
          e.key_hx == key_hx && e.key_hy == key_hy &&
          e.png.size() == len && std::memcmp(e.png.data(), png, len) == 0) {
        Entry hit = std::move(e);
        entries_.erase(entries_.begin() + static_cast<ptrdiff_t>(i));
        entries_.push_back(std::move(hit));
        return entries_.back().cursor;
      }
    }

    HCURSOR created = BuildCursor(png, len, logical_w, logical_h, hot_x, hot_y, scale);
    if (!created) return nullptr;
    Entry entry;
    entry.png.assign(png, png + len);
    entry.dpi = key_dpi;
    entry.key_w = key_w;
    entry.key_h = key_h;
    entry.key_hx = key_hx;
    entry.key_hy = key_hy;
    entry.cursor = created;
    entries_.push_back(std::move(entry));
    if (entries_.size() > kMaxEntries) {
      if (entries_.front().cursor) ::DestroyIcon(entries_.front().cursor);
      entries_.erase(entries_.begin());
    }
    return created;
  }

  HCURSOR GetOrCreateBase64(const std::string& b64, double logical_w, double logical_h,
                            double hot_x, double hot_y, UINT dpi) {
    if (b64.empty() || b64.size() > 12000) return nullptr;
    DWORD out_len = 0;
    if (!::CryptStringToBinaryA(b64.data(), static_cast<DWORD>(b64.size()),
                                CRYPT_STRING_BASE64, nullptr, &out_len, nullptr, nullptr) ||
        out_len == 0 || out_len > 16384) {
      return nullptr;
    }
    std::vector<uint8_t> bytes(out_len);
    if (!::CryptStringToBinaryA(b64.data(), static_cast<DWORD>(b64.size()),
                                CRYPT_STRING_BASE64, bytes.data(), &out_len, nullptr, nullptr)) {
      return nullptr;
    }
    return GetOrCreate(bytes.data(), out_len, logical_w, logical_h, hot_x, hot_y, dpi);
  }

 private:
  static constexpr size_t kMaxEntries = 32;

  struct Entry {
    std::vector<uint8_t> png;
    int dpi = 96;
    int key_w = 0;
    int key_h = 0;
    int key_hx = 0;
    int key_hy = 0;
    HCURSOR cursor = nullptr;
  };

  static HCURSOR BuildCursor(const uint8_t* png, size_t len, double logical_w, double logical_h,
                             double hot_x, double hot_y, double scale) {
    using Microsoft::WRL::ComPtr;
    const HRESULT com_hr = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    struct ComGuard {
      HRESULT hr;
      ~ComGuard() {
        if (SUCCEEDED(hr)) ::CoUninitialize();
      }
    } guard{com_hr};
    if (FAILED(com_hr) && com_hr != RPC_E_CHANGED_MODE) return nullptr;

    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICStream> stream;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    if (FAILED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) ||
        FAILED(factory->CreateStream(&stream)) ||
        FAILED(stream->InitializeFromMemory(const_cast<BYTE*>(png), static_cast<DWORD>(len))) ||
        FAILED(factory->CreateDecoderFromStream(stream.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &decoder)) ||
        FAILED(decoder->GetFrame(0, &frame))) {
      return nullptr;
    }

    UINT src_w = 0, src_h = 0;
    if (FAILED(frame->GetSize(&src_w, &src_h)) || src_w == 0 || src_h == 0 || src_w > 256 || src_h > 256) {
      return nullptr;
    }

    const double base_w = (logical_w >= 8.0 && logical_w <= 96.0)
        ? logical_w
        : (src_w >= 48 ? static_cast<double>(src_w) / 2.0 : static_cast<double>(src_w));
    const double base_h = (logical_h >= 8.0 && logical_h <= 96.0)
        ? logical_h
        : (src_h >= 48 ? static_cast<double>(src_h) / 2.0 : static_cast<double>(src_h));
    const int dst_w = std::clamp(static_cast<int>(std::lround(base_w * scale)), 12, 128);
    const int dst_h = std::clamp(static_cast<int>(std::lround(base_h * scale)), 12, 128);

    // Convert to premultiplied 32bpp PBGRA (what Win32 CreateIconIndirect
    // expects) before scaling to avoid dark alpha-fringing.
    ComPtr<IWICFormatConverter> premul;
    if (FAILED(factory->CreateFormatConverter(&premul)) ||
        FAILED(premul->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone,
                                  nullptr, 0.0, WICBitmapPaletteTypeCustom))) {
      return nullptr;
    }

    ComPtr<IWICBitmapSource> source = premul;
    if (static_cast<UINT>(dst_w) != src_w || static_cast<UINT>(dst_h) != src_h) {
      ComPtr<IWICBitmapScaler> scaler;
      if (FAILED(factory->CreateBitmapScaler(&scaler)) ||
          FAILED(scaler->Initialize(premul.Get(), static_cast<UINT>(dst_w), static_cast<UINT>(dst_h),
                                    WICBitmapInterpolationModeFant))) {
        return nullptr;
      }
      source = scaler;
    }

    WICPixelFormatGUID out_fmt{};
    if (FAILED(source->GetPixelFormat(&out_fmt)) || !IsEqualGUID(out_fmt, GUID_WICPixelFormat32bppPBGRA)) {
      ComPtr<IWICFormatConverter> converter;
      if (FAILED(factory->CreateFormatConverter(&converter)) ||
          FAILED(converter->Initialize(source.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone,
                                       nullptr, 0.0, WICBitmapPaletteTypeCustom))) {
        return nullptr;
      }
      source = converter;
    }

    BITMAPV5HEADER bi{};
    bi.bV5Size = sizeof(BITMAPV5HEADER);
    bi.bV5Width = dst_w;
    bi.bV5Height = -dst_h;  // top-down
    bi.bV5Planes = 1;
    bi.bV5BitCount = 32;
    bi.bV5Compression = BI_BITFIELDS;
    bi.bV5RedMask = 0x00FF0000;
    bi.bV5GreenMask = 0x0000FF00;
    bi.bV5BlueMask = 0x000000FF;
    bi.bV5AlphaMask = 0xFF000000;

    void* bits = nullptr;
    HDC screen = ::GetDC(nullptr);
    HBITMAP color = screen
        ? ::CreateDIBSection(screen, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits, nullptr, 0)
        : nullptr;
    if (screen) ::ReleaseDC(nullptr, screen);
    if (!color || !bits) {
      if (color) ::DeleteObject(color);
      return nullptr;
    }

    const UINT stride = static_cast<UINT>(dst_w) * 4;
    if (FAILED(source->CopyPixels(nullptr, stride, stride * static_cast<UINT>(dst_h),
                                  static_cast<BYTE*>(bits)))) {
      ::DeleteObject(color);
      return nullptr;
    }

    // Reject completely transparent cursors (e.g. from older hosts that sent an
    // all-zero-alpha PNG for Win32 XOR IDC_IBEAM); otherwise CreateIconIndirect
    // treats hbmColor as non-alpha and renders a solid black square.
    const auto* pixels = static_cast<const uint8_t*>(bits);
    if (!cursor_codec::HasVisibleAlpha(pixels, static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h))) {
      ::DeleteObject(color);
      return nullptr;
    }

    // Populate an explicit 1-bpp AND mask (1 = transparent, 0 = opaque) with
    // WORD-aligned scanlines instead of leaving CreateBitmap(nullptr) all-zero.
    const auto mask_bits = cursor_codec::BuildAndMask1Bpp(pixels, dst_w, dst_h);
    HBITMAP mask = !mask_bits.empty() ? ::CreateBitmap(dst_w, dst_h, 1, 1, mask_bits.data()) : nullptr;
    if (!mask) {
      ::DeleteObject(color);
      return nullptr;
    }

    ICONINFO ii{};
    ii.fIcon = FALSE;
    ii.xHotspot = static_cast<DWORD>(std::clamp(static_cast<int>(std::lround(hot_x * dst_w)), 0, dst_w - 1));
    ii.yHotspot = static_cast<DWORD>(std::clamp(static_cast<int>(std::lround(hot_y * dst_h)), 0, dst_h - 1));
    ii.hbmMask = mask;
    ii.hbmColor = color;
    HCURSOR cursor = ::CreateIconIndirect(&ii);
    ::DeleteObject(color);
    ::DeleteObject(mask);
    return cursor;
  }

  std::vector<Entry> entries_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_CURSOR_WIN_H_
