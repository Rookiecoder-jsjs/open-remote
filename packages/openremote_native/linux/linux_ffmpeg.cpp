// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "linux_ffmpeg.h"
#include "linux_pipeline.h"
#include "linux_desktop.h"
#include "linux_nv12.h"
#ifdef OPENREMOTE_X265_444
#include "linux_x265.h"
#endif

#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string_view>
#include <utility>
#include <vector>

#ifdef OPENREMOTE_FFMPEG_SDK
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#ifdef OPENREMOTE_DMABUF
#include <libavutil/hwcontext_vaapi.h>
#endif
#include <libavutil/imgutils.h>
#include <libavutil/log.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
}
#endif

namespace openremote_linux {
#ifdef OPENREMOTE_DMABUF
bool DmaToVa(const std::string&,const DmaImage&,void*,uint32_t,int,int);
#endif

bool StartsWithParameterSets(const uint8_t* data, size_t size, bool hevc) {
  for (size_t i = 0; i + 3 < size; ++i) {
    if (data[i] || data[i + 1] || data[i + 2] != 1) continue;
    const int type = hevc ? ((data[i + 3] >> 1) & 63) : (data[i + 3] & 31);
    if (type == (hevc ? 32 : 7)) return true;  // VPS or SPS
    if (hevc ? (type < 32) : (type >= 1 && type <= 5)) return false;
  }
  return false;
}

void FitAspectEven(int src_w, int src_h, int limit_w, int limit_h, int& out_w, int& out_h) {
  if (src_w < 2) src_w = 2;
  if (src_h < 2) src_h = 2;
  int w = src_w;
  int h = src_h;
  if (limit_w > 0 && limit_h > 0 && (w > limit_w || h > limit_h)) {
    const double scale = std::min(static_cast<double>(limit_w) / static_cast<double>(w),
                                  static_cast<double>(limit_h) / static_cast<double>(h));
    w = std::max(2, static_cast<int>(std::floor(static_cast<double>(w) * scale)));
    h = std::max(2, static_cast<int>(std::floor(static_cast<double>(h) * scale)));
  }
  out_w = std::max(2, w & ~1);
  out_h = std::max(2, h & ~1);
}

#ifdef OPENREMOTE_FFMPEG_SDK
namespace {

#define FF_AVUTIL_FUNCTIONS(X) \
  X(avutil_version) X(av_log_set_level) X(av_buffer_ref) X(av_buffer_unref) \
  X(av_frame_alloc) X(av_frame_free) X(av_frame_unref) X(av_frame_get_buffer) \
  X(av_frame_make_writable) X(av_dict_set) X(av_dict_free) \
  X(av_hwdevice_ctx_create) X(av_hwframe_ctx_alloc) X(av_hwframe_ctx_init) \
  X(av_hwframe_get_buffer) X(av_hwframe_transfer_data) X(av_strerror)

#define FF_SWSCALE_FUNCTIONS(X) \
  X(swscale_version) X(sws_getContext) X(sws_freeContext) X(sws_scale) \
  X(sws_getCoefficients) X(sws_setColorspaceDetails)

#define FF_AVCODEC_FUNCTIONS(X) \
  X(avcodec_version) X(avcodec_find_encoder_by_name) X(avcodec_alloc_context3) \
  X(avcodec_open2) X(avcodec_free_context) X(avcodec_send_frame) \
  X(avcodec_receive_packet) X(av_packet_alloc) X(av_packet_free) X(av_packet_unref)

std::string ExecutableDir() {
  char buf[PATH_MAX]{};
  const ssize_t n = ::readlink("/proc/self/exe", buf, sizeof(buf) - 1);
  if (n <= 0) return ".";
  buf[n] = '\0';
  return std::filesystem::path(buf).parent_path().string();
}

std::vector<std::string> CandidateLibDirs() {
  std::vector<std::string> dirs;
  if (const char* env = std::getenv("OPENREMOTE_FFMPEG_DIR"); env && *env) {
    dirs.emplace_back(std::string(env) + "/lib");
    dirs.emplace_back(env);
  }
  const std::string exe_dir = ExecutableDir();
  dirs.emplace_back(exe_dir + "/ffmpeg/lib");
  dirs.emplace_back(exe_dir + "/ffmpeg");
  dirs.emplace_back(exe_dir + "/../lib/open-remote/ffmpeg/lib");
  dirs.emplace_back(exe_dir + "/../lib/open-remote/ffmpeg");
  dirs.emplace_back("/usr/lib/open-remote/ffmpeg/lib");
  dirs.emplace_back("/usr/local/lib/open-remote/ffmpeg/lib");
  dirs.emplace_back("/opt/open-remote/ffmpeg/lib");
  return dirs;
}

void* OpenShared(const std::string& dir, const std::vector<std::string>& names, int flags) {
  for (const auto& name : names) {
    const std::string path = dir.empty() ? name : (dir + "/" + name);
    if (!dir.empty() && ::access(path.c_str(), R_OK) != 0) continue;
    if (void* h = ::dlopen(path.c_str(), flags)) return h;
  }
  return nullptr;
}

struct FfmpegApi {
#define FF_DECLARE(name) decltype(&::name) name = nullptr;
  FF_AVUTIL_FUNCTIONS(FF_DECLARE)
  FF_SWSCALE_FUNCTIONS(FF_DECLARE)
  FF_AVCODEC_FUNCTIONS(FF_DECLARE)
#undef FF_DECLARE

  void* openh264 = nullptr;
  void* avutil = nullptr;
  void* swscale = nullptr;
  void* avcodec = nullptr;
  std::string loaded_dir;

  bool LoadFromDir(const std::string& dir) {
    Reset();
    // Preload bundled libopenh264 (BSD) so libavcodec resolves it without LD_LIBRARY_PATH.
    openh264 = OpenShared(dir, {"libopenh264.so.8", "libopenh264.so.7", "libopenh264.so"},
                          RTLD_NOW | RTLD_GLOBAL);
    const std::string avutil_maj = "libavutil.so." + std::to_string(LIBAVUTIL_VERSION_MAJOR);
    const std::string swscale_maj = "libswscale.so." + std::to_string(LIBSWSCALE_VERSION_MAJOR);
    const std::string avcodec_maj = "libavcodec.so." + std::to_string(LIBAVCODEC_VERSION_MAJOR);

    avutil = OpenShared(dir, {avutil_maj, "libavutil.so"}, RTLD_NOW | RTLD_GLOBAL);
    if (!avutil) { Reset(); return false; }
    swscale = OpenShared(dir, {swscale_maj, "libswscale.so"}, RTLD_NOW | RTLD_LOCAL);
    avcodec = OpenShared(dir, {avcodec_maj, "libavcodec.so"}, RTLD_NOW | RTLD_LOCAL);
    if (!swscale || !avcodec) { Reset(); return false; }

#define FF_LOAD(sym)                                                            \
  do {                                                                          \
    void* ptr = ::dlsym(lib, #sym);                                             \
    if (!ptr) { Reset(); return false; }                                        \
    sym = reinterpret_cast<decltype(sym)>(ptr);                                 \
  } while (0);

    void* lib = avutil;
    FF_AVUTIL_FUNCTIONS(FF_LOAD)
    lib = swscale;
    FF_SWSCALE_FUNCTIONS(FF_LOAD)
    lib = avcodec;
    FF_AVCODEC_FUNCTIONS(FF_LOAD)
#undef FF_LOAD

    if ((avutil_version() >> 16) != static_cast<unsigned>(LIBAVUTIL_VERSION_MAJOR) ||
        avutil_version() < static_cast<unsigned>(LIBAVUTIL_VERSION_INT) ||
        (swscale_version() >> 16) != static_cast<unsigned>(LIBSWSCALE_VERSION_MAJOR) ||
        swscale_version() < static_cast<unsigned>(LIBSWSCALE_VERSION_INT) ||
        (avcodec_version() >> 16) != static_cast<unsigned>(LIBAVCODEC_VERSION_MAJOR) ||
        avcodec_version() < static_cast<unsigned>(LIBAVCODEC_VERSION_INT)) {
      Reset();
      return false;
    }
    av_log_set_level(AV_LOG_ERROR);
    loaded_dir = dir;
    return true;
  }

  bool Load() {
    for (const auto& dir : CandidateLibDirs()) {
      if (LoadFromDir(dir)) return true;
    }
    return false;
  }

  void Reset() {
    if (avcodec) { ::dlclose(avcodec); avcodec = nullptr; }
    if (swscale) { ::dlclose(swscale); swscale = nullptr; }
    if (avutil) { ::dlclose(avutil); avutil = nullptr; }
    if (openh264) { ::dlclose(openh264); openh264 = nullptr; }
    loaded_dir.clear();
  }

  ~FfmpegApi() { Reset(); }
};

#undef FF_AVUTIL_FUNCTIONS
#undef FF_SWSCALE_FUNCTIONS
#undef FF_AVCODEC_FUNCTIONS

std::vector<std::string> CandidateVaapiDevices() {
  std::vector<std::string> nodes;
  if (const char* env = std::getenv("OPENREMOTE_VAAPI_DEVICE"); env && *env) {
    nodes.emplace_back(env);
  }
  for (int i = 128; i < 136; ++i) {
    std::string path = "/dev/dri/renderD" + std::to_string(i);
    if (::access(path.c_str(), R_OK | W_OK) == 0) {
      if (std::find(nodes.begin(), nodes.end(), path) == nodes.end()) {
        nodes.push_back(std::move(path));
      }
    }
  }
  return nodes;
}

bool HasNvidiaDevice() {
  struct stat st{};
  return ::stat("/dev/nvidia0", &st) == 0 || ::stat("/proc/driver/nvidia/version", &st) == 0;
}

std::string RequestedEncoder() {
  const char* env = std::getenv("OPENREMOTE_LINUX_ENCODER");
  if (!env || !*env) return "auto";
  std::string s(env);
  for (char& c : s) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return s;
}

int H264Level(int width, int height, int fps, int bitrate) {
  const int64_t blocks = ((width + 15) / 16) * static_cast<int64_t>((height + 15) / 16);
  if (blocks <= 8704 && blocks * fps <= 522240 && bitrate <= 62500000) return 42;
  if (blocks <= 36864 && blocks * fps <= 2073600 && bitrate <= 300000000) return 52;
  return 62;
}

bool ContainsIDR(const uint8_t* data, size_t size, bool hevc) {
  for (size_t i = 0; i + 3 < size; ++i) {
    if (data[i] || data[i + 1] || data[i + 2] != 1) continue;
    if (hevc) {
      const int t = (data[i + 3] >> 1) & 63;
      if (t >= 16 && t <= 21) return true;
    } else if ((data[i + 3] & 31) == 5) {
      return true;
    }
  }
  return false;
}

}  // namespace

struct LinuxFfmpegEncoder::Impl {
  enum class Backend { None, Vaapi, Nvenc, OpenH264, X265 };

#ifdef OPENREMOTE_X265_444
  Software444 software;
#endif
  FfmpegApi api;
  Backend kind = Backend::None;
  bool hevc = false;
  std::string backend_id;
  std::string display_name;
  std::string vaapi_device;
  int src_w = 0;
  int src_h = 0;
  int out_w = 0;
  int out_h = 0;
  int fps = 30;
  int bitrate = 2000000;
  bool force_next_idr = true;

  SwsContext* sws = nullptr;
  AVPixelFormat sw_fmt = AV_PIX_FMT_YUV420P;
  AVBufferRef* hw_device = nullptr;
  AVBufferRef* hw_frames = nullptr;
  AVCodecContext* codec = nullptr;
  AVFrame* sw_frame = nullptr;
  AVFrame* hw_frame = nullptr;
  AVPacket* packet = nullptr;
  std::vector<uint8_t> with_headers;

  ~Impl() { CloseCodec(); FreeFramesAndSws(); }

  void CloseCodec() {
    if (codec) api.avcodec_free_context(&codec);
    if (hw_frames) api.av_buffer_unref(&hw_frames);
    if (hw_device) api.av_buffer_unref(&hw_device);
  }

  void FreeFramesAndSws() {
    if (packet) api.av_packet_free(&packet);
    if (hw_frame) api.av_frame_free(&hw_frame);
    if (sw_frame) api.av_frame_free(&sw_frame);
    if (sws) { api.sws_freeContext(sws); sws = nullptr; }
  }

  bool InitSwsAndBuffers(AVPixelFormat target_sw_fmt) {
    FreeFramesAndSws();
    sw_fmt = target_sw_fmt;
    const int flags = (src_w == out_w && src_h == out_h) ? SWS_POINT : SWS_FAST_BILINEAR;
    sws = api.sws_getContext(src_w, src_h, AV_PIX_FMT_BGR0, out_w, out_h, sw_fmt, flags,
                             nullptr, nullptr, nullptr);
    if (!sws) return false;
    const int* dst_table = api.sws_getCoefficients(SWS_CS_ITU709);
    const int* src_table = api.sws_getCoefficients(SWS_CS_DEFAULT);
    api.sws_setColorspaceDetails(sws, src_table, 1, dst_table, 0, 0, 1 << 16, 1 << 16);

    sw_frame = api.av_frame_alloc();
    hw_frame = api.av_frame_alloc();
    packet = api.av_packet_alloc();
    if (!sw_frame || !hw_frame || !packet) return false;
    sw_frame->format = sw_fmt;
    sw_frame->width = out_w;
    sw_frame->height = out_h;
    sw_frame->color_range = AVCOL_RANGE_MPEG;
    sw_frame->colorspace = AVCOL_SPC_BT709;
    sw_frame->color_primaries = AVCOL_PRI_BT709;
    sw_frame->color_trc = AVCOL_TRC_BT709;
    return api.av_frame_get_buffer(sw_frame, 32) >= 0;
  }

  void ApplyCommonCodecFields(AVCodecContext* ctx) const {
    ctx->width = out_w;
    ctx->height = out_h;
    ctx->framerate = {fps, 1};
    ctx->time_base = {1, 90000};
    ctx->max_b_frames = 0;
    ctx->refs = 1;
    ctx->gop_size = fps * 60;
    ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    ctx->bit_rate = bitrate;
    ctx->rc_max_rate = bitrate;
    ctx->colorspace = AVCOL_SPC_BT709;
    ctx->color_primaries = AVCOL_PRI_BT709;
    ctx->color_trc = AVCOL_TRC_BT709;
    ctx->color_range = AVCOL_RANGE_MPEG;
  }

  bool TryOpenVaapi(bool still = false) {
    const char* name = hevc ? "hevc_vaapi" : "h264_vaapi";
    const AVCodec* enc = api.avcodec_find_encoder_by_name(name);
    if (!enc) return false;

    for (const auto& dev : CandidateVaapiDevices()) {
      CloseCodec();
      if (api.av_hwdevice_ctx_create(&hw_device, AV_HWDEVICE_TYPE_VAAPI, dev.c_str(), nullptr, 0) < 0) {
        continue;
      }
      hw_frames = api.av_hwframe_ctx_alloc(hw_device);
      if (!hw_frames) continue;
      auto* pool = reinterpret_cast<AVHWFramesContext*>(hw_frames->data);
      pool->format = AV_PIX_FMT_VAAPI;
      pool->sw_format = AV_PIX_FMT_NV12;
      pool->width = out_w;
      pool->height = out_h;
      pool->initial_pool_size = 4;
      if (api.av_hwframe_ctx_init(hw_frames) < 0) continue;

      auto open_attempt = [&](const char* rc_mode) -> bool {
        if (codec) api.avcodec_free_context(&codec);
        codec = api.avcodec_alloc_context3(enc);
        if (!codec) return false;
        ApplyCommonCodecFields(codec);
        codec->pix_fmt = AV_PIX_FMT_VAAPI;
        codec->sw_pix_fmt = AV_PIX_FMT_NV12;
        codec->hw_device_ctx = api.av_buffer_ref(hw_device);
        codec->hw_frames_ctx = api.av_buffer_ref(hw_frames);
        codec->rc_buffer_size = std::max(bitrate / std::max(fps, 1) * 2, 128000);
        if (!hevc) {
          codec->profile = AV_PROFILE_H264_CONSTRAINED_BASELINE;
          codec->level = H264Level(out_w, out_h, fps, bitrate);
        } else {
          codec->profile = AV_PROFILE_HEVC_MAIN;
        }
        AVDictionary* opts = nullptr;
        if (still) {
          codec->bit_rate = codec->rc_max_rate = codec->rc_buffer_size = 0;
          api.av_dict_set(&opts, "qp", "20", 0);
        }
        if (rc_mode && *rc_mode) api.av_dict_set(&opts, "rc_mode", rc_mode, 0);
        api.av_dict_set(&opts, "async_depth", "1", 0);
        if (!hevc) api.av_dict_set(&opts, "aud", "0", 0);
        const int rc = api.avcodec_open2(codec, enc, &opts);
        api.av_dict_free(&opts);
        return rc >= 0;
      };

      if (still ? open_attempt("CQP") : (open_attempt("CBR") || open_attempt("VBR") || open_attempt(nullptr))) {
        if (!InitSwsAndBuffers(AV_PIX_FMT_NV12)) {
          CloseCodec();
          continue;
        }
        kind = Backend::Vaapi;
        vaapi_device = dev;
        backend_id = name;
        display_name = hevc ? "H.265 · VAAPI" : "H.264 · VAAPI";
        return true;
      }
    }
    CloseCodec();
    return false;
  }

  bool TryOpenNvenc() {
    if (hevc) return false;
    const AVCodec* enc = api.avcodec_find_encoder_by_name("h264_nvenc");
    if (!enc) return false;
    if (!HasNvidiaDevice() && RequestedEncoder() != "nvenc") return false;

    CloseCodec();
    codec = api.avcodec_alloc_context3(enc);
    if (!codec) return false;
    ApplyCommonCodecFields(codec);
    codec->pix_fmt = AV_PIX_FMT_NV12;
    codec->profile = AV_PROFILE_H264_HIGH;
    codec->level = H264Level(out_w, out_h, fps, bitrate);
    codec->rc_buffer_size = std::max(bitrate / std::max(fps, 1), 64000);

    AVDictionary* opts = nullptr;
    api.av_dict_set(&opts, "preset", "p1", 0);
    api.av_dict_set(&opts, "tune", "ull", 0);
    api.av_dict_set(&opts, "rc", "cbr", 0);
    api.av_dict_set(&opts, "zerolatency", "1", 0);
    api.av_dict_set(&opts, "delay", "0", 0);
    api.av_dict_set(&opts, "rc-lookahead", "0", 0);
    api.av_dict_set(&opts, "forced-idr", "1", 0);
    const int rc = api.avcodec_open2(codec, enc, &opts);
    api.av_dict_free(&opts);
    if (rc < 0) {
      CloseCodec();
      return false;
    }
    if (!InitSwsAndBuffers(AV_PIX_FMT_NV12)) {
      CloseCodec();
      return false;
    }
    kind = Backend::Nvenc;
    backend_id = "h264_nvenc";
    display_name = "H.264 · NVENC";
    return true;
  }

  bool OpenOpenH264Codec() {
    const AVCodec* enc = api.avcodec_find_encoder_by_name("libopenh264");
    if (!enc) return false;
    if (codec) api.avcodec_free_context(&codec);

    auto open_attempt = [&](bool with_opts) -> bool {
      if (codec) api.avcodec_free_context(&codec);
      codec = api.avcodec_alloc_context3(enc);
      if (!codec) return false;
      ApplyCommonCodecFields(codec);
      codec->pix_fmt = AV_PIX_FMT_YUV420P;
      codec->profile = AV_PROFILE_H264_CONSTRAINED_BASELINE;
      codec->rc_buffer_size = std::max(bitrate, 256000);
      AVDictionary* opts = nullptr;
      if (with_opts) {
        api.av_dict_set(&opts, "rc_mode", "bitrate", 0);
        api.av_dict_set(&opts, "allow_skip_frames", "0", 0);
        api.av_dict_set(&opts, "slice_mode", "fixed", 0);
        api.av_dict_set(&opts, "slices", "1", 0);
      }
      const int rc = api.avcodec_open2(codec, enc, &opts);
      api.av_dict_free(&opts);
      return rc >= 0;
    };

    if (!open_attempt(true) && !open_attempt(false)) {
      if (codec) api.avcodec_free_context(&codec);
      return false;
    }
    return true;
  }

  bool TryOpenOpenH264() {
    if (hevc) return false;
    CloseCodec();
    if (!OpenOpenH264Codec()) return false;
    if (!InitSwsAndBuffers(AV_PIX_FMT_YUV420P)) {
      CloseCodec();
      return false;
    }
    kind = Backend::OpenH264;
    backend_id = "libopenh264";
    display_name = "H.264 · OpenH264";
    return true;
  }

  bool Open(int sw, int sh, int ow, int oh, int target_fps, int target_bitrate, bool use_hevc, bool color444) {
    src_w = sw;
    src_h = sh;
    out_w = std::max(2, ow & ~1);
    out_h = std::max(2, oh & ~1);
    fps = std::clamp(target_fps, 1, 240);
    bitrate = std::clamp(target_bitrate, 300000, 100000000);
    hevc = use_hevc;
    if (!api.Load()) {
      std::fprintf(stderr, "linux_ffmpeg: failed to load LGPL FFmpeg shared libraries\n");
      return false;
    }

    if (color444) {
#ifdef OPENREMOTE_X265_444
      if (!hevc || !software.Open(out_w, out_h, fps, bitrate) ||
          !InitSwsAndBuffers(AV_PIX_FMT_YUV444P)) return false;
      kind = Backend::X265;
      backend_id = "x265";
      display_name = "H.265 4:4:4 (x265 CPU)";
      return true;
#else
      return false;
#endif
    }
    const std::string pref = RequestedEncoder();
    if (hevc) {
      if (TryOpenVaapi()) {
        std::fprintf(stderr, "linux_ffmpeg: selected backend=%s device=%s %dx%d@%dfps %dbps\n",
                     backend_id.c_str(), vaapi_device.c_str(), out_w, out_h, fps, bitrate);
        return true;
      }
      std::fprintf(stderr, "linux_ffmpeg: hevc_vaapi unavailable\n");
      return false;
    }

    if (pref == "vaapi") {
      if (TryOpenVaapi()) {
        std::fprintf(stderr, "linux_ffmpeg: selected backend=%s device=%s %dx%d@%dfps %dbps\n",
                     backend_id.c_str(), vaapi_device.c_str(), out_w, out_h, fps, bitrate);
        return true;
      }
      return false;
    }
    if (pref == "nvenc") {
      if (TryOpenNvenc()) {
        std::fprintf(stderr, "linux_ffmpeg: selected backend=%s %dx%d@%dfps %dbps\n",
                     backend_id.c_str(), out_w, out_h, fps, bitrate);
        return true;
      }
      return false;
    }
    if (pref == "openh264" || pref == "software") {
      if (TryOpenOpenH264()) {
        std::fprintf(stderr, "linux_ffmpeg: selected backend=%s (software) %dx%d@%dfps %dbps\n",
                     backend_id.c_str(), out_w, out_h, fps, bitrate);
        return true;
      }
      return false;
    }

    // Default auto order: VAAPI -> NVENC -> libopenh264.
    if (TryOpenVaapi()) {
      std::fprintf(stderr, "linux_ffmpeg: selected backend=%s device=%s %dx%d@%dfps %dbps\n",
                   backend_id.c_str(), vaapi_device.c_str(), out_w, out_h, fps, bitrate);
      return true;
    }
    if (TryOpenNvenc()) {
      std::fprintf(stderr, "linux_ffmpeg: selected backend=%s %dx%d@%dfps %dbps\n",
                   backend_id.c_str(), out_w, out_h, fps, bitrate);
      return true;
    }
    if (TryOpenOpenH264()) {
      std::fprintf(stderr, "linux_ffmpeg: selected backend=%s (software fallback; VAAPI/NVENC unavailable) %dx%d@%dfps %dbps\n",
                   backend_id.c_str(), out_w, out_h, fps, bitrate);
      return true;
    }
    std::fprintf(stderr, "linux_ffmpeg: no H.264 encoder available (tried vaapi, nvenc, libopenh264)\n");
    return false;
  }

  bool SetBitrate(int target) {
    target = std::clamp(target, 300000, 100000000);
    if (target == bitrate) return true;
#ifdef OPENREMOTE_X265_444
    if (kind == Backend::X265) {
      if (!software.SetRate(target)) return false;
      bitrate = target;
      return true;
    }
#endif
    if (!codec) {
      bitrate = target;
      return false;
    }
    if (kind == Backend::Nvenc) {
      bitrate = target;
      codec->bit_rate = codec->rc_max_rate = bitrate;
      codec->rc_buffer_size = std::max(bitrate / std::max(fps, 1), 64000);
      return true;
    }
    if (kind == Backend::OpenH264) {
      // OpenH264 requires reopening through FFmpeg's wrapper to change target bitrate.
      // Ignore small rate-control steps (<15%) so GCC probing does not flood IDRs.
      if (std::abs(static_cast<int64_t>(target) - static_cast<int64_t>(bitrate)) * 100 <
          static_cast<int64_t>(bitrate) * 15) {
        return true;
      }
      bitrate = target;
      if (!OpenOpenH264Codec()) return false;
      force_next_idr = true;
      return true;
    }
    return false;
  }

  bool EncodeBGRA(const uint8_t* bgra, int stride, int64_t pts, bool force_idr, const Output& output,
                  const DmaImage* dma, FrameTiming* timing) {
    if ((!codec && kind != Backend::X265) || !sws || !sw_frame || !packet) return false;
    const auto start = FrameClock::now();
    AVFrame* submit = sw_frame;
    if (dma) {
#ifdef OPENREMOTE_DMABUF
      if (kind != Backend::Vaapi) return false;
      api.av_frame_unref(hw_frame);
      if (api.av_hwframe_get_buffer(hw_frames, hw_frame, 0) < 0) return false;
      auto* device = reinterpret_cast<AVHWDeviceContext*>(hw_device->data);
      auto* va = static_cast<AVVAAPIDeviceContext*>(device->hwctx);
      if (!DmaToVa(vaapi_device,*dma,va->display,reinterpret_cast<uintptr_t>(hw_frame->data[3]),
                   out_w,out_h)) return false;
      submit = hw_frame;
      if (timing) timing->convert += ElapsedMs(start);
#else
      return false;
#endif
    } else {
      if (api.av_frame_make_writable(sw_frame) < 0) return false;

      if (!bgra || (stride > -4LL * src_w && stride < 4LL * src_w)) return false;
      if (sw_fmt != AV_PIX_FMT_NV12 || src_w != out_w || src_h != out_h ||
          !nv12::Convert(bgra, stride, src_w, src_h, sw_frame->data[0], sw_frame->linesize[0],
                         sw_frame->data[1], sw_frame->linesize[1])) {
        const uint8_t* src_slices[4] = {bgra};
        const int src_strides[4] = {stride};
        if (api.sws_scale(sws, src_slices, src_strides, 0, src_h,
                          sw_frame->data, sw_frame->linesize) != out_h) return false;
      }
      if (timing) timing->convert += ElapsedMs(start);
#ifdef OPENREMOTE_X265_444
      if (kind == Backend::X265) {
        const bool ok = software.Encode(sw_frame->data, sw_frame->linesize, pts,
                                        force_idr || force_next_idr, output);
        force_next_idr = !ok;
        return ok;
      }
#endif
      if (kind == Backend::Vaapi) {
        const auto upload = FrameClock::now();
        api.av_frame_unref(hw_frame);
        if (api.av_hwframe_get_buffer(hw_frames, hw_frame, 0) < 0) return false;
        if (api.av_hwframe_transfer_data(hw_frame, sw_frame, 0) < 0) return false;
        submit = hw_frame;
        if (timing) timing->upload += ElapsedMs(upload);
      }
    }
    const bool idr = force_idr || force_next_idr;
    submit->pts = pts;
    submit->pict_type = idr ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;

    if (api.avcodec_send_frame(codec, submit) < 0) {
      if (kind == Backend::Vaapi) api.av_frame_unref(hw_frame);
      return false;
    }
    if (kind == Backend::Vaapi) api.av_frame_unref(hw_frame);

    bool emitted = false;
    while (true) {
      const int rc = api.avcodec_receive_packet(codec, packet);
      if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF) break;
      if (rc < 0) return false;
      if (packet->size > 0) {
        const uint8_t* data = packet->data;
        size_t size = static_cast<size_t>(packet->size);
        const bool is_key = ((packet->flags & AV_PKT_FLAG_KEY) != 0) || ContainsIDR(data, size, hevc);
        if (is_key && !StartsWithParameterSets(data, size, hevc) &&
            codec->extradata && codec->extradata_size > 0) {
          with_headers.assign(codec->extradata, codec->extradata + codec->extradata_size);
          with_headers.insert(with_headers.end(), data, data + size);
          data = with_headers.data();
          size = with_headers.size();
        }
        output(data, size, is_key);
        if (is_key) force_next_idr = false;
        emitted = true;
      }
      api.av_packet_unref(packet);
    }
    return emitted;
  }
};

EncoderProbeResult LinuxFfmpegEncoder::Probe() {
  EncoderProbeResult result;
  FfmpegApi api;
  if (!api.Load()) return result;
  result.ffmpeg_loaded = true;
  result.ffmpeg_dir = api.loaded_dir;

  {
    auto enc = std::make_unique<Impl>();
    enc->src_w = enc->out_w = 256;
    enc->src_h = enc->out_h = 256;
    enc->fps = 30;
    enc->bitrate = 1000000;
    enc->hevc = false;
    if (enc->api.Load() && enc->TryOpenVaapi()) {
      result.h264_vaapi = true;
      result.vaapi_device = enc->vaapi_device;
    }
  }
  {
    auto enc = std::make_unique<Impl>();
    enc->src_w = enc->out_w = 256;
    enc->src_h = enc->out_h = 256;
    enc->fps = 30;
    enc->bitrate = 1000000;
    enc->hevc = true;
    if (enc->api.Load() && enc->TryOpenVaapi()) {
      result.hevc_vaapi = true;
      if (result.vaapi_device.empty()) result.vaapi_device = enc->vaapi_device;
    }
  }
  {
    auto enc = std::make_unique<Impl>();
    enc->src_w = enc->out_w = 256;
    enc->src_h = enc->out_h = 256;
    enc->fps = 30;
    enc->bitrate = 1000000;
    enc->hevc = false;
    if (enc->api.Load() && enc->TryOpenNvenc()) {
      result.h264_nvenc = true;
    }
  }
  {
    auto enc = std::make_unique<Impl>();
    enc->src_w = enc->out_w = 256;
    enc->src_h = enc->out_h = 256;
    enc->fps = 30;
    enc->bitrate = 1000000;
    enc->hevc = false;
    if (enc->api.Load() && enc->TryOpenOpenH264()) {
      result.h264_openh264 = true;
    }
  }

  const std::string pref = RequestedEncoder();
  if (result.hevc_vaapi && (pref == "auto" || pref == "vaapi")) {
    result.codecs.push_back("h265");
  }
  if (result.h264_vaapi && (pref == "auto" || pref == "vaapi")) {
    result.selected_h264 = "h264_vaapi";
    result.h264_hardware = true;
    result.codecs.push_back("h264");
  } else if (result.h264_nvenc && (pref == "auto" || pref == "nvenc")) {
    result.selected_h264 = "h264_nvenc";
    result.h264_hardware = true;
    result.codecs.push_back("h264");
  } else if (result.h264_openh264) {
    result.selected_h264 = "libopenh264";
    result.h264_hardware = false;
    result.codecs.push_back("h264");
  }
#ifdef OPENREMOTE_X265_444
  if (!result.codecs.empty()) {
    auto trial = Open(128, 128, 128, 128, 30, 1000000, true, true);
    std::vector<uint8_t> bgra(128*128*4);
    if (trial) trial->EncodeBGRA(bgra.data(), 512, 0, true, [&](const uint8_t* p, size_t n, bool key) {
      if (key && StartsWithParameterSets(p,n,true) && ContainsIDR(p,n,true))
        result.codecs.push_back("h265-444");
    });
  }
#endif
  return result;
}

std::unique_ptr<LinuxFfmpegEncoder> LinuxFfmpegEncoder::Open(int src_w, int src_h, int out_w, int out_h,
                                                             int fps, int bitrate, bool hevc, bool color444) {
  auto state = std::make_unique<Impl>();
  if (!state->Open(src_w, src_h, out_w, out_h, fps, bitrate, hevc, color444)) return nullptr;
  return std::unique_ptr<LinuxFfmpegEncoder>(new LinuxFfmpegEncoder(std::move(state)));
}

const std::string& LinuxFfmpegEncoder::backend() const { return impl_->backend_id; }
const std::string& LinuxFfmpegEncoder::display_name() const { return impl_->display_name; }
bool LinuxFfmpegEncoder::hardware() const {
  return impl_->kind == Impl::Backend::Vaapi || impl_->kind == Impl::Backend::Nvenc;
}
int LinuxFfmpegEncoder::width() const { return impl_->out_w; }
int LinuxFfmpegEncoder::height() const { return impl_->out_h; }
bool LinuxFfmpegEncoder::EncodeBGRA(const uint8_t* bgra, int stride, int64_t pts, bool force_idr, const Output& output,
                                      const DmaImage* dma, FrameTiming* timing, bool refine, bool idle) {
  // One rate-bounded high-quality intra picture after a motion burst.
  // Keep its references for idle heartbeats. Never feed those references
  // to the motion encoder, or publish a trial that exceeds its budget.
  if (still_ && (!idle || force_idr || pending_)) still_.reset();
  if (refine && !pending_ && !force_idr && !still_ && uses_vaapi() && impl_->bitrate >= 2000000) {
    auto trial = std::make_unique<Impl>();
    trial->src_w = impl_->src_w; trial->src_h = impl_->src_h;
    trial->out_w = impl_->out_w; trial->out_h = impl_->out_h;
    trial->fps = impl_->fps;
    trial->bitrate = impl_->bitrate;
    trial->hevc = impl_->hevc;
    if (trial->api.Load() && trial->TryOpenVaapi(true)) still_ = std::move(trial);
  }
  if (still_) {
    bool sent = false;
    const bool first = still_->force_next_idr;
    const size_t budget = std::min(512000, impl_->bitrate / 64);
    still_->EncodeBGRA(bgra,stride,pts,first,[&](const uint8_t* data,size_t size,bool key) {
      if (sent || size > budget || (first && (!key || !StartsWithParameterSets(data,size,impl_->hevc) ||
          !ContainsIDR(data,size,impl_->hevc)))) return;
      sent = true;
      output(data,size,key);
      if (first) std::fprintf(stderr,"linux-video still bytes=%zu\n",size);
    },dma,timing);
    if (sent) {
      impl_->force_next_idr = true;
      return true;
    }
    still_.reset();
  }
  if (pending_) {
    // Keep the previous encoder and its references intact until a complete
    // independent first picture is available. Never send a failed trial.
    auto trial = std::move(pending_);
    bool accepted = false;
    trial->EncodeBGRA(bgra, stride, pts, true, [&](const uint8_t* data, size_t size, bool key) {
      if (!accepted && key && StartsWithParameterSets(data, size, trial->hevc) &&
          ContainsIDR(data, size, trial->hevc)) {
        accepted = true;
        output(data, size, true);
      }
    },dma,timing);
    if (accepted) {
      impl_ = std::move(trial);
      return true;
    }
  }
  return impl_->EncodeBGRA(bgra, stride, pts, force_idr, output,dma,timing);
}

std::string LinuxFfmpegEncoder::dma_device() const {
#ifdef OPENREMOTE_DMABUF
  const char* opt = std::getenv("OPENREMOTE_DMABUF");
  if (uses_vaapi() && (!opt || std::string_view(opt)!="0")) return impl_->vaapi_device;
#endif
  return {};
}
int LinuxFfmpegEncoder::bitrate() const { return impl_->bitrate; }
bool LinuxFfmpegEncoder::uses_vaapi() const { return impl_->kind == Impl::Backend::Vaapi; }

bool LinuxFfmpegEncoder::SetBitrate(int bitrate) {
  pending_.reset();
  if (!uses_vaapi()) return impl_->SetBitrate(bitrate);
  if (bitrate == impl_->bitrate) return true;
  if (bitrate < 300000 || bitrate > 100000000) return false;
  // FFmpeg initialises the VA rate control buffers when opening the codec.
  // Merely changing AVCodecContext::bit_rate after open has no effect.
  auto trial = std::make_unique<Impl>();
  trial->src_w = impl_->src_w;
  trial->src_h = impl_->src_h;
  trial->out_w = impl_->out_w;
  trial->out_h = impl_->out_h;
  trial->fps = impl_->fps;
  trial->bitrate = bitrate;
  trial->hevc = impl_->hevc;
  if (!trial->api.Load() || !trial->TryOpenVaapi()) return false;
  pending_ = std::move(trial);
  return true;
}

#else

struct LinuxFfmpegEncoder::Impl {
  std::string empty;
};

EncoderProbeResult LinuxFfmpegEncoder::Probe() { return {}; }
std::unique_ptr<LinuxFfmpegEncoder> LinuxFfmpegEncoder::Open(int, int, int, int, int, int, bool, bool) { return nullptr; }
const std::string& LinuxFfmpegEncoder::backend() const { return impl_->empty; }
const std::string& LinuxFfmpegEncoder::display_name() const { return impl_->empty; }
bool LinuxFfmpegEncoder::hardware() const { return false; }
int LinuxFfmpegEncoder::width() const { return 0; }
int LinuxFfmpegEncoder::height() const { return 0; }
bool LinuxFfmpegEncoder::EncodeBGRA(const uint8_t*, int, int64_t, bool, const Output&, const DmaImage*, FrameTiming*, bool, bool) { return false; }
std::string LinuxFfmpegEncoder::dma_device() const { return {}; }
bool LinuxFfmpegEncoder::SetBitrate(int) { return false; }
int LinuxFfmpegEncoder::bitrate() const { return 0; }
bool LinuxFfmpegEncoder::uses_vaapi() const { return false; }

#endif

LinuxFfmpegEncoder::LinuxFfmpegEncoder(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}
LinuxFfmpegEncoder::~LinuxFfmpegEncoder() = default;

}  // namespace openremote_linux
