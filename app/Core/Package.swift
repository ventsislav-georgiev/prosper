// swift-tools-version: 6.0
import PackageDescription

// ProsperCore (#2557): the platform-neutral half of Prosper. Launcher command
// logic (calc, units, time zones, currency, emoji, frecency, unified-search
// scoring, the AppKit-free router steps) plus the platform-service protocols
// (Sources/ProsperCore/PlatformServices.swift) that each OS implements.
//
// Its own package, with NO dependencies, so a Windows build resolves nothing of
// the Mac app's (MLX, Sparkle, libghostty, GRDB, ...). Sources import Foundation
// only: no AppKit, SwiftUI, Carbon, CoreGraphics, ApplicationServices,
// UniformTypeIdentifiers, os, Combine or CryptoKit, and nothing Darwin-only
// outside `#if canImport(Darwin)`. The Mac app takes it as a local path
// dependency (app/Package.swift); `swift test` in this directory runs its tests
// standalone.
let package = Package(
    name: "ProsperCore",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ProsperCore", targets: ["ProsperCore"]),
    ],
    targets: [
        .target(name: "ProsperCore"),
        .testTarget(
            name: "ProsperCoreTests",
            dependencies: ["ProsperCore"]
        ),
    ]
)
