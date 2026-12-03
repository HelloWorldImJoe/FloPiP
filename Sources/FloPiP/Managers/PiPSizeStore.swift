import CoreGraphics
import Foundation

/// User-chosen window sizes, independent of the list of currently open sessions.
struct PiPSizeStore {
    private let defaults: UserDefaults
    private let storageKey = "OpenFloatMac.PiPWindowSizes.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func size(for key: String) -> CGSize? {
        guard let values = defaults.dictionary(forKey: storageKey)?[key] as? [Double],
              values.count == 2 else { return nil }
        let size = CGSize(width: values[0], height: values[1])
        return Self.isValid(size) ? size : nil
    }

    func save(_ size: CGSize, for key: String) {
        guard Self.isValid(size), self.size(for: key) != size else { return }
        var sizes = defaults.dictionary(forKey: storageKey) ?? [:]
        sizes[key] = [Double(size.width), Double(size.height)]
        defaults.set(sizes, forKey: storageKey)
    }

    static func fittedSize(_ size: CGSize, minimum: CGSize, available: CGSize) -> CGSize {
        let scale = min(1, available.width / size.width, available.height / size.height)
        return CGSize(
            width: min(available.width, max(minimum.width, size.width * scale)),
            height: min(available.height, max(minimum.height, size.height * scale))
        )
    }

    static func isValid(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }
}
