# FloPiP 技术架构与开发文档 (Technical Architecture & Developer Guide)

本文档详细阐述 `FloPiP` 的底层架构设计、核心 API 选型、**原生 RFB (VNC) 远程桌面直连引擎 (`VNCStreamClient`)**、**零弹窗截屏贴图与 Vision OCR 引擎 (`ScreenshotPinService`)**、**画中画源窗口反向交互引擎 (`InteractionForwarder`)** 以及关键难点解决方案。

---

## 1. 整体架构概览

`FloPiP` 将 **本地实时视频流画中画（Live Video PiP）**、**VNC 远程桌面流画中画（Direct RFB VNC PiP）** 与 **静态截屏贴图悬浮（Pinned Screenshot）** 统一在同一个跨桌面悬浮窗生命周期与手势交互模型中，采用六层混合架构：

1. **跨桌面悬浮窗与手势容器层 (`AppKit / PiPWindow & PiPContainerView`)**：提供跨所有桌面空间（`.canJoinAllSpaces`）、全屏应用之上（`.screenSaver`）、鼠标点击穿透（`ignoresMouseEvents`）、`⌥+滚轮` 中心等比缩放与 `⌘+滚轮` 透明度调节。
2. **双模高清渲染层 (`AVFoundation & QuartzCore / SampleBufferRenderView`)**：
   - 本地实时流：通过 `AVSampleBufferDisplayLayer.sampleBufferRenderer` 在 GPU 上零拷贝渲染 `CMSampleBuffer`；
   - VNC 帧缓冲与静态贴图：通过高 DPI `CALayer` (`contentsGravity = .resizeAspect`) 渲染 32-bit BGRA 帧缓冲与 Retina 贴图，同时利用 `AVMakeRect` 精确剔除黑边换算归一化坐标 `(normX, normY)`。
3. **原生 RFB (VNC) 协议直连层 (`Network & CommonCrypto / VNCStreamClient`)**：纯 Swift 实现 RFB 003.008 / 003.007 / 003.003 状态机，支持 `Raw (0)`、`CopyRect (1)` 与 `DesktopSize (-223)` 编码，以及 RFB `PointerEvent` / `KeyEvent` 双向远程控制。
4. **系统级屏幕采集与会话级缓存层 (`ScreenCaptureKit / PiPManager & CaptureSessionModel`)**：支持 `SCContentSharingPicker` 免全局权限选窗、会话级整屏 `SCContentFilter` 缓存以及 `CGPreflightScreenCaptureAccess()` 静默预检。
5. **截屏贴图与离线 OCR 服务层 (`Vision / ScreenshotPinService`)**：基于 1 帧 `SCStream` 内存收集器 (`SingleFrameCollector`) 实现零弹窗截屏，结合 `VNRecognizeTextRequest` 提供离线多语言 OCR 识别。
6. **跨进程坐标映射与反向交互层 (`CoreGraphics / InteractionForwarder`)**：结合 `CGWindowListCopyWindowInfo` 实时追踪本地源窗口位置，通过 `CGEvent` (`postToPid` / `cghidEventTap`) 实现本地源窗口反向操控。

---

## 2. 原生 VNC 远程桌面画中画实现详解 (`VNCStreamClient.swift`)

在 macOS 上获取 VNC 远程桌面并在画中画中展示，常见的做法是先打开第三方 VNC 客户端窗口再用 `ScreenCaptureKit` 录屏；但这不仅要求本地必须保持一个庞大的 VNC 客户端窗口处于打开状态，而且受限于本地窗口遮挡与 TCC 权限。

`FloPiP` 同时提供了 **原生 RFB 协议直连模式（Mode A）** 与 **macOS 系统屏幕共享联动模式（Mode B）**：

### 2.1 Mode A：纯 Swift 原生 RFB 协议直连引擎 (`VNCStreamClient`)
1. **低延迟 TCP 传输 (`NWConnection`)**：
   使用 Apple `Network` 框架建立启用 `noDelay = true` (`TCP_NODELAY`) 的 TCP 连接，消除小包确认延迟。
2. **RFB 握手与 DES 挑战应答认证 (`CommonCrypto`)**：
   - 自动适配服务端 `RFB 003.008`、`003.007` 与 `003.003` 版本；
   - 支持 **Security Type 1 (None)** 免密直连与 **Security Type 2 (VNC Authentication)**；
   - 在 Type 2 认证中，严格遵循 RFB 规范对用户输入的 8 字节密码进行**每字节 Bit 位反转 (`reverseBits`)** 后作为 DES 密钥，通过 `CCCrypt(kCCEncrypt, kCCAlgorithmDES, kCCOptionECBMode, ...)` 加密服务端发来的 16 字节随机 Challenge。
3. **32-bit BGRA 帧缓冲合成 (`Raw` & `CopyRect`)**：
   - 握手完成后发送 `SetPixelFormat` 请求 32-bit 真彩色 (`redShift=16, greenShift=8, blueShift=0`)，与 macOS `CGBitmapInfo.byteOrder32Little | CGImageAlphaInfo.noneSkipFirst` 内存布局完全对齐；
   - 在 `processStreamingMessage()` 中实施严格的**完整帧预检机制**（确保 `rxBuffer` 已收齐当前 `FramebufferUpdate` 所有矩形的字节后再一次性消费），并按画中画悬浮栏设定的 `fps` (`1~60 FPS`) 动态调度下一帧增量请求 (`FramebufferUpdateRequest(incremental: true)`)。
4. **零本地权限的 RFB 远程键鼠反向控制**：
   当用户在 VNC 画中画上点击、滚动滚轮或按键时，`PiPContainerView` 直接将归一化坐标 `(normX, normY)` 换算为远程桌面绝对像素坐标 `(UInt16(normX * fbWidth), UInt16(normY * fbHeight))`：
   - **鼠标与滚轮 (`PointerEvent`, Message Type 5)**：左键 (`0x01`)、右键 (`0x04`)、向上/向下滚轮 (`0x08` / `0x10`)、向左/向右滚轮 (`0x20` / `0x40`)；
   - **键盘输入 (`KeyEvent`, Message Type 4)**：将 macOS `NSEvent.keyCode` 与 ASCII 字符映射为 X11 Keysym（如 `Return = 0xFF0D`, `Backspace = 0xFF08`, 方向键 `0xFF51~0xFF54`）并实时发送按下与松开报文。

### 2.2 Mode B：macOS 系统「屏幕共享 (`Screen Sharing.app`)」联动与窗口智能排序
当目标主机是另一台仅开启了 Apple Remote Desktop (`Security Type 30 / 35`，即使用 macOS 系统账号密码登录) 的 Mac 时：
- 用户可在 VNC 连接面板点击 **「调用系统屏幕共享打开并捕获」**，自动构造 `vnc://[user@]host:port` 唤起 macOS 内置的 `/System/Library/CoreServices/Applications/Screen Sharing.app`，并自动弹出免权限的 `SCContentSharingPicker` 将其一键转为画中画；
- 同时，`PiPManager.isRemoteOrVNCWindow(_:)` 会自动识别本地已打开的 `屏幕共享`、`RealVNC`、`TigerVNC`、`Jump Desktop`、`Royal TSX`、`Parallels`、`VMware`、`UTM` 等窗口，在右侧窗口列表中为其打上橙色 **`远程/VNC`** 标签并置顶排列。
