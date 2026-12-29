// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_nvenc.h"

#include <nvEncodeAPI.h>

#include <dxgi.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstring>
#include <utility>
#include <vector>

namespace openremote_native::media_internal {

namespace {

using Microsoft::WRL::ComPtr;

constexpr UINT kNvidiaVendorId = 0x10de;
constexpr size_t kMaxRegisteredTextures = 8;

bool IsNvidiaAdapter(ID3D11Device* device) {
  if (!device) return false;
  ComPtr<IDXGIDevice> dxgi;
  ComPtr<IDXGIAdapter> adapter;
  DXGI_ADAPTER_DESC desc{};
  if (FAILED(device->QueryInterface(IID_PPV_ARGS(&dxgi))) || FAILED(dxgi->GetAdapter(&adapter)) ||
      FAILED(adapter->GetDesc(&desc))) {
    return false;
  }
  return desc.VendorId == kNvidiaVendorId;
}

bool GuidEquals(const GUID& a, const GUID& b) {
  return std::memcmp(&a, &b, sizeof(GUID)) == 0;
}

uint32_t SingleFrameVbvBits(int bitrate, int fps) {
  const int safe_fps = (std::max)(1, fps);
  const int safe_bitrate = (std::max)(safe_fps, bitrate);
  return static_cast<uint32_t>(safe_bitrate / safe_fps);
}

void ApplyBt709LimitedVui(NV_ENC_CONFIG_H264_VUI_PARAMETERS& vui) {
  vui.videoSignalTypePresentFlag = 1;
  vui.videoFormat = 5;  // Unspecified
  vui.videoFullRangeFlag = 0;  // Studio / limited range (16-235), matching GpuNv12
  vui.colourDescriptionPresentFlag = 1;
  vui.colourPrimaries = 1;  // BT.709
  vui.transferCharacteristics = 1;  // BT.709
  vui.colourMatrix = 1;  // BT.709
}

void ApplyBt2020PqLimitedVui(NV_ENC_CONFIG_H264_VUI_PARAMETERS& vui) {
  vui.videoSignalTypePresentFlag = 1;
  vui.videoFormat = 5;  // Unspecified
  vui.videoFullRangeFlag = 0;  // Studio / limited range
  vui.colourDescriptionPresentFlag = 1;
  vui.colourPrimaries = 9;  // BT.2020
  vui.transferCharacteristics = 16;  // SMPTE ST 2084 PQ
  vui.colourMatrix = 9;  // BT.2020 non-constant luminance
}

}  // namespace

struct NvencEncoder::Impl {
  using PfnMaxVersion = NVENCSTATUS(NVENCAPI*)(uint32_t*);
  using PfnCreateInstance = NVENCSTATUS(NVENCAPI*)(NV_ENCODE_API_FUNCTION_LIST*);

  struct RegisteredTexture {
    ComPtr<ID3D11Texture2D> texture;
    NV_ENC_REGISTERED_PTR handle = nullptr;
  };

  HMODULE dll = nullptr;
  NV_ENCODE_API_FUNCTION_LIST fn{};
  void* encoder = nullptr;
  NV_ENC_OUTPUT_PTR bitstream = nullptr;
  ComPtr<ID3D11Device> device;
  std::vector<RegisteredTexture> registered;

  GUID codec_guid{};
  NV_ENC_CONFIG encode_config{};
  NV_ENC_INITIALIZE_PARAMS init_params{};
  int width = 0;
  int height = 0;
  int fps = 0;
  int bitrate = 0;
  bool hevc = false;
  uint8_t color = 0;  // 0 = NV12 4:2:0, 1 = AYUV 4:4:4, 2 = P010 HDR10
  bool supports_dyn_bitrate = false;
  bool supports_ref_invalidation = false;
  FILE* log = nullptr;

  ~Impl() { Close(); }

  void Log(const char* stage, NVENCSTATUS status) const {
    if (!log) return;
    const char* detail = (encoder && fn.nvEncGetLastErrorString) ? fn.nvEncGetLastErrorString(encoder) : nullptr;
    std::fprintf(log, "NVENC %s %s status=%d%s%s\n", hevc ? "hevc" : "h264", stage, static_cast<int>(status),
                 detail && detail[0] ? " detail=" : "", detail && detail[0] ? detail : "");
    std::fflush(log);
  }

  void Close() {
    if (encoder) {
      for (auto& entry : registered) {
        if (entry.handle && fn.nvEncUnregisterResource) {
          fn.nvEncUnregisterResource(encoder, entry.handle);
        }
      }
      registered.clear();
      if (bitstream && fn.nvEncDestroyBitstreamBuffer) {
        fn.nvEncDestroyBitstreamBuffer(encoder, bitstream);
      }
      bitstream = nullptr;
      if (fn.nvEncDestroyEncoder) {
        fn.nvEncDestroyEncoder(encoder);
      }
      encoder = nullptr;
    } else {
      registered.clear();
      bitstream = nullptr;
    }
    device.Reset();
    if (dll) {
      ::FreeLibrary(dll);
      dll = nullptr;
    }
  }

  bool LoadApi() {
    dll = ::LoadLibraryExW(L"nvEncodeAPI64.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) dll = ::LoadLibraryW(L"nvEncodeAPI64.dll");
    if (!dll) return false;

    const auto max_version_fn =
        reinterpret_cast<PfnMaxVersion>(::GetProcAddress(dll, "NvEncodeAPIGetMaxSupportedVersion"));
    const auto create_fn =
        reinterpret_cast<PfnCreateInstance>(::GetProcAddress(dll, "NvEncodeAPICreateInstance"));
    if (!max_version_fn || !create_fn) return false;

    uint32_t driver_version = 0;
    NVENCSTATUS st = max_version_fn(&driver_version);
    if (st != NV_ENC_SUCCESS) {
      Log("max_version", st);
      return false;
    }
    const uint32_t driver_major = driver_version >> 4;
    const uint32_t driver_minor = driver_version & 0xFu;
    if (driver_major < NVENCAPI_MAJOR_VERSION ||
        (driver_major == NVENCAPI_MAJOR_VERSION && driver_minor < NVENCAPI_MINOR_VERSION)) {
      Log("driver_too_old", NV_ENC_ERR_INVALID_VERSION);
      return false;
    }

    fn = {};
    fn.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    st = create_fn(&fn);
    if (st != NV_ENC_SUCCESS || !fn.nvEncOpenEncodeSessionEx || !fn.nvEncGetEncodeGUIDCount ||
        !fn.nvEncGetEncodeGUIDs || !fn.nvEncGetEncodePresetConfigEx || !fn.nvEncInitializeEncoder ||
        !fn.nvEncCreateBitstreamBuffer || !fn.nvEncDestroyBitstreamBuffer || !fn.nvEncRegisterResource ||
        !fn.nvEncUnregisterResource || !fn.nvEncMapInputResource || !fn.nvEncUnmapInputResource ||
        !fn.nvEncEncodePicture || !fn.nvEncLockBitstream || !fn.nvEncUnlockBitstream ||
        !fn.nvEncReconfigureEncoder || !fn.nvEncDestroyEncoder) {
      Log("create_instance", st);
      return false;
    }
    return true;
  }

  bool QueryCap(NV_ENC_CAPS cap, int& out_value) const {
    if (!fn.nvEncGetEncodeCaps) return false;
    NV_ENC_CAPS_PARAM param{};
    param.version = NV_ENC_CAPS_PARAM_VER;
    param.capsToQuery = cap;
    return fn.nvEncGetEncodeCaps(encoder, codec_guid, &param, &out_value) == NV_ENC_SUCCESS;
  }

  bool SupportsCodecGuid() const {
    uint32_t count = 0;
    if (fn.nvEncGetEncodeGUIDCount(encoder, &count) != NV_ENC_SUCCESS || count == 0) return false;
    std::vector<GUID> guids(count);
    uint32_t written = 0;
    if (fn.nvEncGetEncodeGUIDs(encoder, guids.data(), count, &written) != NV_ENC_SUCCESS) return false;
    for (uint32_t i = 0; i < written; ++i) {
      if (GuidEquals(guids[i], codec_guid)) return true;
    }
    return false;
  }

  bool Open(ID3D11Device* d3d_device, int w, int h, int frame_rate, int rate, bool use_hevc, FILE* log_file, uint8_t color_mode) {
    if (!IsNvidiaAdapter(d3d_device) || w <= 0 || h <= 0 || frame_rate <= 0 || rate <= 0) return false;
    if (color_mode != 0 && !use_hevc) return false;
    if (color_mode > 2) return false;
    width = w;
    height = h;
    fps = frame_rate;
    bitrate = rate;
    hevc = use_hevc;
    color = color_mode;
    log = log_file;
    codec_guid = hevc ? NV_ENC_CODEC_HEVC_GUID : NV_ENC_CODEC_H264_GUID;

    if (!LoadApi()) return false;

    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS session_params{};
    session_params.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
    session_params.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
    session_params.device = d3d_device;
    session_params.apiVersion = NVENCAPI_VERSION;
    NVENCSTATUS st = fn.nvEncOpenEncodeSessionEx(&session_params, &encoder);
    if (st != NV_ENC_SUCCESS || !encoder) {
      Log("open_session", st);
      return false;
    }
    device = d3d_device;

    if (!SupportsCodecGuid()) {
      Log("codec_unsupported", NV_ENC_ERR_UNSUPPORTED_DEVICE);
      return false;
    }

    int max_w = 0;
    int max_h = 0;
    if (QueryCap(NV_ENC_CAPS_WIDTH_MAX, max_w) && max_w > 0 && width > max_w) return false;
    if (QueryCap(NV_ENC_CAPS_HEIGHT_MAX, max_h) && max_h > 0 && height > max_h) return false;
    int cap_val = 0;
    if (color == 1 && (!QueryCap(NV_ENC_CAPS_SUPPORT_YUV444_ENCODE, cap_val) || cap_val == 0)) {
      Log("yuv444_unsupported", NV_ENC_ERR_UNSUPPORTED_DEVICE);
      return false;
    }
    cap_val = 0;
    if (color == 2 && (!QueryCap(NV_ENC_CAPS_SUPPORT_10BIT_ENCODE, cap_val) || cap_val == 0)) {
      Log("10bit_unsupported", NV_ENC_ERR_UNSUPPORTED_DEVICE);
      return false;
    }
    cap_val = 0;
    supports_dyn_bitrate = QueryCap(NV_ENC_CAPS_SUPPORT_DYN_BITRATE_CHANGE, cap_val) && cap_val != 0;
    cap_val = 0;
    supports_ref_invalidation = QueryCap(NV_ENC_CAPS_SUPPORT_REF_PIC_INVALIDATION, cap_val) && cap_val != 0;

    NV_ENC_PRESET_CONFIG preset_config{};
    preset_config.version = NV_ENC_PRESET_CONFIG_VER;
    preset_config.presetCfg.version = NV_ENC_CONFIG_VER;
    st = fn.nvEncGetEncodePresetConfigEx(encoder, codec_guid, NV_ENC_PRESET_P1_GUID,
                                         NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY, &preset_config);
    if (st != NV_ENC_SUCCESS) {
      Log("preset_config", st);
      return false;
    }

    encode_config = preset_config.presetCfg;
    encode_config.version = NV_ENC_CONFIG_VER;
    encode_config.profileGUID = hevc
        ? (color == 1 ? NV_ENC_HEVC_PROFILE_FREXT_GUID
                      : color == 2 ? NV_ENC_HEVC_PROFILE_MAIN10_GUID : NV_ENC_HEVC_PROFILE_MAIN_GUID)
        : NV_ENC_H264_PROFILE_HIGH_GUID;
    encode_config.gopLength = NVENC_INFINITE_GOPLENGTH;
    encode_config.frameIntervalP = 1;  // No B-frames (IPP)
    encode_config.frameFieldMode = NV_ENC_PARAMS_FRAME_FIELD_MODE_FRAME;

    auto& rc = encode_config.rcParams;
    rc.version = NV_ENC_RC_PARAMS_VER;
    rc.rateControlMode = NV_ENC_PARAMS_RC_CBR;
    rc.averageBitRate = static_cast<uint32_t>(bitrate);
    rc.maxBitRate = static_cast<uint32_t>(bitrate);
    rc.vbvBufferSize = SingleFrameVbvBits(bitrate, fps);
    rc.vbvInitialDelay = rc.vbvBufferSize;
    rc.enableLookahead = 0;
    rc.lookaheadDepth = 0;
    rc.zeroReorderDelay = 1;
    rc.lowDelayKeyFrameScale = 1;
    rc.multiPass = NV_ENC_MULTI_PASS_DISABLED;

    if (hevc) {
      auto& cfg = encode_config.encodeCodecConfig.hevcConfig;
      cfg.idrPeriod = NVENC_INFINITE_GOPLENGTH;
      cfg.repeatSPSPPS = 1;
      cfg.disableSPSPPS = 0;
      cfg.outputPictureTimingSEI = 0;
      cfg.outputBufferingPeriodSEI = 0;
      cfg.outputAUD = 0;
      cfg.enableFillerDataInsertion = 0;
      cfg.chromaFormatIDC = color == 1 ? 3 : 1;
      cfg.pixelBitDepthMinus8 = color == 2 ? 2 : 0;
      cfg.maxNumRefFramesInDPB = supports_ref_invalidation ? 4 : 1;
      if (color == 2) ApplyBt2020PqLimitedVui(cfg.hevcVUIParameters);
      else ApplyBt709LimitedVui(cfg.hevcVUIParameters);
    } else {
      auto& cfg = encode_config.encodeCodecConfig.h264Config;
      cfg.idrPeriod = NVENC_INFINITE_GOPLENGTH;
      cfg.repeatSPSPPS = 1;
      cfg.disableSPSPPS = 0;
      cfg.outputPictureTimingSEI = 0;
      cfg.outputBufferingPeriodSEI = 0;
      cfg.outputAUD = 0;
      cfg.enableFillerDataInsertion = 0;
      cfg.chromaFormatIDC = 1;
      cfg.maxNumRefFrames = supports_ref_invalidation ? 4 : 1;
      ApplyBt709LimitedVui(cfg.h264VUIParameters);
    }

    init_params = {};
    init_params.version = NV_ENC_INITIALIZE_PARAMS_VER;
    init_params.encodeGUID = codec_guid;
    init_params.presetGUID = NV_ENC_PRESET_P1_GUID;
    init_params.tuningInfo = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
    init_params.encodeWidth = static_cast<uint32_t>(width);
    init_params.encodeHeight = static_cast<uint32_t>(height);
    init_params.darWidth = static_cast<uint32_t>(width);
    init_params.darHeight = static_cast<uint32_t>(height);
    init_params.frameRateNum = static_cast<uint32_t>(fps);
    init_params.frameRateDen = 1;
    init_params.enableEncodeAsync = 0;
    init_params.enablePTD = 1;
    init_params.encodeConfig = &encode_config;
    init_params.maxEncodeWidth = static_cast<uint32_t>(width);
    init_params.maxEncodeHeight = static_cast<uint32_t>(height);

    st = fn.nvEncInitializeEncoder(encoder, &init_params);
    if (st != NV_ENC_SUCCESS) {
      Log("initialize", st);
      return false;
    }

    NV_ENC_CREATE_BITSTREAM_BUFFER create_bs{};
    create_bs.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
    st = fn.nvEncCreateBitstreamBuffer(encoder, &create_bs);
    if (st != NV_ENC_SUCCESS || !create_bs.bitstreamBuffer) {
      Log("create_bitstream", st);
      return false;
    }
    bitstream = create_bs.bitstreamBuffer;
    return true;
  }

  NV_ENC_REGISTERED_PTR FindOrRegister(ID3D11Texture2D* texture) {
    for (const auto& entry : registered) {
      if (entry.texture.Get() == texture) return entry.handle;
    }
    if (registered.size() >= kMaxRegisteredTextures) {
      if (registered.front().handle) fn.nvEncUnregisterResource(encoder, registered.front().handle);
      registered.erase(registered.begin());
    }
    NV_ENC_REGISTER_RESOURCE reg{};
    reg.version = NV_ENC_REGISTER_RESOURCE_VER;
    reg.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
    reg.width = static_cast<uint32_t>(width);
    reg.height = static_cast<uint32_t>(height);
    reg.pitch = 0;
    reg.subResourceIndex = 0;
    reg.resourceToRegister = texture;
    reg.bufferFormat = color == 1 ? NV_ENC_BUFFER_FORMAT_AYUV
                                  : color == 2 ? NV_ENC_BUFFER_FORMAT_YUV420_10BIT : NV_ENC_BUFFER_FORMAT_NV12;
    reg.bufferUsage = NV_ENC_INPUT_IMAGE;
    const NVENCSTATUS st = fn.nvEncRegisterResource(encoder, &reg);
    if (st != NV_ENC_SUCCESS || !reg.registeredResource) {
      Log("register_resource", st);
      return nullptr;
    }
    registered.push_back({texture, reg.registeredResource});
    return reg.registeredResource;
  }

  bool Encode(ID3D11Texture2D* texture, int64_t pts, int64_t duration, bool idr, const Output& output) {
    if (!encoder || !bitstream || !texture) return false;
    NV_ENC_REGISTERED_PTR reg = FindOrRegister(texture);
    if (!reg) return false;

    NV_ENC_MAP_INPUT_RESOURCE map{};
    map.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
    map.registeredResource = reg;
    NVENCSTATUS st = fn.nvEncMapInputResource(encoder, &map);
    if (st != NV_ENC_SUCCESS || !map.mappedResource) {
      Log("map_input", st);
      return false;
    }

    struct UnmapGuard {
      NV_ENCODE_API_FUNCTION_LIST& fn;
      void* encoder;
      NV_ENC_INPUT_PTR mapped;
      ~UnmapGuard() {
        if (mapped && fn.nvEncUnmapInputResource) fn.nvEncUnmapInputResource(encoder, mapped);
      }
    } unmap{fn, encoder, map.mappedResource};

    NV_ENC_PIC_PARAMS pic{};
    pic.version = NV_ENC_PIC_PARAMS_VER;
    pic.inputWidth = static_cast<uint32_t>(width);
    pic.inputHeight = static_cast<uint32_t>(height);
    pic.inputPitch = static_cast<uint32_t>(width * (color == 1 ? 4 : color == 2 ? 2 : 1));
    pic.inputBuffer = map.mappedResource;
    pic.outputBitstream = bitstream;
    pic.bufferFmt = map.mappedBufferFmt;
    pic.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
    pic.inputTimeStamp = static_cast<uint64_t>(pts);
    pic.inputDuration = static_cast<uint64_t>(duration);
    if (idr) {
      pic.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
    }

    st = fn.nvEncEncodePicture(encoder, &pic);
    if (st != NV_ENC_SUCCESS) {
      Log("encode_picture", st);
      return false;
    }

    NV_ENC_LOCK_BITSTREAM lock{};
    lock.version = NV_ENC_LOCK_BITSTREAM_VER;
    lock.outputBitstream = bitstream;
    st = fn.nvEncLockBitstream(encoder, &lock);
    if (st != NV_ENC_SUCCESS) {
      Log("lock_bitstream", st);
      return false;
    }
    const bool valid = lock.bitstreamBufferPtr != nullptr && lock.bitstreamSizeInBytes > 0;
    if (valid) {
      output(static_cast<const uint8_t*>(lock.bitstreamBufferPtr), lock.bitstreamSizeInBytes);
    }
    const NVENCSTATUS unlock_st = fn.nvEncUnlockBitstream(encoder, bitstream);
    if (unlock_st != NV_ENC_SUCCESS) {
      Log("unlock_bitstream", unlock_st);
      return false;
    }
    return valid;
  }

  bool SetBitrate(int new_bitrate) {
    if (!encoder || new_bitrate <= 0) return false;
    if (new_bitrate == bitrate) return true;
    if (!supports_dyn_bitrate) return false;

    NV_ENC_CONFIG next_config = encode_config;
    next_config.rcParams.averageBitRate = static_cast<uint32_t>(new_bitrate);
    next_config.rcParams.maxBitRate = static_cast<uint32_t>(new_bitrate);
    next_config.rcParams.vbvBufferSize = SingleFrameVbvBits(new_bitrate, fps);
    next_config.rcParams.vbvInitialDelay = next_config.rcParams.vbvBufferSize;

    NV_ENC_RECONFIGURE_PARAMS reconfig{};
    reconfig.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    reconfig.reInitEncodeParams = init_params;
    reconfig.reInitEncodeParams.encodeConfig = &next_config;
    reconfig.resetEncoder = 0;
    reconfig.forceIDR = 0;

    const NVENCSTATUS st = fn.nvEncReconfigureEncoder(encoder, &reconfig);
    if (st != NV_ENC_SUCCESS) {
      Log("reconfigure_bitrate", st);
      return false;
    }
    encode_config = next_config;
    init_params.encodeConfig = &encode_config;
    bitrate = new_bitrate;
    return true;
  }

  bool InvalidateRefFrames(uint64_t timestamp) {
    if (!encoder || !supports_ref_invalidation || !fn.nvEncInvalidateRefFrames) return false;
    const NVENCSTATUS st = fn.nvEncInvalidateRefFrames(encoder, timestamp);
    if (st != NV_ENC_SUCCESS) {
      Log("invalidate_ref", st);
      return false;
    }
    return true;
  }
};

std::unique_ptr<NvencEncoder> NvencEncoder::Open(ID3D11Device* device, int width, int height, int fps, int bitrate,
                                                 bool hevc, FILE* log, uint8_t color) {
  auto state = std::make_unique<Impl>();
  if (!state->Open(device, width, height, fps, bitrate, hevc, log, color)) return nullptr;
  return std::unique_ptr<NvencEncoder>(new NvencEncoder(std::move(state)));
}

NvencEncoder::NvencEncoder(std::unique_ptr<Impl> impl) : impl_(std::move(impl)) {}
NvencEncoder::~NvencEncoder() = default;

bool NvencEncoder::Encode(ID3D11Texture2D* texture, int64_t pts, int64_t duration, bool idr, const Output& output) {
  return impl_->Encode(texture, pts, duration, idr, output);
}

bool NvencEncoder::SetBitrate(int bitrate) { return impl_->SetBitrate(bitrate); }

bool NvencEncoder::InvalidateRefFrames(uint64_t timestamp) { return impl_->InvalidateRefFrames(timestamp); }

}  // namespace openremote_native::media_internal
