// swift-tools-version: 6.0
import PackageDescription

// ProsperEngine (#2703, docs/prosper-as-library.md section 3 step 9, OQ-252): the repo-root manifest a host app
// depends on by URL (`.package(url: "https://github.com/ventsislav-georgiev/prosper", .upToNextMinor(from: "2.x.0"))`).
// It is versioned by the app's v2.x tags. It is NOT the app's manifest: app/Package.swift builds Prosper.app, and this
// file only re-declares the engine targets from app/Sources by explicit `path:`. The two manifests must declare the
// same engine targets with the same dependencies (RootManifestTests pins that); add an engine target to both.
//
// No MLX, swift-transformers, GRDB, Sparkle or llama: a host never fetches them. Lua is not fetched either: the app's
// vendored Lua C sources (CLua, under its LuaRuntime wrapper) are declared by path below and linked only by the internal
// ProsperExtensions target, which compiles them; a host that links only the other products never builds them. The
// remote dependencies are libghostty-spm, reached only through ProsperTerminal (and the umbrella that links it), and TOMLDecoder (OQ-257, #2687:
// a small pure-Swift parser), reached only through ProsperExtensions; a host on the kernel, DCH, Shortcuts or AgentPool
// products never fetches either (SwiftPM resolves by target). ProsperExtensionKit is the in-repo SDK (app/ExtensionKit),
// re-declared here as a target by path like ProsperCore; never a separate ExtensionKit package.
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
        // #2742: the Ledger component (read-only questions and projects, a change stream on the live watcher), for a
        // host that wants the ledger only. The umbrella links the same target; nothing is duplicated.
        .library(name: "ProsperLedger", targets: ["ProsperLedger"]),
        // #2741 (OQ-258): ProsperCore, the cross-platform logic, the same target the components link; not the app/Core package.
        .library(name: "ProsperCore", targets: ["ProsperCore"]),
        // #2688 (section 3 step 16): the Stats component, the system monitor readers (StatsCore) and the SMC reads they
        // use (SMCKit), the same two targets the app links. Not in the umbrella; IOKit only, no remote package.
        .library(name: "ProsperStats", targets: ["StatsCore", "SMCKit"]),
        // #2761 (plan #2734 phase 3, OQ-257, OQ-258): the extension host, the same targets the app links. Not in the
        // umbrella (a host on it never compiles Lua or fetches TOMLDecoder); ProsperExtensionsMac links the umbrella.
        // ProsperExtensionKit is the in-repo SDK: a host that depends on this package links this product, never also
        // the app/ExtensionKit path package (both declare the module).
        .library(name: "ProsperExtensions", targets: ["ProsperExtensions"]),
        .library(name: "ProsperExtensionsMac", targets: ["ProsperExtensionsMac"]),
        .library(name: "ProsperExtensionKit", targets: ["ProsperExtensionKit"]),
        // #2793 (OQ-2778): the web block, a page of this Mac or the internet in a guarded web view. Not in the umbrella:
        // a host that does not name it never links WebKit through this package.
        .library(name: "ProsperWebBlock", targets: ["ProsperWebBlock"]),
    ],
    dependencies: [
        // The same exact pin as app/Package.swift (the fork's Contents/Resources bundle lookup; see the note there).
        .package(
            url: "https://github.com/ventsislav-georgiev/libghostty-spm",
            exact: "2.2.2026110702-prosper.2"
        ),
        // #2687 (OQ-257): the same URL and floor as app/Package.swift; ProsperExtensions parses extension.toml with it.
        .package(
            url: "https://github.com/dduan/TOMLDecoder",
            from: "0.4.0"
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
                .linkedFramework("IOKit"),               // IOHIDCheckAccess (ShortcutsAPI)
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
        // #2687: app/ExtensionKit's ProsperExtensionKit (Foundation and os only), as a target of this package, as
        // ProsperCore is: a package resolved by URL cannot carry the app's path dependency.
        .target(
            name: "ProsperExtensionKit",
            path: "app/ExtensionKit/Sources/ProsperExtensionKit"
        ),
        // #2731 (#2687 phase 4): the app's vendored Lua (pure C99) and its Swift wrapper, by path, which ProsperExtensions'
        // ExtensionHost runs; the same declarations as app/Package.swift's.
        .target(
            name: "CLua",
            path: "app/Sources/CLua",
            cSettings: [
                .define("LUA_USE_MACOSX"),
            ]
        ),
        .target(
            name: "LuaRuntime",
            dependencies: ["CLua"],
            path: "app/Sources/LuaRuntime"
        ),
        .target(
            name: "ProsperExtensions",
            dependencies: ["ProsperEngineKernel", "ProsperExtensionKit",
                           .product(name: "TOMLDecoder", package: "TOMLDecoder"), "LuaRuntime"],
            path: "app/Sources/ProsperExtensions"
        ),
        // #2749 (plan #2745 phase 4): the extension host's Mac layer; the same declaration as app/Package.swift's.
        .target(
            name: "ProsperExtensionsMac",
            dependencies: ["ProsperExtensions", "ProsperClipboard", "ProsperEngine", "ProsperLauncher", "ProsperDCH"],
            path: "app/Sources/ProsperExtensionsMac",
            linkerSettings: [
                .linkedFramework("AppKit"),               // NSWorkspace, NSOpenPanel, NSScreen
                .linkedFramework("ApplicationServices"), // Accessibility (window frame)
                .linkedFramework("UserNotifications"),   // host.notify
                .linkedFramework("IOKit"),               // #2750: power assertions, battery, the lid read
                .linkedFramework("Network"),             // #2750: NetworkRoute (NWPathMonitor)
                .linkedFramework("Carbon"),              // #2750: TIS input sources, Apple Event consent
            ]
        ),
        // #3060: what web and app blocks share; the same declaration as app/Package.swift's, no product.
        .target(
            name: "ProsperBlockCore",
            dependencies: ["ProsperEngineKernel", "ProsperControl"],
            path: "app/Sources/ProsperBlockCore"
        ),
        // #2793: the web block; the same declaration as app/Package.swift's.
        .target(
            name: "ProsperWebBlock",
            dependencies: ["ProsperEngineKernel", "ProsperControl", "ProsperBlockCore"],
            path: "app/Sources/ProsperWebBlock",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("Network"),   // the proxy endpoint
            ]
        ),
        // #3061: app blocks, the same declarations as app/Package.swift's; no product yet.
        .target(
            name: "ProsperAppStageCore",
            dependencies: ["CCPoolKeeperCore"],
            path: "app/Sources/ProsperAppStageCore",
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("ImageIO")]
        ),
        .target(
            name: "ProsperAppBlock",
            dependencies: ["ProsperEngineKernel", "ProsperBlockCore", "ProsperAppStageCore", "CCPoolKeeperCore", "ProsperControl", "ProtectedPrograms"],
            path: "app/Sources/ProsperAppBlock",
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("ImageIO"), .linkedFramework("Security"), .linkedFramework("LocalAuthentication")]
        ),
        // #3152: how a program is recognised, for app blocks; the same declaration as app/Package.swift's, no product.
        .target(
            name: "ProtectedPrograms",
            path: "app/Sources/ProtectedPrograms",
            linkerSettings: [.linkedFramework("Security")]
        ),
        // #2688: the ProsperStats product's targets; the same declarations as app/Package.swift's. SMCKit reads the SMC
        // over IOKit (its guarded write side is the root helper's); StatsCore is the AppKit-free readers and poller.
        .target(
            name: "SMCKit",
            path: "app/Sources/SMCKit",
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        .target(
            name: "StatsCore",
            dependencies: ["SMCKit", "ProsperEngineKernel"],
            path: "app/Sources/StatsCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Foundation"),
            ]
        ),
        .target(
            name: "ProsperEngine",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets", "ProsperControl"],
            path: "app/Sources/ProsperEngine"
        ),
    ]
)
