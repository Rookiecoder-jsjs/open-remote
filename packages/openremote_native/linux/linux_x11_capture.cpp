// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "linux_x11_capture.h"

#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XShm.h>
#include <X11/extensions/Xdamage.h>
#include <X11/extensions/Xfixes.h>
#include <X11/extensions/Xrandr.h>
#include <poll.h>
#include <sys/ipc.h>
#include <sys/shm.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace openremote_linux {

namespace {

std::atomic<int> g_x11_error_code{0};

int CaptureX11ErrorHandler(Display*, XErrorEvent* ev) {
  if (ev) g_x11_error_code.store(ev->error_code, std::memory_order_relaxed);
  return 0;
}

int QueryOutputRefreshMilliHz(Display* dpy, XRRScreenResources* res, RROutput output) {
  if (!res || output == None) return 60000;
  XRROutputInfo* out_info = XRRGetOutputInfo(dpy, res, output);
  if (!out_info) return 60000;
  int mhz = 60000;
  if (out_info->crtc != None) {
    if (XRRCrtcInfo* crtc = XRRGetCrtcInfo(dpy, res, out_info->crtc)) {
      for (int i = 0; i < res->nmode; ++i) {
        if (res->modes[i].id == crtc->mode) {
          const auto& m = res->modes[i];
          if (m.hTotal > 0 && m.vTotal > 0 && m.dotClock > 0) {
            const double rate =
                static_cast<double>(m.dotClock) / (static_cast<double>(m.hTotal) * static_cast<double>(m.vTotal));
            const int candidate = static_cast<int>(std::lround(rate * 1000.0));
            if (candidate >= 1000 && candidate <= 1000000) mhz = candidate;
          }
          break;
        }
      }
      XRRFreeCrtcInfo(crtc);
    }
  }
  XRRFreeOutputInfo(out_info);
  return mhz;
}

void CompositeCursorBGRA(Display* dpy, const MonitorInfo& mon, CapturedFrame& frame) {
  XFixesCursorImage* cur = XFixesGetCursorImage(dpy);
  if (!cur) return;
  if (cur->width == 0 || cur->height == 0 || !cur->pixels) {
    XFree(cur);
    return;
  }
  const int base_x = static_cast<int>(cur->x) - static_cast<int>(cur->xhot) - mon.x;
  const int base_y = static_cast<int>(cur->y) - static_cast<int>(cur->yhot) - mon.y;
  for (int cy = 0; cy < static_cast<int>(cur->height); ++cy) {
    const int dy = base_y + cy;
    if (dy < 0 || dy >= frame.height) continue;
    uint8_t* row = frame.bgra.data() + static_cast<size_t>(dy) * frame.stride;
    for (int cx = 0; cx < static_cast<int>(cur->width); ++cx) {
      const int dx = base_x + cx;
      if (dx < 0 || dx >= frame.width) continue;
      // On LP64 Linux, XFixesCursorImage::pixels is unsigned long* carrying premultiplied ARGB in low 32 bits.
      const uint32_t px = static_cast<uint32_t>(cur->pixels[cy * cur->width + cx] & 0xffffffffu);
      const uint32_t a = (px >> 24) & 0xffu;
      if (a == 0) continue;
      const uint32_t r = (px >> 16) & 0xffu;
      const uint32_t g = (px >> 8) & 0xffu;
      const uint32_t b = px & 0xffu;
      uint8_t* dst = row + dx * 4;
      if (a == 255) {
        dst[0] = static_cast<uint8_t>(b);
        dst[1] = static_cast<uint8_t>(g);
        dst[2] = static_cast<uint8_t>(r);
        dst[3] = 255;
      } else {
        const uint32_t inv = 255u - a;
        dst[0] = static_cast<uint8_t>(std::min<uint32_t>(255u, b + (dst[0] * inv + 127u) / 255u));
        dst[1] = static_cast<uint8_t>(std::min<uint32_t>(255u, g + (dst[1] * inv + 127u) / 255u));
        dst[2] = static_cast<uint8_t>(std::min<uint32_t>(255u, r + (dst[2] * inv + 127u) / 255u));
        dst[3] = 255;
      }
    }
  }
  XFree(cur);
}

}  // namespace

std::string SanitizeDisplayId(const std::string& raw, int fallback_index) {
  std::string out;
  out.reserve(32);
  for (char c : raw) {
    if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '_') {
      out.push_back(c);
    } else if (c == '.' || c == ':' || c == '/' || c == ' ') {
      out.push_back('_');
    }
    if (out.size() == 32) break;
  }
  if (out.empty()) out = "display-" + std::to_string(fallback_index);
  return out;
}

struct X11Capture::Impl {
  Display* dpy = nullptr;
  int screen = 0;
  Window root = None;
  Visual* visual = nullptr;
  int depth = 24;

  bool has_shm = false;
  bool has_damage = false;
  int damage_event_base = 0;
  Damage damage = None;

  bool has_randr = false;
  int randr_event_base = 0;
  bool has_xfixes = false;

  // MIT-SHM buffer.
  XImage* shm_img = nullptr;
  XShmSegmentInfo shm_info{};
  bool shm_attached = false;
  int shm_w = 0;
  int shm_h = 0;

  std::vector<MonitorInfo> monitors;
  std::string active_id;
  bool dirty = true;

  void ReleaseShm() {
    if (shm_attached && dpy) {
      XShmDetach(dpy, &shm_info);
      XSync(dpy, False);
      shm_attached = false;
    }
    if (shm_img) {
      XDestroyImage(shm_img);
      shm_img = nullptr;
    }
    if (shm_info.shmaddr && shm_info.shmaddr != reinterpret_cast<char*>(-1)) {
      shmdt(shm_info.shmaddr);
      shm_info.shmaddr = nullptr;
    }
    if (shm_info.shmid >= 0) {
      shmctl(shm_info.shmid, IPC_RMID, nullptr);
      shm_info.shmid = -1;
    }
    shm_w = shm_h = 0;
  }

  bool EnsureShm(int width, int height) {
    if (!has_shm) return false;
    if (shm_attached && shm_img && shm_w == width && shm_h == height) return true;
    ReleaseShm();
    shm_info = {};
    shm_info.shmid = -1;

    XErrorHandler prev = XSetErrorHandler(CaptureX11ErrorHandler);
    g_x11_error_code.store(0, std::memory_order_relaxed);
    shm_img = XShmCreateImage(dpy, visual, static_cast<unsigned>(depth), ZPixmap, nullptr,
                              &shm_info, static_cast<unsigned>(width), static_cast<unsigned>(height));
    if (!shm_img || shm_img->bits_per_pixel != 32) {
      XSetErrorHandler(prev);
      ReleaseShm();
      return false;
    }
    const size_t bytes = static_cast<size_t>(shm_img->bytes_per_line) * static_cast<size_t>(shm_img->height);
    shm_info.shmid = shmget(IPC_PRIVATE, bytes, IPC_CREAT | 0600);
    if (shm_info.shmid < 0) {
      XSetErrorHandler(prev);
      ReleaseShm();
      return false;
    }
    shm_info.shmaddr = static_cast<char*>(shmat(shm_info.shmid, nullptr, 0));
    if (shm_info.shmaddr == reinterpret_cast<char*>(-1)) {
      shm_info.shmaddr = nullptr;
      XSetErrorHandler(prev);
      ReleaseShm();
      return false;
    }
    shm_img->data = shm_info.shmaddr;
    shm_info.readOnly = False;
    const Status attached = XShmAttach(dpy, &shm_info);
    XSync(dpy, False);
    // Mark for auto-removal on detach/exit so crash never leaks SysV SHM.
    shmctl(shm_info.shmid, IPC_RMID, nullptr);
    shm_info.shmid = -1;
    XSetErrorHandler(prev);
    if (!attached || g_x11_error_code.load(std::memory_order_relaxed) != 0) {
      ReleaseShm();
      return false;
    }
    shm_attached = true;
    shm_w = width;
    shm_h = height;
    return true;
  }

  std::vector<MonitorInfo> RefreshMonitors() {
    std::vector<MonitorInfo> out;
    if (has_randr) {
      int major = 0, minor = 0;
      if (XRRQueryVersion(dpy, &major, &minor) && (major > 1 || (major == 1 && minor >= 5))) {
        int count = 0;
        XRRMonitorInfo* list = XRRGetMonitors(dpy, root, True, &count);
        XRRScreenResources* res = XRRGetScreenResourcesCurrent(dpy, root);
        if (list) {
          for (int i = 0; i < count; ++i) {
            if (list[i].width <= 0 || list[i].height <= 0) continue;
            MonitorInfo m;
            char* atom_name = list[i].name != None ? XGetAtomName(dpy, list[i].name) : nullptr;
            const std::string raw_name = atom_name ? std::string(atom_name) : ("Display-" + std::to_string(i + 1));
            if (atom_name) XFree(atom_name);
            m.id = SanitizeDisplayId(raw_name, i);
            // Deduplicate IDs if two outputs sanitize identically.
            int suffix = 2;
            const std::string base = m.id;
            while (std::any_of(out.begin(), out.end(), [&](const MonitorInfo& other) { return other.id == m.id; })) {
              m.id = SanitizeDisplayId(base + "_" + std::to_string(suffix++), i);
            }
            m.name = raw_name;
            m.x = list[i].x;
            m.y = list[i].y;
            m.width = list[i].width;
            m.height = list[i].height;
            m.primary = list[i].primary != 0;
            if (list[i].noutput > 0 && list[i].outputs) {
              m.refresh_millihz = QueryOutputRefreshMilliHz(dpy, res, list[i].outputs[0]);
            }
            out.push_back(std::move(m));
          }
          XRRFreeMonitors(list);
        }
        if (res) XRRFreeScreenResources(res);
      }
    }
    if (out.empty()) {
      XWindowAttributes attrs{};
      XGetWindowAttributes(dpy, root, &attrs);
      MonitorInfo m;
      m.id = "screen-0";
      m.name = "X11 Screen 0";
      m.x = 0;
      m.y = 0;
      m.width = attrs.width > 0 ? attrs.width : DisplayWidth(dpy, screen);
      m.height = attrs.height > 0 ? attrs.height : DisplayHeight(dpy, screen);
      m.primary = true;
      m.refresh_millihz = 60000;
      out.push_back(std::move(m));
    }
    if (std::none_of(out.begin(), out.end(), [](const MonitorInfo& m) { return m.primary; })) {
      out.front().primary = true;
    }
    monitors = out;
    if (active_id.empty() ||
        std::none_of(monitors.begin(), monitors.end(), [&](const MonitorInfo& m) { return m.id == active_id; })) {
      const auto prim = std::find_if(monitors.begin(), monitors.end(), [](const MonitorInfo& m) { return m.primary; });
      active_id = (prim != monitors.end()) ? prim->id : monitors.front().id;
    }
    return monitors;
  }
};

X11Capture::X11Capture() : impl_(new Impl()) {
  impl_->shm_info.shmid = -1;
}

X11Capture::~X11Capture() {
  Close();
  delete impl_;
}

bool X11Capture::Open(const std::string& display_name) {
  Close();
  impl_->dpy = XOpenDisplay(display_name.empty() ? nullptr : display_name.c_str());
  if (!impl_->dpy) {
    std::fprintf(stderr, "x11_capture: XOpenDisplay failed (DISPLAY=%s)\n",
                 display_name.empty() ? (std::getenv("DISPLAY") ? std::getenv("DISPLAY") : "<unset>")
                                      : display_name.c_str());
    return false;
  }
  impl_->screen = DefaultScreen(impl_->dpy);
  impl_->root = RootWindow(impl_->dpy, impl_->screen);
  impl_->visual = DefaultVisual(impl_->dpy, impl_->screen);
  impl_->depth = DefaultDepth(impl_->dpy, impl_->screen);

  int err_base = 0;
  impl_->has_shm = XShmQueryExtension(impl_->dpy) != 0;
  impl_->has_randr = XRRQueryExtension(impl_->dpy, &impl_->randr_event_base, &err_base) != 0;
  if (impl_->has_randr) {
    XRRSelectInput(impl_->dpy, impl_->root,
                   RRScreenChangeNotifyMask | RRCrtcChangeNotifyMask | RROutputChangeNotifyMask);
  }
  impl_->has_damage = XDamageQueryExtension(impl_->dpy, &impl_->damage_event_base, &err_base) != 0;
  if (impl_->has_damage) {
    impl_->damage = XDamageCreate(impl_->dpy, impl_->root, XDamageReportBoundingBox);
  }
  int fixes_ev = 0, fixes_err = 0;
  impl_->has_xfixes = XFixesQueryExtension(impl_->dpy, &fixes_ev, &fixes_err) != 0;

  impl_->RefreshMonitors();
  capture_name_ = impl_->has_shm ? "X11 XShm" : "X11 GetImage";
  impl_->dirty = true;
  XFlush(impl_->dpy);
  return true;
}

void X11Capture::Close() {
  if (!impl_ || !impl_->dpy) return;
  impl_->ReleaseShm();
  if (impl_->damage != None) {
    XDamageDestroy(impl_->dpy, impl_->damage);
    impl_->damage = None;
  }
  XCloseDisplay(impl_->dpy);
  impl_->dpy = nullptr;
  impl_->monitors.clear();
}

bool X11Capture::IsOpen() const { return impl_ && impl_->dpy != nullptr; }

std::vector<MonitorInfo> X11Capture::Monitors() {
  if (!IsOpen()) return {};
  return impl_->RefreshMonitors();
}

bool X11Capture::SelectMonitor(const std::string& id) {
  if (!IsOpen()) return false;
  impl_->RefreshMonitors();
  const auto it = std::find_if(impl_->monitors.begin(), impl_->monitors.end(),
                               [&](const MonitorInfo& m) { return m.id == id; });
  if (it == impl_->monitors.end()) return false;
  impl_->active_id = id;
  impl_->dirty = true;
  return true;
}

MonitorInfo X11Capture::ActiveMonitor() const {
  if (!impl_ || impl_->monitors.empty()) return {};
  for (const auto& m : impl_->monitors) {
    if (m.id == impl_->active_id) return m;
  }
  return impl_->monitors.front();
}

bool X11Capture::WaitForDamage(int timeout_ms, bool* layout_changed, bool, bool force) {
  if (layout_changed) *layout_changed = false;
  if (!IsOpen()) return false;

  auto drain = [&]() {
    while (XPending(impl_->dpy) > 0) {
      XEvent ev{};
      XNextEvent(impl_->dpy, &ev);
      if (impl_->has_damage && ev.type == impl_->damage_event_base + XDamageNotify) {
        impl_->dirty = true;
      } else if (impl_->has_randr &&
                 (ev.type == impl_->randr_event_base + RRScreenChangeNotify ||
                  ev.type == impl_->randr_event_base + RRNotify)) {
        XRRUpdateConfiguration(&ev);
        impl_->RefreshMonitors();
        impl_->dirty = true;
        if (layout_changed) *layout_changed = true;
      }
    }
  };

  drain();
  if (force || impl_->dirty || !impl_->has_damage) return true;
  // When the deadline has passed with no damage, keep blocking on events.
  if (timeout_ms == 0) timeout_ms = 16;

  if (timeout_ms > 0) {
    struct pollfd pfd{};
    pfd.fd = ConnectionNumber(impl_->dpy);
    pfd.events = POLLIN;
    if (::poll(&pfd, 1, timeout_ms) > 0) {
      drain();
    }
  }
  return impl_->dirty;
}

bool X11Capture::Grab(CapturedFrame& out_frame, bool draw_cursor) {
  if (!IsOpen()) return false;
  out_frame.borrowed = nullptr;
  const MonitorInfo mon = ActiveMonitor();
  if (mon.width <= 0 || mon.height <= 0) return false;

  // Clear XDamage before reading pixels so concurrent repaints trigger the next notify.
  if (impl_->has_damage && impl_->damage != None) {
    XDamageSubtract(impl_->dpy, impl_->damage, None, None);
  }
  impl_->dirty = false;

  const int w = mon.width;
  const int h = mon.height;
  const int stride = w * 4;
  out_frame.width = w;
  out_frame.height = h;
  out_frame.stride = stride;
  out_frame.bgra.resize(static_cast<size_t>(stride) * static_cast<size_t>(h));

  bool ok = false;
  if (impl_->has_shm && impl_->EnsureShm(w, h)) {
    XErrorHandler prev = XSetErrorHandler(CaptureX11ErrorHandler);
    g_x11_error_code.store(0, std::memory_order_relaxed);
    const Bool got = XShmGetImage(impl_->dpy, impl_->root, impl_->shm_img, mon.x, mon.y, AllPlanes);
    XSync(impl_->dpy, False);
    XSetErrorHandler(prev);
    if (got && g_x11_error_code.load(std::memory_order_relaxed) == 0) {
      const int src_stride = impl_->shm_img->bytes_per_line;
      const auto* src = reinterpret_cast<const uint8_t*>(impl_->shm_img->data);
      if (src_stride == stride) {
        std::memcpy(out_frame.bgra.data(), src, out_frame.bgra.size());
      } else {
        for (int y = 0; y < h; ++y) {
          std::memcpy(out_frame.bgra.data() + static_cast<size_t>(y) * stride,
                      src + static_cast<size_t>(y) * src_stride, static_cast<size_t>(stride));
        }
      }
      ok = true;
    } else {
      std::fprintf(stderr, "x11_capture: XShmGetImage failed (err=%d); falling back to XGetImage\n",
                   g_x11_error_code.load(std::memory_order_relaxed));
      impl_->ReleaseShm();
      impl_->has_shm = false;
      capture_name_ = "X11 GetImage";
    }
  }

  if (!ok) {
    XErrorHandler prev = XSetErrorHandler(CaptureX11ErrorHandler);
    g_x11_error_code.store(0, std::memory_order_relaxed);
    XImage* img = XGetImage(impl_->dpy, impl_->root, mon.x, mon.y, static_cast<unsigned>(w),
                            static_cast<unsigned>(h), AllPlanes, ZPixmap);
    XSync(impl_->dpy, False);
    XSetErrorHandler(prev);
    if (!img || g_x11_error_code.load(std::memory_order_relaxed) != 0) {
      if (img) XDestroyImage(img);
      impl_->dirty = true;
      return false;
    }
    if (img->bits_per_pixel == 32) {
      const auto* src = reinterpret_cast<const uint8_t*>(img->data);
      for (int y = 0; y < h; ++y) {
        std::memcpy(out_frame.bgra.data() + static_cast<size_t>(y) * stride,
                    src + static_cast<size_t>(y) * img->bytes_per_line, static_cast<size_t>(stride));
      }
      ok = true;
    }
    XDestroyImage(img);
  }

  if (ok && draw_cursor && impl_->has_xfixes) {
    CompositeCursorBGRA(impl_->dpy, mon, out_frame);
  }
  return ok;
}

}  // namespace openremote_linux
