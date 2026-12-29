// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_CURSOR_CODEC_H_
#define OPENREMOTE_NATIVE_REMOTE_CURSOR_CODEC_H_

#include <cstddef>
#include <cstdint>
#include <vector>

namespace openremote_native {
namespace cursor_codec {

constexpr int kMaxCursorDimension = 256;

inline bool HasVisibleAlpha(const uint8_t* bgra, size_t pixel_count) {
  if (!bgra || pixel_count == 0) return false;
  for (size_t i = 0; i < pixel_count; ++i) {
    if (bgra[i * 4 + 3] != 0) return true;
  }
  return false;
}

inline bool HasVisibleAlpha32(const uint32_t* bgra, size_t pixel_count) {
  if (!bgra || pixel_count == 0) return false;
  for (size_t i = 0; i < pixel_count; ++i) {
    if ((bgra[i] & 0xFF000000u) != 0) return true;
  }
  return false;
}

// Adds a subtle 1px white outline around transparent neighbors of screen-invert
// (XOR) pixels so cursors like Win32 IDC_IBEAM remain legible on dark themes.
inline void AddInvertHalo(uint8_t* bgra, const uint8_t* invert_mask, int width, int height) {
  if (!bgra || !invert_mask || width <= 0 || height <= 0) return;
  for (int y = 0; y < height; ++y) {
    for (int x = 0; x < width; ++x) {
      const size_t idx = static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x);
      if (bgra[idx * 4 + 3] != 0) continue;
      bool near_invert = false;
      for (int dy = -1; dy <= 1 && !near_invert; ++dy) {
        for (int dx = -1; dx <= 1 && !near_invert; ++dx) {
          const int nx = x + dx;
          const int ny = y + dy;
          if (nx >= 0 && nx < width && ny >= 0 && ny < height &&
              invert_mask[static_cast<size_t>(ny) * static_cast<size_t>(width) + static_cast<size_t>(nx)]) {
            near_invert = true;
          }
        }
      }
      if (near_invert) {
        uint8_t* dst = bgra + idx * 4;
        dst[0] = 255;
        dst[1] = 255;
        dst[2] = 255;
        dst[3] = 235;
      }
    }
  }
}

// Rasterizes a monochrome AND/XOR cursor (hbmColor == NULL, e.g. classic Win32
// IDC_IBEAM) from a top-down 32-bit DIB read of the double-height hbmMask
// (top half = AND mask, bottom half = XOR mask) into straight 32bpp BGRA.
// Returns false when no visible pixels exist (e.g. an all-transparent cursor).
inline bool RasterizeMonochromeCursor(const uint32_t* raw_and_xor, int width, int height,
                                      std::vector<uint8_t>* bgra) {
  if (!raw_and_xor || !bgra || width <= 0 || height <= 0 ||
      width > kMaxCursorDimension || height > kMaxCursorDimension) {
    return false;
  }
  const size_t pixel_count = static_cast<size_t>(width) * static_cast<size_t>(height);
  bgra->assign(pixel_count * 4, 0);
  std::vector<uint8_t> invert_mask(pixel_count, 0);
  bool has_visible = false;
  bool has_invert = false;
  for (size_t idx = 0; idx < pixel_count; ++idx) {
    const bool and_bit = (raw_and_xor[idx] & 0x00FFFFFFu) != 0;
    const bool xor_bit = (raw_and_xor[idx + pixel_count] & 0x00FFFFFFu) != 0;
    uint8_t* dst = bgra->data() + idx * 4;
    if (!and_bit && !xor_bit) {
      // Opaque black
      dst[0] = 0;
      dst[1] = 0;
      dst[2] = 0;
      dst[3] = 255;
      has_visible = true;
    } else if (!and_bit && xor_bit) {
      // Opaque white
      dst[0] = 255;
      dst[1] = 255;
      dst[2] = 255;
      dst[3] = 255;
      has_visible = true;
    } else if (and_bit && xor_bit) {
      // Screen-invert (I-beam / crosshair): draw dark core, halo added below.
      dst[0] = 24;
      dst[1] = 24;
      dst[2] = 28;
      dst[3] = 255;
      invert_mask[idx] = 1;
      has_visible = true;
      has_invert = true;
    }
  }
  if (!has_visible) return false;
  if (has_invert) AddInvertHalo(bgra->data(), invert_mask.data(), width, height);
  return true;
}

// Rasterizes a non-alpha / masked-color cursor (hbmColor != NULL with all alpha
// bytes == 0, paired with hbmMask AND plane) into straight 32bpp BGRA.
// Matches WebRTC's CreateMouseCursorFromHCursor masked-color handling:
//   AND=0           -> opaque RGB from hbmColor
//   AND=1, RGB==0   -> transparent
//   AND=1, RGB!=0   -> screen-invert (XOR): dark stroke + 1px white halo
// Returns false when no visible pixels exist.
inline bool RasterizeMaskedColorCursor(const uint32_t* color_bgra, const uint32_t* and_mask,
                                       int width, int height, std::vector<uint8_t>* bgra) {
  if (!color_bgra || !and_mask || !bgra || width <= 0 || height <= 0 ||
      width > kMaxCursorDimension || height > kMaxCursorDimension) {
    return false;
  }
  const size_t pixel_count = static_cast<size_t>(width) * static_cast<size_t>(height);
  bgra->assign(pixel_count * 4, 0);
  std::vector<uint8_t> invert_mask(pixel_count, 0);
  bool has_visible = false;
  bool has_invert = false;
  for (size_t idx = 0; idx < pixel_count; ++idx) {
    const bool and_bit = (and_mask[idx] & 0x00FFFFFFu) != 0;
    const uint32_t px = color_bgra[idx];
    const uint32_t rgb = px & 0x00FFFFFFu;
    uint8_t* dst = bgra->data() + idx * 4;
    if (!and_bit) {
      dst[0] = static_cast<uint8_t>(px & 0xFFu);
      dst[1] = static_cast<uint8_t>((px >> 8) & 0xFFu);
      dst[2] = static_cast<uint8_t>((px >> 16) & 0xFFu);
      dst[3] = 255;
      has_visible = true;
    } else if (rgb != 0) {
      dst[0] = 24;
      dst[1] = 24;
      dst[2] = 28;
      dst[3] = 255;
      invert_mask[idx] = 1;
      has_visible = true;
      has_invert = true;
    }
  }
  if (!has_visible) return false;
  if (has_invert) AddInvertHalo(bgra->data(), invert_mask.data(), width, height);
  return true;
}

// Win32 CreateBitmap(w, h, 1, 1, bits) requires WORD (2-byte) aligned scanlines.
inline size_t MaskRowStride1BppWordAligned(int width) {
  if (width <= 0) return 0;
  return static_cast<size_t>((width + 15) / 16) * 2;
}

// Builds a top-down, MSB-first, WORD-aligned 1-bpp Win32 AND mask from 32bpp
// BGRA/PBGRA pixels: bit 1 = transparent (alpha == 0), bit 0 = opaque (alpha > 0).
inline std::vector<uint8_t> BuildAndMask1Bpp(const uint8_t* bgra, int width, int height) {
  if (!bgra || width <= 0 || height <= 0 ||
      width > kMaxCursorDimension || height > kMaxCursorDimension) {
    return {};
  }
  const size_t stride = MaskRowStride1BppWordAligned(width);
  std::vector<uint8_t> mask(stride * static_cast<size_t>(height), 0);
  for (int y = 0; y < height; ++y) {
    uint8_t* row = mask.data() + static_cast<size_t>(y) * stride;
    for (int x = 0; x < width; ++x) {
      const size_t idx = static_cast<size_t>(y) * static_cast<size_t>(width) + static_cast<size_t>(x);
      if (bgra[idx * 4 + 3] == 0) {
        row[static_cast<size_t>(x) >> 3] |= static_cast<uint8_t>(0x80u >> (x & 7));
      }
    }
  }
  return mask;
}

}  // namespace cursor_codec
}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_CURSOR_CODEC_H_
