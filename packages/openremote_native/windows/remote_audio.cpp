// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_audio.h"
#include "remote_channel_internal.h"
#include "remote_microphone_codec.h"
#include "remote_microphone_defaults.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <audioclient.h>
#include <endpointvolume.h>
#include <mmdeviceapi.h>
#include <mmreg.h>
#include <wrl/client.h>
#include <initguid.h>
#include <functiondiscoverykeys_devpkey.h>

#include <opus.h>

#include <share.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>

namespace openremote_native {

namespace {

using Microsoft::WRL::ComPtr;

// OPENREMOTE_REMOTE_LOG=1: diagnosis lines in %TEMP%\openremote_remote.log.
void AudioLog(const char* format, ...) {
  char buf[512];
  va_list args;
  va_start(args, format);
  std::vsnprintf(buf, sizeof(buf), format, args);
  va_end(args);
  channel_internal::LogLine("audio", buf);
}

constexpr int kRate = 48000;
constexpr int kChannels = 2;
constexpr int kFrame = 960;  // 20 ms.

template <typename T>
void SafeRelease(T*& p) {
  if (p) {
    p->Release();
    p = nullptr;
  }
}

ComPtr<IMMDeviceEnumerator> AudioDevices() {
  ComPtr<IMMDeviceEnumerator> devices;
  ::CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&devices));
  return devices;
}

IAudioClient* ActivateAudio(IMMDevice* endpoint) {
  IAudioClient* client = nullptr;
  if (endpoint) {
    endpoint->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(&client));
  }
  return client;
}

IAudioClient* OpenClient() {
  const auto devices = AudioDevices();
  ComPtr<IMMDevice> endpoint;
  if (devices) devices->GetDefaultAudioEndpoint(eRender, eConsole, &endpoint);
  return ActivateAudio(endpoint.Get());
}

constexpr wchar_t kCableAdapter[] = L"VB-Audio Virtual Cable";
constexpr wchar_t kCableRender[] = L"CABLE Input";
constexpr wchar_t kCableCapture[] = L"CABLE Output";
constexpr wchar_t kCableMultichannelRender[] = L"CABLE In 16 Ch";

std::wstring AudioProperty(IPropertyStore* properties, const PROPERTYKEY& key) {
  PROPVARIANT value{};
  std::wstring result;
  if (SUCCEEDED(properties->GetValue(key, &value)) && value.vt == VT_LPWSTR && value.pwszVal) {
    result = value.pwszVal;
  }
  ::PropVariantClear(&value);
  return result;
}

std::wstring_view WithoutEndpointNumber(std::wstring_view name) {
  // Windows may prepend "2- " when installing an adapter again.
  const auto suffix = name.find(L"- ");
  if (suffix != 0 && suffix != name.npos && name.find_first_not_of(L"0123456789") == suffix) {
    name.remove_prefix(suffix + 2);
  }
  return name;
}

bool IsCableEndpoint(IMMDevice* endpoint, std::wstring_view name) {
  ComPtr<IPropertyStore> properties;
  if (FAILED(endpoint->OpenPropertyStore(STGM_READ, &properties))) return false;
  const auto adapter = AudioProperty(properties.Get(), PKEY_DeviceInterface_FriendlyName);
  const auto description = AudioProperty(properties.Get(), PKEY_Device_DeviceDesc);
  if (WithoutEndpointNumber(adapter) == kCableAdapter && WithoutEndpointNumber(description) == name) {
    return true;
  }
  // Some driver/Windows versions expose the stock names only as a combined
  // endpoint label. Match the full device label, including the adapter.
  const auto friendly = AudioProperty(properties.Get(), PKEY_Device_FriendlyName);
  const auto label = WithoutEndpointNumber(friendly);
  const auto separator = label.find(L" (");
  return separator != label.npos && label.back() == L')' && label.substr(0, separator) == name &&
         WithoutEndpointNumber(label.substr(separator + 2, label.size() - separator - 3)) == kCableAdapter;
}

ComPtr<IMMDevice> FindCableEndpoint(IMMDeviceEnumerator* devices, EDataFlow flow, std::wstring_view name) {
  ComPtr<IMMDeviceCollection> endpoints;
  UINT count = 0;
  if (FAILED(devices->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &endpoints)) ||
      FAILED(endpoints->GetCount(&count))) return {};
  for (UINT index = 0; index < count; ++index) {
    ComPtr<IMMDevice> endpoint;
    if (SUCCEEDED(endpoints->Item(index, &endpoint)) && IsCableEndpoint(endpoint.Get(), name)) return endpoint;
  }
  return {};
}

bool CableIsDefaultOutput(IMMDeviceEnumerator* devices) {
  // Applications often use a different default for calls and system sound.
  for (const auto role : {eConsole, eMultimedia, eCommunications}) {
    ComPtr<IMMDevice> endpoint;
    if (SUCCEEDED(devices->GetDefaultAudioEndpoint(eRender, role, &endpoint)) &&
        (IsCableEndpoint(endpoint.Get(), kCableRender) || IsCableEndpoint(endpoint.Get(), kCableMultichannelRender))) {
      return true;
    }
  }
  return false;
}

// Core Audio can read the defaults through IMMDeviceEnumerator. Windows 10/11
// expose the setter through PolicyConfig. The preceding slots are part of its ABI.
struct IAudioPolicyConfig : IUnknown {
  virtual HRESULT STDMETHODCALLTYPE Reserved1() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved2() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved3() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved4() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved5() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved6() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved7() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved8() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved9() = 0;
  virtual HRESULT STDMETHODCALLTYPE Reserved10() = 0;
  virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR id, ERole role) = 0;
};

constexpr CLSID kPolicyConfigClass = {0x870af99c, 0x171d, 0x4f9e,
                                      {0xaf, 0x0d, 0xe6, 0x3d, 0xf4, 0x0c, 0x2b, 0xc9}};
constexpr IID kPolicyConfigInterface = {0xf8679f50, 0x850a, 0x41cf,
                                        {0x9c, 0x72, 0x43, 0x0f, 0x29, 0x02, 0x90, 0xc8}};
constexpr std::array<ERole, RemoteMicrophoneDefaults::kRoleCount> kMicrophoneRoles{
    eConsole, eMultimedia, eCommunications};

std::wstring AudioEndpointId(IMMDevice* device) {
  LPWSTR id = nullptr;
  std::wstring result;
  if (device && SUCCEEDED(device->GetId(&id)) && id) result = id;
  ::CoTaskMemFree(id);
  return result;
}

class ScopedCableMicrophoneDefault {
 public:
  explicit ScopedCableMicrophoneDefault(IMMDeviceEnumerator* devices) : devices_(devices) {}
  ScopedCableMicrophoneDefault(const ScopedCableMicrophoneDefault&) = delete;
  ScopedCableMicrophoneDefault& operator=(const ScopedCableMicrophoneDefault&) = delete;

  ~ScopedCableMicrophoneDefault() {
    if (acquired_) Update(nullptr);
  }

  void Use(IMMDevice* cable) {
    if (attempted_ || !cable) return;
    attempted_ = true;
    const auto cable_id = AudioEndpointId(cable);
    if (cable_id.empty()) return;
    const HRESULT hr = ::CoCreateInstance(kPolicyConfigClass, nullptr, CLSCTX_ALL,
                                          kPolicyConfigInterface,
                                          reinterpret_cast<void**>(policy_.GetAddressOf()));
    if (FAILED(hr)) {
      AudioLog("default microphone: PolicyConfig unavailable (0x%08lx)", static_cast<unsigned long>(hr));
      return;
    }
    Update(&cable_id);
  }

 private:
  void Update(const std::wstring* cable_id) {
    static RemoteMicrophoneDefaults defaults;
    const auto read = [this] {
      RemoteMicrophoneDefaults::Defaults current;
      for (size_t role = 0; role < current.size(); ++role) {
        ComPtr<IMMDevice> input;
        if (SUCCEEDED(devices_->GetDefaultAudioEndpoint(eCapture, kMicrophoneRoles[role], &input))) {
          current[role] = AudioEndpointId(input.Get());
        }
      }
      return current;
    };
    const auto select = [this](size_t role, const std::wstring& id) {
      ComPtr<IMMDevice> input;
      DWORD state = 0;
      if (FAILED(devices_->GetDevice(id.c_str(), &input)) ||
          FAILED(input->GetState(&state)) || state != DEVICE_STATE_ACTIVE) return false;
      const auto hr = policy_->SetDefaultEndpoint(id.c_str(), kMicrophoneRoles[role]);
      if (FAILED(hr)) {
        AudioLog("default microphone: unable to select input for role %zu (0x%08lx)", role,
                 static_cast<unsigned long>(hr));
      }
      return SUCCEEDED(hr);
    };
    if (cable_id) acquired_ = defaults.Acquire(*cable_id, read, select);
    else defaults.Release(read, select);
  }

  IMMDeviceEnumerator* devices_;
  ComPtr<IAudioPolicyConfig> policy_;
  bool attempted_ = false;
  bool acquired_ = false;
};

WAVEFORMATEXTENSIBLE FloatStereo48k() {
  WAVEFORMATEXTENSIBLE f{};
  f.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
  f.Format.nChannels = kChannels;
  f.Format.nSamplesPerSec = kRate;
  f.Format.wBitsPerSample = 32;
  f.Format.nBlockAlign = kChannels * 4;
  f.Format.nAvgBytesPerSec = kRate * f.Format.nBlockAlign;
  f.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX);
  f.Samples.wValidBitsPerSample = 32;
  f.dwChannelMask = SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT;
  f.SubFormat = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
  return f;
}

WAVEFORMATEXTENSIBLE FloatMono48k() {
  WAVEFORMATEXTENSIBLE f{};
  f.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
  f.Format.nChannels = 1;
  f.Format.nSamplesPerSec = kRate;
  f.Format.wBitsPerSample = 32;
  f.Format.nBlockAlign = 4;
  f.Format.nAvgBytesPerSec = kRate * 4;
  f.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX);
  f.Samples.wValidBitsPerSample = 32;
  f.dwChannelMask = SPEAKER_FRONT_CENTER;
  f.SubFormat = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
  return f;
}

bool RegistryValueIsDenied(HKEY root, const wchar_t* subkey) {
  wchar_t value[32]{};
  DWORD bytes = sizeof(value);
  const LSTATUS status = ::RegGetValueW(root, subkey, L"Value", RRF_RT_REG_SZ, nullptr, value, &bytes);
  return status == ERROR_SUCCESS && IsConsentValueDenied(value);
}

bool IsMicrophonePermissionDenied() {
  static constexpr wchar_t kMicKey[] =
      L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone";
  static constexpr wchar_t kNonPackagedKey[] =
      L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone\\NonPackaged";
  return RegistryValueIsDenied(HKEY_LOCAL_MACHINE, kMicKey) ||
         RegistryValueIsDenied(HKEY_CURRENT_USER, kMicKey) ||
         RegistryValueIsDenied(HKEY_CURRENT_USER, kNonPackagedKey);
}

struct MicrophoneWatchState {
  std::mutex mutex;
  std::wstring active_id;
  bool follow_default = false;
  bool changed = false;
  HANDLE wake_event = nullptr;

  void SetActive(std::wstring id, bool follow) {
    std::lock_guard<std::mutex> lock(mutex);
    active_id = std::move(id);
    follow_default = follow;
    changed = false;
  }

  void SignalIfRelevant(const std::wstring& device_id, bool default_changed) {
    std::lock_guard<std::mutex> lock(mutex);
    const bool matches_active = !active_id.empty() && !device_id.empty() &&
                                ::CompareStringOrdinal(active_id.c_str(), -1, device_id.c_str(), -1, TRUE) == CSTR_EQUAL;
    const bool relevant = default_changed ? follow_default : matches_active;
    if (!relevant) return;
    changed = true;
    if (wake_event) ::SetEvent(wake_event);
  }

  bool TakeChanged() {
    std::lock_guard<std::mutex> lock(mutex);
    const bool was = changed;
    changed = false;
    if (wake_event) ::ResetEvent(wake_event);
    return was;
  }

  void DetachEvent() {
    std::lock_guard<std::mutex> lock(mutex);
    wake_event = nullptr;
  }
};

class MicrophoneDeviceWatcher final : public IMMNotificationClient {
 public:
  explicit MicrophoneDeviceWatcher(std::shared_ptr<MicrophoneWatchState> state) : state_(std::move(state)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** object) override {
    if (!object) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMNotificationClient)) {
      *object = static_cast<IMMNotificationClient*>(this);
      AddRef();
      return S_OK;
    }
    *object = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return static_cast<ULONG>(refs_.fetch_add(1) + 1); }

  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG count = static_cast<ULONG>(refs_.fetch_sub(1) - 1);
    if (count == 0) delete this;
    return count;
  }

  HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR device_id, DWORD new_state) override {
    if (device_id && new_state != DEVICE_STATE_ACTIVE) {
      state_->SignalIfRelevant(device_id, false);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override { return S_OK; }

  HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR device_id) override {
    if (device_id) state_->SignalIfRelevant(device_id, false);
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow flow, ERole role, LPCWSTR default_id) override {
    if (flow == eCapture && role == eConsole) {
      state_->SignalIfRelevant(default_id ? default_id : L"", true);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override { return S_OK; }

 private:
  ~MicrophoneDeviceWatcher() = default;
  std::atomic<long> refs_{1};
  std::shared_ptr<MicrophoneWatchState> state_;
};

// How a device format's samples read: float, or signed integer of a size.
struct SampleFormat {
  int channels = 2;
  int rate = kRate;
  int bytes = 4;
  bool is_float = true;

  static SampleFormat Of(const WAVEFORMATEX* w) {
    SampleFormat f;
    f.channels = w->nChannels;
    f.rate = static_cast<int>(w->nSamplesPerSec);
    f.bytes = w->wBitsPerSample / 8;
    f.is_float = w->wFormatTag == WAVE_FORMAT_IEEE_FLOAT;
    if (w->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
      const auto* e = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(w);
      f.is_float = IsEqualGUID(e->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) != 0;
    }
    return f;
  }

  float Read(const uint8_t* p) const {
    if (is_float && bytes == 4) {
      float v;
      std::memcpy(&v, p, 4);
      return v;
    }
    switch (bytes) {
      case 2: {
        int16_t v;
        std::memcpy(&v, p, 2);
        return v / 32768.0f;
      }
      case 3: {
        const int32_t v = (static_cast<int32_t>(p[2]) << 24 | p[1] << 16 | p[0] << 8) >> 8;
        return v / 8388608.0f;
      }
      case 4: {
        int32_t v;
        std::memcpy(&v, p, 4);
        return v / 2147483648.0f;
      }
    }
    return 0;
  }

  void Write(uint8_t* p, float v) const {
    v = (std::max)(-1.0f, (std::min)(1.0f, v));
    if (is_float && bytes == 4) {
      std::memcpy(p, &v, 4);
    } else if (bytes == 2) {
      const int16_t s = static_cast<int16_t>(std::lround(v * 32767.0f));
      std::memcpy(p, &s, 2);
    } else if (bytes == 3) {
      const int32_t s = static_cast<int32_t>(std::lround(v * 8388607.0f));
      p[0] = s & 0xFF;
      p[1] = (s >> 8) & 0xFF;
      p[2] = (s >> 16) & 0xFF;
    } else if (bytes == 4) {
      const int32_t s = static_cast<int32_t>(std::lround(static_cast<double>(v) * 2147483647.0));
      std::memcpy(p, &s, 4);
    }
  }
};

// Linear resampling of interleaved stereo, keeping the fractional position
// across calls.
class Resampler {
 public:
  Resampler(int from, int to) : step_(static_cast<double>(from) / to) {}
  bool identity() const { return step_ == 1.0; }

  void Push(const float* stereo, size_t frames, std::vector<float>* out) {
    if (identity()) {
      out->insert(out->end(), stereo, stereo + frames * 2);
      return;
    }
    for (size_t i = 0; i < frames; ++i) {
      input_.push_back(stereo[i * 2]);
      input_.push_back(stereo[i * 2 + 1]);
    }
    const size_t available = input_.size() / 2;
    while (position_ + 1 < available) {
      const size_t i = static_cast<size_t>(position_);
      const float t = static_cast<float>(position_ - i);
      for (int c = 0; c < 2; ++c) {
        out->push_back(input_[i * 2 + c] * (1 - t) + input_[(i + 1) * 2 + c] * t);
      }
      position_ += step_;
    }
    const size_t used = (std::min)(available, static_cast<size_t>(position_));
    input_.erase(input_.begin(), input_.begin() + used * 2);
    position_ -= used;
  }

 private:
  double step_;
  double position_ = 0;
  std::vector<float> input_;
};

}  // namespace

bool MicrophoneConsentDenied() { return IsMicrophonePermissionDenied(); }

namespace {
const wchar_t kCableRestart[] = L"Software\\OpenRemote\\CablePendingRestart";

// Ignore stale NOTPRESENT endpoints left behind by a removed device.
const char* CheckCableEndpoints() {
  auto devices = AudioDevices();
  if (!devices) return "mic-enumeration-failed";
  CableEndpoints cable;
  for (const auto flow : {eRender, eCapture}) {
    ComPtr<IMMDeviceCollection> endpoints;
    UINT count = 0;
    if (FAILED(devices->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE | DEVICE_STATE_DISABLED |
                                          DEVICE_STATE_UNPLUGGED, &endpoints)) ||
        FAILED(endpoints->GetCount(&count))) return "mic-enumeration-failed";
    auto& direction = flow == eRender ? cable.playback : cable.recording;
    for (UINT i = 0; i < count; ++i) {
      ComPtr<IMMDevice> endpoint;
      DWORD state = 0;
      if (FAILED(endpoints->Item(i, &endpoint)) || FAILED(endpoint->GetState(&state))) {
        return "mic-enumeration-failed";
      }
      if (!IsCableEndpoint(endpoint.Get(), flow == eRender ? kCableRender : kCableCapture)) continue;
      if (state == DEVICE_STATE_ACTIVE) direction.active = true;
      if (state == DEVICE_STATE_DISABLED) direction.disabled = true;
      if (state == DEVICE_STATE_UNPLUGGED) direction.unplugged = true;
    }
  }
  HKEY key = nullptr;
  const bool restart = ::RegOpenKeyExW(HKEY_CURRENT_USER, kCableRestart, 0, KEY_READ, &key) == ERROR_SUCCESS;
  if (restart) {
    ::RegCloseKey(key);
    if (cable.ready()) ::RegDeleteKeyW(HKEY_CURRENT_USER, kCableRestart);
  }
  return cable.issue(cable.ready() && CableIsDefaultOutput(devices.Get()), restart);
}
}  // namespace

void MarkCableRestart() {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kCableRestart, 0, nullptr, REG_OPTION_VOLATILE,
                        KEY_READ, nullptr, &key, nullptr) == ERROR_SUCCESS) ::RegCloseKey(key);
}

const char* VirtualMicrophoneIssue() {
  const HRESULT apartment = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  if (FAILED(apartment) && apartment != RPC_E_CHANGED_MODE) return "mic-enumeration-failed";
  const char* issue = CheckCableEndpoints();
  if (SUCCEEDED(apartment)) ::CoUninitialize();
  return issue;
}

std::vector<MicrophoneInputDevice> ListMicrophoneInputs() {
  std::vector<MicrophoneInputDevice> result;
  const HRESULT apartment = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  if (FAILED(apartment) && apartment != RPC_E_CHANGED_MODE) return result;
  {
    struct Entry {
      std::wstring name_wide;
      MicrophoneInputDevice device;
    };
    std::vector<Entry> entries;
    auto devices = AudioDevices();
    ComPtr<IMMDeviceCollection> endpoints;
    UINT count = 0;
    if (devices &&
        SUCCEEDED(devices->EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, &endpoints)) &&
        SUCCEEDED(endpoints->GetCount(&count))) {
      for (UINT index = 0; index < count; ++index) {
        ComPtr<IMMDevice> endpoint;
        if (FAILED(endpoints->Item(index, &endpoint)) || !endpoint) continue;
        const std::wstring id = AudioEndpointId(endpoint.Get());
        if (id.empty()) continue;
        ComPtr<IPropertyStore> properties;
        if (FAILED(endpoint->OpenPropertyStore(STGM_READ, &properties))) continue;
        const std::wstring name = AudioProperty(properties.Get(), PKEY_Device_FriendlyName);
        if (name.empty()) continue;
        entries.push_back({name, {channel_internal::Utf8(id), channel_internal::Utf8(name)}});
      }
    }
    std::sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
      const int cmp = ::CompareStringEx(LOCALE_NAME_USER_DEFAULT, NORM_IGNORECASE | SORT_DIGITSASNUMBERS,
                                        a.name_wide.c_str(), -1, b.name_wide.c_str(), -1, nullptr, nullptr, 0);
      if (cmp == CSTR_LESS_THAN) return true;
      if (cmp == CSTR_GREATER_THAN) return false;
      return a.device.uid < b.device.uid;
    });
    result.reserve(entries.size());
    for (auto& entry : entries) result.push_back(std::move(entry.device));
  }
  if (SUCCEEDED(apartment)) ::CoUninitialize();
  return result;
}

// MARK: - Microphone Capture

const char* MicrophoneCapture::ErrorCode(Error error) {
  switch (error) {
    case Error::kNone: return "";
    case Error::kPermissionDenied: return "microphone-permission-denied";
    case Error::kInputUnavailable: return "microphone-input-unavailable";
    case Error::kCaptureFailed: return "microphone-capture-failed";
  }
  return "microphone-capture-failed";
}

MicrophoneCapture::MicrophoneCapture(std::string input_uid, OnPacket on_packet, OnStarted on_started, OnError on_error)
    : input_uid_(std::move(input_uid)),
      on_packet_(std::move(on_packet)),
      on_started_(std::move(on_started)),
      on_error_(std::move(on_error)),
      stop_event_(::CreateEventW(nullptr, TRUE, FALSE, nullptr)) {
  thread_ = std::thread([this] { Run(); });
}

MicrophoneCapture::~MicrophoneCapture() {
  stop_ = true;
  if (stop_event_) ::SetEvent(static_cast<HANDLE>(stop_event_));
  if (thread_.joinable()) thread_.join();
  if (stop_event_) {
    ::CloseHandle(static_cast<HANDLE>(stop_event_));
    stop_event_ = nullptr;
  }
}

void MicrophoneCapture::Run() {
  const auto report_start = [this](Error err) {
    if (on_started_ && !stop_) on_started_(err);
  };
  const auto report_error = [this](Error err) {
    if (on_error_ && !stop_) on_error_(err);
  };

  if (FAILED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
    report_start(Error::kCaptureFailed);
    return;
  }
  struct Apartment {
    ~Apartment() { ::CoUninitialize(); }
  } apartment;

  if (IsMicrophonePermissionDenied()) {
    AudioLog("mic capture: Windows privacy consent denied");
    report_start(Error::kPermissionDenied);
    return;
  }

  int opus_err = 0;
  OpusEncoder* encoder = opus_encoder_create(kMicrophoneSampleRate, kMicrophoneChannels, OPUS_APPLICATION_AUDIO, &opus_err);
  if (!encoder || opus_err != OPUS_OK) {
    AudioLog("mic capture: opus_encoder_create failed (%d)", opus_err);
    report_start(Error::kCaptureFailed);
    return;
  }
  struct EncoderGuard {
    OpusEncoder* enc;
    ~EncoderGuard() { if (enc) opus_encoder_destroy(enc); }
  } encoder_guard{encoder};
  opus_encoder_ctl(encoder, OPUS_SET_BITRATE(kMicrophoneBitrate));
  opus_encoder_ctl(encoder, OPUS_SET_DTX(0));

  auto devices = AudioDevices();
  if (!devices) {
    report_start(Error::kCaptureFailed);
    return;
  }

  HANDLE sample_event = ::CreateEventW(nullptr, FALSE, FALSE, nullptr);
  HANDLE wake_event = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (!sample_event || !wake_event) {
    if (sample_event) ::CloseHandle(sample_event);
    if (wake_event) ::CloseHandle(wake_event);
    report_start(Error::kCaptureFailed);
    return;
  }
  auto watch_state = std::make_shared<MicrophoneWatchState>();
  watch_state->wake_event = wake_event;
  ComPtr<IMMNotificationClient> watcher;
  watcher.Attach(new MicrophoneDeviceWatcher(watch_state));
  const bool registered = SUCCEEDED(devices->RegisterEndpointNotificationCallback(watcher.Get()));

  struct WatchCleanup {
    IMMDeviceEnumerator* devices;
    IMMNotificationClient* watcher;
    bool registered;
    std::shared_ptr<MicrophoneWatchState> state;
    HANDLE sample_event;
    HANDLE wake_event;
    ~WatchCleanup() {
      if (registered && devices && watcher) devices->UnregisterEndpointNotificationCallback(watcher);
      if (state) state->DetachEvent();
      if (sample_event) ::CloseHandle(sample_event);
      if (wake_event) ::CloseHandle(wake_event);
    }
  } watch_cleanup{devices.Get(), watcher.Get(), registered, watch_state, sample_event, wake_event};

  const std::wstring requested_wide = channel_internal::Wide(input_uid_);
  const bool follow_default = requested_wide.empty();

  struct ActiveStream {
    ComPtr<IMMDevice> endpoint;
    ComPtr<IAudioClient> client;
    ComPtr<IAudioCaptureClient> capture;
    ComPtr<IAudioEndpointVolume> volume;
    std::wstring endpoint_id;
    SampleFormat format;
    bool event_driven = false;
    std::unique_ptr<Resampler> resampler;

    void Close() {
      if (client) client->Stop();
      capture.Reset();
      client.Reset();
      volume.Reset();
      endpoint.Reset();
      resampler.reset();
      endpoint_id.clear();
      event_driven = false;
    }
  };

  auto open_stream = [&](ActiveStream* out) -> Error {
    out->Close();
    if (IsMicrophonePermissionDenied()) return Error::kPermissionDenied;
    ComPtr<IMMDevice> endpoint;
    HRESULT hr = S_OK;
    if (!follow_default) {
      hr = devices->GetDevice(requested_wide.c_str(), &endpoint);
      if (FAILED(hr) || !endpoint) return Error::kInputUnavailable;
      ComPtr<IMMEndpoint> mm_endpoint;
      EDataFlow flow = eRender;
      if (FAILED(endpoint.As(&mm_endpoint)) || FAILED(mm_endpoint->GetDataFlow(&flow)) || flow != eCapture) {
        return Error::kInputUnavailable;
      }
      DWORD state = 0;
      if (FAILED(endpoint->GetState(&state)) || state != DEVICE_STATE_ACTIVE) {
        return Error::kInputUnavailable;
      }
    } else {
      hr = devices->GetDefaultAudioEndpoint(eCapture, eConsole, &endpoint);
      if (FAILED(hr) && hr != E_ACCESSDENIED) {
        hr = devices->GetDefaultAudioEndpoint(eCapture, eCommunications, &endpoint);
      }
      if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
      if (FAILED(hr) || !endpoint) return Error::kCaptureFailed;
    }

    const std::wstring endpoint_id = AudioEndpointId(endpoint.Get());
    ComPtr<IAudioEndpointVolume> volume;
    endpoint->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                       reinterpret_cast<void**>(volume.GetAddressOf()));

    auto activate_client = [&]() -> std::pair<ComPtr<IAudioClient>, HRESULT> {
      ComPtr<IAudioClient> c;
      const HRESULT r = endpoint->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                           reinterpret_cast<void**>(c.GetAddressOf()));
      return {c, r};
    };

    auto [client, act_hr] = activate_client();
    if (act_hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    if (FAILED(act_hr) || !client) return Error::kCaptureFailed;

    WAVEFORMATEX* mix = nullptr;
    hr = client->GetMixFormat(&mix);
    if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    if (FAILED(hr) || !mix || mix->nChannels == 0 || mix->nSamplesPerSec == 0) {
      if (mix) ::CoTaskMemFree(mix);
      return Error::kCaptureFailed;
    }
    struct MixGuard {
      WAVEFORMATEX* p;
      ~MixGuard() { if (p) ::CoTaskMemFree(p); }
    } mix_guard{mix};

    REFERENCE_TIME default_period = 100000;
    client->GetDevicePeriod(&default_period, nullptr);
    const REFERENCE_TIME buffer_duration = (std::max)(default_period * 4, REFERENCE_TIME{600000});

    SampleFormat format;
    bool initialized = false;
    bool event_driven = false;

    auto try_init = [&](const WAVEFORMATEX* fmt, DWORD flags) -> HRESULT {
      const HRESULT r = client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, buffer_duration, 0, fmt, nullptr);
      if (SUCCEEDED(r)) {
        format = SampleFormat::Of(fmt);
        initialized = true;
        event_driven = (flags & AUDCLNT_STREAMFLAGS_EVENTCALLBACK) != 0;
      }
      return r;
    };

    // Prefer WASAPI's built-in resampler for mono/stereo microphones so 48 kHz conversion is high quality.
    if (mix->nChannels == 1 || mix->nChannels == 2) {
      WAVEFORMATEXTENSIBLE want = mix->nChannels == 1 ? FloatMono48k() : FloatStereo48k();
      hr = try_init(&want.Format,
                    AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY |
                        AUDCLNT_STREAMFLAGS_EVENTCALLBACK);
      if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    }
    if (!initialized) {
      std::tie(client, act_hr) = activate_client();
      if (act_hr == E_ACCESSDENIED) return Error::kPermissionDenied;
      if (!client) return Error::kCaptureFailed;
      hr = try_init(mix, AUDCLNT_STREAMFLAGS_EVENTCALLBACK);
      if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    }
    if (!initialized) {
      std::tie(client, act_hr) = activate_client();
      if (act_hr == E_ACCESSDENIED) return Error::kPermissionDenied;
      if (!client) return Error::kCaptureFailed;
      hr = try_init(mix, 0);
      if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    }
    if (!initialized) {
      AudioLog("mic capture: Initialize failed (0x%08lx)", static_cast<unsigned long>(hr));
      return Error::kCaptureFailed;
    }

    if (event_driven) {
      ::ResetEvent(sample_event);
      hr = client->SetEventHandle(sample_event);
      if (FAILED(hr)) {
        AudioLog("mic capture: SetEventHandle failed (0x%08lx)", static_cast<unsigned long>(hr));
        return Error::kCaptureFailed;
      }
    }

    ComPtr<IAudioCaptureClient> capture;
    hr = client->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void**>(capture.GetAddressOf()));
    if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    if (FAILED(hr) || !capture) return Error::kCaptureFailed;

    hr = client->Start();
    if (hr == E_ACCESSDENIED) return Error::kPermissionDenied;
    if (FAILED(hr)) {
      AudioLog("mic capture: Start failed (0x%08lx)", static_cast<unsigned long>(hr));
      return Error::kCaptureFailed;
    }

    out->endpoint = std::move(endpoint);
    out->client = std::move(client);
    out->capture = std::move(capture);
    out->volume = std::move(volume);
    out->endpoint_id = endpoint_id;
    out->format = format;
    out->event_driven = event_driven;
    out->resampler = std::make_unique<Resampler>(format.rate, kMicrophoneSampleRate);
    watch_state->SetActive(endpoint_id, follow_default);
    AudioLog("mic capture started: %d Hz, %d ch, %d-bit %s (%s)", format.rate, format.channels,
             format.bytes * 8, format.is_float ? "float" : "int", event_driven ? "event" : "poll");
    return Error::kNone;
  };

  ActiveStream stream;
  const Error initial = open_stream(&stream);
  report_start(initial);
  if (initial != Error::kNone) {
    stream.Close();
    return;
  }

  MicrophoneFrameAccumulator accumulator;
  std::vector<float> stereo;
  std::vector<float> resampled;
  std::vector<uint8_t> packet(kMicrophoneMaxOpusBytes);
  auto next_permission_check = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
  auto next_state_check = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);

  auto attempt_reopen_default = [&]() -> Error {
    stream.Close();
    accumulator.Clear();
    // Give Windows a short settle window during unplug/hot-plug transitions.
    if (::WaitForSingleObject(static_cast<HANDLE>(stop_event_), 80) == WAIT_OBJECT_0 || stop_) {
      return Error::kNone;
    }
    return open_stream(&stream);
  };

  while (!stop_) {
    HANDLE handles[3] = {static_cast<HANDLE>(stop_event_), wake_event, sample_event};
    const DWORD count = stream.event_driven ? 3 : 2;
    const DWORD timeout = stream.event_driven ? 100 : 10;
    const DWORD waited = ::WaitForMultipleObjects(count, handles, FALSE, timeout);
    if (stop_ || waited == WAIT_OBJECT_0) break;

    const auto now = std::chrono::steady_clock::now();
    if (now >= next_permission_check) {
      next_permission_check = now + std::chrono::milliseconds(500);
      if (IsMicrophonePermissionDenied()) {
        AudioLog("mic capture: Windows privacy consent revoked");
        stream.Close();
        report_error(Error::kPermissionDenied);
        return;
      }
    }

    bool device_event = watch_state->TakeChanged();
    if (!device_event && now >= next_state_check) {
      next_state_check = now + std::chrono::milliseconds(500);
      DWORD state = 0;
      if (!stream.endpoint || FAILED(stream.endpoint->GetState(&state)) || state != DEVICE_STATE_ACTIVE) {
        device_event = true;
      }
    }

    if (device_event) {
      if (!follow_default) {
        DWORD state = 0;
        if (!stream.endpoint || FAILED(stream.endpoint->GetState(&state)) || state != DEVICE_STATE_ACTIVE) {
          AudioLog("mic capture: selected microphone unavailable/unplugged");
          stream.Close();
          report_error(Error::kInputUnavailable);
          return;
        }
      } else {
        ComPtr<IMMDevice> current_default;
        const bool have_default =
            SUCCEEDED(devices->GetDefaultAudioEndpoint(eCapture, eConsole, &current_default)) && current_default;
        const std::wstring current_id = have_default ? AudioEndpointId(current_default.Get()) : L"";
        DWORD state = 0;
        const bool active_ok =
            stream.endpoint && SUCCEEDED(stream.endpoint->GetState(&state)) && state == DEVICE_STATE_ACTIVE;
        const bool default_changed =
            !current_id.empty() &&
            ::CompareStringOrdinal(current_id.c_str(), -1, stream.endpoint_id.c_str(), -1, TRUE) != CSTR_EQUAL;
        if (!active_ok || default_changed) {
          AudioLog("mic capture: default device changed or lost, reopening");
          const Error err = attempt_reopen_default();
          if (stop_) break;
          if (err != Error::kNone) {
            report_error(err);
            return;
          }
          continue;
        }
      }
    }

    bool lost = false;
    HRESULT lost_hr = S_OK;
    while (!stop_) {
      UINT32 next = 0;
      HRESULT hr = stream.capture->GetNextPacketSize(&next);
      if (FAILED(hr)) {
        lost = true;
        lost_hr = hr;
        break;
      }
      if (next == 0) break;
      BYTE* data = nullptr;
      UINT32 frames = 0;
      DWORD flags = 0;
      hr = stream.capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
      if (FAILED(hr)) {
        lost = true;
        lost_hr = hr;
        break;
      }
      BOOL endpoint_muted = FALSE;
      if (stream.volume) stream.volume->GetMute(&endpoint_muted);
      const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || endpoint_muted != FALSE || !data;
      stereo.assign(static_cast<size_t>(frames) * 2, 0.0f);
      if (!silent) {
        const int step = stream.format.bytes * stream.format.channels;
        for (UINT32 i = 0; i < frames; ++i) {
          const uint8_t* p = data + static_cast<size_t>(i) * step;
          const float left = stream.format.Read(p);
          const float right = stream.format.channels > 1 ? stream.format.Read(p + stream.format.bytes) : left;
          stereo[i * 2] = left;
          stereo[i * 2 + 1] = right;
        }
      }
      stream.capture->ReleaseBuffer(frames);

      resampled.clear();
      stream.resampler->Push(stereo.data(), frames, &resampled);
      accumulator.PushStereo(resampled.data(), resampled.size() / 2, silent, [&](const float* frame) {
        const int n = opus_encode_float(encoder, frame, kMicrophoneFrameSamples, packet.data(),
                                        static_cast<opus_int32>(packet.size()));
        if (n > 0 && static_cast<size_t>(n) <= kMicrophoneMaxOpusBytes && on_packet_ && !stop_) {
          on_packet_(packet.data(), static_cast<size_t>(n));
        }
      });
    }

    if (lost && !stop_) {
      AudioLog("mic capture: stream lost (0x%08lx)", static_cast<unsigned long>(lost_hr));
      if (lost_hr == E_ACCESSDENIED || IsMicrophonePermissionDenied()) {
        stream.Close();
        report_error(Error::kPermissionDenied);
        return;
      }
      if (!follow_default) {
        stream.Close();
        report_error(Error::kInputUnavailable);
        return;
      }
      const Error err = attempt_reopen_default();
      if (stop_) break;
      if (err != Error::kNone) {
        report_error(err);
        return;
      }
    }
  }

  stream.Close();
}

// MARK: - Capture

SystemAudioCapture::SystemAudioCapture(Send send) : send_(std::move(send)) {
  thread_ = std::thread([this] { Run(); });
}

SystemAudioCapture::~SystemAudioCapture() {
  stop_ = true;
  if (thread_.joinable()) thread_.join();
}

void SystemAudioCapture::Run() {
  const bool com_ok = SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  int error = 0;
  OpusEncoder* encoder = opus_encoder_create(kRate, kChannels, OPUS_APPLICATION_AUDIO, &error);
  if (!encoder) {
    if (com_ok) ::CoUninitialize();
    return;
  }
  opus_encoder_ctl(encoder, OPUS_SET_BITRATE(128000));
  std::vector<float> pcm;  // 48 kHz stereo, waiting to be encoded.
  std::vector<float> stereo;
  std::vector<uint8_t> packet(1500);
  // Reopens when the default device changes or goes away.
  while (!stop_) {
    IAudioClient* client = OpenClient();
    IAudioCaptureClient* capture = nullptr;
    WAVEFORMATEX* mix = nullptr;
    SampleFormat format;
    std::unique_ptr<Resampler> resampler;
    bool ok = false;
    if (client) {
      // Prefer the engine converting to 48 kHz stereo float for us.
      WAVEFORMATEXTENSIBLE want = FloatStereo48k();
      HRESULT hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                      AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                                          AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                      2000000, 0, &want.Format, nullptr);
      if (SUCCEEDED(hr)) {
        format = SampleFormat::Of(&want.Format);
      } else {
        SafeRelease(client);
        client = OpenClient();
        if (client && SUCCEEDED(client->GetMixFormat(&mix)) &&
            SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, 2000000, 0, mix,
                                         nullptr))) {
          format = SampleFormat::Of(mix);
        } else {
          SafeRelease(client);
        }
      }
      if (client && SUCCEEDED(client->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void**>(&capture))) &&
          SUCCEEDED(client->Start())) {
        ok = true;
        AudioLog("loopback capture: %d Hz, %d ch, %d-bit %s", format.rate, format.channels, format.bytes * 8,
                 format.is_float ? "float" : "int");
        resampler = std::make_unique<Resampler>(format.rate, kRate);
      }
    }
    if (mix) ::CoTaskMemFree(mix);
    bool lost = false;
    while (ok && !stop_ && !lost) {
      ::Sleep(10);
      UINT32 next = 0;
      while (!stop_) {
        HRESULT hr = capture->GetNextPacketSize(&next);
        if (FAILED(hr)) {
          lost = true;
          break;
        }
        if (next == 0) break;
        BYTE* data = nullptr;
        UINT32 frames = 0;
        DWORD flags = 0;
        if (FAILED(capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr))) {
          lost = true;
          break;
        }
        stereo.assign(static_cast<size_t>(frames) * 2, 0.0f);
        if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT) && data) {
          const int step = format.bytes * format.channels;
          for (UINT32 i = 0; i < frames; ++i) {
            const uint8_t* p = data + static_cast<size_t>(i) * step;
            const float left = format.Read(p);
            const float right = format.channels > 1 ? format.Read(p + format.bytes) : left;
            stereo[i * 2] = left;
            stereo[i * 2 + 1] = right;
          }
        }
        capture->ReleaseBuffer(frames);
        resampler->Push(stereo.data(), frames, &pcm);
      }
      // Encode whole 20 ms frames; silence sends nothing.
      size_t used = 0;
      while (pcm.size() - used >= kFrame * kChannels) {
        const float* frame = pcm.data() + used;
        used += kFrame * kChannels;
        float peak = 0;
        for (int i = 0; i < kFrame * kChannels; ++i) peak = (std::max)(peak, std::fabs(frame[i]));
        if (peak < 1e-5f) continue;
        const int n = opus_encode_float(encoder, frame, kFrame, packet.data(), static_cast<opus_int32>(packet.size()));
        if (n > 0) {
          send_(packet.data(), static_cast<size_t>(n));
          ++packets_;
        }
      }
      pcm.erase(pcm.begin(), pcm.begin() + used);
    }
    if (client) client->Stop();
    SafeRelease(capture);
    SafeRelease(client);
    pcm.clear();
    // No device (or it went away): look again shortly.
    for (int i = 0; i < 20 && !stop_; ++i) ::Sleep(50);
  }
  opus_encoder_destroy(encoder);
  if (com_ok) ::CoUninitialize();
}

// MARK: - Playback

struct RemoteAudioPlayer::Decoder {
  OpusDecoder* opus = nullptr;
  ~Decoder() {
    if (opus) opus_decoder_destroy(opus);
  }
};

RemoteAudioPlayer::RemoteAudioPlayer() : RemoteAudioPlayer(OnMicrophoneStatus{}) {}

RemoteAudioPlayer::RemoteAudioPlayer(OnMicrophoneStatus microphone_status)
    : decoder_(std::make_unique<Decoder>()), microphone_status_(std::move(microphone_status)) {
  int error = 0;
  decoder_->opus = opus_decoder_create(kRate, kChannels, &error);
  thread_ = std::thread([this] { Run(); });
}

RemoteAudioPlayer::~RemoteAudioPlayer() {
  stop_ = true;
  if (thread_.joinable()) thread_.join();
}

void RemoteAudioPlayer::Decode(const uint8_t* data, size_t size) {
  if (!decoder_->opus || size == 0) return;
  float pcm[5760 * kChannels];
  const int frames = opus_decode_float(decoder_->opus, data, static_cast<opus_int32>(size), pcm, 5760, 0);
  if (frames <= 0) return;
  std::lock_guard<std::mutex> lock(mutex_);
  pending_.insert(pending_.end(), pcm, pcm + static_cast<size_t>(frames) * kChannels);
  // Keep the delay short: at most 200 ms queued.
  const size_t cap = kRate * (microphone_status_ ? 120 : 200) / 1000 * kChannels;
  if (pending_.size() > cap) pending_.erase(pending_.begin(), pending_.begin() + (pending_.size() - cap));
}

void RemoteAudioPlayer::Run() {
  const bool virtual_microphone = static_cast<bool>(microphone_status_);
  const auto report = [this](MicrophoneStatus state) {
    if (microphone_status_ && !stop_) microphone_status_(state);
  };
  if (FAILED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
    report(MicrophoneStatus::kFailed);
    return;
  }
  struct Apartment {
    ~Apartment() { ::CoUninitialize(); }
  } apartment;

  ComPtr<IMMDeviceEnumerator> devices;
  ComPtr<IMMDevice> cable_input, cable_output;
  if (virtual_microphone) {
    devices = AudioDevices();
    if (!devices || !decoder_->opus) {
      report(MicrophoneStatus::kFailed);
      return;
    }
    cable_input = FindCableEndpoint(devices.Get(), eRender, kCableRender);
    cable_output = FindCableEndpoint(devices.Get(), eCapture, kCableCapture);
    if (!cable_input || !cable_output) {
      report(MicrophoneStatus::kMissing);
      return;
    }
    // The same virtual cable must not mix the host's sounds into the mic.
    if (CableIsDefaultOutput(devices.Get())) {
      report(MicrophoneStatus::kDefaultOutput);
      return;
    }
  }
  ScopedCableMicrophoneDefault default_input(devices.Get());
  const auto open = [&] { return virtual_microphone ? ActivateAudio(cable_input.Get()) : OpenClient(); };
  std::vector<float> chunk;
  std::vector<float> converted;
  while (!stop_) {
    IAudioClient* client = open();
    IAudioRenderClient* render = nullptr;
    WAVEFORMATEX* mix = nullptr;
    SampleFormat format;
    std::unique_ptr<Resampler> resampler;
    UINT32 buffer = 0;
    bool ok = false;
    if (client) {
      WAVEFORMATEXTENSIBLE want = FloatStereo48k();
      if (SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                       AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                       600000, 0, &want.Format, nullptr))) {
        format = SampleFormat::Of(&want.Format);
      } else {
        SafeRelease(client);
        client = open();
        if (client && SUCCEEDED(client->GetMixFormat(&mix)) &&
            SUCCEEDED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 600000, 0, mix, nullptr))) {
          format = SampleFormat::Of(mix);
        } else {
          SafeRelease(client);
        }
      }
      if (client && SUCCEEDED(client->GetBufferSize(&buffer)) &&
          SUCCEEDED(client->GetService(__uuidof(IAudioRenderClient), reinterpret_cast<void**>(&render))) &&
          SUCCEEDED(client->Start())) {
        ok = true;
        resampler = std::make_unique<Resampler>(kRate, format.rate);
        AudioLog("playback: %d Hz, %d ch, %d-bit %s", format.rate, format.channels, format.bytes * 8,
                 format.is_float ? "float" : "int");
      }
    }
    if (mix) ::CoTaskMemFree(mix);
    if (!ok) AudioLog("playback: no output device (%s)", client ? "start failed" : "no client");
    if (virtual_microphone && ok) report(MicrophoneStatus::kReady);
    auto cable_check = std::chrono::steady_clock::now() + std::chrono::seconds(1);
    auto failure = MicrophoneStatus::kFailed;
    bool primed = false;
    uint64_t played = 0, next_log = 1;
    while (ok && !stop_) {
      ::Sleep(10);
      if (stop_) break;
      if (virtual_microphone && std::chrono::steady_clock::now() >= cable_check) {
        DWORD state = 0;
        if (FAILED(cable_output->GetState(&state)) || state != DEVICE_STATE_ACTIVE) break;
        if (CableIsDefaultOutput(devices.Get())) {
          failure = MicrophoneStatus::kDefaultOutput;
          break;
        }
        cable_check = std::chrono::steady_clock::now() + std::chrono::seconds(1);
      }
      UINT32 padding = 0;
      if (FAILED(client->GetCurrentPadding(&padding))) break;
      const UINT32 room = buffer - padding;
      // As many 48 kHz frames as fit once converted to the device rate.
      const size_t want = static_cast<size_t>(static_cast<double>(room) * kRate / format.rate);
      {
        std::lock_guard<std::mutex> lock(mutex_);
        // Start after 40 ms queued, so a late packet does not click at once.
        if (!primed && pending_.size() < static_cast<size_t>(kRate / 25 * kChannels)) continue;
        primed = !pending_.empty();
        const size_t take = (std::min)(pending_.size(), want * kChannels) & ~size_t{1};
        chunk.assign(pending_.begin(), pending_.begin() + take);
        pending_.erase(pending_.begin(), pending_.begin() + take);
      }
      if (chunk.empty()) continue;
      // Wait for captured audio, so a denied or cancelled controller mic leaves the input alone.
      default_input.Use(cable_output.Get());
      converted.clear();
      resampler->Push(chunk.data(), chunk.size() / 2, &converted);
      const UINT32 frames = (std::min)(room, static_cast<UINT32>(converted.size() / 2));
      BYTE* out = nullptr;
      if (frames == 0) continue;
      if (FAILED(render->GetBuffer(frames, &out))) {
        if (virtual_microphone) break;
        continue;
      }
      const bool muted = muted_;
      const int step = format.bytes * format.channels;
      for (UINT32 i = 0; i < frames; ++i) {
        uint8_t* p = out + static_cast<size_t>(i) * step;
        for (int c = 0; c < format.channels; ++c) {
          const float v = muted ? 0.0f : converted[i * 2 + (c < 2 ? c : 0)];
          format.Write(p + c * format.bytes, c < 2 ? v : 0.0f);
        }
      }
      if (FAILED(render->ReleaseBuffer(frames, muted ? AUDCLNT_BUFFERFLAGS_SILENT : 0)) &&
          virtual_microphone) break;
      played += frames;
      if (played >= next_log) {
        AudioLog("played %llu frames%s", static_cast<unsigned long long>(played), muted ? " (muted)" : "");
        next_log += static_cast<uint64_t>(format.rate) * 5;
      }
    }
    if (client) {
      client->Stop();
      if (virtual_microphone) client->Reset();
    }
    SafeRelease(render);
    SafeRelease(client);
    if (virtual_microphone) {
      report(failure);
      return;
    }
    for (int i = 0; i < 20 && !stop_; ++i) ::Sleep(50);
  }
}

}  // namespace openremote_native
