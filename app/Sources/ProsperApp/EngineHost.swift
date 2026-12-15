import Foundation

/// #2639 (docs/prosper-as-library.md section 2.4, step 1a): what the host app supplies to the engine folders
/// (SessionBackend, Server, AgentIsland, AgentWindow, the account pool, Control, Harness and the managed config core).
/// Internal to ProsperApp; not a target and not public yet. Every engine store path is computed from `storageRoot`,
/// and every bundled tool comes from `tools`, so nothing in those folders asks Application Support or Bundle.main itself
/// (EngineHostTests.testNoEngineFolderLooksUpSupportOrBundledTools pins that).
///
/// `current` is today's values: Prosper's Application Support folder and its own bundle. A test that replaces it
/// restores it (`let saved = EngineHost.current; defer { EngineHost.current = saved }`, or in tearDown), as the
/// other static seams (SessionBackends.pathOverride, ControlServer.socketPathOverride) are.
struct EngineHost: Sendable {
    /// Every engine store lives below this folder. Prosper: ~/Library/Application Support/Prosper.
    var storageRoot: URL
    /// Where the bundled tools are.
    var tools: ToolLocator

    /// The process-wide host. Built once, on first use, from today's values.
    nonisolated(unsafe) static var current = EngineHost.standard

    /// Prosper's own values: the Application Support folder and the app bundle's tools.
    static var standard: EngineHost { EngineHost(storageRoot: standardStorageRoot, tools: .bundled) }

    /// ~/Library/Application Support/Prosper. The temporary folder only if the system names no Application Support
    /// folder at all (the control socket's old fallback; the other stores had none).
    static var standardStorageRoot: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("Prosper", isDirectory: true)
    }
}

/// The tools the engine runs from the host's bundle. Locating only: nothing here checks, probes or runs a tool
/// (the trust rule and the version probe stay with their callers).
struct ToolLocator: Sendable {
    /// The dch Prosper ships: Contents/Resources/dch. nil when the bundle has no resource folder.
    var dch: URL?
    /// The account pool's port keeper: Contents/MacOS/CCPoolKeeper.
    var poolKeeper: URL
    /// The bundled ccpool extension's launcher: Contents/Resources/extensions/ccpool/bin/ccpool-launch. nil when the
    /// app has no bundled extensions folder (a bare `swift run`).
    var poolLauncher: URL?

    /// The app bundle's copies (Bundle.main). The extensions folder is found as ExtensionRegistry.bundledSystemDir
    /// finds it (that one is main-actor isolated; this is read from any thread).
    static var bundled: ToolLocator {
        located(resources: Bundle.main.resourceURL, bundle: Bundle.main.bundleURL,
                extensions: Bundle.main.url(forResource: "extensions", withExtension: nil))
    }

    /// The layout rule: a bundle's resource folder, the bundle itself and its bundled extensions folder.
    static func located(resources: URL?, bundle: URL, extensions: URL?) -> ToolLocator {
        ToolLocator(dch: resources?.appendingPathComponent("dch"),
                    poolKeeper: bundle.appending(path: "Contents/MacOS/CCPoolKeeper"),
                    poolLauncher: extensions?.appending(path: "ccpool/bin/ccpool-launch"))
    }
}
