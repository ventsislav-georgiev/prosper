// swift-tools-version: 6.0
import PackageDescription

// ProsperCore (#2557): the platform-neutral half of Prosper. Launcher command
// logic (calc, units, time zones, currency, emoji, frecency, unified-search
// scoring, the AppKit-free router steps) plus the platform-service protocols
// (Sources/ProsperCore/PlatformServices.swift) that each OS implements.
//
// Its own package, so a Windows build resolves nothing of the Mac app's (MLX,
// Sparkle, libghostty, GRDB, ...). Sources import Foundation only: no AppKit,
// SwiftUI, Carbon, CoreGraphics, ApplicationServices, UniformTypeIdentifiers,
// os or Combine, and nothing Darwin-only outside `#if canImport(Darwin)`.
// #2560: the one dependency is swift-crypto, linked on Windows and Linux only:
// ClipboardCrypto imports CryptoKit where it exists (the Mac build never links
// swift-crypto) and swift-crypto's `Crypto`, the same API, elsewhere. The same
// version the app already resolves through swift-transformers (app/Package.resolved).
// The Mac app takes it as a local path dependency (app/Package.swift); `swift test`
// in this directory runs its tests standalone.
let package = Package(
    name: "ProsperCore",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ProsperCore", targets: ["ProsperCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", .upToNextMinor(from: "4.5.0")),
    ],
    targets: [
        .target(
            name: "ProsperCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.windows, .linux])),
            ]
        ),
        .testTarget(
            name: "ProsperCoreTests",
            dependencies: [
                "ProsperCore",
                // #2560: ClipboardCryptoTests builds its own boxes and keys, through the same module the core uses.
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.windows, .linux])),
            ]
        ),
    ]
)
