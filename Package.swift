// swift-tools-version: 6.0
import PackageDescription

// ProsperEngine (#2703, docs/prosper-as-library.md section 3 step 9, OQ-252): the repo-root manifest a host app
// depends on by URL (`.package(url: "https://github.com/ventsislav-georgiev/prosper", .upToNextMinor(from: "2.x.0"))`).
// It is versioned by the app's v2.x tags. It is NOT the app's manifest: app/Package.swift builds Prosper.app, and this
// file only re-declares the engine targets from app/Sources by explicit `path:`. The two manifests must declare the
// same engine targets with the same dependencies (RootManifestTests pins that); add an engine target to both.
//
// No MLX, swift-transformers, GRDB, Sparkle, TOMLDecoder, Lua, ExtensionKit or llama: a host never fetches them. The
// one remote dependency is libghostty-spm, reached only through ProsperTerminal (and the umbrella that links it), so a
// host on the kernel, DCH, Shortcuts or AgentPool products never fetches its xcframework (SwiftPM resolves by target).
// ProsperCore is a TARGET here, not the app/Core path package: a package resolved by URL cannot carry a local path
// dependency. Its swift-crypto dependency is linked on Windows and Linux only (app/Core/Package.swift), so this
// macOS-only manifest leaves it out.
//
// Hosts reach only each product's `public` API (#2704-#2714); everything else stays `package`. Versioned with the app
// (v2.x tags); hosts pin .upToNextMinor, and each CHANGELOG section's Engine part names any API change (#2645).
let package = Package(
    name: "ProsperEngine",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ProsperEngineKernel", targets: ["ProsperEngineKernel"]),
        .library(name: "ProsperDCH", targets: ["ProsperDCH"]),
        .library(name: "ProsperTerminal", targets: ["ProsperTerminal"]),
        .library(name: "ProsperShortcuts", targets: ["ProsperShortcuts"]),
        .library(name: "ProsperAgentPool", targets: ["ProsperAgentPool"]),
        .library(name: "ProsperEngine", targets: ["ProsperEngine"]),
        // #2646: the ctl framework (the command registry and the Unix-socket server), not in the umbrella.
        .library(name: "ProsperControl", targets: ["ProsperControl"]),
    ],
    dependencies: [
        // The same exact pin as app/Package.swift (the fork's Contents/Resources bundle lookup; see the note there).
        .package(
            url: "https://github.com/ventsislav-georgiev/libghostty-spm",
            exact: "2.2.2026110702-prosper.2"
        ),
    ],
    targets: [
        // app/Core/Package.swift's ProsperCore, as a target of this package.
        .target(
            name: "ProsperCore",
            path: "app/Core/Sources/ProsperCore"
        ),
        // The ccpool port keeper's core (app/Package.swift), which ProsperAgentPool links.
        .target(
            name: "CCPoolKeeperCore",
            path: "app/Sources/CCPoolKeeperCore",
            linkerSettings: [.linkedFramework("Security")]
        ),
        .target(
            name: "ProsperEngineKernel",
            dependencies: ["ProsperCore"],
            path: "app/Sources/ProsperEngineKernel"
        ),
        .target(
            name: "ProsperDCH",
            dependencies: ["ProsperEngineKernel", "ProsperCore"],
            path: "app/Sources/ProsperDCH"
        ),
        .target(
            name: "ProsperShortcuts",
            dependencies: ["ProsperEngineKernel", "ProsperCore"],
            path: "app/Sources/ProsperShortcuts",
            linkerSettings: [
                .linkedFramework("Carbon"),              // RegisterEventHotKey
                .linkedFramework("ApplicationServices"), // Accessibility (window actions)
                .linkedFramework("IOKit"),               // SecureInput's holder (IOHIDSystem)
            ]
        ),
        .target(
            name: "ProsperLedger",
            dependencies: ["ProsperEngineKernel", "ProsperCore"],
            path: "app/Sources/ProsperLedger"
        ),
        .target(
            name: "ProsperTerminal",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", "ProsperCore",
                           .product(name: "GhosttyTerminal", package: "libghostty-spm")],
            path: "app/Sources/ProsperTerminal"
        ),
        .target(
            name: "ProsperAgentPool",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", "CCPoolKeeperCore"],
            path: "app/Sources/ProsperAgentPool",
            linkerSettings: [.linkedFramework("Security")]
        ),
        .target(
            name: "ProsperLauncher",
            dependencies: ["ProsperEngineKernel", "ProsperCore"],
            path: "app/Sources/ProsperLauncher",
            linkerSettings: [
                .linkedFramework("AppKit"),               // NSWorkspace
                .linkedFramework("ApplicationServices"), // Accessibility (menu commands)
            ]
        ),
        .target(
            name: "ProsperClipboard",
            dependencies: ["ProsperEngineKernel", "ProsperCore"],
            path: "app/Sources/ProsperClipboard",
            linkerSettings: [.linkedFramework("AppKit")]   // NSPasteboard
        ),
        .target(
            name: "ProsperSnippets",
            dependencies: ["ProsperEngineKernel", "ProsperShortcuts", "ProsperClipboard", "ProsperCore"],
            path: "app/Sources/ProsperSnippets",
            linkerSettings: [.linkedFramework("AppKit")]   // key events, NSSpellChecker
        ),
        .target(
            name: "ProsperControl",
            dependencies: ["ProsperEngineKernel"],
            path: "app/Sources/ProsperControl"
        ),
        .target(
            name: "ProsperEngine",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets"],
            path: "app/Sources/ProsperEngine"
        ),
    ]
)
