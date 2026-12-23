// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#pragma once
#include "linux_ffmpeg.h"
#include <algorithm>
#include <x265.h>
#include <dlfcn.h>
#include <cstdint>
#include <vector>

namespace openremote_linux {

// Local, optional software path. No x265 dependency for normal hardware or
// packaged builds. Resolve only the ABI against which we compiled.
class Software444 {
  void* lib = nullptr;
  const x265_api* api = nullptr;
  x265_param* cfg = nullptr;
  x265_encoder* encoder = nullptr;
  std::vector<uint8_t> packet;
 public:
  ~Software444() {
    if (encoder) api->encoder_close(encoder);
    if (cfg) api->param_free(cfg);
    if (lib) dlclose(lib);
  }
  bool Open(int w, int h, int fps, int bitrate) {
    if (w < 64 || h < 64 || int64_t(w)*h > 4096LL*2304) return false;
    auto abi = std::to_string(X265_BUILD);
    lib = dlopen(("libx265.so."+abi).c_str(), RTLD_NOW|RTLD_LOCAL);
    if (!lib) return false;
    auto get = reinterpret_cast<decltype(&x265_api_get)>(dlsym(lib, ("x265_api_get_"+abi).c_str()));
    if (!get || !(api = get(8)) || api->sizeof_param != sizeof(x265_param) ||
        api->sizeof_picture != sizeof(x265_picture) || !(cfg = api->param_alloc())) return false;
    if (api->param_default_preset(cfg, "ultrafast", "zerolatency") < 0) return false;
    cfg->logLevel = X265_LOG_ERROR;
    cfg->internalCsp = X265_CSP_I444;
    cfg->sourceWidth = w; cfg->sourceHeight = h;
    cfg->fpsNum = fps; cfg->fpsDenom = 1;
    cfg->bAnnexB = cfg->bRepeatHeaders = 1;
    cfg->bOpenGOP = cfg->bEmitInfoSEI = 0;
    cfg->keyframeMax = fps * 60;
    cfg->frameNumThreads = 1;
    cfg->vui.bEnableVideoSignalTypePresentFlag = 1;
    cfg->vui.bEnableColorDescriptionPresentFlag = 1;
    cfg->vui.colorPrimaries = cfg->vui.transferCharacteristics = cfg->vui.matrixCoeffs = 1;
    cfg->rc.rateControlMode = X265_RC_ABR;
    SetRate(bitrate);
    if (api->param_parse(cfg, "pools", "4") < 0 ||
        api->param_apply_profile(cfg, "main444-8") < 0) return false;
    encoder = api->encoder_open(cfg);
    return encoder != nullptr;
  }
  bool SetRate(int bitrate) {
    cfg->rc.bitrate = cfg->rc.vbvMaxBitrate = bitrate / 1000;
    cfg->rc.vbvBufferSize = std::max(256, bitrate / 4000);
    return !encoder || api->encoder_reconfig(encoder, cfg) == 0;
  }
  bool Encode(uint8_t** planes, int* strides, int64_t pts, bool idr, const LinuxFfmpegEncoder::Output& out) {
    x265_picture pic{};
    api->picture_init(cfg, &pic);
    for (int i=0; i<3; ++i) {
      pic.planes[i] = planes[i]; pic.stride[i] = strides[i];
    }
    pic.pts = pts;
    pic.sliceType = idr ? X265_TYPE_IDR : X265_TYPE_AUTO;
    x265_nal* nal = nullptr;
    uint32_t count = 0;
    if (api->encoder_encode(encoder, &nal, &count, &pic, nullptr) != 1 || !count) return false;
    bool key = false;
    packet.clear();
    for (uint32_t i=0; i<count; ++i) {
      key |= nal[i].type == 19 || nal[i].type == 20;
      packet.insert(packet.end(), nal[i].payload, nal[i].payload + nal[i].sizeBytes);
    }
    if (idr && !key) return false;
    out(packet.data(), packet.size(), key);
    return true;
  }
};
}  // namespace openremote_linux
