// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_picture_surface.h"

#include <d3d11_1.h>
#include <dwmapi.h>
#include <dxgi1_6.h>

#include <algorithm>
#include <chrono>
#include <mutex>
#include <utility>


namespace openremote_native {
namespace {

using Microsoft::WRL::ComPtr;
using Clock = std::chrono::steady_clock;
constexpr wchar_t kClass[] = L"OpenRemotePictureSurface";
constexpr UINT kShow = WM_APP + 1, kDestroy = WM_APP + 2;
constexpr auto kSdrSpace = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
constexpr auto kHdrSpace = DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
constexpr auto kP010Space = DXGI_COLOR_SPACE_YCBCR_STUDIO_G2084_LEFT_P2020;
constexpr UINT kChainFlags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT;

DXGI_FORMAT ChainFormat(bool hdr) { return hdr ? DXGI_FORMAT_R10G10B10A2_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM; }

bool DeviceLost(HRESULT result) {
  return result == DXGI_ERROR_DEVICE_REMOVED || result == DXGI_ERROR_DEVICE_RESET || result == DXGI_ERROR_DEVICE_HUNG;
}

ComPtr<IDXGIAdapter1> FindHdrAdapter(HMONITOR monitor) {
  ComPtr<IDXGIFactory1> factory;
  if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return {};
  for (UINT index = 0;; ++index) {
    ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(index, &adapter))) return {};
    for (UINT output_index = 0;; ++output_index) {
      ComPtr<IDXGIOutput> output;
      if (FAILED(adapter->EnumOutputs(output_index, &output))) break;
      ComPtr<IDXGIOutput6> output6;
      DXGI_OUTPUT_DESC1 desc{};
      if (SUCCEEDED(output.As(&output6)) && SUCCEEDED(output6->GetDesc1(&desc)) &&
          desc.AttachedToDesktop && (!monitor || monitor == desc.Monitor) &&
          desc.ColorSpace == kHdrSpace) {
        return adapter;
      }
    }
  }
}

}  // namespace

// Shared by the HWND (which may outlive the surface by a message) and both
// threads. Never call into USER32 with the mutex held.
struct PictureSurface::Window {
  std::mutex mutex;
  HWND handle = nullptr;
  bool visible = false;  // Flutter gave it a place.
  bool cutouts = false;  // The texture shows through the clipped region.
  bool shown = false;    // It has a picture and is on the screen.
  bool closed = false;
  std::function<void()> changed;  // Platform thread only.
};

struct PictureSurface::Graphics {
  HWND window = nullptr;
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11DeviceContext> context;
  ComPtr<ID3D11VideoDevice> video;
  ComPtr<ID3D11VideoContext> blit;
  ComPtr<IDXGISwapChain3> chain;
  HANDLE waitable = nullptr;
  bool ready = false;  // Waited for, nothing presented since.
  Clock::time_point waiting_since{};
  int width = 0, height = 0;
  bool hdr = false;
  UINT present_count = 0;
  // Where the window was when HDR was last looked for, and the answer.
  HMONITOR monitor = nullptr;
  Clock::time_point probe_at{};

  // For the current sizes and formats.
  ComPtr<ID3D11VideoProcessorEnumerator> enumerator;
  ComPtr<ID3D11VideoProcessor> processor;
  DXGI_FORMAT source_format = DXGI_FORMAT_UNKNOWN;
  UINT source_width = 0, source_height = 0;
  bool bt709 = true, full_range = false;
  ComPtr<ID3D11Texture2D> target;
  ComPtr<ID3D11VideoProcessorOutputView> target_view;
  struct Input {
    ComPtr<ID3D11Texture2D> texture;
    UINT slice;
    ComPtr<ID3D11VideoProcessorInputView> view;
  };
  std::vector<Input> inputs;

  ~Graphics() {
    if (waitable) ::CloseHandle(waitable);
  }

  void ResetProcessor() {
    inputs.clear();
    target_view.Reset();
    processor.Reset();
    enumerator.Reset();
  }

  // Same window, same chain: only its buffers change. The compositor keeps the
  // last picture until the next Present.
  HRESULT Configure(int w, int h, bool use_hdr) {
    if (w == width && h == height && use_hdr == hdr) return S_OK;
    ResetProcessor();
    target.Reset();
    context->Flush();  // ResizeBuffers needs the old buffers gone.
    HRESULT result = chain->ResizeBuffers(0, w, h, ChainFormat(use_hdr), kChainFlags);
    if (FAILED(result)) return result;
    width = w;
    height = h;
    return SetSpace(use_hdr);
  }

  HRESULT SetSpace(bool use_hdr) {
    const auto space = use_hdr ? kHdrSpace : kSdrSpace;
    UINT support = 0;
    if (use_hdr && (FAILED(chain->CheckColorSpaceSupport(space, &support)) ||
                    !(support & DXGI_SWAP_CHAIN_COLOR_SPACE_SUPPORT_FLAG_PRESENT))) return E_FAIL;
    const HRESULT result = chain->SetColorSpace1(space);
    if (SUCCEEDED(result)) hdr = use_hdr;
    return result;
  }

  bool Processor(const D3D11_TEXTURE2D_DESC& source) {
    if (processor && source.Width == source_width && source.Height == source_height &&
        source.Format == source_format) return true;
    ResetProcessor();
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
    content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    content.InputWidth = source.Width;
    content.InputHeight = source.Height;
    content.OutputWidth = width;
    content.OutputHeight = height;
    content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
    if (FAILED(video->CreateVideoProcessorEnumerator(&content, &enumerator))) return false;
    ComPtr<ID3D11VideoContext1> colors;
    if (hdr) {
      ComPtr<ID3D11VideoProcessorEnumerator1> formats;
      BOOL supported = FALSE;
      if (FAILED(enumerator.As(&formats)) || FAILED(blit.As(&colors)) ||
          FAILED(formats->CheckVideoProcessorFormatConversion(source.Format, kP010Space, ChainFormat(true), kHdrSpace,
                                                              &supported)) || !supported) return false;
    }
    if (FAILED(video->CreateVideoProcessor(enumerator.Get(), 0, &processor))) return false;
    // No auto processing (it can soften text or shift colours).
    blit->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);
    if (hdr) {
      colors->VideoProcessorSetStreamColorSpace1(processor.Get(), 0, kP010Space);
      colors->VideoProcessorSetOutputColorSpace1(processor.Get(), kHdrSpace);
    } else {
      D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb{};
      rgb.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
      blit->VideoProcessorSetOutputColorSpace(processor.Get(), &rgb);
      SetStreamSpace();
    }
    source_width = source.Width;
    source_height = source.Height;
    source_format = source.Format;
    return true;
  }

  // The same conversion as VideoSurfaces: both paths show the same colours.
  void SetStreamSpace() {
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE yuv{};
    yuv.YCbCr_Matrix = bt709 ? 1 : 0;
    yuv.Nominal_Range = full_range ? D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255
                                   : D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
    blit->VideoProcessorSetStreamColorSpace(processor.Get(), 0, &yuv);
  }

  ID3D11VideoProcessorInputView* InputView(ID3D11Texture2D* texture, UINT slice) {
    for (auto& input : inputs) {
      if (input.texture.Get() == texture && input.slice == slice) return input.view.Get();
    }
    if (inputs.size() >= 32) inputs.clear();
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC desc{};
    desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    desc.Texture2D.ArraySlice = slice;
    Input input{texture, slice, nullptr};
    if (FAILED(video->CreateVideoProcessorInputView(texture, enumerator.Get(), &desc, &input.view))) return nullptr;
    inputs.push_back(std::move(input));
    return inputs.back().view.Get();
  }

  bool Draw(const DecodedPicture& picture) {
    D3D11_TEXTURE2D_DESC desc{};
    picture.texture->GetDesc(&desc);
    const bool format = hdr ? desc.Format == DXGI_FORMAT_P010
                            : desc.Format == DXGI_FORMAT_NV12 || desc.Format == DXGI_FORMAT_AYUV;
    if (!format || picture.slice >= desc.ArraySize) return false;
    const bool space = picture.bt709 != bt709 || picture.full_range != full_range;
    bt709 = picture.bt709;
    full_range = picture.full_range;
    if (!Processor(desc)) return false;
    if (space && !hdr) SetStreamSpace();
    if (!target && FAILED(chain->GetBuffer(0, IID_PPV_ARGS(&target)))) return false;
    if (!target_view) {
      D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out{};
      out.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
      if (FAILED(video->CreateVideoProcessorOutputView(target.Get(), enumerator.Get(), &out, &target_view))) return false;
    }
    auto* input = InputView(picture.texture.Get(), picture.slice);
    if (!input) return false;
    const RECT from{picture.left, picture.top, picture.left + picture.width, picture.top + picture.height};
    const RECT to{0, 0, width, height};
    blit->VideoProcessorSetStreamSourceRect(processor.Get(), 0, TRUE, &from);
    blit->VideoProcessorSetStreamDestRect(processor.Get(), 0, TRUE, &to);
    blit->VideoProcessorSetOutputTargetRect(processor.Get(), TRUE, &to);
    D3D11_VIDEO_PROCESSOR_STREAM stream{};
    stream.Enable = TRUE;
    stream.pInputSurface = input;
    return SUCCEEDED(blit->VideoProcessorBlt(processor.Get(), target_view.Get(), 0, 1, &stream));
  }
};

bool PictureSurface::HasHDROutput() { return FindHdrAdapter(nullptr) != nullptr; }

PictureSurface::PictureSurface(HWND parent, std::function<void()> changed)
    : home_(parent), parent_(parent), window_(std::make_shared<Window>()) {
  window_->changed = std::move(changed);
}

PictureSurface::~PictureSurface() {
  graphics_.reset();
  HWND handle = nullptr;
  {
    std::lock_guard<std::mutex> lock(window_->mutex);
    window_->closed = true;
    handle = window_->handle;
  }
  // Only its own thread may destroy a window.
  if (handle) ::PostMessageW(handle, kDestroy, 0, 0);
}

LRESULT CALLBACK PictureSurface::WindowProc(HWND handle, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == WM_NCCREATE) {
    const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    auto* shared = static_cast<std::shared_ptr<Window>*>(create->lpCreateParams);
    ::SetWindowLongPtrW(handle, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(new std::shared_ptr<Window>(*shared)));
  }
  auto* held = reinterpret_cast<std::shared_ptr<Window>*>(::GetWindowLongPtrW(handle, GWLP_USERDATA));
  switch (message) {
    case WM_NCHITTEST:
      return HTTRANSPARENT;
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_ERASEBKGND:
      return 1;
    case kShow: {
      if (!held) return 0;
      const auto window = *held;
      {
        std::lock_guard<std::mutex> lock(window->mutex);
        if (window->closed || !window->visible || window->shown) return 0;
        window->shown = true;
      }
      ::ShowWindow(handle, SW_SHOWNOACTIVATE);
      // What was presented to the hidden window may have been dropped.
      if (window->changed) window->changed();
      return 0;
    }
    case kDestroy:
      ::DestroyWindow(handle);
      return 0;
    case WM_NCDESTROY:
      ::SetWindowLongPtrW(handle, GWLP_USERDATA, 0);
      if (held) {
        {
          std::lock_guard<std::mutex> lock((*held)->mutex);
          (*held)->handle = nullptr;
          (*held)->visible = (*held)->shown = false;
        }
        delete held;
      }
      break;
  }
  return ::DefWindowProcW(handle, message, wparam, lparam);
}

bool PictureSurface::OpenWindow() {
  if (window_->handle) return true;
  static std::once_flag registered;
  static bool valid = false;
  std::call_once(registered, [] {
    WNDCLASSW wc{};
    wc.lpfnWndProc = WindowProc;
    wc.hInstance = ::GetModuleHandleW(nullptr);
    wc.lpszClassName = kClass;
    valid = ::RegisterClassW(&wc) != 0;
  });
  const HWND parent = parent_;
  if (!valid || !::IsWindow(parent)) return false;
  // Shown once it has a picture.
  HWND handle = ::CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TRANSPARENT, kClass, L"", WS_CHILD | WS_CLIPSIBLINGS,
                                  0, 0, 0, 0, parent, nullptr, ::GetModuleHandleW(nullptr), &window_);
  std::lock_guard<std::mutex> lock(window_->mutex);
  window_->handle = handle;
  return handle != nullptr;
}

void PictureSurface::SetBounds(const RECT& bounds, const std::vector<RECT>& exclusions) {
  home_bounds_ = bounds;
  home_exclusions_ = exclusions;
  if (parent_ == home_) PutWindow(bounds, exclusions);
}

void PictureSurface::SetHost(HWND host, const RECT& bounds) {
  if (!host) host = home_;
  if (parent_ != host) {
    // A new window and chain: the old ones stay behind with their parent, and
    // the new window appears with its first picture.
    parent_ = host;
    if (const HWND old = handle()) ::DestroyWindow(old);
  }
  if (host == home_) {
    PutWindow(home_bounds_, home_exclusions_);
  } else {
    PutWindow(bounds, {});
  }
}

HWND PictureSurface::handle() const {
  std::lock_guard<std::mutex> lock(window_->mutex);
  return window_->handle;
}

void PictureSurface::PutWindow(const RECT& bounds, const std::vector<RECT>& exclusions) {
  const auto hide = [this] {
    HWND handle = nullptr;
    {
      std::lock_guard<std::mutex> lock(window_->mutex);
      handle = window_->handle;
      window_->visible = window_->shown = false;
    }
    if (handle) ::ShowWindow(handle, SW_HIDE);
    if (window_->changed) window_->changed();
  };
  if (window_->closed) return;
  // A hidden window leaves the picture to Flutter's texture.
  if (bounds.right <= bounds.left || bounds.bottom <= bounds.top || !OpenWindow()) return hide();
  const int width = bounds.right - bounds.left, height = bounds.bottom - bounds.top;
  HRGN visible = ::CreateRectRgn(0, 0, width, height);
  if (!visible) return hide();
  bool cutouts = false;
  for (const auto& box : exclusions) {
    RECT overlap{};
    if (!::IntersectRect(&overlap, &bounds, &box)) continue;
    HRGN hole = ::CreateRectRgn(overlap.left - bounds.left, overlap.top - bounds.top,
                                overlap.right - bounds.left, overlap.bottom - bounds.top);
    if (hole) {
      ::CombineRgn(visible, visible, hole, RGN_DIFF);
      cutouts = true;
      ::DeleteObject(hole);
    }
  }
  const HWND handle = window_->handle;
  if (!::SetWindowRgn(handle, visible, TRUE)) {  // Owns the region on success.
    ::DeleteObject(visible);
    return hide();
  }
  if (!::SetWindowPos(handle, HWND_TOP, bounds.left, bounds.top, width, height, SWP_NOACTIVATE | SWP_NOOWNERZORDER)) {
    return hide();
  }
  bool appeared = false, exposed = false;
  {
    std::lock_guard<std::mutex> lock(window_->mutex);
    appeared = !std::exchange(window_->visible, true);
    exposed = !std::exchange(window_->cutouts, cutouts) && cutouts;
  }
  // The chain stretches with the window: moving and resizing need no redraw.
  if ((appeared || exposed) && window_->changed) window_->changed();
}

void PictureSurface::Close() {
  HWND handle = nullptr;
  {
    std::lock_guard<std::mutex> lock(window_->mutex);
    window_->closed = true;
    window_->visible = window_->shown = false;
    handle = window_->handle;
  }
  window_->changed = nullptr;
  if (handle) ::ShowWindow(handle, SW_HIDE);
}

PictureSurface::Place PictureSurface::place() const {
  bool covered;
  {
    std::lock_guard<std::mutex> lock(window_->mutex);
    if (window_->closed || !window_->visible || !window_->handle) return Place::kNone;
    covered = window_->shown && !window_->cutouts;
  }
  const HWND parent = parent_;
  if (!::IsWindowVisible(parent) || ::IsIconic(::GetAncestor(parent, GA_ROOT))) return Place::kMinimized;
  return covered ? Place::kWindow : Place::kWindowWithTexture;
}

PictureSurface::Ready PictureSurface::WaitReady() {
  if (graphics_ && graphics_->window != handle()) Release();  // It moved to another host.
  if (!graphics_ || graphics_->ready) return Ready::kYes;
  auto& g = *graphics_;
  const auto now = Clock::now();
  if (g.waiting_since == Clock::time_point{}) g.waiting_since = now;
  if (::WaitForSingleObject(g.waitable, 50) == WAIT_OBJECT_0) {
    g.ready = true;
    g.waiting_since = {};
    return Ready::kYes;
  }
  // The display may be off. After that, or a lost signal, only a new chain
  // is sure to wake up.
  return Clock::now() - g.waiting_since > std::chrono::seconds(1) ? Ready::kStuck : Ready::kNotYet;
}

PictureSurface::Result PictureSurface::OpenGraphics(const DecodedPicture& picture, HWND window) {
  auto next = std::make_unique<Graphics>();
  next->window = window;
  picture.texture->GetDevice(&next->device);
  next->device->GetImmediateContext(&next->context);
  ComPtr<IDXGIDevice> dxgi;
  ComPtr<IDXGIAdapter> adapter;
  ComPtr<IDXGIFactory2> factory;
  if (FAILED(next->device.As(&dxgi)) || FAILED(dxgi->GetAdapter(&adapter)) ||
      FAILED(adapter->GetParent(IID_PPV_ARGS(&factory))) || FAILED(next->device.As(&next->video)) ||
      FAILED(next->context.As(&next->blit))) return Result::kFailed;
  DXGI_SWAP_CHAIN_DESC1 desc{};
  desc.Width = picture.width;
  desc.Height = picture.height;
  desc.Format = ChainFormat(picture.hdr);
  desc.SampleDesc.Count = 1;
  desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
  // On the screen, taken by the compositor and being drawn. The frame latency
  // below, not this, limits what queues.
  desc.BufferCount = 3;
  desc.Scaling = DXGI_SCALING_STRETCH;
  desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
  desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
  desc.Flags = kChainFlags;
  ComPtr<IDXGISwapChain1> chain;
  const HRESULT result = factory->CreateSwapChainForHwnd(next->device.Get(), window, &desc, nullptr, nullptr, &chain);
  if (FAILED(result)) return DeviceLost(result) ? Result::kDeviceLost : Result::kFailed;
  factory->MakeWindowAssociation(window, DXGI_MWA_NO_WINDOW_CHANGES | DXGI_MWA_NO_ALT_ENTER);
  if (FAILED(chain.As(&next->chain)) || FAILED(next->chain->SetMaximumFrameLatency(1)) ||
      !(next->waitable = next->chain->GetFrameLatencyWaitableObject())) return Result::kFailed;
  next->width = picture.width;
  next->height = picture.height;
  if (FAILED(next->SetSpace(picture.hdr))) return picture.hdr ? Result::kNoHdr : Result::kFailed;
  if (::WaitForSingleObject(next->waitable, 100) != WAIT_OBJECT_0) return Result::kFailed;
  next->ready = true;
  graphics_ = std::move(next);
  return Result::kPresented;
}

PictureSurface::Result PictureSurface::Present(const DecodedPicture& picture,
                                               const std::function<bool(ID3D11Texture2D*)>& ready) {
  const HWND window = handle();
  if (!window || !picture.texture || picture.width < 2 || picture.height < 2 || picture.width > 8192 ||
      picture.height > 8192) return Result::kFailed;
  ComPtr<ID3D11Device> device;
  picture.texture->GetDevice(&device);
  if (graphics_ && (graphics_->device != device || graphics_->window != window)) Release();
  if (picture.hdr) {
    // Windows may leave HDR, or the window move to a screen without it.
    const auto monitor = ::MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
    const auto now = Clock::now();
    if (!graphics_ || graphics_->probe_at <= now || graphics_->monitor != monitor) {
      const auto display = monitor ? FindHdrAdapter(monitor) : nullptr;
      ComPtr<IDXGIDevice> dxgi;
      ComPtr<IDXGIAdapter> decoder;
      DXGI_ADAPTER_DESC shows{}, decodes{};
      if (!display || FAILED(device.As(&dxgi)) || FAILED(dxgi->GetAdapter(&decoder)) ||
          FAILED(display->GetDesc(&shows)) || FAILED(decoder->GetDesc(&decodes)) ||
          shows.AdapterLuid.HighPart != decodes.AdapterLuid.HighPart ||
          shows.AdapterLuid.LowPart != decodes.AdapterLuid.LowPart) return Result::kNoHdr;
      if (graphics_) {
        graphics_->monitor = monitor;
        graphics_->probe_at = now + std::chrono::milliseconds(500);
      }
    }
  }
  if (!graphics_) {
    if (const auto opened = OpenGraphics(picture, window); opened != Result::kPresented) {
      // A window takes another chain only when the last one is really gone.
      ComPtr<ID3D11DeviceContext> context;
      device->GetImmediateContext(&context);
      context->Flush();
      return opened;
    }
  }
  auto& g = *graphics_;
  const auto failed = [&](HRESULT result) {
    const bool lost = DeviceLost(result) || FAILED(g.device->GetDeviceRemovedReason());
    Release();
    return lost ? Result::kDeviceLost : picture.hdr ? Result::kNoHdr : Result::kFailed;
  };
  if (const HRESULT result = g.Configure(picture.width, picture.height, picture.hdr); FAILED(result)) {
    return failed(result);
  }
  if (!g.Draw(picture)) return failed(S_OK);
  if (ready && !ready(g.target.Get())) return Result::kSkipped;
  const HRESULT result = g.chain->Present(1, DXGI_PRESENT_DO_NOT_WAIT);
  if (result == DXGI_ERROR_WAS_STILL_DRAWING) {
    return Result::kBusy;
  }
  if (FAILED(result)) return failed(result);
  g.ready = false;
  g.chain->GetLastPresentCount(&g.present_count);
  bool show = false;
  {
    std::lock_guard<std::mutex> lock(window_->mutex);
    show = window_->visible && !window_->shown;
  }
  if (show) ::PostMessageW(window, kShow, 0, 0);
  return Result::kPresented;
}

UINT PictureSurface::present_count() const { return graphics_ ? graphics_->present_count : 0; }

bool PictureSurface::LastDisplayed(Displayed* displayed) const {
  DXGI_FRAME_STATISTICS stats{};
  if (!graphics_) return false;
  const HRESULT result = graphics_->chain->GetFrameStatistics(&stats);
  if (FAILED(result) || !stats.PresentCount) return false;
  displayed->present_count = stats.PresentCount;
  displayed->at_qpc = stats.SyncQPCTime.QuadPart;
  return true;
}

void PictureSurface::Release() {
  if (!graphics_) return;
  // The window keeps one chain at a time: let this one go before the next.
  graphics_->ResetProcessor();
  graphics_->target.Reset();
  graphics_->chain.Reset();
  graphics_->context->Flush();
  graphics_.reset();
}

}  // namespace openremote_native
