// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_media.h"
#include "decoded_picture.h"
#include "remote_channel_internal.h"
#include "remote_media_internal.h"

#include <d3d11_1.h>
#include <mferror.h>
#include <wmcodecdsp.h>
#include <share.h>

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

namespace openremote_native {

using Microsoft::WRL::ComPtr;
using media_internal::Foundation;
using media_internal::ParallelRows;

namespace {

// OPENREMOTE_REMOTE_LOG=1: decoder diagnosis lines in %TEMP%\openremote_remote.log.
void DecodeLog(const char* format, ...) {
  char buf[512];
  va_list args;
  va_start(args, format);
  std::vsnprintf(buf, sizeof(buf), format, args);
  va_end(args);
  channel_internal::LogLine("decoder", buf);
}

// Which codec a keyframe is: 1 for H.265 (has a VPS, header 40 01), 0 for
// H.264 (has an SPS, type 7; layer-0 H.265 headers are even), -1 neither.
int KeyframeCodec(const uint8_t* data, size_t size) {
  for (size_t i = 0; i + 4 < size; ++i) {
    if (data[i] != 0 || data[i + 1] != 0 || data[i + 2] != 1) continue;
    const uint8_t head = data[i + 3];
    if (head == 0x40 && data[i + 4] == 0x01) return 1;
    if ((head & 0x9f) == 0x07) return 0;
  }
  return -1;
}

}  // namespace

// MARK: - Decoder

struct VideoDecoder::Impl {
  Foundation foundation;
  bool hevc = false;
  bool software = false;  // Decode on the CPU although a GPU is there.
  int av1_width = 0, av1_height = 0;
  ComPtr<IMFTransform> decoder;
  MFT_OUTPUT_STREAM_INFO info{};
  ComPtr<IMFSample> output;
  ComPtr<IMFMediaBuffer> output_buffer;
  int width = 0, height = 0, stride = 0;
  int left = 0, top = 0, visible_width = 0, visible_height = 0;
  bool bt709 = false;
  bool full_range = false;
  int64_t frame = 0;
  std::map<int64_t, FrameLatencyAnchor> timing_by_pts;
  std::map<int64_t, uint64_t> receive_by_pts;
  std::function<void(double)> receive_interval;
  int failures = 0;  // logged, at most a few
  bool broken = false;
  bool decoded = false;  // since TakeDecoded()
  FrameFor frame_for;
  Ready ready;
  // GPU output (the other constructor).
  VideoSurfaces* surfaces = nullptr;
  Sink sink;
  uint8_t color = 0;
  ComPtr<ICodecAPI> acceleration;
  ComPtr<IMFDXGIDeviceManager> manager;  // Set: the GPU decodes (DXVA).

  bool Init() {
    if (!foundation.ok()) return false;
    if (hevc || av1_width) return OpenRegistered();
    if (FAILED(::CoCreateInstance(CLSID_CMSH264DecoderMFT, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&decoder)))) {
      return false;
    }
    return Configure();
  }

  const char* Name() const { return av1_width ? "AV1" : hevc ? "H.265" : "H.264"; }

  bool Configure() {
    ComPtr<IMFAttributes> attributes;
    if (SUCCEEDED(decoder->GetAttributes(&attributes))) attributes->SetUINT32(CODECAPI_AVLowLatencyMode, TRUE);
    if (surfaces && !software && attributes && MFGetAttributeUINT32(attributes.Get(), MF_SA_D3D11_AWARE, FALSE)) {
      UINT token = 0;
      if (FAILED(::MFCreateDXGIDeviceManager(&token, &manager)) ||
          FAILED(manager->ResetDevice(surfaces->device(), token)) ||
          FAILED(decoder->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, reinterpret_cast<ULONG_PTR>(manager.Get())))) {
        manager.Reset();
      }
    }
    if ((av1_width || color) && !manager) return false;
    if (color && FAILED(decoder.As(&acceleration))) return false;
    ComPtr<IMFMediaType> input;
    if (FAILED(::MFCreateMediaType(&input))) return false;
    input->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    input->SetGUID(MF_MT_SUBTYPE, av1_width ? MFVideoFormat_AV1 : hevc ? MFVideoFormat_HEVC : MFVideoFormat_H264);
    // The HEVC Video Extensions decoder offers no output type until the
    // input has a size; the real one arrives as a stream change.
    if (av1_width) ::MFSetAttributeSize(input.Get(), MF_MT_FRAME_SIZE, av1_width, av1_height);
    if (hevc) ::MFSetAttributeSize(input.Get(), MF_MT_FRAME_SIZE, 1920, 1080);
    if (color) input->SetUINT32(MF_MT_MPEG2_PROFILE, color == 1 ? eAVEncH265VProfile_Main_444_8 : eAVEncH265VProfile_Main_420_10);
    if (HRESULT hr = decoder->SetInputType(0, input.Get(), 0); FAILED(hr)) {
      DecodeLog("%s input type failed 0x%08lx", Name(), hr);
      return false;
    }
    if (!SetOutputType()) {
      DecodeLog("%s output type failed", Name());
      return false;
    }
    DecodeLog("%s decoder open, d3d11 %d", Name(), manager ? 1 : 0);
    return SUCCEEDED(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)) &&
           SUCCEEDED(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0));
  }

  // The Microsoft codec extensions register synchronous transforms that
  // can use the D3D11 device for hardware acceleration.
  bool OpenRegistered() {
    MFT_REGISTER_TYPE_INFO input{MFMediaType_Video, av1_width ? MFVideoFormat_AV1 : MFVideoFormat_HEVC};
    IMFActivate** list = nullptr;
    UINT32 count = 0;
    if (FAILED(::MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER,
                           MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_LOCALMFT | MFT_ENUM_FLAG_SORTANDFILTER, &input,
                           nullptr, &list, &count))) {
      return false;
    }
    for (UINT32 i = 0; i < count; ++i) {
      wchar_t* friendly = nullptr;
      UINT32 length = 0;
      std::string label = "?";
      if (SUCCEEDED(list[i]->GetAllocatedString(MFT_FRIENDLY_NAME_Attribute, &friendly, &length))) {
        label.clear();
        for (UINT32 c = 0; c < length; ++c) label.push_back(friendly[c] < 128 ? static_cast<char>(friendly[c]) : '?');
        ::CoTaskMemFree(friendly);
      }
      if (!decoder) {
        const HRESULT hr = list[i]->ActivateObject(IID_PPV_ARGS(&decoder));
        DecodeLog("%s MFT %u/%u %s activate 0x%08lx", Name(), i + 1, count, label.c_str(), hr);
        if (FAILED(hr) || !Configure()) {
          if (decoder) list[i]->ShutdownObject();
          decoder.Reset();
          manager.Reset();
        }
      }
      list[i]->Release();
    }
    ::CoTaskMemFree(list);
    return decoder != nullptr;
  }

  bool SetOutputType() {
    for (DWORD index = 0;; ++index) {
      ComPtr<IMFMediaType> type;
      if (HRESULT hr = decoder->GetOutputAvailableType(0, index, &type); FAILED(hr)) {
        DecodeLog("output types: %lu tried, then 0x%08lx", index, hr);
        return false;
      }
      GUID subtype{};
      const auto& expected = color == 1 ? MFVideoFormat_AYUV : color == 2 ? MFVideoFormat_P010 : MFVideoFormat_NV12;
      if (FAILED(type->GetGUID(MF_MT_SUBTYPE, &subtype)) || subtype != expected) continue;
      if (FAILED(decoder->SetOutputType(0, type.Get(), 0))) return false;
      decoder->GetOutputStreamInfo(0, &info);
      UINT32 w = 0, h = 0, pitch = 0, matrix = 0, range = 0;
      ::MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &w, &h);
      if (FAILED(type->GetUINT32(MF_MT_DEFAULT_STRIDE, &pitch))) pitch = w;
      if (w == 0 || h == 0 || w > 8192 || h > 8192 || pitch < w || pitch > 16384) return false;
      width = static_cast<int>(w);
      height = static_cast<int>(h);
      stride = static_cast<int>(pitch);
      left = top = 0;
      visible_width = width;
      visible_height = height;
      MFVideoArea aperture{};
      UINT32 length = 0;
      if (SUCCEEDED(type->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, reinterpret_cast<UINT8*>(&aperture),
                                  sizeof(aperture), &length)) &&
          length == sizeof(aperture) && aperture.OffsetX.value >= 0 && aperture.OffsetY.value >= 0 &&
          aperture.Area.cx > 0 && aperture.Area.cy > 0 && aperture.Area.cx <= width - aperture.OffsetX.value &&
          aperture.Area.cy <= height - aperture.OffsetY.value) {
        left = aperture.OffsetX.value;
        top = aperture.OffsetY.value;
        visible_width = aperture.Area.cx;
        visible_height = aperture.Area.cy;
      }
      // macOS hosts send BT.709.
      bt709 = FAILED(type->GetUINT32(MF_MT_YUV_MATRIX, &matrix)) || matrix != MFVideoTransferMatrix_BT601;
      full_range = SUCCEEDED(type->GetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, &range)) && range == MFNominalRange_0_255;
      output.Reset();
      output_buffer.Reset();
      if (color && !(info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) return false;
      if (!color && !(info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES)) {
        const DWORD size = (std::max)(info.cbSize, static_cast<DWORD>(stride * height * 3 / 2));
        if (FAILED(::MFCreateMemoryBuffer(size, &output_buffer)) || FAILED(::MFCreateSample(&output))) return false;
        output->AddBuffer(output_buffer.Get());
      }
      return true;
    }
  }

  void Present(IMFSample* sample) {
    std::optional<FrameLatencyAnchor> timing;
    LONGLONG pts = 0;
    if (SUCCEEDED(sample->GetSampleTime(&pts))) {
      const auto received = receive_by_pts.find(pts);
      if (received != receive_by_pts.end()) {
        static const int64_t qpc_freq = [] {
          LARGE_INTEGER f{};
          return ::QueryPerformanceFrequency(&f) ? f.QuadPart : 0;
        }();
        LARGE_INTEGER ticks{};
        if (qpc_freq > 0 && ::QueryPerformanceCounter(&ticks)) {
          const uint64_t now = static_cast<uint64_t>(ticks.QuadPart / qpc_freq) * 1000000000ULL +
              static_cast<uint64_t>(ticks.QuadPart % qpc_freq) * 1000000000ULL / qpc_freq;
          if (now >= received->second && now - received->second < 10000000000ULL && receive_interval)
            receive_interval(static_cast<double>(now - received->second) / 1e6);
        }
        receive_by_pts.erase(received);
      }
      const auto found = timing_by_pts.find(pts);
      if (found != timing_by_pts.end()) {
        timing = found->second;
        timing_by_pts.erase(found);
      }
    }
    if (surfaces) {
      PresentGpu(sample, timing);
      return;
    }
    ComPtr<IMFMediaBuffer> buffer;
    if (FAILED(sample->ConvertToContiguousBuffer(&buffer))) return;
    BYTE* bytes = nullptr;
    DWORD count = 0;
    if (FAILED(buffer->Lock(&bytes, nullptr, &count))) return;
    if (count < static_cast<DWORD>(stride * height * 3 / 2)) {
      buffer->Unlock();
      return;
    }
    auto target = frame_for(visible_width, visible_height);
    if (!target) {
      buffer->Unlock();
      return;
    }
    target->width = visible_width;
    target->height = visible_height;
    target->pixels.resize(static_cast<size_t>(visible_width) * visible_height * 4);
    const uint8_t* luma_plane = bytes;
    const uint8_t* chroma_plane = bytes + static_cast<size_t>(stride) * height;
    uint8_t* out = target->pixels.data();
    const int s = stride, l = left, t = top, vw = visible_width;
    // Fixed-point YUV -> RGB (x256).
    const int ky = full_range ? 256 : 298, y0 = full_range ? 0 : 16;
    const int rv = bt709 ? (full_range ? 403 : 459) : (full_range ? 359 : 409);
    const int gu = bt709 ? (full_range ? 48 : 55) : (full_range ? 88 : 100);
    const int gv = bt709 ? (full_range ? 120 : 136) : (full_range ? 183 : 208);
    const int bu = bt709 ? (full_range ? 475 : 541) : (full_range ? 454 : 516);
    ParallelRows(visible_height, [&](int begin, int end) {
      for (int y = begin; y < end; ++y) {
        uint8_t* pixel = out + static_cast<size_t>(y) * vw * 4;
        const uint8_t* luma = luma_plane + static_cast<size_t>(t + y) * s;
        const uint8_t* chroma = chroma_plane + static_cast<size_t>((t + y) / 2) * s;
        for (int x = l; x < l + vw; ++x) {
          const int c = ky * (std::max)(0, luma[x] - y0);
          const int u = chroma[x & ~1] - 128;
          const int v = chroma[(x & ~1) + 1] - 128;
          pixel[0] = static_cast<uint8_t>(std::clamp((c + rv * v + 128) >> 8, 0, 255));
          pixel[1] = static_cast<uint8_t>(std::clamp((c - gu * u - gv * v + 128) >> 8, 0, 255));
          pixel[2] = static_cast<uint8_t>(std::clamp((c + bu * u + 128) >> 8, 0, 255));
          pixel[3] = 255;
          pixel += 4;
        }
      }
    });
    buffer->Unlock();
    ready(std::move(target), timing);
  }

  void PresentGpu(IMFSample* sample, std::optional<FrameLatencyAnchor> timing) {
    DecodedPicture picture;
    picture.left = left;
    picture.top = top;
    picture.width = visible_width;
    picture.height = visible_height;
    picture.bt709 = bt709;
    picture.full_range = full_range;
    picture.hdr = color == 2;
    picture.timing = timing;
    ComPtr<IMFMediaBuffer> buffer;
    if (manager) {
      ComPtr<IMFDXGIBuffer> surface;
      if (color) {
        VARIANT mode{};
        // Drivers that cannot report a real bitstream-decode (VLD) path are
        // ineligible here. A D3D-backed sample alone can be a CPU upload.
        const bool hardware = acceleration && SUCCEEDED(acceleration->GetValue(&CODECAPI_AVDecVideoDXVAMode, &mode)) &&
                              (mode.vt == VT_UI4 || mode.vt == VT_I4) && mode.ulVal == eAVDecVideoDXVAMode_VLD;
        ::VariantClear(&mode);
        if (!hardware) { broken = true; return; }
      }
      if (FAILED(sample->GetBufferByIndex(0, &buffer)) || FAILED(buffer.As(&surface)) ||
          FAILED(surface->GetResource(IID_PPV_ARGS(&picture.texture))) ||
          FAILED(surface->GetSubresourceIndex(&picture.slice))) {
        if (color) broken = true;
        return;
      }
      // Keep the MFT's sample leased until the GPU has read its slice. (Our own
      // output sample holds memory, never a texture.)
      picture.sample = sample;
      sink(std::move(picture));
      return;
    }
    if (FAILED(sample->ConvertToContiguousBuffer(&buffer))) return;
    BYTE* bytes = nullptr;
    DWORD count = 0;
    if (FAILED(buffer->Lock(&bytes, nullptr, &count))) return;
    // A picture still waiting on this texture shows the newer one.
    if (count >= static_cast<DWORD>(stride * height * 3 / 2)) {
      picture.texture = surfaces->Upload(bytes, stride, height, left + visible_width, top + visible_height);
    }
    buffer->Unlock();
    if (picture.texture) sink(std::move(picture));
  }

  bool Drain() {
    while (true) {
      if (output_buffer) output_buffer->SetCurrentLength(0);
      MFT_OUTPUT_DATA_BUFFER item{};
      item.pSample = output.Get();
      DWORD status = 0;
      const HRESULT result = decoder->ProcessOutput(0, 1, &item, &status);
      if (item.pEvents) item.pEvents->Release();
      ComPtr<IMFSample> owned;
      if (item.pSample && item.pSample != output.Get()) owned.Attach(item.pSample);
      if (result == MF_E_TRANSFORM_NEED_MORE_INPUT) return true;
      if (result == MF_E_TRANSFORM_STREAM_CHANGE) {
        if (!SetOutputType()) return false;
        continue;
      }
      if (FAILED(result)) {  // A damaged frame; the next keyframe recovers.
        if (failures++ < 5) DecodeLog("ProcessOutput failed 0x%08lx", result);
        return true;
      }
      if (item.pSample) {
        decoded = true;
        Present(item.pSample);
      }
    }
  }
};

namespace {
std::atomic<bool> g_software_decode{false};
}  // namespace

void VideoDecoder::SetSoftware(bool on) { g_software_decode = on; }
bool VideoDecoder::software() { return g_software_decode; }

VideoDecoder::VideoDecoder(FrameFor frame, Ready ready) : frame_for_(std::move(frame)), ready_(std::move(ready)) {
  Open(false);
}

VideoDecoder::VideoDecoder(VideoSurfaces* surfaces, Sink sink, uint8_t color)
    : surfaces_(surfaces), sink_(std::move(sink)), color_(color) {
  Open(color != 0);
}

void VideoDecoder::Open(bool hevc, int av1_width, int av1_height) {
  impl_.reset();
  impl_ = std::make_unique<Impl>();
  impl_->hevc = hevc;
  impl_->software = software() && !av1_width && !color_;
  impl_->av1_width = av1_width;
  impl_->av1_height = av1_height;
  impl_->frame_for = frame_for_;
  impl_->ready = ready_;
  impl_->surfaces = surfaces_;
  impl_->sink = sink_;
  impl_->color = color_;
  impl_->receive_interval = receive_interval_;
  impl_->broken = !impl_->Init();
}

VideoDecoder::~VideoDecoder() = default;

bool VideoDecoder::hardware() const { return impl_->manager != nullptr; }

void VideoDecoder::ResetHevc() { Open(true); }

bool VideoDecoder::HevcSurfaceAccelerated() const {
  if (!hevc() || !hardware() || !impl_->decoder) return false;
  // Some HEVC MFTs provide DXGI samples without exposing ICodecAPI.
  // If the decoder reports an actual mode, reject software fallback.
  ComPtr<ICodecAPI> api;
  if (FAILED(impl_->decoder.As(&api))) return true;
  VARIANT mode{};
  const HRESULT hr = api->GetValue(&CODECAPI_AVDecVideoDXVAMode, &mode);
  const bool reported = SUCCEEDED(hr) && (mode.vt == VT_UI4 || mode.vt == VT_I4);
  const bool accelerated = !reported || mode.ulVal == eAVDecVideoDXVAMode_VLD;
  ::VariantClear(&mode);
  return accelerated;
}

bool VideoDecoder::TakeDecoded() { return std::exchange(impl_->decoded, false); }

bool VideoDecoder::hevc() const { return impl_->hevc; }

bool VideoDecoder::av1() const { return impl_->av1_width > 0; }

namespace {
std::mutex g_decode_probe_mutex;
std::optional<bool> g_decode_av1;
std::optional<bool> g_decode_hevc;
bool g_decode_hevc_hardware = false;  // Set together with g_decode_hevc.
std::map<uint8_t, bool> g_decode_hevc_color;
}  // namespace

bool VideoDecoder::CanDecodeAv1(VideoSurfaces* surfaces) {
  if (!surfaces) return false;
  {
    std::lock_guard<std::mutex> lock(g_decode_probe_mutex);
    if (g_decode_av1.has_value()) return *g_decode_av1;
  }
  auto* device = surfaces->device();
  // DXVA_ModeAV1_VLD_Profile0 from dxva.h, with 8-bit NV12 output.
  constexpr GUID profile{0xb8be4ccb, 0xcf53, 0x46ba, {0x8d, 0x59, 0xd6, 0xb8, 0xa6, 0xda, 0x5d, 0x2a}};
  ComPtr<ID3D11VideoDevice> video;
  BOOL nv12 = FALSE;
  bool supported = false;
  if (SUCCEEDED(device->QueryInterface(IID_PPV_ARGS(&video))) &&
      SUCCEEDED(video->CheckVideoDecoderFormat(&profile, DXGI_FORMAT_NV12, &nv12)) && nv12) {
    std::thread([&] {
      Impl probe;
      probe.surfaces = surfaces;
      probe.av1_width = 1280;
      probe.av1_height = 720;
      supported = probe.Init();
    }).join();
  }
  std::lock_guard<std::mutex> lock(g_decode_probe_mutex);
  g_decode_av1 = supported;
  return supported;
}

bool VideoDecoder::CanDecodeHevc(VideoSurfaces* surfaces) {
  {
    std::lock_guard<std::mutex> lock(g_decode_probe_mutex);
    if (g_decode_hevc.has_value()) return *g_decode_hevc;
  }
  // DXVA_ModeHEVC_VLD_Main. The transform also opens without it and then
  // decodes on the CPU, so opening alone does not prove GPU decoding.
  constexpr GUID main{0x5b11d51b, 0x2f4c, 0x4452, {0xbc, 0xc3, 0x09, 0xf2, 0xa1, 0x16, 0x0c, 0xc0}};
  ComPtr<ID3D11VideoDevice> video;
  BOOL nv12 = FALSE;
  const bool profile = surfaces && SUCCEEDED(surfaces->device()->QueryInterface(IID_PPV_ARGS(&video))) &&
                       SUCCEEDED(video->CheckVideoDecoderFormat(&main, DXGI_FORMAT_NV12, &nv12)) && nv12;
  bool supported = false, hardware = false;
  std::thread([&] {
    Impl probe;
    probe.hevc = true;
    probe.surfaces = surfaces;
    supported = probe.Init();
    hardware = supported && profile && probe.manager;
  }).join();
  DecodeLog("H.265 decode: %s", !supported ? "none" : hardware ? "GPU" : "CPU");
  std::lock_guard<std::mutex> lock(g_decode_probe_mutex);
  g_decode_hevc = supported;
  g_decode_hevc_hardware = hardware;
  return supported;
}

// Filter unsupported and downsample-only modes on the actual rendering adapter.
// A positive answer still requires a decoded surface and a presentation receipt.
int VideoDecoder::HevcStreamRate(VideoSurfaces* surfaces, int width, int height, int limit) {
  if (!surfaces || software() || !HardwareHevc(surfaces)) return 0;
  constexpr GUID main{0x5b11d51b, 0x2f4c, 0x4452, {0xbc, 0xc3, 0x09, 0xf2, 0xa1, 0x16, 0x0c, 0xc0}};
  ComPtr<ID3D11VideoDevice> video;
  if (FAILED(surfaces->device()->QueryInterface(IID_PPV_ARGS(&video)))) return 0;
  const D3D11_VIDEO_DECODER_DESC desc{main, static_cast<UINT>(width), static_cast<UINT>(height), DXGI_FORMAT_NV12};
  UINT count = 0;
  if (SUCCEEDED(video->GetVideoDecoderConfigCount(&desc, &count)) && !count) return 0;
  ComPtr<ID3D11VideoDevice1> caps;
  if (FAILED(video.As(&caps))) return limit;
  for (int fps : {240, 165, 144, 120, 90, 60, 45, 30, 15}) {
    if (fps > limit) continue;
    DXGI_RATIONAL rate{static_cast<UINT>(fps), 1};
    UINT flags = 0;
    const UINT bitrate = static_cast<UINT>(0.045 * width * height * fps);
    if (FAILED(caps->GetVideoDecoderCaps(&main, desc.SampleWidth, desc.SampleHeight, &rate, bitrate, nullptr, &flags)))
      return fps;  // Older driver. The live trial is authoritative.
    if (!(flags & (D3D11_VIDEO_DECODER_CAPS_NON_REAL_TIME | D3D11_VIDEO_DECODER_CAPS_DOWNSAMPLE_REQUIRED |
                   D3D11_VIDEO_DECODER_CAPS_UNSUPPORTED))) return fps;
  }
  return 0;
}

bool VideoDecoder::HardwareHevc(VideoSurfaces* surfaces) {
  if (!CanDecodeHevc(surfaces)) return false;
  std::lock_guard<std::mutex> lock(g_decode_probe_mutex);
  return g_decode_hevc_hardware;
}

std::vector<std::string> VideoDecoder::ListDecoders(VideoSurfaces* surfaces) {
  std::vector<std::string> list;
  const bool hevc = CanDecodeHevc(surfaces);
  if (HardwareHevc(surfaces)) list.push_back("h265:hardware");
  if (hevc) list.push_back("h265:software");
  // DXVA_ModeH264_VLD_NoFGT.
  constexpr GUID h264{0x1b81be68, 0xa0c7, 0x11d3, {0xb9, 0x84, 0x00, 0xc0, 0x4f, 0x2e, 0x73, 0xc5}};
  ComPtr<ID3D11VideoDevice> video;
  BOOL nv12 = FALSE;
  if (surfaces && SUCCEEDED(surfaces->device()->QueryInterface(IID_PPV_ARGS(&video))) &&
      SUCCEEDED(video->CheckVideoDecoderFormat(&h264, DXGI_FORMAT_NV12, &nv12)) && nv12) {
    list.push_back("h264:hardware");
  }
  list.push_back("h264:software");
  if (CanDecodeAv1(surfaces)) list.push_back("av1:hardware");
  return list;
}

ColorCapReport VideoDecoder::ProbeHevcColorDecode(VideoSurfaces* surfaces, uint8_t color, int software_override) {
  const bool use_software = software_override < 0 ? software() : (software_override != 0);
  if (use_software) {
    return {false, "software_decode_enabled", "Software decoding preference is enabled"};
  }
  if (!surfaces) {
    return {false, "d3d_unavailable", "No D3D11 video surfaces available"};
  }
  static std::mutex probe_report_mutex;
  static std::map<uint8_t, ColorCapReport> probe_reports;
  {
    std::lock_guard<std::mutex> lock(probe_report_mutex);
    if (auto it = probe_reports.find(color); it != probe_reports.end()) return it->second;
  }
  // DXVA_ModeHEVC_VLD_Main_444 and DXVA_ModeHEVC_VLD_Main10.
  constexpr GUID full_chroma{0x4008018f, 0xf537, 0x4b36, {0x98, 0xcf, 0x61, 0xaf, 0x8a, 0x2c, 0x1a, 0x33}};
  constexpr GUID main10{0x107af0e0, 0xef1a, 0x4d19, {0xab, 0xa8, 0x67, 0xa1, 0x63, 0x07, 0x3d, 0x13}};
  ColorCapReport report;
  ComPtr<ID3D11VideoDevice> device;
  BOOL format = FALSE;
  if (FAILED(surfaces->device()->QueryInterface(IID_PPV_ARGS(&device)))) {
    report.reason = "d3d_unavailable";
    report.detail = "ID3D11VideoDevice unavailable";
  } else if (FAILED(device->CheckVideoDecoderFormat(color == 1 ? &full_chroma : &main10,
                                                    color == 1 ? DXGI_FORMAT_AYUV : DXGI_FORMAT_P010, &format)) || !format) {
    report.reason = "dxva_unsupported";
    report.detail = color == 1 ? "DXVA_ModeHEVC_VLD_Main_444 / AYUV not advertised"
                               : "DXVA_ModeHEVC_VLD_Main10 / P010 not advertised";
  } else {
    bool opened = false;
    std::thread([&] {
      Impl probe;
      probe.hevc = true;
      probe.surfaces = surfaces;
      probe.color = color;
      opened = probe.Init();
    }).join();
    if (opened) {
      report.supported = true;
      report.reason = "ok";
      report.detail = color == 1 ? "DXVA HEVC 4:4:4 (AYUV)" : "DXVA HEVC Main 10 (P010)";
    } else {
      report.reason = "probe_failed";
      report.detail = color == 1 ? "MFT HEVC 4:4:4 decoder init failed" : "MFT HEVC Main 10 decoder init failed";
    }
  }
  {
    std::lock_guard<std::mutex> lock(g_decode_probe_mutex);
    g_decode_hevc_color[color] = report.supported;
  }
  std::lock_guard<std::mutex> lock(probe_report_mutex);
  probe_reports[color] = report;
  return report;
}

bool VideoDecoder::CanDecodeHevcColor(VideoSurfaces* surfaces, uint8_t color) {
  return ProbeHevcColorDecode(surfaces, color).supported;
}

void VideoDecoder::SetReceiveInterval(std::function<void(double)> callback) {
  receive_interval_ = std::move(callback);
  impl_->receive_interval = receive_interval_;
}

bool VideoDecoder::Decode(const uint8_t* data, size_t size, bool is_av1, uint64_t receive_start_ns) {
  if (size == 0 || size > (4u << 20)) return true;
  if (is_av1) {
    if (size <= 8 || data[4] != 0x81 || (data[5] & 0xe0) != 0 || (data[6] & 0x7c) != 0x0c) return true;
    const int width = (data[0] << 8) | data[1], height = (data[2] << 8) | data[3];
    if (width <= 0 || width > 8192 || height <= 0 || height > 8192) return true;
    if (width != impl_->av1_width || height != impl_->av1_height) Open(false, width, height);
    data += 8;
    size -= 8;
  } else if (const int codec = KeyframeCodec(data, size); codec >= 0 && ((codec == 1) != impl_->hevc || av1())) {
    Open(codec == 1);
  } else if (av1()) {
    return true;
  }
  if (impl_->broken) return false;
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> buffer;
  if (FAILED(::MFCreateMemoryBuffer(static_cast<DWORD>(size), &buffer))) return true;
  BYTE* bytes = nullptr;
  if (FAILED(buffer->Lock(&bytes, nullptr, nullptr))) return true;
  std::memcpy(bytes, data, size);
  buffer->Unlock();
  buffer->SetCurrentLength(static_cast<DWORD>(size));
  if (FAILED(::MFCreateSample(&sample))) return true;
  sample->AddBuffer(buffer.Get());
  const int64_t pts = impl_->frame++ * 166666;
  sample->SetSampleTime(pts);
  sample->SetSampleDuration(166666);
  if (receive_start_ns) {
    impl_->receive_by_pts[pts] = receive_start_ns;
    while (impl_->receive_by_pts.size() > 64) impl_->receive_by_pts.erase(impl_->receive_by_pts.begin());
  }
  if (!is_av1 && !color_) {
    if (const auto timing = ReadMappedFrameTiming(data, size)) {
      impl_->timing_by_pts[pts] = *timing;
      while (impl_->timing_by_pts.size() > 64) impl_->timing_by_pts.erase(impl_->timing_by_pts.begin());
    }
  }
  HRESULT result = impl_->decoder->ProcessInput(0, sample.Get(), 0);
  if (result == MF_E_NOTACCEPTING) {
    if (!impl_->Drain()) return !(impl_->broken = true);
    result = impl_->decoder->ProcessInput(0, sample.Get(), 0);
  }
  if (FAILED(result)) {
    impl_->receive_by_pts.erase(pts);
    if (impl_->failures++ < 5) DecodeLog("ProcessInput failed 0x%08lx", result);
    return true;
  }
  if (!impl_->Drain()) impl_->broken = true;
  return !impl_->broken;
}

}  // namespace openremote_native
