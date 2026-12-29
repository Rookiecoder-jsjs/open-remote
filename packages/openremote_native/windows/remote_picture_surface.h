// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_PICTURE_SURFACE_H_
#define OPENREMOTE_NATIVE_REMOTE_PICTURE_SURFACE_H_

#include <windows.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <vector>

#include "decoded_picture.h"

namespace openremote_native {

// The one window the remote picture is shown in, SDR and HDR alike. Windows
// composites its swap chain directly; a change between SDR and HDR switches the
// chain's format and colour space and keeps the window. Flutter owns the
// surrounding controls and all pointer input.
//
// The window lives on the platform thread and the swap chain on the presenting
// thread. The platform thread never waits for the presenting one: DXGI may send
// messages to the window while it works.
class PictureSurface {
 public:
  static bool HasHDROutput();

  // Platform thread. [changed] (platform thread): the picture must be drawn
  // again, or where it goes may have changed.
  PictureSurface(HWND parent, std::function<void()> changed);
  ~PictureSurface();  // Any thread.
  PictureSurface(const PictureSurface&) = delete;
  PictureSurface& operator=(const PictureSurface&) = delete;

  // Platform thread. Empty [bounds] hide the window.
  void SetBounds(const RECT& bounds, const std::vector<RECT>& exclusions);
  // Platform thread: shows the picture in [host], a split window, instead of
  // where SetBounds puts it. Null: back there. Call before [host] goes away.
  void SetHost(HWND host, const RECT& bounds);
  void Close();

  // Presenting thread from here on.
  enum class Place {
    kNone,       // No window, or Flutter covers the picture.
    kMinimized,  // Nobody sees it.
    kWindow,  // The picture completely covers the Flutter texture.
    kWindowWithTexture,  // Not yet shown or clipped around overlays.
  };
  Place place() const;
  enum class Ready { kYes, kNotYet, kStuck };
  // Waits until the compositor took the last picture, so that the next one is
  // chosen as late as possible and none queue up.
  Ready WaitReady();
  enum class Result { kPresented, kSkipped, kBusy, kNoHdr, kFailed, kDeviceLost };
  // [ready] sees the converted picture right before it is presented; false
  // skips it.
  Result Present(const DecodedPicture& picture, const std::function<bool(ID3D11Texture2D*)>& ready);
  // The number of the last presented picture, for Displayed.
  UINT present_count() const;
  // The newest picture Windows reports on the screen.
  struct Displayed {
    UINT present_count = 0;
    int64_t at_qpc = 0;
  };
  bool LastDisplayed(Displayed* displayed) const;
  HWND handle() const;
  // Gives up the swap chain; the next Present makes a new one.
  void Release();

 private:
  struct Window;
  struct Graphics;
  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam);
  bool OpenWindow();
  void PutWindow(const RECT& bounds, const std::vector<RECT>& exclusions);
  Result OpenGraphics(const DecodedPicture& picture, HWND window);

  const HWND home_;  // Null: only ever in a host.
  std::atomic<HWND> parent_;
  RECT home_bounds_{};
  std::vector<RECT> home_exclusions_;
  std::shared_ptr<Window> window_;
  std::unique_ptr<Graphics> graphics_;
};

}  // namespace openremote_native

#endif  // OPENREMOTE_NATIVE_REMOTE_PICTURE_SURFACE_H_
