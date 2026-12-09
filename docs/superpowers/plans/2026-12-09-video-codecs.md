# 桌面视频编码补齐实施计划

**目标：** macOS 和 Windows 双向支持 RustDesk 提供的 VP8、VP9、AV1、H.264、HEVC，支持会话内切换、能力协商和失败回退。

**方案：** 复用 libvpx 实现 VP8/VP9，使用 libaom 的实时 AV1 接口。H.264/HEVC 继续使用 VideoToolbox / Media Foundation。VP9 和 AV1 支持 4:4:4，VP8 使用 4:2:0。扩展协议字段并新增 FFI 入口，保留旧入口和现有编码编号，旧客户端继续使用兼容编码。

**参考：** RustDesk `c9ff2ed29dfec963e6130db13dbf5f6e57fc6c3a` 的 `libs/scrap/src/common/codec.rs`、`vpxcodec.rs`、`aom.rs`。编码器后端与编码格式分开处理，不重新引入无编码直传。

## 实施顺序

- [x] 扩展 Rust 视频格式及解码能力协议：VP8=3、VP9=4、AV1=5；新增 `supports_vp8` / `supports_av1`，旧入口默认为不支持。运行协议往返测试。
- [x] 扩展共用 C 编解码桥：`openuu_video_codec_available(codec)`、`openuu_video_encoder_create(codec, ...)`、`openuu_video_decoder_create(codec, ...)`，保留 VP9 旧入口。真实编码/解码验证 VP8 420、VP9 420/444、AV1 420/444，包括色彩、关键帧和损坏输入。
- [x] macOS 软件编解码配置携带编码编号；捕获器按协商结果创建编码器；解码器按编码和尺寸重建；控制菜单仅显示双方支持的编码。
- [x] Windows 捕获器接入软件编码、渲染器接入 VP8/AV1 解码；把新能力贯穿普通和系统服务模式，并在解码失败时重新协商。
- [x] 构建脚本和 CI 安装并静态打包 libvpx/libaom 及其许可文件；同步双语 README/CHANGELOG；运行 Rust 测试、Swift 测试、Windows Release 编译以及脚本校验。
- [x] 追加画质修复：采集原生 BGRA 后滤波缩放，内网自动及全桌面原画保留原生 HiDPI 像素；4K HiDPI 副屏上的单窗口和原画档也保留原生像素，显示与输入按逻辑坐标映射。验证原生尺寸、受限分辨率、斜线抗锯齿和五种软件格式往返。

## 验证结果

- Rust：35 项测试通过；包括旧客户端能力默认值和新编码协议往返。
- macOS：52 项测试通过；编码扩展及桌面采集修复的 Release 编译通过，追加的单窗口原生像素策略已通过测试构建。固定版本 libvpx/libaom 已实际构建，软件编码和解码使用这两份静态库测试。
- Windows：C# Release 交叉编译通过，零警告、零错误。共用原生编解码代码已在 macOS 运行验证，Windows DLL 打包及双机 GUI 交互仍需 Windows/CI 验证。
- Bash、PowerShell、工作流 YAML 语法及 `git diff --check` 通过。全仓 `cargo fmt --check` 存在既有格式差异，保留无关文件。

## 验收约束

- 保留工作区已有的窗口缩放修复，不擅自提交或推送。
- 不向未声明能力的客户端发送 VP8、VP9 或 AV1。
- 运行时缺少软件库时不宣称支持；编码器初始化失败时回退到可用编码。
- Windows GUI 和平台硬件交互没有实机验证时明确说明；共用原生编码器必须实际运行验证。
