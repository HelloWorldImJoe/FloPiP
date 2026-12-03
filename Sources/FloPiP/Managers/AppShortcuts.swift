import AppKit

// Store the displayed character and only the four shortcut modifiers, not device-specific flags.
struct AppKeyChord: Codable, Equatable {
    let key: String
    let modifiers: UInt

    static let supportedModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    static let closeWindow = Self(key: "w", modifiers: NSEvent.ModifierFlags.command.rawValue)

    init(key: String, modifiers: UInt) {
        self.key = key
        self.modifiers = modifiers
    }

    init?(event: NSEvent) {
        guard let key = event.charactersIgnoringModifiers?.lowercased(),
              key.utf8.count == 1, let byte = key.utf8.first,
              (97...122).contains(byte) || (48...57).contains(byte) else { return nil }
        self.init(key: key, modifiers: event.modifierFlags.intersection(Self.supportedModifiers).rawValue)
    }

    var hasTwoModifiers: Bool { modifiers.nonzeroBitCount >= 2 }

    var label: String {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        return [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { flags.contains($0.0) }.map { $0.1 }.joined() + key.uppercased()
    }
}

enum AppShortcut: String, CaseIterable, Identifiable {
    case closeFloat, screenshot, clipboard, vnc, clickThrough, liveRegion, frontWindow, hideWhileHeld

    var id: String { rawValue }

    var title: String {
        switch self {
        case .closeFloat: "关闭当前悬浮窗"
        case .screenshot: "截屏贴图"
        case .clipboard: "剪贴板贴图"
        case .vnc: "连接 VNC"
        case .clickThrough: "切换全部鼠标穿透"
        case .liveRegion: "框选实时区域"
        case .frontWindow: "悬浮当前窗口"
        case .hideWhileHeld: "按住临时隐藏全部浮窗"
        }
    }

    private static let frontWindowChord = AppKeyChord(key: "p", modifiers: NSEvent.ModifierFlags([.option, .command]).rawValue)

    var defaultChord: AppKeyChord {
        let key: String
        switch self {
        case .closeFloat: return .closeWindow
        case .screenshot: key = "s"
        case .clipboard: key = "v"
        case .vnc: key = "k"
        case .clickThrough: key = "p"
        case .liveRegion: key = "r"
        case .frontWindow: return Self.frontWindowChord
        case .hideWhileHeld: return AppKeyChord(key: "h", modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue)
        }
        return AppKeyChord(key: key, modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue)
    }
}
