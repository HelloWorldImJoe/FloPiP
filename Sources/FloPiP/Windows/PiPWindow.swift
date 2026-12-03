import AppKit
import SwiftUI

/// 8 方向窗口边缘与边角缩放热区枚举
enum WindowResizeZone: Equatable {
    case none
    case left
    case right
    case top
    case bottom
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            return true
        default:
            return false
        }
    }
}

/// 右下角可视化斜纹缩放手柄视图（提示用户可直接拖拽缩放）
final class CornerResizeGripView: NSView {
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return nil // 事件直通给 PiPContainerView 的缩放控制器
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let path = NSBezierPath()
        path.lineWidth = 1.6
        path.lineCapStyle = .round

        // 绘制三条精致的右下角斜向防滑纹
        let offsets: [CGFloat] = [5, 9, 13]
        for off in offsets {
            path.move(to: NSPoint(x: bounds.maxX - 3, y: bounds.minY + off))
            path.line(to: NSPoint(x: bounds.maxX - off, y: bounds.minY + 3))
        }

        NSColor.white.withAlphaComponent(0.75).setStroke()
        path.stroke()
    }
}

/// 自定义 NSHostingView 子类：
/// 1. 窗口四周缩放热区 (10pt 边缘 / 22pt 四角) 直接返回 nil 交给底层缩放引擎；
/// 2. 顶部标题栏左侧文字与空白拖拽区、以及中间视频画面区直接返回 nil 交给底层原生拖动/交互引擎；
/// 3. 仅当鼠标真正点在顶部右侧按钮或底部控制栏控件上时才由 SwiftUI 处理。
final class PassthroughToolbarHostingView: NSHostingView<HoverToolbarView> {
    weak var containerView: PiPContainerView?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let container = containerView, let parent = superview else { return nil }
        // NSHostingView 可以使用翻转坐标。顶部/底部与 resize 判定统一走 AppKit 容器坐标。
        let inContainer = container.convert(point, from: parent)
        guard container.bounds.contains(inContainer), container.detectResizeZone(at: inContainer) == .none else { return nil }

        guard inContainer.y >= container.bounds.maxY - HoverToolbarMetrics.topBand
                || inContainer.y <= container.bounds.minY + HoverToolbarMetrics.bottomBand else { return nil }
        // 标题、空白和背景由 SwiftUI 标为不可点击，保持 AppKit 拖拽穿透。
        return super.hitTest(point)
    }

}

/// 承载 GPU 渲染层 + 8 方向丝滑缩放引擎 + WindowServer 原生硬件拖动 + 源窗口/VNC 交互转发的容器视图
final class PiPContainerView: NSView {
    private let session: CaptureSessionModel
    private let hostingView: PassthroughToolbarHostingView
    private let cornerGripView = CornerResizeGripView(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    private var trackingArea: NSTrackingArea?
    private let borderLayer = CALayer()

    // 缩放状态记录
    private var activeResizeZone: WindowResizeZone = .none
    private var resizeInitialWindowFrame: NSRect = .zero
    private var resizeInitialMouseScreen: NSPoint = .zero
    private var resizeAspectRatio: CGFloat = 1.6

    // 互动模式下的「点击 vs 拖拽」智能判定（移动超过 5pt 自动转为拖动窗口，未移动则在 mouseUp 时触发远程点击！）
    private var pendingInteractiveClickPoint: NSPoint?
    private var pendingInteractiveMouseScreen: NSPoint?
    private var pendingInteractiveClickCount: Int = 1

    init(session: CaptureSessionModel, frame: NSRect) {
        self.session = session
        self.hostingView = PassthroughToolbarHostingView(rootView: HoverToolbarView(session: session))
        super.init(frame: frame)
        self.hostingView.containerView = self
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    private func setupViews() {
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // 1. 底层 GPU / 高清画布渲染层
        session.renderView.frame = bounds
        session.renderView.autoresizingMask = [.width, .height]
        addSubview(session.renderView)

        // 2. 顶层 SwiftUI 悬浮工具栏
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)

        // 3. 右下角可视化缩放防滑手柄
        updateCornerGripFrame()
        addSubview(cornerGripView)

        // 4. 描边圆角边框
        borderLayer.cornerRadius = 12
        borderLayer.borderWidth = 1.2
        borderLayer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        borderLayer.frame = bounds
        layer?.addSublayer(borderLayer)
    }

    private func updateCornerGripFrame() {
        cornerGripView.frame = NSRect(
            x: max(bounds.width - 22, 0),
            y: 0,
            width: 22,
            height: 22
        )
        cornerGripView.isHidden = !session.isHovering
    }

    override func layout() {
        super.layout()
        updateCornerGripFrame()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds
        CATransaction.commit()
    }

    func updateBorderAppearance() {
        updateCornerGripFrame()
        if session.isInteractiveMode {
            borderLayer.borderWidth = 2.0
            borderLayer.borderColor = (session.isVNCSession ? NSColor.systemOrange : NSColor.systemCyan).withAlphaComponent(0.9).cgColor
        } else if session.isHovering {
            borderLayer.borderWidth = 1.4
            borderLayer.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
        } else {
            borderLayer.borderWidth = 1.0
            borderLayer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        }
    }

    // MARK: - 8 方向边缘与四角缩放热区检测（10pt 宽边缘，22pt 宽四角，极易命中）

    func detectResizeZone(at point: NSPoint) -> WindowResizeZone {
        guard bounds.contains(point) else { return .none }
        let edgeMargin: CGFloat = 10
        let cornerMargin: CGFloat = 22

        let nearLeftCorner = point.x <= cornerMargin
        let nearRightCorner = point.x >= (bounds.width - cornerMargin)
        let nearBottomCorner = point.y <= cornerMargin
        let nearTopCorner = point.y >= (bounds.height - cornerMargin)

        // 四个角落（22×22pt 大热区，优先判定右下角和左下角）
        if nearRightCorner && nearBottomCorner && (point.x >= bounds.width - edgeMargin || point.y <= edgeMargin || (bounds.width - point.x + point.y) <= cornerMargin * 1.3) {
            return .bottomRight
        }
        if nearLeftCorner && nearBottomCorner && (point.x <= edgeMargin || point.y <= edgeMargin) {
            return .bottomLeft
        }
        if nearLeftCorner && nearTopCorner && (point.x <= edgeMargin || point.y >= bounds.height - edgeMargin) {
            return .topLeft
        }
        if nearRightCorner && nearTopCorner && (point.x >= bounds.width - edgeMargin || point.y >= bounds.height - edgeMargin) {
            return .topRight
        }

        // 四条边（10pt 宽热区）
        if point.x <= edgeMargin { return .left }
        if point.x >= (bounds.width - edgeMargin) { return .right }
        if point.y <= edgeMargin { return .bottom }
        if point.y >= (bounds.height - edgeMargin) { return .top }

        return .none
    }

    private func updateCursor(for zone: WindowResizeZone) {
        switch zone {
        case .left, .right:
            NSCursor.resizeLeftRight.set()
        case .top, .bottom:
            NSCursor.resizeUpDown.set()
        case .topLeft, .bottomRight, .topRight, .bottomLeft:
            NSCursor.crosshair.set()
        case .none:
            NSCursor.arrow.set()
        }
    }

    // MARK: - NSTrackingArea 悬停与鼠标移动光标反馈

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .mouseMoved,
            .activeAlways,
            .inVisibleRect
        ]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        let localPoint = convert(event.locationInWindow, from: nil)
        updateCursor(for: detectResizeZone(at: localPoint))
        session.isHovering = true
        (window as? PiPWindow)?.scheduleHoverPreview()
        updateBorderAppearance()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let localPoint = convert(event.locationInWindow, from: nil)
        let zone = detectResizeZone(at: localPoint)
        updateCursor(for: zone)
        if zone != .none || localPoint.y > bounds.maxY - HoverToolbarMetrics.topBand || localPoint.y < HoverToolbarMetrics.bottomBand {
            (window as? PiPWindow)?.cancelPendingPreview()
        } else {
            (window as? PiPWindow)?.scheduleHoverPreview()
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        NSCursor.arrow.set()
        (window as? PiPWindow)?.pointerLeftPreview()
        session.isHovering = false
        updateBorderAppearance()
    }

    // MARK: - 鼠标按下、窗口丝滑拖动、8 方向缩放与源窗口/VNC 智能点击

    override func mouseDown(with event: NSEvent) {
        guard let win = window as? PiPWindow else { return }
        win.cancelPendingPreview()
        let localPoint = convert(event.locationInWindow, from: nil)
        if win.isPeeking {
            if event.clickCount == 2 && !session.isStaticScreenshot && !session.isVNCSession {
                win.dismissPreview()
                session.bringSourceToFront()
            } else if detectResizeZone(at: localPoint) == .none,
                      session.renderView.activeVideoRect().contains(localPoint),
                      !event.modifierFlags.contains(.command) {
                win.pinPreview()
            }
            return
        }
        win.makeKey()
        win.makeFirstResponder(self)

        // 1. 若命中四周边缘或四角缩放区 -> 启动 8 方向实时缩放（按住 Shift 可锁定等比无黑边缩放）
        let zone = detectResizeZone(at: localPoint)
        if zone != .none {
            activeResizeZone = zone
            resizeInitialWindowFrame = win.frame
            resizeInitialMouseScreen = NSEvent.mouseLocation
            let dims = session.renderView.currentVideoDimensions
            resizeAspectRatio = (dims.width > 10 && dims.height > 10)
                ? (dims.width / dims.height)
                : (win.frame.width / max(win.frame.height, 1))
            updateCursor(for: zone)
            return
        }
        activeResizeZone = .none

        let inTopTitleBar = localPoint.y >= (bounds.height - HoverToolbarMetrics.topBand)
        let isCommandPressed = event.modifierFlags.contains(.command)

        // 2. 双击顶部标题栏：一键消除黑边并在「标准尺寸 (480pt)」与「大尺寸 (760pt)」之间快速切换！
        if inTopTitleBar && event.clickCount == 2 {
            let targetWidth: CGFloat = win.frame.width < 600 ? 760 : 480
            win.resizeToPresetWidth(targetWidth)
            return
        }

        // 3. 在顶部标题栏按住、或者按住 Command 键、或者未开启「互动模式」：
        //    直接调用 macOS WindowServer 原生 performDrag，获得 120Hz 零延迟硬件级窗口拖动体验！
        if inTopTitleBar || isCommandPressed || !session.isInteractiveMode {
            if !inTopTitleBar && !session.isInteractiveMode && event.clickCount == 2 {
                if session.isStaticScreenshot || session.isVNCSession {
                    win.fitToVideoAspectRatio()
                } else {
                    session.bringSourceToFront()
                }
                return
            }
            win.performDrag(with: event)
            return
        }

        // 4. 在「互动模式」下点击中间视频区域：
        //    采用「点击 vs 拖拽」智能分流——先记录按下位置，若用户随后拖拽超过 5pt 则自动转为移动窗口；若原地松开则向源窗口/VNC 发送精准点击！
        pendingInteractiveClickPoint = localPoint
        pendingInteractiveMouseScreen = NSEvent.mouseLocation
        pendingInteractiveClickCount = max(event.clickCount, 1)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let win = window as? PiPWindow else { return }

        // 1. 正在调整窗口大小 (8 方向丝滑缩放)
        if activeResizeZone != .none {
            performLiveResize(on: win, with: event)
            return
        }

        // 2. 在「互动模式」下，如果用户在画面上按住并拖动超过 5pt，自动无缝切换为原生拖动窗口！（解决了互动模式下不好拖动窗口的痛点）
        if let startScreen = pendingInteractiveMouseScreen {
            let currentScreen = NSEvent.mouseLocation
            let dist = hypot(currentScreen.x - startScreen.x, currentScreen.y - startScreen.y)
            if dist >= 5.0 {
                pendingInteractiveClickPoint = nil
                pendingInteractiveMouseScreen = nil
                win.performDrag(with: event)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        if activeResizeZone != .none {
            activeResizeZone = .none
            if let win = window as? PiPWindow, win.frame.size != resizeInitialWindowFrame.size {
                if !session.isPreviewExpanded { win.onUserResize?(win.frame.size) }
            }
            let localPoint = convert(event.locationInWindow, from: nil)
            updateCursor(for: detectResizeZone(at: localPoint))
            return
        }

        // 若在「互动模式」下原地点击并松开（未发生窗口拖拽），则将点击事件发送给 VNC 远程桌面或本地源窗口
        if let clickLocalPoint = pendingInteractiveClickPoint {
            pendingInteractiveClickPoint = nil
            pendingInteractiveMouseScreen = nil
            if let normPoint = session.renderView.normalizedVideoPoint(from: clickLocalPoint) {
                if session.isVNCSession {
                    session.vncClient?.sendMouseClick(
                        normalizedPoint: normPoint,
                        isRightClick: false,
                        clickCount: pendingInteractiveClickCount
                    )
                } else {
                    let targetRect = session.currentTargetQuartzRect()
                    InteractionForwarder.shared.forwardClick(
                        normalizedPoint: normPoint,
                        targetQuartzRect: targetRect,
                        sourcePID: session.sourcePID,
                        isRightClick: false,
                        clickCount: Int64(pendingInteractiveClickCount)
                    )
                }
            }
        }
    }

    // MARK: - 8 方向边缘/四角实时缩放算法（默认四角等比缩放消除黑边，拖四边自由调整宽高）

    private func performLiveResize(on win: PiPWindow, with event: NSEvent) {
        let currentMouse = NSEvent.mouseLocation
        let dx = currentMouse.x - resizeInitialMouseScreen.x
        let dy = currentMouse.y - resizeInitialMouseScreen.y
        let minW = win.minSize.width
        let minH = win.minSize.height
        let initial = resizeInitialWindowFrame

        var newLeft = initial.minX
        var newRight = initial.maxX
        var newBottom = initial.minY
        var newTop = initial.maxY

        switch activeResizeZone {
        case .right:
            newRight = max(initial.minX + minW, initial.maxX + dx)
        case .left:
            newLeft = min(initial.maxX - minW, initial.minX + dx)
        case .top:
            newTop = max(initial.minY + minH, initial.maxY + dy)
        case .bottom:
            newBottom = min(initial.maxY - minH, initial.minY + dy)
        case .bottomRight:
            newRight = max(initial.minX + minW, initial.maxX + dx)
            newBottom = min(initial.maxY - minH, initial.minY + dy)
        case .bottomLeft:
            newLeft = min(initial.maxX - minW, initial.minX + dx)
            newBottom = min(initial.maxY - minH, initial.minY + dy)
        case .topRight:
            newRight = max(initial.minX + minW, initial.maxX + dx)
            newTop = max(initial.minY + minH, initial.maxY + dy)
        case .topLeft:
            newLeft = min(initial.maxX - minW, initial.minX + dx)
            newTop = max(initial.minY + minH, initial.maxY + dy)
        case .none:
            return
        }

        var targetWidth = max(newRight - newLeft, minW)
        var targetHeight = max(newTop - newBottom, minH)

        // 拖拽四个角落时：默认自动按源画面宽高比等比缩放（按住 Option 键可解除比例锁定自由拉伸）
        let lockAspect = activeResizeZone.isCorner && !event.modifierFlags.contains(.option) && resizeAspectRatio > 0.1
        if lockAspect {
            targetHeight = max(round(targetWidth / resizeAspectRatio), minH)
            targetWidth = max(round(targetHeight * resizeAspectRatio), minW)

            switch activeResizeZone {
            case .bottomRight:
                newRight = initial.minX + targetWidth
                newBottom = initial.maxY - targetHeight
            case .bottomLeft:
                newLeft = initial.maxX - targetWidth
                newBottom = initial.maxY - targetHeight
            case .topRight:
                newRight = initial.minX + targetWidth
                newTop = initial.minY + targetHeight
            case .topLeft:
                newLeft = initial.maxX - targetWidth
                newTop = initial.minY + targetHeight
            default:
                break
            }
        }

        let finalRect = NSRect(
            x: newLeft,
            y: newBottom,
            width: max(newRight - newLeft, minW),
            height: max(newTop - newBottom, minH)
        )
        win.setFrame(finalRect, display: true, animate: false)
    }

    // MARK: - 鼠标右键点击反向交互

    override func rightMouseDown(with event: NSEvent) {
        if session.isInteractiveMode && (window as? PiPWindow)?.isPeeking != true {
            let localPoint = convert(event.locationInWindow, from: nil)
            if let normPoint = session.renderView.normalizedVideoPoint(from: localPoint) {
                if session.isVNCSession {
                    session.vncClient?.sendMouseClick(
                        normalizedPoint: normPoint,
                        isRightClick: true,
                        clickCount: 1
                    )
                    return
                } else {
                    let targetRect = session.currentTargetQuartzRect()
                    InteractionForwarder.shared.forwardClick(
                        normalizedPoint: normPoint,
                        targetQuartzRect: targetRect,
                        sourcePID: session.sourcePID,
                        isRightClick: true,
                        clickCount: 1
                    )
                    return
                }
            }
        }
        super.rightMouseDown(with: event)
    }

    // MARK: - 滚轮手势交互（源窗口/VNC 滚动透传 / ⌥+滚轮缩放画中画 / ⌘+滚轮调节透明度）

    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags.contains(.option), let win = window as? PiPWindow {
            let scaleDelta: CGFloat = event.scrollingDeltaY > 0 ? 1.05 : 0.95
            win.scaleWindow(by: scaleDelta)
            return
        }

        if flags.contains(.command) {
            let delta = Double(event.scrollingDeltaY) * 0.008
            session.opacity = min(max(session.opacity + delta, 0.25), 1.0)
            return
        }

        guard (window as? PiPWindow)?.isPeeking != true else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        if let normPoint = session.renderView.normalizedVideoPoint(from: localPoint) {
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            let dx = Int32(event.scrollingDeltaX * factor)
            let dy = Int32(event.scrollingDeltaY * factor)
            guard dx != 0 || dy != 0 else { return }

            if session.isVNCSession {
                session.vncClient?.sendMouseScroll(normalizedPoint: normPoint, deltaX: dx, deltaY: dy)
            } else {
                let targetRect = session.currentTargetQuartzRect()
                InteractionForwarder.shared.forwardScroll(
                    normalizedPoint: normPoint,
                    targetQuartzRect: targetRect,
                    sourcePID: session.sourcePID,
                    deltaX: dx,
                    deltaY: dy
                )
            }
        }
    }

    // MARK: - 键盘按键反向透传

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, session.isPreviewExpanded, let win = window as? PiPWindow {
            win.dismissPreview()
            return
        }
        if session.isInteractiveMode {
            if session.isVNCSession {
                session.vncClient?.sendKeyEvent(keyCode: event.keyCode, characters: event.characters, isDown: true)
                return
            } else if InteractionForwarder.shared.forwardKeyEvent(event, toPID: session.sourcePID) {
                return
            }
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if session.isInteractiveMode && session.isVNCSession {
            session.vncClient?.sendKeyEvent(keyCode: event.keyCode, characters: event.characters, isDown: false)
            return
        }
        super.keyUp(with: event)
    }
}

/// 模块一：跨越所有桌面且永远置顶的自定义画中画 NSWindow
final class PiPWindow: NSWindow {
    let session: CaptureSessionModel
    var onUserResize: ((NSSize) -> Void)?
    var hoverPreviewEnabled = true {
        didSet { if !hoverPreviewEnabled && isPeeking { dismissPreview() } else if !hoverPreviewEnabled { cancelPendingPreview() } }
    }
    private var previewTask: Task<Void, Never>?
    private var smallFrame: CGRect?
    private var originalInteraction: Bool?
    var persistentFrame: CGRect { smallFrame ?? frame }
    var isPeeking: Bool { smallFrame != nil && originalInteraction == nil }
    private var suppressHoverUntilExit = false

    func scheduleHoverPreview() {
        guard hoverPreviewEnabled, !ignoresMouseEvents, !suppressHoverUntilExit,
              (!session.isInteractiveMode || !isKeyWindow), smallFrame == nil, previewTask == nil,
              NSEvent.pressedMouseButtons == 0 else { return }
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard let self, !Task.isCancelled else { return }
            self.previewTask = nil
            let point = NSEvent.mouseLocation
            let center = self.frame.insetBy(dx: 16, dy: max(HoverToolbarMetrics.topBand, HoverToolbarMetrics.bottomBand))
            guard self.isVisible, center.contains(point), NSEvent.pressedMouseButtons == 0,
                  (!self.session.isInteractiveMode || !self.isKeyWindow) else { return }
            self.expandPreview()
        }
    }

    func cancelPendingPreview() {
        previewTask?.cancel()
        previewTask = nil
    }

    func pointerLeftPreview() {
        cancelPendingPreview()
        guard !frame.contains(NSEvent.mouseLocation) else { return }
        suppressHoverUntilExit = false
        if isPeeking { dismissPreview(suppressHover: false) }
    }

    private func expandPreview() {
        guard smallFrame == nil, let screen = screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let base = frame
        let scale = min(1.65, visible.width / base.width, visible.height / base.height)
        guard scale > 1.10 else { return }
        let proposed = CGRect(x: base.midX - base.width * scale / 2, y: base.midY - base.height * scale / 2,
                              width: base.width * scale, height: base.height * scale)
        smallFrame = base
        session.isPreviewExpanded = true
        setFrame(FloatLayout.Placement.fit(proposed, in: visible, minimum: minSize), display: true)
    }

    func togglePinnedPreview() {
        if smallFrame != nil && !isPeeking { dismissPreview(); return }
        if smallFrame == nil { expandPreview() }
        if isPeeking { pinPreview() }
    }

    func pinPreview() {
        guard isPeeking else { return }
        originalInteraction = session.isInteractiveMode
        session.isPreviewPinned = true
        if session.isVNCSession {
            session.isInteractiveMode = true
        } else if session.sourcePID != nil {
            let allowed = InteractionForwarder.shared.checkAccessibilityPermission(promptIfNeeded: false)
            session.isInteractiveMode = allowed
            if !allowed { session.showToast("开启辅助功能权限后可操作源窗口") }
        } else if !session.isStaticScreenshot {
            session.showToast("此来源仅支持预览")
        }
        if let contentView { makeKey(); makeFirstResponder(contentView) }
    }

    func dismissPreview(suppressHover: Bool = true, restoreInteraction: Bool = true) {
        cancelPendingPreview()
        guard let smallFrame else { return }
        suppressHoverUntilExit = suppressHover && smallFrame.contains(NSEvent.mouseLocation)
        self.smallFrame = nil
        if restoreInteraction, let originalInteraction { session.isInteractiveMode = originalInteraction }
        originalInteraction = nil
        session.isPreviewPinned = false
        session.isPreviewExpanded = false
        setFrame(smallFrame, display: true)
    }

    init(session: CaptureSessionModel) {
        self.session = session

        let baseWidth: CGFloat = 460
        let ratio = max(session.aspectRatio.height / max(session.aspectRatio.width, 1), 0.35)
        let baseHeight = min(max(baseWidth * ratio, 180), 540)

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1440, height: 900)
        let initialRect = NSRect(
            x: screenFrame.maxX - baseWidth - 36,
            y: screenFrame.minY + 48,
            width: baseWidth,
            height: baseHeight
        )

        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )

        configureMagicWindowProperties()
        setupContentAndBindings(initialRect: initialRect)
    }

    private func configureMagicWindowProperties() {
        self.level = .floating
        self.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .fullScreenAuxiliary,
            .ignoresCycle
        ]
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = true
        self.isMovableByWindowBackground = false
        self.acceptsMouseMovedEvents = true
        self.minSize = NSSize(width: 220, height: 130)
        self.isReleasedWhenClosed = false
    }

    private func setupContentAndBindings(initialRect: NSRect) {
        let container = PiPContainerView(session: session, frame: NSRect(origin: .zero, size: initialRect.size))
        self.contentView = container
        container.updateBorderAppearance()

        alphaValue = CGFloat(session.opacity)
        level = session.floatAboveFullScreen ? .screenSaver : .floating
        session.onPreviewRequested = { [weak self] in self?.togglePinnedPreview() }

        session.onOpacityChanged = { [weak self] newOpacity in
            self?.alphaValue = CGFloat(newOpacity)
        }

        session.onClickThroughChanged = { [weak self] clickThrough in
            guard let self = self else { return }
            self.ignoresMouseEvents = clickThrough
            if clickThrough {
                self.dismissPreview(restoreInteraction: false)
                self.session.isHovering = false
                self.alphaValue = min(self.alphaValue, 0.88)
            } else {
                self.alphaValue = CGFloat(self.session.opacity)
            }
        }

        session.onInteractiveModeChanged = { [weak container] _ in
            container?.updateBorderAppearance()
        }

        session.onWindowLevelChanged = { [weak self] aboveFullScreen in
            self?.level = aboveFullScreen ? .screenSaver : .floating
        }

        session.onFitAspectRatioRequested = { [weak self] in
            self?.fitToVideoAspectRatio()
        }

        session.onResizePresetRequested = { [weak self] targetWidth in
            self?.resizeToPresetWidth(targetWidth)
        }
    }

    /// 按当前视频/贴图源的真实宽高比贴合窗口高度，消除黑边
    func fitToVideoAspectRatio() {
        let dims = session.renderView.currentVideoDimensions
        guard dims.width > 10, dims.height > 10 else { return }
        let ratio = dims.height / dims.width
        var newFrame = frame
        let newHeight = max(round(newFrame.width * ratio), minSize.height)
        newFrame.origin.y += (newFrame.height - newHeight)
        newFrame.size.height = newHeight
        applyUserResize(newFrame, animate: true)
    }

    /// 按指定预设宽度（320 / 480 / 720 / 960）及源画面真实比例一键调整窗口尺寸
    func resizeToPresetWidth(_ targetWidth: CGFloat) {
        let dims = session.renderView.currentVideoDimensions
        let ratio = (dims.width > 10 && dims.height > 10)
            ? (dims.height / dims.width)
            : (frame.height / max(frame.width, 1))
        let targetHeight = max(round(targetWidth * ratio), minSize.height)

        var newFrame = frame
        newFrame.origin.x -= (targetWidth - newFrame.width) / 2.0
        newFrame.origin.y -= (targetHeight - newFrame.height) / 2.0
        newFrame.size = NSSize(width: targetWidth, height: targetHeight)
        applyUserResize(newFrame, animate: true)
    }

    /// 按比例无级缩放画中画窗口（以窗口中心为锚点）
    func scaleWindow(by factor: CGFloat) {
        var newFrame = frame
        let newWidth = min(max(newFrame.width * factor, minSize.width), 1600)
        let actualFactor = newWidth / newFrame.width
        let newHeight = min(max(newFrame.height * actualFactor, minSize.height), 1200)

        newFrame.origin.x -= (newWidth - newFrame.width) / 2.0
        newFrame.origin.y -= (newHeight - newFrame.height) / 2.0
        newFrame.size = NSSize(width: newWidth, height: newHeight)
        applyUserResize(newFrame, animate: false)
    }

    private func applyUserResize(_ newFrame: NSRect, animate: Bool) {
        let previousSize = frame.size
        setFrame(newFrame, display: true, animate: animate)
        if smallFrame == nil, frame.size != previousSize { onUserResize?(frame.size) }
    }

    override var canBecomeKey: Bool {
        return !ignoresMouseEvents
    }

    override var canBecomeMain: Bool {
        return false
    }
}
