import AppKit
import SwiftUI

@MainActor
struct AppBrand {
    static let icon: NSImage? = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "AppIcon", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()
}

struct AppBrandMark: View {
    let size: CGFloat

    var body: some View {
        Group {
            if let icon = AppBrand.icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "pip.fill")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(DashboardPalette.blue)
            }
        }
        .frame(width: size, height: size)
    }
}

enum DashboardPalette {
    static let blue = adaptive(light: 0x0068C6, dark: 0x66B9FF)
    static let canvas = adaptive(light: 0xF5F7FA, dark: 0x1C1E22)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x24262B)
    static let sidebar = adaptive(light: 0xEEF1F6, dark: 0x202227)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255,
                           alpha: 1)
        })
    }
}
