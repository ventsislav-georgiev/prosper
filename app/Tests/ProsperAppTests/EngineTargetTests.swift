import XCTest
@testable import ProsperApp
@testable import ProsperEngineKernel
import ProsperCore

/// #2643 (docs/prosper-as-library.md section 3 step 4, first slice): ProsperEngineKernel is an internal target ProsperApp
/// depends on. It holds Perf, EngineHost, the owner lock, OutsideText and the app's defaults store, and builds without
/// AppKit, SwiftUI, MLX or libghostty. These rows pin the boundary and the three seams the move needed.
/// #2681 (section 3 step 5, phase 5a): the target was ProsperEngine and is ProsperEngineKernel (ProsperEngine becomes the
/// umbrella product later). It gained the settings store behind EngineSettings (EngineSettingsStore.swift); the typed
/// reads stay in ProsperApp as an extension.
/// #2693 (phase 5a2): ProcessRun is a kernel member, with the group kill and the live-group registry it calls
/// (ProcessGroups.swift, out of CodexHarness, whose old names forward to them).
final class EngineTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let engineDir = appDir.appendingPathComponent("Sources/ProsperEngineKernel", isDirectory: true)

    static let movedFiles = ["AppDefaults.swift", "BoundedFileRead.swift", "E2EConfig.swift", "EngineHost.swift", "EngineOwnerLock.swift", "EngineSettingsStore.swift",
                              "ExtensionFSWatch.swift", "FilePaths.swift", "JSONDepth.swift", "KillProcessSupport.swift", "OrderedJSON.swift", "OutsideText.swift", "Perf.swift", "ProcessGroups.swift", "ProcessRun.swift",
                              "SessionBackend.swift", "ShellRunner.swift"]   // #2690: the port; #2644: OrderedJSON (ManagedConfig, Kit and the pool read it);
                                                        // #2702: E2EConfig (snippets and LaunchAtLogin read it); #2687: BoundedFileRead;
                                                        // #2729: the FS watcher and FilePaths (ProsperLedger watches through it)
                                                        // #2747: ShellRunner and KillProcessSupport (host.shell, host.process)
                                                        // #3605: JSONDepth (ctl and the DCH component count by it)

    private func engineFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.engineDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    /// #2691: the strip drops `//` line comments too, not only `///` doc lines.
    func testTheCommentStripDropsLineComments() {
        XCTAssertEqual(Self.code("let a = 1 // public var b\n/// public var c\nlet d = \"x\""), "let a = 1 \n\nlet d = \"\"")
    }

    /// The moved files are in the engine and gone from the app (a copy left behind would not compile, but a rename back
    /// would, and would keep the engine's UI-free rule off them).
    func testTheMovedFilesLiveInTheEngine() throws {
        let names = try engineFiles().map(\.lastPathComponent).sorted()
        XCTAssertEqual(names, Self.movedFiles)
        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let left = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .map(\.lastPathComponent).filter { Self.movedFiles.contains($0) }
        XCTAssertEqual(left, [], "no copy in ProsperApp")
    }

    /// The engine imports Foundation, Darwin, os and ProsperCore only, and names no AppKit type.
    func testTheEngineImportsNoUIAndNamesNoAppKitType() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "os", "os.log", "ProsperCore", "CryptoKit"]   // #2644: OrderedJSON hashes
        let ui = /\b(NSApp|NSApplication|NSRunningApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel)\b/.wordBoundaryKind(.simple)
        let files = try engineFiles()
        XCTAssertEqual(files.count, Self.movedFiles.count, "the guard read the engine")
        var imports: [String] = [], hits: [String] = []
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertEqual(imports, [], "the engine builds without AppKit, SwiftUI, MLX or libghostty")
        XCTAssertEqual(hits, [], "no AppKit type in the engine")
    }

    /// #2729 (docs/prosper-as-library.md section 3 step 14, phase 2): the FS watcher is the kernel's. ExtensionFSWatch.swift
    /// declares the watcher, SecretPaths, FSReads and FSWatchRun with `package` access and imports Foundation, os and
    /// Darwin only (realpath(3) in place of the app's Kit reader); FilePaths is the kernel's too; ProsperApp declares none
    /// of them again.
    func testTheFSWatchLivesInTheKernelOnFoundationOsAndDarwinOnly() throws {
        let watch = Self.code(try String(contentsOf: Self.engineDir.appendingPathComponent("ExtensionFSWatch.swift"),
                                         encoding: .utf8))
        let imports = ImportScan.modules(in: watch)
        XCTAssertEqual(imports.sorted(), ["Darwin", "Foundation", "os"], "Foundation, os and Darwin only")
        for decl in ["package final class ExtensionFSWatch", "package enum SecretPaths", "package enum FSReads",
                     "package struct FSWatchRun"] {
            XCTAssertTrue(watch.contains(decl), decl)
        }
        XCTAssertFalse(watch.contains("KitPOSIXFileReader"), "realpath(3) in the kernel, not the app's Kit reader")
        XCTAssertTrue(watch.contains("Darwin.realpath("), "the realpath(3) helper")
        let paths = Self.code(try String(contentsOf: Self.engineDir.appendingPathComponent("FilePaths.swift"), encoding: .utf8))
        XCTAssertTrue(paths.contains("package enum FilePaths"), "FilePaths is the kernel's")
        let app = Self.appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
        let files = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertTrue(files.count > 100, "the guard walked ProsperApp")
        let moved = /\b(?:struct|enum|class|actor|protocol|typealias)\s+(ExtensionFSWatch|SecretPaths|FSReads|FSWatchRun|FilePaths)\b/.wordBoundaryKind(.simple)
        var left: [String] = []
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) { left.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertEqual(left, [], "declared once, in the kernel")
    }

    /// #2747 (plan #2745 phase 2): the shell runner and the process-stop rules are the kernel's, `package`, on Foundation
    /// (and Darwin for libproc); no other target declares them again, so Launcher's `> cmd`, the stats popups and the
    /// engine's host services share one copy.
    func testTheShellRunnerAndTheProcessRulesLiveInTheKernelOnly() throws {
        let shell = Self.code(try String(contentsOf: Self.engineDir.appendingPathComponent("ShellRunner.swift"), encoding: .utf8))
        XCTAssertEqual(ImportScan.modules(in: shell).sorted(), ["Foundation"])
        XCTAssertTrue(shell.contains("package enum ShellRunner"), "ShellRunner is the kernel's")
        let rules = Self.code(try String(contentsOf: Self.engineDir.appendingPathComponent("KillProcessSupport.swift"),
                                         encoding: .utf8))
        XCTAssertEqual(ImportScan.modules(in: rules).sorted(), ["Darwin", "Foundation"])
        XCTAssertTrue(rules.contains("package enum KillProcessSupport"), "the rules are the kernel's")
        let sources = Self.appDir.appendingPathComponent("Sources", isDirectory: true)
        let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" && !$0.path.contains("/ProsperEngineKernel/") }
        XCTAssertTrue(files.count > 100, "the guard walked Sources")
        let moved = /\b(?:struct|enum|class|actor|protocol|typealias)\s+(ShellRunner|KillProcessSupport)\b/.wordBoundaryKind(.simple)
        var left: [String] = []
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) { left.append("\(f.lastPathComponent): \(m.1)") }
        }
        XCTAssertEqual(left, [], "declared once, in the kernel")
    }

    /// Package.swift: the engine target depends on ProsperCore only, ProsperApp and the tests depend on it, and it is
    /// no product (step 6 makes products).
    func testThePackageWiresTheEngineAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperEngineKernel",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #".product(name: "ProsperCore", package: "Core")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperEngineKernel","#), "ProsperApp depends on the engine")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperEngineKernel""#), "the rows import the engine")
        XCTAssertFalse(pkg.contains(#"products: ["ProsperEngineKernel"]"#) || pkg.contains(#".library(name: "ProsperEngineKernel""#),
                       "no product yet")
        // #2681: the package has no product at all (the umbrella ProsperEngine and the component products are step 9),
        // and the old target name is gone, folder included.
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no new product")
        // #2691: the name ProsperEngine is the umbrella target now (Sources/ProsperEngine holds Engine.swift only, which
        // ProsperEngineTargetTests pins with swiftFiles(under:)); none of the kernel's files is in it.
        let umbrella = Self.appDir.appendingPathComponent("Sources/ProsperEngine", isDirectory: true)
        XCTAssertEqual(Self.swiftFiles(under: umbrella).filter { Self.movedFiles.contains($0) }, [],
                       "no kernel file in the umbrella's folder")
    }

    /// The .swift files under `dir`, by name (none for a missing folder).
    static func swiftFiles(under dir: URL) -> [String] {
        (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }.map(\.lastPathComponent)
    }

    /// #2693: the old-folder check passes a folder a checkout kept with only a .DS_Store in it, and still finds a source.
    func testTheOldFolderCheckSkipsAStrayFileAndFindsASource() throws {
        let dir = tempDir("old-engine-folder")
        XCTAssertEqual(Self.swiftFiles(under: dir.appendingPathComponent("missing")), [], "a missing folder holds nothing")
        try Data().write(to: dir.appendingPathComponent(".DS_Store"))
        XCTAssertEqual(Self.swiftFiles(under: dir), [], "a .DS_Store is not a source")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("Sub/Left.swift"))
        XCTAssertEqual(Self.swiftFiles(under: dir), ["Left.swift"], "a source left behind is found")
    }

    /// #2704: every `public` or `open` declaration of `code` (comments and strings already out), in order, as
    /// "<kind> <name>" ("init" alone; "open " in front of an open one). The target rows compare it to their exact list.
    static func publicDeclarations(_ code: String) -> [String] {
        code.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b[ \t]*(\w*)/.wordBoundaryKind(.simple))
            .map { m in
                let decl = "\(m.2) \(m.3)".trimmingCharacters(in: .whitespaces)
                return m.1 == "open" ? "open \(decl)" : decl
            }
    }

    /// #2704: the kernel's public declarations, by file (docs 2.2's EngineHost, ToolLocator, EngineLog and the role).
    static let publicAPI = [
        "EngineHost.swift: struct EngineHost", "EngineHost.swift: var storageRoot", "EngineHost.swift: var tools",
        "EngineHost.swift: var defaults", "EngineHost.swift: var log", "EngineHost.swift: init",
        "EngineHost.swift: struct ToolLocator", "EngineHost.swift: var dch", "EngineHost.swift: var poolKeeper",
        "EngineHost.swift: var poolLauncher", "EngineHost.swift: init", "EngineHost.swift: protocol EngineLog",
        "EngineOwnerLock.swift: enum EngineRole",
        // #2760: ExtensionHostServices.shellRunCapped names it (the ProsperExtensions public surface).
        "ProcessRun.swift: enum ShellExit",
        // #2707: SessionActions.attach's answer.
        "SessionBackend.swift: struct BackendSpawn", "SessionBackend.swift: let path", "SessionBackend.swift: let args",
        "SessionBackend.swift: let env",
    ]

    /// #2681: kernel declarations are `package` at most. #2704 (step 9b): `public` only on the host API, nothing `open`.
    func testTheKernelDeclaresOnlyTheHostAPIPublic() throws {
        var hits: [String] = []
        for f in try engineFiles().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            hits += Self.publicDeclarations(text).map { "\(f.lastPathComponent): \($0)" }
        }
        XCTAssertEqual(hits, Self.publicAPI, "public: the host API only")
    }

    /// #2704: the declaration reader names kind and name, `init` alone, and marks `open`.
    func testThePublicDeclarationReader() {
        let code = "public struct A {\n public private(set) var b: Int\n public init() {}\n public static func < (x: A, y: A)\n}\n"
            + "open class C {}\npublic nonisolated var d: Int\npackage var e = 1\nprivate let f = 2\n"
        XCTAssertEqual(Self.publicDeclarations(code), ["struct A", "var b", "init", "func", "open class C", "var d"])
    }

    /// #2681: the settings store is the kernel's (EngineSettingsStore.swift: the struct, `current` and the key names), and
    /// ProsperApp's EngineSettings.swift only extends it with the reads whose value types are ProsperApp's.
    func testTheSettingsStoreIsTheKernelsAndTheAppOnlyExtendsIt() throws {
        let kernel = try String(contentsOf: Self.engineDir.appendingPathComponent("EngineSettingsStore.swift"), encoding: .utf8)
        XCTAssertTrue(kernel.contains("package struct EngineSettings {"))
        XCTAssertTrue(kernel.contains("    package enum Key {"))
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperApp/EngineSettings.swift"),
                             encoding: .utf8)
        XCTAssertTrue(app.firstMatch(of: /\b(struct|enum|class)\s+EngineSettings\b/.wordBoundaryKind(.simple)) == nil, "no second declaration in ProsperApp")
        XCTAssertTrue(app.firstMatch(of: /\benum\s+Key\b/.wordBoundaryKind(.simple)) == nil, "the key names are the kernel's alone")
        XCTAssertTrue(app.contains("\nextension EngineSettings {\n"))
        // The kernel's store reads what is written under the key name on the store it was given.
        let store = scratchDefaults("engine-kernel-store")
        let settings = EngineSettings(store: store)
        XCTAssertTrue(settings.store === store)
        XCTAssertEqual(EngineSettings.Key.clipboardHistoryEnabled, SettingsKeys.clipboardHistoryEnabled)
        store.set("api-qa", forKey: EngineSettings.Key.agentIslandCodexCommand)
        XCTAssertEqual(settings.agentIslandCodexCommand, "api-qa")
        XCTAssertTrue(EngineSettings.current.store === EngineHost.current.defaults, "current reads the host's store")
    }

    // MARK: The seams the move needed

    /// Perf records an op through Perf.opRecorder, which PerfRecorder.sink's didSet sets and clears: nothing records
    /// (and `begin` reads no clock) exactly while the sink is nil.
    func testPerfRecordsExactlyWhileTheSinkIsSet() throws {
        let was = PerfRecorder.sink
        defer { PerfRecorder.sink = was }
        PerfRecorder.sink = nil
        XCTAssertTrue(Perf.opRecorder == nil, "no sink: no recorder")
        let off = Perf.begin("tap.key")
        XCTAssertEqual(off.t0, 0, "off: no clock read")
        Perf.end("tap.key", off)
        let store = PerfStore(dir: tempDir())
        PerfRecorder.sink = store
        XCTAssertTrue(Perf.opRecorder != nil, "a sink: the recorder is on")
        let op = Perf.begin("tap.key")
        XCTAssertNotEqual(op.t0, 0, "on: the op is timed")
        PerfRecorder.sink = nil
        XCTAssertTrue(Perf.opRecorder == nil, "cleared with the sink")
        Perf.end("tap.key", op)   // after the sink: the signpost ends, nothing is recorded (no PerfRecorder state left)
    }

    /// Perf.now is PerfRecorder's clock (the recorder subtracts one from the other).
    func testPerfClockIsTheRecordersClock() {
        let a = PerfRecorder.now(), b = Perf.now(), c = PerfRecorder.now()
        XCTAssertTrue(a <= b && b <= c, "\(a) \(b) \(c)")
    }

    /// The engine's lock has no AppKit: unset, a yield asker reads as unknown, so no request is honored.
    @MainActor
    func testTheLockHasNoBundleLookupOfItsOwn() throws {
        let lock = EngineOwnerLock(path: tempDir().appendingPathComponent("owner.lock").path, bundleID: nil,
                                   version: "1.0", channel: nil)
        XCTAssertTrue(lock.bundleIDOf(getpid()) == nil)
        XCTAssertTrue(lock.bundleIDOf(1) == nil)
    }

    /// The app sets the lookup (NSRunningApplication) before it starts the lock, which observes yields from then on.
    func testTheAppSetsTheLocksBundleLookupBeforeStart() throws {
        let src = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperApp/AppDelegate.swift"), encoding: .utf8)
        let body = try XCTUnwrap(src.firstMatch(of: /private func startEngineOwnerLock\(\) \{[\s\S]*?\n    \}\n/)).0
        let set = try XCTUnwrap(body.range(of: "lock.bundleIDOf = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }"))
        let start = try XCTUnwrap(body.range(of: "lock.start()"))
        XCTAssertLessThan(set.lowerBound, start.lowerBound, "set before start")
    }

    /// One store: Preferences.defaults is AppDefaults.store, the one EngineHost.standard reads, and under XCTest it is
    /// the in-memory scratch store, never the app's or the operator's.
    func testPreferencesAndTheEngineShareOneStore() {
        XCTAssertTrue(Preferences.defaults === AppDefaults.store)
        XCTAssertTrue(EngineHost.standard.defaults === AppDefaults.store)
        XCTAssertTrue(AppDefaults.store is XCTestDefaults, "the scratch in-memory suite, never the app's")
        XCTAssertEqual(Preferences.scratchSuitePath, AppDefaults.scratchSuitePath)
    }
}
