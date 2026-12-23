// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Open Remote Linux native host worker.
// Reads newline-delimited JSON commands on stdin (agent.Event format) and
// writes length-prefixed hostio.Frame records on stdout.
#include "linux_audio.h"
#include "linux_ffmpeg.h"
#include "linux_pipeline.h"
#include "linux_json.h"
#include "linux_desktop.h"
#include "linux_x11_clipboard.h"
#include "linux_x11_cursor.h"

#include <X11/Xlib.h>
#include <signal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace openremote_linux {
namespace {

std::string ReadFirstLine(const char* path) {
  std::ifstream in(path);
  std::string line;
  if (std::getline(in, line)) {
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n' || line.back() == ' ')) {
      line.pop_back();
    }
    return line;
  }
  return {};
}

std::string ReadLinuxOsVersion() {
  std::ifstream in("/etc/os-release");
  std::string line;
  while (std::getline(in, line)) {
    if (line.rfind("PRETTY_NAME=", 0) == 0) {
      std::string val = line.substr(12);
      if (val.size() >= 2 && val.front() == '"' && val.back() == '"') {
        val = val.substr(1, val.size() - 2);
      }
      return val;
    }
  }
  return "Linux";
}

JsonObject BuildHostEnv() {
  JsonObject env{{"os", "linux"}, {"osVersion", ReadLinuxOsVersion()}};
  std::string model = ReadFirstLine("/sys/devices/virtual/dmi/id/product_name");
  if (!model.empty() && model != "System Product Name" && model != "Default string") {
    env["model"] = model;
  }
  return env;
}

JsonObject BuildDisplayListJson(const std::vector<MonitorInfo>& monitors, const std::string& current_id) {
  JsonArray arr;
  for (const auto& m : monitors) {
    JsonObject info{
        {"id", m.id},
        {"name", m.name},
        {"width", m.width},
        {"height", m.height},
        {"pixelWidth", m.width},
        {"pixelHeight", m.height},
        {"pointWidth", m.width},
        {"pointHeight", m.height},
        {"primary", m.primary},
        {"hiDPI", false},
        {"refreshMilliHz", m.refresh_millihz},
    };
    arr.push_back(std::move(info));
    if (arr.size() == 32) break;
  }
  return JsonObject{
      {"kind", "display-list"},
      {"version", 1},
      {"current", current_id},
      {"follow", false},
      {"maxVirtual", 0},
      {"displays", std::move(arr)},
  };
}

JsonObject BuildSessionState(const std::string& id = {}) {
  JsonObject sess{
      {"privacy", "off"},
      {"lockOnEnd", false},
      {"muted", false},
      {"restoreSound", false},
      {"volume", -1},
      {"virtualDisplay", false},
  };
  JsonObject msg{{"kind", "session-state"}, {"session", std::move(sess)}};
  if (!id.empty()) msg["id"] = id;
  return msg;
}

struct PendingBitrate {
  std::string id;
  int bitrate = 0;
};

struct PendingFormat {
  std::string id;
  int limit_w = 0;
  int limit_h = 0;
  int fps = 0;
};

struct PendingCodec {
  std::string id;
  std::string codec;
  int bitrate = 0;
};

struct PendingDisplay {
  std::string id;
  std::string display;
};

class WorkerSession {
 public:
  explicit WorkerSession(FrameWriter& writer) : writer_(writer) {}

  ~WorkerSession() { StopAll(); }

  void HandleCommand(const JsonObject& ev) {
    const std::string kind = json::Str(ev, "kind");
    if (kind == "prepare-video") {
      HandlePrepareVideo(ev);
    } else if (kind == "connected") {
      HandleConnected(ev);
    } else if (kind == "keyframe") {
      need_keyframe_.store(true, std::memory_order_release);
    } else if (kind == "video-pause") {
      video_paused_.store(true, std::memory_order_release);
    } else if (kind == "video-resume") {
      // A clean pacer pause drops no encoded references. A queue cut
      // is followed by the sender's explicit keyframe request.
      resumed_.store(true, std::memory_order_release);
      video_paused_.store(false, std::memory_order_release);
    } else if (kind == "bitrate" || kind == "quality-set") {
      const int bps = json::Int(ev, "bitrate");
      const std::string id = (kind == "quality-set") ? json::Str(ev, "id") : std::string();
      if (!running_.load(std::memory_order_acquire) || bps < 300000 || bps > 50000000) {
        if (!id.empty()) {
          writer_.WriteJson(JsonObject{
              {"kind", "quality-applied"}, {"id", id}, {"error", "Video bitrate is unavailable"}});
        }
        return;
      }
      std::optional<PendingBitrate> replaced;
      {
        std::lock_guard<std::mutex> lock(ctrl_mu_);
        replaced.swap(pending_bitrate_);
        pending_bitrate_ = PendingBitrate{id, bps};
      }
      if (replaced && replaced->id != id) ReplyRate(*replaced, false, true);
    } else if (kind == "video-format-set") {
      const std::string id = json::Str(ev, "id");
      const int lw = json::Int(ev, "limitWidth", 1920);
      const int lh = json::Int(ev, "limitHeight", 1080);
      const int fps = std::clamp(json::Int(ev, "fps", 30), 15, 240);
      if (!running_.load(std::memory_order_acquire)) {
        writer_.WriteJson(JsonObject{
            {"kind", "video-format-applied"}, {"id", id}, {"error", "Capture is not running"}, {"fatal", true}});
        return;
      }
      std::lock_guard<std::mutex> lock(ctrl_mu_);
      pending_format_ = PendingFormat{id, lw, lh, fps};
    } else if (kind == "video-codec-prepare") {
      const std::string id = json::Str(ev, "id");
      const std::string codec = json::Str(ev, "codec", "h264");
      const int bps = json::Int(ev, "bitrate", 0);
      if (!running_.load(std::memory_order_acquire)) {
        writer_.WriteJson(JsonObject{
            {"kind", "codec-prepare-failed"}, {"id", id}, {"codec", codec}, {"error", "Capture is not running"}});
        return;
      }
      std::lock_guard<std::mutex> lock(ctrl_mu_);
      pending_codec_ = PendingCodec{id, codec, bps};
    } else if (kind == "display-set") {
      const std::string id = json::Str(ev, "id");
      const std::string display = json::Str(ev, "display");
      if (!running_.load(std::memory_order_acquire)) {
        writer_.WriteJson(JsonObject{
            {"kind", "display-rejected"}, {"id", id}, {"error", "Capture is not running"}});
        return;
      }
      std::lock_guard<std::mutex> lock(ctrl_mu_);
      pending_display_ = PendingDisplay{id, display};
    } else if (kind == "display-refresh") {
      want_display_refresh_.store(true, std::memory_order_release);
    } else if (kind == "display-add" || kind == "display-remove" || kind == "display-config" ||
               kind == "display-primary" || kind == "display-follow") {
      writer_.WriteJson(JsonObject{
          {"kind", "display-rejected"},
          {"id", json::Str(ev, "id")},
          {"error", "Linux 端当前暂不支持虚拟屏或显示模式修改"}});
    } else if (kind == "display-mode-set") {
      writer_.WriteJson(JsonObject{
          {"kind", "mode-error"},
          {"id", json::Str(ev, "id")},
          {"error", "Linux 端当前暂不支持切换显示器分辨率"}});
    } else if (kind == "session-set") {
      writer_.WriteJson(BuildSessionState(json::Str(ev, "id")));
    } else if (kind == "cursor-stream-start") {
      if (wayland_) return;  // Screencopy embeds the cursor.
      cursor_overlay_.store(true, std::memory_order_release);
      MonitorInfo mon;
      {
        std::lock_guard<std::mutex> lock(state_mu_);
        mon = active_monitor_;
      }
      cursor_.Start("", mon, [this](const JsonObject& msg) { writer_.WriteJson(msg, kFrameCommand); });
    } else if (kind == "cursor-stream-stop") {
      cursor_overlay_.store(false, std::memory_order_release);
      cursor_.Stop();
    } else if (kind == "input") {
      if (const auto* in = json::Map(ev, "input")) {
        const auto op = json::Str(*in, "kind");
        if (op == "cursor") {
          remote_cursor_.store(json::Flag(*in, "down"), std::memory_order_release);
        } else if (input_) {
          input_->Handle(*in);
          // Hardware cursor movement alone may not damage the compositor's
          // output. Coalesce remote pointer events at the capture cadence.
          if (op == "move" || op == "move-relative" || op == "click" || op == "wheel") {
            pointer_moved_.store(true, std::memory_order_release);
          }
        }
      }
    } else if (kind == "clipboard") {
      if (clipboard_allowed_) {
        if (const auto* clip = json::Map(ev, "clip")) {
          writer_.WriteJson(clipboard_.HandleV1(*clip), kFrameClipboard);
        }
      }
    } else if (kind == "clipboard-v2") {
      if (clipboard_allowed_) {
        if (const auto* clip = json::Map(ev, "richClip")) {
          writer_.WriteJson(clipboard_.HandleV2(*clip), kFrameClipboardRich);
        }
      }
    } else if (kind == "unlock-request") {
      const auto* req = json::Map(ev, "unlock");
      const std::string id = req ? json::Str(*req, "id") : "";
      writer_.WriteJson(JsonObject{
          {"kind", "unlock-result"},
          {"unlock", JsonObject{{"id", id}, {"status", "unsupported"}}}});
    } else if (kind == "launch-app") {
      writer_.WriteJson(JsonObject{
          {"kind", "launch-result"},
          {"id", json::Str(ev, "id")},
          {"appId", json::Str(ev, "appId")},
          {"ok", false},
          {"error", "Linux 端暂不支持快捷启动应用"}});
    } else if (kind == "microphone-start") {
      writer_.WriteJson(JsonObject{
          {"kind", "microphone-error"},
          {"error", "linux-microphone-unsupported"}});
    } else if (kind == "route-release") {
      if (input_) input_->ReleaseAll();
      const std::string id = json::Str(ev, "id");
      if (!id.empty()) {
        writer_.WriteJson(JsonObject{{"kind", "route-released"}, {"id", id}});
      }
    } else if (kind == "end-session") {
      StopAll();
    }
  }

  void StopAll() {
    running_.store(false, std::memory_order_release);
    if (capture_thread_.joinable()) capture_thread_.join();
    audio_.Stop();
    cursor_.Stop();
    if (input_) input_->Stop();
    clipboard_.Stop();
    clipboard_allowed_ = false;
  }

 private:
  void ReplyRate(const PendingBitrate& req, bool ok, bool superseded = false) {
    if (req.id.empty()) return;
    JsonObject reply{{"kind", "quality-applied"}, {"id", req.id}};
    if (ok) {
      reply["bitrate"] = req.bitrate;
    } else if (superseded) {
      reply["error"] = "Capture changed";
      reply["transient"] = true;
    } else {
      reply["error"] = "The encoder rejected this bitrate";
    }
    writer_.WriteJson(reply);
  }

  void HandlePrepareVideo(const JsonObject& ev) {
    StopCaptureThread();
    if (input_) input_->Stop();

    const std::string id = json::Str(ev, "id");
    const std::string codec = json::Str(ev, "codec", "h264");
    const bool hevc = codec == "h265" || codec == "h265-444";
    mode_ = json::Str(ev, "mode", "view");
    limit_w_ = json::Int(ev, "width", 1920);
    limit_h_ = json::Int(ev, "height", 1080);
    fps_ = std::clamp(json::Int(ev, "fps", 30), 15, 240);
    bitrate_ = std::clamp(json::Int(ev, "bitrate", 2000000), 300000, 50000000);

    if (codec != "h264" && !hevc) {
      writer_.WriteJson(JsonObject{
          {"kind", "video-prepare-failed"}, {"id", id}, {"codec", codec}, {"error", "Unsupported codec on Linux"}});
      return;
    }

    auto cap = CreateCapture();
    if (!cap || !cap->Open()) {
      writer_.WriteJson(JsonObject{
          {"kind", "video-prepare-failed"},
          {"id", id},
          {"codec", codec},
          {"error", wayland_ ? "Wayland screencopy or virtual input unavailable" : "Cannot connect to X11 display"}});
      return;
    }
    const auto monitors = cap->Monitors();
    const MonitorInfo active = cap->ActiveMonitor();
    int out_w = 0, out_h = 0;
    FitAspectEven(active.width, active.height, limit_w_, limit_h_, out_w, out_h);

    auto enc = LinuxFfmpegEncoder::Open(active.width, active.height, out_w, out_h, fps_, bitrate_, hevc, codec == "h265-444");
    if (!enc) {
      writer_.WriteJson(JsonObject{
          {"kind", "video-prepare-failed"},
          {"id", id},
          {"codec", codec},
          {"error", "Failed to initialize FFmpeg video encoder"}});
      return;
    }

    {
      std::lock_guard<std::mutex> lock(state_mu_);
      monitors_ = monitors;
      active_monitor_ = active;
      out_w_ = out_w;
      out_h_ = out_h;
      encoder_name_ = enc->display_name();
      capture_name_ = cap->capture_name();
      hevc_ = hevc;
      color444_ = codec == "h265-444";
    }

    // Validate control support before announcing success, but do not enable
    // input until the agent confirms the connection and its approved mode.
    if (wayland_ && mode_ == "control" && (!input_ || !input_->Start())) {
      writer_.WriteJson(JsonObject{
          {"kind", "video-prepare-failed"}, {"id", id}, {"codec", codec},
          {"error", "Cannot initialize Wayland virtual input"}});
      return;
    }

    writer_.WriteJson(JsonObject{{"kind", "video-prepared"}, {"id", id}, {"codec", codec}});

    running_.store(true, std::memory_order_release);
    need_keyframe_.store(true, std::memory_order_release);
    video_paused_.store(false, std::memory_order_release);
    resumed_.store(false);
    capture_thread_ = std::thread([this, cap = std::move(cap), enc = std::move(enc)]() mutable {
      CaptureLoop(std::move(cap), std::move(enc));
    });
  }

  void HandleConnected(const JsonObject& ev) {
    const bool prepared_control = mode_ == "control";
    mode_ = json::Str(ev, "mode", mode_);
    const int bps = json::Int(ev, "bitrate", 0);
    if (bps >= 300000 && bps <= 50000000) {
      std::lock_guard<std::mutex> lock(ctrl_mu_);
      if (!pending_bitrate_) pending_bitrate_ = PendingBitrate{"", bps};
    }

    MonitorInfo active;
    std::vector<MonitorInfo> monitors;
    int ow = 0, oh = 0;
    std::string enc_name, cap_name;
    {
      std::lock_guard<std::mutex> lock(state_mu_);
      active = active_monitor_;
      monitors = monitors_;
      ow = out_w_;
      oh = out_h_;
      enc_name = encoder_name_;
      cap_name = capture_name_;
    }

    if (mode_ == "control" && input_ && (wayland_ ? prepared_control : input_->Start())) {
      input_->SetMonitor(active);
      input_->SetEnabled(true);
    } else if (input_) {
      input_->Stop();
    }
    if (!wayland_ && json::Flag(ev, "clipboard")) {
      clipboard_allowed_ = clipboard_.Start();
    }
    if (json::Flag(ev, "audio")) {
      audio_.Start([this](const uint8_t* data, size_t size) {
        writer_.WriteFrame(kFrameAudio, data, size);
      });
    }

    writer_.WriteJson(BuildDisplayListJson(monitors, active.id));
    writer_.WriteJson(JsonObject{
        {"kind", "quality-ready"},
        {"videoFormat", true},
        {"liveCadence", false},
        {"captureFlow", true},
        {"limitWidth", limit_w_},
        {"limitHeight", limit_h_},
        {"width", ow},
        {"height", oh},
        {"fps", fps_},
        {"maxBitrate", 50000000},
        {"encoder", enc_name},
        {"capture", cap_name},
        {"hostEnv", BuildHostEnv()},
    });
    writer_.WriteJson(BuildSessionState());
    need_keyframe_.store(true, std::memory_order_release);
  }

  void StopCaptureThread() {
    running_.store(false, std::memory_order_release);
    if (capture_thread_.joinable()) capture_thread_.join();
    std::lock_guard<std::mutex> lock(ctrl_mu_);
    pending_bitrate_.reset();
    pending_codec_.reset();
    pending_format_.reset();
    pending_display_.reset();
  }

  void CaptureLoop(std::unique_ptr<DesktopCapture> cap, std::unique_ptr<LinuxFfmpegEncoder> enc) {
    using clock = std::chrono::steady_clock;
    CapturedFrame frame;
    const auto started_at = clock::now();
    auto last_encode_at = started_at - std::chrono::seconds(2);
    auto next_frame_at = started_at;
    CapturedFrame encoding;
    StageStats stats;
    std::atomic<bool> disable_dma{false};
    bool encoded = false;
    int burst = 0;
    auto last_motion = started_at;
    auto last_refine = started_at - std::chrono::seconds(3);
    // Declare last so outstanding work joins before its captured storage dies.
    EncodeLane lane;
    bool pending_damage = true;
    bool last_cursor = false;
    auto last_grab = started_at;
    auto last_switch = started_at - std::chrono::seconds(3);
    std::optional<PendingBitrate> rate;
    int enc_src_w = 0;
    int enc_src_h = 0;
    {
      std::lock_guard<std::mutex> lock(state_mu_);
      enc_src_w = active_monitor_.width;
      enc_src_h = active_monitor_.height;
    }

    while (running_.load(std::memory_order_acquire)) {
      // Apply pending control updates on the capture/encode thread.
      std::optional<PendingBitrate> req_bitrate;
      std::optional<PendingFormat> req_format;
      std::optional<PendingCodec> req_codec;
      std::optional<PendingDisplay> req_display;
      {
        std::lock_guard<std::mutex> lock(ctrl_mu_);
        req_bitrate.swap(pending_bitrate_);
        req_format.swap(pending_format_);
        req_codec.swap(pending_codec_);
        req_display.swap(pending_display_);
      }

      if (req_format || req_codec || req_display || req_bitrate) {
        lane.Wait();
        if (!req_bitrate || req_format || req_codec || req_display) burst = 0;
      }
      if (req_bitrate) {
        if (rate && rate->id != req_bitrate->id) ReplyRate(*rate, false, true);
        rate = std::move(req_bitrate);
      }
      if (req_codec && rate) {
        ReplyRate(*rate, false, true);
        rate.reset();
      }
      if (rate && (!enc->uses_vaapi() || rate->bitrate == bitrate_)) {
        const bool ok = enc->SetBitrate(rate->bitrate);
        if (ok) bitrate_ = rate->bitrate;
        ReplyRate(*rate, ok);
        rate.reset();
      }

      if (req_format) {
        const MonitorInfo mon = cap->ActiveMonitor();
        int ow = 0, oh = 0;
        FitAspectEven(mon.width, mon.height, req_format->limit_w, req_format->limit_h, ow, oh);
        auto next_enc = LinuxFfmpegEncoder::Open(mon.width, mon.height, ow, oh, req_format->fps, bitrate_, hevc_, color444_);
        if (next_enc) {
          enc = std::move(next_enc);
          enc_src_w = mon.width;
          enc_src_h = mon.height;
          limit_w_ = req_format->limit_w;
          limit_h_ = req_format->limit_h;
          fps_ = req_format->fps;
          {
            std::lock_guard<std::mutex> lock(state_mu_);
            out_w_ = ow;
            out_h_ = oh;
            encoder_name_ = enc->display_name();
          }
          need_keyframe_.store(true, std::memory_order_release);
          pending_damage = true;
          writer_.WriteJson(JsonObject{
              {"kind", "video-format-applied"},
              {"id", req_format->id},
              {"limitWidth", limit_w_},
              {"limitHeight", limit_h_},
              {"width", ow},
              {"height", oh},
              {"fps", fps_},
              {"encoder", enc->display_name()},
              {"capture", cap->capture_name()},
          });
        } else {
          writer_.WriteJson(JsonObject{
              {"kind", "video-format-applied"},
              {"id", req_format->id},
              {"limitWidth", limit_w_},
              {"limitHeight", limit_h_},
              {"width", out_w_},
              {"height", out_h_},
              {"fps", fps_},
              {"error", "Failed to apply video format"},
          });
        }
      }

      if (req_codec) {
        const bool want_444 = req_codec->codec == "h265-444";
        const bool want_hevc = req_codec->codec == "h265" || want_444;
        const int target_bps = req_codec->bitrate > 0 ? req_codec->bitrate : bitrate_;
        const MonitorInfo mon = cap->ActiveMonitor();
        int ow = 0, oh = 0;
        FitAspectEven(mon.width, mon.height, limit_w_, limit_h_, ow, oh);
        auto next_enc = (want_hevc || req_codec->codec == "h264") ?
            LinuxFfmpegEncoder::Open(mon.width, mon.height, ow, oh, fps_, target_bps, want_hevc, want_444) : nullptr;
        if (next_enc) {
          enc = std::move(next_enc);
          hevc_ = want_hevc;
          color444_ = want_444;
          bitrate_ = target_bps;
          {
            std::lock_guard<std::mutex> lock(state_mu_);
            encoder_name_ = enc->display_name();
          }
          need_keyframe_.store(true, std::memory_order_release);
          writer_.WriteJson(JsonObject{
              {"kind", "codec-prepared"},
              {"id", req_codec->id},
              {"codec", req_codec->codec},
              {"encoder", enc->display_name()},
              {"capture", cap->capture_name()},
          });
        } else {
          writer_.WriteJson(JsonObject{
              {"kind", "codec-prepare-failed"},
              {"id", req_codec->id},
              {"codec", req_codec->codec},
              {"error", "Requested codec is unavailable on this Linux host"},
          });
        }
      }

      if (req_display) {
        if (!cap->SelectMonitor(req_display->display)) {
          writer_.WriteJson(JsonObject{
              {"kind", "display-rejected"}, {"id", req_display->id}, {"error", "Display unavailable"}});
        } else {
          const MonitorInfo mon = cap->ActiveMonitor();
          const auto monitors = cap->Monitors();
          int ow = 0, oh = 0;
          FitAspectEven(mon.width, mon.height, limit_w_, limit_h_, ow, oh);
          auto next_enc = LinuxFfmpegEncoder::Open(mon.width, mon.height, ow, oh, fps_, bitrate_, hevc_, color444_);
          if (next_enc) {
            enc = std::move(next_enc);
            enc_src_w = mon.width;
            enc_src_h = mon.height;
            {
              std::lock_guard<std::mutex> lock(state_mu_);
              monitors_ = monitors;
              active_monitor_ = mon;
              out_w_ = ow;
              out_h_ = oh;
              encoder_name_ = enc->display_name();
            }
            input_->SetMonitor(mon);
            cursor_.SetMonitor(mon);
            need_keyframe_.store(true, std::memory_order_release);
            pending_damage = true;
            writer_.WriteJson(JsonObject{
                {"kind", "display-applied"}, {"id", req_display->id}, {"display", mon.id}});
            writer_.WriteJson(BuildDisplayListJson(monitors, mon.id));
          } else {
            writer_.WriteJson(JsonObject{
                {"kind", "display-rejected"}, {"id", req_display->id}, {"error", "Failed to reopen encoder"}});
          }
        }
      }

      if (want_display_refresh_.exchange(false, std::memory_order_acq_rel)) {
        const auto monitors = cap->Monitors();
        const MonitorInfo mon = cap->ActiveMonitor();
        {
          std::lock_guard<std::mutex> lock(state_mu_);
          monitors_ = monitors;
          active_monitor_ = mon;
        }
        writer_.WriteJson(BuildDisplayListJson(monitors, mon.id));
      }

      const auto frame_interval = std::chrono::nanoseconds(1000000000 / fps_);
      const auto before_wait = clock::now();
      int wait_ms = 0;
      if (!need_keyframe_.load(std::memory_order_acquire) && before_wait < next_frame_at) {
        wait_ms = static_cast<int>(
            std::chrono::duration_cast<std::chrono::milliseconds>(next_frame_at - before_wait).count());
        wait_ms = std::clamp(wait_ms, 1, 50);
      }
      // Reopening VAAPI emits an IDR. Bound the frequency and replace an
      // obsolete target with the newest one. Large reductions are urgent.
      const bool switch_due = rate && before_wait - last_switch >=
          std::chrono::milliseconds(VaapiRateDelayMs(bitrate_, rate->bitrate));
      const bool draw_cursor = remote_cursor_.load(std::memory_order_acquire) &&
                               !cursor_overlay_.load(std::memory_order_acquire);
      const bool moved = pointer_moved_.exchange(false, std::memory_order_acq_rel);
      cap->SetDmaDevice(disable_dma.load() ? std::string{} : enc->dma_device());
      const bool cursor_update = draw_cursor != last_cursor || (draw_cursor && moved);
      const bool resume = resumed_.exchange(false);
      const bool urgent = need_keyframe_.load() || switch_due || cursor_update || resume;
      const bool heartbeat = before_wait - last_encode_at >= std::chrono::seconds(1);
      const bool refine = !urgent && !rate && !pending_damage && burst >= 3 && enc->uses_vaapi() &&
                          bitrate_ >= 2000000 && before_wait-last_motion >= std::chrono::milliseconds(240) &&
                          before_wait-last_refine >= std::chrono::seconds(2);
      const bool refresh = urgent || heartbeat || refine;
      bool layout_changed = false;
      const bool damaged = cap->WaitForDamage(wait_ms, &layout_changed, draw_cursor,
                                               refresh || pending_damage || video_paused_.load());
      if (damaged) pending_damage = true;

      if (layout_changed) {
        lane.Wait();
        burst = 0;
        const auto monitors = cap->Monitors();
        const MonitorInfo mon = cap->ActiveMonitor();
        int ow = 0, oh = 0;
        FitAspectEven(mon.width, mon.height, limit_w_, limit_h_, ow, oh);
        if (ow != out_w_ || oh != out_h_ || mon.width != enc_src_w || mon.height != enc_src_h) {
          if (auto next_enc = LinuxFfmpegEncoder::Open(mon.width, mon.height, ow, oh, fps_, bitrate_, hevc_, color444_)) {
            enc = std::move(next_enc);
            enc_src_w = mon.width;
            enc_src_h = mon.height;
            std::lock_guard<std::mutex> lock(state_mu_);
            monitors_ = monitors;
            active_monitor_ = mon;
            out_w_ = ow;
            out_h_ = oh;
            encoder_name_ = enc->display_name();
          }
        }
        input_->SetMonitor(mon);
        cursor_.SetMonitor(mon);
        writer_.WriteJson(BuildDisplayListJson(monitors, mon.id));
        need_keyframe_.store(true, std::memory_order_release);
        pending_damage = true;
      }

      if (video_paused_.load(std::memory_order_acquire)) {
        burst = 0;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
        next_frame_at = clock::now();
        continue;
      }

      const bool want_key = need_keyframe_.load(std::memory_order_acquire);
      if (!pending_damage && !want_key && !refresh) continue;
      // If the compositor woke early, retain its ready buffer until the
      // presentation deadline. Do not submit a second capture for this frame.
      if (!want_key && clock::now() < next_frame_at) std::this_thread::sleep_until(next_frame_at);
      if (!running_.load(std::memory_order_acquire)) break;
      if (video_paused_.load(std::memory_order_acquire)) continue;
      const auto now = clock::now();
      next_frame_at = (want_key || next_frame_at + frame_interval <= now)
                          ? now + frame_interval : next_frame_at + frame_interval;
      const auto grab_start = clock::now();
      if (!cap->Grab(frame, draw_cursor)) {
        if (wayland_ && clock::now() - last_grab > std::chrono::seconds(3)) {
          input_->Stop();
          writer_.WriteJson(JsonObject{{"kind", "end-session"}, {"error", "Wayland capture stopped"}});
          break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
        continue;
      }
      last_grab = clock::now();
      if (!wayland_) frame.capture_ms = ElapsedMs(grab_start);
      // Hold at most the ready slot and the previous encoder slot. Never
      // rotate back into a surface that is still in use by the consumer.
      lane.Wait();
      if (!running_.load() || video_paused_.load()) continue;
      if (frame.dma.fd >= 0 && disable_dma.load()) continue;
      const bool motion = (!refresh && damaged) || cursor_update;
      if (motion) {
        burst = now-last_motion < std::chrono::milliseconds(160) ? std::min(3,burst+1) : 1;
        last_motion = now;
      } else if (refine || urgent) {
        if (refine) last_refine = now;
        burst = 0;
      }
      last_cursor = draw_cursor;
      pending_damage = false;

      // Guard against mid-grab resolution mismatch.
      if (frame.width != enc_src_w || frame.height != enc_src_h) {
        int ow = 0, oh = 0;
        FitAspectEven(frame.width, frame.height, limit_w_, limit_h_, ow, oh);
        if (auto next_enc = LinuxFfmpegEncoder::Open(frame.width, frame.height, ow, oh, fps_, bitrate_, hevc_, color444_)) {
          enc = std::move(next_enc);
          enc_src_w = frame.width;
          enc_src_h = frame.height;
          std::lock_guard<std::mutex> lock(state_mu_);
          active_monitor_.width = frame.width;
          active_monitor_.height = frame.height;
          out_w_ = ow;
          out_h_ = oh;
          encoder_name_ = enc->display_name();
          need_keyframe_.store(true, std::memory_order_release);
        } else {
          continue;
        }
      }

      const bool force_idr = need_keyframe_.exchange(false, std::memory_order_acq_rel);
      const int64_t pts = std::chrono::duration_cast<std::chrono::microseconds>(now - started_at).count() * 9 / 100;
      const auto enc_start = clock::now();
      bool prepared = false;
      if (switch_due) {
        last_switch = enc_start;
        prepared = enc->SetBitrate(rate->bitrate);
      }
      const bool idle = !urgent && !motion && (heartbeat || refine);
      std::swap(frame,encoding);
      last_encode_at = now;
      lane.Submit([&,this,pts,force_idr,refine,idle,last_grab] {
        const auto begin = clock::now();
        FrameTiming timing;
        timing.capture = encoding.capture_ms;
        timing.wait = ElapsedMs(last_grab);
        const auto* dma = encoding.dma.fd >= 0 ? &encoding.dma : nullptr;
        encoded = enc->EncodeBGRA(encoding.pixels(),encoding.stride,pts,force_idr,
            [&](const uint8_t* data,size_t size,bool) {
              const auto write_start = clock::now();
              writer_.WriteFrame(kFrameVideo,data,size);
              timing.write += ElapsedMs(write_start);
            },dma,&timing,refine,idle);
        if (!encoded) {
          if (dma && !disable_dma.exchange(true))
            std::fprintf(stderr,"linux-video DMA conversion failed, switching to SHM\n");
          need_keyframe_.store(true);
          return;
        }
        timing.encode = std::max(0.0,ElapsedMs(begin)-timing.convert-timing.upload-timing.write);
        stats.Add(writer_,timing,dma!=nullptr);
      });
      // ACK a VAAPI rate only after validating and publishing the new IDR.
      if (switch_due) {
        lane.Wait();
        const bool ok = prepared && encoded && enc->bitrate() == rate->bitrate;
        if (ok) bitrate_ = rate->bitrate;
        ReplyRate(*rate, ok);
        rate.reset();
      }
    }
  }

  std::atomic<bool> resumed_{false};
  FrameWriter& writer_;
  const bool wayland_ = IsWaylandSession();
  std::unique_ptr<DesktopInput> input_ = CreateInput();
  X11Cursor cursor_;
  X11Clipboard clipboard_;
  LinuxAudioCapture audio_;

  std::mutex state_mu_;
  std::vector<MonitorInfo> monitors_;
  MonitorInfo active_monitor_;
  std::string mode_ = "view";
  int limit_w_ = 1920;
  int limit_h_ = 1080;
  int out_w_ = 1920;
  int out_h_ = 1080;
  int fps_ = 30;
  int bitrate_ = 2000000;
  bool hevc_ = false;
  bool color444_ = false;
  std::string encoder_name_;
  std::string capture_name_;
  bool clipboard_allowed_ = false;

  std::atomic<bool> running_{false};
  std::atomic<bool> need_keyframe_{true};
  std::atomic<bool> video_paused_{false};
  std::atomic<bool> remote_cursor_{true};
  std::atomic<bool> pointer_moved_{false};
  std::atomic<bool> cursor_overlay_{false};
  std::atomic<bool> want_display_refresh_{false};

  std::mutex ctrl_mu_;
  std::optional<PendingBitrate> pending_bitrate_;
  std::optional<PendingFormat> pending_format_;
  std::optional<PendingCodec> pending_codec_;
  std::optional<PendingDisplay> pending_display_;

  std::thread capture_thread_;
};

int RunProbe(bool display_only) {
  auto cap = CreateCapture();
  const bool ok = cap && cap->Open();
  if (display_only) return ok ? 0 : 1;
  const auto enc = LinuxFfmpegEncoder::Probe();
  JsonArray displays;
  if (ok) {
    for (const auto& m : cap->Monitors()) {
      displays.push_back(JsonObject{
          {"id", m.id},
          {"name", m.name},
          {"width", m.width},
          {"height", m.height},
          {"primary", m.primary},
          {"refreshMilliHz", m.refresh_millihz},
      });
    }
  }
  JsonArray codecs;
  for (const auto& c : enc.codecs) codecs.push_back(c);

  JsonObject report{
      {"x11", ok && !IsWaylandSession()},
      {"wayland", ok && IsWaylandSession()},
      {"capture", ok ? cap->capture_name() : ""},
      {"ffmpegLoaded", enc.ffmpeg_loaded},
      {"ffmpegDir", enc.ffmpeg_dir},
      {"h264Vaapi", enc.h264_vaapi},
      {"h264Nvenc", enc.h264_nvenc},
      {"h264Openh264", enc.h264_openh264},
      {"hevcVaapi", enc.hevc_vaapi},
      {"vaapiDevice", enc.vaapi_device},
      {"selectedH264", enc.selected_h264},
      {"h264Hardware", enc.h264_hardware},
      {"codecs", std::move(codecs)},
      {"audio", LinuxAudioCapture::Available()},
      {"displays", std::move(displays)},
      {"hostEnv", BuildHostEnv()},
  };
  std::printf("%s\n", json::Stringify(JsonValue(std::move(report))).c_str());
  return (ok && !enc.codecs.empty()) ? 0 : 1;
}

}  // namespace
}  // namespace openremote_linux

int main(int argc, char** argv) {
  ::signal(SIGPIPE, SIG_IGN);
  XInitThreads();

  if (argc > 1 && std::strcmp(argv[1], "--probe") == 0) {
    return openremote_linux::RunProbe(false);
  }
  if (argc > 1 && std::strcmp(argv[1], "--probe-display") == 0) {
    return openremote_linux::RunProbe(true);
  }

  openremote_linux::FrameWriter writer(STDOUT_FILENO);
  openremote_linux::WorkerSession session(writer);

  std::string line;
  while (std::getline(std::cin, line)) {
    if (line.empty()) continue;
    auto parsed = openremote_linux::json::Parse(line);
    if (!parsed) continue;
    if (const auto* obj = parsed->AsObject()) {
      session.HandleCommand(*obj);
    }
  }
  session.StopAll();
  writer.Close();
  return 0;
}
