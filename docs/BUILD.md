# Building OpenRemote

[简体中文](BUILD.zh-CN.md) · [Project home](../README.md)

Start every section at the repository root. Install Go as specified by [go.mod](../go.mod), Flutter (CI uses 3.50.1) and the native toolchain for your target. Run `flutter doctor` to check your setup. Use a fresh dedicated work directory for each FFmpeg build. These scripts replace their own output and intermediate directories. Avoid spaces in the toolchain and work paths.

## Shared setup

Use Bash for the font script (Git Bash on Windows). Fetch the fonts before building or running widget tests.

```bash
./scripts/fetch-fonts.sh
(cd apps/openremote && flutter pub get --enforce-lockfile)
```

## Windows x64

Use Visual Studio with the Desktop development with C++ workload. The remote session transport is a separate Go executable. Build it **before** running Flutter. Without it, the UI can start but remote sessions will be unavailable.

Run in PowerShell on Windows x64. If using the optional FFmpeg SDK below, set its path in this same shell before invoking Flutter.

```powershell
New-Item -ItemType Directory -Force .build | Out-Null
go build -o .build/open-remote-windows.exe ./cmd/open-remote
if ($LASTEXITCODE -ne 0) { throw "Go build failed" }
Set-Location apps/openremote
flutter run -d windows
```

[CMake](../apps/openremote/windows/CMakeLists.txt) places the helper beside `OpenRemote.exe` as `open-remote.exe`. To use a different build, set `$env:OPENREMOTE_HELPER_EXE` to its absolute path. Rebuild the helper after changing Go code.

### FFmpeg for Windows

For FFmpeg hardware encoders, use a Unix build host with LLVM-MinGW, curl, Git, CMake, Make, patch, tar, xz, shasum and zip. Replace the first argument with the LLVM-MinGW root containing `bin/`. The second argument is the dedicated work directory.

```sh
./scripts/build-windows-ffmpeg.sh /opt/llvm-mingw "$PWD/.build/windows-ffmpeg"
```

Copy the resulting `.build/windows-ffmpeg/ffmpeg-windows.zip` to the same path in the Windows checkout. In PowerShell, before the Windows build above, extract it into a new directory and point CMake at the SDK root.

```powershell
Expand-Archive .build/windows-ffmpeg/ffmpeg-windows.zip -DestinationPath .build/ffmpeg-sdk
$env:OPENREMOTE_FFMPEG_SDK_DIR = (Resolve-Path .build/ffmpeg-sdk).Path
```

The SDK root contains `include/`, `licenses/` and `bin/` with `avcodec-62.dll` and `avutil-60.dll`. Hardware encoder availability also depends on the GPU and driver.

## Linux x64

Build on x86-64 Linux. Install the Flutter Linux toolchain, a C++20 compiler, CMake, Make, pkg-config, Python 3, dpkg, Git, curl, patch, tar and xz. On Debian or Ubuntu install development headers for zlib, VA-API, DRM, GTK 3, epoxy, Opus, X11, Xext, Xdamage, Xrandr, Xtst and Xfixes. NASM and patchelf are optional.

For desktop LAN discovery, install `libavahi-client-dev` and `libavahi-glib-dev` before building. The desktop app uses the system Avahi daemon to publish and browse `_openremote._tcp.local` over IPv4. The standalone host does not need Avahi.

To verify discovery, launch the GUI and check `lan.discoveryFailed` in `open-remote ctl status --json`. With no paired peers, toggle LAN visibility and check that the local service appears and disappears in `avahi-browse -rt _openremote._tcp` (avahi-utils). Use another device on the same LAN for end-to-end discovery. The host filters its own addresses. The pairing page, sidebar and `lan.nearby` count include discovered desktop hosts on the same account until they are paired. Use `open-remote ctl devices --json` to check `nearby` and `paired` separately. Both devices must confirm the pairing code.

```bash
./scripts/build-linux-ffmpeg.sh "$PWD/.build/linux-ffmpeg"
FFMPEG_DIR="$PWD/.build/linux-ffmpeg/out" ./scripts/package-linux-app.sh
```

The first command creates `out/{include,lib,licenses}` and `ffmpeg-linux-amd64.tar.gz` inside the work directory. For a prebuilt SDK, set `FFMPEG_DIR` to the extracted root. The packaging script builds the Go helper and Linux worker, runs CTest and bundles the shared libraries with the app in `.build/linux-app-dist/`. For host-only packaging, use `scripts/package-linux-host.sh` with the same variable.

For experimental Wayland hosting install `libwayland-dev` (≥ 1.20), `libwayland-bin` and `libxkbcommon-dev`. Without these dependencies the build falls back to X11 only. Pass `-DOPENREMOTE_WAYLAND=OFF` to CMake to explicitly select that build. The CLI host build below does not require Flutter.

Run `open-remote host probe` in the logged-in graphical session. Check for `wayland: true` and a nonempty codec list. The probe checks protocols, outputs and encoders without capturing pixels or sending input. User services need the session's `WAYLAND_DISPLAY` and `XDG_RUNTIME_DIR`.

Wayland builds detect DMA-BUF dependencies by default. On Debian these are `wayland-protocols` (with stable/linux-dmabuf), `libgbm-dev`, `libegl-dev`, `libgles-dev`, `libdrm-dev` and `libva-dev`. This path requires wlr-screencopy v3, an importable linear buffer and VAAPI. Otherwise capture uses shared memory. Set `-DOPENREMOTE_DMABUF=OFF` at build time or launch with `OPENREMOTE_DMABUF=0` for a comparison. The `dma` count on each `linux-video` log line reports frames actually processed through DMA-BUF.

Upgrade the Go helper, worker and Flutter desktop application together. Automatic selection negotiates H.265 or H.264. For optional manual HEVC 4:4:4, install `libx265-dev` and pass `-DOPENREMOTE_X265_444=ON` when building the native worker directly. This CPU encoder requires a matching system x265 ABI and a compatible viewer. It may reduce frame rate. Keep x265 out of the LGPL FFmpeg SDK.

Tested on nested niri 26.04. Requires wl_output v4, wlr-screencopy, wlr-virtual-pointer v2 and virtual-keyboard. These direct compositor interfaces do not display a portal picker. Only authorize trusted peers. View-only sessions do not enable virtual input. Portal-only desktops, rotated screens, Wayland clipboard sync and text outside the US keymap are unsupported. Unplugging the selected output never switches sharing to another monitor automatically.

```bash
FFMPEG_DIR="$PWD/.build/linux-ffmpeg/out" bash scripts/package-linux-host.sh
open-remote host probe
```

See the [redistribution checklist](open-source-release.md) before shipping FFmpeg binaries.

## macOS and mobile

On macOS with Xcode, run `cd apps/openremote && flutter run -d macos`. The Xcode build embeds the Go transport.

For mobile, first build the core from the repository root using **one** command for your platform. Android requires the SDK and NDK (set `ANDROID_NDK_HOME` if needed). iOS requires macOS with Xcode and the appropriate simulator runtime or device signing.

```bash
./scripts/build-android-core.sh
# or
./scripts/build-ios-core.sh
```

Then run `flutter devices` and use `flutter run -d <device-id>` from `apps/openremote`. Rebuild the core after changing Go code.

## Web and tests

See [web deployment](../README.md#optional-web-client). To run a local web client after shared setup, build with `./scripts/build-web.sh` and run the following command from the root. Open <http://127.0.0.1:8080/>.

```sh
go run ./cmd/open-remote signal -account-dir .build/accounts -flutter-web-dir "$PWD/.build/web"
```

Run the public tests with no HTTP proxy for loopback connections. No account, external server or physical device is required.

```bash
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
go test ./...
(cd apps/openremote && flutter test --no-pub)
```
