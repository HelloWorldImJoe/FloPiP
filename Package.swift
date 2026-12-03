// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FloPiP",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "FloPiP", targets: ["FloPiP"])
    ],
    targets: [
        .target(name: "VirtualDisplayBridge", publicHeadersPath: "include",
                cSettings: [.unsafeFlags(["-fobjc-arc"])],
                linkerSettings: [.linkedFramework("CoreGraphics")]),
        .executableTarget(
            name: "FloPiP",
            dependencies: ["VirtualDisplayBridge"],
            path: "Sources/FloPiP",
            exclude: ["Resources/AppIcon.icns"],
            resources: [.copy("Resources/AppIcon.png")]
        )
    ]
)
