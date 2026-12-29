// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once

#include "direct_encoder.h"

#include <cstdio>
#include <memory>

namespace openremote_native::media_internal {

class AmdAmfEncoder final : public DirectEncoder {
 public:
  // nullptr when the adapter is not AMD or its driver refuses any setting.
  // [color]: 0 = 8-bit 4:2:0 (NV12), 2 = 10-bit HDR10 (P010). 4:4:4 (1) is unsupported by AMF.
  static std::unique_ptr<AmdAmfEncoder> Open(ID3D11Device* device, int width, int height, int fps, int bitrate,
                                            bool hevc, FILE* log, uint8_t color = 0);
  ~AmdAmfEncoder() override;

  bool Encode(ID3D11Texture2D* texture, int64_t pts, int64_t duration, bool idr, const Output& output) override;
  bool SetBitrate(int bitrate) override;

 private:
  struct Impl;
  explicit AmdAmfEncoder(std::unique_ptr<Impl> impl);
  std::unique_ptr<Impl> impl_;
};

}  // namespace openremote_native::media_internal
