<p align="center">
  <img src="packages/openremote_ui/assets/brand/mark.png" width="88" alt="OpenRemote 图标">
</p>

<h1 align="center">开源远控 · OpenRemote</h1>

<p align="center">
  随时随地控制你的电脑。支持局域网直连、无账号跨网配对与一次性远程协助，也支持自建服务器。
</p>

<p align="center">
  <a href="https://github.com/MoMent-NT/open-remote/releases/latest"><img src="https://img.shields.io/github/v/release/MoMent-NT/open-remote?label=release" alt="最新版本"></a>
  <a href="https://github.com/MoMent-NT/open-remote/actions/workflows/ci.yml"><img src="https://github.com/MoMent-NT/open-remote/actions/workflows/ci.yml/badge.svg" alt="CI 状态"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--only-blue" alt="许可证：GPL-3.0-only"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <a href="https://github.com/MoMent-NT/open-remote/releases/latest">下载</a> ·
  <a href="#跨网连接本分支新增">跨网连接</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="docs/SELF_HOSTING.zh-CN.md">自建服务器</a> ·
  <a href="docs/BUILD.zh-CN.md">从源码构建</a> ·
  <a href="#参与贡献">参与贡献</a>
</p>

![电脑上的设备页，手机上显示同一批设备](assets/screenshots/zh/hero.webp)

OpenRemote 是一款开源远程桌面软件，当前版本提供 Windows 和 Android 客户端。支持局域网免账号直连、内置无账号跨网配对与一次性远程协助（基于无服务器信令与 P2P 直连，无 TURN 中继）；如需中继或账号管理，也可自建服务器。

> [!NOTE]
> 本仓库基于上游 [pepedd864/open-remote](https://github.com/pepedd864/open-remote)（`Copyright (c) 2026 pepedd864`，GPL-3.0-only，见 [NOTICE](NOTICE)）修改并维护，已同步上游 **`v0.5.1`** 新增功能与修复，修改日期 `2027-01-02`，当前版本 **`MF0.1.4-B`**。
> 主要新增：无账号跨网连接（8 位长期绑定码、设备绑定卡片、双向取消配对同步）、远程协助（9 位一次性临时共享码与权限管理，默认勾选剪贴板和音频）、桌面与移动端跨网界面重组，以及将更新检测与项目链接切换至本仓库。
> OpenRemote 仍在积极开发，尚未发布 1.0。更新时请尽量让两端保持同一版本。界面支持简体中文和英文。

> [!WARNING]
> **安全提示：远程控制权限等于把电脑交给对方，请先读完再使用。**
>
> - **只从可信渠道下载。** 本分支安装包仅在 [MoMent-NT/open-remote Releases](https://github.com/MoMent-NT/open-remote/releases/latest) 发布，请核对随附的 `SHA256SUMS.txt`，不要安装群文件、网盘或他人转发的副本。
> - **自建服务必须使用 HTTPS。** HTTP 会明文传输密码和登录凭证，仅用于本机调试，不要绕过客户端限制。
> - **不要使用陌生人提供的服务器。** 服务器管理员可见账号、设备和连接记录，恶意服务器还可能冒充你的设备。
> - **警惕远程诈骗。** 任何自称客服、警察或银行人员要求你安装软件、提供验证码或确认配对的，都可能是诈骗。
> - **只配对自己信任的设备。** 配对后默认可直接控制桌面、读写文件和使用终端；设备丢失或转让后请立即取消配对并移出账号。
> - **保管好自建服务器。** 使用强密码并开启两步验证，不公开 `.env` 和密钥，及时更新服务端和客户端。
> - **只控制你有权使用的设备。** 未经同意控制或监视他人设备可能违法。

## 核心特性

**画质、色彩与高刷**

- 原生屏幕采集与硬件编解码，按两端能力协商 H.264、H.265、AV1，支持真彩 4:4:4、HDR10、实验性 5K–8K（H.265 SDR）及全链路「编解码与显示能力」自检。
- 移动端默认启用原生渲染，支持高刷新率屏幕；手机和桌面端可独立设置串流帧率上限（自动及 15–240 FPS 多档可选）。
- 弱网自适应码率与抗丢包，高丢包直连可协商多包纠错（RS FEC）并对绝对坐标鼠标点击增加补发与去重，短暂断线时保留最后一帧，恢复后继续。
- 支持多显示器、单应用独立窗口、无屏虚拟屏（Windows 支持指定核显或独显）与 1:1 原始大小显示。
- 支持系统声音（macOS 音画分离独立恢复）、剪贴板同步和远程麦克风。
- Android 视频解码支持硬解失败时自动回退并可手动切换软解；在受限设备上可通过系统网络服务获取可用网卡地址，减少连接失败。

**全场景操控与外设**

- 手机与平板支持屏幕触控（含 Windows 被控端原生十指触控）、触控板指针、虚拟鼠键与外接键盘鼠标。
- PC 与移动端均支持「被控端鼠标」360° 相对位移与指针锁定，适配 3D 视角与游戏操作。
- 自定义虚拟键位布局（内置 WASD 游戏方案）；手机连接游戏手柄即可控制 Windows 电脑并内置手柄测试页。

**不只是远程桌面**

- 点对点文件传输，以及断开后会话继续运行的远程终端（桌面端配套新服务端支持按需连接，减少空闲常驻连接）。
- 端口映射与无线副屏，将另一台设备扩展为无线显示器。
- 远程协助（设备 ID + 临时验证码或固定密码）与桌面端 `open-remote ctl` 命令行控制。
- Windows 支持登录系统后在后台启动，并改善设置保存可靠性（配置文件损坏时尝试从备份恢复）。

**安全与完全掌控**

- WebRTC（DTLS / SRTP）端到端加密传输，优先 P2P 直连，无法直连时自动切换自建 TURN 中继。
- 按电脑独立配置「被控前需要本机确认」（覆盖桌面、文件、终端、开关机、端口映射与同账号接管审批），支持防窥屏与结束后自动锁屏。
- Windows 安装系统助手后可远程操作锁屏、登录界面与 UAC 弹窗；macOS 13 及以上支持「局域网无人值守」免反复弹钥匙串。
- 账号、信令、中继与 `/admin` 网页管理后台全部可自建，支持中继黑白名单、关闭注册与邮箱邀请建号。

实际可用功能取决于两端平台与硬件，见[平台支持](#平台支持)。

### 跨网连接（本分支新增）

- **无账号跨网连接**：通过 8 位长期绑定码（5 分钟有效、一次性兑换）跨网配对设备，支持设备绑定卡片与双向取消配对同步，局域网优先。
- **远程协助**：通过 9 位一次性临时共享码（10 分钟有效、用完即弃、不写入配对列表）发起临时协助；桌面端在共享码右侧提供权限管理齿轮，默认勾选剪贴板和音频。
- 内置无服务器信令服务 `https://openremote.m2nt.xyz`（Cloudflare Worker，仅处理短码与信令，P2P 直连优先，不包含 TURN 中继）。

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
| Windows | Windows 10 / 11（64 位） | `x64`（`x86_64`） | ✅ | ✅ | 免安装 `.zip` |
| Android | Android 7.0（API 24）及以上 | `arm64-v8a` | ✅ | — | `.apk`（正式构建，V2/V3 签名） |

- **系统版本与功能边界**：HDR10 需两端硬件与系统支持（Windows 10+ / Android 14+）。
- **外设与触控范围**：游戏手柄与原生十指触控目前仅支持控制 Windows 被控端（主控端为移动端，十指触控亦支持 Windows 触屏）。
- **其他平台与架构**：当前版本暂仅发布 Windows `x64` 和 Android `arm64-v8a` 安装包；如需其他平台或架构可参考[分平台构建指南](docs/BUILD.zh-CN.md)自行编译。

## 快速开始

### 安装

当前发布版本 **`MF0.1.4-B`**，请从 [GitHub Releases](https://github.com/MoMent-NT/open-remote/releases/latest) 下载对应安装包：

- **Windows x64 免安装版**：`open-remote-windows-x64.zip`（解压后运行 `OpenRemote.exe`）
- **Android arm64-v8a**：`open-remote-android.apk`（正式构建，V2/V3 签名）
- **校验文件**：`SHA256SUMS.txt`

对应源码可在 GitHub Releases 页面的 [`MF0.1.4-B`](https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.4-B) 标签下直接获取。应用内检查更新会优先读取 `.github/update-feed.json`，并在直连 GitHub 受阻时自动并发回退至 `openremote.m2nt.xyz/update-feed.json`（60 秒缓存）、jsDelivr 镜像（`fastly` / `gcore` / `testingcf` / `cdn`）及 `releases.atom`，优先选取版本号最新的一份。自 `MF0.1.3-B` 起，Windows 和 Android 客户端支持在软件内直接下载、校验 SHA-256 并安装更新；下载失败时提供「前往发布页」一键兜底。

Windows 端系统助手可用于操作锁屏和 UAC 弹窗；若使用自建或自行打包的安装程序，可按需选择是否安装。

### 连接方式

- **无账号跨网连接（8 位长期绑定码）**：桌面端打开「跨网连接 → 无账号跨网连接」（移动端打开底部「跨网」标签页），生成 8 位绑定码（5 分钟有效、一次性兑换）；对方在「设备绑定」卡片输入并核对数字确认后即可完成长期绑定，局域网优先，任一方取消配对会双向同步。
- **远程协助（9 位临时共享码）**：桌面端打开「跨网连接 → 远程协助」（移动端切换至「远程协助」），本机默认隐藏 9 位临时共享码（10 分钟有效、用完即弃、不写入配对列表），共享码右侧的权限齿轮可管理权限（默认勾选剪贴板和音频）；协助方在下方卡片输入并核对即可开始单次协助。
- **局域网配对（免账号、免服务器）**：在两台设备上打开 OpenRemote 并允许本地网络，进入「局域网配对」选择附近电脑（未发现时可手动输入地址），核对六位数字并在两端确认。被控电脑按系统提示授予屏幕录制与输入权限即可，可随时在设备信息底部取消配对。
- **组网直连（免账号）**：两台设备加入同一组网后，在被控端打开「局域网配对 → 本机配对码与地址」切换至组网地址，主控端输入地址或扫码核对数字即可配对。公网地址配对默认关闭，可在「设置 → 安全」按需开启。
- **自建服务器（可选）**：内置无账号跨网默认仅走 WebRTC P2P 直连（不含 TURN 中继）；若处于严格 NAT 下需要中继流量或完整账号管理，请参考[自建服务器指南](docs/SELF_HOSTING.zh-CN.md)。

## 文档与工具

- **[自建服务器指南](docs/SELF_HOSTING.zh-CN.md)**：Docker Compose 一键部署、端口放行、直连模式与 `/admin` 在线中继策略、关闭公开注册与邮箱邀请建号、网页客户端挂载与升级说明。
- **[分平台构建指南](docs/BUILD.zh-CN.md)**：Go / Flutter 开发环境、Windows 与 Linux FFmpeg 硬件编码 SDK、Android / iOS 核心库编译及本地测试。
- **命令行控制（`open-remote ctl`）**：在桌面端「设置 → 通用 → 命令行工具」启用后（Linux 安装包路径为 `/opt/openremote/open-remote`），可在应用运行时通过 `open-remote ctl devices`、`connect`、`screenshot` 等命令操作会话（`open-remote ctl -h` 查看全部命令）。

## 工作原理

```mermaid
flowchart LR
  V[主控设备] <-->|短码 / 盲信令| W["无服务器信令 (Cloudflare Worker)"]
  W <-->|短码 / 盲信令| H[被控电脑]
  V <==>|WebRTC P2P 直连| H
  V <-.->|可选：自建服务器时| R[自建信令与 TURN 中继]
  R <-.-> H
```

- **局域网直连**：已配对设备在同一局域网直接交换信令与媒体，不经过外部服务器。
- **无账号跨网与远程协助**：通过内置 Cloudflare Worker（`https://openremote.m2nt.xyz`，基于 Durable Objects `SignalRoom` 与 `CodeStore`）完成一次性短码兑换与端到端信令交换，并借助 STUN 进行 P2P 打洞直连；**不提供 TURN 流量中继**，所有画面与控制数据直接在设备间传输（对称 NAT 等严格网络下可能无法直连）。
- **双向取消配对**：本机移除配对与对端收到撤销通知是两个独立步骤。任一方解除配对后，在线时立即同步撤销；对端离线时，同步依赖本机仍保留待通知记录（最多保留 **16** 条，启动时会清理超过 **14 天** 的记录）。若对端在记录被清理或过期后才重新上线，其设备列表中可能仍显示旧设备，届时在「设备详情」中手动取消配对即可。
- **技术栈**：客户端基于 Flutter，Windows / Android 原生层使用 C++ 与 Kotlin（上游保留 Swift、macOS 与 Linux 代码）；传输层与服务端基于 Go 和 [Pion WebRTC](https://github.com/pion/webrtc)；无账号跨网信令基于 TypeScript / Cloudflare Workers。

| 路径 | 内容 |
| --- | --- |
| [`apps/openremote`](apps/openremote) | 全平台客户端应用 |
| [`packages/openremote_native`](packages/openremote_native) | 原生采集、编解码、渲染与输入 |
| [`packages/openremote_ui`](packages/openremote_ui) | 设计系统与共用组件 |
| [`packages/openremote_client`](packages/openremote_client) | 服务端 API 的 Dart 客户端 |
| [`cmd`](cmd)、[`internal`](internal) | Go 服务端、中继、传输与命令行 |
| [`internal/blindsignal`](internal/blindsignal) | 无账号跨网盲信令与短码协议 |
| [`deploy/serverless-signal`](deploy/serverless-signal) | Cloudflare Worker 无服务器信令与短码服务 |
| [`deploy`](deploy) | Docker Compose 与 Linux 服务模板 |

## 安全

- 画面和数据通过 WebRTC 传输，两端之间采用 DTLS 与 SRTP 加密；无服务器信令（Cloudflare Worker）仅处理短码与信令，不转发媒体流，自建中继也仅转发密文数据包。
- 8 位绑定码（5 分钟有效）与 9 位临时共享码（10 分钟有效）均为一次性兑换；**短码本身不是访问密码**，双方仍需核对设备上的核对码。
- 临时共享码用完即弃、不写入配对列表，并受权限齿轮所选权限限制（Go 核心进行二次校验）。
- 同账号连接与已配对设备默认免重复确认，有效协助码或固定密码默认直接放行；如需每次连接都经本机审批，请在被控电脑的「设置 → 安全」开启「被控前需要本机确认」。

如果怀疑存在安全漏洞，请按 [SECURITY.md](SECURITY.md) 的说明私下报告。

## 参与贡献

欢迎提交 Issue、建议和 PR，开始前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。可通过应用菜单或手机「我的」页的「帮助与反馈」反馈问题，并附带「分享日志」导出的脱敏日志（提交前仍请检查移除私人内容）。

## 许可证

OpenRemote 原创部分采用 [GNU 通用公共许可证第 3 版](LICENSE)（GPL-3.0-only），允许个人和商业使用、修改及分发。本仓库为基于上游 [pepedd864/open-remote](https://github.com/pepedd864/open-remote) 的修改版（修改日期 `2026-12-30`），分发时保留上游版权与 [NOTICE](NOTICE) 署名；分发二进制时可在 [GitHub Releases](https://github.com/MoMent-NT/open-remote/releases) 对应标签获取完整对应源码（`MF0.1.4-B`），详见[再分发检查清单](docs/open-source-release.md)。

应用使用系统字体，网页端包含精简版 Noto Sans SC，终端包含 JetBrains Mono（均采用 OFL-1.1 许可）。第三方组件沿用各自许可证，见 [THIRD_PARTY.md](THIRD_PARTY.md)。
