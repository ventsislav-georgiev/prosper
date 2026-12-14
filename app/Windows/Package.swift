// swift-tools-version: 6.0
import PackageDescription

// Prosper for Windows (#2561, docs/windows-app-design.md section 6). Its own package, so neither the Mac app's
// app/Package.swift nor its CI resolves it; it takes the shared logic from ProsperCore (../Core) by path and nothing
// else. windows-core.yml builds and runs it on Swift for Windows.
//
// W1 (#2565): `prosper-smoke`, a console tool that proves ProsperCore links and runs from a Windows exe: calc, units,
// a sealed ClipboardStore round trip, and where Foundation's UserDefaults persists. It is plain Foundation +
// ProsperCore, so `swift build` here also passes on the Mac. Platforms match ../Core/Package.swift.
let package = Package(
    name: "ProsperWindows",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "prosper-smoke", targets: ["ProsperSmoke"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .executableTarget(
            name: "ProsperSmoke",
            dependencies: [
                .product(name: "ProsperCore", package: "Core"),
            ]
        ),
    ]
)
