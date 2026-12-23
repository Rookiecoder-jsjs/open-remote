// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include <cstddef>
#include <cstdint>

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#include <immintrin.h>
#endif

namespace openremote_linux::nv12 {

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
// Keep the ISA local to this function group. A generic binary must also run on
// systems where the CPU or kernel cannot save AVX-512 state.
#define OR_AVX512 __attribute__((target("avx512f,avx512bw")))

OR_AVX512 inline __m512i Mix(__m512i b, __m512i g, __m512i r,
                            __m512i kb, __m512i kg, __m512i kr, int offset) {
  return _mm512_add_epi32(
      _mm512_add_epi32(_mm512_mullo_epi32(b, kb), _mm512_mullo_epi32(g, kg)),
      _mm512_add_epi32(_mm512_mullo_epi32(r, kr), _mm512_set1_epi32(offset)));
}

// Adjacent lanes carry the same 2x2 box sum, one for U and one for V.
OR_AVX512 inline __m512i SumBox(__m512i a, __m512i b) {
  const auto s = _mm512_add_epi32(a, b);
  return _mm512_add_epi32(s, _mm512_maskz_shuffle_epi32(0xffff, s, _MM_PERM_CDAB));
}

OR_AVX512 inline __m512i UV(int u, int v) {
  return _mm512_mask_blend_epi32(0xaaaa, _mm512_set1_epi32(u), _mm512_set1_epi32(v));
}

OR_AVX512 inline void ConvertBlocks(const uint8_t* src, int pitch, int width, int height,
                                    uint8_t* y, int y_pitch, uint8_t* uv, int uv_pitch) {
  // Full range BGRX -> limited range BT.709 NV12. Coefficients are Q16.
  // Chroma divides by four after summation, with a single rounding step.
  const auto mask = _mm512_set1_epi32(255);
  for (int row = 0; row < height; row += 2) {
    const auto* in = src + std::ptrdiff_t(row) * pitch;
    auto* out = y + std::ptrdiff_t(row) * y_pitch;
    auto* chroma = uv + std::ptrdiff_t(row / 2) * uv_pitch;
    for (int x = 0; x < width; x += 16) {
      __m512i b[2], g[2], r[2];
      for (int t = 0; t < 2; ++t) {
        const auto px = _mm512_loadu_si512(in + t * pitch + 4 * x);
        b[t] = _mm512_and_si512(px, mask);
        g[t] = _mm512_and_si512(_mm512_maskz_srli_epi32(0xffff, px, 8), mask);
        r[t] = _mm512_and_si512(_mm512_maskz_srli_epi32(0xffff, px, 16), mask);
        const auto lum = Mix(b[t], g[t], r[t], _mm512_set1_epi32(4064),
                             _mm512_set1_epi32(40254), _mm512_set1_epi32(11966),
                             (16 << 16) + (1 << 15));
        _mm_storeu_si128(reinterpret_cast<__m128i*>(out + t * y_pitch + x),
            _mm512_maskz_cvtusepi32_epi8(0xffff, _mm512_maskz_srli_epi32(0xffff, lum, 16)));
      }
      const auto pair = Mix(SumBox(b[0], b[1]), SumBox(g[0], g[1]), SumBox(r[0], r[1]),
                            UV(28784, -2639), UV(-22189, -26145), UV(-6596, 28784),
                            (128 << 18) + (1 << 17));
      _mm_storeu_si128(reinterpret_cast<__m128i*>(chroma + x),
          _mm512_maskz_cvtusepi32_epi8(0xffff, _mm512_maskz_srli_epi32(0xffff, pair, 18)));
    }
  }
}
#undef OR_AVX512
#endif

inline bool Available() {
#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
  return __builtin_cpu_supports("avx512f") && __builtin_cpu_supports("avx512bw");
#else
  return false;
#endif
}

// Caller falls back to swscale for scaling, unaligned widths or other CPUs.
inline bool Convert(const uint8_t* src, int pitch, int width, int height,
                    uint8_t* y, int y_pitch, uint8_t* uv, int uv_pitch) {
#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
  if (!Available() || !src || !y || !uv || width <= 0 || width % 16 ||
      height <= 0 || height % 2 || y_pitch < width || uv_pitch < width ||
      (pitch > -4LL * width && pitch < 4LL * width)) return false;
  ConvertBlocks(src, pitch, width, height, y, y_pitch, uv, uv_pitch);
  return true;
#else
  return false;
#endif
}

}  // namespace openremote_linux::nv12
