# Changelog / 更新日志

This file tracks key updates for each OpenUU release and stays in sync with GitHub Releases. Starting with `v0.7.15`, all release notes are published in both **English** and **Simplified Chinese (简体中文)**.

本文件记录 OpenUU 各版本的核心更新内容，并与 GitHub Releases 发布说明保持同步。自 `v0.7.15` 起，所有发布说明均同步提供**英文**与**简体中文**版本。

## [Unreleased]

### English

- Fix Windows single-window forwarding of committed IME text and repeated Backspace presses. While composing locally, Backspace edits the composition.
- Show uncommitted IME text, such as Pinyin, at the mapped remote caret on Windows and macOS controllers.
- Compose attached menus and floating popovers inside the parent window on Windows and macOS controllers. Pointer input follows the overlaid content.
- Add Windows host quality and bitrate caps, 120 FPS and unlimited capture options, and controller actions to copy screenshots, send remote shortcuts, and select multiple files.
- Restore the Windows controller's text input focus after toolbar actions. On macOS hosts, refocus the requested window before delivering committed text when a sibling window still holds focus.
- Recover video from queue overflow and WebRTC/QUIC changes with a fresh keyframe. The desktop monitor distinguishes a lack of incoming frames from a picture that is not updating.
- Fall back to a supported Windows encoding frame rate when the requested mode fails, and preserve bitrate changes made while capture is active.
- Allow Windows service sessions to hand a switch-direction request to the OpenUU desktop app for local confirmation and a separately authenticated connection. Close the reverse connection if the service rejects the handoff.
- Fix WebAssembly builds after the streaming quality protocol added codec capability fields.
- Fix macOS release builds with Swift 6.1 by declaring explicitly typed codec settings in the SwiftPM manifest.
- Add experimental GPU AI upscaling to the browser workbench for eligible low-resolution frames on HiDPI displays. It is opt-in and falls back to the original frame when the GPU is busy or unavailable.
- Add opt-in local 2× AI upscaling to macOS, Windows, iOS and Android remote sessions. It works on eligible low-resolution video and falls back to original frames when the processing budget is exceeded.
- Retain native backing pixels for single windows on the 4K HiDPI virtual display and at Original quality, while keeping window zoom and input mapping in logical coordinates. Lower quality and network limits still apply.
- Add VP8 and AV1 and complete Windows VP9 streaming, with per-codec capability negotiation, live switching and compatible fallback. VP9 and AV1 support 4:4:4. Package pinned software codec libraries and their license notices.
- Capture native BGRA pixels before filtered resizing and chroma conversion. Preserve native 4K HiDPI pixels for Original desktop quality, while retaining single-window supersampling. This avoids early 4:2:0 conversion and forced logical-size desktop output that lose colored text and edge detail.
- Keep the controller's input method and position its candidate window using remote text-caret coordinates, falling back to the last click for unsupported apps. Restore mouse hover and remember zoom per remote device and app.
- Add live quality switching and receiver feedback on Windows controllers. On macOS and Windows, show video stats and measured scale in a compact, single-line overlay with six selectable positions.
- Add display and video settings to the macOS and Windows remote window toolbars, including full screen, fit to window, quality, and video stats.
- Enlarge desktop remote toolbar controls and fix missing Windows toolbar icons and dropdown text.
- Add desktop toolbar controls for view-only mode, session clipboard sync, explicit text and file sending, screenshots, recording, display scaling, local window sizing, shortcuts, toolbar placement, and mouse preferences.
- For custom zoom in single-window mode, resize the remote window first and fall back to resizing the controller if the remote window cannot reach the requested size.
- Preserve custom zoom after dragging a single-window preview to the host's size limit, and apply that zoom when matching the remote window size on Windows.
- Add remote display and resolution selection, codec preferences, and session actions for chat, voice calls, screen locking, restart, local input blocking, privacy, and switching control direction. The toolbar shows actions supported by the connected host. macOS hosts can also create a session virtual display.
- Allow synced images in Windows clipboard history. Skip duplicate clipboard writes and prevent synced images from echoing back to the sender.
- Add macOS streaming quality controls, a numeric bitrate limit field supporting up to 120 Mbps, up to 120 FPS or unlimited capture, and controller-side quality switching.
- Adapt video quality to per-window send queues and receiver feedback. Retry static-frame refresh and fall back to software VP9 when supported. macOS and Windows controllers can enable VP9 True Color (4:4:4) with a compatible Mac host.
- Apply virtual-display resolution changes to the running host and verify the actual macOS display mode. Separate native 1K/2K/4K modes from a fixed 4K HiDPI model with a 1920×1080 logical desktop. Use Lanczos filtering before encoding shared windows at logical size.
- Apply single-window HiDPI supersampling while sharing. Capture native 2× Retina pixels and downsample to 1× logical size before encoding, subject to the selected quality and network limits.
- Automate macOS ARM64 and Windows x64 releases from Stable and Beta tags and from branch pushes for Dev. Use `vX.Y.Z-pre.N` for new Beta tags and keep the 10 highest Beta versions by SemVer, including legacy `-exp.N` releases, and the latest five Dev releases.
- Check `x6nux-oss/OpenUU` GitHub Releases for Stable, Beta, and Dev updates.
- Point repository, issue, and self-hosting links to `x6nux-oss/OpenUU` and inherit the repository URL in Cargo package metadata.
- Size desktop single-app windows to the remote window once on open, within the local screen's limits. Send subsequent resize requests only during deliberate resizing on the controller.

### 简体中文

- 修复 Windows 单窗口中文候选上屏和长按退格转发。输入法组词期间，退格用于编辑本地组词内容。
- Windows 和 macOS 控制端在远端光标的映射位置显示尚未提交的拼音等组词文字。
- Windows 和 macOS 控制端将附属于主窗口的菜单和浮动弹层叠加在主画面内，并按叠加位置转发鼠标操作。
- Windows 被控端新增最高画质、码率上限、120 FPS 与无上限选项。控制端新增复制截图、发送远端快捷键、多选文件发送。
- Windows 控制端执行工具栏操作后恢复文字输入焦点。macOS 被控端发现同一应用的其他窗口占用焦点时，先恢复目标窗口的焦点再提交文字。
- 视频队列溢出或在 WebRTC 和 QUIC 之间切换时，使用新的关键帧恢复画面。桌面监控区分「暂无新帧」与「收帧中，等待画面」。
- Windows 编码器无法使用所选帧率时自动降档，并保留采集期间的码率更新。
- Windows 服务会话可把控制方向切换请求交给 OpenUU 桌面端，由本机用户确认并单独认证反向连接。服务拒绝换向时关闭反向连接。
- 修复推流画质协议新增编码能力字段后 WebAssembly 无法构建的问题。
- 为 SwiftPM 清单中的编解码设置单独声明类型，修复 Swift 6.1 下的 macOS 发布构建。
- 网页工作台新增实验性 GPU AI 超分，用于 HiDPI 屏上的低分辨率画面。默认关闭，GPU 忙或不可用时回退原始画面。
- macOS、Windows、iOS 和 Android 远控会话新增本地 2 倍 AI 超分，默认关闭。符合条件的低分辨率画面可增强，超出处理预算时显示原帧。
- 4K HiDPI 虚拟副屏上的单窗口以及原画档保留原生像素分辨率，窗口缩放与输入映射仍使用逻辑坐标，并继续遵守更低画质和网络限制。
- 新增 VP8、AV1，补齐 Windows VP9 推流，并接通逐编码能力协商、会话内切换和失败回退。VP9、AV1 支持 4:4:4，构建包包含固定版本的软件编码库及许可声明。
- 改为先采集原生 BGRA 像素，再进行滤波缩放和色度转换。全桌面「原画」保留原生 4K HiDPI 像素，单窗口继续支持超采样；避免提前转换 4:2:0、强制按逻辑尺寸输出桌面造成彩色文字和边缘细节丢失。
- 保留控制端输入法，使用远端文字插入点坐标定位本地候选框；不提供坐标的应用回退到最近点击位置。恢复鼠标悬停，并按远端设备和应用记住缩放设置。
- Windows 控制端新增会话内画质切换和接收端反馈。macOS 和 Windows 的画面监控浮窗改单行，显示实际缩放比例并提供六个停靠位置。
- macOS 和 Windows 远程窗口工具栏新增显示与画面设置，包括全屏、适应窗口、画质和画面监控。
- 放大桌面远程工具栏的按钮，修复 Windows 顶栏图标和下拉菜单文字显示为方块的问题。
- 桌面工具栏新增仅查看、会话剪贴板开关、手动发送文字和文件、截图、录像、显示缩放、本地窗口尺寸、快捷键、工具栏位置和鼠标偏好。
- 单窗口自定义缩放优先调整远端窗口，远端无法达到目标尺寸时再调整控制端窗口。
- 单窗口拖大到远端尺寸上限后继续保持自定义缩放；Windows 的“匹配远端尺寸”也沿用所选缩放比例。
- 增加远端显示器和分辨率选择、编码偏好，以及聊天、语音通话、锁屏、重启、本地输入屏蔽、隐私模式和交换控制方向。工具栏按已连接被控端的能力显示操作，macOS 被控端还可创建会话虚拟显示器。
- Windows 剪贴板历史可以保留同步图片。跳过重复写入，避免同步图片被回传给发送端。
- 新增 macOS 画质设置、最高 120 Mbps 的码率上限输入框，以及最高 120 FPS 或无上限的帧率设置，控制端可在会话中切换画质。
- 根据每个窗口的发送队列和接收端反馈自适应调整画质。静帧补刷失败时重试，双方支持时可回退至软件 VP9。macOS 和 Windows 控制端连接兼容的 Mac 被控端时，可开启 VP9 真彩（4:4:4）。
- 修复运行中切换虚拟屏分辨率不生效的问题，并核验 macOS 实际显示模式。普通 1K/2K/4K 与固定 4K HiDPI 型号分开，后者提供 1920×1080 逻辑桌面。共享窗口通过 Lanczos 滤波缩至逻辑尺寸后编码。
- 单窗口 HiDPI 超采样可在共享中切换。以 Retina 原生 2× 像素采集，缩至 1× 逻辑尺寸后编码，实际输出受画质档位和网络状况限制。
- 自动构建并发布 macOS ARM64 和 Windows x64。稳定版与 Beta 由标签触发，Dev 由分支提交推送触发。新 Beta 使用 `vX.Y.Z-pre.N` 标签，按语义版本号保留最高的 10 个 Beta（含旧 `-exp.N` 版本），并保留最近五个 Dev。
- 稳定版、Beta 和 Dev 更新统一查询 `x6nux-oss/OpenUU` 的 GitHub Releases。
- 仓库、问题反馈与自托管指引统一指向 `x6nux-oss/OpenUU`，Cargo 工作区成员继承仓库地址。
- 桌面单应用窗口首次打开时按被控端逻辑尺寸对齐，并限制在控制端可用区域内。后续仅在控制端主动调整窗口时发送尺寸请求。

## [v0.8.3] - 2026-12-07

### English

#### 🚀 Launch at Login & Auto-Start Host Mode on Launch (macOS & Windows)
- **macOS Launch at Login (`apps/macos/Sources/OpenUUApp/Shared/LaunchAtLoginManager.swift`, `App/OpenUUApp.swift`, `Views/SettingsAndNetworkViews.swift`)**:
  - Added native **Launch at Login** support in **Settings** powered by `SMAppService.mainApp` (with `.requiresApproval` state detection and a quick shortcut to **System Settings → Login Items**), automatically falling back to `~/Library/LaunchAgents/ren.onekb.openuu.autostart.plist` for unbundled or ad-hoc builds.
- **Cross-platform "Auto-Start Host Mode on Launch" (macOS & Windows, all 10 languages)**:
  - Placed a dedicated **Auto-Start Host Mode on Launch** toggle directly beneath **Launch at Startup / Login** on both macOS and Windows.
  - **macOS**: Automatically enables Host Mode on app launch once required Screen Recording (or Direct Window Capture) and Accessibility permissions are granted, making unattended Macs ready for remote control right after login.
  - **Windows (System Service & Standalone/Portable modes)**: Works in both modes — controls whether `OpenUUService` automatically brings up the `SYSTEM` Host worker on startup, or automatically starts Host Mode when launching `OpenUU.exe` in standalone/portable mode.
- **Unified Windows Launch-at-Startup control (`apps/windows/OpenUUApp/Service/WindowsServiceManager.cs`, `App/AppState.cs`, `Views/MainWindow.xaml`)**:
  - Added an explicit **Launch at Startup** toggle above the auto-host option: switches `OpenUUService` between `SERVICE_AUTO_START` and `SERVICE_DEMAND_START` when System Service is installed, and manages a `HIGHEST`-privilege Task Scheduler logon task (`OpenUUAutoStart`, with `HKCU\Run` fallback for non-admin runs) in standalone/portable mode so elevated apps start cleanly at logon without `HKCU\Run` silently skipping them. Standalone startup entries are automatically cleaned up when installing the System Service.

### 简体中文

#### 🚀 macOS 开机自启与全桌面端「启动后自动开启被控远程」（macOS & Windows）
- **macOS 开机自动启动（`apps/macos/Sources/OpenUUApp/Shared/LaunchAtLoginManager.swift`、`App/OpenUUApp.swift`、`Views/SettingsAndNetworkViews.swift`）**：
  - 在 macOS 设置页新增原生 **「开机自动启动」** 开关，优先调用 `SMAppService.mainApp`（原生接入系统登录项，支持检测「待系统批准」状态并提供一键直达 **系统设置 → 登录项** 按钮），并在非正式签名或开发构建环境下自动回退至 `~/Library/LaunchAgents/ren.onekb.openuu.autostart.plist`。
- **双桌面端新增「启动后自动开启被控远程」（macOS & Windows，同步覆盖全部 10 种语言）**：
  - 在 macOS 与 Windows 的开机自启开关下方统一新增 **「启动后自动开启被控远程」** 独立开关。
  - **macOS**：勾选后，应用启动时若已具备屏幕录制（或窗口直采）与辅助功能权限，将自动开启被控远程待机，实现重启登录后免手动介入即可远程连接。
  - **Windows（同时支持系统服务模式与独立/便携模式）**：无论是否安装 `SYSTEM` 后台系统服务均可勾选——服务模式下控制 `OpenUUService` 启动后是否自动开启被控就绪；独立/便携模式下则在 `OpenUU.exe` 启动时自动开启本机被控模式。
- **Windows 统一开机自启管理（`apps/windows/OpenUUApp/Service/WindowsServiceManager.cs`、`App/AppState.cs`、`Views/MainWindow.xaml`）**：
  - 在自动开启被控开关上方新增 **「开机自动启动」** 开关：已安装后台系统服务时直接切换 `OpenUUService` 的启动类型（`SERVICE_AUTO_START` ↔ `SERVICE_DEMAND_START`）；独立/便携模式下使用计划任务（`OpenUUAutoStart` + `/RL HIGHEST`，非管理员回退至 `HKCU\Run`）避免高权限应用被注册表 `Run` 静默跳过，且安装系统服务时会自动清理独立模式自启项。

---

## [v0.8.1] - 2026-12-07

### English

#### 🛡️ Windows `SYSTEM` Background Service: Lock-Screen Unlock (#12), UAC Secure Desktop & Boot Auto-Start (#9)
- **Dual-process `LocalSystem` service architecture (`apps/windows/OpenUUApp/Service/`)**:
  - Added `OpenUUService` (`OpenUU.exe --service`), a pure-Win32 Session 0 SCM supervisor with automatic crash-recovery actions that tracks the active interactive session (`WTSGetActiveConsoleSessionId` + `SERVICE_CONTROL_SESSIONCHANGE`) and spawns a headless `NT AUTHORITY\SYSTEM` Host worker (`OpenUU.exe --service-host`) inside Session 1 (`winsta0\default`).
  - Exposes an ACL-protected Named Pipe (`\\.\pipe\OpenUU.HostService.v1`) so the user-session WPF GUI seamlessly attaches to, monitors, and configures the background `SYSTEM` Host without port conflicts, displaying a dedicated **`🛡 System Service`** badge on Home and full lifecycle controls (install / start / restart / uninstall + boot auto-start toggle) in **Settings** across all 10 languages.
- **Lock-screen (`Win+L` / `LogonUI`) password entry & UAC secure desktop control (`apps/windows/native/openuu_win_media.cpp`, `Host/InputInjector.cs`)**:
  - Added automatic `WinSta0\Default` ↔ `WinSta0\Winlogon` input-desktop tracking (`OpenInputDesktop` + `SetThreadDesktop`) in both the native DXGI/GDI screen capturer and the Win32 `SendInput` worker thread, recreating DXGI Desktop Duplication cleanly across desktop switches with instant single-tick GDI fallback so `LogonUI` and UAC elevation dialogs never turn black (#12).
  - Enabled `SoftwareSASGeneration` policy and Session 0 `SendSAS(FALSE)` invocation so clicking or waking the Windows lock-screen wallpaper reliably reveals the password/PIN box for remote unlock, while blocking stray Single-App Window clicks while a secure desktop is active.
- **Zero-friction setup, identity migration & in-app update integration (`apps/windows/installer/OpenUU.iss`, `Shared/AppUpdater.cs`)**:
  - Added an optional *"Install Windows Service"* task to the Inno Setup installer (`OpenUU-*-Windows-x64-Setup.exe`), automatic one-time migration of `%APPDATA%\OpenUU\identity.json` (preserving the existing 9-digit Device Code, keys, and trusted peers) and `windows_prefs.json` into `C:\ProgramData\OpenUU`, clean UDP `39481` handover on CLI service install, and automatic `sc stop` / `sc start` service handling during in-app updates.

#### ⚡ Coordinator D1 Efficiency & Security Hardening (`deploy/cloudflare-worker`)
- **~89% lower Cloudflare D1 heartbeat writes**: Optimized heartbeat persistence with non-indexed updates and server-side write throttling while keeping real-time online presence accurate.
- **Signaling hardening**: Hardened per-IP/device rate limiting, legacy PIN proof fallback compatibility, and race-free background persistence.

### 简体中文

#### 🛡️ Windows `SYSTEM` 后台系统服务：修复锁屏黑屏与输密码解锁 (#12)、支持 UAC 安全桌面与开机自启 (#9)
- **Session 0 + Session 1 双进程 `SYSTEM` 服务架构（`apps/windows/OpenUUApp/Service/`）**：
  - 新增纯 Win32 实现的 Windows 系统服务 `OpenUUService`（`OpenUU.exe --service`，含崩溃自动重启恢复策略），在 Session 0 实时跟踪当前活动桌面会话（`WTSGetActiveConsoleSessionId` + `SERVICE_CONTROL_SESSIONCHANGE`），并以 `NT AUTHORITY\SYSTEM` 权限在活动会话（Session 1 `winsta0\default`）拉起无界面被控工作进程（`OpenUU.exe --service-host`）。
  - 通过受 ACL 保护的本地命名管道（`\\.\pipe\OpenUU.HostService.v1`）与桌面端 WPF 界面无缝联动：GUI 首页实时展示 **「🛡 系统服务」** 状态徽章，设置页（全部 10 种语言）提供一键安装并启用、启动、重启、卸载服务以及「开机自动就绪等待远控」开关。
- **锁屏壁纸唤醒、密码框输入解锁与 UAC 弹窗控制（`apps/windows/native/openuu_win_media.cpp`、`Host/InputInjector.cs`）**：
  - 在原生 DXGI/GDI 采集线程与 `SendInput` 注入线程中同步实现 `WinSta0\Default` ↔ `WinSta0\Winlogon` 活动输入桌面自动跟随（`OpenInputDesktop` + `SetThreadDesktop`），桌面切换时自动重建 DXGI 并在首帧无缝衔接 GDI 捕获，彻底解决 `Win+L` 锁屏点击壁纸后黑屏、无法显示密码框及无法输入密码的问题（#12），并原生支持远程点击 UAC 提权确认框。
  - 自动配置 `SoftwareSASGeneration` 策略并支持由 Session 0 触发 `SendSAS(FALSE)` 唤醒锁屏登录框；同时在锁屏/安全桌面激活期间自动拦截单应用窗口误触并给出明确提示。
- **平滑安装迁移与在线更新兼容（`apps/windows/installer/OpenUU.iss`、`Shared/AppUpdater.cs`）**：
  - Inno Setup 安装向导（`OpenUU-*-Windows-x64-Setup.exe`）新增「安装后台系统服务」勾选项；首次启用系统服务时自动将 `%APPDATA%\OpenUU\identity.json` 与 `windows_prefs.json` 迁移至 `C:\ProgramData\OpenUU`（原设备码、密钥、访问密码与信任设备完全不变），CLI 安装前自动通知旧 GUI 释放 `39481` 端口，且应用内自动更新会自动启停 `OpenUUService`。

#### ⚡ 寻址信令服务 D1 写入优化与安全加固（`deploy/cloudflare-worker`）
- **D1 心跳写入量降低约 89%**：通过非索引列更新与服务端写入节流大幅降低 Cloudflare D1 `rows_written` 消耗，同时保持设备在线状态实时准确。
- **鉴权与持久化加固**：加固接口限流策略、旧版客户端 PIN 校验兼容回退及无竞态后台异步持久化。

---

## [v0.8.0] - 2026-12-05

### English

#### 🌐 Official Browser Web Client (Zero Extra Servers · Direct WebRTC P2P · Independent Pop-Out Windows & PWA)
- **Zero-install Web Client (`https://openuu.1kb.ren/web/` & `OpenUU-v0.8.0-Web-Client.zip`)**:
  - **Hybrid Scheme B transport (`crates/openuu-core/src/webrtc_p2p.rs`, `crates/openuu-web`)**: Reuses existing `openuu-relay` via a pure-Rust `iroh` WASM core (with custom RFC 9001 QUIC packet/header protection on `rustls-rustcrypto`) for instant Ed25519 + PIN knocking, then races a pure-Rust `str0m` WebRTC DataChannel P2P upgrade (`openuu-ctrl` + `openuu-media`). On LAN, IPv6, and Cone NAT, media/input runs directly over P2P UDP (`0` relay bandwidth); on double Symmetric NAT, sessions fall back smoothly to `iroh-relay` with zero extra TURN/signaling servers required.
  - **Independent Pop-Out OS Windows, Document PiP & Desktop PWA**:
    - Pop any remote app or Full Desktop out into standalone OS windows (`window.open`) with 1:1 matched remote window dimensions, live drag-to-resize syncing, automatic child pop-out spawning when opening secondary windows from an already detached window, and clean docked-tab lifecycle (hiding detached tabs from the main bar, raising existing detached windows on sidebar click, and auto-docking back on close).
    - Separate `kind == 1` secondary windows (e.g. mail/chat/viewer sub-windows) open in independent tabs with 16×16 app logos, while `kind == 2` transient context menus/popovers render in place over their parent window.
    - Supports Always-on-Top Document Picture-in-Picture (Chromium 116+) with live resize sync, plus optional one-click Chrome/Edge PWA installation (`window-controls-overlay`) for clean address-bar-free windows.
  - **WebCodecs Hardware Decoding & Self-Healing Video Pipeline**:
    - Per-window `VideoDecoder` (H.264 + Retina/4K HEVC with true SPS `profile_tier_level` parsing and automatic H.264 fallback) and `AudioDecoder` + Web Audio API stereo playback with host-mute toggle.
    - Host WebRTC backpressure threshold raised to `1 MiB` with throttled automatic `RequestKeyframe` recovery on P-frame shedding, paired with popup `requestAnimationFrame` + `VideoFrame.clone()` VSync presentation, 650ms keyframe retries, 1.5s output-stall decoder resets, and click/focus stale-frame watchdogs so Full Desktop and pop-out windows stay responsive.
  - **Refined Obsidian Desktop UI**: Redesigned Connect Hub, Workbench, and Pop-Out Window with a neutral obsidian desktop-utility palette (`#09090b` / `#111113`), crisp inline SVG icons, macOS segmented controls, compact live toolbar, and tactile hardware keycap shortcuts (`⌘W` / `⌘C` / `⌘V` / `⌘Tab` / `⌘Space` / `Esc`) with native CJK IME and drag-and-drop file transfer.

#### 🔄 Stable / Beta Update Channel Selector & LAN Discovery Reliability
- **Dual-channel in-app updater (macOS / Windows / Android / iOS / Coord Worker)**:
  - Extended `GET /v1/latest-release` with `?channel=stable|beta` and upgraded SemVer comparison across Rust core and all four native clients to full SemVer 2.0.0 prerelease precedence (`0.7.x < 0.8.0-exp.N < 0.8.0`).
  - Added a persistent **Update Channel (`Stable (Recommended)` / `Beta (Experimental)`)** selector in Settings across all 10 languages, plus a dedicated orange **`BETA`** capsule badge whenever running or previewing a prerelease build.
- **TUN-resilient LAN P2P candidate gathering**:
  - Enumerates physical OS network interfaces directly via `if-addrs` and parallelizes STUN lookups so active TUN/VPN proxies (e.g. Clash/Surge) no longer hide real LAN IPv4/IPv6 addresses from P2P direct racing.

### 简体中文

#### 🌐 浏览器网页客户端正式版（零新增服务器 · WebRTC P2P 直连升级 · 独立弹出窗口与桌面 PWA）
- **免安装网页客户端正式上线（`https://openuu.1kb.ren/web/` 及静态托管包 `OpenUU-v0.8.0-Web-Client.zip`）**：
  - **零新增服务器的混合直连架构（`crates/openuu-core/src/webrtc_p2p.rs`、`crates/openuu-web`）**：网页端通过纯 Rust `iroh` WASM 内核（含基于 `rustls-rustcrypto` 的 RFC 9001 QUIC 加密）复用现有中继完成 Ed25519 + PIN 敲门鉴权，随后与宿主内置纯 Rust `str0m` 引擎并发竞速升级 WebRTC DataChannel P2P 直连（`openuu-ctrl` + `openuu-media`）。局域网、公网 IPv6 与普通宽带下音视频及键鼠全走纯 UDP 点对点直连（0 中转带宽）；双对称 NAT 自动平滑回退既有加密中继，无需额外搭设信令或 TURN 服务器。
  - **多窗口独立弹出、置顶小窗（PiP）与可选桌面 PWA**：
    - 支持将任意远端软件或整屏桌面一键拆出为本机独立窗口（`window.open`），新窗口 1:1 匹配被控端尺寸并支持拖边实时同步缩放；在独立窗口内打开二级窗口时继续以独立窗口弹出；已拆出窗口自动从主标签栏隐藏，再次点击左侧列表直接前置聚焦，关窗自动收回主标签页。
    - 严格区分窗口拓扑：应用内二级正常窗口（`kind == 1`，如 QQ 邮件、独立聊天窗/看图窗）自动分 Tab 打开并展示 16×16 应用 Logo；右键菜单/临时浮层（`kind == 2`）原位叠加在父窗口内。
    - 支持 Chrome/Edge 116+ 置顶文档画中画（Document PiP，支持拖边缩放同步），以及一键安装为桌面 PWA（`window-controls-overlay`）彻底隐藏独立窗地址栏。
  - **WebCodecs 硬件解码与画面自愈链路**：
    - 支持逐窗口 H.264 / HEVC（解析真实 SPS `profile_tier_level`，原生兼容 2K/Retina/4K 高分屏并在不支持时自动回退 H.264）硬解与 48kHz 立体声远程音频播放（支持控制被控端静音）。
    - 主机端 WebRTC 媒体背压阈值提升至 `1 MiB` 并在丢 P 帧时自动触发节流 `RequestKeyframe` 关键帧恢复；网页端配合独立窗 `requestAnimationFrame` + `VideoFrame.clone()` 垂直同步渲染、650ms 关键帧重试、1.5s 解码停滞自复位以及点击/聚焦画面自愈看门狗，彻底解决整屏桌面与独立窗口点击透传但画面定格的问题。
  - **全新黑曜石极简桌面风界面**：重构连接页、工作台与独立弹出窗视觉（`#09090b` / `#111113` 中性深色体系、统一线框矢量 SVG 图标、macOS 分段控件、连接态精简图标工具栏与实体键帽风快捷按键栏），支持原生中文输入法直打、剪贴板双向同步与拖拽传文件。

#### 🔄 稳定版 / 测试版（Beta）双更新通道与局域网穿透增强
- **全平台更新通道切换（macOS / Windows / Android / iOS / 寻址服务）**：
  - 寻址服务 `GET /v1/latest-release` 新增 `?channel=stable|beta`，Rust 核心与四端原生客户端全面升级至完整 SemVer 2.0.0 预发布版本比对（`0.7.x < 0.8.0-exp.N < 0.8.0`，Beta 用户可直接无缝升级至正式版）。
  - 四端设置页新增「更新通道」持久化切换（**稳定版（推荐）** / **测试版（Beta）**，支持全部 10 种语言），测试版构建在版本号旁展示醒目橙色 **`BETA`** 徽章。
- **TUN 代理环境下的局域网 P2P 直连优化**：
  - 主机端改用 `if-addrs` 直接枚举物理网卡真实局域网 IPv4 / 公网 IPv6 并行 STUN 探测，避免开启 Clash / Surge 等 TUN 代理后掩盖局域网直连地址导致误走中继。

---

## [v0.8.0-exp.3] - 2026-12-05 (Experimental / 实验分支 `exp/web-client`)

### English

#### ⚡ Fix Full Desktop & Pop-Out Video Freeze on WebRTC P2P + Child Pop-Out & Tab Icon Polish
- **Host WebRTC P2P backpressure keyframe recovery (`crates/openuu-core/src/webrtc_p2p.rs`)**:
  - Fixed the root cause of Full Remote Desktop and independent pop-out windows freezing while clicks continued working: when high-resolution 2K/Retina frames briefly exceeded the 256 KiB DataChannel buffer threshold, `webrtc_p2p.rs` entered P-frame shedding (`dropped_pframe_windows`) without requesting a recovery IDR keyframe from the Host encoder (whose automatic keyframe interval is 60 seconds).
  - Raised the WebRTC media backpressure threshold to `1 MiB` (preventing false shedding on normal 2K/Retina keyframes) and added automatic per-window `RequestKeyframe` recovery injection into `host_ctrl_out_tx` (throttled every 350ms) whenever P-frame shedding triggers, backed by a new regression test (`pframe_shed_triggers_host_keyframe_recovery_and_clears_on_idr`).
- **Web Client WebCodecs HEVC Retina Support & Self-Healing Rendering (`deploy/cloudflare-worker/public/web/`)**:
  - Updated `buildHevcConfig` (`media.js`) to extract the true 12-byte `profile_tier_level` from the HEVC SPS RBSP instead of hardcoding Level 4.0 (`L120`), fixing high-resolution Retina / 4K HEVC decoding, and added automatic H.264 fallback (`hevc_unsupported`) if runtime HEVC decode fails.
  - Added periodic keyframe retry (650ms) & output-stall decoder auto-reset (1.5s) in `media.js`, upgraded independent pop-out windows (`popup.html`) to paint cloned `VideoFrame`s inside their own visible `requestAnimationFrame` VSync commit cycle, and added click/focus stale-frame watchdogs across both main workbench (Full Desktop & app tabs) and pop-out windows.
  - Added automatic child pop-out spawning when opening secondary windows from an already detached window, 1:1 exact remote window sizing (`computeMatchedWindowSize` + `fitPopupToRemoteSize`), and 16×16 app logos on workbench tabs.
- **Single Active Beta Retention Policy (`AGENTS.md`)**:
  - Published `v0.8.0-exp.3` and retired previous Beta Pre-releases (`v0.8.0-exp.1`, `v0.8.0-exp.2`) so GitHub Releases keeps only the current Beta alongside Stable `v0.7.21`.

### 简体中文

#### ⚡ 彻底修复 WebRTC P2P 下整屏桌面与独立窗口画面卡住但点击透传 + 子弹窗/尺寸匹配/Tab 图标优化
- **修复主机端 WebRTC P2P 拥塞丢 P 帧后长达 60 秒不恢复关键帧的根因（`crates/openuu-core/src/webrtc_p2p.rs`）**：
  - 此前 2K/Retina 整屏桌面或高动态窗口的单帧稍大就容易触碰 256 KiB DataChannel 缓冲阈值，触发 P 帧丢弃后主机端未向编码器下发 `RequestKeyframe`（而 macOS 自动关键帧间隔为 60 秒），导致控制通道点击完全正常、视频画面却长时间定格（只有改应用窗口大小强迫重建编码器才恢复）；
  - 现将 WebRTC 媒体通道背压阈值提升至 `1 MiB` 避免高分屏误丢帧，并在触发 P 帧丢弃时立即自动向宿主控制通道注入 `RequestKeyframe`（350ms 节流重试），并新增回归测试 `pframe_shed_triggers_host_keyframe_recovery_and_clears_on_idr`。
- **网页端 WebCodecs Retina HEVC 解析与画布渲染自愈（`deploy/cloudflare-worker/public/web/`）**：
  - 修复 `media.js` 中 `buildHevcConfig` 硬编码 HEVC Level 4.0（`L120`）的问题，改为从 HEVC SPS RBSP 解析真实的 12 字节 `profile_tier_level` 以原生支持 2K/3K/4K 高分屏，并在运行期 HEVC 失败时自动回退 H.264；
  - 新增解码器等待关键帧 650ms 自动重试与 1.5s 输出停滞自动复位；独立弹窗升级为弹窗自身可见 `requestAnimationFrame` + `VideoFrame.clone()` 渲染提交；主工作台（含整屏远程桌面）与独立弹窗均补齐点击/聚焦后 550ms 画面未刷新自愈看门狗；
  - 同步包含：独立窗口内新开二级窗口继续以独立窗弹出、新开弹窗与置顶小窗 1:1 匹配被控端窗口尺寸、Tab 标签栏展示应用图标 Logo。
- **Beta 版本清理规范（`AGENTS.md`）**：
  - 发布最新测试版 `v0.8.0-exp.3` 后自动下架旧测试版（`v0.8.0-exp.1`、`v0.8.0-exp.2`），GitHub Releases 仅保留当前唯一 Beta 与所有正式版（`Latest` 仍为 `v0.7.21`）。

---

## [v0.8.0-exp.2] - 2026-12-05 (Experimental / 实验分支 `exp/web-client`)

### English

#### 🪟 Secondary App Windows as Independent Tabs & Detached Pop-Out / PiP Lifecycle
- **Secondary normal windows (`kind == 1`) open in their own tabs**:
  - Fixed Web Client treating `kind == 1` secondary normal windows (e.g. clicking QQ Mail / WeChat image viewer / separate chat windows inside a shared app) as floating overlays drawn inside the parent window. Only `kind == 2` transient popovers/menus now overlay on their parent; `kind == 0` and `kind == 1` windows each open in their own independent tab and auto-switch when newly launched.
  - Added remote-close topology pruning so closing a secondary window on the Host cleanly closes its browser tab and returns focus to the parent tab.
- **Clean Pop-Out & Document PiP Tab Lifecycle**:
  - Detaching a window via **Pop Out (`↗`)** or **Always-on-Top PiP (`📌`)** now immediately removes its tab from the main browser tab bar and switches the main stage to the next docked tab (or shows a detached-windows hint).
  - Closing the independent popup window or PiP window automatically docks the window back into the main browser tab bar and activates it (backed by a 400ms closed-window watcher for abrupt OS closes).
  - Clicking an already-detached app in the left sidebar directly raises/focuses its existing independent popup or PiP window (`window.open("", winName)` + `focus()` + `bring_to_front`) instead of creating a duplicate tab.
- **Beta Revision Tagging (`v0.8.0-exp.2`)**:
  - Incremental prerelease versioning (`v0.8.0-exp.2`) without overwriting previous `v0.8.0-exp.1` releases, displaying the full prerelease version alongside the orange **`BETA`** capsule across macOS, Windows, Android, iOS, and Web so Beta channel users receive automatic in-app update notifications from `v0.8.0-exp.1` → `v0.8.0-exp.2`.

### 简体中文

#### 🪟 应用二级独立窗口自动分 Tab 与独立窗/置顶窗生命周期优化
- **修复应用二级正常窗口（如 QQ 邮件）直接叠在原窗口内的问题**：
  - 严格对齐宿主拓扑语义：仅 `kind == 2`（右键菜单/临时浮层）叠加在父窗口内部；`kind == 0`（主窗口）与 `kind == 1`（应用内打开的二级正常窗口，如点开 QQ 里的邮件、微信独立聊天窗/图片查看器等）均作为独立 Tab 打开并自动切换，不再覆盖原有窗口画面；
  - 同步清理被控端已关闭的远端窗口 Tab，关闭后自动切回父窗口或下一个标签页。
- **独立弹窗 / 置顶小窗与主浏览器 Tab 联动**：
  - 点击「拆出独立窗口」或「置顶小窗 (PiP)」后，立即关闭主浏览器界面里的对应 Tab，并自动切到其余未拆出的标签页；
  - 关闭独立窗口或置顶小窗时，自动将对应窗口收回主浏览器 Tab 并激活（内置 400ms 关窗轮询兜底，系统原生点 `×` 也能即时收回）；
  - 当应用已处于独立窗口或置顶小窗状态时，再次点击左侧列表会直接前置聚焦该独立窗口，不再重复新建 Tab 或弹窗。
- **递增 Beta 修订号（`v0.8.0-exp.2`）**：
  - 保留原有 `v0.8.0-exp.1` 发行版不覆盖，递增发布 `v0.8.0-exp.2` 并在 macOS / Windows / Android / iOS / Web 全端展示 `v0.8.0-exp.2` + 橙色 **`BETA`** 标签，已装 `v0.8.0-exp.1` 的测试通道用户可直接检测到更新。

---

## [v0.8.0-exp.1] - 2026-12-04 (Experimental / 实验分支 `exp/web-client`)

### English

#### 🌐 Experimental Browser Web Client (Zero Extra Servers · WebRTC P2P Direct Upgrade · Pop-Out Windows & Optional PWA)
- **Zero-extra-server Scheme B hybrid transport**:
  - Added backward-compatible `WebRtcSignal` (`field 62`) to `proto/openuu.proto` (`OFFER`, `ANSWER`, `ICE_CANDIDATE`, `UPGRADE_READY`, `FALLBACK_RELAY`).
  - Added pure-Rust Sans-IO WebRTC engine (`crates/openuu-core/src/webrtc_p2p.rs`, powered by `str0m` + `str0m-rust-crypto` with zero OpenSSL/C build dependencies) integrated transparently inside `PeerSession` (`crates/openuu-core/src/transport.rs`). All rebuilt Hosts (macOS / Windows / Android) automatically support WebRTC P2P upgrade for browser clients:
    - Browser knocks via the existing `openuu-relay` (`iroh` WASM, zero new signaling servers, zero polling) and completes Ed25519 + PIN authentication.
    - Host gathers LAN IPv4, Global Unicast IPv6, Loopback, and STUN `srflx` candidates and negotiates WebRTC DataChannels (`openuu-ctrl` + `openuu-media`) with 9-byte SCTP framing (`<= 15 KiB` cross-browser chunks) and backpressure P-frame shedding.
    - On LAN, public IPv6, and Cone NAT, all video/audio/input traffic switches directly to P2P UDP (`0` bytes on `iroh-relay`). On double Symmetric NAT4, sessions seamlessly stay on the existing `iroh-relay` without requiring Coturn/TURN.
  - Added CORS headers on `deploy/cloudflare-relay-worker/src/index.js` for browser WebSocket/HTTP interoperability (leaving HTTP 101 WebSocket upgrades untouched).
- **Standalone WASM Core (`crates/openuu-web` + `scripts/build-web.sh`)**:
  - Built pure-Rust `wasm32-unknown-unknown` core (`iroh 1.6` + `rustls-rustcrypto` + `prost` + `wasm-bindgen`) optimized with `wasm-opt -Oz`, providing lazy-loaded `iroh` browser transport, persistent browser Ed25519 identity, zero-knowledge `X-OpenUU-Pin-Proof`, `openuu://` ticket decoding, Protobuf codec, and Blob drag-and-drop uploads.
- **Experimental Web Client UI (`deploy/cloudflare-worker/public/web/`)**:
  - **WebCodecs hardware decode**: Per-window `VideoDecoder` (H.264 / HEVC Annex-B -> AVCC/HVCC) with proactive HEVC support probing (`StreamQualityRequest.hevc_unsupported`) and `AudioDecoder` + Web Audio API playback (AAC-LC / PCM16) with host-mute control.
  - **Pop-Out Independent OS Windows & Optional Chrome/Edge PWA**: Multi-window workbench with one-click **Pop Out (`window.open`)** independent OS windows (zero-copy `ImageBitmap` transfer, live drag-to-resize sync, clamped `POPUP`/`MENU` overlays, dynamic unread badge favicons, click-to-focus Web Notifications), **Always-on-Top Document PiP** on Chromium 116+, and optional **Desktop PWA (`manifest.webmanifest` + `sw.js` + `window-controls-overlay`)** for address-bar-free standalone windows.
  - **Full input**: Native CJK IME composition (`TextCommitEvent`), cross-OS `Ctrl`/`Cmd` mapping, remote shortcut helper bar (`⌘W`/`⌘C`/`⌘V`/`⌘Tab`/`Esc`), Fullscreen `Keyboard Lock`, clipboard sync, and drag-and-drop file transfer.
- **Stable / Beta Update Channel Selector (macOS / Windows / Android / iOS / Coord Worker)**:
  - Extended `GET /v1/latest-release` (`deploy/cloudflare-worker/src/index.js`) with `?channel=stable|beta` (default `stable` remains 100% unchanged for existing clients; `beta` selects the highest SemVer 2.0.0 non-draft release including GitHub prereleases).
  - Upgraded SemVer comparison across Rust core (`crates/openuu-core/src/updater.rs`, `openuu_check_update_channel` FFI) and all four native clients (macOS, Windows, Android, iOS) to full SemVer 2.0.0 prerelease precedence (`0.7.x < 0.8.0-exp.1 < 0.8.0-exp.2 < 0.8.0`).
  - Added a persistent **Update Channel (`Stable (Recommended)` / `Beta (Experimental)`)** selector in Settings (all 10 languages) plus a `Beta` badge in the update dialog when viewing a prerelease build.
- **WASM QUIC Crypto & LAN P2P Reliability Fixes**:
  - Implemented pure-Rust RFC 9001 QUIC packet & header protection (`crates/openuu-web/src/quic_crypto.rs`) on top of `rustls-rustcrypto` so browser `iroh` WASM endpoints bind and complete TLS 1.3 + Ed25519 handshakes cleanly.
  - Prevented premature soft-fallback teardown of Host WebRTC bridges in `transport.js`, added clear P2P diagnostics on the link pill, parallelized Host STUN DNS lookups, and added direct OS interface enumeration (`if-addrs`) to `local_private_ipv4s()` / `local_global_ipv6s()` so Clash/Surge TUN proxies never hide real LAN IPs.
- **Web Client Pop-Out, PiP Resize, Sidebar Navigation & Native `BETA` Badge Polish**:
  - Fixed pop-out independent windows (`popup.html`) freezing video frames while forwarding clicks: switched same-origin pop-out rendering to zero-copy synchronous `VideoFrame` drawing (`popup.win.__openuuDrawFrame`), removed `desynchronized: true` (preventing macOS Chrome IOSurface stalls), added a 250ms ack-watchdog on the `ImageBitmap` fallback, instant 0ms snapshot painting on open, `object-fit: contain` exact click coordinate mapping, and guarded Full Desktop against spurious `resize_window` overrides.
  - Added live throttled + debounced `ResizeObserver` / `resize` syncing to Always-on-Top Document PiP windows so resizing a PiP app window resizes the remote Host window, along with keyboard/focus forwarding and `object-fit: contain` click accuracy.
  - Fixed left sidebar app clicks opening a tab without switching to it: added `bundle_id ↔ window_id` tracking and `pendingSelect` resolution across `start_session_resp`, `window_topology`, and first video frame arrivals so both newly opened and already-open apps immediately become active and highlighted.
  - Added a dedicated orange **`BETA`** capsule badge alongside the version number across macOS, Windows, Android, iOS, and Web (sidebar/header, Settings version row, and Update dialog) and switched updater SemVer checks to compare full prerelease versions (`0.8.0-exp.1`).
- **Verification**:
  - Added `chunk_and_reassemble_small_and_large_frames`, `loopback_str0m_webrtc_datachannel_control_and_chunked_video`, and `peer_session_transparent_webrtc_upgrade_and_fallback` tests (all 29 Rust workspace tests passing), verified real `openuu_web_bg.wasm` execution and live browser rendering.

### 简体中文

#### 🌐 实验性网页客户端（零新增服务器 · WebRTC P2P 直连升级 · 独立弹出窗口与可选 Chrome/Edge 桌面应用）
- **零新增服务器的方案 B 混合传输架构**：
  - 在 `proto/openuu.proto` 新增向后兼容的 `WebRtcSignal`（字段 `62`：`OFFER` / `ANSWER` / `ICE_CANDIDATE` / `UPGRADE_READY` / `FALLBACK_RELAY`）；
  - 在 `crates/openuu-core/src/webrtc_p2p.rs` 引入纯 Rust 无 C/OpenSSL 依赖的 Sans-IO WebRTC 引擎（`str0m` + `str0m-rust-crypto`），并透明集成进 `PeerSession`（`transport.rs`），macOS / Windows / Android 被控端重编即可原生支持浏览器 P2P 升级：
    - 网页端先通过 `iroh` WASM 借现有 `openuu-relay` 敲门并完成 Ed25519 + PIN 鉴权（零新增信令服、零 D1 轮询）；
    - 被控端自动收集局域网 IPv4、公网 IPv6、环回与 STUN `srflx` 候选地址，建立 `openuu-ctrl` + `openuu-media` 双 DataChannel（9 字节分片封装、`<= 15 KiB` 跨浏览器安全分片与拥塞 P 帧丢弃）；
    - 同局域网、国内公网 IPv6、普通宽带/手机 Cone NAT 下，音视频与键鼠流量全走浏览器 ↔ 主机 **纯 UDP P2P 直连（0 中转带宽消耗）**；遇到双对称 NAT4 自动平滑回退到现有 `iroh-relay`，无需额外部署 Coturn/TURN；
  - 为 `deploy/cloudflare-relay-worker/src/index.js` 补齐浏览器 CORS 响应头（不包裹 HTTP 101 WebSocket 升级响应）。
- **独立纯 Rust WASM 内核（`crates/openuu-web` 与 `scripts/build-web.sh`）**：
  - 基于 `iroh 1.6` + `rustls-rustcrypto` 编译 `wasm32-unknown-unknown` 产物并经 `wasm-opt -Oz` 压缩，支持按需懒加载与本地缓存、浏览器持久化 Ed25519 身份（支持被控端免密信任重连）、零知识 `X-OpenUU-Pin-Proof`、`openuu://` 连接串解析、全量 Protobuf 编解码与 Blob 文件拖拽上传。
- **实验性网页端工作台与独立窗口（`deploy/cloudflare-worker/public/web/`）**：
  - **WebCodecs 原生硬解**：逐窗口 `VideoDecoder`（H.264 / HEVC Annex-B 转 AVCC/HVCC），启动自动探测 HEVC 硬件能力并下发 `hevc_unsupported` 防黑屏；`AudioDecoder` + Web Audio API 播放 48kHz 立体声 AAC-LC / PCM16 并支持控制被控端静音；
  - **独立窗口与可选 PWA 增强**：默认多窗标签页工作台（兼容所有浏览器零安装），桌面端支持**一键拆出多个本机独立系统窗口**（`window.open` + 零拷贝 `ImageBitmap` 传输、拖边实时同步缩放、子浮层/右键菜单原位叠加、动态未读红点 Favicon、Web 通知点击直达窗口）、Chrome/Edge 116+ **置顶文档画中画（Document PiP）**，以及可选一键**安装为 Chrome/Edge 桌面应用（PWA `standalone` + `window-controls-overlay`）**彻底隐藏弹出窗地址栏并绕过系统未签名弹窗；
  - **完整交互**：原生中文输入法组合直打（`TextCommitEvent`）、跨系统 `Ctrl`/`Cmd` 智能映射、快捷发送栏（规避非全屏 `Cmd/Ctrl+W` 浏览器关窗冲突）、全屏 `Keyboard Lock`、剪贴板同步与文件拖拽直传。
- **更新通道切换：稳定版 / 测试版（Beta）（全平台 macOS / Windows / Android / iOS / 寻址服务）**：
  - 扩展 `GET /v1/latest-release` 支持 `?channel=stable|beta`（默认 `stable` 与旧客户端 100% 兼容，仅返回正式版；`beta` 按完整 SemVer 2.0.0 优先级返回包含 GitHub Prerelease 在内的最新测试版）；
  - 全平台升级为完整 SemVer 2.0.0 预发布版本比较（`0.7.x < 0.8.0-exp.1 < 0.8.0-exp.2 < 0.8.0`，测试版用户后续可无缝过渡到正式版且不降级）；
  - 在 macOS / Windows / Android / iOS 设置页新增「更新通道」下拉选择（**稳定版（推荐）** / **测试版（Beta，含实验性功能）**，覆盖全部 10 国语言），更新弹窗自动展示 `测试版 Beta` 标签。
- **WASM QUIC 加密与局域网 P2P 可靠性修复**：
  - 在 `crates/openuu-web/src/quic_crypto.rs` 补齐纯 Rust RFC 9001 QUIC 数据包与头保护实现，解决浏览器 `iroh` WASM 端点 `Error constructing TLS configuration` 绑定失败问题；
  - 修复网页端 2.2s 软回退误杀主机 WebRTC 桥接的竞态、补充顶部胶囊 P2P 诊断提示（明确区分「被控端版本低于 v0.8.0」与「ICE 超时」），并为主机端内网地址发现增加 `if-addrs` 物理网卡枚举与 3 路并发 STUN DNS 解析（兼容 Clash/Surge TUN 代理环境）。
- **网页端独立弹窗、置顶小窗缩放、侧边栏自动切 Tab 与全平台 `BETA` 版本标签**：
  - 修复拆出独立窗口（`popup.html`）点击能传过去但画面不刷新的问题：同源弹窗改为同步零拷贝直绘 `VideoFrame`（`popup.win.__openuuDrawFrame`），移除易导致 macOS Chrome IOSurface 卡帧的 `desynchronized: true`，为 `ImageBitmap` 回退链路增加 250ms 确认超时看门狗，开窗 0ms 立即同步当前画面，并修复 `object-fit: contain` 黑边点击偏移及整屏桌面误发 `resize_window` 覆盖坐标的问题；
  - 为置顶小窗（Document PiP）补齐 `ResizeObserver` + `resize` 实时节流与防抖缩放同步（拖动小窗大小时同步调整被控端对应应用窗口，整屏桌面自动跳过），并支持 PiP 窗口内键盘/焦点转发与精准坐标换算；
  - 修复点击左侧应用列表只打开 Tab 但不自动切过去的问题：建立 `bundle_id ↔ window_id` 映射与 `pendingSelect` 机制，无论是新开应用还是点击已打开应用，都会立即自动切换至对应 Tab 并在左侧高亮；
  - 在 macOS、Windows、Android、iOS 和 Web 客户端所有版本号展示处（侧边栏/顶栏、设置页当前版本行及更新弹窗）新增醒目的橙色胶囊 **`BETA`** 标签，并将检查更新升级为带 prerelease 后缀的完整 SemVer（`0.8.0-exp.1`）比对。
- **自动化测试与验证**：
  - 新增 `chunk_and_reassemble_small_and_large_frames`、`loopback_str0m_webrtc_datachannel_control_and_chunked_video` 与 `peer_session_transparent_webrtc_upgrade_and_fallback` 集成测试（Rust 工作区全部 29 项测试通过），实测 WASM 加解密/Protobuf 编解码与浏览器渲染通过。

---

## [v0.7.21] - 2026-12-04

### English

#### 🎬 Auto-Fallback to H.264 When Client Lacks HEVC Decoder (#2)
- **Protocol & core (`openuu-core`)**:
  - Added backward-compatible `bool hevc_unsupported = 6` to `StreamQualityRequest` (`proto/openuu.proto`) and extended `openuu_send_stream_quality` (`openuu_core.h`, `ffi.rs`) so clients without HEVC decoding can explicitly instruct Hosts to stay on H.264 (sanitizing `prefer_hevc = false` automatically for older Hosts as well).
  - Added `ffi_stream_quality_hevc_unsupported_roundtrip` regression test.
- **Cross-platform Host H.264 lock (macOS / Windows / Android)**:
  - **macOS (`ScreenCaptureEngine.swift`, `OpenUUApp.swift`)**: Gated `wantHEVC` with `!clientQuality.hevcUnsupported` across all link tiers and presets, and switched Host status/control dispatch to FIFO `DispatchQueue.main.async` so an asynchronous `client connected:` reset can never overwrite an immediately received `stream_quality(hevc_unsupported = true)`.
  - **Android (`AndroidHostService.kt`, `openuu_jni.cpp`, `OpenUUModels.kt`)**: Enforced `if (cq?.hevcUnsupported == true) preferHevc = false` after preset and congestion-fallback logic, automatically switching active basic and multi-window encoders to H.264.
  - **Windows (`ScreenCaptureEngine.cs`, `AppState.cs`)**: Gated `wantHevc` with `!q.HevcUnsupported` so Smooth/Low presets also respect client H.264 lock.
- **Windows Client proactive HEVC probe, runtime fallback & 10-language UI notice**:
  - Added one-time cached `VideoDisplayRenderer.ProbeHevcDecoderSupported()` and sent `StreamQuality(hevcUnsupported: true)` before `RequestAppList` / `StartSession` so updated Hosts stream H.264 from the very first frame on Windows 10 machines without Microsoft HEVC Video Extensions.
  - Hardened `VideoDisplayRenderer` runtime fallback for both `openuu_decoder_create(2) == NULL` and repeated HEVC keyframe decode errors (3 consecutive failures before first decoded frame), deduplicating warning logs and decoder creation retries.
  - Added a clear localized notice inside `ProxyWindow` (all 10 languages) when HEVC cannot be decoded (e.g. while waiting for fallback or connected to an older Host), automatically clearing as soon as the first H.264 frame renders.

### 简体中文

#### 🎬 修复控制端缺少 HEVC 解码器时持续黑屏：支持自动回退 H.264 与明确提示（#2）
- **协议与核心层（`openuu-core`）**：
  - 在 `proto/openuu.proto` 的 `StreamQualityRequest` 中新增向后兼容字段 `bool hevc_unsupported = 6`，并在 `openuu_send_stream_quality`（`openuu_core.h` / `ffi.rs`）中透传（当 `hevc_unsupported == true` 时同时将 `prefer_hevc` 置 `false` 以兼容旧端）；
  - 新增 `ffi_stream_quality_hevc_unsupported_roundtrip` 回归测试。
- **全平台被控端强制锁定 H.264（macOS / Windows / Android）**：
  - **macOS**：`ScreenCaptureEngine.swift` 在最外层用 `!clientQuality.hevcUnsupported` 封死 HEVC（覆盖非 LAN 链路与流畅/省流档位）；`OpenUUApp.swift` 改用串行 `DispatchQueue.main.async` 派发，消除 `client connected:` 异步任务反超覆盖刚收到的 `hevc_unsupported = true` 的竞态；
  - **Android**：`AndroidHostService.kt` 在拥塞降级逻辑**之后**强制应用 `if (cq?.hevcUnsupported == true) preferHevc = false`，自动触发基础模式与高阶多窗编码器切换至 H.264；
  - **Windows**：`ScreenCaptureEngine.cs` 与 `AppState.cs` 同步在 `wantHevc` 外层校验 `!q.HevcUnsupported`，避免流畅/省流档位绕过限制。
- **Windows 控制端前置探测、运行期兜底与 10 国语言窗口提示**：
  - 新增进程级缓存探测 `VideoDisplayRenderer.ProbeHevcDecoderSupported()`，在建连成功后、`RequestAppList` / `StartSession` 之前主动下发 `hevc_unsupported = true`，未安装 HEVC 视频扩展的 Win10 设备连接新版被控端时首帧直接走 H.264；
  - 运行期同时兜底 `openuu_decoder_create(2) == NULL` 及首帧前连续 3 次 HEVC 关键帧解码失败（坏显卡驱动场景），对报错日志和解码器重建做去重；
  - 在 `ProxyWindow` 新增 10 国语言清晰提示（连接旧版被控端无法回退时直接提示升级远端 OpenUU 或安装 HEVC 扩展，不再无限黑屏），切回 H.264 首帧渲染后自动隐藏。

---

## [v0.7.19] - 2026-12-04

### English

#### ⚡ Fix Multi-Path Race Session Self-Eviction (Fixes #4)
- **Two-phase client connection (`openuu-core`)**:
  - Decoupled QUIC transport dialing (`dial_host_pinned`, `dial_iroh_with_progress`) from application-level `Hello` / `HelloAck` authentication (`PendingClientTransport::handshake`) in `openuu_connect_smart`.
  - In multi-NIC environments (physical LAN, EasyTier/Tailscale virtual LANs, dual-stack IPv6 + Iroh P2P), `race_set` now races only underlying QUIC transport establishment. As soon as the fastest path connects, all losing candidates are aborted and drained via `race_set.shutdown().await` (immediately closing losing QUIC connections with `"race lost"`) before sending a single `Hello` on the sole winning transport.
  - Eliminates the immediate post-connect disconnect loop where the Client kept the first winner while the Host replaced it with a second racing path — with zero extra RTT and backward compatibility with older Hosts (updating the Client alone resolves the mutual eviction).
- **Host session lifecycle & concurrent accept hardening (`openuu-core`)**:
  - Updated `attach_session_callbacks` to check `Arc::ptr_eq` against `active_session` before emitting `"client disconnected"` / `"disconnected from host"` and inside the periodic `LinkQuality` observer, so superseded or explicitly closed sessions never emit spurious disconnect events or tear down a live replacement session.
  - Refactored both Host LAN Quinn and WAN Iroh `accept()` loops to spawn concurrent, semaphore-bounded (`32`), timeout-guarded (`12s`) per-connection handshake tasks (`accept_quinn_incoming_handshake`, `accept_iroh_incoming_handshake`), preventing abandoned or half-open pre-`Hello` peers from blocking subsequent connections.
  - Added `OpenUUError::PreHandshakeClosed` so race-abandoned pre-`Hello` closures are ignored quietly without flashing spurious `accept error` / `wan accept error` notices on the Host.
- **Regression tests**:
  - Added `two_phase_race_loser_drop_never_triggers_host_session`, `ffi_smart_connect_multipath_race_keeps_single_stable_session`, `ffi_replaced_host_session_does_not_emit_false_client_disconnected`, and `ffi_stalled_pre_hello_peer_does_not_block_host_accept_loop`.

### 简体中文

#### ⚡ 修复多网络接口连接竞速导致的会话互相替换与秒断（Fixes #4）
- **控制端两阶段建连（`openuu-core`）**：
  - 将 `openuu_connect_smart` 中的底层 QUIC 传输建连（`dial_host_pinned`、`dial_iroh_with_progress`）与应用层 `Hello` / `HelloAck` 身份认证（`PendingClientTransport::handshake`）解耦；
  - 在同时具备物理局域网、EasyTier/Tailscale 虚拟局域网、公网 IPv6 与 Iroh P2P 打洞等多条低延迟路径时，`race_set` 阶段仅并发竞速 QUIC 传输建立；首个胜者打通后立即执行 `race_set.shutdown().await` 取消并关闭其余落选连接（`Drop` 立即发送 `"race lost"` 关闭帧），再仅对唯一胜者发送一次 `Hello`；
  - 彻底根治“控制端保留先完成的路径 A、被控端被后到达的路径 B 替换并踢掉 A、最终双双秒断死循环”的问题，零额外 RTT 且兼容旧版被控端（仅升级控制端即可解决互踢）。
- **被控端会话退出校验与入站握手并发加固（`openuu-core`）**：
  - `attach_session_callbacks` 退出回调与 `LinkQuality` 定时监控增加 `Arc::ptr_eq` 校验，仅当当前活跃 `active_session` 仍是本会话时才清空状态并上报 `client disconnected` / `disconnected from host`，防止被替换的旧会话误报断开并停掉新会话推流；
  - 将被控端 LAN Quinn 与 WAN Iroh 监听循环改为按连接并发执行握手（`Semaphore(32)` 限流 + `12s` 握手超时，`accept_quinn_incoming_handshake` / `accept_iroh_incoming_handshake`），彻底消除半开或被放弃的连接阻塞 `accept()`；
  - 新增 `OpenUUError::PreHandshakeClosed`，对竞速落选导致的 `Hello` 前关闭静默忽略，避免被控端误刷 `accept error` / `wan accept error`。
- **回归测试**：
  - 新增 `two_phase_race_loser_drop_never_triggers_host_session`、`ffi_smart_connect_multipath_race_keeps_single_stable_session`、`ffi_replaced_host_session_does_not_emit_false_client_disconnected` 与 `ffi_stalled_pre_hello_peer_does_not_block_host_accept_loop`。

---

## [v0.7.17] - 2026-12-04

### English

#### 📡 Fix WAN / Relay Inbound Timeout Caused by Duplicate `EndpointId` Self-Eviction
- **Process-wide shared bidirectional `iroh::Endpoint` (`openuu-core`)**:
  - Previously, each `OpenUURuntime` created separate Host and Client `iroh::Endpoint` instances sharing the same `identity.iroh_secret` (`EndpointId`). On desktop clients (`hostBridge`, `probeBridge`, and multi-host `RemotePeerSession` bridges), connecting multiple endpoints with the same `EndpointId` to `iroh-relay` caused the relay server to mark the Host's older connection as `inactive` (`SameEndpointIdConnected`) and route all incoming relay handshake packets to a client-only endpoint that never calls `accept()`, resulting in 22s WAN/Relay connect timeouts from mobile and remote clients.
  - Introduced a process-wide `SharedIrohState` keyed by `identity.config_path` so Host `accept()` and all outbound multi-host client sessions share **one** bidirectional `iroh::Endpoint` and maintain a single active relay connection per device.
  - Added RAII host/client leases and level-triggered `watch` cancellation so stopping Host mode, retrying failed outbound dials, destroying an individual `RemotePeerSession`, or handling `openuu_notify_network_change` (debounced across sibling bridges) never drops an active Host listener or sibling remote sessions.
- **Eliminate periodic `probeBridge` WAN config churn & redundant prewarms**:
  - Made `openuu_set_wan_config_json` a no-op when `WanConfig` is unchanged, and only reset the shared endpoint when relay settings actually change while idle.
  - Removed unnecessary `iroh` endpoint prewarming from `openuu_probe_devices_online` (pure mDNS + HTTP `/v1/resolve-batch`) and removed redundant `setWanConfig` calls inside periodic online probes on macOS (`OpenUUApp.swift`) and Windows (`AppState.cs`).
- **Regression tests**:
  - Added `ffi_shared_iroh_endpoint_across_host_probe_and_client_runtimes` and `ffi_shared_iroh_host_accepts_wan_after_sibling_probe_and_client_activity` to verify single-endpoint sharing and inbound WAN acceptance under sibling probe/client activity.

### 简体中文

#### 📡 修复跨网/中继连接超时：根治同进程多 `iroh::Endpoint` 同 ID 顶号问题
- **进程级共享单个双向 `iroh::Endpoint`（`openuu-core`）**：
  - 此前每个 `OpenUURuntime` 都会各自创建独立的 Host 与 Client `iroh::Endpoint`，且共用同一份 `identity.iroh_secret`（同一个 `EndpointId`）。在桌面端同时运行 `hostBridge`（被控端）、`probeBridge`（在线探测）和多主机 `RemotePeerSession` 时，多个连接使用同一 `EndpointId` 连向 `iroh-relay`，会导致中继服务端将更早建立的被控端连接降级为 `inactive`（`SameEndpointIdConnected`），后续手机/远端发来的跨网握手包全部被转发到不调用 `accept()` 的客户端连接并静默丢弃，表现为 22 秒中继连接超时；
  - 新增按 `identity.config_path` 索引的进程级 `SharedIrohState`，让同一设备进程内的被控端监听、多主机控制端会话与预热复用**同一个**双向 `iroh::Endpoint`，确保每台设备对中继只保持唯一一条活跃连接；
  - 引入 Host/Client RAII 租约与 level-triggered `watch` 停止信号：停止被控端、单个远控会话断开/销毁、出站拨号失败重试或触发 `openuu_notify_network_change`（带 400ms 跨 bridge 去抖）时，均不会误关仍在使用的被控监听或其他在线控制会话。
- **消除定时在线探测反复重置 WAN 配置与无效预热**：
  - `WanConfig` 新增等值比较，`openuu_set_wan_config_json` 在配置未实际变化时直接 no-op 返回，仅在空闲且中继配置变更时才重建共享 endpoint；
  - 移除 `openuu_probe_devices_online`（纯 mDNS + HTTP `/v1/resolve-batch` 查询）中不必要的 `iroh` 预热，并清理 macOS（`OpenUUApp.swift`）和 Windows（`AppState.cs`）每 120 秒定时在线探测里的冗余 `setWanConfig` 调用。
- **回归测试**：
  - 新增 `ffi_shared_iroh_endpoint_across_host_probe_and_client_runtimes` 与 `ffi_shared_iroh_host_accepts_wan_after_sibling_probe_and_client_activity`，覆盖多 Runtime 共享单 endpoint 与并发探测/客户端活动后的被控端入站握手。

---

## [v0.7.16] - 2026-12-04

### English

#### 🔔 Fix macOS Synced Notification Click Opening OpenUU Main Panel Instead of Target Remote App
- **Launch-time `UNUserNotificationCenter` delegate & race-free click routing**:
  - Registered `ClientNotificationManager.shared` as `UNUserNotificationCenter.current().delegate` inside `applicationDidFinishLaunching` (before launch returns) so macOS `usernoted` reliably delivers notification click callbacks instead of merely activating `OpenUU.app`.
  - Filtered dismiss actions, buffered cold-launch notification clicks, added `[NOTIF]` diagnostic logs, and made `sessionID::bundleID` routing resilient to extra `::` separators, case differences, and apps not yet present in `remoteApps`.
- **Suppress unintended main panel popups when clicking remote notifications**:
  - Updated `MainPanelCoordinator` to distinguish explicit Dock icon clicks from Notification Center activation/reopen events (`applicationDidBecomeActive` / `applicationShouldHandleReopen`), deferring auto-open briefly and cancelling/undoing it as soon as a notification click arrives.
  - When OpenUU's main panel was already open in the background and raised solely by clicking a notification, it now quietly tucks back (`orderBack`) once foreground focus transfers to the remote app.
- **Hardened macOS 14+ cooperative activation handoff to out-of-process Coherence windows**:
  - Added pending activation transfer tracking and retries in `DockProxyManager` so notification clicks arriving slightly before `NSApp.isActive` still complete `yieldActivation` the instant `OpenUU` activates; automatically unhides hidden target proxy apps and pre-yields by bundle ID for newly spawned remote apps.
  - Switched `OpenUUProxy` child processes to macOS 14+ `NSRunningApplication.current.activate(from:options:)` cooperative activation, added `.firstWindowShown` focus handoff for newly opened remote apps, and prevented duplicate `.reopenRequested` loops during initial startup.

### 简体中文

#### 🔔 修复控制端 macOS 点击同步通知后误弹 OpenUU 主窗口而非对应远程应用的问题
- **启动即注册 `UNUserNotificationCenter` 代理，消除点击回调丢失与路由漏匹配**：
  - 将 `ClientNotificationManager.shared` 改为在 `applicationDidFinishLaunching` 返回前第一时间注册为 `UNUserNotificationCenter.current().delegate`，避免系统因代理注册过晚而忽略通知点击回调、仅将 `OpenUU.app` 拉起至前台；
  - 过滤滑动关闭/忽略通知动作，增加冷启动点击缓冲与 `[NOTIF]` 结构化日志，并优化 `sessionID::bundleID` 解析（按首个 `::` 拆分、忽略大小写，并在本地应用列表尚未刷新时兜底拉起对应远程应用）。
- **彻底解决通知点击与主控面板自动弹出的竞态问题**：
  - `MainPanelCoordinator` 区分 Dock 图标主动点击与通知中心唤醒（`applicationDidBecomeActive` / `applicationShouldHandleReopen`），对非 Dock 区域唤醒增加短暂延迟与代际取消机制，收到通知点击后立即取消/撤销自动弹出的主窗口；
  - 若 OpenUU 主窗口原本就在后台打开且仅因点击通知被系统顺带拉到前景，在焦点成功移交给远程应用后自动 `orderBack` 退回后方，不遮挡当前工作区。
- **加固 macOS 14+ 跨进程协作激活（Cooperative Activation）移交**：
  - `DockProxyManager` 新增待交接激活队列与重试，确保即使通知回调早于 `NSApp.isActive` 到达，也会在 `OpenUU` 激活瞬间补发 `yieldActivation`；支持隐藏状态自动 `unhide()` 以及新启动远程应用按 `bundleID` 预让渡激活权；
  - 远程代理子进程（`OpenUUProxy`）改用 macOS 14+ 原生 `NSRunningApplication.current.activate(from:options:)` 握手激活，新增 `.firstWindowShown` 完成新开远程应用窗口的首帧聚焦，并修复子进程启动初期重复发送 `.reopenRequested` 的问题。

---

## [v0.7.15] - 2026-12-04

### English

#### 🌍 10-Language Support Across All 4 Clients & Website
- **Expanded macOS, Windows, Android, and iOS clients to 10 full UI languages**:
  - Added **Japanese (`ja`), Korean (`ko`), German (`de`), Spanish (`es`), French (`fr`), Portuguese (Brazil) (`pt-BR`), and Russian (`ru`)** alongside Simplified Chinese, Traditional Chinese, and English — covering all UI screens, connection status notices, and OS-level localized metadata.
  - Upgraded language selectors across all four platforms to compact multi-language menus/pickers while retaining **Follow System** auto-detection and instant live hot-switching without restarting.
  - Added complete OS localization assets: 10 `.lproj/InfoPlist.strings` packs for macOS & iOS, 10 `values-*/strings.xml` packs for Android, and 10-language Inno Setup installer scripts & shortcut descriptions for Windows.
- **Website expanded to 10 languages with localized demos**:
  - [openuu.1kb.ren](https://openuu.1kb.ren) now supports auto-detection and live switching across all 10 languages, lazy-loading `/i18n/<lang>.json` from the edge without bloating initial page load.
  - Localized the interactive desktop demo's chat app (WeChat / LINE / WhatsApp / KakaoTalk / Telegram with brand colors) and 9-digit demo device code per language.

### 简体中文

#### 🌍 全平台与官网扩展至 10 种语言（新增日 / 韩 / 德 / 西 / 法 / 葡(巴西) / 俄）
- **macOS / Windows / Android / iOS 四端扩展至 10 种完整界面语言**：
  - 在简体中文、繁體中文、English 基础上，新增 **日本語 (`ja`)、한국어 (`ko`)、Deutsch (`de`)、Español (`es`)、Français (`fr`)、Português (Brasil) (`pt-BR`)、Русский (`ru`)** 全部界面、核心连接状态提示与系统级本地化文案；
  - 升级四端语言选择器为适配多语种的下拉/菜单控件（macOS 原生菜单选择器、iOS 原生列表、Android 下拉菜单、Windows 下拉框），保留「跟随系统」自动匹配与免重启实时热切换；
  - 补齐 macOS / iOS 全部 10 套 `.lproj/InfoPlist.strings`、Android 10 套 `values-*/strings.xml` 及 Windows Inno Setup 10 语种官方安装脚本与快捷方式说明。
- **官网支持 10 种语言按需加载与本土化演示**：
  - [openuu.1kb.ren](https://openuu.1kb.ren) 导航栏语言菜单支持全部 10 种语言自动识别与实时切换，新增语种通过静态 `/i18n/<lang>.json` 边缘按需加载，不增加首屏体积；
  - 交互演示区按语种本土化展示对应地区常用聊天工具（微信 / LINE / WhatsApp / KakaoTalk / Telegram 及品牌色）与 9 位彩蛋连接码。

---

## [v0.7.14] - 2026-12-03

### 🌐 全平台四端与官网多语言支持（简体中文 / 繁體中文 / English）
- **macOS / Windows / Android / iOS 四端原生多语言与免重启热切换**：
  - 全平台新增语言设置（默认 **跟随系统**，可随时手动切换 **简体中文** / **繁體中文** / **English**），系统语种自动映射 `zh-Hant`（TW/HK/MO）、`zh-Hans` 及 `en`；
  - 切换语言即时生效，无需重启应用：实时刷新主面板、弹窗、系统菜单/托盘、前台服务通知、远端代理窗口（含 macOS 独立 Dock 代理子进程 IPC 同步）及 `openuu-core` 状态提示；
  - 同步补齐各平台系统级本地化资源：macOS / iOS 三语 `InfoPlist.strings`、Android 三语 `strings.xml`（`values` / `values-b+zh+Hans` / `values-b+zh+Hant`）、Windows Inno Setup 繁体中文安装脚本（`ChineseTraditional.isl`）与三语快捷方式说明；
  - 设备簿内置分组（常用 / 办公 / 家里 / 服务器）保持规范值持久化与多语言展示映射，跨语言切换与跨设备使用不产生重复分组。
- **官网多语言上线**：
  - [openuu.1kb.ren](https://openuu.1kb.ren) 同步支持简体中文 / 繁體中文 / English 自动识别与导航栏实时切换，覆盖交互式单窗口桌面演示、功能说明、下载引导、FAQ 与 AI 私有化部署提示词。

---

## [v0.7.13] - 2026-12-03

### 🐛 根治关闭微信图片预览窗后导致后续点图失效的问题
- **微信 4.0 无边框 Qt 图片预览窗原生 `Esc` 安全关闭**：
  - 修复通过悬浮栏「关对端窗」或 `⌘W` 关闭微信 4.0 无边框 Qt 图片/视频预览窗时，直接触发底层隐藏 `NSWindowCloseButton` 强拆 `NSWindow` 而绕过微信 C++ `PreviewController` 关闭生命周期，导致微信图片预览单例永久卡死、后续点击任何图片均无反应的问题；现自动识别无标题/预览附属窗并优先走原生 `Esc` 关闭流程；
- **macOS 后台前台激活加固与最小化预览窗精准唤醒**：
  - 接入 `SkyLight` 用户态前台激活接口（`_SLPSSetFrontProcessWithOptions`），确保 macOS 14+ 被控端后台运行时仍能稳定提权置顶目标窗口，并增加点击遮挡自愈与日志告警；
  - 合并 `kAXChildren` 窗口发现，并在聊天内容区左键点击后精准唤醒最小化或已抑制的单例预览窗；
- **跨网连接错误提示精准化**：
  - 区分票据校验失败与 P2P/自建中继传输超时或鉴权失败，不再将中继不通误报为「设备代码不存在或访问密码错误」。

---

## [v0.7.12] - 2026-12-03

### 🐛 修复被控端微信图片查看器单例窗口无法弹出的问题
- **跨桌面空间 / 全屏空间与最小化单例预览窗自动唤醒**：
  - macOS 被控端新增 WindowServer 空间表检测（`CGSCopySpacesForWindows`），精准发现落在其他桌面空间或全屏空间的无边框 Qt / `NSPanel` 预览窗（解决微信单例图片查看器切入其他空间后 `kAXWindows` 漏报导致点图不弹窗的问题），同时严格过滤内部隐藏缓冲窗；
  - 打开远程应用或远程点击后，若被控端单例窗口（如最小化进程序坞的微信图片预览窗）发生尺寸、标题、焦点或显存更新，自动取消最小化并前置推流；Windows 被控端同步支持恢复最小化无标题预览窗；
  - 置顶（Always-on-Top）的大尺寸无边框预览窗统一识别为独立子窗口。
- **macOS 独立进程远程窗口焦点移交与品牌图标细节优化**：
  - 新增跨代理进程 `yieldActivation` 前台激活权移交，从远程应用主窗口点击打开图片/链接子窗口时，确保新子窗口稳定浮现在最前；
  - 全平台同步新版纯白底变色龙高清应用图标。

---

## [v0.7.11] - 2026-12-03

### 🖥️ macOS 远程应用真·独立进程窗口与多任务切换（Cmd+Tab）原生体验
- **远程应用窗口独立进程化托管，修复 `Cmd+Tab` 切换栏顺序**：
  - 新增本地 `0600` 私有 Unix Domain Socket 高速直通道（`DockProxyIPC`），在零 `@MainActor` 阻塞的前提下将压缩视频流、窗口拓扑、键鼠/中文输入法、悬停控制栏及文件拖入拖出直接托管在各远程应用自身的代理进程（如「微信」「飞书」）中；
  - 使用远程应用窗口后切换至其他软件，按 `Cmd+Tab` 多任务切换栏将按原生 MRU 顺序优先展示对应的远程应用图标与名称（如「微信」），调度中心（Mission Control）、台前调度与左上角系统菜单栏同样作为独立原生应用呈现；
  - 点击 `OpenUU` 图标或按 `⌘0` 则独立唤出 `OpenUU` 主控面板，与远程应用窗口互不抢占层级与焦点。

---

## [v0.7.10] - 2026-12-03

### ⚡ 首次连接秒连优化（Happy-Eyeballs 多路竞速 + 去除海外 n0 探测污染）
- **客户端锚定自建中继，消除 16 秒首次握手延迟**：
  - 修复 `openuu-core` 客户端模式（`wan.rs`）默认把 4 个海外 `n0` 公共中继混入 `RelayMap` 导致移动 5G 触发欧洲节点 DNS 失败并误选美西节点（`usw1-1`）作为 home relay 的问题；配置了自定义中继时客户端直接锚定自定义中继，双端同节点秒连。
- **全链路 Happy-Eyeballs 多路并发竞速**：
  - `openuu_connect_smart` 在发起寻址查询的同时并发预热客户端 `iroh::Endpoint`，消除串行冷启动等待；
  - 拿到目标票据后，通过 `JoinSet` 并发竞速 **同网段内网单播 QUIC（180ms 优先窗口）+ 公网直连 QUIC（IPv6/端口转发）+ Iroh（P2P 打洞与中继并发）**，任意一路率先握手成功立即采用并取消其余分支。

---

## [v0.7.9] - 2026-12-03

### ✨ 移动端导航重构与画质清晰度优化
- **Android 首页拆分为「控制端 / 被控端」双 Tab**：
  - 默认进入「控制端」Tab，首屏直接展示「可用主机」与「手动连接」，无需向下翻找；
  - 将「允许远控本机」完整卡片收纳至「被控端」Tab，开启被控服务时 Tab 右侧显示绿色在线指示点，按系统返回键可一键切回控制端。
- **跨网中继画质与文字清晰度调优**：
  - 优化 Android「自动」画质档位与 macOS 被控端自适应策略，优先保障桌面文字清晰度（健康中继保持 `1920P · 24fps · 2400kbps` HEVC，拥塞时先降帧率后降分辨率，不再过早锁死 540P）。

### 🐛 跨网连接、弱网防积压与通知去重修复
- **修复手机切网（Wi-Fi ↔ 5G）或后台唤醒后首次连接超时**：
  - `openuu-core` 新增 `openuu_notify_network_change` FFI 接口，并在复用缓存 `iroh::Endpoint` 首次拨号失败时，对设备列表与设备码连接同样自动重建 `Endpoint` 重试一次（不再仅限 `openuu://` 票据）；
  - Android 端接入 `ConnectivityManager.registerDefaultNetworkCallback`，网络切换或断网时自动刷新底层 `iroh` 通道。
- **消除弱网中继视频积压与 Android 尾帧不刷新**：
  - 收紧 WAN/中继 QUIC 窗口至 `1 MB` 并优化拥塞重置与写入超时阈值（P 帧 2.5s / IDR 4s、拥塞提示节流 1.5s），彻底避免视频流在慢速中继中堆积数十秒旧画面或陷入高频 IDR 重置循环；
  - 修复 Android `VideoDecoderSurface` 解码 5 帧后 `timeoutUs = 0` 导致最后一帧滞留在硬解输出队列不渲染的问题（新增空队列等待与尾帧追刷），并将初始 `MediaFormat` 尺寸收紧至 `<=1920` 避免 5K 显存缓冲池过度分配。
- **修复 macOS 被控端通知横幅每 20 秒重复转发**：
  - `NotificationBadgeMonitor` 改为可见态边沿触发（Edge-triggered）并静默跳过首次启动时已残留的旧通知，过滤 `X分钟前` / `Xm ago` / 时钟等动态时间文本，同时跳过通知中心侧边栏窗口。

---

## [v0.7.8] - 2026-12-01

### 🚀 移动端自适应降画质提速与抗拥塞优化
- **新增五档画质调节（自动 / 原画 / 均衡 / 流畅 / 极速）**：
  - Android 与 iOS 客户端新增实时画质切换（会话控制面板与默认远控偏好），支持 **自动**（随 LAN / P2P / 中继及实时 RTT 智能调节分辨率、帧率与码率）、**原画 (2560P·60帧)**、**均衡 (1080P·45帧)**、**流畅 (720P·30帧)** 与 **极速 (540P·24帧)**，降画质时逻辑窗口尺寸与触控坐标零偏移。
  - macOS、Windows 与 Android 双模式被控端全面支持动态画质下调、HEVC 优先编码与拥塞阶梯降级；Android 被控卡片同步新增「被控传输画质」快捷调节与高刷屏 `KEY_MAX_FPS_TO_ENCODER` 限帧保护。
- **消除弱网队列积压与中端芯片软解回退**：
  - `openuu-core` 视频发送层引入实时非阻塞丢帧与同窗口依赖帧抑制，拥塞时通过新 IDR + `stream.reset_zero()` 瞬时恢复，彻底告别旧帧排队延迟。
  - 优化 Android `VideoDecoderSurface` 与 iOS `IOSVideoDisplayRenderer` 有界待渲染队列合并机制，并修复 Retina 逻辑包头导致部分 Android 芯片误退回慢速软件解码的问题。

### 🐛 稳定性修复与中转线路优化
- **修复 macOS 被控端硬件编码器（VideoToolbox）偶发闪退问题**：
  - 将 `ScreenCaptureEngine` 的 `VTCompressionSession` 编码回调从裸指针 `Unmanaged.passUnretained` C 回调迁移为安全的 `[weak self]` closure 回调（`outputHandler`），彻底消除窗口关闭或编码器重建时在途异步回调触发 `EXC_BAD_ACCESS`（`vtOutputCallback`）悬空指针崩溃的隐患。
  - 将 `stopCapture()` 中的编码器销毁统一串行化至 `captureQueue`，并补充 `deinit` 兜底释放，消除停止采集与帧编码提交之间的并发竞态。
- **已优化中转线路**：
  - 优化远程中转链路传输稳定性与连接表现，提升跨网中继场景下的远控流畅度。

---

## [v0.7.7] - 2026-11-25

### ✨ 体验优化与关键问题修复：全端键鼠输入、精准关窗与输入法气泡隐藏
- **修复 Mac 小键盘回车及全平台扩展键盘 / 外接鼠标输入问题**：
  - 修复 macOS 远控窗口与本机连接界面中小键盘回车（`kVK_ANSI_KeypadEnter = 76`）无效的问题，统一标准化为跨平台回车事件（含 `Shift + 小键盘回车` 换行、`⌘/⌃ + 小键盘回车` 发送），并补齐密码框、端口框与设备编辑弹窗的回车提交。
  - 支持 `⌘/⌃ + 小键盘 +/-/=/0~9` 缩放与切换标签页，补齐妙控扩展键盘 `clear`、`F13`–`F19`、`Forward Delete`、`Home/End`、`PageUp/PageDown` 直通，以及 macOS 远控窗口外接鼠标**中键点击/拖拽**与**右键拖拽**转发。
  - 修复 Windows 被控端接收 `⌘ + 回车 / +/- / [/] / / / ←/→/⌫` 时丢失 `Ctrl` 修饰符的问题，并补齐 Windows、iOS（妙控键盘/蓝牙键盘）与 Android 外接物理键盘的小键盘与功能键映射。
- **彻底修复点击「关对端窗」或按 `⌘W` 偶尔误关微信主窗口的问题**：
  - 点击顶部胶囊「关对端窗」或移动端关闭窗口标签时，优先通过 `_AXUIElementGetWindow` 直接触发目标窗口自身的原生关闭按钮（`kAXCloseButtonAttribute`），无需抢夺前台焦点且 `100%` 绑定当前子窗口，绝不误伤微信主窗口。
  - 修复静默模式下键盘按 `⌘W`、方向键翻图及中文输入未同步应用内子窗口焦点的问题；当无边框预览层无法获取 `AXFocused` 焦点时严禁回落 `⌘W` 至主窗口，自动改用 `Esc` 安全关闭预览层。
- **隐藏 macOS 远控窗口上的圆形输入法切换浮动框**：
  - 适配 macOS 14+ `NSTextInputClient.preferredTextAccessoryPlacement = .invisible`，消除在微信等远控窗口点击会话或切换输入法时弹出的系统圆形「中/A」胶囊气泡，同时完整保留中文拼音候选词条并锚定点击位置；整屏桌面模式同步过滤被控端输入法 HUD 浮层。
- **多窗口焦点切换与首帧同步稳定性加固**：
  - 优化 macOS 触控板轻点激活远控窗口判定、Dock 代理退出时的窗口焦点保持，以及 `FastVideoRouter` 新开/唤醒子窗口的首帧尺寸同步闭环。

---

## [v0.7.6] - 2026-11-24

### ✨ 体验优化与问题修复：Android「多窗口增强模式」虚拟窗口分辨率与字号比例修复
- **修复多窗口增强模式下虚拟窗口文字与界面内容过大的问题**：
  - 修复此前创建独立虚拟屏幕（`VirtualDisplay`）时将高分屏手机物理高 `DPI`（如 `480–560 dpi`）直接套用在缩放分辨率上导致视口仅有约 `210–240 dp`、文字与控件被放大近两倍的问题。
  - 全新校准桌面 Retina 独立应用虚拟窗口默认几何参数（`832×1536` 2x 高清编码 · `416×768 pt` 桌面窗口 · `268 dpi` 约 `496×917 dp` 视口），使微信、浏览器等应用在电脑屏幕上的字号与原生桌面软件（约 `13 pt`）自然对齐且清晰锐利。
- **动态拖拽缩放等比高清重编码 & 三档显示比例实时调节**：
  - 修复在电脑端拖拽调整虚拟窗口大小时的宽高比计算逻辑，并提升硬件编码长边上限至 `2240 px`（低端芯片自动逐级回退 `1920 / 1600 px` 且同步等比换算 `DPI`），拉大窗口即可展现更多内容而不放大字号。
  - 安卓端被控卡片新增 **「虚拟窗口显示比例：紧凑 / 标准 / 偏大」** 一键切换，无需重连即可实时更新已打开虚拟窗口的显示密度；升级安装后支持自动热替换旧版后台多窗口守护进程。

---

## [v0.7.5] - 2026-11-24

### 🐛 关键问题修复：Android「多窗口增强模式」触控点击与滚轮修复
- **修复 Android 14 / 15 多窗口增强模式下画面正常但无法远程点击的问题**：
  - 适配 Android 14 / 15 (`API 34+`) 系统底层输入管理器迁移至 `InputManagerGlobal.getInstance()` 的框架变更（兼容 `Context.INPUT_SERVICE`、旧版 `InputManager` 与 `IInputManager` Binder 四重通道），恢复独立虚拟屏幕（`VirtualDisplay`）按 `displayId` 精准注入左键点击、拖拽、右键返回、中键主页、滚轮滑动与键盘快捷键。
  - 优化 Windows 鼠标滚轮离散刻度与 macOS 触控板连续滚动在独立虚拟屏幕上的滚动幅度，并实时对齐虚拟屏幕横竖屏实际尺寸。
- **国产机型权限拦截自动无障碍多屏兜底与热升级**：
  - 针对小米 HyperOS / MIUI 未开启「USB 调试（安全设置）」或 ColorOS 未开启「禁止权限监控」拦截模拟输入的场景，支持自动无缝回退至 Android 11+ 多屏无障碍手势（`GestureDescription.Builder.setDisplayId`），并在卡片内给出对应机型一键指引。
  - 新增 `OpenUUPrivServer` 版本号校验与旧版内存守护进程自动热替换，覆盖安装新版本后无需重启手机即可自动升级后台多窗口引擎。

---

## [v0.7.4] - 2026-11-24

### ✨ 重磅升级：Android 被控端支持「双模式」与多窗口并发引擎
- **内置「多窗口增强模式」（Android 11+ 本机无线调试一键配对 / Root）**：
  - **零外部依赖**：基于 `openuu-core` 内置原生无线调试协议（SPAKE2 配对 + TLS 1.3 加密通道 + mDNS 端口自动发现 + 通知栏直接输入 6 位配对码），无需安装第三方辅助工具、无需连接电脑数据线，激活一次在手机重启前持续生效。
  - **真·多应用多独立窗口并发推流**：通过内置 `OpenUUPrivServer` 为每个打开的手机 App 创建独立虚拟屏幕（`VirtualDisplay`）与独立硬件 H.264 编码流，可在 Mac / Windows 电脑桌面上像操作本地软件一样**同时并排打开并操控多个安卓应用窗口**，互不遮挡手机主屏，且无需弹出录屏与无障碍授权框。
  - **原生适配微信双开 / 应用分身直达**：自动枚举本机全部用户空间与分身空间（如主空间 `@0` 与分身空间 `@999` / Work / Clone），在应用启动器中独立展示「微信」与「微信 (分身)」，点击即直达对应虚拟窗口，彻底告别「要打开哪个应用」系统选择弹窗。
  - **按窗口精准触控、滚轮与中文直输**：支持按独立 `displayId` 注入触控点击拖拽、滚轮滑动、快捷键与中文/Emoji 文本上屏，并支持随远端窗口尺寸动态调整虚拟屏幕分辨率。
- **「基础整屏模式」体验修复与优化**：
  - **自动锁定「整个屏幕」投放**：在 Android 14 / 15 系统录屏授权弹窗中自动指定 `MediaProjectionConfig.createConfigForDefaultDisplay()`，避免误选系统默认的「单个应用」导致无法切屏。
  - **精简基础模式应用列表**：基础整屏模式下仅展示「整台手机屏幕」入口，彻底消除无权限后台拉起第三方 App 失败或触发多开选择框的问题。

---

## [v0.7.3] - 2026-11-24

### ✨ 重磅新功能：Android 端正式支持作为「被控端」
- **安卓手机 / 平板免 Root 真远控被控上线**：
  - **双向角色全打通**：Android 端现同时支持「控制端」与「被控端」，可在 Mac、Windows、iPhone / iPad 或另一台安卓设备的桌面上直接拉出独立的安卓手机窗口同屏操控（手机横竖屏旋转时自动同步更新远端窗口比例）。
  - **零拷贝硬件编码与系统内录同步**：基于 `MediaProjection` + `VirtualDisplay` + `MediaCodec` 硬件编码低延迟 H.264 画面（完整适配 Android 14 / 15 单实例 `VirtualDisplay` 与 `mediaProjection` 前台保活通知，通知栏支持一键停止被控），并在 Android 10+ 支持同步传输手机系统内部媒体/游戏声音（48kHz 立体声 AAC-LC）与被控静音自动恢复。
  - **免 Root 无障碍触控、滚轮与中文打字**：开启「OpenUU 远程触控服务」后，鼠标左键点击、长按、连续拖拽、滚轮上下滑动、右键返回（`Esc` / `⌘W`）、中键回桌面（`⌘H` / `Home`）、多任务（`⌘Tab`）以及本地中文输入法直接打字上屏全套可用；不开启无障碍也可直接高清投屏共享画面。
  - **手机应用直达、双向剪贴板与文件直传**：控制端连接安卓手机后可直接浏览并一键拉起手机已安装 App，支持双向文本剪贴板同步，向手机窗口拖入的文件自动保存至手机 `Downloads/OpenUU` 目录。

---

## [v0.7.2] - 2026-11-24

### 🐛 关键问题修复与多窗口采集增强
- **修复被控机打开微信图片 / 链接 / 视频号子窗口不可见且控制端不弹窗的问题**：
  - **彻底清理残留虚拟副屏与历史离屏窗口**：点击「一键移回主屏」、停止共享或断开远程会话时自动销毁 `CGVirtualDisplay` 虚拟副屏，并将归位扫描范围扩展至 `WeChatAppEx` 及完整 `ppid` 子进程树；当被控机主窗口处于 macOS 全屏留在物理屏时，不再将新打开的子窗口抢移到虚拟副屏。
  - **8 层 `ppid` 子进程树窗口识别（与音频流完全对齐）**：macOS 与 Windows 窗口采集器同步支持 8 层父子进程树（`sysctl KERN_PROC_ALL` / `CreateToolhelp32Snapshot`）自动归属，确保微信内置浏览器、视频号、小程序及独立渲染子进程（`WeChatAppEx` / `WeixinAppEx` / `RadiumWMPF` / `WeChatPlayer`）声音与画面同步弹出，不再出现「有声音无窗口」。
  - **离屏与跨全屏空间（Spaces）窗口自动浮现 + 静态图片首帧兜底**：主屏模式下自动检测并拉回落在物理屏幕外的子窗口，跨桌面空间新开窗口自动激活前置并开启跨空间采集；新增 `140ms` 静态画面首帧 IDR 关键帧截图兜底，解决纯静态图片查看器打开后不推帧导致控制端不弹窗的问题。
  - **Windows 无边框预览窗识别优化**：修复无标题 `WS_POPUP` 大尺寸窗口（如微信图片查看器）被误判为临时菜单浮层的问题，以及跨子进程「关投屏」后同窗口二次打开的唤醒检测。
- **修复 macOS 点击程序坞（Dock）OpenUU 图标未打开主面板的问题**：
  - 将全局状态 `AppState` 提升至应用根部并切换为单实例主面板窗口（关闭主面板不会丢失已连接的远程会话与被控监听，支持 `⌘0` 随时呼出）。
  - 精准区分点击 Dock 的 **OpenUU 主图标**与点击**远程应用窗口 / 远程应用 Dock 图标**：无论主面板处于已关闭、最小化还是被远程窗口遮挡状态，点击 OpenUU 图标均立即恢复并置顶主控制面板。
- **修复 macOS 应用内「一键更新」安装后未自动退出重启的问题**：
  - 替换安装前主动卸载模态更新弹窗（修复 macOS AppKit 在挂载 `.sheet` 模态表单时静默拦截 `NSApp.terminate` 导致旧进程滞留内存的问题），配合独立 `nohup` 原子替换脚本与进程退出兜底，更新完成后自动拉起全新版本进程。

---

## [v0.7.1] - 2026-11-24

### ✨ 体验升级与关键问题修复
- **跨机大文件流式拖出（快慢自动分流 + 占位异步接收 + 实时进度条）**：
  - QUIC 文件流首包即刻通知控制端元数据，小文件 / 局域网秒传直接交出真实文件，松手即用。
  - 大文件或跨网传输时，鼠标移至窗口边框 `0ms` 立即接管本机拖拽（macOS & Windows 双端对齐）；松手放入桌面或访达/资源管理器任意目录后立即生成 `文件名.downloading` 占位文件（内置位置追踪，不阻塞系统与远控操作），屏幕右上角同步展示非抢焦点的实时传输进度条（百分比、速率、一键取消），传输 `100%` 后原子替换为正式文件。
  - 修复拖拽文件至窗口边缘时误触发远端微信白色投递面板/预览窗、自拖出回环遮罩、窗口内松手误覆盖本地剪贴板，以及被控端采集系统拖拽层（macOS `kCGDraggingWindowLevel` / Windows `SysDragImage`）浮窗的问题。
- **彻底修复双向剪贴板图片死循环复制**：
  - 引入跨平台统一解码像素级指纹（`64×64` 5-bit sRGB + 原始尺寸）与文件内容 SHA-256（替代文件名哈希）及 64 条环形已见指纹池。
  - 完美兼容 Clipbara、Maccy、Paste、uTools、Snipaste 等第三方剪贴板历史工具将图片改写为带毫秒时间戳的临时文件（如 `mac_<timestamp>.png`）或跨 Mac / Windows 重编码的场景，写入剪贴板前严格拦截回声，彻底杜绝重复复制死循环。
- **修复多窗口主窗口选举与 macOS 程序坞（Dock）重复图标**：
  - 修复被控端主窗口优选与旧窗口关闭后主窗口重选逻辑，以及 macOS 控制端未做主窗口兜底选举导致同一远端应用窗口（如微信）在 Dock 同时出现两个图标的问题；点击应用图标精准置顶主窗口，与小程序等独立子窗口图标互不干扰。
- **全端画面字体清晰度与 Windows 安装升级稳定性优化**：
  - 优化 Windows、macOS 与 iOS 远程桌面及单应用窗口在非整数缩放与高分屏下的文字锐利度（1:1 原生物理像素直出 + 定点数盒式面积积分抗锯齿缩放 + H.264 High Profile）。
  - 修复 Windows 主显示器 DPI 识别、`.NET 8` DPI 配置告警以及安装包覆盖升级时旧进程退出接管逻辑，统一无边框现代更新弹窗体验。
- **四端更新弹窗新增原生 Markdown 富文本阅读渲染**：
  - macOS、Windows、iOS、Android 应用内「更新内容」全面支持各级标题、加粗/斜体、行内代码胶囊、代码块（macOS 支持一键复制命令）、引用提示卡、多级列表与表格排版。

---

## [v0.7.0] - 2026-11-23

### ✨ 新增功能
- **应用内自动检查更新与一键升级**：
  - 支持「打开时与每天自动检查 / 每天检查一次 / 仅手动检查」三种更新策略。
  - 支持在应用内直接查看新版本更新日志（Release Notes）与安装包体积。
  - **macOS 一键无感更新**：自动下载 `.dmg`、静默挂载替换 `OpenUU.app`、自动清除下载隔离标记（免手动敲 `xattr -cr`）并重启新版。
  - **Windows 一键便携更新**：自动下载 `.zip`、后台解压覆盖当前目录并自动重启新版。
  - **Android 一键下载安装**：应用内带进度条下载 `.apk` 并自动调起系统安装器；**iOS** 支持一键拉起 `.ipa` 下载或 SideStore / AltStore 安装。
  - 官方寻址服务端（Cloudflare Worker）新增 `/v1/latest-release` 边缘缓存代理接口（自建寻址服未开启时自动回退 GitHub Releases API），解决国内直连 GitHub API 偶发限流或超时问题。
- **全链路实时连接步骤提示与秒级取消**：
  - 在 Rust 核心层与四端 UI（macOS / Windows / iOS / Android）实时展示当前连接所处阶段（局域网 mDNS 直连、寻址服校验、同网段单播探测、本机 NAT 映射初始化、P2P 打洞分段计时、加密中继兜底、密码与证书校验）及等待秒数，支持在途一键秒级取消。
- **访问密码默认隐私保护**：
  - 四端（macOS / Windows / iOS / Android）被控端本机访问密码与控制端连接密码输入框默认以 `••••••` 掩码隐藏，防止投屏、录屏或旁人窥屏泄露，点击右侧「小眼睛」图标才临时显示明文。
- **全仓统一版本号维护工具**：新增根目录 `VERSION` 与 `./scripts/bump-version.sh`，一条命令同步更新 Rust、macOS、Windows、Android、iOS 与官网静态页版本号。

### 🚀 连接与打洞成功率大幅提升
- **内置多节点并发 RFC 5389 STUN 预探测**：启动 `iroh` 前并发向国内低延迟 STUN 节点（小米/腾讯/B站/Cloudflare）探测公网 IPv4:Port 映射与对称型 NAT 特征，直接注入候选直连地址，使无公网 IPv6 的常规家宽（Cone NAT）跨网 P2P 直连率大幅提升。
- **自动规避 Cloudflare Tunnel 无效 UDP 探测**：自动识别无 UDP `7842` QAD 能力的 Cloudflare 中继节点，消除每次重连白等数秒探测超时的问题。
- **客户端后台预热 + 被控端固定端口与公网 IP 轮换自愈**：消除首次点击连接时的冷启动打洞竞态；被控端自动监听网络切换并定期检测宽带 PPPoE 公网 IP 变化。
- **新增 Layer 1.5 同网段单播直连**：在禁用了 mDNS 多播的企业/校园网 Wi-Fi 下，仍可通过设备码走内网单播 `<2ms` 极速直连。

- **Windows 一键升级支持安装版与便携版**：自动识别当前为标准安装版（`Setup.exe` 静默升级重启）或便携版（`.zip` 覆盖重启）。

---

## [v0.6.2] - 2026-11-23

- **Windows 默认管理员提权稳连与跨权限窗口操控**：默认请求管理员权限并增强子窗口捕获与输入注入稳定性。
- **Electron / 通用宿主真实应用识别与高清图标**：自动识别真实应用名、独立应用 ID 与 `256×256` 高清图标。
- **Windows 客户端全局现代圆角 UI 升级**：无箭头胶囊滚动条、圆角开关、深色日志终端与无边框圆角弹窗。

## [v0.6.1] - 2026-11-22

- 新增 Windows 标准安装程序（`OpenUU-*-Windows-x64-Setup.exe`，Inno Setup）与 Windows 被控端开启前防电信网络诈骗安全警示弹窗（3 秒强制倒计时）。

## [v0.6.0] - 2026-11-21

- 首版四端全平台协同发布（macOS 控制端 & 被控端、Windows 控制端 & 被控端、iOS / iPadOS 控制端、Android 控制端），支持独家「单应用无缝窗口」模式、整屏远程桌面、48kHz 远端音频同步与跨机双向剪贴板。
