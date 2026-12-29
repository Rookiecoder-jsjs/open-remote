// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Windows desktop capture and H.264, H.265 and AV1 encoding and decoding
// with Media Foundation, and the screen's display modes.
#ifndef OPENREMOTE_NATIVE_REMOTE_MEDIA_H_
#define OPENREMOTE_NATIVE_REMOTE_MEDIA_H_

#include "frame_timing.h"

#include <flutter/encodable_value.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

struct ID3D11Device;
struct ID3D11Texture2D;
struct IDXGIAdapter;
struct IMFSample;

#include "remote_color_diagnostics.h"

namespace openremote_native {

struct DecodedPicture;

// Decoded pictures as shared BGRA textures for Flutter's GPU surface
// textures (DXGI share handles): no CPU copy, no colour conversion on the
// CPU. The decoder's thread presents; the raster thread acquires.
class VideoSurfaces {
 public:
  // Null when there is no usable D3D11 video device on [adapter] (the GPU
  // Flutter renders with; null: the default one).
  static std::unique_ptr<VideoSurfaces> Create(IDXGIAdapter* adapter);
  ~VideoSurfaces();
  VideoSurfaces(const VideoSurfaces&) = delete;
  VideoSurfaces& operator=(const VideoSurfaces&) = delete;

  ID3D11Device* device() const;
  bool supports_concurrent_presentation() const;
  // Converts [picture] for Flutter (one thread). Returns false when the GPU
  // could not, which for HDR is up to the driver.
  bool Present(const DecodedPicture& picture, bool backup = false);
  // Copies NV12 in memory ([stride] bytes a row, [rows] luma rows, the picture
  // within [right, bottom]) to a texture that the next call reuses (one thread,
  // not necessarily Present's). Null when the GPU could not take it.
  ID3D11Texture2D* Upload(const uint8_t* nv12, int stride, int rows, int right, int bottom);
  // Raster thread: the picture to show (the newest, or with smooth playback
  // the oldest waiting one), kept from being overwritten until the next
  // call. False before the first one. [more]: more pictures wait (ask
  // Flutter for another frame).
  bool Acquire(void** handle, int* width, int* height, int* slot = nullptr,
               std::optional<FrameLatencyAnchor>* timing = nullptr, bool* more = nullptr, uint32_t* serial = nullptr);
  void SetSmooth(bool on);
  // Any thread: copies the newest full picture to tightly packed BGRA.
  bool ReadFrame(std::vector<uint8_t>* bgra, int* width, int* height);

 private:
  VideoSurfaces();
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

// A decoded picture, tightly packed RGBA (what Flutter's pixel buffer
// textures take).
struct RgbaFrame {
  int width = 0;
  int height = 0;
  std::vector<uint8_t> pixels;
};

// Hardware adapter identity and driver version for diagnostics/stall reports.
struct GpuAdapterInfo {
  std::string name;
  std::string driver_version;
  uint32_t vendor_id = 0;
  uint64_t adapter_luid = 0;
};
GpuAdapterInfo QueryGpuAdapterInfo(ID3D11Device* device = nullptr);
GpuAdapterInfo QueryGpuAdapterInfoForAdapter(IDXGIAdapter* adapter);

// Active encoder identity, backend classification, fallback status and GPU info.
struct EncoderTelemetry {
  std::string encoder;          // Human-readable name ("H.264 High · AMD AMF (GPU)")
  std::string backend;          // "nvenc-sdk", "amf", "ffmpeg-amf", "ffmpeg-nvenc", "ffmpeg-qsv", "mft", "software"
  bool fallback = false;
  std::string fallback_reason;  // e.g. "amf:watchdog_timeout->ffmpeg-amf"
  std::string gpu_name;
  std::string gpu_driver;
  uint64_t adapter_luid = 0;  // Local to the process doing the capture.

  bool operator==(const EncoderTelemetry& other) const = default;
};

// One cancellable job per local or SYSTEM-hosted capture session.
class StreamEncoderProbe {
 public:
  using Reply = std::function<void(const flutter::EncodableMap&)>;
  ~StreamEncoderProbe() { Cancel(); }
  void Start(const flutter::EncodableMap& request, const EncoderTelemetry& active, Reply reply);
  void Cancel() {
    if (cancel_) cancel_->store(true);
  }

 private:
  std::shared_ptr<std::atomic<bool>> cancel_;
};

// Video codecs the session may negotiate (hostio.CompatibleVideoCodecs); call from
// any thread. AV1 and hardware H.264 are probed once.
bool CanEncodeAv1();
bool CanEncodeH264();
// The GPU lists an H.264 / H.265 encoder, whether or not it opens here. In the
// interactive session of a PC with no monitor, AMD's encoders refuse to open
// (E_ACCESSDENIED / E_INVALIDARG) while the SYSTEM desk helper, which does the
// encoding, opens them.
bool ListsGpuEncoder(bool hevc);
// A GPU H.265 encoder that opens, here or in the SYSTEM desk helper that really
// encodes (NoteDeskHevc). A failed probe is tried again on the next call (the
// host agent restarts per session): after sleep/resume AMD's encoder can fail to
// open in the user session while the helper still encodes H.265, and a probe
// cached forever left every later session on H.264.
bool CanEncodeHevc();
void NoteDeskHevc(bool supported);  // The desk helper's own probe (desk-codecs).
bool CanEncodeHevcColor(uint8_t color);
ColorCapReport ProbeHevcColorEncode(uint8_t color, bool service_helper = false, IDXGIAdapter* adapter = nullptr);
bool CanAnyGpuEncodeHevcColor(uint8_t color, bool service_helper = false);
// What a user may pick, as "codec:backend" ("h264:software"), best first.
// [hevc]: this PC encodes H.265, here or in the desk helper.
std::vector<std::string> ListEncoders(bool hevc);

// Media Foundation video decoder, picked from the frame kind and H.26x
// headers. Feed complete access units from one thread;
// [frame] returns the buffer to fill (sized by the caller from the width and
// height) and [ready] publishes it.
class VideoDecoder {
 public:
  using FrameFor = std::function<std::shared_ptr<RgbaFrame>(int width, int height)>;
  using Ready = std::function<void(std::shared_ptr<RgbaFrame>, std::optional<FrameLatencyAnchor>)>;

  VideoDecoder(FrameFor frame, Ready ready);
  // GPU output: decodes on [surfaces]' device (DXVA) when the decoder can, and
  // hands over each picture there either way, on the decoding thread. A
  // picture's surface stays reserved as long as the picture is kept.
  // [color]: 1 = HEVC 4:4:4, 2 = HEVC Main 10 HDR.
  using Sink = std::function<void(DecodedPicture&&)>;
  VideoDecoder(VideoSurfaces* surfaces, Sink sink, uint8_t color = 0);
  ~VideoDecoder();
  VideoDecoder(const VideoDecoder&) = delete;
  VideoDecoder& operator=(const VideoDecoder&) = delete;

  // Returns false once the decoder failed for good.
  bool Decode(const uint8_t* data, size_t size, bool av1 = false, uint64_t receive_start_ns = 0);
  void SetReceiveInterval(std::function<void(double)> callback);
  // True when the GPU decodes (DXVA), not the CPU.
  bool hardware() const;
  bool HevcSurfaceAccelerated() const;
  void ResetHevc();
  // The stream is H.265.
  bool hevc() const;
  // Whether a picture came out since the last call, shown or not.
  bool TakeDecoded();
  bool av1() const;
  static bool CanDecodeAv1(VideoSurfaces* surfaces);
  static bool CanDecodeHevc(VideoSurfaces* surfaces);
  // CanDecodeHevc also accepts CPU decoding; this asks for the GPU.
  static bool HardwareHevc(VideoSurfaces* surfaces);
  static int HevcStreamRate(VideoSurfaces* surfaces, int width, int height, int limit);
  // "codec:hardware" and "codec:software" for each way this PC decodes.
  static std::vector<std::string> ListDecoders(VideoSurfaces* surfaces);
  // The user's "software decoding" setting, for decoders opened from now on.
  // AV1 and the colour streams have no CPU path and ignore it.
  static void SetSoftware(bool on);
  static bool software();
  static bool CanDecodeHevcColor(VideoSurfaces* surfaces, uint8_t color);
  // software_override: -1 uses software(), 0 probes hardware regardless, 1 reports software_decode_enabled.
  static ColorCapReport ProbeHevcColorDecode(VideoSurfaces* surfaces, uint8_t color, int software_override = -1);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
  FrameFor frame_for_;
  Ready ready_;
  VideoSurfaces* surfaces_ = nullptr;
  Sink sink_;
  uint8_t color_ = 0;
  std::function<void(double)> receive_interval_;
  void Open(bool hevc, int av1_width = 0, int av1_height = 0);
};

constexpr int kMinVideoBitrate = 300000;
constexpr int kDefaultVideoBitrate = 30000000;
constexpr int kMaxVideoBitrate = 500000000;

struct CaptureFormat {
  int limit_width = 1920;
  int limit_height = 1080;
  int fps = 30;
  int bitrate = 2000000;
  bool hevc = false;
  uint8_t color = 0;  // 1 = HEVC 4:4:4, 2 = HEVC Main 10 HDR.
  bool av1 = false;  // What the session negotiated.
  std::string encoder;  // Backend picked by hand (EncoderTelemetry::backend); empty is automatic.
  bool native_pixels = false;
  bool prefer_dxgi = false;
  bool require_extended_display = false;  // A dedicated extension cannot become the primary screen.
  std::wstring display;  // Empty means the primary monitor.
};

// The SYSTEM desktop helper: capture and input follow the
// input desktop (the lock screen, UAC and Ctrl+Alt+Del run on Winlogon),
// and capture skips WGC (it does not reach that desktop). Set once, first.
void SetFollowInputDesktop(bool follow);
bool FollowsInputDesktop();
// Moves the calling thread to the input desktop when it is elsewhere.
// Returns true when it moved (the caller resets what it opened there).
bool AttachToInputDesktop();
// The input desktop's name ("Default", "Winlogon"); empty when unknown.
std::string InputDesktopName();

// Captures the selected screen (WGC, DXGI desktop duplication, GDI) into
// H.264 (GPU encoder when there is one) on its own thread.
class ScreenStreamer {
 public:
  using PipelineChanged = std::function<void(const std::string& encoder, const std::string& capture)>;
  // [started] runs once on the capture thread with the encoded size;
  // [failed] at most once, on the capture thread. [send] gets access units.
  // [pipeline_changed] runs on the capture thread whenever the active encoder
  // or capture path changes after [started] (e.g. upgrading to DXGI GPU).
  ScreenStreamer(CaptureFormat format, bool shows_cursor, std::function<bool(const uint8_t*, size_t)> send,
                 std::function<void(int width, int height)> started, std::function<void(std::string)> failed,
                 PipelineChanged pipeline_changed = {});
  ~ScreenStreamer();  // Stops and joins.
  ScreenStreamer(const ScreenStreamer&) = delete;
  ScreenStreamer& operator=(const ScreenStreamer&) = delete;

  using DisplaySwitch = std::function<void(bool, int, int, const std::string&)>;
  // The SYSTEM helper can retarget a memory-backed stream with the same format.
  bool SwitchDisplay(std::wstring display, DisplaySwitch complete);
  void Stop();
  void RequestKeyframe() { keyframe_ = true; }
  void SetVideoPaused(bool paused) { video_paused_ = paused; }
  bool SupportsVideoCadence() const { return cadence_ceiling_ > 0; }
  bool SetVideoCadence(int fps) {
    if (stop_ || fps < 15 || fps > cadence_ceiling_) return false;
    video_cadence_ = fps;
    return true;
  }
  using BitrateApplied = std::function<void(bool)>;
  void SetBitrate(int bitrate, BitrateApplied complete = {});
  void SetShowsCursor(bool show) { cursor_ = show; }
  // What it encodes and captures with; set before [started] runs and updated
  // whenever the active capture/encoder pipeline changes.
  std::string encoder_name() const {
    std::lock_guard<std::mutex> lock(names_mutex_);
    return encoder_name_;
  }
  std::string capture_name() const {
    std::lock_guard<std::mutex> lock(names_mutex_);
    return capture_name_;
  }
  EncoderTelemetry encoder_telemetry() const {
    std::lock_guard<std::mutex> lock(names_mutex_);
    return encoder_telemetry_;
  }
  // Once a second: DXGI present-to-acquire average, absent if unavailable.
  // encode_ms remains 0 when there is no encoder sample; present_fps is the
  // measured fresh-frame arrival rate over the window.
  void SetStats(
      std::function<void(std::optional<double> capture_ms, double encode_ms, const char* source,
                         std::optional<double> present_fps)>
          stats) {
    std::lock_guard<std::mutex> lock(stats_mutex_);
    stats_ = std::move(stats);
  }

 private:
  void Run(CaptureFormat format, std::function<bool(const uint8_t*, size_t)> send,
           std::function<void(int, int)> started, std::function<void(std::string)> failed,
           PipelineChanged pipeline_changed);

  void RunColor(CaptureFormat format, int width, int height, int fps,
                const std::function<bool(const uint8_t*, size_t)>& send,
                const std::function<void(int, int)>& started,
                const std::function<void(std::string)>& failed);

  struct DisplayChange {
    std::wstring display;
    DisplaySwitch complete;
  };
  std::mutex display_mutex_;
  std::optional<DisplayChange> display_change_;
  void* display_event_ = nullptr;
  std::atomic<bool> stop_{false};
  std::atomic<bool> keyframe_{false};
  std::atomic<bool> video_paused_{false};
  std::atomic<int> cadence_ceiling_{0}, video_cadence_{0};
  struct BitrateChange {
    int bitrate;
    BitrateApplied complete;
  };
  std::mutex bitrate_mutex_;
  std::optional<BitrateChange> bitrate_change_;
  int bitrate_;  // Capture thread only once started.
  std::atomic<bool> cursor_;
  mutable std::mutex names_mutex_;
  std::string encoder_name_, capture_name_;
  EncoderTelemetry encoder_telemetry_;
  std::mutex stats_mutex_;
  std::function<void(std::optional<double>, double, const char*, std::optional<double>)> stats_;
  std::thread thread_;
};

// The primary screen's resolutions ("1920x1080@1"), largest first.
namespace display_modes {
flutter::EncodableList List(std::string* current, const std::wstring& device = {});
std::string Current(const std::wstring& device = {}, bool include_refresh = false);
int CurrentRefreshMilliHz(const std::wstring& device);
void AddVirtualTimings(flutter::EncodableMap& info, const std::wstring& device);
bool Apply(const std::string& id, const std::wstring& device = {}, int refresh_millihz = 0);
// Back to the resolution saved in the registry (a fallback: the screen may
// have been in an unsaved mode before).
void Restore(const std::wstring& device = {});
}  // namespace display_modes

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_MEDIA_H_
