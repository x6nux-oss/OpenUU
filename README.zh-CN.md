<p align="center">
  <img src="./apps/macos/Resources/BrandMark.png" width="92" alt="OpenUU Logo" />
</p>

<h1 align="center">OpenUU</h1>

<p align="center">
  <a href="./README.md">English</a> · <b>简体中文</b> · <a href="https://openuu.1kb.ren">官网</a>
</p>

> **第三方改版。** `x6nux-oss/OpenUU` 发布自己的桌面构建并提供更新渠道。本文链接的托管网站和网页客户端由上游 OpenUU 项目提供。

<p align="center">
  <b>免费开源的远程控制工具：可以把另一台电脑上的单个软件，作为一个真正的窗口放到你的屏幕上。</b>
</p>

<p align="center">
  <a href="https://github.com/x6nux-oss/OpenUU/releases/latest"><img src="https://img.shields.io/github/v/release/x6nux-oss/OpenUU?style=flat-square&color=18181b&label=Release" alt="Latest Release" /></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-3f3f46?style=flat-square" alt="MIT License" /></a>
  <a href="https://github.com/x6nux-oss/OpenUU/stargazers"><img src="https://img.shields.io/github/stars/x6nux-oss/OpenUU?style=flat-square&color=18181b" alt="GitHub Stars" /></a>
</p>

<p align="center">
  <b><a href="https://github.com/x6nux-oss/OpenUU/releases">下载客户端</a></b> ·
  <b><a href="https://openuu.1kb.ren/web/">在浏览器中打开 →</a></b> ·
  <a href="#窗口独立远程">窗口独立远程</a> ·
  <a href="#快速上手">快速上手</a> ·
  <a href="#支持平台与下载">支持平台</a> ·
  <a href="#浏览器网页客户端">网页版</a> ·
  <a href="#核心功能">核心功能</a> ·
  <a href="#自建私有节点">自建节点</a> ·
  <a href="#从源码构建">源码构建</a>
</p>

<br />

<p align="center">
  <img src="./docs/images/single-window-zh.png" alt="OpenUU 窗口独立远程：其他电脑上的软件与本地窗口并排摆在同一块屏幕上" width="100%" />
</p>

---

## 窗口独立远程

大多数远程桌面工具，会把对方电脑的整块屏幕装进一个窗口里：多出一条菜单栏、多出一个程序坞或任务栏，文字被缩小，想用某个软件还得先点进这个框，再在里面翻找。

OpenUU 可以只传一个软件窗口。它按原尺寸出现在你的桌面上，摆在本地软件旁边，用起来和其他窗口没有区别。需要整块屏幕时，一键切到整屏桌面。

| | 传统远程桌面 | OpenUU 窗口独立远程 |
| :--- | :--- | :--- |
| **看到的内容** | 整块远端屏幕，缩放进一个框 | 只有你打开的窗口，原尺寸显示 |
| **切换软件** | 先点进远控框，再在里面找软件 | 每个软件有独立的程序坞或任务栏图标，`Cmd+Tab` 直接切过去 |
| **多台设备** | 一个远控窗口对应一块屏幕 | 多台 Mac、Windows 电脑和安卓设备的窗口放在同一块屏幕上 |
| **在浏览器里** | 所有画面都在一个标签页里 | 每个软件都能弹出成独立的系统窗口，或用画中画置顶 |

日常用起来是这样的：

- **只拉需要的那个窗口。** 从 Mac、Windows 电脑或安卓设备上拉出单个软件，摆在本地软件旁边。
- **macOS：独立的程序坞图标。** 每个远端软件都会出现在 `Cmd+Tab` 和调度中心里，有未读角标，点通知就能打开。
- **Windows：独立的任务栏按钮。** 每个远端软件使用独立的 `AppUserModelID`，不会被合并到 OpenUU 名下。
- **浏览器：弹出窗口与画中画。** 在[网页版](https://openuu.1kb.ren/web/)里，任意软件都能弹出成独立的系统窗口，尺寸与远端窗口 1:1 一致；也可以用画中画置顶。
- **调整大小和打字都像本地软件。** 打开单应用窗口时，控制端按远端应用的逻辑尺寸显示，并限制在本机屏幕的可用区域内。在控制端拖动边缘会调整远端真实窗口。被控端后续变化只更新画面，本地窗口保持原大小。打字用的是控制端输入法。远端应用提供文字插入点坐标时，桌面控制端会将候选框定位到对应位置；不提供时回退到最近点击位置。
- **剪贴板和文件跨机器互通。** 文字和图片双向同步；从公司 Mac 的访达里拖一个文件，可以直接丢进家里 Mac 上的聊天软件。
- **单个软件的声音。** 只传这个软件的 48 kHz 立体声，可选远控期间被控端自动静音。
- **多台设备并排。** 同时连接多台 Mac、Windows 电脑和安卓设备（含安卓多窗口应用），把它们的窗口摆在同一块屏幕上。

---

## 快速上手

1. **在被控设备上开启「允许控制」**（Mac、Windows 电脑或安卓设备）。macOS 首次使用时授予**屏幕录制**和**辅助功能**权限；Windows 无需额外设置。
2. **在控制端发起连接。** 使用原生 OpenUU 客户端（Mac、Windows、iOS、Android），或在浏览器打开 [openuu.1kb.ren/web](https://openuu.1kb.ren/web/)。控制端不用安装任何东西；被控设备仍需安装 OpenUU。
   - **同一局域网**：选择自动发现的设备，输入访问密码。
   - **跨公网**：输入被控端显示的 9 位设备码和访问密码，或粘贴 `openuu://` 连接串。
3. **打开单个软件窗口或整屏桌面。** 已信任的设备再次连接时无需输入密码。

<details>
<summary><b>iOS 与 Android 触控手势</b></summary>

<br />

| 手势 | 功能 |
| :--- | :--- |
| **单击 / 双击** | 鼠标左键单击 / 双击 |
| **长按到震动后拖动** | 按住左键拖拽（拖窗口、选文字、拖文件，放大时也可用） |
| **长按后松开 / 双指轻点** | 鼠标右键 |
| **双指捏合** | `1.0×` – `5.0×` 缩放与平移 |
| **双指上下滑** | 滚轮滚动 |
| **三指轻点** | 显示或收起键盘与快捷键栏 |
| **三指上下滑** | 显示或隐藏悬浮快捷胶囊 |

</details>

---

## 支持平台与下载

改版构建发布在 [**GitHub Releases**](https://github.com/x6nux-oss/OpenUU/releases)，每个版本附带 `SHA256SUMS.txt`。自动发布提供 macOS ARM64 和 Windows x64 安装包。浏览器网页版无需下载。

| 平台 | 角色 | 安装包 / 入口 | 系统要求 |
| :--- | :--- | :--- | :--- |
| **macOS (Apple Silicon)** | 控制端 & 被控端 | `OpenUU-*-macOS-arm64.dmg` | macOS 14.0+；支持窗口独立远程、整屏桌面、开机自启与启动后自动开启被控 |
| **Windows (64 位)** | 控制端 & 被控端 | `OpenUU-*-Windows-x64-Setup.exe`（安装版）<br />`OpenUU-*-Windows-x64.zip`（便携版） | Windows 10 / 11 64 位；可选安装 `SYSTEM` 后台服务（锁屏解锁、UAC 控制），服务与便携模式均支持开机自启与启动后自动开启被控 |
| **Android** | 控制端 & 被控端 | `OpenUU-*-Android-arm64.apk` | Android 8.0+（`arm64-v8a`）；被控端提供基础（整屏）与多窗口（按应用）两种模式 |
| **iOS / iPadOS** | 控制端 | `OpenUU-*-iOS-unsigned.ipa` | iOS 17.0+；未签名 IPA，需自签安装 |
| **Web 浏览器** | 控制端 | [openuu.1kb.ren/web](https://openuu.1kb.ren/web/)<br />`OpenUU-*-Web-Client.zip`（自托管包） | Chrome / Edge / Safari 26+ / Firefox；画中画与 PWA 需 Chrome / Edge 116+。被控设备需安装 OpenUU。 |

> **首次打开时的系统安全提示。** OpenUU 目前没有付费的 Apple Developer 或 Microsoft EV 代码签名证书，首次打开时系统可能弹出警告。全部源码都在本仓库，你可以[自行构建](#从源码构建)；如果只是当控制端用，也可以直接用[网页版](https://openuu.1kb.ren/web/)，完全不用下载安装包。

<details>
<summary><b>Windows：SmartScreen 提示「Windows 已保护你的电脑」</b></summary>

<br />

运行 `OpenUU-*-Windows-x64-Setup.exe`，或解压 `.zip` 后打开 `OpenUU.exe`。如果出现 SmartScreen，点击 **「更多信息」** → **「仍要运行」**。无需额外安装运行库。被控模式以管理员权限运行以捕获并操作管理员窗口，并可在安装向导或**设置**中一键启用可选的**后台系统服务（`SYSTEM`）**，支持无人值守开机自启、`Win+L` 锁屏界面输入密码解锁以及 UAC 安全桌面弹窗操作。

</details>

<details>
<summary><b>macOS：「已损坏，无法打开」或「无法验证开发者」</b></summary>

<br />

打开 `.dmg`，把 **OpenUU.app** 拖入 `应用程序`，然后在终端清除隔离标记：

```bash
xattr -cr /Applications/OpenUU.app
```

也可以打开 **系统设置 → 隐私与安全性**，点击 **「仍要打开」**。首次开启被控模式时，请授予**屏幕录制**与**辅助功能**权限；如需无人值守，可在**设置**中启用**开机自动启动**与**启动后自动开启被控远程**。

</details>

<details>
<summary><b>Android：「安装未知应用」提示</b></summary>

<br />

APK 通过 GitHub Releases 分发而不是应用商店，系统询问时请允许安装未知来源应用。

</details>

<details>
<summary><b>iOS / iPadOS：自签安装未签名 IPA</b></summary>

<br />

用 **AltStore**、**SideStore**、**Sideloadly** 或 **TrollStore**（国内也可用**爱思助手**等工具）安装 `OpenUU-*-iOS-unsigned.ipa`，或通过 Xcode 直接装到设备。使用免费 Apple ID 自签时，需在 **设置 → 通用 → VPN 与设备管理** 中信任开发者证书，并每 7 天重新签名（TrollStore 安装的不会过期）。

</details>

---

## 浏览器网页客户端

<p align="center">
  <img src="./docs/images/web-client-zh.png" alt="OpenUU 浏览器网页客户端：WebRTC P2P 直连会话与弹出的独立软件窗口" width="100%" />
</p>

- **控制端什么都不用装。** 在借来的电脑、受公司管控的电脑、Linux、ChromeOS 或 Intel Mac 上打开 [openuu.1kb.ren/web](https://openuu.1kb.ren/web/) 就能远控，关掉标签页即断开。被连接的电脑仍需运行原生 OpenUU 被控端。
- **WebRTC P2P 直连。** 浏览器先通过现有的信令和中继节点完成鉴权，再把画面和键鼠切换到 WebRTC UDP 直连。局域网、IPv6 和大多数家庭宽带下不占中继流量；双对称 NAT 下继续走加密中继。
- **弹出窗口、画中画与 PWA。** 任意软件或整屏桌面都能拆成独立的系统窗口，尺寸与远端一致，拖边实时同步缩放。可用 Document Picture-in-Picture 置顶（Chrome / Edge 116+），也可以安装为 PWA，去掉地址栏。
- **硬件解码与完整输入。** WebCodecs H.264 与 HEVC（不支持时自动回退 H.264），立体声音频与被控端静音，中文输入法直接打字，剪贴板同步，拖拽传文件，以及快捷键栏（`⌘W`、`⌘C`、`⌘V`、`⌘Tab`、`⌘Space`、`Esc`）。
- **实验性 AI 超分。** 网页工作台可开启「画质增强 → AI 超分」，在支持 WebGL 2 的 GPU 上本地运行单帧 2 倍推理。低分辨率画面在 HiDPI 屏上需要放大时才启用，增强不可用或 GPU 忙时显示原帧。首阶段支持工作台内画面。

---

## 核心功能

- **60 FPS 硬件视频与远端音频。** H.264 / HEVC 硬件编解码最高 **60 FPS**，没有付费档位。48 kHz 立体声音频，无需虚拟声卡。
- **多路直连竞速。** 同一局域网内自动发现设备。跨公网时同时竞速 **局域网 QUIC → 公网 IPv6 / 端口映射 → P2P 打洞（网页端为 WebRTC P2P）→ 加密中继**。局域网地址直接从系统网卡读取，开着 Clash、Surge 等 TUN / VPN 代理也不会被遮住。
- **手机与平板操控。** 窗口独立远程模式下，右键菜单和弹出层也会在原位显示。新开的子窗口自动获得焦点，横屏时有标签栏可以切换（`×` 只关闭对应的远端窗口）。支持适应 / 铺满、直接触控或虚拟触控板、`1×–5×` 捏合缩放，以及发送照片和文件。
- **跨系统快捷键。** macOS 与 Windows 之间自动映射 `Ctrl` 与 `⌘ Command`。
- **macOS 虚拟副屏分辨率。** 1K、2K、4K 档使用各自原始像素分辨率。独立的 **4K HiDPI** 型号固定为 `3840×2160` 像素，由 macOS 原生提供 `1920×1080` 逻辑桌面。被控服务运行期间切换档位自动生效。该副屏上的单窗口保留原生像素进行编码，显示缩放和输入映射使用逻辑坐标；画质和网络限制需要降低输出分辨率时使用 Lanczos 滤波。
- **桌面端串流控制。** macOS 和 Windows 被控端可在「安全与画质」设置最高画质，以及最高 120 FPS 或无上限的帧率。码率上限可输入 1–120 Mbps，`0` 为自动。实际码率和帧率取决于采集源、编码器、画质档位和网络状况。控制端默认自动，可在会话中切换画质。
- **五种桌面视频编码。** macOS 和 Windows 的被控端与控制端均支持 H.264、H.265/HEVC、VP8、VP9 和 AV1，可在会话中切换双方共同支持的编码。VP9 和 AV1 支持 **真彩（4:4:4）**，VP8 使用 4:2:0。软件编码会占用 CPU，实际帧率可能下降。编码库缺失或编解码失败时回退至兼容格式，旧客户端沿用已协商的格式。
- **自适应串流与 HiDPI 采集。** 根据每个窗口的发送积压和接收端反馈调整码率、帧率及分辨率，并有限次补刷静止画面。普通窗口和全桌面先采集 BGRA，再缩放或转换色度。**4K HiDPI** 虚拟副屏上的单窗口以及「原画」档保留原生像素，例如 `1202×750 pt` 的 Retina 窗口可按 `2404×1500` 编码；其他单窗口可开启超采样，经 Lanczos 滤波缩至逻辑尺寸。全桌面「原画」和内网「自动」保留原生 HiDPI 像素，4K HiDPI 虚拟副屏最高输出 3840×2160，仍遵守更低的画质与网络限制。降低桌面输出分辨率时先对 RGB 滤波缩放，保留边缘和彩色文字细节。
- **画面监控。** macOS 和 Windows 控制端单行显示帧率、码率、编码、分辨率与解码耗时，可在「安全与画质」里选择上下边缘的六个位置。
- **AI 画质增强。** 在桌面远程窗口菜单或移动端会话的画质设置中开启。低分辨率画面需要放大时，控制端可对最高 1280×720 的画面做本地超分。增强不可用或耗时过长时显示原帧。
- **远程窗口工具栏。** 将鼠标移至窗口边缘可打开工具栏，使用仅查看、截图、录像、本地缩放和窗口尺寸、快捷键、鼠标设置与会话剪贴板开关。macOS 和 Windows 控制端可复制截图、发送远端快捷键，以及多选文件发送到远程窗口。
- **单窗口自定义缩放。** 优先保留控制端窗口大小，按比例调整远端窗口。远端无法达到目标尺寸时，控制端按远端实际尺寸和所选比例调整窗口，画面填满内容区。缩放设置按远端设备和应用保存。
- **窗口内弹层。** Windows 和 macOS 控制端将远端附属菜单和弹层叠加在主画面内。弹层跟随主窗口缩放，鼠标操作按显示位置映射。
- **本地输入法组词。** Windows 和 macOS 控制端在映射后的远端光标附近显示未提交的拼音等文字，无法获取光标时使用最后点击位置。确认选字后才将文字发送给被控端。
- **桌面会话控制。** 在完整桌面中可选择远端显示器及其支持的显示模式，也可查看所有显示器。macOS 被控端按显示器分别打开窗口，Windows 被控端发送一张合并桌面。工具栏按被控端能力提供编码选择、聊天、语音通话、锁屏、重启、本地输入屏蔽和隐私模式。macOS 被控端可为会话创建虚拟显示器。交换控制方向要求原控制端开启被控模式，并单独认证反向连接。Windows 系统服务模式会把请求交给已连接的 OpenUU 桌面端，由本机用户输入密码确认，并使用独立的控制端连接。
- **10 种语言和三个更新渠道。** 四个原生客户端和官网支持简体中文、繁体中文、英语、日语、韩语、德语、西班牙语、法语、葡萄牙语（巴西）和俄语，切换无需重启。网页版支持简体中文和英语。可在设置中选择 **稳定版**、**Beta** 或 **Dev** 更新渠道。
- **端到端安全。** TLS 1.3 + Ed25519 信道绑定鉴权、零知识密码证明（浏览器里走 WebRTC DTLS）、连续输错密码自动封禁、信任设备白名单，以及可选的虚拟副屏隔离。

---

## 自建私有节点

OpenUU 默认使用公共节点，开箱即可跨公网连接。如果想运行自己的信令和中继服务器，有两种方案：

1. **Cloudflare Workers + D1**：无服务器部署，Cloudflare 免费额度即可。详见 [`deploy/cloudflare-worker/README.md`](./deploy/cloudflare-worker/README.md)。
2. **云服务器 Docker Compose**：1 核 1 GB 的服务器即可运行。详见 [`deploy/README.md`](./deploy/README.md)。

桌面端 **「网络与日志」** 中内置了 AI 部署提示词，可以复制给 Claude Code、Cursor 或 Antigravity，让它带你完成配置。

---

## 常见问题

- **用网页版时，被控电脑还需要安装 OpenUU 吗？**
  需要。网页版只是控制端。被连接的 Mac、Windows 电脑或安卓设备必须运行 OpenUU 并开启被控模式（WebRTC P2P 直连升级需要 v0.8.0 及以上）。
- **安卓被控端能单独传某个应用吗？**
  可以，在被控端的多窗口模式下，每个应用都作为独立窗口传输。基础模式传输整块屏幕。
- **我用 Linux、ChromeOS 或 Intel Mac，能用什么？**
  用[网页版](https://openuu.1kb.ren/web/)作为控制端。原生 macOS 安装包目前面向 Apple Silicon（`arm64`）；Intel Mac 与 Linux 桌面端的需求在 Issues 中跟踪。
- **开了 Clash / Surge 的 TUN 模式后，局域网连接走了中继。**
  把控制端和被控端都升级到 **v0.8.0 及以上**，新版本直接读取物理网卡，不再依赖 TUN 的默认路由。macOS 上还要在 **本地网络** 权限中允许 OpenUU。
- **如何切换更新渠道？**
  在改版客户端打开 **设置 → 检查更新 → 更新通道**，选择 **稳定版（推荐）**、**测试版（Beta）** 或 **开发版（Dev）**。客户端在 `x6nux-oss/OpenUU` 的 GitHub Releases 查找适用于当前平台的版本。

---

## 从源码构建

传输与协议核心是跨平台共享的 Rust 代码（`openuu-core`），各平台在其上分别实现原生界面和硬件编解码管线。

**Fast Desktop Build** 工作流支持手动运行，也会在向 `main` 发起拉取请求时运行。自动发布复用 macOS ARM64 和 Windows x64 构建以及 Rust 编译缓存。

| 渠道 | 触发条件 | 保留策略 |
| --- | --- | --- |
| 稳定版 | 推送 `vX.Y.Z` 标签 | 保留全部稳定版 |
| Beta | 推送 `vX.Y.Z-pre.N` 标签 | 按语义版本号保留最高的 10 个 Beta，含旧 `-exp.N` 版本 |
| Dev | 提交推送到任意分支，由 CI 按 UTC 创建 `dev-YYYYMMDDHHMMSS` | 保留最近五个 Dev |

标签发布构建标签指向的提交，并按标签写入包版本。发布说明优先使用 `CHANGELOG.md` 中对应的双语条目，其余情况自动生成双语提交摘要。Beta 和 Dev 均标记为 GitHub 预发布。

为帮助 macOS 更新后保留屏幕录制和辅助功能权限，请始终使用同一个代码签名身份。在仓库的 **Settings → Secrets and variables → Actions** 中，将包含证书和私钥的 `.p12` 转成 Base64 后存入 `MACOS_SIGNING_CERTIFICATE`，将导出密码存入 `MACOS_SIGNING_PASSWORD`。可以使用 Developer ID Application 证书或自签名代码签名证书；自签名构建未经公证，权限是否能继承需要在目标 Mac 上实际验证。未配置时，GitHub 托管运行器会使用临时签名，更新后可能需要重新授权。切换签名身份时也可能需要重新授权。

<details>
<summary><b>前置依赖、构建命令与仓库结构</b></summary>

### 前置依赖
- **所有平台**：Rust 工具链（`rustup` / `cargo`）
- **macOS / iOS**：Xcode 15+（Swift 工具链与 iOS SDK）
- **Windows**：.NET 8 SDK（`x64`）；可选安装 [Inno Setup 6](https://jrsoftware.org/isinfo.php) 以生成 `Setup.exe`（未安装时自动跳过）
- **Android**：JDK 21、Android SDK 与 NDK（`ANDROID_HOME`）
- **网页客户端**：`rustup target add wasm32-unknown-unknown`、`wasm-bindgen-cli`，可选 `wasm-opt`（`binaryen`）

### 构建命令

**macOS 控制端 & 被控端**
```bash
./scripts/build-macos.sh
open ./build/OpenUU.app
```

本地构建时，先将 `OPENUU_CODESIGN_IDENTITY` 设为钥匙串中同一签名身份的名称或指纹，再运行脚本。

macOS 构建脚本会编译并静态链接固定版本的 `libvpx`（VP8/VP9）和 `libaom`（AV1），以 macOS 14 为最低目标。首次构建需要联网和 CMake。可用 `OPENUU_LIBVPX_PREFIX`、`OPENUU_LIBAOM_PREFIX` 指向已有静态安装，其中须包含对应的头文件、静态库、`LICENSE` 和 `PATENTS`。直接使用 Swift 构建时，先运行 `bash scripts/build-libaom-macos.sh`，包配置会自动查找固定版本的构建产物。缺少相应库时禁用该软件编码，仍保留硬件 H.264 / HEVC。应用运行时无需安装 FFmpeg。

**Windows 控制端 & 被控端**
```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1
.\build\OpenUU-Windows\OpenUU.exe
# 安装程序（需 Inno Setup 6）：.\build\OpenUU-Windows-x64-Setup.exe
# 便携版压缩包：               .\build\OpenUU-Windows-x64.zip
```

Windows 本地构建需要 VP8/VP9/AV1 支持时，用 vcpkg 安装 `libvpx:x64-windows-static` 和 `aom:x64-windows-static`，并在 x64 Visual Studio 开发者命令提示符中运行构建脚本。若 vcpkg 未安装在 `C:\vcpkg`，需设置 `VCPKG_INSTALLATION_ROOT`。GitHub 发布包包含编码器、解码器和许可声明。

**Android 控制端 & 被控端**
```bash
./scripts/build-android.sh
# 产物：./build/OpenUU-Android.apk（传入 --all-abis 同时编译 arm64-v8a + x86_64）
```

**iOS / iPadOS 控制端**
```bash
./scripts/build-ios.sh
# 产物：./build/OpenUUMobile-iOS.app 与 ./build/OpenUUMobile-Sim.app
# 传入 --sim-only 只构建模拟器包
```

**网页客户端（WASM 内核）**
```bash
./scripts/build-web.sh
# 将 crates/openuu-web 编译到 ./deploy/cloudflare-worker/public/web/pkg/
# 本地预览：python3 -m http.server 8080 -d deploy/cloudflare-worker/public
```

### 仓库结构
- `crates/openuu-core`：Rust 跨平台核心（多路竞速传输、TLS 1.3 + Ed25519 鉴权、纯 Rust `str0m` WebRTC P2P 被控端直连升级）
- `crates/openuu-web`：WebAssembly（`wasm32-unknown-unknown`）网页端内核（`iroh`、`rustls-rustcrypto`、RFC 9001 QUIC 加密、Protobuf 编解码）
- `crates/openuu-coord`：9 位设备码信令服务
- `crates/openuu-cli`：连通性测试与调试命令行工具
- `proto/openuu.proto`：跨平台 Protobuf v3 控制协议与视频编码能力协商
- `apps/macos`：macOS 应用（SwiftUI + AppKit + ScreenCaptureKit + VideoToolbox）
- `apps/windows`：Windows 应用（.NET 8 WPF + Win32/DWM + DXGI + Media Foundation）
- `apps/ios`：iOS / iPadOS 应用（SwiftUI + UIKit + VideoToolbox）
- `apps/android`：Android 应用（Kotlin + Jetpack Compose + MediaCodec）
- `deploy/`：Docker Compose、Cloudflare Workers、官网，以及网页端静态文件（`deploy/cloudflare-worker/public/web/`）

</details>

---

## 反馈与开源协议

如果 OpenUU 对你有用，欢迎在 GitHub 点个 Star。问题反馈、新平台需求（比如 Linux）和技术建议，请提交 [Issue](https://github.com/x6nux-oss/OpenUU/issues)。

本项目基于 [MIT License](./LICENSE) 发布。

---

## Star 趋势

<a href="https://www.star-history.com/#x6nux-oss/OpenUU&type=date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=x6nux-oss/OpenUU&type=date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=x6nux-oss/OpenUU&type=date" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=x6nux-oss/OpenUU&type=date" />
 </picture>
</a>
