// swift-tools-version: 6.0
import PackageDescription

// Prosper (v2) macOS app.
//
// Inference runs in-process via Apple's MLX (mlx-swift + mlx-swift-lm).
// See docs/ADR-001-mlx-engine.md. The Rust core (core/) is retired for
// inference and kept only as dormant legacy.
//
// NOTE: model architectures live in `ml-explore/mlx-swift-lm` (the LLM/VLM
// model code was extracted out of `mlx-swift-examples`). mlx-swift-lm ships the
// `gemma4` / `gemma4_text` architectures and registers the Gemma 4 E2B/E4B
// checkpoints in `LLMRegistry` (`mlx-community/gemma-4-e2b-it-4bit`,
// `...-e4b-it-4bit`) — the text-only path MLXEngine uses. mlx-swift-examples
// (the old dep) has no gemma4 arch, so it cannot run the required Gemma 4.
let package = Package(
    name: "Prosper",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        // MLX LLM stack. MLXLLM/MLXLMCommon provide LLMModelFactory, ModelContainer,
        // GenerateParameters and the text-generation API used by MLXEngine.
        .package(
            url: "https://github.com/ml-explore/mlx-swift-lm",
            // #156: 3.32.3 carries the former local QAT and generateTask patches
            // upstream. Exact: it transitively pins mlx-swift (the Metal kernels we
            // ship); mlx-swift 0.32.2 crashes at launch on macOS < 26.4, so bump
            // deliberately, never via `swift package update`.
            exact: "3.32.3"
        ),
        // HuggingFace Hub client + Tokenizers backing the #hubDownloader() /
        // #huggingFaceTokenizerLoader() macros MLXEngine uses to fetch + load the
        // model. mlx-swift-lm intentionally has no Hub dependency of its own.
        .package(
            url: "https://github.com/huggingface/swift-transformers",
            .upToNextMajor(from: "1.3.5")
        ),
        // Local encrypted-capable SQLite store (GRDB) backing typing-history
        // personalization + privacy data management. Data stays on-device.
        .package(
            url: "https://github.com/groue/GRDB.swift",
            from: "7.0.0"
        ),
        // In-app auto-update (appcast + EdDSA-signed releases). Requires a
        // hosted appcast feed + code-signing/notarization to function at runtime;
        // see README "Auto-update" + scripts/Info.plist SUFeedURL/SUPublicEDKey.
        .package(
            url: "https://github.com/sparkle-project/Sparkle",
            from: "2.6.0"
        ),
        // Pure-Swift, Codable-driven TOML parser for extension.toml manifests.
        // Lightweight, no transitive deps. See docs/ADR-002-extensibility.md.
        .package(
            url: "https://github.com/dduan/TOMLDecoder",
            from: "0.4.0"
        ),
        // #822: the Agent Sessions window's terminal (GhosttyTerminal over a static
        // libghostty xcframework, an 81 MB artifact). Our fork = upstream
        // 2.2.2026110702 + Lakr233/libghostty-spm#105 (prosper.2 adds #1468: every scroll
        // momentum phase reaches ghostty), which finds the resource
        // bundle in Contents/Resources (SwiftPM's native Bundle.module looks only
        // at the .app root and traps). Exact: weekly builds of Ghostty main; bump
        // deliberately, and back to upstream once #105 ships in a release.
        .package(
            url: "https://github.com/ventsislav-georgiev/libghostty-spm",
            exact: "2.2.2026110702-prosper.2"
        ),
        // #2557: the platform-neutral core (launcher command logic + platform-service
        // protocols), its own package so a Windows build never resolves the deps above.
        .package(path: "Core"),
        // #2667: the extension API v2 SDK, its own dependency-free package (a native extension depends on it by
        // path without this package graph). Never add a product to THIS package for it: that would drag MLX,
        // Sparkle and llama into the extension's resolve.
        .package(path: "ExtensionKit"),
        // NOTE: opt-out usage analytics POST directly to the Aptabase EU endpoint via
        // URLSession (Analytics/AnalyticsService.swift) — no SDK dependency. The SDK
        // stamped "sent" on enqueue with no cross-launch persistence, so an offline
        // send was silently dropped; the self-POST stamps only on confirmed delivery.
    ],
    // llama.cpp (prebuilt xcframework, pinned release + checksum) backs the
    // INLINE-AUTOCOMPLETE engine only (LlamaInlineEngine): reference-style
    // multi-sequence threshold beam needs llama_batch multi-seq decode +
    // llama_memory_seq_cp KV forks, which mlx-swift-lm has no equivalent for.
    // MLX remains the engine for agent/chat/VLM. The framework is ~6MB (arm64
    // slice); the runtime memory rule is swap-not-add (only one inline model
    // resident). See the binaryTarget below and Autocomplete/LlamaInlineEngine.swift.
    targets: [
        // #2625: mode (b) broker (docs/extension-api-v2.md section 3). Its logic is a library so rows run it; the tiny
        // executable is the XPC glue that scripts/bundle.sh puts at Contents/MacOS/ProsperExtensionBroker with its
        // launch agent at Contents/Library/LaunchAgents/eu.illegible.prosper.extensions.plist.
        .target(
            name: "ProsperExtensionBrokerCore",
            dependencies: [.product(name: "ProsperExtensionKit", package: "ExtensionKit")]
        ),
        .executableTarget(
            name: "ProsperExtensionBroker",
            dependencies: ["ProsperExtensionBrokerCore", .product(name: "ProsperExtensionKit", package: "ExtensionKit")]
        ),
        // Prebuilt llama.cpp (see the note above `targets`). Pinned to release
        // b11429 by checksum; bump BOTH url and checksum together
        // (`swift package compute-checksum <zip>`).
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b11429/llama-b11429-xcframework.zip",
            checksum: "e26a6a0a813f5760fe45834ce239d5b525e4e2442d4fd017221d9f0438383174"
        ),
        // Vendored Lua 5.4.9 interpreter (pure C99) backing the extension runtime.
        // See docs/ADR-002-extensibility.md. Pure bytecode VM — no JIT, no
        // MAP_JIT, so Hardened Runtime/notarization need no extra entitlements.
        // lua.c / luac.c (the standalone interpreter + compiler `main`s) are
        // intentionally NOT vendored — only the library translation units.
        .target(
            name: "CLua",
            cSettings: [
                .define("LUA_USE_MACOSX"),       // enables dlopen + readline-free posix bits for macOS
            ]
        ),
        // Swift wrapper around CLua: state lifecycle, sandbox (nil dangerous
        // globals), instruction-count budget hook, host-function registration.
        .target(
            name: "LuaRuntime",
            dependencies: ["CLua"]
        ),
        // #2643 (docs/prosper-as-library.md section 3 step 4): the engine, an internal target ProsperApp depends on (no
        // product yet; `package` access, not `public`). ProsperCore and the system's Foundation/os only: never AppKit,
        // SwiftUI, MLX or libghostty, so it compiles and tests without them (EngineTargetTests pins that).
        .target(
            name: "ProsperEngineKernel",
            dependencies: [.product(name: "ProsperCore", package: "Core")]
        ),
        // #2689 (docs/prosper-as-library.md section 3 step 5, phase 5b): the DCH component, an internal target (no
        // product; `package` access). The kernel and ProsperCore only: never AppKit, SwiftUI or ProsperApp
        // (DCHTargetTests pins that).
        .target(
            name: "ProsperDCH",
            dependencies: ["ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")]
        ),
        // #2683 (docs/prosper-as-library.md section 3 step 7): the Shortcuts component, an internal target (no product;
        // `package` access): GlobalHotKey, the KeyCombo model, the ShortcutRegistry, EventTap, the hyper key's pure
        // layers and WindowManager. #2702: and SecureInput (the keyboard's secure-input state and its holder).
        // The kernel and ProsperCore only: never SwiftUI or ProsperApp (ShortcutsTargetTests pins that).
        .target(
            name: "ProsperShortcuts",
            dependencies: ["ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")],
            linkerSettings: [
                .linkedFramework("Carbon"),              // RegisterEventHotKey
                .linkedFramework("ApplicationServices"), // Accessibility (window actions)
                .linkedFramework("IOKit"),               // IOHIDCheckAccess (ShortcutsAPI)
            ]
        ),
        // #2684 (docs/prosper-as-library.md section 3 step 10): the Ledger component, an internal target (no product;
        // `package` access): the read-only ledger reader (SQLite3 from the SDK), the watch target and the watcher port.
        // The kernel and ProsperCore only: never AppKit, SwiftUI or ProsperApp (LedgerTargetTests pins that).
        .target(
            name: "ProsperLedger",
            dependencies: ["ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")]
        ),
        // #2682 (docs/prosper-as-library.md section 3 step 6, phase 6a): the Terminal component, an internal target (no
        // product; `package` access): PtyChild and the Foundation-only attach parts (the child seam, the attach argv, the
        // inbox, the writer). The kernel, ProsperDCH (DchCommand, the shim backend, AgentSessionKey) and ProsperCore.
        // #2697 (phase 6c): and GhosttyTerminal, for the libghostty host view, its slot and TerminalLook (AppKit with it):
        // the only component that links libghostty. Never SwiftUI or ProsperApp (TerminalTargetTests pins that).
        .target(
            name: "ProsperTerminal",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", .product(name: "ProsperCore", package: "Core"),
                           .product(name: "GhosttyTerminal", package: "libghostty-spm")]
        ),
        // #2644 (docs/prosper-as-library.md section 3 step 8): the account pool component, an internal target (no product;
        // `package` access): the proxy, its store, the Keychain secrets, the keeper link, the usage record, the Codex login
        // and the pane's model, built from the PoolConfig its host hands it. The kernel, ProsperDCH (the session env port)
        // and CCPoolKeeperCore; never AppKit, SwiftUI or ProsperApp (AgentPoolTargetTests pins that). The pane and its views,
        // the migration, the control verbs and Prosper's PoolConfig stay in the app.
        .target(
            name: "ProsperAgentPool",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", "CCPoolKeeperCore"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        // #2686 (docs/prosper-as-library.md section 3 step 12, part 12a): the Launcher component, an internal target (no
        // product; `package` access): AppIndex, MenuCommandIndex, FileSearchEngine, FileActions, SystemCommands
        // (QuicklinkStore, ShellRunner, AppLauncher) and Quickdirs, the Mac services behind ProsperCore's launcher seams.
        // The kernel and ProsperCore; AppKit for NSWorkspace, ApplicationServices for menu commands. Never SwiftUI or
        // ProsperApp (LauncherTargetTests pins that). CommandRouter and the runner panel stay in the app.
        .target(
            name: "ProsperLauncher",
            dependencies: ["ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")],
            linkerSettings: [
                .linkedFramework("AppKit"),               // NSWorkspace
                .linkedFramework("ApplicationServices"), // Accessibility (menu commands)
            ]
        ),
        // #2701 (docs/prosper-as-library.md section 3 step 12, part 12b): the Clipboard component, an internal target (no
        // product; `package` access): ClipboardMonitor, the Mac key source and services for ProsperCore's ClipboardStore,
        // Pasteboard (the scratch-safe board), ClipboardAccess and ScreenGate. The kernel and ProsperCore; AppKit for
        // NSPasteboard. Never SwiftUI or ProsperApp (ClipboardTargetTests pins that). The clipboard panel stays in the app.
        .target(
            name: "ProsperClipboard",
            dependencies: ["ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")],
            linkerSettings: [.linkedFramework("AppKit")]   // NSPasteboard
        ),
        // #2702 (docs/prosper-as-library.md section 3 step 12, part 12c): the Snippets component, an internal target (no
        // product; `package` access): the Mac snippet keyboard, library and expander (SnippetServices), rich snippets, the
        // phones' sets and the Text Replacements read (PhoneSnippetStore). The kernel (E2EConfig), ProsperCore,
        // ProsperShortcuts (the event tap, SecureInput) and ProsperClipboard (the board a paste expansion uses); AppKit for key
        // events and NSSpellChecker. Never SwiftUI or ProsperApp (SnippetsTargetTests pins that). The fill-in panel and the
        // Snippets pane stay in the app.
        .target(
            name: "ProsperSnippets",
            dependencies: ["ProsperEngineKernel", "ProsperShortcuts", "ProsperClipboard", .product(name: "ProsperCore", package: "Core")],
            linkerSettings: [.linkedFramework("AppKit")]   // key events, NSSpellChecker
        ),
        // #2646 (docs/prosper-as-library.md section 3 step 13, phase 1): the ctl framework, a target with a root product
        // (ProsperControl): the command registry, the request and reply types, the Unix-socket server and the CLI client.
        // The kernel only: never AppKit, SwiftUI or ProsperApp (ProsperControlTargetTests pins that). Prosper's commands
        // (ControlRegistry.standard() and every handler) stay in the app. Not in the umbrella.
        .target(
            name: "ProsperControl",
            dependencies: ["ProsperEngineKernel"]
        ),
        // #2687 (docs/prosper-as-library.md section 3 step 14, phase 1): the Extensions component, an internal target (no
        // product yet; `package` access): the manifest and its loader (TOMLGuard, KitTOML), the grants model and the audit
        // log, no Lua yet. The kernel, ProsperExtensionKit and TOMLDecoder; never AppKit, SwiftUI or ProsperApp
        // (ProsperExtensionsTargetTests pins that). Declared in the root Package.swift too (OQ-257: a public product later).
        // #2731 (phase 4): the Lua tier (ExtensionHost, ExtensionHostServices, TimerScheduler) joined it, so it links LuaRuntime.
        .target(
            name: "ProsperExtensions",
            dependencies: ["ProsperEngineKernel", .product(name: "ProsperExtensionKit", package: "ExtensionKit"),
                           .product(name: "TOMLDecoder", package: "TOMLDecoder"), "LuaRuntime"]
        ),
        // #2749 (OQ-257, plan #2745 phase 4): the extension host's Mac layer, an internal target (no product; `package`
        // access): MacExtensionHostServices over ProsperExtensions' engine services, with the clipboard (ProsperClipboard),
        // the focused window frame, notifications, URL opening and the app picker. Never SwiftUI, ProsperApp, MLX or
        // ProsperHelperProtocol (ProsperExtensionsMacTargetTests pins that). Declared in the root Package.swift too.
        // #2751: and the umbrella with Launcher and DCH, for the rows that answer only while the host's Engine runs them.
        .target(
            name: "ProsperExtensionsMac",
            dependencies: ["ProsperExtensions", "ProsperClipboard", "ProsperEngine", "ProsperLauncher", "ProsperDCH"],
            linkerSettings: [
                .linkedFramework("AppKit"),               // NSWorkspace, NSOpenPanel, NSScreen
                .linkedFramework("ApplicationServices"), // Accessibility (window frame)
                .linkedFramework("UserNotifications"),   // host.notify
                .linkedFramework("IOKit"),               // #2750: power assertions, battery, the lid read
                .linkedFramework("Network"),             // #2750: NetworkRoute (NWPathMonitor)
                .linkedFramework("Carbon"),              // #2750: TIS input sources, Apple Event consent
            ]
        ),
        // #3060: what a web block and an app block both need: who has it, its one command at a time, the rule for text from
        // outside. No product. Never WebKit, and AppKit only in BlockMarks (#3448; BlockCoreTargetTests pins that). Declared in the root Package.swift too.
        .target(
            name: "ProsperBlockCore",
            dependencies: ["ProsperEngineKernel", "ProsperControl"]
        ),
        // #2793 (OQ-2778): the web block: the address check, the protections around a page, opening and closing. A root
        // product outside the umbrella, linked by ProsperApp (#2791). Never SwiftUI, ProsperApp or ProsperEngine
        // (WebBlockTargetTests pins that). Declared in the root Package.swift too.
        .target(
            name: "ProsperWebBlock",
            dependencies: ["ProsperEngineKernel", "ProsperControl", "ProsperBlockCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("Network"),   // the proxy endpoint
            ]
        ),
        // #3061: the helper that owns the invisible display of app blocks, and what it shares with Prosper (the messages
        // of their pipe). The parent's proof is CCPoolKeeperCore's. Never AppKit (AppBlockTargetTests pins that).
        .target(
            name: "ProsperAppStageCore",
            dependencies: ["CCPoolKeeperCore"],
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("ImageIO")]
        ),
        // #3061: Prosper's side of app blocks, no product yet; nothing in ProsperApp uses it so far.
        .target(
            name: "ProsperAppBlock",
            dependencies: ["ProsperEngineKernel", "ProsperBlockCore", "ProsperAppStageCore", "CCPoolKeeperCore", "ProsperControl", "ProtectedPrograms"],
            linkerSettings: [.linkedFramework("CoreGraphics"), .linkedFramework("ImageIO"), .linkedFramework("Security"), .linkedFramework("LocalAuthentication")]
        ),
        // #2691 (docs/prosper-as-library.md section 3 step 5, phase 5d): the umbrella, an internal target (no product;
        // `package` access): Engine(host:components:), which starts only the components it is given, over the kernel and
        // the components linked today. Never AppKit, SwiftUI or ProsperApp (ProsperEngineTargetTests pins that).
        .target(
            name: "ProsperEngine",
            dependencies: ["ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets", "ProsperControl"]
        ),
        // The actual app.
        .executableTarget(
            name: "ProsperApp",
            dependencies: [
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Transformers", package: "swift-transformers"),
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "TOMLDecoder", package: "TOMLDecoder"),
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                "LuaRuntime",
                // #2643: the engine (docs/prosper-as-library.md section 3 step 4).
                "ProsperEngineKernel",
                // #2689: the DCH component (section 3 step 5, phase 5b).
                "ProsperDCH",
                // #2683: the Shortcuts component (section 3 step 7).
                "ProsperShortcuts",
                // #2684: the Ledger component (section 3 step 10).
                "ProsperLedger",
                // #2682: the Terminal component (section 3 step 6, phase 6a).
                "ProsperTerminal",
                // #2691: the umbrella (section 3 step 5, phase 5d).
                "ProsperEngine",
                // #2644: the account pool component (section 3 step 8).
                "ProsperAgentPool",
                // #3485: the texts of a library and who uses what, for Process Lab.
                "ImageUsesCore",
                // #2686: the Launcher component (section 3 step 12, part 12a).
                "ProsperLauncher",
                // #2701: the Clipboard component (section 3 step 12, part 12b).
                "ProsperClipboard",
                // #2702: the Snippets component (section 3 step 12, part 12c).
                "ProsperSnippets",
                // #2646: the ctl framework (section 3 step 13, phase 1).
                "ProsperControl",
                // #2687: the Extensions component (section 3 step 14, phase 1).
                "ProsperExtensions",
                // #2749: the extension host's Mac layer (plan #2745 phase 4).
                "ProsperExtensionsMac",
                // #2791: the web block behind the browser pane.
                "ProsperWebBlock",
                "ProsperHelperProtocol",
                // #3072: AppProfile reads its password managers there.
                "ProtectedPrograms",
                // #3305: the app's end of the wire to the root helper of Process Inspector.
                "ProcessHelperAppSide",
                // #3376, #3377: the values, places and kept list behind Process Lab's views. The reading of another program
                // stays in the tool of its own (#3053).
                "ProcessMemoryCore",
                // #3400: Prosper's end of the pipe to that tool, for the one file that makes it (ProcessMemoryToolTargetTests).
                "ProcessMemoryToolAppSide",
                // #3481: the lines of code in the window "Code" of Process Lab, and the names of the processors they are for.
                "InstructionCore", "InstructionLines",
                "CCPoolKeeperCore",
                "StatsCore",
                "SMCKit",
                "llama",
                // #2623: the extension API v2 kit (its own path package, #2667).
                .product(name: "ProsperExtensionKit", package: "ExtensionKit"),
                .product(name: "ProsperCore", package: "Core"),
            ],
            // NOTE: no `resources:` here on purpose. SwiftPM's generated
            // `Bundle.module` accessor resolves resources at
            // `Bundle.main.bundleURL/<Pkg_Target>.bundle`; for a packaged .app
            // that path is the .app ROOT, and placing a resource bundle at the
            // .app root breaks the code-signature seal (Sparkle's appcast
            // signing check then rejects the app: errSecCSResourcesNotSealed).
            // Instead scripts/bundle.sh copies Resources/extensions straight
            // into Contents/Resources, and ExtensionRegistry loads it via
            // Bundle.main (the standard, seal-clean macOS resource location).
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),        // RegisterEventHotKey for the global hotkey
                .linkedFramework("ApplicationServices"), // Accessibility (AXUIElement)
                .linkedFramework("CoreGraphics"),  // CGEventTap + screen capture (vision context)
                .linkedFramework("CoreImage"),     // CIImage for the VLM vision path
                .linkedFramework("ScreenCaptureKit"), // modern screen capture for vision context
                .linkedFramework("ServiceManagement"), // SMAppService (launch at login)
                .linkedFramework("UserNotifications"), // extension host.notify API
            ]
        ),
        // Shared XPC contract (protocol + identifiers) between ProsperApp and the
        // privileged lid-sleep daemon. Tiny, no deps — its own target so both
        // executables compile the exact same interface.
        .target(
            name: "ProsperHelperProtocol"
        ),
        // Privileged helper daemon behind "keep awake with the lid closed". Runs
        // as root via launchd (installed by SMAppService.daemon), flips
        // `pmset -a disablesleep` over XPC. Removes the old NOPASSWD sudoers hack.
        // Embedded into the .app by scripts/bundle.sh; see that script + the
        // LaunchDaemons plist it writes.
        .executableTarget(
            name: "ProsperHelper",
            dependencies: ["ProsperHelperProtocol", "SMCKit"],
            // RemoteWakeSPI.h re-declares the IOPMConnection dark-wake observer
            // family (SPI, exported from IOKit but absent from the SDK headers).
            // No entitlement; passes notarization. See the header for why.
            // Absolute path: the swiftbuild backend runs the compiler from the
            // repo root, so a package-relative path misses app/.
            swiftSettings: [
                .unsafeFlags(["-import-objc-header", Context.packageDirectory + "/Sources/ProsperHelper/include/RemoteWakeSPI.h"])
            ],
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        // #1676: the ccpool port keeper. A tiny user-level process (Foundation/Darwin/Security, no AppKit) Prosper
        // spawns detached; it holds the proxy's listening socket across a relaunch and hands it to the next Prosper
        // over SCM_RIGHTS. Its core is a library so the app's link and the tests compile the same code. Embedded
        // into the .app by scripts/bundle.sh beside ProsperHelper.
        .target(
            name: "CCPoolKeeperCore",
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "CCPoolKeeper",
            dependencies: ["CCPoolKeeperCore"]
        ),
        // #3061: started by Prosper only (ProsperAppBlock); copied and signed by scripts/bundle.sh like CCPoolKeeper.
        .executableTarget(
            name: "ProsperAppStage",
            dependencies: ["ProsperAppStageCore"],
            linkerSettings: [.linkedFramework("ScreenCaptureKit")]   // #3109
        ),
        // Dummy GUI app driven by the e2e suites. A real external process so it
        // can be the frontmost app (xctest can't on macOS 14+); shows one
        // input-field kind from argv[1], focuses it, and logs a value transcript.
        // Reused across e2e suites (snippets, inline autocomplete, …). See main.swift.
        .executableTarget(
            name: "E2EHost",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
            ]
        ),
        // System Management Controller read/write over IOKit (public API only).
        // Read side (fans/temps/power) used by ProsperApp; guarded write side
        // (fan control, root-only) used by ProsperHelper. No private symbols,
        // no AppKit/MLX — compiles fast, testable in isolation.
        .target(
            name: "SMCKit",
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        // System-monitor core: readers (CPU/RAM/Net/GPU/Sensors/Battery), ring
        // buffers, tiered poller. AppKit-free so the hot paths are unit-testable
        // without the heavy ProsperApp (MLX/Metal/AppKit) build. UI lives in
        // ProsperApp; this is the pure data layer. See .omc/plans/system-stats-modules.md.
        .target(
            name: "StatsCore",
            dependencies: ["SMCKit", "ProsperEngineKernel"],   // the kernel for JSONDepth (#3610)
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Foundation"),
            ]
        ),
        // #3049: the practice program of the Process Memory Lab: values in memory that change on command. The tests start it
        // as a child (MemoryPracticeTests); scripts/bundle.sh copies programs by name and does not name this one yet. C, so
        // that a `volatile` value is really read and written each time. It depends on PracticeValues alone.
        .executableTarget(
            name: "MemoryPractice",
            dependencies: ["PracticeValues"]
        ),
        // #3554: the nine steps of the practice program: values, buttons and rules, in C for the same reason. No dependency. App-only.
        .target(
            name: "PracticeValues"
        ),
        // #3556: its window: views, texts, colours and the one model that looks at the values. macOS and PracticeValues alone, nothing
        // of Prosper. App-only, as the program below.
        .target(
            name: "ProcessLabPractice",
            dependencies: ["PracticeValues"]
        ),
        // #3556: that program, main.swift alone, so that tests reach the rest. It ends at once outside its own bundle. bundle.sh takes
        // it along with the memory tool, as ProcessLabPractice (#3557).
        .executableTarget(
            name: "ProcessLabPracticeApp",
            dependencies: ["ProcessLabPractice"]
        ),
        // #3048: value types, compare rules and typed text of the memory scan. Pure Foundation: it reads bytes it is
        // handed, never another process. App-only: the root Package.swift does not offer it.
        .target(
            name: "ProcessMemoryCore"
        ),
        // #3405: Capstone 5.0.7 (C), which knows the instructions of ARM and Intel. Every file is upstream's, unchanged:
        // VENDORED.txt there lists them and says how to take a newer one. Only InstructionCore links it.
        .target(
            name: "CCapstone",
            exclude: [
                "LICENSE.TXT", "LICENSE_LLVM.TXT", "VENDORED.txt",
                // Included by the .c files, no sources of their own.
                "arch/AArch64/AArch64GenAsmWriter.inc",
                "arch/AArch64/AArch64GenDisassemblerTables.inc",
                "arch/AArch64/AArch64GenInstrInfo.inc",
                "arch/AArch64/AArch64GenRegisterInfo.inc",
                "arch/AArch64/AArch64GenRegisterName.inc",
                "arch/AArch64/AArch64GenRegisterV.inc",
                "arch/AArch64/AArch64GenSubtargetInfo.inc",
                "arch/AArch64/AArch64GenSystemOperands_enum.inc",
                "arch/AArch64/AArch64GenSystemOperands.inc",
                "arch/AArch64/AArch64MappingInsn.inc",
                "arch/AArch64/AArch64MappingInsnName.inc",
                "arch/AArch64/AArch64MappingInsnOp.inc",
                "arch/X86/X86GenAsmWriter1.inc",
                "arch/X86/X86GenDisassemblerTables.inc",
                "arch/X86/X86GenDisassemblerTables2.inc",
                "arch/X86/X86GenInstrInfo.inc",
                "arch/X86/X86GenRegisterInfo.inc",
                "arch/X86/X86GenRegisterName1.inc",
                "arch/X86/X86ImmSize.inc",
                "arch/X86/X86Lookup16.inc",
                "arch/X86/X86MappingInsn.inc",
                "arch/X86/X86MappingInsnName.inc",
                "arch/X86/X86MappingInsnOp.inc",
                "arch/X86/X86MappingReg.inc",
            ],
            cSettings: [
                .define("CAPSTONE_HAS_ARM64"),
                .define("CAPSTONE_HAS_X86"),
                .define("CAPSTONE_USE_SYS_DYN_MEM"),   // malloc and free
                .define("CAPSTONE_X86_ATT_DISABLE"),   // Intel's way of writing alone
                .define("NDEBUG"),   // its checks never end the program
            ]
        ),
        // #3405: the Swift cover: bytes in, instructions as plain values out. No other program, no window, so that the memory tool
        // (search for code) and the app's window can both link it. ImageUsesCore does. App-only.
        .target(
            name: "InstructionCore",
            dependencies: ["CCapstone"]
        ),
        // #3412: the lines of the instruction list as plain values: parts with a meaning, pages both ways, hints, jump lines. It is
        // handed memory and names, opens no program and has no window. ProsperApp links it (#3481). App-only.
        .target(
            name: "InstructionLines",
            dependencies: ["InstructionCore", "ProcessMemoryCore"]
        ),
        // #3413: a typed line of ARM to its 4 bytes, each result read back with InstructionCore, and what new bytes cover of
        // the old ones. Text and values alone. Nothing but the tests links it yet. App-only.
        .target(
            name: "InstructionEncoderCore",
            dependencies: ["InstructionCore"]
        ),
        // #3414: who uses a text, a function or an address of a library: pure code over bytes that are handed in, as the two it links.
        // InstructionCore is for Intel alone; ARM needs only whole words. The app links it (#3485). App-only.
        .target(
            name: "ImageUsesCore",
            dependencies: ["ProcessMemoryCore", "InstructionCore"]
        ),
        // #3072: the programs an agent may never touch, and how a program is recognised, for Process Lab, app blocks and the
        // process helper. Foundation and Security only, so that the root helper can link it. The root Package.swift declares
        // it too, without a product: ProsperAppBlock links it (#3152).
        .target(
            name: "ProtectedPrograms",
            linkerSettings: [.linkedFramework("Security")]
        ),
        // #3199: the rules of the read-only root helper for Process Inspector: its calls, limits, frame, switch and log, and what
        // both sides of its wire share: the protocol, the label and the signature each asks the other for. No program and no
        // connection. App-only, as the next three: the root Package.swift offers none of them.
        .target(
            name: "ProcessHelperCore",
            dependencies: ["ProtectedPrograms"]
        ),
        // #3305: the app's end of that wire. ProsperApp links it, the helper never; the next two are the helper, and the app
        // links neither.
        .target(
            name: "ProcessHelperAppSide",
            dependencies: ["ProcessHelperCore"]
        ),
        // #3200: that helper: its listener, client check, calls and end. The program is main.swift alone, so tests reach the rest.
        // Nothing registers it, and bundle.sh takes it along only with PROSPER_PROCESS_HELPER=1.
        .target(
            name: "ProcessHelperService",
            dependencies: ["ProcessHelperCore", "ProtectedPrograms"],
            linkerSettings: [.linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "ProsperProcessHelper",
            dependencies: ["ProcessHelperService"]
        ),
        // #3053: the memory tool of Process Lab: its wire, refusals and calls. The program is main.swift alone, so tests reach the
        // rest. The proof of the other end and the frames are ProsperAppStageCore's. App-only, as the next three; nothing starts it
        // yet, and bundle.sh takes it along only with PROSPER_MEMORY_TOOL=1.
        .target(
            name: "ProcessMemoryToolCore",
            dependencies: ["ProcessMemoryCore", "ProsperAppStageCore", "CCPoolKeeperCore", "ProtectedPrograms"]
        ),
        // #3408: what Process Lab changed in another program, how it was before, and the way back: for the clean-up process and
        // for the memory tool. Pure code over a protocol; nothing links it yet. App-only.
        .target(
            name: "ProcessMemoryRestore"
        ),
        // #3416: what these two say to each other over their pipe, how each proves the other, and the order in which the port is
        // handed over. No program and no call for a port; only the tests link it yet. App-only.
        .target(
            name: "ProcessMemoryRestoreWire",
            dependencies: ["ProcessMemoryRestore", "ProsperAppStageCore"]
        ),
        // #3421: macOS's calls behind both, on a control port that is handed in, and the messages that hand it over. No call that
        // opens a program. App-only.
        .target(
            name: "ProcessMemoryRestoreMach",
            dependencies: ["ProcessMemoryCore", "ProcessMemoryRestore", "ProcessMemoryRestoreWire", "ProsperAppStageCore"]
        ),
        // #3433: the clean-up process. For tests and development builds: bundle.sh does not take it along, and neither the app nor
        // the memory tool names it yet (ProcessMemoryCleanerTargetTests).
        .executableTarget(
            name: "ProsperMemoryCleaner",
            dependencies: ["ProcessMemoryRestoreMach", "ProcessMemoryRestoreWire", "ProsperAppStageCore"]
        ),
        // #3433: stands in for the memory tool in the rows of that process, where it is killed at each step. Never in the app.
        .executableTarget(
            name: "MemoryPracticeTool",
            dependencies: ["ProcessMemoryRestore", "ProcessMemoryRestoreMach", "ProcessMemoryRestoreWire", "ProsperAppStageCore"]
        ),
        // #3392: the window in which that tool asks the person. The tool alone links it, never Prosper.
        .target(
            name: "ProcessMemoryToolQuestion",
            dependencies: ["ProcessMemoryCore", "ProcessMemoryToolCore", "ProtectedPrograms"]
        ),
        .executableTarget(
            name: "ProsperMemoryTool",
            dependencies: ["ProcessMemoryToolCore", "ProcessMemoryToolQuestion", "ProsperAppStageCore"]
        ),
        // Prosper's end of that pipe, without a window. In ProsperApp one file uses it, ProcessLabTool.swift.
        .target(
            name: "ProcessMemoryToolAppSide",
            dependencies: ["ProcessMemoryToolCore", "ProsperAppStageCore", "ProsperAppBlock"]
        ),
        // Unit tests for the deterministic command-runner engines (calc, units).
        // LLM + network + GUI paths are not covered here (require model/Metal).
        .testTarget(
            name: "ProsperAppTests",
            dependencies: ["ProsperApp", "ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperEngine", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets", "ProsperControl", "ProsperExtensions", "ProsperExtensionsMac", "ProsperBlockCore", "ProsperWebBlock", "LuaRuntime", "CLua", "ProsperExtensionBrokerCore", "ProcessMemoryCore", "InstructionCore", "ImageUsesCore", "InstructionLines", "InstructionEncoderCore", "ProcessMemoryToolCore", "ProcessMemoryToolQuestion", "ProcessMemoryToolAppSide", "ProcessMemoryRestore", "ProcessMemoryRestoreWire", "ProcessMemoryRestoreMach", "ProcessHelperCore", "ProcessHelperAppSide", "ProcessHelperService", "ProtectedPrograms", "ProsperAppStageCore", "ProsperAppBlock", "PracticeValues", "ProcessLabPractice",
                           .product(name: "ProsperExtensionKit", package: "ExtensionKit"),
                           .product(name: "ProsperCore", package: "Core")]
        ),
    ]
)
