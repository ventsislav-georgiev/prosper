// swift-tools-version: 6.0
import PackageDescription

// ProsperExtensionKit (#2623, #2667): the extension API v2 SDK (docs/extension-api-v2.md §4-§6): the wire types,
// the client and the XPC contract. Foundation only and no dependencies, so a native extension depends on it by
// path without resolving anything of the Mac app's graph (MLX, Sparkle, libghostty, ...). The Mac app takes it
// as a local path dependency (app/Package.swift), the same way as ProsperCore (app/Core).
let package = Package(
    name: "ProsperExtensionKit",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ProsperExtensionKit", targets: ["ProsperExtensionKit"]),
    ],
    targets: [
        .target(name: "ProsperExtensionKit"),
    ]
)
