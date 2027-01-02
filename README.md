<p align="center">
  <img src="packages/openremote_ui/assets/brand/mark.png" width="88" alt="OpenRemote logo">
</p>

<h1 align="center">OpenRemote</h1>

<p align="center">
  Control your computers from anywhere. Direct LAN pairing, account-free cross-network pairing, one-time remote assistance, or host your own server.
</p>

<p align="center">
  <a href="https://github.com/MoMent-NT/open-remote/releases/latest"><img src="https://img.shields.io/github/v/release/MoMent-NT/open-remote?label=release" alt="Latest release"></a>
  <a href="https://github.com/MoMent-NT/open-remote/actions/workflows/ci.yml"><img src="https://github.com/MoMent-NT/open-remote/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--only-blue" alt="License: GPL-3.0-only"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/MoMent-NT/open-remote/releases/latest">Download</a> ·
  <a href="#cross-network-connection-fork-additions">Cross-network</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="docs/SELF_HOSTING.md">Self-hosting</a> ·
  <a href="docs/BUILD.md">Building</a> ·
  <a href="#contributing">Contributing</a>
</p>

![The device page on a computer, with the same devices listed on a phone](assets/screenshots/en/hero.webp)

OpenRemote is an open-source remote desktop, currently providing Windows and Android builds. It supports account-free LAN pairing as well as built-in cross-network pairing and one-time remote assistance (direct P2P via serverless signaling, no TURN relay); host your own server if you need a relay or account management.

> [!NOTE]
> This repository is a modified fork of [pepedd864/open-remote](https://github.com/pepedd864/open-remote) (`Copyright (c) 2026 pepedd864`, GPL-3.0-only; see [NOTICE](NOTICE)), synced with upstream **`v0.5.1`** features and fixes. Last modified: `2027-01-02`. Current version: **`MF0.1.4-B`**.
> Key additions include account-free cross-network pairing (8-digit long-term bind codes, binding card, and mutual unpair sync), remote assistance (9-digit one-time temporary share codes with permission controls defaulting to clipboard and audio), reorganized desktop and mobile cross-network UI, and update/issue links pointing to this repository.
> OpenRemote is under active development and has not reached 1.0. Keep both devices on the same version where possible. The interface is available in English and Simplified Chinese.

> [!WARNING]
> **Security notice: remote access gives the other side control of your computer. Read this before you start.**
>
> - **Download only from trusted channels.** Builds from this fork are published only at [MoMent-NT/open-remote Releases](https://github.com/MoMent-NT/open-remote/releases/latest). Verify downloads against the attached `SHA256SUMS.txt` and do not install copies forwarded in chat groups or file-sharing sites.
> - **Always use HTTPS when self-hosting.** HTTP sends passwords and sign-in tokens in plain text; use it only for local debugging and never bypass the client's check.
> - **Do not use a stranger's server.** The administrator can see accounts, devices and connection logs, and a malicious server could impersonate your devices.
> - **Watch out for scams.** Anyone claiming to be support, police or a bank who asks you to install software, share a code or approve a pairing may be a scammer.
> - **Pair only with devices you trust.** Paired devices can access the desktop, files and terminal by default. If a device is lost or given away, unpair it and remove it from your account immediately.
> - **Protect your server.** Use strong passwords and two-factor authentication, keep `.env` and secrets private, and keep both server and clients updated.
> - **Control only authorized devices.** Accessing or monitoring someone else's device without consent may be illegal.

<details>
<summary><strong>安全提示（简体中文）</strong>：远程控制权限等于把电脑交给对方，使用前请先展开阅读</summary>
<ul>
<li><strong>只从可信渠道下载。</strong>本分支安装包只在 <a href="https://github.com/MoMent-NT/open-remote/releases/latest">MoMent-NT/open-remote Releases</a> 发布，请核对随附的 <code>SHA256SUMS.txt</code>，不要安装群文件、网盘或他人转发的副本。</li>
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
- Native mobile rendering with high-refresh-rate display support and independent stream frame-rate caps (Auto or 15–240 FPS) on desktop and mobile.
- Adaptive bitrate and packet-loss recovery on weak networks, with negotiated multi-packet RS FEC and click repair/deduplication under heavy packet loss, keeping the last frame on screen while reconnecting.
- Multiple monitors, separate windows for individual remote apps, virtual displays for headless hosts (with GPU selection on multi-GPU Windows) and 1:1 actual-size viewing.
- System audio (with decoupled auto-recovery on macOS), clipboard sync and remote microphone.
- Android video decoding supports automatic fallback from hardware to software decoding (plus manual toggle), and queries Android network services for interface addresses on restricted devices.

**Input and peripherals**

- Direct touch (including native 10-finger multi-touch on Windows hosts), trackpad pointer mode, on-screen mouse/keyboard and external keyboards and mice on phones and tablets.
- 360° relative host-cursor movement with pointer lock across desktop and mobile for 3D apps and games.
- Custom virtual key layouts with a built-in WASD gaming preset; connect a game controller to your phone to control a Windows PC, complete with an interactive controller tester.

**Beyond the desktop**

- Peer-to-peer file transfer and persistent remote terminal sessions that keep running after you disconnect (connecting on demand with compatible servers to reduce idle connections).
- Port mapping and wireless second display mode to turn another device into an extra screen.
- Remote assistance (device ID with temporary code or fixed password) and desktop automation via `open-remote ctl`.
- Windows supports background launch at login and backup recovery for corrupted preference files.

**Security and control**

- End-to-end encrypted WebRTC (DTLS / SRTP), connecting peer-to-peer whenever possible and falling back automatically to your TURN relay.
- Per-host **Ask before allowing remote access** toggle (covering desktop, file transfer, terminal, power actions, port mapping and same-account takeover approval), plus privacy screen and lock-on-end.
- Windows system helper supports lock screen, sign-in screen and UAC prompts; macOS 13+ offers optional **Unattended LAN access** without repeated keychain prompts.
- Fully self-hostable accounts, signaling, relay and `/admin` web console with relay allow/blocklists, invite-only registration and user management.

Available features depend on both platforms and hardware. See [Platform support](#platform-support).

### Cross-network connection (fork additions)

- **Account-free cross-network pairing**: pair devices across networks using 8-digit long-term bind codes (5-minute TTL, single-use redemption), with a dedicated binding card, mutual unpair synchronization and LAN-first routing.
- **Remote assistance**: share access with 9-digit one-time temporary share codes (10-minute TTL, discarded after use and never saved to the paired device list); desktop builds include a permissions gear icon next to the code, defaulting to clipboard and audio enabled.
- Uses the built-in serverless signaling endpoint `https://openremote.m2nt.xyz` (Cloudflare Worker, short codes and signaling only, direct P2P preferred, no TURN relay).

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
| Windows | Windows 10 / 11 (64-bit) | `x64` (`x86_64`) | ✅ | ✅ | Portable `.zip` |
| Android | Android 7.0 (API 24) or later | `arm64-v8a` | ✅ | — | `.apk` (release build, V2/V3 signed) |

- **OS feature thresholds**: HDR10 requires hardware and OS support on both sides (Windows 10+ / Android 14+).
- **Controller and multi-touch scope**: game controllers and native 10-finger multi-touch currently target Windows hosts (from mobile controllers, plus Windows touchscreens for multi-touch).
- **Other platforms and architectures**: only Windows `x64` and Android `arm64-v8a` packages are published in the current release; see the [Platform Build Guide](docs/BUILD.md) to build for other platforms or architectures.

## Getting started

### Install

Current release: **`MF0.1.4-B`**. Download packages from [GitHub Releases](https://github.com/MoMent-NT/open-remote/releases/latest):

- **Windows x64 portable**: `open-remote-windows-x64.zip` (extract and run `OpenRemote.exe`)
- **Android arm64-v8a**: `open-remote-android.apk` (release build, V2/V3 signed)
- **Checksums**: `SHA256SUMS.txt`

Complete Corresponding Source for the release is available under the [`MF0.1.4-B`](https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.4-B) tag on GitHub Releases. In-app update checks read `.github/update-feed.json`, automatically falling back concurrently to `openremote.m2nt.xyz/update-feed.json` (60s cache), jsDelivr mirrors (`fastly` / `gcore` / `testingcf` / `cdn`), and `releases.atom` when direct GitHub access is blocked, always picking the newest reachable feed version. Starting from `MF0.1.3-B`, Windows and Android builds support in-app download, SHA-256 verification, and installation with a fallback button to open GitHub Releases if downloading fails.

On Windows, the system helper supports lock screen and UAC control when installed via an installer package.

### Connect

- **Account-free cross-network pairing (8-digit long-term bind code)**: open **Cross-network → Account-free cross-network** on desktop (or the **Cross-net** tab on mobile) to generate a single-use 8-digit bind code (5-minute TTL). Enter it in the **Bind device** card on the other device, verify the matching code on both sides and confirm to establish a persistent pairing with LAN-first routing and mutual unpair sync.
- **Remote assistance (9-digit temporary share code)**: open **Cross-network → Remote assistance** on desktop (or switch to **Remote assistance** on mobile). The 9-digit temporary code is hidden by default (10-minute TTL, single-use, never saved to paired devices), with a permissions gear icon next to it (clipboard and audio enabled by default). The helper enters it in the card below and verifies the match to start a one-time session.
- **LAN pairing (no account or server)**: open OpenRemote on both devices, allow local network access, choose **LAN pairing**, select the nearby computer (or enter its address manually if not discovered), match the six-digit code on both sides and grant screen recording and input permissions on the host. Revoke anytime at the bottom of Device Info.
- **Overlay network (no account)**: once both devices share an overlay network, open **LAN pairing → Pairing code and address** on the host, switch to the overlay address and enter it (or scan the QR code) on the controller. Pairing over public IPs is off by default under **Settings → Security**.
- **Self-hosted server (optional)**: built-in account-free cross-network connections use direct WebRTC P2P only (no TURN relay). If you need relay support behind strict NATs or full account management, see the [Self-Hosting Guide](docs/SELF_HOSTING.md).

## Documentation and tools

- **[Self-Hosting Guide](docs/SELF_HOSTING.md)**: Docker Compose deployment, firewall ports, direct-only mode and `/admin` runtime relay policies, invite-only registration, optional web client and upgrade notes.
- **[Platform Build Guide](docs/BUILD.md)**: Go / Flutter setup, Windows and Linux FFmpeg hardware-encoder SDKs, Android / iOS core builds and local test suites.
- **Command-line control (`open-remote ctl`)**: enable under **Settings → General → Command-line tool** on desktop (`/opt/openremote/open-remote` on Linux), then run `open-remote ctl devices`, `connect`, `screenshot` and more while the app is running (`open-remote ctl -h` for all commands).

## How it works

```mermaid
flowchart LR
  V[Controlling device] <-->|Short code / blind signaling| W["Serverless signaling (Cloudflare Worker)"]
  W <-->|Short code / blind signaling| H[Controlled computer]
  V <==>|Direct WebRTC P2P| H
  V <-.->|Optional: self-hosted| R[Self-hosted signaling & TURN relay]
  R <-.-> H
```

- **LAN direct**: paired devices on the same local network exchange signaling and media directly without any external server.
- **Account-free cross-network & remote assistance**: the built-in Cloudflare Worker (`https://openremote.m2nt.xyz`, backed by Durable Objects `SignalRoom` and `CodeStore`) handles single-use short-code redemption and end-to-end signaling, while STUN establishes direct WebRTC P2P connections. **No TURN relay is provided**—all video and control traffic flows directly between devices (strict symmetric NATs may fail to connect directly).
- **Mutual unpair sync**: removing a pairing locally and notifying the remote peer are separate steps. Unpairing on either side immediately revokes the peer when online. When the peer is offline, automatic sync requires the pending revocation record to still be retained locally (up to **16** pending records are kept; records older than **14 days** are pruned on startup). If an offline peer reconnects after its record was evicted or expired, it may still show the old device—remove it manually under Device Info.
- **Tech stack**: clients are built with Flutter, using native C++ and Kotlin on Windows and Android (upstream retains Swift, macOS and Linux code); transport and self-hosted server are written in Go on top of [Pion WebRTC](https://github.com/pion/webrtc); serverless cross-network signaling runs on TypeScript / Cloudflare Workers.

| Path | Contents |
| --- | --- |
| [`apps/openremote`](apps/openremote) | Client app for all platforms |
| [`packages/openremote_native`](packages/openremote_native) | Native capture, codecs, rendering and input |
| [`packages/openremote_ui`](packages/openremote_ui) | Design system and shared components |
| [`packages/openremote_client`](packages/openremote_client) | Dart client for the server API |
| [`cmd`](cmd), [`internal`](internal) | Go server, relay, transport and CLI |
| [`internal/blindsignal`](internal/blindsignal) | Account-free blind signaling and short-code protocol |
| [`deploy/serverless-signal`](deploy/serverless-signal) | Cloudflare Worker serverless signaling and short-code service |
| [`deploy`](deploy) | Docker Compose and Linux service templates |

## Security

- Media and data travel over WebRTC encrypted with DTLS and SRTP between both devices; the Cloudflare Worker handles short codes and signaling only (never media), and self-hosted relays forward encrypted packets only.
- 8-digit bind codes (5-minute TTL) and 9-digit temporary share codes (10-minute TTL) are single-use; **the short code itself is not a password**—both sides must still verify the confirmation code shown on each device.
- Temporary share codes are discarded after use, never stored in the paired device list, and strictly restricted to the permissions selected in the gear popover (enforced again by the Go core).
- Same-account and paired LAN devices connect without repeated prompts by default, and valid assistance codes or fixed passwords grant access directly. Enable **Settings → Security → Ask before allowing remote access** on any host that requires per-connection local approval.

Please report suspected vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## Contributing

Issues, ideas and pull requests are welcome—please read [CONTRIBUTING.md](CONTRIBUTING.md) first. You can report issues from **Help & feedback** in the app menu or mobile **Me** tab and attach sanitized logs via **Share logs** (still review logs to remove anything private before posting).

## License

The original portions of OpenRemote are licensed under the [GNU General Public License, version 3 only](LICENSE) (GPL-3.0-only), permitting personal and commercial use, modification and redistribution. This repository is a modified fork of [pepedd864/open-remote](https://github.com/pepedd864/open-remote) (modified `2026-12-30`). Preserve upstream copyright and [NOTICE](NOTICE) attributions; complete Corresponding Source for binary releases is published alongside each tag on [GitHub Releases](https://github.com/MoMent-NT/open-remote/releases) (starting with `MF0.1.0-B`). See the [redistribution checklist](docs/open-source-release.md).

The apps use system fonts; the web client bundles a subsetted Noto Sans SC and the terminal bundles JetBrains Mono (both OFL-1.1). Third-party components retain their own licenses; see [THIRD_PARTY.md](THIRD_PARTY.md).
