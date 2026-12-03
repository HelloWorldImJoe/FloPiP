import AppKit

/// 难点二实现：全屏透明框选窗口，像 macOS 原生截屏 (Cmd+Shift+4) 一样框选屏幕区域并传给 SCStreamConfiguration.sourceRect
final class RegionSelectionWindow: NSWindow {
    var onRegionSelected: ((CGRect, NSScreen) -> Void)?
    var onCancelled: (() -> Void)?

    private let targetScreen: NSScreen

    init(screen: NSScreen, prompt: String = "拖拽鼠标框选画中画区域 · 按 Esc 取消", allowedTopLeftRect: CGRect? = nil) {
        self.targetScreen = screen
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let overlayView = RegionOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        overlayView.prompt = prompt
        overlayView.allowedRect = allowedTopLeftRect.map {
            CGRect(x: $0.minX, y: screen.frame.height - $0.maxY, width: $0.width, height: $0.height)
        }
        overlayView.onComplete = { [weak self] viewRect in
            guard let self = self else { return }
            // ScreenCaptureKit 的 sourceRect 使用以屏幕左上角为原点 (Top-Left Origin) 的坐标系
            let screenHeight = self.targetScreen.frame.height
            let topLeftRect = CGRect(
                x: viewRect.origin.x,
                y: screenHeight - viewRect.origin.y - viewRect.height,
                width: viewRect.width,
                height: viewRect.height
            )
            self.orderOut(nil)
            self.onRegionSelected?(topLeftRect, self.targetScreen)
        }
        overlayView.onCancel = { [weak self] in
            self?.orderOut(nil)
            self?.onCancelled?()
        }
        self.contentView = overlayView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class RegionOverlayView: NSView {
    var prompt = ""
    var allowedRect: CGRect?
    var onComplete: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?

    private var startPoint: NSPoint?
    private var currentRect: NSRect?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        resetCursorRects()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(allowedRect ?? bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC 取消框选
            onCancel?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard (allowedRect ?? bounds).contains(point) else { return }
        startPoint = point
        currentRect = NSRect(origin: point, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = startPoint else { return }
        let raw = convert(event.locationInWindow, from: nil)
        let limit = allowedRect ?? bounds
        let current = CGPoint(x: min(limit.maxX, max(limit.minX, raw.x)),
                              y: min(limit.maxY, max(limit.minY, raw.y)))
        let minX = min(start.x, current.x)
        let minY = min(start.y, current.y)
        let width = abs(current.x - start.x)
        let height = abs(current.y - start.y)
        currentRect = NSRect(x: minX, y: minY, width: width, height: height)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let rect = currentRect, rect.width >= 40, rect.height >= 40 else {
            onCancel?()
            return
        }
        onComplete?(rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // 半透明暗色遮罩
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()

        if let allowedRect {
            NSColor.white.withAlphaComponent(0.52).setStroke()
            let outline = NSBezierPath(rect: allowedRect.insetBy(dx: 1, dy: 1))
            outline.setLineDash([5, 4], count: 2, phase: 0)
            outline.stroke()
        }

        // 顶部提示横幅
        let bannerText = prompt as NSString
        let bannerAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = bannerText.size(withAttributes: bannerAttrs)
        let bannerRect = NSRect(
            x: (bounds.width - textSize.width) / 2 - 18,
            y: bounds.height - 80,
            width: textSize.width + 36,
            height: 36
        )
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: bannerRect, xRadius: 10, yRadius: 10).fill()
        bannerText.draw(
            at: NSPoint(x: bannerRect.minX + 18, y: bannerRect.minY + (bannerRect.height - textSize.height) / 2),
            withAttributes: bannerAttrs
        )

        // 绘制当前框选区域
        if let rect = currentRect, rect.width > 2, rect.height > 2 {
            // 挖空选区
            NSColor.clear.setFill()
            rect.fill(using: .copy)

            // 选区高亮边框
            NSColor.systemCyan.setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 2.0
            path.stroke()

            // 显示实时宽高尺寸标签
            let sizeString = "\(Int(rect.width)) × \(Int(rect.height))" as NSString
            let sizeAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
                .foregroundColor: NSColor.white
            ]
            let labelSize = sizeString.size(withAttributes: sizeAttrs)
            let labelRect = NSRect(
                x: rect.minX,
                y: max(rect.minY - 28, 8),
                width: labelSize.width + 14,
                height: 22
            )
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: labelRect, xRadius: 5, yRadius: 5).fill()
            sizeString.draw(
                at: NSPoint(x: labelRect.minX + 7, y: labelRect.minY + 3),
                withAttributes: sizeAttrs
            )
        }
    }
}
