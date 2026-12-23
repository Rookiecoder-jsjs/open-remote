# 从源码构建 OpenRemote

[English](BUILD.md) · [项目首页](../README.zh-CN.md)

各节命令均从仓库根目录开始。请按 [go.mod](../go.mod) 安装 Go，准备 Flutter（CI 使用 3.50.1）和目标平台的原生工具链。用 `flutter doctor` 检查环境。FFmpeg 脚本会替换工作目录中的构建产物和中间目录，请为每个平台准备专用目录，工具链和工作目录的路径都不要有空格。

## 通用准备

字体脚本需要 Bash，Windows 可以使用 Git Bash。编译客户端或运行组件测试前，请先准备字体和依赖。

```bash
./scripts/fetch-fonts.sh
(cd apps/openremote && flutter pub get --enforce-lockfile)
```

## Windows x64

安装 Visual Studio 并选择「使用 C++ 的桌面开发」工作负载。远控会话依赖独立的 Go 传输程序。**先编译传输程序，再运行 Flutter**，否则可能打开主界面却无法远控。

以下命令在 Windows x64 的 PowerShell 中执行。若需下节介绍的 FFmpeg 硬件编码，请在同一个终端中先设置 SDK 路径。

```powershell
New-Item -ItemType Directory -Force .build | Out-Null
go build -o .build/open-remote-windows.exe ./cmd/open-remote
if ($LASTEXITCODE -ne 0) { throw "Go build failed" }
Set-Location apps/openremote
flutter run -d windows
```

[CMake](../apps/openremote/windows/CMakeLists.txt) 会把传输程序以 `open-remote.exe` 的名称放在 `OpenRemote.exe` 旁边。若要指定其他构建产物，请将 `$env:OPENREMOTE_HELPER_EXE` 设为其绝对路径。修改 Go 代码后请重新编译传输程序。

### Windows 版 FFmpeg

要启用 FFmpeg 硬件编码，请在 Unix 构建机上准备 LLVM-MinGW、curl、Git、CMake、Make、patch、tar、xz、shasum 和 zip。第一个参数替换为包含 `bin/` 的 LLVM-MinGW 根目录，第二个参数是专用工作目录。

```sh
./scripts/build-windows-ffmpeg.sh /opt/llvm-mingw "$PWD/.build/windows-ffmpeg"
```

将生成的 `.build/windows-ffmpeg/ffmpeg-windows.zip` 复制到 Windows 仓库的相同位置。执行上面的 Windows 构建命令前，在 PowerShell 中解压至新目录并设置 SDK 路径。

```powershell
Expand-Archive .build/windows-ffmpeg/ffmpeg-windows.zip -DestinationPath .build/ffmpeg-sdk
$env:OPENREMOTE_FFMPEG_SDK_DIR = (Resolve-Path .build/ffmpeg-sdk).Path
```

SDK 根目录应包含 `include/`、`licenses/` 和 `bin/`，其中 `bin/` 下需有 `avcodec-62.dll` 和 `avutil-60.dll`。可用的硬件编码器还取决于显卡和驱动。

## Linux x64

请在 x86-64 Linux 上构建。准备 Flutter Linux 工具链、C++20 编译器、CMake、Make、pkg-config、Python 3、dpkg、Git、curl、patch、tar 和 xz。在 Debian 或 Ubuntu 上，还需要 zlib、VA-API、DRM、GTK 3、epoxy、Opus、X11、Xext、Xdamage、Xrandr、Xtst 和 Xfixes 的开发包。NASM 和 patchelf 可选。

构建图形版前请安装 `libavahi-client-dev` 和 `libavahi-glib-dev`。图形客户端通过系统 Avahi 服务在 IPv4 局域网中发布和查找 `_openremote._tcp.local`。独立命令行被控端无需 Avahi。

启动图形版后可用 `open-remote ctl status --json` 检查 `lan.discoveryFailed`。在未配对状态下切换局域网可见性，用 `avahi-browse -rt _openremote._tcp`（avahi-utils）核对本机服务是否随之出现和撤销。被控端会过滤本机地址，验证设备发现时请使用同一局域网的另一台设备。局域网内发现的同账号电脑会显示在配对页，并计入侧栏和 `lan.nearby` 的待配对数量。两端核对配对码并确认后，该设备从待配对列表移除。可在 `open-remote ctl devices --json` 中分别检查 `nearby` 与 `paired`。

```bash
./scripts/build-linux-ffmpeg.sh "$PWD/.build/linux-ffmpeg"
FFMPEG_DIR="$PWD/.build/linux-ffmpeg/out" ./scripts/package-linux-app.sh
```

第一条命令会在工作目录内生成 `out/{include,lib,licenses}` 和 `ffmpeg-linux-amd64.tar.gz`。也可以直接将 `FFMPEG_DIR` 指向预编译 SDK 的解压根目录。打包脚本会编译 Go 传输程序和 Linux 被控进程，运行 CTest，并将共享库与应用一起打包到 `.build/linux-app-dist/`。只打包被控端时，使用相同环境变量运行 `scripts/package-linux-host.sh`。

Wayland 被控端还需要 `libwayland-dev`（≥ 1.20）、`libwayland-bin` 和 `libxkbcommon-dev`。构建时缺少这些依赖会退回仅支持 X11 的版本，也可以显式指定 `-DOPENREMOTE_WAYLAND=OFF`。无需 Flutter 的命令行被控端可用下方的打包命令构建。安装命令行版后再运行探测命令。

在已登录的图形会话中运行 `open-remote host probe`。Wayland 可用时，输出中的 `wayland` 为 true，且 `codecs` 非空。探测只检查协议、显示器和编码器，不截屏、不模拟输入。使用用户服务时，用户管理器需要拿到本次会话的 `WAYLAND_DISPLAY` 和 `XDG_RUNTIME_DIR`。

Wayland 采集默认探测 DMA-BUF 构建依赖。Debian 可安装 `wayland-protocols`（需含 stable/linux-dmabuf）、`libgbm-dev`、`libegl-dev`、`libgles-dev`、`libdrm-dev` 和 `libva-dev`。需要 wlr-screencopy v3、可导入的线性缓冲区和 VAAPI。条件不满足时沿用共享内存。用 `-DOPENREMOTE_DMABUF=OFF` 禁用构建，或在启动客户端前设置 `OPENREMOTE_DMABUF=0` 做对照。实际使用情况看被控端日志中 `linux-video` 的 `dma` 帧数。

图形版的 Go 助手、原生 worker 和 Flutter 界面需配套更新。自动模式协商 H.265 或 H.264。手动真彩 4:4:4 默认不编译。单独构建原生 worker 时，可安装 `libx265-dev` 并给 CMake 传入 `-DOPENREMOTE_X265_444=ON`。运行时需要与头文件 ABI 匹配的系统 x265，且对端必须支持相应 HEVC 档次。它使用 CPU，可能降低帧率。不要将 x265 编入项目的 LGPL FFmpeg SDK。

此实现针对 niri 26.04，要求合成器提供 wl_output v4、wlr-screencopy、wlr-virtual-pointer v2 和 virtual-keyboard。它使用合成器直接开放的接口，不会弹出门户选屏窗口。请只向可信设备授权。仅观看时不启用虚拟输入。暂不支持只提供门户的桌面、旋转屏幕、Wayland 剪贴板同步或美式键盘布局以外的直接文本输入。断开选中的屏幕后不会自动共享其他屏幕。

```bash
FFMPEG_DIR="$PWD/.build/linux-ffmpeg/out" bash scripts/package-linux-host.sh
open-remote host probe
```

分发包含 FFmpeg 的安装包前，请查阅[再分发检查清单](open-source-release.md)。

## macOS 和移动端

在已安装 Xcode 的 Mac 上运行 `cd apps/openremote && flutter run -d macos`。Xcode 构建过程会嵌入 Go 传输程序。

移动端先按目标平台在仓库根目录执行下面的一条命令。Android 需要 SDK 和 NDK，可通过 `ANDROID_NDK_HOME` 指定 NDK。iOS 需要 macOS、Xcode 和对应的模拟器运行时或真机签名。

```bash
./scripts/build-android-core.sh
# 或者
./scripts/build-ios-core.sh
```

随后运行 `flutter devices`，进入 `apps/openremote` 执行 `flutter run -d <设备编号>`。修改 Go 代码后请重新构建移动端核心库。

## 网页与测试

Docker 部署请参考[可选的网页客户端](../README.zh-CN.md#可选的网页客户端)。本地调试时，完成通用准备后运行 `./scripts/build-web.sh`，再从仓库根目录执行以下命令，打开 <http://127.0.0.1:8080/>。

```sh
go run ./cmd/open-remote signal -account-dir .build/accounts -flutter-web-dir "$PWD/.build/web"
```

以下测试无需账号、外部服务或真机。请在测试终端中关闭 HTTP 代理，避免影响本地回环连接。

```bash
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
go test ./...
(cd apps/openremote && flutter test --no-pub)
```
