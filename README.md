<div align="center">
  <img src="docs/assets/app-icon.png" width="96" height="96" alt="FloPiP 图标">
  <h1>FloPiP</h1>
  <p><strong>macOS 原生多窗口画中画（PiP）、截图贴图（Pin）与 VNC 远程桌面悬浮工作台</strong></p>
  <p>
    <code>macOS 15.0+</code> · <code>Apple Silicon (arm64)</code> · <code>Swift 6.0+</code> · <a href="LICENSE"><code>MIT License</code></a>
  </p>
  <p>
    <a href="#界面预览">界面预览</a> ·
    <a href="#核心特性">核心特性</a> ·
    <a href="#安装与构建">安装与构建</a> ·
    <a href="#快捷键与手势指南">快捷键与手势</a> ·
    <a href="#权限与隐私说明">权限与隐私</a> ·
    <a href="TECHNICAL_ARCHITECTURE.md">技术架构文档</a> ·
    <a href="Tests/FloatUXManual.md">手动验收清单</a>
  </p>
</div>

**FloPiP** 是一款免费、开源、无需注册的 macOS 桌面效率工具。它突破了系统原生 `AVPictureInPictureController` **只能同时开启单窗口、无法捕获任意应用或局部区域、不支持交互与截图贴图**的限制，将 **本地实时窗口/区域画中画**、**截图与剪贴板贴图（含离线 OCR）** 以及 **原生 RFB 协议 VNC 远程桌面** 融合在统一的跨桌面置顶浮窗工作台中。

> 目前安装包未做开发者签名，macOS 可能会拦截安装或启动。请只在确认来源可信的前提下，在系统设置中允许打开，或参考 Apple 官方说明：https://support.apple.com/zh-cn/HT202491

> 如果 macOS 仍提示应用已隔离，可执行：sudo xattr -r -d com.apple.quarantine /Applications/WorkFlowStudio.app。这个命令会移除隔离标记，请仅在信任该应用来源时使用。

## 界面预览

### 1. 悬浮窗工作台主界面（概览与多会话并发管理）

![FloPiP 悬浮窗工作台主界面](docs/assets/screenshot-dashboard.svg)

### 2. 置顶悬浮窗工具栏、窗口右上角一键悬浮与离线 OCR

![置顶浮窗悬浮工具栏与窗口右上角一键悬浮](docs/assets/screenshot-pip-toolbar.svg)

### 3. VNC 远程桌面连接、主机库与连通性诊断面板

![VNC 远程桌面连接与连通性诊断](docs/assets/screenshot-vnc-sheet.svg)

### 4. 跟随源窗口局部裁剪、多源浮窗布局与实验性「保活屏」

![跟随源窗口裁剪、多源浮窗布局与虚拟保活屏](docs/assets/screenshot-layout-parking.svg)

## 核心特性

### 一、 实时应用窗口与区域画中画 (`ScreenCaptureKit` + GPU 零拷贝渲染)
- **多窗口跨桌面并发置顶**：支持同时开启任意多个悬浮窗，跨越所有 Mission Control 桌面空间（Spaces），并可一键切换 **「在全屏应用之上置顶」**。
- **GPU 硬件加速零拷贝渲染**：基于 `AVSampleBufferDisplayLayer.sampleBufferRenderer` 直接渲染 `CMSampleBuffer` 显存句柄，全程不经过 CPU `NSImage` 转换，支持 **`1 / 5 / 15 / 30 / 60 FPS`** 动态帧率切换与随时暂停冻结。
- **四种灵活捕获方式**：
  1. **系统单窗选择器 (`SCContentSharingPicker`)**：无需开启全局屏幕录制权限，即可由系统选择器授权捕获指定窗口。
  2. **一键悬浮当前窗口 (`⌥⌘P`)**：直接将当前前台应用最前方的普通窗口转为置顶浮窗（未授予全局录屏权限时自动回退到系统单窗选择器）。
  3. **窗口右上角一键悬浮 (`WindowCornerTrigger`)**：开启后，将鼠标停在任意普通窗口可见右上角约 `0.55` 秒，自动浮现不抢焦点的悬浮按钮，单击即可将该窗口转为置顶浮窗。
  4. **跟随源窗口相对区域裁剪 (`裁剪此窗口`)**：只框选目标窗口的局部区域（如视频区、图表区或状态栏）；当源窗口被移动、跨 Space 或缩放时，浮窗始终锁定该窗口的同一相对区域。
- **源窗口反向键鼠互动 (`InteractionForwarder`)**：开启浮窗上的 **「互动」** 模式后，在浮窗内的点击、右键、滚轮滚动与按键会精准换算坐标（自动剔除黑边）并反向投递给本地源窗口；在互动模式下按住鼠标拖动超过 `5pt` 或拖动顶部标题栏仍可丝滑移动浮窗。

### 二、 截图贴图、剪贴板卡片与离线 Vision OCR (`ScreenshotPinService`)
- **交互式截屏贴图 (`⇧⌘S`)**：框选屏幕区域或点选单个窗口，立即生成跨桌面置顶的高清 Retina 静态贴图。
- **剪贴板图片与文本卡片贴图 (`⇧⌘V`)**：支持将剪贴板中的图片，或复制的代码/文本段落（自动排版渲染为深色等宽字体卡片）一键变成置顶贴图。
- **实时画面一键「定格为贴图」**：在观看实时视频、终端日志或 VNC 远程桌面时，点击浮窗底部工具栏的相机图标，即可把当前时刻的画面抽取为一张独立的静态贴图对照查看，原实时浮窗继续运行。
- **帧精确离线 OCR 取词、复制与 PNG 导出**：
  - 点击 **「OCR」**、**「复制图片」** 或 **「保存 PNG」** 时，立即锁定点击瞬间的画面快照（不含悬浮工具栏 UI）；
  - 基于 macOS 原生 `Vision` (`VNRecognizeTextRequest`) 离线识别中、英、日文并自动写入剪贴板，全程数据不出本机。

### 三、 原生 VNC 远程桌面画中画 (`VNCStreamClient`)
- **纯 Swift 原生 RFB 协议直连引擎**：无需安装或打开第三方 VNC 客户端，直接通过 TCP 连接远程 VNC 主机并渲染为置顶浮窗，**完全不需要本地录屏权限或辅助功能权限**。
- **支持三种身份验证方式**：
  - **Mac 账户 (`RFB Security Type 30 / ARD`)**：原生实现 Apple Remote Desktop 1024-bit Diffie-Hellman 密钥交换 + `MD5` + `AES-128-ECB` 认证，直接用远程 Mac 的系统用户名和登录密码连接 macOS 屏幕共享。
  - **标准 VNC 密码 (`RFB Security Type 2`)**：支持传统 8 位 DES 挑战应答密码认证（适用于 Linux / Windows / Docker / 虚拟机 VNC）。
  - **免密连接 (`RFB Security Type 1`)**：适用于内网免密测试环境。
- **Zlib 帧压缩与远程键鼠直控**：支持 `Zlib (Encoding 6)` 高压缩帧、`CopyRect (1)`、`Raw (0)` 与 `DesktopSize (-223)`；在 VNC 浮窗中点击、滚动滚轮或敲击键盘，直接通过 RFB `PointerEvent` 与 `KeyEvent` 控制远程主机。
- **多主机库、连接诊断与尺寸记忆**：
  - 内置 **「测试连接」** 按钮，在开启浮窗前即可检测 TCP 连通耗时、RFB 协议版本与账户密码是否正确，并自动填入远程桌面名称；
  - 支持保存多台 VNC 主机、批量并发测速、一键全部开启、按主机独立记忆浮窗尺寸，以及启动 App 时自动恢复上次未关闭的 VNC 浮窗。

### 四、 浮窗工作流增强：悬停放大、临时让开、多源布局与保活屏
- **悬停放大预览 & 点击固定**：鼠标在浮窗中央停留约 `0.65` 秒可自动临时放大看清细节（不抢当前应用键盘焦点），移开自动还原；单击可固定放大预览进行交互，按 `Esc` 收起。
- **按住快捷键临时让开 (`⌃⌥H`)**：当多个浮窗遮挡底层内容时，按住 `⌃⌥H` 立即隐藏全部浮窗并透出底层桌面，松开按键后原位恢复（且不破坏各浮窗原有的穿透设置）。
- **多源命名布局保存与恢复 (`FloatLayout`)**：支持将当前打开的一组本地窗口、VNC 远程桌面与静态贴图的位置、尺寸、帧率、透明度保存为命名布局；重启或插拔外接显示器后可一键恢复，若某个本地源窗口已关闭还会单独列出并支持重新绑定同应用的新窗口（布局文件不包含 VNC 密码）。
- **实验性「保持源窗口渲染」与「保活屏」(`SourceWindowParking`)**：
  - **保持源窗口渲染**：当源窗口断流时自动尝试补帧与恢复采集。
  - **保活屏（实验功能）**：通过创建独立的虚拟显示器（Virtual Display）将普通本地源窗口临时停放到虚拟屏上，使源窗口离开实体屏幕却不被其他窗口遮挡，并在关闭浮窗、跳转到源窗口或退出 App 时自动将源窗口迁回原显示器原坐标并销毁虚拟屏。

## 安装与构建

### 系统环境要求
- **硬件架构**：搭载 Apple 芯片（Apple Silicon `arm64`）的 Mac
- **操作系统**：**macOS 15.0 (Sequoia)** 或更新版本（部分 `SCContentSharingPicker` 窗口作用域特性支持 macOS 15.2+）
- **构建工具**：Xcode 16+ 或 Xcode Command Line Tools (`xcode-select --install`)

### 从源码一键构建并运行

在项目源码根目录执行内置构建打包脚本：

```bash
chmod +x build_app.sh
./build_app.sh
open FloPiP.app
```

> `build_app.sh` 会自动编译 `VirtualDisplayBridge` 与 `FloPiP` Release 二进制，生成应用图标 (`AppIcon.icns` / `Assets.car`) 与 `Info.plist`，并完成本地代码签名打包。

## 快捷键与手势指南

### 1. 全局与窗口快捷键（支持在「更多 → 快捷键设置…」中自定义）

| 默认快捷键 | 功能名称 | 行为说明 |
| :--- | :--- | :--- |
| **`⌥⌘P`** | **悬浮当前窗口** | 优先将当前前台应用最前方的普通窗口转为置顶浮窗；若无全局录屏权限则唤起系统单窗选择器 |
| **`⇧⌘S`** | **截屏贴图** | 截取指定窗口或框选屏幕任意区域，直接生成跨桌面置顶的静态贴图 |
| **`⇧⌘V`** | **剪贴板贴图** | 将剪贴板中的图片或复制的文本/代码片段转为置顶静态贴图 |
| **`⇧⌘R`** | **框选实时区域** | 拖拽框选屏幕任意局部区域，开启 60 FPS 实时更新的区域画中画 |
| **`⇧⌘K`** | **连接 VNC** | 打开 VNC 远程桌面连接与主机库管理面板 |
| **`⇧⌘P`** | **切换全部鼠标穿透** | 一键开启或恢复所有运行中浮窗的鼠标点击穿透状态 |
| **按住 `⌃⌥H`** | **按住临时隐藏全部浮窗** | 按住期间所有浮窗临时让开，松开按键后立即原样恢复 |
| **`⌘W`** | **关闭当前悬浮窗** | 仅对当前选中的悬浮窗生效 |

### 2. 浮窗鼠标与触控板手势

| 手势操作 | 行为说明 |
| :--- | :--- |
| **`Option (⌥) + 滚轮`** | 以浮窗中心为锚点，无级等比放大或缩小浮窗尺寸 |
| **`Command (⌘) + 滚轮`** | 无级快速调节浮窗透明度（`25% ~ 100%`） |
| **拖拽四角 / 四边** | 拖拽**四角**默认按画面真实比例等比无黑边缩放（按住 `⌥` 可自由拉伸）；拖拽**四边**自由调整单边宽高 |
| **双击顶部标题栏** | 在「标准尺寸 (`480pt`)」与「大尺寸 (`760pt`)」之间等比无黑边快速切换 |
| **双击画面中央（拖动模式）** | 本地窗口浮窗立即唤醒并跳转到源应用窗口；贴图与 VNC 浮窗自动贴合画面真实比例消除黑边 |
| **互动模式下按住拖动 `> 5pt`** | 即使开启了「互动」模式，按住鼠标拖动超过 `5pt`（或拖动顶部标题栏）也会自动无缝切换为移动浮窗位置 |

## 权限与隐私说明

FloPiP 遵循 **「按需最小化授权」** 原则，启动应用时绝不主动弹出系统权限框：

| 权限名称 | 是否必需 | 适用场景说明 |
| :--- | :--- | :--- |
| **免权限运行** | **无需任何系统权限** | 使用 **「系统单窗选择器 (`SCContentSharingPicker`)」**、**「剪贴板贴图 (`⇧⌘V`)」** 以及 **「VNC 远程桌面直连 (`⇧⌘K`)」**（含 VNC 远程键鼠互动与离线 OCR）均无需开启任何系统权限。 |
| **屏幕录制权限** | 按需可选 | 仅在需要直接读取「本地窗口 / 显示器枚举列表」、免选择器直接「框选屏幕区域」、「窗口右上角一键悬浮直连」或启用「保活屏」时按需授权。 |
| **辅助功能权限** | 按需可选 | 仅在需要将本地浮窗的点击/滚轮/按键反向转发给本地源应用窗口、在其他应用前台监听自定义全局快捷键，或通过 Accessibility API 将源窗口移入/迁出「保活屏」时按需授权。 |

- **本地隐私承诺**：所有屏幕捕获、截图贴图与 Vision OCR 文字识别均在你的 Mac 本机内存中完成，不包含任何账号体系、云端上传或遥测统计。
- **VNC 网络安全提示**：VNC 直连仅连接你自己配置的主机地址；RFB 协议本身不提供传输层全流量加密，跨公网连接远程 VNC 时请配合 SSH 隧道、WireGuard 或 Tailscale 等加密网络使用。
- **关于后台捕获与保活屏的限制说明**：macOS 的 WindowServer 在源窗口被**最小化至 Dock**、**隐藏 (`⌘H`)** 或源应用自身停止绘制时，会停止产出新纹理。实验性「保活屏」可减少同桌面其他窗口遮挡带来的影响，但在跨 Space、窗口最小化或源 App 自身休眠时，浮窗仍会保持在最后一帧并如实提示等待状态，并非对所有应用后台实时刷新的绝对保证。

## 项目结构

```text
FloPiP/
├── LICENSE                                          # MIT 开源许可证
├── Package.swift                                    # Swift Package 配置 (FloPiP + VirtualDisplayBridge)
├── build_app.sh                                     # 一键编译、打包图标资源与代码签名脚本
├── README.md                                        # 项目说明文档
├── TECHNICAL_ARCHITECTURE.md                        # 核心技术架构与开发指南
├── Design/
│   └── AppIcon.svg                                  # 应用图标矢量源文件
├── docs/                                            # GitHub Pages 静态主页与 README 界面截图资源
│   ├── index.html
│   └── assets/
│       ├── app-icon.png
│       ├── screenshot-dashboard.svg                 # 悬浮窗工作台主界面预览图
│       ├── screenshot-pip-toolbar.svg               # 浮窗工具栏、右上角一键悬浮与 OCR 预览图
│       ├── screenshot-vnc-sheet.svg                 # VNC 连接、主机库与诊断面板预览图
│       └── screenshot-layout-parking.svg            # 跟随窗口裁剪、多源布局与保活屏架构图
├── Tests/
│   ├── FloatUXManual.md                             # macOS 浮窗完整交互手动验收清单
│   └── WindowCornerGeometryTests.swift              # 窗口右上角几何热区与防遮挡单元测试
└── Sources/
    ├── VirtualDisplayBridge/                        # 虚拟显示器底层 Objective-C 桥接模块 (保活屏支持)
    └── FloPiP/
        ├── OpenFloatMacApp.swift                    # 应用生命周期、菜单栏常驻控制 (MenuBarExtra) 与退出清理
        ├── Managers/
        │   ├── PiPManager.swift                     # 多会话调度、全局快捷键、权限诊断与窗口网格排列
        │   ├── VNCStreamClient.swift                # 纯 Swift RFB (Type 1/2/30 ARD + Zlib) VNC 客户端引擎
        │   ├── ScreenshotPinService.swift           # 内存单帧捕获、剪贴板卡片渲染与离线 Vision OCR 服务
        │   ├── SourceWindowParking.swift            # 虚拟显示器保活屏停放、校验与自动归位控制器
        │   ├── InteractionForwarder.swift           # 本地源窗口实时坐标追踪与 CGEvent 反向事件投递
        │   ├── FloatLayout.swift                    # 多源浮窗命名布局持久化与显示器相对锚点恢复
        │   ├── PiPSizeStore.swift                   # 按来源/VNC 主机记忆浮窗尺寸
        │   └── AppShortcuts.swift                   # 全局与窗口快捷键模型及录制校验
        ├── Models/
        │   └── CaptureSessionModel.swift            # 实时窗口、窗口局部裁剪、VNC 与静态贴图统一会话模型
        ├── Views/
        │   ├── DashboardView.swift                  # 悬浮窗工作台主界面
        │   ├── HoverToolbarView.swift               # 浮窗自适应暗色毛玻璃悬浮工具栏
        │   ├── VNCConnectionSheet.swift             # VNC 主机管理、认证切换与连接诊断弹窗
        │   ├── SampleBufferRenderView.swift         # GPU AVSampleBufferDisplayLayer + 高清 CALayer 双模渲染视图
        │   ├── FloatLayoutMenu.swift                # 浮窗布局保存与恢复菜单组件
        │   └── AppBrand.swift                       # 品牌视觉与色彩定义
        └── Windows/
            ├── PiPWindow.swift                      # 跨 Space 置顶无边框窗口、8 方向缩放与点击/拖拽分流容器
            ├── WindowCornerTrigger.swift            # 窗口右上角悬停检测与一键悬浮触发器
            └── RegionSelectionWindow.swift          # 全屏准星拖拽框选与窗口局部区域裁剪遮罩
```

## 反馈与贡献

欢迎提交 Issue 或 Pull Request！在反馈问题时，建议附上：
1. **macOS 系统版本**与 Mac 机型；
2. **源应用名称**与捕获方式（系统选择器 / 本地窗口列表 / 窗口局部裁剪 / VNC / 截图贴图）；
3. 若遇到画面停留在最后一帧，请注明源窗口当时是**被其他窗口遮挡**、**移到了其他 Space**、**被最小化到 Dock**，以及是否开启了「保持源窗口渲染」或「保活屏」（可参考 [`Tests/FloatUXManual.md`](Tests/FloatUXManual.md) 中的验收矩阵）。

## 开源许可

本项目基于 [MIT License](LICENSE) 开源。
