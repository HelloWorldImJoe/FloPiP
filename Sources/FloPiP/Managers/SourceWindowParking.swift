import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import VirtualDisplayBridge

/// Owns the display for each parked source, never changes the source window's size,
/// and keeps the display alive until the AX move back has been verified.
@MainActor
final class SourceWindowParking {
    static let shared = SourceWindowParking()

    enum Outcome: Equatable { case parked, skipped, failed(String) }
    private struct Ticket {
        let owner: UUID
        let pid: pid_t
        let element: AXUIElement
        let original: CGRect
        let homeDisplay: CGDirectDisplayID
        let display: CGDirectDisplayID
        let displayOwner: AnyObject
        let onRelease: () -> Void
        var hasMoved = false
    }

    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private let getWindow: GetWindow? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindow.self)
    }()
    private var tickets: [CGWindowID: Ticket] = [:]
    private var nextSerial = UInt32.random(in: 1..<UInt32.max / 2)
    private var retry: Task<Void, Never>?

    var displayIDs: Set<CGDirectDisplayID> { Set(tickets.values.map(\.display)) }

    func park(id: CGWindowID, pid: pid_t, owner: UUID, onRelease: @escaping () -> Void) async -> Outcome {
        guard !Task.isCancelled, pid != ProcessInfo.processInfo.processIdentifier else { return .skipped }
        guard tickets[id] == nil else { return .failed("此源窗口已有保活屏") }
        guard tickets.count < 2 else { return .failed("保活屏已满，继续使用普通捕获") }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            return .failed("保活屏需授予屏幕录制和辅助功能权限")
        }
        guard let row = windowInfo(id, pid: pid),
              (row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let element = windowElement(id, pid: pid),
              !flag(element, "AXFullScreen"), !flag(element, kAXMinimizedAttribute),
              canMove(element), let original = frame(of: element) else { return .failed("仅可移走当前桌面上未全屏、未最小化的普通窗口") }
        let displays = physicalBounds()
        guard let home = displays.max(by: { area($0.1.intersection(original)) < area($1.1.intersection(original)) }),
              area(home.1.intersection(original)) > 0 else { return .skipped }
        let mode = CGDisplayCopyDisplayMode(home.0)
        let scale: UInt32 = (mode.map { $0.pixelWidth >= $0.width * 2 } ?? false) ? 2 : 1
        let width = max(original.width, home.1.width).rounded(.up) + 48
        let height = max(original.height, home.1.height).rounded(.up) + 64
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              width * CGFloat(scale) <= 8192, height * CGFloat(scale) <= 8192 else {
            return .failed("源窗口尺寸超出保活屏支持范围")
        }
        var display: CGDirectDisplayID = 0
        nextSerial &+= 1
        let hz = mode?.refreshRate ?? 0
        guard let resource = OFMCreateVirtualDisplay(UInt32(width), UInt32(height), scale, hz > 0 ? hz : 60,
                                                     nextSerial, &display) else {
            return .failed("此系统未能创建保活屏，继续使用普通捕获")
        }
        tickets[id] = Ticket(owner: owner, pid: pid, element: element, original: original,
                             homeDisplay: home.0, display: display, displayOwner: resource as AnyObject, onRelease: onRelease)
        var parked = false
        defer { if !parked, tickets[id]?.display == display { restore(id: id, owner: owner) } }

        for _ in 0..<12 {
            if CGDisplayIsOnline(display) != 0, !CGDisplayBounds(display).isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, tickets[id]?.display == display else { return .skipped }
        }
        guard !Task.isCancelled, tickets[id]?.display == display,
              CGDisplayIsOnline(display) != 0, arrange(display),
              windowInfo(id, pid: pid) != nil, let current = frame(of: element),
              near(current.origin, original.origin), current.size == original.size else {
            return .failed("源窗口已移动或保活屏不可用，未移走源窗口")
        }
        let bounds = CGDisplayBounds(display)
        let origin = CGPoint(x: bounds.minX + 24, y: bounds.minY + 40)
        let destination = CGRect(origin: origin, size: original.size)
        guard bounds.insetBy(dx: 4, dy: 4).contains(destination),
              !physicalBounds().contains(where: { $0.1.intersects(destination) }) else {
            return .failed("保活屏与现有显示器重叠，未移走源窗口")
        }
        // Record before AX: an application can accept a move and report it later.
        tickets[id]?.hasMoved = true
        guard setPosition(element, origin) else { return .failed("源应用未接受移动，继续使用普通捕获") }
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, tickets[id]?.display == display else { return .skipped }
            if let actual = frame(of: element), near(actual.origin, origin),
               bounds.contains(actual),
               capturePlacement(id: id, owner: owner) != nil {
                parked = true
                return .parked
            }
        }
        return .failed("未确认源窗口到达保活屏，已尝试恢复原位置")
    }

    func restore(id: CGWindowID, owner: UUID? = nil, raise: Bool = false) {
        guard let ticket = tickets[id], owner == nil || ticket.owner == owner else { return }
        guard ticket.hasMoved, windowInfo(id, pid: ticket.pid) != nil else {
            release(id: id)
            return
        }
        let destination = restoreOrigin(ticket)
        let before = frame(of: ticket.element)
        if let before, near(before.origin, destination) {
            release(id: id)
        } else if let before, !CGDisplayBounds(ticket.display).intersects(before),
                  physicalBounds().contains(where: { $0.1.contains(CGPoint(x: before.midX, y: before.midY)) }) {
            // The user or macOS already moved the source back to a regular display.
            release(id: id)
        } else {
            if setPosition(ticket.element, destination), let after = frame(of: ticket.element),
               (near(after.origin, destination) || physicalBounds().contains(where: {
                   $0.1.contains(CGPoint(x: after.midX, y: after.midY))
               })) {
                release(id: id)
            } else {
                scheduleRestoreRetry(id: id)
            }
        }
        if raise, tickets[id] == nil { _ = AXUIElementPerformAction(ticket.element, kAXRaiseAction as CFString) }
    }

    func isManaging(id: CGWindowID, owner: UUID) -> Bool { tickets[id]?.owner == owner }

    struct CapturePlacement {
        let displayID: CGDirectDisplayID
        let sourceRect: CGRect
    }

    /// Resolve against WindowServer, not AX coordinates alone: AX may acknowledge a move
    /// before the compositor has assigned the window to its new display.
    func capturePlacement(id: CGWindowID, owner: UUID) -> CapturePlacement? {
        guard let ticket = tickets[id], ticket.owner == owner, ticket.hasMoved,
              CGDisplayIsActive(ticket.display) != 0,
              let row = windowInfo(id, pid: ticket.pid),
              (row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              let bounds = row[kCGWindowBounds as String] as? [String: Any],
              let window = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              let crop = Self.displayLocalCrop(window: window, display: CGDisplayBounds(ticket.display)) else { return nil }
        return CapturePlacement(displayID: ticket.display, sourceRect: crop)
    }

    nonisolated static func displayLocalCrop(window: CGRect, display: CGRect) -> CGRect? {
        guard !window.isEmpty, !display.isEmpty, display.contains(window) else { return nil }
        return window.offsetBy(dx: -display.minX, dy: -display.minY)
    }


    private func release(id: CGWindowID) {
        let ticket = tickets.removeValue(forKey: id)
        pendingRestores.remove(id)
        ticket?.onRelease()
    }

    private var pendingRestores: Set<CGWindowID> = []

    private func scheduleRestoreRetry(id: CGWindowID) {
        pendingRestores.insert(id)
        guard retry == nil else { return }
        retry = Task { [weak self] in
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled else { return }
                let ids = self.pendingRestores
                self.pendingRestores.removeAll()
                for id in ids { self.restore(id: id) }
                if self.pendingRestores.isEmpty { break }
            }
            self?.retry = nil
        }
    }

    func restore(pid: pid_t) {
        let ids = tickets.compactMap { $0.value.pid == pid ? $0.key : nil }
        for id in ids { restore(id: id) }
    }

    func restoreAll() {
        for id in Array(tickets.keys) { restore(id: id) }
    }

    func reconcileDisplays() {
        for (id, ticket) in Array(tickets) where CGDisplayIsOnline(ticket.display) == 0 && ticket.hasMoved {
            restore(id: id)
        }
    }

    private func arrange(_ display: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsMain(display) == 0, CGDisplayIsInMirrorSet(display) == 0,
              let edge = onlineDisplays().filter({ $0 != display && CGDisplayIsActive($0) != 0 }).map(CGDisplayBounds)
                .max(by: { $0.maxX < $1.maxX }) else { return false }
        let originalMain = CGMainDisplayID()
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayOrigin(config, display, Int32(edge.maxX), Int32(edge.minY)) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success && CGMainDisplayID() == originalMain
    }

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func physicalBounds() -> [(CGDirectDisplayID, CGRect)] {
        let parked = displayIDs
        return onlineDisplays().filter { !parked.contains($0) && CGDisplayIsActive($0) != 0 }.map { ($0, CGDisplayBounds($0)) }
    }

    private func restoreOrigin(_ ticket: Ticket) -> CGPoint {
        let screens = physicalBounds()
        if let home = screens.first(where: { $0.0 == ticket.homeDisplay })?.1,
           home.contains(CGPoint(x: ticket.original.midX, y: ticket.original.midY)) { return ticket.original.origin }
        guard let fallback = screens.first(where: { $0.0 == CGMainDisplayID() })?.1 ?? screens.first?.1 else {
            return ticket.original.origin
        }
        return CGPoint(x: fallback.minX + 28, y: fallback.minY + 50)
    }

    private func windowInfo(_ id: CGWindowID, pid: pid_t) -> [String: Any]? {
        let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        return rows?.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id &&
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
    }

    private func windowElement(_ id: CGWindowID, pid: pid_t) -> AXUIElement? {
        guard let getWindow else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement] else { return nil }
        for window in windows {
            var windowID: CGWindowID = 0
            if getWindow(window, &windowID) == .success, windowID == id {
                AXUIElementSetMessagingTimeout(window, 0.25)
                return window
            }
        }
        return nil
    }

    private func flag(_ window: AXUIElement, _ attribute: String) -> Bool {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, attribute as CFString, &raw) == .success else { return false }
        return (raw as? NSNumber)?.boolValue ?? false
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var dimensions: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &dimensions) == .success,
              let position, let dimensions, CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(dimensions) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func canMove(_ window: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    private func setPosition(_ window: AXUIElement, _ origin: CGPoint) -> Bool {
        var origin = origin
        guard let value = AXValueCreate(.cgPoint, &origin) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    private func near(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool { abs(lhs.x - rhs.x) <= 3 && abs(lhs.y - rhs.y) <= 3 }
    private func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}
