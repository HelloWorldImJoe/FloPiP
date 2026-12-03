import AppKit
import ScreenCaptureKit

struct FloatLayout: Codable, Identifiable {
    var id = UUID()
    var name: String
    var entries: [Entry]

    struct Entry: Codable, Identifiable {
        var id = UUID()
        var title: String
        var source: Source
        var placement: Placement
        var fps: Int
        var opacity: Double
        var aboveFullScreen: Bool
        var clickThrough: Bool
    }

    enum Source: Codable {
        case window(bundleID: String, title: String, id: CGWindowID, pid: pid_t, crop: CGRect?)
        case display(id: CGDirectDisplayID, crop: CGRect?)
        case vnc(profileID: UUID)
        case pin(Data)

        init?(descriptor: CaptureSourceDescriptor) {
            switch descriptor {
            case .window(let window): self.init(window: window, crop: nil)
            case .windowRegion(let window, let crop): self.init(window: window, crop: crop)
            case .display(let display, let crop): self = .display(id: display.displayID, crop: crop)
            case .vnc(let config): self = .vnc(profileID: config.id)
            case .pickerFilter(let filter, _, _, nil):
                guard #available(macOS 15.2, *) else { return nil }
                if filter.style == .window, filter.includedWindows.count == 1, let window = filter.includedWindows.first {
                    self.init(window: window, crop: nil)
                } else { return nil } // An opaque picker scope must not be restored as a broader display capture.
            case .pickerFilter, .staticImage: return nil // Pins are snapshotted only on explicit layout save.
            }
        }

        init?(window: SCWindow, crop: CGRect?) {
            guard let app = window.owningApplication, !app.bundleIdentifier.isEmpty else { return nil }
            self = .window(bundleID: app.bundleIdentifier, title: window.title ?? "", id: window.windowID, pid: app.processID, crop: crop)
        }

        func descriptor(in content: SCShareableContent?, profiles: [VNCConnectionConfig], title: String) -> CaptureSourceDescriptor? {
            switch self {
            case let .window(bundleID, title, id, pid, crop):
                let matchingApp = content?.windows.filter { $0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0 } ?? []
                let sameWindow = matchingApp.first { $0.windowID == id && $0.owningApplication?.processID == pid }
                let byTitle = title.isEmpty ? [] : matchingApp.filter { $0.title == title }
                guard let window = sameWindow ?? (byTitle.count == 1 ? byTitle.first : nil) else { return nil }
                return crop.map { .windowRegion(window, normalized: $0) } ?? .window(window)
            case let .display(id, crop):
                return content?.displays.first { $0.displayID == id }.map { .display($0, cropRect: crop) }
            case .vnc(let id):
                return profiles.first { $0.id == id }.map { .vnc($0) }
            case .pin(let data):
                return NSImage(data: data).map { .staticImage($0, title: title) }
            }
        }
    }

    struct Placement: Codable {
        var displayID: CGDirectDisplayID?
        var anchor: CGPoint
        var size: CGSize

        init(frame: CGRect) {
            let screen = Self.screen(containing: frame) ?? NSScreen.main
            let visible = screen?.visibleFrame ?? frame
            displayID = screen.flatMap(Self.displayID(for:))
            size = frame.size
            anchor = CGPoint(x: Self.unit((frame.minX - visible.minX) / max(1, visible.width - size.width)),
                             y: Self.unit((frame.minY - visible.minY) / max(1, visible.height - size.height)))
        }

        static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }

        static func screen(containing frame: CGRect) -> NSScreen? {
            NSScreen.screens.first { $0.visibleFrame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
        }

        static func fit(_ frame: CGRect, in visible: CGRect, minimum: CGSize) -> CGRect {
            let size = PiPSizeStore.fittedSize(frame.size, minimum: minimum, available: visible.size)
            return CGRect(x: max(visible.minX, min(frame.minX, visible.maxX - size.width)),
                          y: max(visible.minY, min(frame.minY, visible.maxY - size.height)),
                          width: size.width, height: size.height)
        }

        func restoredFrame(minimum: CGSize) -> CGRect {
            let screen = NSScreen.screens.first { Self.displayID(for: $0) == displayID } ?? NSScreen.main
            let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let size = PiPSizeStore.fittedSize(PiPSizeStore.isValid(size) ? size : minimum, minimum: minimum, available: visible.size)
            return CGRect(x: visible.minX + Self.unit(anchor.x) * max(0, visible.width - size.width),
                          y: visible.minY + Self.unit(anchor.y) * max(0, visible.height - size.height), width: size.width, height: size.height)
        }

        private static func unit(_ value: CGFloat) -> CGFloat { value.isFinite ? min(1, max(0, value)) : 0 }
    }
}

enum FloatLayoutStore {
    private static var url: URL {
        URL.applicationSupportDirectory.appending(path: "OpenFloatMac/float-layouts-v1.json")
    }

    static func load() -> [FloatLayout] {
        guard let data = try? Data(contentsOf: url), data.count <= 96 * 1_024 * 1_024 else { return [] }
        return (try? JSONDecoder().decode([FloatLayout].self, from: data)) ?? []
    }

    static func save(_ layouts: [FloatLayout]) throws {
        let data = try JSONEncoder().encode(layouts)
        guard data.count <= 96 * 1_024 * 1_024 else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
