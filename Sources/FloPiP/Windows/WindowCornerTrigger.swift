import AppKit
import CoreGraphics

/// Offers a mouse-only shortcut without activating FloPiP or its source app.
@MainActor
final class WindowCornerTrigger: NSObject {
    private struct Target: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
    }

    private static let dwell: TimeInterval = 0.55
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let onSelect: (CGWindowID, pid_t) -> Void
    private var timer: Timer?
    private var anchor: CGPoint?
    private var nextLookup = TimeInterval.zero
    private var target: Target?
    private var visibleCorner: CGRect?
    private var panel: NSPanel?

    init(onSelect: @escaping (CGWindowID, pid_t) -> Void) {
        self.onSelect = onSelect
        super.init()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled else {
            timer?.invalidate()
            timer = nil
            reset()
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, target: self, selector: #selector(update), userInfo: nil, repeats: true)
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func reset() {
        target = nil
        visibleCorner = nil
        anchor = nil
        panel?.orderOut(nil)
    }

    @objc private func update() {
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(cursor) }),
              let top = WindowCornerGeometry.quartzOriginY else {
            reset()
            return
        }
        let point = WindowCornerGeometry.quartzPoint(cursor, originY: top)
        if let target, let panel, let visibleCorner {
            // Keep the chip alive while crossing the small gap between the corner and button.
            let approach = WindowCornerGeometry.approach(corner: visibleCorner, chip: panel.frame)
            guard panel.isVisible,
                  approach.contains(cursor),
                  topWindow(at: point) == target else {
                reset()
                return
            }
            return
        }

        guard NSEvent.pressedMouseButtons == 0 else { reset(); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let anchor, abs(anchor.x - point.x) <= 9, abs(anchor.y - point.y) <= 9 else {
            anchor = point
            nextLookup = now + Self.dwell
            return
        }
        guard now >= nextLookup else { return }
        nextLookup = now + 0.45
        let snapshot = windowSnapshot()
        guard let candidate = topWindow(at: point, in: snapshot) else { return }
        let window = WindowCornerGeometry.appKitRect(candidate.frame, originY: top)
        let visible = window.intersection(screen.visibleFrame)
        guard let corner = WindowCornerGeometry.hotZone(visible: visible), corner.contains(cursor),
              let chip = WindowCornerGeometry.chipFrames(visible: visible, cursor: cursor).first(where: { chip in
                  // Do not offer the button on a different window, including in partially covered corners.
                  WindowCornerGeometry.probePoints(chip).allSatisfy {
                      topWindow(at: WindowCornerGeometry.quartzPoint($0, originY: top), in: snapshot) == candidate
                  }
              }) else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        target = candidate
        visibleCorner = corner
        panel.setFrame(chip, display: true)
        panel.orderFrontRegardless()
    }

    private func windowSnapshot() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
    }

    private func topWindow(at point: CGPoint, in snapshot: [[String: Any]]? = nil) -> Target? {
        let triggerNumber = panel?.isVisible == true ? panel?.windowNumber : nil
        for row in snapshot ?? windowSnapshot() {
            guard let number = row[kCGWindowNumber as String] as? NSNumber,
                  number.intValue != triggerNumber,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point),
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0 else { continue }

            // The first covering surface wins, including one that is not eligible for capture.
            guard (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID, frame.width >= 100, frame.height >= 80,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy != .prohibited else { return nil }
            return Target(id: number.uint32Value, pid: pid, frame: frame)
        }
        return nil
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: WindowCornerGeometry.chipSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let material = NSVisualEffectView(frame: CGRect(origin: .zero, size: WindowCornerGeometry.chipSize))
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 7
        material.layer?.masksToBounds = true
        material.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.88).cgColor
        material.layer?.borderWidth = 1
        material.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        let button = CornerButton(frame: material.bounds)
        button.bezelStyle = .inline
        button.isBordered = false
        let symbol = NSImage(systemSymbolName: "pip.enter", accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)
        button.image = symbol?.withSymbolConfiguration(.init(pointSize: 14, weight: .semibold)) ?? symbol
        if button.image == nil { button.title = "↗" }
        button.imagePosition = button.image == nil ? .noImage : .imageOnly
        button.contentTintColor = .white
        button.toolTip = "悬浮此窗口"
        button.setAccessibilityLabel("悬浮此窗口")
        button.target = self
        button.action = #selector(selectTarget)
        material.addSubview(button)
        panel.contentView = material
        return panel
    }

    @objc private func selectTarget() {
        let cursor = NSEvent.mouseLocation
        let primaryTop = WindowCornerGeometry.quartzOriginY
        let selected = target
        let valid = panel?.frame.contains(cursor) == true && primaryTop.map {
            topWindow(at: WindowCornerGeometry.quartzPoint(cursor, originY: $0)) == selected
        } == true
        reset()
        guard valid, let selected else { return }
        onSelect(selected.id, selected.pid)
    }
}

private final class CornerButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// All placement is relative to the visible slice on the mouse's screen, not the raw WindowServer frame.
enum WindowCornerGeometry {
    static let chipSize = CGSize(width: 34, height: 28)

    @MainActor static var quartzOriginY: CGFloat? {
        (NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == CGMainDisplayID()
        } ?? NSScreen.screens.first)?.frame.maxY
    }

    static func quartzPoint(_ point: CGPoint, originY: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: originY - point.y)
    }

    static func appKitRect(_ rect: CGRect, originY: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: originY - rect.maxY, width: rect.width, height: rect.height)
    }

    static func hotZone(visible: CGRect) -> CGRect? {
        guard !visible.isNull, visible.width >= chipSize.width + 12, visible.height >= chipSize.height + 12 else { return nil }
        let width = min(visible.width, 90.0), height = min(visible.height, 44.0)
        return CGRect(x: visible.maxX - width, y: visible.maxY - height, width: width, height: height)
    }

    static func chipFrames(visible: CGRect, cursor: CGPoint) -> [CGRect] {
        let available = visible.insetBy(dx: 6, dy: 6)
        guard hotZone(visible: visible) != nil else { return [] }
        let right = available.maxX - chipSize.width
        let aligned = min(right, max(available.minX, cursor.x - chipSize.width / 2))
        let upper = available.maxY - chipSize.height
        let lower = max(available.minY, upper - 29)
        return [(right, lower), (aligned, lower), (right, upper), (aligned, upper)].map { x, y in
            CGRect(origin: CGPoint(x: x, y: y), size: chipSize)
        }
    }

    static func approach(corner: CGRect, chip: CGRect) -> CGRect {
        corner.union(chip).insetBy(dx: -10, dy: -10)
    }

    static func probePoints(_ rect: CGRect) -> [CGPoint] {
        let inside = rect.insetBy(dx: 2, dy: 2)
        return [CGPoint(x: rect.midX, y: rect.midY),
                CGPoint(x: inside.minX, y: inside.minY), CGPoint(x: inside.maxX, y: inside.minY),
                CGPoint(x: inside.minX, y: inside.maxY), CGPoint(x: inside.maxX, y: inside.maxY)]
    }
}
