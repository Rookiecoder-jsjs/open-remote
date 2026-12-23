// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Each connection is dispatched by one caller at a time. Never share the
// capture queue with input, which must still work while a frame is pending.
#include "linux_desktop.h"
#include "linux_x11_input.h"  // Shared browser key, UTF-8 and wheel mappings.
#include "virtual-keyboard.h"
#include "wlr-screencopy.h"
#include "wlr-virtual-pointer.h"

#include <linux/input-event-codes.h>
#include <poll.h>
#include <sys/mman.h>
#include <unistd.h>
#include <xkbcommon/xkbcommon.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <map>
#include <mutex>
#include <set>
#include <thread>
#include <type_traits>

namespace openremote_linux {
namespace {

using Clock = std::chrono::steady_clock;

struct Output {
  wl_output* proxy = nullptr;
  MonitorInfo info;
  bool supported = true;
  bool flip_y = false;
  bool changed = false;
  ~Output() { if (proxy) wl_output_destroy(proxy); }
};

const wl_output_listener output_events = {
    [](void* data, wl_output*, int x, int y, int, int, int, const char*, const char*, int transform) {
      auto& out = *static_cast<Output*>(data);
      out.flip_y = transform == WL_OUTPUT_TRANSFORM_FLIPPED_180;
      out.supported = transform == WL_OUTPUT_TRANSFORM_NORMAL || out.flip_y;
      out.info.x = x;
      out.info.y = y;
      out.changed = true;
    },
    [](void* data, wl_output*, uint32_t flags, int w, int h, int refresh) {
      if (!(flags & WL_OUTPUT_MODE_CURRENT)) return;
      auto& out = *static_cast<Output*>(data);
      out.info.width = w;
      out.info.height = h;
      if (refresh > 0) out.info.refresh_millihz = refresh;
      out.changed = true;
    },
    [](void*, wl_output*) {},
    [](void*, wl_output*, int) {},
    [](void* data, wl_output*, const char* name) {
      auto& info = static_cast<Output*>(data)->info;
      info.id = SanitizeDisplayId(name, 0);
      info.name = name;
    },
    [](void*, wl_output*, const char*) {},
};

struct Connection {
  wl_display* display = nullptr;
  wl_registry* registry = nullptr;
  wl_shm* shm = nullptr;
  wl_seat* seat = nullptr;
  zwlr_screencopy_manager_v1* copy = nullptr;
  zwlr_virtual_pointer_manager_v1* pointers = nullptr;
  zwp_virtual_keyboard_manager_v1* keyboards = nullptr;
  std::map<uint32_t, Output> outputs;
  bool changed = false;

  ~Connection() {
    outputs.clear();
    if (keyboards) zwp_virtual_keyboard_manager_v1_destroy(keyboards);
    if (pointers) zwlr_virtual_pointer_manager_v1_destroy(pointers);
    if (copy) zwlr_screencopy_manager_v1_destroy(copy);
    if (seat) wl_seat_destroy(seat);
    if (shm) wl_shm_destroy(shm);
    if (registry) wl_registry_destroy(registry);
    if (display) wl_display_disconnect(display);
  }

  static void Global(void* data, wl_registry* r, uint32_t id, const char* name, uint32_t version) {
    auto& c = *static_cast<Connection*>(data);
    auto bind = [&](auto*& target, const wl_interface& iface, uint32_t minimum) {
      if (!target && version >= minimum && !std::strcmp(iface.name, name)) {
        using Ptr = std::remove_reference_t<decltype(target)>;
        target = static_cast<Ptr>(wl_registry_bind(r, id, &iface, minimum));
      }
    };
    bind(c.shm, wl_shm_interface, 1);
    bind(c.seat, wl_seat_interface, 1);
    // v2 adds copy_with_damage while keeping the v1 SHM buffer handshake.
    bind(c.copy, zwlr_screencopy_manager_v1_interface, std::min(version, 2u));
    bind(c.pointers, zwlr_virtual_pointer_manager_v1_interface, 2);
    bind(c.keyboards, zwp_virtual_keyboard_manager_v1_interface, 1);
    if (version >= 4 && !std::strcmp(name, "wl_output")) {
      auto& out = c.outputs[id];
      bind(out.proxy, wl_output_interface, 4);
      wl_output_add_listener(out.proxy, &output_events, &out);
    }
  }

  bool Open() {
    display = wl_display_connect(nullptr);
    if (!display) return false;
    registry = wl_display_get_registry(display);
    static const wl_registry_listener events = {
        Global, [](void* data, wl_registry*, uint32_t id) {
          auto& c = *static_cast<Connection*>(data);
          if (c.outputs.erase(id)) c.changed = true;
        }};
    wl_registry_add_listener(registry, &events, this);
    return Sync() && Sync() && copy && shm && seat && pointers && keyboards;
  }

  // Bound waits even when a compositor is suspended or a screen is off.
  bool Pump(int timeout) {
    if (wl_display_dispatch_pending(display) < 0) return false;
    pollfd fd{wl_display_get_fd(display), POLLIN, 0};
    if (wl_display_flush(display) < 0) {
      if (errno != EAGAIN) return false;
      fd.events |= POLLOUT;
    }
    int n = poll(&fd, 1, timeout);
    if (n < 0) return errno == EINTR;
    if (fd.revents & (POLLERR | POLLHUP | POLLNVAL)) return false;
    return !(fd.revents & POLLIN) || wl_display_dispatch(display) >= 0;
  }

  bool Wait(const bool& done) {
    auto deadline = Clock::now() + std::chrono::milliseconds(1200);
    while (!done && Clock::now() < deadline) {
      if (!Pump(50)) return false;
    }
    return done;
  }

  bool Sync() {
    bool done = false;
    auto* callback = wl_display_sync(display);
    static const wl_callback_listener listener = {
        [](void* data, wl_callback*, uint32_t) { *static_cast<bool*>(data) = true; }};
    wl_callback_add_listener(callback, &listener, &done);
    bool ok = Wait(done);
    wl_callback_destroy(callback);
    return ok;
  }

  Output* Find(const std::string& id) {
    for (auto& [_, out] : outputs) {
      if (out.supported && out.info.width > 0 && out.info.height > 0 && !out.info.id.empty() &&
          (id.empty() || id == out.info.id)) return &out;
    }
    return nullptr;
  }
};

struct ShmBuffer {
  wl_buffer* buffer = nullptr;
  void* pixels = MAP_FAILED;
  uint32_t format = 0, width = 0, height = 0, stride = 0;

  void Reset() {
    if (buffer) wl_buffer_destroy(buffer);
    if (pixels != MAP_FAILED) munmap(pixels, stride * height);
    pixels = MAP_FAILED;
    buffer = nullptr;
  }
  ~ShmBuffer() { Reset(); }

  bool Prepare(wl_shm* shm, uint32_t fmt, uint32_t w, uint32_t h, uint32_t pitch) {
    if (buffer && format == fmt && width == w && height == h && stride == pitch) return true;
    Reset();
    if ((fmt != WL_SHM_FORMAT_XRGB8888 && fmt != WL_SHM_FORMAT_ARGB8888) ||
        !w || !h || pitch < 4ULL * w || uint64_t(pitch) * h > 512ULL * 1024 * 1024) return false;
    int size = pitch * h;
    int fd = memfd_create("openremote-frame", MFD_CLOEXEC);
    if (fd < 0) return false;
    if (ftruncate(fd, size) == 0) pixels = mmap(nullptr, size, PROT_READ, MAP_SHARED, fd, 0);
    if (pixels != MAP_FAILED) {
      auto* pool = wl_shm_create_pool(shm, fd, size);
      buffer = wl_shm_pool_create_buffer(pool, 0, w, h, pitch, fmt);
      wl_shm_pool_destroy(pool);
    }
    close(fd);
    format = fmt;
    width = w;
    height = h;
    stride = pitch;
    return buffer != nullptr;
  }
};

class Capture final : public DesktopCapture {
  Connection conn;
  ShmBuffer shm;
  std::string selected;
  MonitorInfo active;
  const std::string label = "Wayland wlr-screencopy";
  zwlr_screencopy_frame_v1* request = nullptr;
  bool use_damage = false;
  bool conditional = false;
  bool request_cursor = false;
  bool done = false;
  bool ready = false;
  bool inverted = false;

  void Cancel() {
    if (!request) return;
    zwlr_screencopy_frame_v1_destroy(request);
    request = nullptr;
    // A cancelled request may still write to the old mapping on the server.
    // Allocate a different backing file for its successor.
    if (!ready) shm.Reset();
    done = ready = false;
  }

  bool Start(bool cursor, bool wait_for_change) {
    auto* out = conn.Find(selected);
    if (!out || wl_display_get_error(conn.display)) return false;
    conditional = wait_for_change;
    request_cursor = cursor;
    done = ready = inverted = false;
    static const zwlr_screencopy_frame_v1_listener events = {
        [](void* data, auto* frame, uint32_t fmt, uint32_t w, uint32_t h, uint32_t stride) {
          auto& self = *static_cast<Capture*>(data);
          if (!self.shm.Prepare(self.conn.shm, fmt, w, h, stride)) {
            self.done = true;
          } else if (self.conditional) {
            zwlr_screencopy_frame_v1_copy_with_damage(frame, self.shm.buffer);
          } else {
            zwlr_screencopy_frame_v1_copy(frame, self.shm.buffer);
          }
        },
        [](void* data, auto*, uint32_t flags) {
          static_cast<Capture*>(data)->inverted = flags & ZWLR_SCREENCOPY_FRAME_V1_FLAGS_Y_INVERT;
        },
        [](void* data, auto*, uint32_t, uint32_t, uint32_t) {
          auto& self = *static_cast<Capture*>(data);
          self.done = self.ready = true;
        },
        [](void* data, auto*) { static_cast<Capture*>(data)->done = true; },
        [](void*, auto*, uint32_t, uint32_t, uint32_t, uint32_t) {},
        nullptr, nullptr};
    request = zwlr_screencopy_manager_v1_capture_output(conn.copy, cursor, out->proxy);
    if (!request) return false;
    zwlr_screencopy_frame_v1_add_listener(request, &events, this);
    return true;
  }

 public:
  ~Capture() override { Cancel(); }

  bool Open(const std::string&) override {
    if (!conn.Open() || !SelectMonitor("")) return false;
    use_damage = zwlr_screencopy_manager_v1_get_version(conn.copy) >= 2;
    for (auto& [_, out] : conn.outputs) out.changed = false;
    return true;
  }
  const std::string& capture_name() const override { return label; }
  MonitorInfo ActiveMonitor() const override { return active; }

  std::vector<MonitorInfo> Monitors() override {
    std::vector<MonitorInfo> result;
    for (auto& [_, out] : conn.outputs) {
      if (!out.info.id.empty() && conn.Find(out.info.id) == &out) {
        out.info.primary = result.empty();
        result.push_back(out.info);
      }
    }
    return result;
  }

  bool SelectMonitor(const std::string& id) override {
    auto* out = conn.Find(id);
    if (!out) return false;
    Cancel();
    active = out->info;
    selected = active.id;
    return true;
  }

  bool WaitForDamage(int timeout, bool* layout, bool cursor, bool force) override {
    if (timeout > 0) std::this_thread::sleep_for(std::chrono::milliseconds(timeout));
    if (!conn.Pump(0)) return true;
    for (auto& [_, out] : conn.outputs) {
      if (out.changed) conn.changed = true;
      out.changed = false;
    }
    if (conn.changed) {
      Cancel();
      if (SelectMonitor(selected)) {
        if (layout) *layout = true;
        conn.changed = false;
      }
      return true;
    }
    if (force || !use_damage || cursor != request_cursor) {
      Cancel();
      return true;
    }
    // One outstanding copy. A quiet desktop is not a capture failure. Poll in
    // bounded slices so pause, IDR, monitor changes and shutdown still run.
    if (!request && !Start(cursor, true)) return true;
    if (!done && !conn.Pump(16)) {
      Cancel();
      return true;
    }
    if (done && !ready) {
      Cancel();
      use_damage = false;
      return true;
    }
    return ready;
  }

  bool Grab(CapturedFrame& dst, bool cursor) override {
    if (!ready || request_cursor != cursor) {
      Cancel();
      if (!Start(cursor, false) || !conn.Wait(done) || !ready) {
        Cancel();
        return false;
      }
    }
    // Re-check after dispatch. Never move an existing session to another output.
    auto* out = conn.Find(selected);
    if (!out || wl_display_get_error(conn.display)) {
      Cancel();
      return false;
    }
    dst.Borrow(static_cast<const uint8_t*>(shm.pixels), shm.width, shm.height,
               shm.stride, inverted != out->flip_y);
    Cancel();
    return true;
  }
};

uint32_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count();
}

struct Devices {
  Connection conn;
  zwp_virtual_keyboard_v1* keyboard = nullptr;
  zwlr_virtual_pointer_v1* pointer = nullptr;
  xkb_state* state = nullptr;
  std::map<uint32_t, std::pair<uint32_t, bool>> symbols;
  std::set<uint32_t> keys, buttons;
  WheelAccumulator wheel;
  std::string monitor;
  bool enabled = false;

  ~Devices() {
    if (state) xkb_state_unref(state);
    if (keyboard) zwp_virtual_keyboard_v1_destroy(keyboard);
    if (pointer) zwlr_virtual_pointer_v1_destroy(pointer);
  }

  bool Open() {
    if (!conn.Open()) return false;
    auto* ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (!ctx) return false;
    // Browser codes describe physical US key positions, independent of XWayland.
    xkb_rule_names names{};
    names.layout = "us";
    auto* map = xkb_keymap_new_from_names(ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
    xkb_context_unref(ctx);
    if (!map) return false;
    state = xkb_state_new(map);
    for (auto code = xkb_keymap_min_keycode(map); code <= xkb_keymap_max_keycode(map); ++code) {
      for (unsigned level = 0; level < std::min(2u, xkb_keymap_num_levels_for_key(map, code, 0)); ++level) {
        const xkb_keysym_t* syms = nullptr;
        if (xkb_keymap_key_get_syms_by_level(map, code, 0, level, &syms) == 1)
          symbols.try_emplace(syms[0], code, level == 1);
      }
    }
    char* text = xkb_keymap_get_as_string(map, XKB_KEYMAP_FORMAT_TEXT_V1);
    xkb_keymap_unref(map);
    std::unique_ptr<char, decltype(&free)> owner(text, free);
    if (!state || !text) return false;
    size_t size = std::strlen(text) + 1;
    int fd = memfd_create("openremote-keymap", MFD_CLOEXEC);
    if (fd < 0) return false;
    if (write(fd, text, size) == static_cast<ssize_t>(size)) {
      keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(conn.keyboards, conn.seat);
      zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, size);
    }
    close(fd);
    return keyboard && conn.Sync();
  }

  void Key(uint32_t code, bool down) {
    if (down ? !keys.insert(code).second : !keys.erase(code)) return;
    zwp_virtual_keyboard_v1_key(keyboard, NowMs(), code - 8, down);
    if (xkb_state_update_key(state, code, down ? XKB_KEY_DOWN : XKB_KEY_UP)) {
      zwp_virtual_keyboard_v1_modifiers(keyboard,
          xkb_state_serialize_mods(state, XKB_STATE_MODS_DEPRESSED),
          xkb_state_serialize_mods(state, XKB_STATE_MODS_LATCHED),
          xkb_state_serialize_mods(state, XKB_STATE_MODS_LOCKED),
          xkb_state_serialize_layout(state, XKB_STATE_LAYOUT_EFFECTIVE));
    }
  }

  void Release() {
    while (!keys.empty()) Key(*keys.begin(), false);
    if (pointer) {
      for (auto button : buttons) zwlr_virtual_pointer_v1_button(pointer, NowMs(), button, 0);
      zwlr_virtual_pointer_v1_frame(pointer);
    }
    buttons.clear();
    wheel = {};
    wl_display_flush(conn.display);
  }

  void Select(const std::string& id) {
    if (monitor == id && pointer) return;
    Release();
    if (pointer) zwlr_virtual_pointer_v1_destroy(pointer);
    pointer = nullptr;
    monitor = id;
    if (auto* out = conn.Find(id); out && !id.empty()) {
      pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(
          conn.pointers, conn.seat, out->proxy);
    }
    wl_display_flush(conn.display);
  }

  void Handle(const JsonObject& ev) {
    if (!enabled || !pointer || !conn.Pump(0)) return;
    if (!conn.Find(monitor)) {
      Release();
      enabled = false;
      return;
    }
    const auto kind = json::Str(ev, "kind");
    bool down = json::Flag(ev, "down");
    auto delta = [&](const char* key) { return std::clamp(json::Int(ev, key), -1200, 1200); };
    auto pos = [&](const char* key) {
      return uint32_t(std::lround(std::clamp(json::Num(ev, key), 0.0, 1.0) * 65535));
    };
    if (kind == "key") {
      auto it = symbols.find(BrowserCodeToX11KeySym(json::Str(ev, "key")));
      if (it != symbols.end()) Key(it->second.first, down);
    } else if (kind == "text") {
      for (auto cp : DecodeUtf8(json::Str(ev, "text"))) {
        if (cp == '\r') continue;
        auto it = symbols.find(UnicodeCodepointToKeySym(cp));
        if (it == symbols.end()) continue;
        auto [code, shift] = it->second;
        if (keys.count(code)) continue;
        bool press = shift && !xkb_state_mod_name_is_active(state, XKB_MOD_NAME_SHIFT, XKB_STATE_MODS_EFFECTIVE);
        if (press) Key(KEY_LEFTSHIFT + 8, true);
        Key(code, true);
        Key(code, false);
        if (press) Key(KEY_LEFTSHIFT + 8, false);
      }
    } else if (kind == "move-relative") {
      zwlr_virtual_pointer_v1_motion(pointer, NowMs(), wl_fixed_from_int(delta("dx")), wl_fixed_from_int(delta("dy")));
      zwlr_virtual_pointer_v1_frame(pointer);
    } else if (kind == "move" || kind == "click" || kind == "wheel") {
      if (kind == "move" || !json::Flag(ev, "atPointer"))
        zwlr_virtual_pointer_v1_motion_absolute(pointer, NowMs(), pos("x"), pos("y"), 65536, 65536);
      if (kind == "click") {
        constexpr uint32_t codes[] = {BTN_LEFT, BTN_MIDDLE, BTN_RIGHT, BTN_SIDE, BTN_EXTRA};
        int index = json::Int(ev, "button");
        if (index >= 0 && index < int(std::size(codes))) {
          auto button = codes[index];
          if (down ? buttons.insert(button).second : buttons.erase(button) != 0)
            zwlr_virtual_pointer_v1_button(pointer, NowMs(), button, down);
        }
      } else if (kind == "wheel") {
        auto [x, y] = wheel.Push(delta("dx"), delta("dy"));
        if (x || y) zwlr_virtual_pointer_v1_axis_source(pointer, WL_POINTER_AXIS_SOURCE_WHEEL);
        auto scroll = [&](uint32_t axis, int steps) {
          if (steps) zwlr_virtual_pointer_v1_axis_discrete(pointer, NowMs(), axis, wl_fixed_from_int(15 * steps), steps);
        };
        scroll(WL_POINTER_AXIS_HORIZONTAL_SCROLL, x);
        scroll(WL_POINTER_AXIS_VERTICAL_SCROLL, y);
      }
      zwlr_virtual_pointer_v1_frame(pointer);
    }
    wl_display_flush(conn.display);
  }
};

class Input final : public DesktopInput {
  std::mutex mu;
  std::unique_ptr<Devices> devices;

 public:
  ~Input() override { Stop(); }
  bool Start(const std::string&) override {
    Stop();
    std::lock_guard lock(mu);
    auto next = std::make_unique<Devices>();
    if (!next->Open()) return false;
    devices = std::move(next);
    return true;
  }
  void Stop() override {
    std::lock_guard lock(mu);
    if (devices) devices->Release();
    devices.reset();
  }
  void SetMonitor(const MonitorInfo& monitor) override {
    std::lock_guard lock(mu);
    if (devices) devices->Select(monitor.id);
  }
  void SetEnabled(bool enabled) override {
    std::lock_guard lock(mu);
    if (!devices) return;
    if (!enabled) devices->Release();
    devices->enabled = enabled;
  }
  void Handle(const JsonObject& ev) override {
    std::lock_guard lock(mu);
    if (devices) devices->Handle(ev);
  }
  void ReleaseAll() override {
    std::lock_guard lock(mu);
    if (devices) devices->Release();
  }
};

}  // namespace

std::unique_ptr<DesktopCapture> WaylandCapture() { return std::make_unique<Capture>(); }
std::unique_ptr<DesktopInput> WaylandInput() { return std::make_unique<Input>(); }

}  // namespace openremote_linux
