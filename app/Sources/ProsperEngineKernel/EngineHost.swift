import Foundation
import os

/// #2639 (docs/prosper-as-library.md section 2.4, step 1a): what the host app supplies to the engine folders
/// (SessionBackend, Server, AgentIsland, AgentWindow, the account pool, Control, Harness and the managed config core).
/// #2643 (step 4): in the ProsperEngineKernel target. #2704 (step 9b): public. Its default store is AppDefaults.store,
/// the one Preferences.defaults returns. Every engine store path is computed from `storageRoot`,
/// and every bundled tool comes from `tools`, so nothing in those folders asks Application Support or Bundle.main itself
/// (EngineHostTests.testNoEngineFolderLooksUpSupportOrBundledTools pins that). #2640 (step 1b): the engine's direct store
/// reads go to `defaults` and its loggers come from `log` (EngineHostTests.testNoEngineFolderReadsTheAppsDefaultsOrNamesASubsystem).
/// Its reads through a Preferences accessor still go to Preferences.defaults until #2652 moves them, folder by folder,
/// onto EngineSettings (EngineHostTests.testNoEngineFolderUsesAPreferencesAccessor counts the ones left).
///
/// `current` is today's values: Prosper's Application Support folder, its own bundle, Preferences.defaults and today's
/// log subsystems. A test that replaces it restores it (`let saved = EngineHost.current; defer { EngineHost.current = saved }`,
/// or in tearDown), as the other static seams (SessionBackends.pathOverride, ControlServer.socketPathOverride) are.
/// #2704 (step 9b): public, with its init and its four values; `current`, `standard` and `standardStorageRoot` stay
/// `package` (Prosper.app's own wiring).
public struct EngineHost: Sendable {
    /// Every engine store lives below this folder. Prosper: ~/Library/Application Support/Prosper.
    public var storageRoot: URL
    /// Where the bundled tools are.
    public var tools: ToolLocator
    /// The store the engine's direct store reads and EngineSettings read, by SettingsKeys name. Prosper:
    /// Preferences.defaults (the app's one store; the in-memory XCTestDefaults under XCTest). The engine never calls
    /// UserDefaults.standard itself. Not yet every setting: the Preferences accessor reads left in the engine folders
    /// read Preferences.defaults whatever this holds, until #2652 moves them.
    public var defaults: UserDefaults {
        get { defaultsStore.store }
        set { defaultsStore = UncheckedDefaults(store: newValue) }
    }
    /// Where the engine's os.Loggers come from. Prosper: today's subsystems (ProsperEngineLog).
    public var log: any EngineLog

    /// UserDefaults is thread-safe but not marked Sendable; held the way Preferences.defaults is.
    private var defaultsStore: UncheckedDefaults
    private struct UncheckedDefaults: @unchecked Sendable { let store: UserDefaults }

    /// #2704: a host's init. The defaults are Prosper's: the process's standard store (the in-memory XCTestDefaults
    /// under XCTest) and today's log subsystems; a host passes its own suite and its own EngineLog to keep its settings
    /// and lines apart.
    public init(storageRoot: URL, tools: ToolLocator, defaults: UserDefaults = AppDefaults.store,
                log: any EngineLog = ProsperEngineLog()) {
        self.storageRoot = storageRoot
        self.tools = tools
        self.defaultsStore = UncheckedDefaults(store: defaults)
        self.log = log
    }

    /// The process-wide host, built on first use from today's values (`standard`). A host app sets it once, before it
    /// starts the engine, and nothing writes it afterwards: every engine read (a store path, a tool, a settings key, a
    /// logger built by a `static let`) may already have taken the value it held. There is no setter API on purpose;
    /// today only tests write it, and each restores the value it found.
    package nonisolated(unsafe) static var current = EngineHost.standard

    /// Prosper's own values: the Application Support folder, the app bundle's tools, the app's defaults store and
    /// today's log subsystems.
    package static var standard: EngineHost {
        EngineHost(storageRoot: standardStorageRoot, tools: .bundled, defaults: AppDefaults.store, log: ProsperEngineLog())
    }

    /// ~/Library/Application Support/Prosper. The temporary folder only if the system names no Application Support
    /// folder at all (the control socket's old fallback; the other stores had none).
    package static var standardStorageRoot: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("Prosper", isDirectory: true)
    }
}

/// The tools the engine runs from the host's bundle. Locating only: nothing here checks, probes or runs a tool
/// (the trust rule and the version probe stay with their callers).
/// #2704: public, with a memberwise init; `bundled` and `located` stay `package`.
public struct ToolLocator: Sendable {
    /// The dch Prosper ships: Contents/Resources/dch. nil when the bundle has no resource folder.
    public var dch: URL?
    /// The account pool's port keeper: Contents/MacOS/CCPoolKeeper. Only `.agentPool` runs it.
    /// #2708: optional: a host that never runs the pool (DCH only) names none, and `.agentPool` then refuses to start
    /// (EngineError.unavailable). Prosper's own (`bundled`) always names its bundled keeper.
    public var poolKeeper: URL?
    /// The bundled ccpool extension's launcher: Contents/Resources/extensions/ccpool/bin/ccpool-launch. nil when the
    /// app has no bundled extensions folder (a bare `swift run`).
    public var poolLauncher: URL?

    /// #2704: the memberwise init, spelled out for `public` access (same labels and order).
    /// #2708: `poolKeeper` defaults to nil (no pool).
    public init(dch: URL?, poolKeeper: URL? = nil, poolLauncher: URL? = nil) {
        (self.dch, self.poolKeeper, self.poolLauncher) = (dch, poolKeeper, poolLauncher)
    }

    /// The app bundle's copies (Bundle.main). The extensions folder is found as ExtensionRegistry.bundledSystemDir
    /// finds it (that one is main-actor isolated; this is read from any thread).
    package static var bundled: ToolLocator {
        located(resources: Bundle.main.resourceURL, bundle: Bundle.main.bundleURL,
                extensions: Bundle.main.url(forResource: "extensions", withExtension: nil))
    }

    /// The layout rule: a bundle's resource folder, the bundle itself and its bundled extensions folder.
    package static func located(resources: URL?, bundle: URL, extensions: URL?) -> ToolLocator {
        ToolLocator(dch: resources?.appendingPathComponent("dch"),
                    poolKeeper: bundle.appending(path: "Contents/MacOS/CCPoolKeeper"),
                    poolLauncher: extensions?.appending(path: "ccpool/bin/ccpool-launch"))
    }
}

/// #2640 (docs/prosper-as-library.md section 2.4): makes the engine's os.Loggers. The engine names a category only; the
/// host picks the subsystem. Called from `static let` and stored-property initializers, so from any thread.
/// #2704: public; a host implements it to pick its own subsystem (docs 2.2 named `note`/`error`; the shipped shape
/// hands out os.Loggers).
public protocol EngineLog: Sendable {
    func logger(category: String) -> os.Logger
}

/// Prosper's adapter: today's subsystems exactly, so `log show --predicate 'subsystem == ...'` finds the same lines.
/// The engine's loggers used two subsystems before #2640: the categories in `appSubsystemCategories` were
/// `com.prosper.app`; the rest (agentisland, clipboard, agent-terminal, agent-window-compat) were the bundle id.
/// Perf's signposts keep Perf.subsystem (a later step).
/// #2704: `@usableFromInline`, not public: EngineHost's public init names it as its default `log`.
@usableFromInline
package struct ProsperEngineLog: EngineLog {
    package static let bundleSubsystem = "eu.illegible.prosper"
    package static let appSubsystem = "com.prosper.app"
    /// #2733: the registry's AsyncExtensionRuntimes logged "async-runtime" under its own subsystem in the app.
    package static let extensionsSubsystem = "com.prosper.extensions"
    package static let extensionsSubsystemCategories: Set<String> = ["async-runtime"]
    /// #2731/#2729: ext-timers (TimerScheduler) and extension (ExtensionFSWatch) logged under com.prosper.app in the app.
    package static let appSubsystemCategories: Set<String> = Set(["BunHarness", "CodexHarness", "DchServer", "JSONL", "LLMServer", "ccpool"])
        .union(["ext-timers", "extension", "extensions"])   // #2733: the registry's log

    @usableFromInline
    package init() {}

    /// The subsystem a category logged under before #2640.
    package static func subsystem(for category: String) -> String {
        if extensionsSubsystemCategories.contains(category) { return extensionsSubsystem }
        return appSubsystemCategories.contains(category) ? appSubsystem : bundleSubsystem
    }

    @usableFromInline
    package func logger(category: String) -> os.Logger {
        os.Logger(subsystem: Self.subsystem(for: category), category: category)
    }
}
