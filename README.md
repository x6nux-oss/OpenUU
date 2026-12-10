<p align="center">
  <img src="./apps/macos/Resources/BrandMark.png" width="92" alt="OpenUU Logo" />
</p>

<h1 align="center">OpenUU</h1>

<p align="center">
  <b>English</b> · <a href="./README.zh-CN.md">简体中文</a> · <a href="https://openuu.1kb.ren">Website</a>
</p>

> **Third-party fork.** `x6nux-oss/OpenUU` publishes its own desktop builds and update channels. The hosted website and web client linked here belong to the upstream OpenUU project.

<p align="center">
  <b>Free, open-source remote desktop that can put a single app from another computer on your screen as a real window.</b>
</p>

<p align="center">
  <a href="https://github.com/x6nux-oss/OpenUU/releases/latest"><img src="https://img.shields.io/github/v/release/x6nux-oss/OpenUU?style=flat-square&color=18181b&label=Release" alt="Latest Release" /></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-3f3f46?style=flat-square" alt="MIT License" /></a>
  <a href="https://github.com/x6nux-oss/OpenUU/stargazers"><img src="https://img.shields.io/github/stars/x6nux-oss/OpenUU?style=flat-square&color=18181b" alt="GitHub Stars" /></a>
</p>

<p align="center">
  <b><a href="https://github.com/x6nux-oss/OpenUU/releases">Download</a></b> ·
  <b><a href="https://openuu.1kb.ren/web/">Open in Browser →</a></b> ·
  <a href="#single-app-window-mode">Single-App Windows</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#platforms-and-download">Platforms</a> ·
  <a href="#browser-web-client">Web Client</a> ·
  <a href="#key-features">Features</a> ·
  <a href="#self-hosting">Self-Hosting</a> ·
  <a href="#build-from-source">Build</a>
</p>

<br />

<p align="center">
  <img src="./docs/images/single-window-en.png" alt="OpenUU Single-App Window Mode: remote apps from other machines sitting next to local windows" width="100%" />
</p>

---

## Single-App Window Mode

Most remote desktop tools show the other computer's entire screen inside one window. You get a second menu bar, a second Dock or taskbar, text scaled down to fit, and a box you have to click into before you can find the app you came for.

OpenUU can stream one app window instead. It opens on your desktop next to your local apps, at its real size, and behaves like any other window. When you need the whole screen, Full Desktop is one click away.

| | Traditional remote desktop | OpenUU Single-App Window |
| :--- | :--- | :--- |
| **What you see** | The whole remote screen, scaled into one box | Only the windows you opened, at real size |
| **Switching apps** | Click into the box, then find the app inside it | Each app has its own Dock or taskbar icon; `Cmd+Tab` goes straight to it |
| **Several machines** | One remote screen per viewer window | Windows from several Macs, PCs and Android devices on one display |
| **In a browser** | Everything stays inside one tab | Each app pops out into its own OS window, or stays on top in PiP |

What that looks like day to day:

- **Only the window you need.** Pull a single app from a Mac, Windows PC or Android device and put it next to your local apps.
- **macOS: its own Dock icon.** Each remote app appears in `Cmd+Tab` and Mission Control, shows unread badges, and opens when you click its notification.
- **Windows: its own taskbar button.** Each remote app gets a separate `AppUserModelID`, so Windows doesn't group it under OpenUU.
- **Browser: pop-out and PiP.** In the [Web Client](https://openuu.1kb.ren/web/), any app pops out into a standalone OS window sized 1:1 to the remote window, or stays on top in Picture-in-Picture.
- **Resize and type as if it were local.** A single-app window opens at the remote app's logical size, within the controller's available screen space. Drag an edge on the controller to resize the actual remote app. Later changes on the host update the picture while the local window keeps its size. You type with your local IME. Desktop controllers position its candidate window at the remote text caret when the app exposes caret coordinates, with the last click as a fallback.
- **Clipboard and files cross machines.** Text and images sync both ways, and you can drag a file from Finder on your office Mac straight into a chat app on your home Mac.
- **Per-app audio.** 48 kHz stereo from just that app, with optional automatic host mute.
- **Several hosts side by side.** Connect to multiple Macs, Windows PCs and Android devices at once, including multi-window Android apps, and arrange all of their windows on one display.

---

## Quick Start

1. **Turn on Host Mode on the device you want to control** (Mac, Windows PC or Android device). On macOS, grant **Screen Recording** and **Accessibility** the first time; Windows needs no setup.
2. **Connect from a controller.** Use the native OpenUU app (Mac, Windows, iOS or Android), or open [openuu.1kb.ren/web](https://openuu.1kb.ren/web/) in a browser. The controller needs nothing installed; the host still needs OpenUU.
   - **Same LAN**: pick the discovered device and enter its access password.
   - **Over the internet**: enter the host's 9-digit device code and password, or paste its `openuu://` connection ticket.
3. **Open a single app window or the full desktop.** Trusted devices reconnect without asking for the password again.

<details>
<summary><b>Touch gestures on iOS and Android</b></summary>

<br />

| Gesture | Action |
| :--- | :--- |
| **Tap / double-tap** | Left-click / double-click |
| **Long-press until the haptic, then drag** | Left-button drag (move windows, select text, drag files; works while zoomed) |
| **Long-press and release / two-finger tap** | Right-click |
| **Two-finger pinch** | Zoom `1.0×` – `5.0×` and pan |
| **Two-finger vertical drag** | Scroll |
| **Three-finger tap** | Show or hide the keyboard and shortcut bar |
| **Three-finger vertical swipe** | Show or hide the floating quick-action pill |

</details>

---

## Platforms and Download

Fork builds are on [**GitHub Releases**](https://github.com/x6nux-oss/OpenUU/releases), each with `SHA256SUMS.txt`. Automated releases include macOS ARM64 and Windows x64 packages. The browser client needs no download.

| Platform | Role | Package / Link | Requirements |
| :--- | :--- | :--- | :--- |
| **macOS (Apple Silicon)** | Client & Host | `OpenUU-*-macOS-arm64.dmg` | macOS 14.0+; Single-App Window, Full Desktop, Launch at Login & auto-start Host |
| **Windows (x64)** | Client & Host | `OpenUU-*-Windows-x64-Setup.exe` (installer)<br />`OpenUU-*-Windows-x64.zip` (portable) | Windows 10 / 11 64-bit; optional `SYSTEM` background service for lock-screen unlock & UAC, plus launch-at-startup & auto-start Host in both service and portable modes |
| **Android** | Client & Host | `OpenUU-*-Android-arm64.apk` | Android 8.0+ (`arm64-v8a`); host offers Basic (full screen) and Multi-Window (per-app) modes |
| **iOS / iPadOS** | Client | `OpenUU-*-iOS-unsigned.ipa` | iOS 17.0+; unsigned IPA for sideloading |
| **Web Browser** | Client | [openuu.1kb.ren/web](https://openuu.1kb.ren/web/)<br />`OpenUU-*-Web-Client.zip` (self-host) | Chrome / Edge / Safari 26+ / Firefox; Chrome / Edge 116+ for PiP and PWA. The host must run OpenUU. |

> **First-launch security prompts.** OpenUU isn't signed with a paid Apple Developer or Microsoft EV certificate yet, so your OS may warn you the first time you open it. The source is all here: you can [build it yourself](#build-from-source), or use the [Web Client](https://openuu.1kb.ren/web/) as a controller without downloading a binary at all.

<details>
<summary><b>Windows: SmartScreen ("Windows protected your PC")</b></summary>

<br />

Run `OpenUU-*-Windows-x64-Setup.exe`, or extract the `.zip` and launch `OpenUU.exe`. If SmartScreen appears, click **More info** → **Run anyway**. No extra runtime is needed. Host Mode runs elevated to capture and control admin apps, and can install an optional **Windows Background Service (`SYSTEM`)** (during Setup or in **Settings**) for unattended boot auto-start, `Win+L` lock-screen password entry, and UAC secure desktop prompts.

</details>

<details>
<summary><b>macOS: "App is damaged" or "unidentified developer"</b></summary>

<br />

Open the `.dmg`, drag **OpenUU.app** into `Applications`, then clear the quarantine flag:

```bash
xattr -cr /Applications/OpenUU.app
```

Or open **System Settings → Privacy & Security** and click **Open Anyway**. The first time you enable Host Mode, grant **Screen Recording** and **Accessibility**. You can also enable **Launch at Login** and **Auto-Start Host Mode on Launch** in **Settings** for unattended remote access.

</details>

<details>
<summary><b>Android: "Install unknown apps"</b></summary>

<br />

The APK comes from GitHub Releases rather than an app store, so allow installing unknown apps when Android asks.

</details>

<details>
<summary><b>iOS / iPadOS: sideloading the unsigned IPA</b></summary>

<br />

Install `OpenUU-*-iOS-unsigned.ipa` with **AltStore**, **SideStore**, **Sideloadly** or **TrollStore**, or deploy from Xcode. With a free Apple ID, trust the developer profile under **Settings → General → VPN & Device Management** and re-sign every 7 days (TrollStore installs don't expire).

</details>

---

## Browser Web Client

<p align="center">
  <img src="./docs/images/web-client-en.png" alt="OpenUU Browser Web Client with a WebRTC P2P session and a popped-out app window" width="100%" />
</p>

- **Nothing to install on the controller.** Open [openuu.1kb.ren/web](https://openuu.1kb.ren/web/) on a borrowed laptop, a locked-down work machine, Linux, ChromeOS or an Intel Mac. Close the tab to disconnect. The computer you connect to still runs the native OpenUU host.
- **Direct WebRTC P2P.** The browser authenticates through the existing signaling and relay nodes, then moves video and input to a direct WebRTC UDP connection on LAN, IPv6 and most home broadband, using no relay bandwidth. Behind double symmetric NAT it stays on the encrypted relay.
- **Pop-out windows, PiP and PWA.** Detach any app or the Full Desktop into its own OS window matched to the remote size, with live drag-to-resize. Pin one on top with Document Picture-in-Picture (Chrome / Edge 116+), or install the client as a PWA to drop the address bar.
- **Hardware decoding and full input.** WebCodecs H.264 and HEVC (falls back to H.264 automatically), stereo audio with host mute, CJK IME input, clipboard sync, drag-and-drop file transfer, and a shortcut bar (`⌘W`, `⌘C`, `⌘V`, `⌘Tab`, `⌘Space`, `Esc`).
- **Experimental AI upscaling.** Enable **Enhancement → AI Upscale** in the web workbench for local single-frame 2× inference on compatible WebGL 2 GPUs. It applies to low-resolution video enlarged on a HiDPI display and displays the original frame whenever enhancement is unavailable or busy. The workbench is the first supported surface.

---

## Key Features

- **60 FPS hardware video and remote audio.** H.264 / HEVC hardware encode and decode up to **60 FPS**, with no paid tiers. 48 kHz stereo audio without a virtual audio driver.
- **Direct Connection Racing.** Hosts on the same LAN are discovered automatically. Over the internet OpenUU races **LAN QUIC → public IPv6 / port-forward → P2P NAT traversal (WebRTC P2P in the browser) → encrypted relay**. It reads LAN addresses straight from the OS network interfaces, so a TUN/VPN proxy such as Clash or Surge doesn't hide them.
- **Phone and tablet controls.** Context menus and popups render in place even in Single-App Window Mode. New child windows get focus automatically, and a landscape tab bar lets you switch between them (`×` closes only that remote window). Fit / Fill, direct touch or virtual trackpad, `1×–5×` pinch zoom, and photo/file sending.
- **Cross-OS shortcuts.** `Ctrl` and `⌘ Command` map automatically between macOS and Windows.
- **macOS virtual display resolution.** 1K, 2K and 4K presets use their native pixel resolution. The separate **4K HiDPI** model provides fixed `3840×2160` pixels and a native macOS `1920×1080` logical desktop. Mode changes take effect during Host Mode. Single windows on this display retain native backing pixels for encoding; display zoom and input mapping use logical coordinates. Quality and network limits can reduce the encoded resolution with Lanczos filtering.
- **Desktop streaming controls.** On macOS and Windows hosts, set the maximum video quality and a frame rate limit of up to 120 FPS or Unlimited in **Security & Quality**. Enter a bitrate cap of 1–120 Mbps or `0` for Auto. Actual bitrate and frame rate depend on the capture source, encoder, quality preset and connection. Controllers start on Auto and can switch quality in the active session.
- **Five desktop video codecs.** macOS and Windows hosts and controllers support H.264, H.265/HEVC, VP8, VP9 and AV1. Switch between mutually supported codecs during a session. VP9 and AV1 offer **True Color (4:4:4)**; VP8 uses 4:2:0. Software encoding consumes CPU and may lower frame rates. Missing or failing codecs fall back to a compatible format. Older clients keep their negotiated formats.
- **Adaptive streaming and HiDPI capture.** Per-window send backlog and receiver feedback adjust bitrate, frame rate and resolution, with bounded static-image refresh. Normal windows and desktops are captured in BGRA before resizing or chroma conversion. Single windows on the **4K HiDPI** virtual display and windows using **Original** quality retain native pixels: a `1202×750 pt` Retina window can encode at `2404×1500`. Other single windows can use HiDPI supersampling with Lanczos downsampling to logical size. Full desktop **Original** quality and LAN **Auto** preserve native HiDPI pixels, up to 3840×2160 on the 4K HiDPI virtual display; lower quality and network limits still apply. Reduced desktop previews use filtered RGB scaling before encoding to preserve edges and colored text.
- **Video stats.** The macOS and Windows controllers show FPS, bitrate, codec, resolution, and decode time on one line. Choose any of six positions along the top or bottom edge in **Security & Quality**.
- **AI upscaling.** Enable **AI Upscaling** in the desktop remote-window menu or the mobile session's quality settings. It runs locally on low-resolution video at up to 1280×720 when the display needs enlargement. The controller uses original frames whenever enhancement is unavailable or too slow.
- **Remote window toolbar.** Move the pointer to the window edge to open the toolbar. It includes view-only mode, screenshots, recording, local zoom and sizing, keyboard shortcuts, mouse settings, and per-session clipboard sync. The macOS and Windows controllers can copy a screenshot, send a remote shortcut, or select multiple files to send to the remote window.
- **Custom zoom for single windows.** The controller keeps its window size and requests a remote size based on the selected zoom. If the remote window cannot reach that size, the controller resizes to match the actual remote size at the selected zoom and fills its content area. Zoom settings are saved per remote device and app.
- **In-window popovers.** Windows and macOS controllers display attached remote menus and popovers over the parent window. The overlays follow the parent zoom and receive pointer input at their displayed position.
- **Local text composition.** Windows and macOS controllers show uncommitted IME text near the mapped remote caret, falling back to the last click position. Only committed text is sent to the host.
- **Desktop session controls.** In full desktop view, choose a monitor and one of its supported display modes or view all monitors. A macOS host opens a window for each monitor. A Windows host sends one combined desktop. The toolbar offers codec selection, chat, voice calls, lock and restart, local input blocking, and privacy mode according to the host’s capabilities. macOS hosts can create a virtual display for the session. Switching control direction requires Host Mode on the original controller and a separately authenticated reverse connection. Windows service mode hands the request to the connected OpenUU desktop app for password confirmation and uses a separate controller connection.
- **10 languages and three update channels.** The four native clients and the website speak Simplified Chinese, Traditional Chinese, English, Japanese, Korean, German, Spanish, French, Portuguese (Brazil) and Russian, switchable without a restart. The Web Client is in Simplified Chinese and English. Pick **Stable**, **Beta** or **Dev** in Settings.
- **End-to-end security.** TLS 1.3 with Ed25519 channel-bound authentication, a zero-knowledge PIN proof (WebRTC DTLS in the browser), lockout after repeated wrong passwords, trusted-device lists, and optional virtual display isolation.

---

## Self-Hosting

OpenUU works over the internet with the default public nodes. To run your own signaling and relay servers, pick one of two setups:

1. **Cloudflare Workers + D1**: serverless, fits in Cloudflare's free tier. See [`deploy/cloudflare-worker/README.md`](./deploy/cloudflare-worker/README.md).
2. **Docker Compose on a VPS**: runs on a 1 vCPU / 1 GB server. See [`deploy/README.md`](./deploy/README.md).

The desktop app's **Network & Logs** tab has a built-in AI deployment prompt you can paste into Claude Code, Cursor or Antigravity to walk through the setup.

---

## FAQ

- **Does the remote computer need OpenUU if I use the Web Client?**
  Yes. The Web Client is only a controller. The Mac, Windows PC or Android device you connect to must run OpenUU with Host Mode on (v0.8.0+ for the direct WebRTC P2P upgrade).
- **Can I stream single apps from an Android host?**
  Yes, in the host's Multi-Window mode, which streams each app as its own window. Basic mode streams the full screen.
- **I'm on Linux, ChromeOS or an Intel Mac. What can I use?**
  The [Web Client](https://openuu.1kb.ren/web/) as a controller. Native macOS builds currently target Apple Silicon (`arm64`); Intel Mac and Linux desktop builds are tracked in Issues.
- **My LAN session falls back to the relay when Clash / Surge TUN mode is on.**
  Update both host and client to **v0.8.0+**, which reads physical network interfaces directly instead of relying on the TUN default route. On macOS, also allow OpenUU under **Local Network**.
- **How do I switch update channels?**
  In a fork client, open **Settings → Updates → Update Channel** and select **Stable (Recommended)**, **Beta**, or **Dev**. The updater checks releases in `x6nux-oss/OpenUU` for your platform.

---

## Build from Source

The transport and protocol core is shared Rust (`openuu-core`); each platform has a native UI and hardware media pipeline on top.

The **Fast Desktop Build** workflow runs for pull requests targeting `main` and on manual dispatch. GitHub Releases reuse its macOS ARM64 and Windows x64 builds and Rust compiler cache.

| Channel | Trigger | Retention |
| --- | --- | --- |
| Stable | Push a `vX.Y.Z` tag | All stable releases |
| Beta | Push a `vX.Y.Z-pre.N` tag | 10 highest Beta versions by SemVer, including legacy `-exp.N` releases |
| Dev | Push commits to any branch. CI creates `dev-YYYYMMDDHHMMSS` using UTC | Latest five Dev releases |

Tagged builds check out the tagged commit and set the package version from that tag. Release notes use the matching bilingual `CHANGELOG.md` entry when available and a bilingual commit summary otherwise. Dev and Beta are GitHub prereleases.

To help preserve macOS Screen Recording and Accessibility permissions across updates, sign every release with the same code-signing identity. In the repository's **Settings → Secrets and variables → Actions**, set `MACOS_SIGNING_CERTIFICATE` to the base64-encoded `.p12` containing the certificate and private key, and `MACOS_SIGNING_PASSWORD` to its export password. A Developer ID Application certificate or a self-signed code-signing certificate can be used; self-signed builds are not notarized, and permission continuity must be tested on the target Mac. Without these secrets, the GitHub-hosted runner produces ad-hoc signed builds that can require authorization again after each update. Switching signing identities can require granting permissions again.

<details>
<summary><b>Prerequisites, build commands and repository layout</b></summary>

### Prerequisites
- **All platforms**: Rust toolchain (`rustup` / `cargo`)
- **macOS / iOS**: Xcode 15+ (Swift toolchain and iOS SDK)
- **Windows**: .NET 8 SDK (`x64`); optional [Inno Setup 6](https://jrsoftware.org/isinfo.php) to produce `Setup.exe` (skipped if not installed)
- **Android**: JDK 21, Android SDK and NDK (`ANDROID_HOME`)
- **Web Client**: `rustup target add wasm32-unknown-unknown`, `wasm-bindgen-cli`, optional `wasm-opt` (`binaryen`)

### Build Commands

**macOS Client & Host**
```bash
./scripts/build-macos.sh
open ./build/OpenUU.app
```

For local builds, set `OPENUU_CODESIGN_IDENTITY` to the name or fingerprint of the same signing identity in your Keychain before running the script.

The macOS build script builds and statically links pinned `libvpx` (VP8/VP9) and `libaom` (AV1), targeting macOS 14. Its first build requires network access and CMake. Set `OPENUU_LIBVPX_PREFIX` and `OPENUU_LIBAOM_PREFIX` to use existing static installations with their headers, libraries, `LICENSE` and `PATENTS`. For direct Swift builds, run `bash scripts/build-libaom-macos.sh` first; the package finds its pinned output automatically. Missing libraries disable their software codecs and keep hardware H.264 / HEVC available. No FFmpeg installation is required at runtime.

**Windows Client & Host**
```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1
.\build\OpenUU-Windows\OpenUU.exe
# Installer (requires Inno Setup 6): .\build\OpenUU-Windows-x64-Setup.exe
# Portable:                          .\build\OpenUU-Windows-x64.zip
```

For VP8/VP9/AV1 support in a local Windows build, install `libvpx:x64-windows-static` and `aom:x64-windows-static` with vcpkg and run the build script from an x64 Visual Studio Developer Command Prompt. Set `VCPKG_INSTALLATION_ROOT` if vcpkg is installed outside `C:\vcpkg`. GitHub release packages include the encoders, decoders and license notices.

**Android Client & Host**
```bash
./scripts/build-android.sh
# Output: ./build/OpenUU-Android.apk (pass --all-abis for arm64-v8a + x86_64)
```

**iOS / iPadOS Client**
```bash
./scripts/build-ios.sh
# Output: ./build/OpenUUMobile-iOS.app and ./build/OpenUUMobile-Sim.app
# Pass --sim-only to build only the Simulator app
```

**Web Client (WASM core)**
```bash
./scripts/build-web.sh
# Compiles crates/openuu-web into ./deploy/cloudflare-worker/public/web/pkg/
# Preview locally: python3 -m http.server 8080 -d deploy/cloudflare-worker/public
```

### Repository Layout
- `crates/openuu-core`: cross-platform Rust core (multi-path racing transport, TLS 1.3 + Ed25519 auth, pure-Rust `str0m` WebRTC P2P host upgrade)
- `crates/openuu-web`: WebAssembly (`wasm32-unknown-unknown`) client core (`iroh`, `rustls-rustcrypto`, RFC 9001 QUIC crypto, Protobuf codec)
- `crates/openuu-coord`: 9-digit device-code signaling server
- `crates/openuu-cli`: CLI for connectivity testing and debugging
- `proto/openuu.proto`: cross-platform Protobuf v3 control protocol and video codec negotiation
- `apps/macos`: macOS app (SwiftUI + AppKit + ScreenCaptureKit + VideoToolbox)
- `apps/windows`: Windows app (.NET 8 WPF + Win32/DWM + DXGI + Media Foundation)
- `apps/ios`: iOS / iPadOS app (SwiftUI + UIKit + VideoToolbox)
- `apps/android`: Android app (Kotlin + Jetpack Compose + MediaCodec)
- `deploy/`: Docker Compose, Cloudflare Workers, the website, and the static Web Client (`deploy/cloudflare-worker/public/web/`)

</details>

---

## Feedback and License

If OpenUU is useful to you, a Star on GitHub helps. Bug reports, platform requests (Linux, for example) and technical proposals are welcome in [Issues](https://github.com/x6nux-oss/OpenUU/issues).

Released under the [MIT License](./LICENSE).

---

## Star History

<a href="https://www.star-history.com/#x6nux-oss/OpenUU&type=date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=x6nux-oss/OpenUU&type=date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=x6nux-oss/OpenUU&type=date" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=x6nux-oss/OpenUU&type=date" />
 </picture>
</a>
