// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Linux H.264 / HEVC encoder via LGPL FFmpeg shared libraries (dlopen).
// Tries VAAPI -> NVENC -> libopenh264 (BSD software fallback), mirroring
// packages/openremote_native/windows/remote_ffmpeg.h.
#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace openremote_linux {

// Small adjustments need more hysteresis than a steep bandwidth drop.
constexpr int VaapiRateDelayMs(int current, int target) {
  if (int64_t(target) * 4 <= int64_t(current) * 3) return 300;
  if (int64_t(target) * 100 >= int64_t(current) * 85 &&
      int64_t(target) * 100 <= int64_t(current) * 115) return 1500;
  return 750;
}

struct FrameTiming;
struct DmaImage;

struct EncoderProbeResult {
  bool ffmpeg_loaded = false;
  std::string ffmpeg_dir;
  bool h264_vaapi = false;
  bool h264_nvenc = false;
  bool h264_openh264 = false;
  bool hevc_vaapi = false;
  std::string vaapi_device;
  std::string selected_h264;
  std::vector<std::string> codecs;
  bool h264_hardware = false;
};

class LinuxFfmpegEncoder {
 public:
  using Output = std::function<void(const uint8_t* data, size_t size, bool keyframe)>;

  static EncoderProbeResult Probe();

  // Opens an encoder converting BGRA (src_w x src_h) to output (out_w x out_h).
  // For H.264 tries VAAPI -> NVENC -> libopenh264 unless OPENREMOTE_LINUX_ENCODER
  // forces one of: vaapi, nvenc, openh264. For HEVC tries hevc_vaapi.
  static std::unique_ptr<LinuxFfmpegEncoder> Open(int src_w, int src_h, int out_w, int out_h,
                                                  int fps, int bitrate, bool hevc, bool color444 = false);

  ~LinuxFfmpegEncoder();

  const std::string& backend() const;
  const std::string& display_name() const;
  bool hardware() const;
  int width() const;
  int height() const;

  bool EncodeBGRA(const uint8_t* bgra, int stride, int64_t pts, bool force_idr, const Output& output,
                  const DmaImage* dma = nullptr, FrameTiming* timing = nullptr,
                  bool refine = false, bool idle = false);
  std::string dma_device() const;
  // VAAPI changes are staged until the next EncodeBGRA returns a decodable IDR.
  // Check bitrate() after encoding before acknowledging a staged target.
  bool SetBitrate(int bitrate);
  int bitrate() const;
  bool uses_vaapi() const;

 private:
  struct Impl;
  explicit LinuxFfmpegEncoder(std::unique_ptr<Impl> impl);
  std::unique_ptr<Impl> impl_;
  std::unique_ptr<Impl> pending_;
  std::unique_ptr<Impl> still_;
};

// Exposed for unit tests.
bool StartsWithParameterSets(const uint8_t* data, size_t size, bool hevc);
void FitAspectEven(int src_w, int src_h, int limit_w, int limit_h, int& out_w, int& out_h);

}  // namespace openremote_linux
