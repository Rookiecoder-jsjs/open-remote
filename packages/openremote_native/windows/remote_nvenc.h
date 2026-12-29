// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include "direct_encoder.h"

#include <cstdio>
#include <memory>

namespace openremote_native::media_internal {

// Direct NVIDIA NVENC SDK H.264 / H.265 encoder taking D3D11 NV12 textures
// with zero CPU copy. Dynamically loads nvEncodeAPI64.dll at runtime.
class NvencEncoder final : public DirectEncoder {
 public:
  // Returns nullptr when the adapter is not NVIDIA, nvEncodeAPI64.dll is
  // absent/incompatible, or the driver rejects the low-latency configuration.
  // [color]: 0 = 8-bit 4:2:0 (NV12), 1 = 8-bit 4:4:4 (AYUV), 2 = 10-bit HDR10 (P010).
  static std::unique_ptr<NvencEncoder> Open(ID3D11Device* device, int width, int height, int fps, int bitrate,
                                            bool hevc, FILE* log = nullptr, uint8_t color = 0);
  ~NvencEncoder() override;

  bool Encode(ID3D11Texture2D* texture, int64_t pts, int64_t duration, bool idr, const Output& output) override;
  bool SetBitrate(int bitrate) override;
  bool InvalidateRefFrames(uint64_t timestamp) override;

 private:
  struct Impl;
  explicit NvencEncoder(std::unique_ptr<Impl> impl);
  std::unique_ptr<Impl> impl_;
};

}  // namespace openremote_native::media_internal
