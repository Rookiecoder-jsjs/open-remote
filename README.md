<p align="center">
  <img src="packages/openremote_ui/assets/brand/mark.png" width="88" alt="OpenRemote logo">
</p>

<h1 align="center">OpenRemote</h1>

<p align="center">
  Control your computers from anywhere. Pair directly on your local network, or host your own server.
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest"><img src="https://img.shields.io/github/v/release/pepedd864/open-remote-releases?label=release" alt="Latest release"></a>
  <a href="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml"><img src="https://github.com/pepedd864/open-remote/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--only-blue" alt="License: GPL-3.0-only"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/pepedd864/open-remote-releases/releases/latest">Download</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="docs/SELF_HOSTING.md">Self-hosting</a> ·
  <a href="docs/BUILD.md">Building</a> ·
  <a href="#contributing">Contributing</a>
</p>

<p align="center">QQ group (mainly in Chinese): <strong>1097100424</strong></p>

![The device page on a computer, with the same devices listed on a phone](assets/screenshots/en/hero.webp)

OpenRemote is an open-source remote desktop for macOS, Windows, Linux, Android, iOS and the web. Devices on the same local or overlay network can pair and connect directly without an account; to reach computers across networks, host your own signaling and relay server.

> [!NOTE]
> OpenRemote is under active development and has not reached 1.0. Keep both devices on the same version where possible. The interface is available in English and Simplified Chinese.

> [!WARNING]
> **Security notice: remote access gives the other side control of your computer. Read this before you start.**
>
> - **Download only from official channels.** Installers are published only at [open-remote-releases](https://github.com/pepedd864/open-remote-releases/releases/latest) and our official [CNB mirror](https://cnb.cool/openremote-app/open-remote-release/-/releases). Do not install copies forwarded in chat groups or file-sharing sites.
> - **Always use HTTPS when self-hosting.** HTTP sends passwords and sign-in tokens in plain text; use it only for local debugging and never bypass the client's check.
> - **Do not use a stranger's server.** The administrator can see accounts, devices and connection logs, and a malicious server could impersonate your devices.
> - **Watch out for scams.** Anyone claiming to be support, police or a bank who asks you to install software, share a code or approve a pairing may be a scammer.
> - **Pair only with devices you trust.** Paired devices can access the desktop, files and terminal by default. If a device is lost or given away, unpair it and remove it from your account immediately.
> - **Protect your server.** Use strong passwords and two-factor authentication, keep `.env` and secrets private, and keep both server and clients updated.
> - **Control only authorized devices.** Accessing or monitoring someone else's device without consent may be illegal.

<details>
<summary><strong>安全提示（简体中文）</strong>：远程控制权限等于把电脑交给对方，使用前请先展开阅读</summary>
<ul>
<li><strong>只从官方渠道下载。</strong>安装包只在 <a href="https://github.com/pepedd864/open-remote-releases/releases/latest">open-remote-releases</a> 和官方国内镜像 <a href="https://cnb.cool/openremote-app/open-remote-release/-/releases">CNB</a> 发布，不要安装群文件、网盘或他人转发的副本。</li>
<li><strong>自建服务必须使用 HTTPS。</strong>HTTP 会明文传输密码和登录凭证，仅用于本机调试，不要绕过客户端限制。</li>
<li><strong>不要使用陌生人提供的服务器。</strong>服务器管理员可见账号、设备和连接记录，恶意服务器还可能冒充你的设备。</li>
<li><strong>警惕远程诈骗。</strong>任何自称客服、警察或银行人员要求你安装软件、提供验证码或确认配对的，都可能是诈骗。</li>
<li><strong>只配对自己信任的设备。</strong>配对后默认可直接控制桌面、读写文件和使用终端；设备丢失或转让后请立即取消配对并移出账号。</li>
<li><strong>保管好自建服务器。</strong>使用强密码并开启两步验证，不公开 <code>.env</code> 和密钥，及时更新服务端和客户端。</li>
<li><strong>只控制你有权使用的设备。</strong>未经同意控制或监视他人设备可能违法。</li>
</ul>
</details>

## Features

**Picture, colour and high refresh**

- Native screen capture and hardware codecs negotiating H.264, H.265 and AV1, with True Colour 4:4:4, HDR10, experimental 5K–8K (H.265 SDR) and an end-to-end **Codec & Display Capabilities** self-check.
- Native mobile rendering with high-refresh-rate display support.
- Adaptive bitrate and packet-loss recovery on weak networks, keeping the last frame on screen while reconnecting.
- Multiple monitors, separate windows for individual remote apps, virtual displays for headless hosts (with GPU selection on multi-GPU Windows) and 1:1 actual-size viewing.
- System audio (with decoupled auto-recovery on macOS), clipboard sync and remote microphone.

**Input and peripherals**

- Direct touch (including native 10-finger multi-touch on Windows hosts), trackpad pointer mode, on-screen mouse/keyboard and external keyboards and mice on phones and tablets.
- 360° relative host-cursor movement with pointer lock across desktop and mobile for 3D apps and games.
- Custom virtual key layouts with a built-in WASD gaming preset; connect a game controller to your phone to control a Windows PC, complete with an interactive controller tester.

**Beyond the desktop**

- Peer-to-peer file transfer and persistent remote terminal sessions that keep running after you disconnect.
- Port mapping and wireless second display mode to turn another device into an extra screen.
- Remote assistance (device ID with temporary code or fixed password) and desktop automation via `open-remote ctl`.

**Security and control**

- End-to-end encrypted WebRTC (DTLS / SRTP), connecting peer-to-peer whenever possible and falling back automatically to your TURN relay.
- Per-host **Ask before allowing remote access** toggle (covering desktop, file transfer, terminal, power actions, port mapping and same-account takeover approval), plus privacy screen and lock-on-end.
- Windows system helper supports lock screen, sign-in screen and UAC prompts; macOS 13+ offers optional **Unattended LAN access** without repeated keychain prompts.
- Fully self-hostable accounts, signaling, relay and `/admin` web console with relay allow/blocklists, invite-only registration and user management.

Available features depend on both platforms and hardware. See [Platform support](#platform-support).

## Screenshots

<table>
  <tr>
    <td width="50%"><img src="assets/screenshots/en/desktop-session.webp" alt="A remote session on macOS with the control centre open"></td>
    <td width="50%"><img src="assets/screenshots/en/desktop-capabilities.webp" alt="End-to-end codec and display capabilities check showing H.264, H.265, AV1, True Colour 4:4:4 and HDR10"></td>
  </tr>
  <tr>
    <td align="center">Remote session</td>
    <td align="center">Codec & display capabilities</td>
  </tr>
  <tr>
    <td width="50%"><img src="assets/screenshots/en/desktop-files.webp" alt="Transferring files between two computers"></td>
    <td width="50%"><img src="assets/screenshots/en/desktop-lan-pairing.webp" alt="Pairing with a nearby device on the local network with macOS unattended LAN access"></td>
  </tr>
  <tr>
    <td align="center">File transfer</td>
    <td align="center">LAN pairing</td>
  </tr>
  <tr>
    <td width="50%"><img src="assets/screenshots/en/desktop-assistance.webp" alt="Remote assistance with a device ID and verification code"></td>
    <td width="50%"><img src="assets/screenshots/en/desktop-security.webp" alt="Security settings with per-host local approval, privacy screen and lock on end"></td>
  </tr>
  <tr>
    <td align="center">Remote assistance</td>
    <td align="center">Security & approval</td>
  </tr>
</table>

<table>
  <tr>
    <td width="25%"><img src="assets/screenshots/en/phone-devices.webp" alt="Device list on a phone"></td>
    <td width="25%"><img src="assets/screenshots/en/phone-session-menu.webp" alt="Session menu on a phone"></td>
    <td width="25%"><img src="assets/screenshots/en/phone-key-editor.webp" alt="Key layout editor on a phone"></td>
    <td width="25%"><img src="assets/screenshots/en/phone-gamepad.webp" alt="Controller test page on a phone"></td>
  </tr>
  <tr>
    <td align="center">Devices</td>
    <td align="center">Session menu</td>
    <td align="center">Layout editor</td>
    <td align="center">Controller test</td>
  </tr>
</table>

<table>
  <tr>
    <td width="50%"><img src="assets/screenshots/en/phone-game-keys.webp" alt="A phone in landscape with the WASD layout"></td>
    <td width="50%"><img src="assets/screenshots/en/phone-multi-touch.webp" alt="Landscape native 10-finger touch demo with the Native multi-touch toggle enabled"></td>
  </tr>
  <tr>
    <td align="center">Landscape WASD keys</td>
    <td align="center">Native 10-finger touch</td>
  </tr>
</table>

<sub>Desktop screenshots come from the macOS app. Phone screenshots come from the full app in the iOS Simulator. Device names, hardware info, codes, touch canvas and files are examples, and session pictures use the built-in offline demo.</sub>

## Platform support

| Platform | OS version | Architecture | Viewer | Host | Package |
| --- | --- | --- | :---: | :---: | --- |
| macOS | macOS 12 or later | Apple Silicon (`arm64`) | ✅ | ✅ | `.dmg` / `.zip` / Homebrew |
| Windows | Windows 10 / 11 (64-bit) | `x64` (`x86_64`) | ✅ | ✅ | Installer `.exe` / portable `.zip` |
| Linux | Ubuntu 24.04+ / Debian-based | `x64` (`amd64`) | ✅ | ✅ X11 only | `.deb` |
| Android | Android 7.0 (API 24) or later | `arm64-v8a` | ✅ | — | `.apk` |
| iOS / iPadOS | iOS / iPadOS 15 or later | `arm64` | ✅ | — | Unsigned `.ipa` (self-sign) |
| Web | Modern browsers with WebRTC | Cross-platform | ✅ | — | Served by your own server |
| Self-hosted server | Linux (Docker or binary) | `amd64` / `arm64` | — | — | Docker image / `.tar.gz` |

- **OS feature thresholds**: macOS system audio, launch at login and unattended LAN access require macOS 13+; HDR10 requires hardware and OS support on both sides (macOS 15+ / Windows 10+ / Android 14+ / iOS 17+).
- **Controller and multi-touch scope**: game controllers and native 10-finger multi-touch currently target Windows hosts (from mobile controllers, plus Windows touchscreens for multi-touch).
- **Linux status**: Linux is the newest desktop platform; hosting supports X11 only (no Wayland yet) and has less test coverage than macOS and Windows.
- **Architectures without official builds**: Intel Mac (`x86_64`), Windows `arm64` and 32-bit Android packages are not published officially (see the [Platform Build Guide](docs/BUILD.md) to build from source).

## Getting started

### Install

Download installers from [GitHub Releases](https://github.com/pepedd864/open-remote-releases/releases/latest); in-app updates automatically select a working mirror. If GitHub is slow from mainland China, use our official [CNB mirror](https://cnb.cool/openremote-app/open-remote-release/-/releases): [Windows installer](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-windows-x64-setup.exe) · [macOS DMG](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-macos-arm64.dmg) · [Linux deb](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-linux-x64.deb) · [Android APK](https://cnb.cool/openremote-app/open-remote-release/-/releases/latest/download/open-remote-android.apk).

On macOS, you can also install via Homebrew:

```sh
brew tap pepedd864/open-remote https://github.com/pepedd864/open-remote-releases.git
brew install --cask open-remote
```

The Windows installer requests administrator approval and installs the system helper by default (for lock screen and UAC control); clear the checkbox if you prefer not to install it.

### Connect

- **LAN pairing (no account or server)**: open OpenRemote on both devices, allow local network access, choose **LAN pairing**, select the nearby computer (or enter its address manually on Linux), match the six-digit code on both sides and grant screen recording and input permissions on the host. Revoke anytime at the bottom of Device Info.
- **Overlay network (no account)**: once both devices share an overlay network, open **LAN pairing → Pairing code and address** on the host, switch to the overlay address and enter it (or scan the QR code) on the controller. Pairing over public IPs is off by default under **Settings → Security**.
- **Across networks with an account**: official builds come pre-filled with a signaling-only server (no relay) that works when peer-to-peer connections succeed. For relay support or full data ownership, see the [Self-Hosting Guide](docs/SELF_HOSTING.md).

## Documentation and tools

- **[Self-Hosting Guide](docs/SELF_HOSTING.md)**: Docker Compose deployment, firewall ports, direct-only mode and `/admin` runtime relay policies, invite-only registration, optional web client and upgrade notes.
- **[Platform Build Guide](docs/BUILD.md)**: Go / Flutter setup, Windows and Linux FFmpeg hardware-encoder SDKs, Android / iOS core builds and local test suites.
- **Command-line control (`open-remote ctl`)**: enable under **Settings → General → Command-line tool** on desktop (`/opt/openremote/open-remote` on Linux), then run `open-remote ctl devices`, `connect`, `screenshot` and more while the app is running (`open-remote ctl -h` for all commands).

## How it works

```mermaid
flowchart LR
  V[Controlling device] <-->|Signaling| S[Your server]
  S <-->|Signaling| H[Controlled computer]
  V <==>|Direct WebRTC connection| H
  V <-.->|Fallback| R[TURN relay]
  R <-.-> H
```

On a local network, paired devices exchange signaling directly without a server or relay. Clients are built with Flutter alongside native Swift, C++ and Kotlin code for capture, codecs, rendering and input; the transport and server are written in Go on top of [Pion WebRTC](https://github.com/pion/webrtc).

| Path | Contents |
| --- | --- |
| [`apps/openremote`](apps/openremote) | Client app for all platforms |
| [`packages/openremote_native`](packages/openremote_native) | Native capture, codecs, rendering and input |
| [`packages/openremote_ui`](packages/openremote_ui) | Design system and shared components |
| [`packages/openremote_client`](packages/openremote_client) | Dart client for the server API |
| [`cmd`](cmd), [`internal`](internal) | Go server, relay, transport and CLI |
| [`deploy`](deploy) | Docker Compose and Linux service templates |

## Security

- Media and data travel over WebRTC encrypted with DTLS and SRTP between both devices; relays forward encrypted packets only.
- Same-account and paired LAN devices connect without repeated prompts by default, and valid assistance codes or fixed passwords grant access directly. Enable **Settings → Security → Ask before allowing remote access** on any host that requires per-connection local approval.

Please report suspected vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## Contributing

Issues, ideas and pull requests are welcome—please read [CONTRIBUTING.md](CONTRIBUTING.md) first. You can report issues from **Help & feedback** in the app menu or mobile **Me** tab and attach sanitized logs via **Share logs** (still review logs to remove anything private before posting).

## License

The original portions of OpenRemote are licensed under the [GNU General Public License, version 3 only](LICENSE) (GPL-3.0-only), permitting personal and commercial use, modification and redistribution. Preserve copyright and [NOTICE](NOTICE) attributions and provide Corresponding Source when distributing binaries; see the [redistribution checklist](docs/open-source-release.md).

The apps use system fonts; the web client bundles a subsetted Noto Sans SC and the terminal bundles JetBrains Mono (both OFL-1.1). Third-party components retain their own licenses; see [THIRD_PARTY.md](THIRD_PARTY.md).
