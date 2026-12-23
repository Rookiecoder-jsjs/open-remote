// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Unit tests for Linux native worker pure logic (JSON, Base64, input mapping,
// cursor PNG encoding, display ID sanitization, FFmpeg aspect/NAL helpers).
#include "linux_ffmpeg.h"
#include "linux_nv12.h"
#include "linux_pipeline.h"
#include "linux_json.h"
#include "linux_x11_capture.h"
#include "linux_x11_cursor.h"
#include "linux_x11_input.h"

#include <X11/keysym.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

using namespace openremote_linux;

namespace {

#define CHECK(expr)                                                                         \
  do {                                                                                      \
    if (!(expr)) {                                                                          \
      std::fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #expr);       \
      std::abort();                                                                         \
    }                                                                                       \
  } while (0)

void TestJsonRoundTrip() {
  JsonObject obj{
      {"kind", "input"},
      {"down", true},
      {"count", 42},
      {"ratio", 0.5},
      {"text", "hello \"中文\"\nline2"},
      {"nested", JsonObject{{"key", "KeyA"}}},
      {"list", JsonArray{1, "two", false, nullptr}},
  };
  const std::string encoded = json::Stringify(JsonValue(obj));
  const auto decoded = json::Parse(encoded);
  CHECK(decoded.has_value());
  const auto* root = decoded->AsObject();
  CHECK(root != nullptr);
  CHECK(json::Str(*root, "kind") == "input");
  CHECK(json::Flag(*root, "down") == true);
  CHECK(json::Int(*root, "count") == 42);
  CHECK(json::Str(*root, "text") == "hello \"中文\"\nline2");
  const auto* nested = json::Map(*root, "nested");
  CHECK(nested != nullptr && json::Str(*nested, "key") == "KeyA");
}

void TestBase64() {
  const std::string sample = "OpenRemote Linux Host 你好!";
  const std::string b64 = Base64Encode(reinterpret_cast<const uint8_t*>(sample.data()), sample.size());
  const auto back = Base64Decode(b64);
  CHECK(back.has_value());
  CHECK(std::string(reinterpret_cast<const char*>(back->data()), back->size()) == sample);
  CHECK(!Base64Decode("!!!").has_value());
}

void TestInputMapping() {
  CHECK(BrowserCodeToX11KeySym("KeyA") == XK_a);
  CHECK(BrowserCodeToX11KeySym("KeyZ") == XK_z);
  CHECK(BrowserCodeToX11KeySym("Digit0") == XK_0);
  CHECK(BrowserCodeToX11KeySym("Digit9") == XK_9);
  CHECK(BrowserCodeToX11KeySym("Enter") == XK_Return);
  CHECK(BrowserCodeToX11KeySym("ControlLeft") == XK_Control_L);
  CHECK(BrowserCodeToX11KeySym("ShiftRight") == XK_Shift_R);
  CHECK(BrowserCodeToX11KeySym("MetaLeft") == XK_Super_L);
  CHECK(BrowserCodeToX11KeySym("F12") == XK_F12);
  CHECK(BrowserCodeToX11KeySym("UnknownKey") == 0);

  CHECK(OpenRemoteButtonToX11(0) == 1);
  CHECK(OpenRemoteButtonToX11(1) == 2);
  CHECK(OpenRemoteButtonToX11(2) == 3);
  CHECK(OpenRemoteButtonToX11(3) == 8);
  CHECK(OpenRemoteButtonToX11(4) == 9);
  CHECK(OpenRemoteButtonToX11(5) == 0);

  CHECK(UnicodeCodepointToKeySym('a') == 'a');
  CHECK(UnicodeCodepointToKeySym(0x4f60) == 0x01004f60u);  // '你'
  CHECK(UnicodeCodepointToKeySym('\n') == XK_Return);
  CHECK(UnicodeCodepointToKeySym(7) == 0);

  WheelAccumulator wheel;
  auto [hx1, vy1] = wheel.Push(0, 60);
  CHECK(hx1 == 0 && vy1 == 1);
  auto [hx2, vy2] = wheel.Push(-60, -120);
  CHECK(hx2 == -1 && vy2 == -2);
  // Small fractional steps accumulate.
  auto [hx3, vy3] = wheel.Push(0, 10);
  CHECK(hx3 == 0 && vy3 == 0);
  auto [hx4, vy4] = wheel.Push(0, 10);
  CHECK(hx4 == 0 && vy4 == 0);
  auto [hx5, vy5] = wheel.Push(0, 10);
  CHECK(hx5 == 0 && vy5 == 1);
}

void TestCursorPng() {
  const uint32_t argb[4] = {0xff123456u, 0x80800000u, 0x00000000u, 0xffffffffu};
  std::vector<uint8_t> rgba;
  ArgbPremulToRgba(argb, 4, rgba);
  CHECK(rgba.size() == 16);
  CHECK(rgba[0] == 0x12 && rgba[1] == 0x34 && rgba[2] == 0x56 && rgba[3] == 0xff);
  CHECK(rgba[4] == 255 && rgba[5] == 0 && rgba[6] == 0 && rgba[7] == 0x80);
  CHECK(rgba[8] == 0 && rgba[9] == 0 && rgba[10] == 0 && rgba[11] == 0);

  const auto png = EncodeRgbaPng(2, 2, rgba.data());
  CHECK(png.size() > 32);
  static constexpr uint8_t kSig[8] = {0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a};
  CHECK(std::memcmp(png.data(), kSig, 8) == 0);
}

void TestFfmpegHelpers() {
  int ow = 0, oh = 0;
  FitAspectEven(1920, 1080, 1280, 720, ow, oh);
  CHECK(ow == 1280 && oh == 720);
  FitAspectEven(1366, 768, 1920, 1080, ow, oh);
  CHECK(ow == 1366 && oh == 768);
  FitAspectEven(1365, 767, 1920, 1080, ow, oh);
  CHECK(ow == 1364 && oh == 766);

  const uint8_t h264_sps[] = {0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x65};
  const uint8_t h264_idr_only[] = {0, 0, 0, 1, 0x65, 0x88};
  const uint8_t hevc_vps[] = {0, 0, 0, 1, 0x40, 0x01, 0, 0, 0, 1, 0x26, 0x01};
  CHECK(StartsWithParameterSets(h264_sps, sizeof(h264_sps), false));
  CHECK(!StartsWithParameterSets(h264_idr_only, sizeof(h264_idr_only), false));
  CHECK(StartsWithParameterSets(hevc_vps, sizeof(hevc_vps), true));
}

void TestDesktopSelection() {
  setenv("XDG_SESSION_TYPE", "wayland", 1);
  setenv("WAYLAND_DISPLAY", "/dev/null/openremote-missing", 1);
  unsetenv("WAYLAND_SOCKET");
  setenv("DISPLAY", ":0", 1);
  CHECK(IsWaylandSession());
  auto capture = CreateCapture();
  CHECK(!capture || capture->capture_name().starts_with("Wayland"));
  CHECK(!capture || !capture->Open());
  auto input = CreateInput();
  CHECK(!input || !input->Start());
  if (input) {
    input->ReleaseAll();
    input->Stop();
  }
  unsetenv("XDG_SESSION_TYPE");
  CHECK(IsWaylandSession());
  setenv("XDG_SESSION_TYPE", "x11", 1);
  CHECK(!IsWaylandSession());
  CHECK(CreateCapture()->capture_name() == "X11");
  unsetenv("XDG_SESSION_TYPE");
  unsetenv("WAYLAND_DISPLAY");
  CHECK(!IsWaylandSession());
}

void TestBorrowedNV12() {
  constexpr int width = 32, height = 8, pitch = width * 4 + 13, out_pitch = width + 7;
  std::vector<uint8_t> pixels(height * pitch);
  for (size_t i = 0; i < pixels.size(); ++i) pixels[i] = (i * 31 + (i >> 4)) & 255;
  std::vector<uint8_t> y(out_pitch * height, 0xff), uv(out_pitch * height / 2, 0xff);
  CapturedFrame frame;
  for (bool flip : {false, true}) {
    frame.Borrow(pixels.data(), width, height, pitch, flip);
    CHECK(frame.bgra.empty());
    CHECK(frame.stride == (flip ? -pitch : pitch));
    CHECK(frame.pixels() == pixels.data() + (flip ? (height - 1) * pitch : 0));
    auto convert = [&](int w, int h, int stride) {
      return nv12::Convert(frame.pixels(), stride, w, h, y.data(), out_pitch, uv.data(), out_pitch);
    };
    CHECK(!convert(width - 2, height, frame.stride));
    CHECK(!convert(width, height - 1, frame.stride));
    CHECK(!convert(width, height, 4 * width - 1));
    CHECK(convert(width, height, frame.stride) == nv12::Available());
    if (!nv12::Available()) continue;
    for (int row = 0; row < height; row += 2) {
      for (int col = 0; col < width; col += 2) {
        double cb = 128, cr = 128;
        for (int j = 0; j < 2; ++j) {
          for (int i = 0; i < 2; ++i) {
            const auto* p = frame.pixels() + (row + j) * frame.stride + (col + i) * 4;
            const double luma = .2126 * p[2] + .7152 * p[1] + .0722 * p[0];
            const auto sample = y[(row + j) * out_pitch + col + i];
            CHECK(std::abs(sample - (16 + 219 * luma / 255)) < .52);
            cb += 224 * (p[0] - luma) / (8 * (1 - .0722) * 255);
            cr += 224 * (p[2] - luma) / (8 * (1 - .2126) * 255);
          }
        }
        const auto offset = row / 2 * out_pitch + col;
        CHECK(std::abs(uv[offset] - cb) < .52);
        CHECK(std::abs(uv[offset + 1] - cr) < .52);
      }
      for (int i = width; i < out_pitch; ++i) {
        CHECK(y[row * out_pitch + i] == 0xff && y[(row + 1) * out_pitch + i] == 0xff);
        CHECK(uv[row / 2 * out_pitch + i] == 0xff);
      }
    }
  }
}

void TestEncodeLane() {
  int submitted = 0;
  {
    EncodeLane lane;
    for (int i=0; i<256; ++i) {
      lane.Submit([&,i] { CHECK(submitted == i); ++submitted; });
    }
  }
  CHECK(submitted == 256);
}

void TestSoftwareColor() {
#ifdef OPENREMOTE_X265_444
  if (!std::getenv("OPENREMOTE_TEST_444")) return;
  auto enc = LinuxFfmpegEncoder::Open(256,256,256,256,60,4000000,true,true);
  CHECK(enc && !enc->hardware());
  std::vector<uint8_t> pixels(256*256*4,120);
  int count = 0;
  auto check = [&](const uint8_t* p, size_t size, bool key) {
    CHECK(key && StartsWithParameterSets(p,size,true));
    ++count;
  };
  CHECK(enc->EncodeBGRA(pixels.data(),1024,0,true,check));
  CHECK(enc->SetBitrate(2000000));
  CHECK(enc->EncodeBGRA(pixels.data(),1024,1500,true,check));
  CHECK(count == 2);
#endif
}

void TestVaapiRateChange() {
  CHECK(VaapiRateDelayMs(10000000, 2000000) < VaapiRateDelayMs(10000000, 50000000));
  CHECK(VaapiRateDelayMs(10000000, 10200000) > VaapiRateDelayMs(10000000, 50000000));
  // Hardware integration is opt-in so ordinary builds need no render device.
  if (!std::getenv("OPENREMOTE_TEST_VAAPI")) return;
  constexpr int width = 256, height = 256;
  const std::vector<uint8_t> pixels(width * height * 4, 128);
  for (const bool hevc : {false, true}) {
    auto enc = LinuxFfmpegEncoder::Open(width, height, width, height, 60, 1000000, hevc);
    CHECK(enc && enc->uses_vaapi());
    int frames = 0;
    auto check_key = [&](const uint8_t* data, size_t size, bool key) {
      CHECK(key && StartsWithParameterSets(data, size, hevc));
      ++frames;
    };
    CHECK(enc->EncodeBGRA(pixels.data(), width * 4, 0, true, check_key));
    CHECK(!enc->SetBitrate(1));
    CHECK(enc->SetBitrate(3000000));
    CHECK(enc->bitrate() == 1000000);
    // A failed trial must not publish data or invalidate the old encoder.
    CHECK(!enc->EncodeBGRA(pixels.data(), 1, 1500, false, check_key));
    CHECK(enc->bitrate() == 1000000 && frames == 1);
    CHECK(enc->EncodeBGRA(pixels.data(), width * 4, 3000, true, check_key));
    CHECK(enc->SetBitrate(4000000));
    CHECK(enc->EncodeBGRA(pixels.data(), width * 4, 4500, false, check_key));
    CHECK(enc->bitrate() == 4000000 && frames == 3);
    CHECK(enc->EncodeBGRA(pixels.data(),width*4,4800,false,check_key,nullptr,nullptr,true,true));
    // The first motion frame must reset references after the still picture.
    CHECK(enc->EncodeBGRA(pixels.data(),width*4,5200,false,check_key));
    CHECK(enc->SetBitrate(800000));
    CHECK(enc->EncodeBGRA(pixels.data(), width * 4, 6000, false, check_key));
    CHECK(enc->bitrate() == 800000 && frames == 6);
  }
}

void TestDisplaySanitize() {
  CHECK(SanitizeDisplayId("Virtual-1", 0) == "Virtual-1");
  CHECK(SanitizeDisplayId("HDMI:0/1", 0) == "HDMI_0_1");
  CHECK(SanitizeDisplayId("", 2) == "display-2");
}

}  // namespace

int main() {
  TestJsonRoundTrip();
  TestBase64();
  TestInputMapping();
  TestCursorPng();
  TestFfmpegHelpers();
  TestBorrowedNV12();
  TestEncodeLane();
  TestSoftwareColor();
  TestVaapiRateChange();
  TestDisplaySanitize();
  TestDesktopSelection();
  std::printf("linux_worker_test: all assertions passed\n");
  return 0;
}
