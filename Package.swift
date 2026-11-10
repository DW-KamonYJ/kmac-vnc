// swift-tools-version:5.9
import PackageDescription

var targets: [Target] = [
    // System zlib (ships with macOS SDK and every Linux distro) — used by the ZRLE encoder.
    .systemLibrary(name: "CZlib", path: "Sources/CZlib"),

    // Platform-independent RFB (VNC) protocol engine: listener, handshake, VNC auth,
    // pixel-format translation and Raw / Hextile / ZRLE encoders.
    .target(name: "RFBCore", dependencies: ["CZlib"], path: "Sources/RFBCore"),

    // Synthetic-framebuffer server, used to test RFBCore on any OS (including Linux CI).
    .executableTarget(name: "vnc-testserver", dependencies: ["RFBCore"], path: "Sources/vnc-testserver"),

    .testTarget(name: "RFBCoreTests", dependencies: ["RFBCore"], path: "Tests/RFBCoreTests"),
]

var products: [Product] = [
    .library(name: "RFBCore", targets: ["RFBCore"]),
    .executable(name: "vnc-testserver", targets: ["vnc-testserver"]),
]

#if os(macOS)
// The real macOS server: ScreenCaptureKit capture + CGEvent input + menu-bar UI.
targets.append(.target(
    name: "CLegacyInput",
    path: "Sources/CLegacyInput",
    linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
))
targets.append(.executableTarget(
    name: "KMacVNC",
    dependencies: ["RFBCore", "CLegacyInput"],
    path: "Sources/KMacVNC",
    linkerSettings: [
        .linkedFramework("AppKit"),
        .linkedFramework("ScreenCaptureKit"),
        .linkedFramework("CoreMedia"),
        .linkedFramework("CoreVideo"),
        .linkedFramework("ApplicationServices"),
        .linkedFramework("Security"),
        .linkedFramework("Carbon"),   // TIS + UCKeyTranslate (keyboard layout)
    ]
))
products.append(.executable(name: "KMacVNC", targets: ["KMacVNC"]))
#endif

let package = Package(
    name: "KMacVNC",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets
)
