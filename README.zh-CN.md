<p align="center">
  <img src="packages/openremote_ui/assets/brand/mark.png" width="88" alt="OpenRemote 图标">
</p>

<h1 align="center">开源远控 · OpenRemote</h1>

<p align="center">
  随时随地控制你的电脑。局域网内直接配对，跨网络可自建服务器。
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest"><img src="https://img.shields.io/github/v/release/pepedd864/open-remote-releases?label=release" alt="最新版本"></a>
  <a href="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml"><img src="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml/badge.svg" alt="CI 状态"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--only-blue" alt="许可证：GPL-3.0-only"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest">下载</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="docs/SELF_HOSTING.zh-CN.md">自建服务器</a> ·
  <a href="docs/BUILD.zh-CN.md">从源码构建</a> ·
  <a href="#参与贡献">参与贡献</a>
</p>

<p align="center">QQ 交流群：<strong>1097100424</strong></p>

![电脑上的设备页，手机上显示同一批设备](assets/screenshots/zh/hero.webp)

OpenRemote 是一款开源远程桌面软件，覆盖 macOS、Windows、Linux、Android、iOS 和网页。同一局域网或组网内的设备无需账号即可直接配对连接；跨网络访问可自建信令与中继服务器。

> [!NOTE]
> OpenRemote 仍在积极开发，尚未发布 1.0。更新时请尽量让两端保持同一版本。界面支持简体中文和英文。

> [!WARNING]
> **安全提示：远程控制权限等于把电脑交给对方，请先读完再使用。**
>
> - **只从官方渠道下载。** 安装包只在 [open-remote-releases](https://github.com/pepedd864/open-remote-releases/releases/latest) 和官方国内镜像 [CNB](https://cnb.cool/openremote-app/open-remote-release/-/releases) 发布，不要安装群文件、网盘或他人转发的副本。
> - **自建服务必须使用 HTTPS。** HTTP 会明文传输密码和登录凭证，仅用于本机调试，不要绕过客户端限制。
> - **不要使用陌生人提供的服务器。** 服务器管理员可见账号、设备和连接记录，恶意服务器还可能冒充你的设备。
> - **警惕远程诈骗。** 任何自称客服、警察或银行人员要求你安装软件、提供验证码或确认配对的，都可能是诈骗。
> - **只配对自己信任的设备。** 配对后默认可直接控制桌面、读写文件和使用终端；设备丢失或转让后请立即取消配对并移出账号。
> - **保管好自建服务器。** 使用强密码并开启两步验证，不公开 `.env` 和密钥，及时更新服务端和客户端。
> - **只控制你有权使用的设备。** 未经同意控制或监视他人设备可能违法。

## 核心特性

**画质、色彩与高刷**

- 原生屏幕采集与硬件编解码，按两端能力协商 H.264、H.265、AV1，支持真彩 4:4:4、HDR10、实验性 5K–8K（H.265 SDR）及全链路「编解码与显示能力」自检。
- 移动端默认启用原生渲染，支持高刷新率屏幕。
- 弱网自适应码率与抗丢包，短暂断线时保留最后一帧，恢复后继续。
- 支持多显示器、单应用独立窗口、无屏虚拟屏（Windows 支持指定核显或独显）与 1:1 原始大小显示。
- 支持系统声音（macOS 音画分离独立恢复）、剪贴板同步和远程麦克风。

**全场景操控与外设**

- 手机与平板支持屏幕触控（含 Windows 被控端原生十指触控）、触控板指针、虚拟鼠键与外接键盘鼠标。
- PC 与移动端均支持「被控端鼠标」360° 相对位移与指针锁定，适配 3D 视角与游戏操作。
- 自定义虚拟键位布局（内置 WASD 游戏方案）；手机连接游戏手柄即可控制 Windows 电脑并内置手柄测试页。

**不只是远程桌面**

- 点对点文件传输，以及断开后会话继续运行的远程终端。
- 端口映射与无线副屏，将另一台设备扩展为无线显示器。
- 远程协助（设备 ID + 临时验证码或固定密码）与桌面端 `open-remote ctl` 命令行控制。

**安全与完全掌控**

- WebRTC（DTLS / SRTP）端到端加密传输，优先 P2P 直连，无法直连时自动切换自建 TURN 中继。
- 按电脑独立配置「被控前需要本机确认」（覆盖桌面、文件、终端、开关机、端口映射与同账号接管审批），支持防窥屏与结束后自动锁屏。
- Windows 安装系统助手后可远程操作锁屏、登录界面与 UAC 弹窗；macOS 13 及以上支持「局域网无人值守」免反复弹钥匙串。
- 账号、信令、中继与 `/admin` 网页管理后台全部可自建，支持中继黑白名单、关闭注册与邮箱邀请建号。

实际可用功能取决于两端平台与硬件，见[平台支持](#平台支持)。

## 界面截图

<table>
  <tr>
    <td width="50%"><img src="assets/screenshots/zh/desktop-session.webp" alt="macOS 上的远控会话，控制中心已打开"></td>
    <td width="50%"><img src="assets/screenshots/zh/desktop-capabilities.webp" alt="编解码与显示能力全链路自检，支持 H.264、H.265、AV1、真彩 4:4:4 与 HDR10"></td>
  </tr>
  <tr>
    <td align="center">远控会话</td>
    <td align="center">编解码与显示能力自检</td>
  </tr>
  <tr>
    <td width="50%"><img src="assets/screenshots/zh/desktop-files.webp" alt="在两台电脑之间传输文件"></td>
    <td width="50%"><img src="assets/screenshots/zh/desktop-lan-pairing.webp" alt="与局域网内的附近设备配对，并可开启 Mac 局域网无人值守"></td>
  </tr>
  <tr>
    <td align="center">文件传输</td>
    <td align="center">局域网配对</td>
  </tr>
  <tr>
    <td width="50%"><img src="assets/screenshots/zh/desktop-assistance.webp" alt="使用设备 ID 和验证码进行远程协助"></td>
    <td width="50%"><img src="assets/screenshots/zh/desktop-security.webp" alt="安全设置，可按电脑开启被控前本机确认、防窥屏和自动锁屏"></td>
  </tr>
  <tr>
    <td align="center">远程协助</td>
    <td align="center">安全与授权设置</td>
  </tr>
</table>

<table>
  <tr>
    <td width="25%"><img src="assets/screenshots/zh/phone-devices.webp" alt="手机上的设备列表"></td>
    <td width="25%"><img src="assets/screenshots/zh/phone-session-menu.webp" alt="手机上的会话操作面板"></td>
    <td width="25%"><img src="assets/screenshots/zh/phone-key-editor.webp" alt="手机上的键位编辑器"></td>
    <td width="25%"><img src="assets/screenshots/zh/phone-gamepad.webp" alt="手机上的手柄测试页"></td>
  </tr>
  <tr>
    <td align="center">设备列表</td>
    <td align="center">会话操作</td>
    <td align="center">键位编辑</td>
    <td align="center">手柄测试</td>
  </tr>
</table>

<table>
  <tr>
    <td width="50%"><img src="assets/screenshots/zh/phone-game-keys.webp" alt="手机横屏远控中的 WASD 游戏键位"></td>
    <td width="50%"><img src="assets/screenshots/zh/phone-multi-touch.webp" alt="手机横屏原生十指触控示意，右侧面板开启原生多点触控并支持最多 10 个触点"></td>
  </tr>
  <tr>
    <td align="center">横屏 WASD 游戏键位</td>
    <td align="center">原生十指触控（10 点并发）</td>
  </tr>
</table>

<sub>桌面截图来自 macOS 应用，手机截图来自 iOS 模拟器中运行的完整应用。设备名、硬件信息、验证码、多点触控画板和文件均为示例，远控画面来自应用内置的离线演示。</sub>

## 平台支持

| 平台 | 系统版本 | 架构 | 主控 | 被控 | 安装包 |
| --- | --- | --- | :---: | :---: | --- |
| macOS | macOS 12 及以上 | Apple Silicon（`arm64`） | ✅ | ✅ | `.dmg` / `.zip` / Homebrew |
| Windows | Windows 10 / 11（64 位） | `x64`（`x86_64`） | ✅ | ✅ | 安装程序 `.exe` / 免安装 `.zip` |
| Linux | Ubuntu 24.04+ 等 Debian 系 | `x64`（`amd64`） | ✅ | ✅ 仅 X11 | `.deb` |
| Android | Android 7.0（API 24）及以上 | `arm64-v8a` | ✅ | — | `.apk` |
| iOS / iPadOS | iOS / iPadOS 15 及以上 | `arm64` | ✅ | — | 未签名 `.ipa`（需自签） |
| 网页 | 支持 WebRTC 的现代浏览器 | 跨平台 | ✅ | — | 由自建服务器提供 |
| 自建服务端 | Linux（Docker 或独立二进制） | `amd64` / `arm64` | — | — | Docker 镜像 / `.tar.gz` |

- **系统版本与功能边界**：macOS 系统声音、开机自启动与局域网无人值守需 macOS 13+；HDR10 需两端硬件与系统支持（macOS 15+ / Windows 10+ / Android 14+ / iOS 17+）。
- **外设与触控范围**：游戏手柄与原生十指触控目前仅支持控制 Windows 被控端（主控端为移动端，十指触控亦支持 Windows 触屏）。
- **Linux 说明**：Linux 是最新加入的桌面平台，被控端仅支持 X11（暂不支持 Wayland），测试覆盖少于 macOS 和 Windows。
- **未覆盖架构**：官方发布包暂不提供 Intel Mac（`x86_64`）、Windows `arm64` 或 32 位 Android 安装包（如需其他架构可参考[分平台构建指南](docs/BUILD.zh-CN.md)自行编译）。

## 快速开始

### 安装

从 [GitHub Releases](https://github.com/pepedd864/open-remote-releases/releases/latest) 下载安装包，应用内更新会自动选择可用下载源。国内访问较慢时，可使用官方 [CNB 镜像](https://cnb.cool/openremote-app/open-remote-release/-/releases)直链：[Windows 安装程序](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-windows-x64-setup.exe) · [macOS DMG](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-macos-arm64.dmg) · [Linux deb](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-linux-x64.deb) · [Android APK](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-android.apk)。

macOS 也可以通过 Homebrew 安装：

```sh
brew tap pepedd864/open-remote https://github.com/pepedd864/open-remote-releases.git
brew install --cask open-remote
```

Windows 安装程序需要管理员确认，默认安装系统助手（用于操作锁屏和 UAC 弹窗），不需要时可取消勾选。

### 连接方式

- **局域网配对（免账号、免服务器）**：在两台设备上打开 OpenRemote 并允许本地网络，进入「局域网配对」选择附近电脑（Linux 或未发现时可手动输入地址），核对六位数字并在两端确认。被控电脑按系统提示授予屏幕录制与输入权限即可。可随时在设备信息底部取消配对。
- **组网直连（免账号）**：两台设备加入同一组网后，在被控端打开「局域网配对 → 本机配对码与地址」切换至组网地址，主控端输入地址或扫码核对数字即可配对。公网地址配对默认关闭，可在「设置 → 安全」按需开启。
- **跨网络账号连接**：发布的安装包已预填一个仅提供登录和信令（不提供中继）的服务器，两台设备能直连时即可使用。需要中继或希望完全掌握数据时，请参考[自建服务器指南](docs/SELF_HOSTING.zh-CN.md)。

## 文档与工具

- **[自建服务器指南](docs/SELF_HOSTING.zh-CN.md)**：Docker Compose 一键部署、端口放行、直连模式与 `/admin` 在线中继策略、关闭公开注册与邮箱邀请建号、网页客户端挂载与升级说明。
- **[分平台构建指南](docs/BUILD.zh-CN.md)**：Go / Flutter 开发环境、Windows 与 Linux FFmpeg 硬件编码 SDK、Android / iOS 核心库编译及本地测试。
- **命令行控制（`open-remote ctl`）**：在桌面端「设置 → 通用 → 命令行工具」启用后（Linux 安装包路径为 `/opt/openremote/open-remote`），可在应用运行时通过 `open-remote ctl devices`、`connect`、`screenshot` 等命令操作会话（`open-remote ctl -h` 查看全部命令）。

## 工作原理

```mermaid
flowchart LR
  V[主控设备] <-->|信令| S[你的服务器]
  S <-->|信令| H[被控电脑]
  V <==>|WebRTC 直连| H
  V <-.->|无法直连时| R[TURN 中继]
  R <-.-> H
```

局域网内已配对设备直接交换信令，不经过服务器和中继。客户端使用 Flutter 编写，采集、编解码、渲染和输入由 Swift、C++ 与 Kotlin 原生实现；传输层与服务端使用 Go，基于 [Pion WebRTC](https://github.com/pion/webrtc)。

| 路径 | 内容 |
| --- | --- |
| [`apps/openremote`](apps/openremote) | 全平台客户端应用 |
| [`packages/openremote_native`](packages/openremote_native) | 原生采集、编解码、渲染与输入 |
| [`packages/openremote_ui`](packages/openremote_ui) | 设计系统与共用组件 |
| [`packages/openremote_client`](packages/openremote_client) | 服务端 API 的 Dart 客户端 |
| [`cmd`](cmd)、[`internal`](internal) | Go 服务端、中继、传输与命令行 |
| [`deploy`](deploy) | Docker Compose 与 Linux 服务模板 |

## 安全

- 画面和数据通过 WebRTC 传输，两端之间采用 DTLS 与 SRTP 加密，中继仅转发密文数据包。
- 同账号连接与已配对设备默认免重复确认，有效协助码或固定密码默认直接放行；如需每次连接都经本机审批，请在被控电脑的「设置 → 安全」开启「被控前需要本机确认」。

如果怀疑存在安全漏洞，请按 [SECURITY.md](SECURITY.md) 的说明私下报告。

## 参与贡献

欢迎提交 Issue、建议和 PR，开始前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。可通过应用菜单或手机「我的」页的「帮助与反馈」反馈问题，并附带「分享日志」导出的脱敏日志（提交前仍请检查移除私人内容）。

## 许可证

OpenRemote 原创部分采用 [GNU 通用公共许可证第 3 版](LICENSE)（GPL-3.0-only），允许个人和商业使用、修改及分发。分发时请保留版权与 [NOTICE](NOTICE) 署名，并在分发二进制时提供对应源码，详见[再分发检查清单](docs/open-source-release.md)。

应用使用系统字体，网页端包含精简版 Noto Sans SC，终端包含 JetBrains Mono（均采用 OFL-1.1 许可）。第三方组件沿用各自许可证，见 [THIRD_PARTY.md](THIRD_PARTY.md)。
