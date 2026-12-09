# 原生控制端 AI 超分接入

**目标：** 将已有网页单帧超分接入 macOS、Windows、iOS、Android 控制端，默认关闭，不接入 NVIDIA SDK。

**方案：** 在解码后显示前运行受限的 2× 亮度残差网络。保留传输分辨率、窗口逻辑坐标、鼠标和输入法映射。最大源边长 1280，源总像素不超过 1280×720，两个方向的物理显示尺寸均至少为源的 1.5 倍时才参与增强。原生 4K、缩小显示、不可用设备和过载帧保留原画。

## 接入边界

- macOS/iOS 共用 `AppleVideoEnhancement.swift`，通过 Metal 执行模型；压缩帧在关键帧切入 VideoToolbox 显式解码，软件解码帧直接进入同一推理器。保持原有 AVSampleBuffer 显示层和时间戳。
- macOS 从远程窗口显示菜单切换，iOS 从会话画质区切换；监控仅在当帧确实增强时显示 `AI 2×`。
- Windows 接入现有 BGRA 显示路径和远程窗口菜单。用 `scripts/train-desktop-super-resolution.py --channels 2` 复现 CPU SIMD 使用的精简模型，积压或处理耗时过长时显示原帧。
- Android 保留关闭增强时的 MediaCodec 直接输出，在启用且符合像素条件时使用 SurfaceTexture/GLES 推理，再绘制至原有 Surface。弹出菜单和鼠标浮层保留原有坐标。
- 不修改协议，不通过网络上传画面，不下载模型，不引入厂商专用 SDK；现有网页模型保持兼容。

## 验证要求

- Metal 像素测试验证 2× 尺寸、上下方向和纯色保持。
- 使用真正的 H.264 编解码验证关键帧启停、显示层切换、保留 PTS 和回退原帧。
- macOS 全套 Swift 测试与 Release 构建。
- iOS 真机/模拟器目标的全源文件类型检查与模拟器可执行文件链接；完整打包受到本机 Xcode 插件环境约束时明确披露。
- Windows Release 编译与独立推理测试，包括 720p 暖帧性能。
- Android Kotlin/Gradle 编译、资格条件及模型测试；没有可用设备时不宣称完成真实 Surface/GPU 交互验证。
- 原生功能的发布版本由 `scripts/bump-version.sh` 在下一次发布准备时同步；本次不创建版本标签、不自动提交或推送。
