import XCTest
@testable import ProsperApp
import ProsperShortcuts

/// #2683 (docs/prosper-as-library.md section 3 step 7): ProsperShortcuts is the Shortcuts component's internal target.
/// It depends on the kernel and ProsperCore only, never imports SwiftUI or ProsperApp, and declares `public` only docs
/// 2.2's Shortcuts API (#2706: KeyCombo, Shortcuts, KeyTap, WindowActions; ShortcutsAPITests drives it). These rows pin that boundary, the moved and split files, and the ShortcutRegistry lifted out of
/// AppDelegate.registerHotKeys(), driven through its `register` seam: no row reaches RegisterEventHotKey, creates an
/// event tap or posts an event.
@MainActor
final class ShortcutsTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let shortcutsDir = appDir.appendingPathComponent("Sources/ProsperShortcuts", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)

    /// Moved whole from ProsperApp.
    static let movedFiles = ["EventTap.swift", "GlobalHotKey.swift", "WindowManager.swift"]
    /// Everything ProsperShortcuts holds: the moved files, the two split out (KeyCombo out of Shortcuts.swift,
    /// HyperKeyState out of Extensions/HyperKey.swift), the new registry and SecureInput (#2702, out of
    /// ProsperApp/Autocomplete: the keyboard's secure-input state), and the public API (#2706).
    static let shortcutsFiles = ["EventTap.swift", "GlobalHotKey.swift", "HyperKeyState.swift", "KeyCombo.swift",
                                 "SecureInput.swift", "ShortcutRegistry.swift", "ShortcutsAPI.swift", "WindowManager.swift"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.shortcutsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    /// #2691: the strip drops `//` line comments too, not only `///` doc lines.
    func testTheCommentStripDropsLineComments() {
        XCTAssertEqual(Self.code("let a = 1 // public var b\n/// public var c\nlet d = \"x\""), "let a = 1 \n\nlet d = \"\"")
    }

    private static func appSource(_ path: String) throws -> String {
        try String(contentsOf: prosperAppDir.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: The target

    /// The files are in ProsperShortcuts and gone from ProsperApp (a copy left behind would not compile, but a rename
    /// back would).
    func testTheMovedFilesLiveInProsperShortcutsAndAreGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.shortcutsFiles)
        let all = (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects
            as? [URL] ?? [])
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        let left = all.map(\.lastPathComponent).filter { Self.shortcutsFiles.contains($0) }
        XCTAssertEqual(left, [], "no copy in ProsperApp")
    }

    /// The split halves left in ProsperApp declare none of the moved types.
    func testTheSplitFilesKeepOnlyTheAppHalves() throws {
        let shortcuts = Self.code(try Self.appSource("Shortcuts.swift"))
        let hyper = Self.code(try Self.appSource("Extensions/HyperKey.swift"))
        let layout = Self.code(try Self.appSource("WindowManagerLayout.swift"))
        for decl in ["struct KeyCombo", "struct CustomShortcut", "struct AppShortcut", "enum ShortcutAction",
                     "let unsetKeyCombo"] {
            XCTAssertFalse(shortcuts.contains(decl), decl)
        }
        XCTAssertTrue(shortcuts.contains("enum ShortcutStore"), "the store stays in the app")
        for decl in ["enum HyperMods", "enum HyperSoloAction", "struct HyperKeyState", "enum HyperKeyMapping"] {
            XCTAssertFalse(hyper.contains(decl), decl)
        }
        XCTAssertTrue(hyper.contains("final class HyperKey"), "the live class stays in the app")
        XCTAssertTrue(layout.contains("extension WindowManager"), "the layout entry point stays in the app")
        XCTAssertFalse(layout.contains("enum WindowManager"))
    }

    /// ProsperShortcuts imports the system frameworks it needs, ProsperCore and the kernel only: never SwiftUI or
    /// ProsperApp.
    func testProsperShortcutsImportsNoSwiftUIAndNoApp() throws {
        let allowed: Set<String> = ["Foundation", "AppKit", "Carbon", "CoreGraphics", "ApplicationServices",
                                    "Carbon.HIToolbox", "IOKit", "IOKit.hid", "ProsperCore", "ProsperEngineKernel"]
        let files = try files()
        XCTAssertEqual(files.count, Self.shortcutsFiles.count, "the guard read ProsperShortcuts")
        var imports: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperShortcuts builds without SwiftUI or ProsperApp")
    }

    /// Package.swift: the target depends on exactly the kernel and ProsperCore, ProsperApp and the tests depend on it,
    /// and the package still has no product.
    func testThePackageWiresProsperShortcutsAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperShortcuts",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperShortcuts","#), "ProsperApp depends on ProsperShortcuts")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperShortcuts""#), "the rows import ProsperShortcuts")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// #2706 (step 9d1): docs 2.2's Shortcuts API, exactly. Everything else stays `package`; nothing is `open`.
    static let publicAPI = [
        "KeyCombo.swift: struct KeyCombo", "KeyCombo.swift: var keyCode", "KeyCombo.swift: var carbonModifiers",
        "KeyCombo.swift: var display", "KeyCombo.swift: init",
        "ShortcutsAPI.swift: struct ShortcutID", "ShortcutsAPI.swift: let rawValue", "ShortcutsAPI.swift: init",
        "ShortcutsAPI.swift: struct Registration", "ShortcutsAPI.swift: let id", "ShortcutsAPI.swift: let combo",
        "ShortcutsAPI.swift: let isRegistered",
        "ShortcutsAPI.swift: class Shortcuts", "ShortcutsAPI.swift: init", "ShortcutsAPI.swift: func register",
        "ShortcutsAPI.swift: func unregister", "ShortcutsAPI.swift: func conflicts",
        "ShortcutsAPI.swift: enum PermissionState",
        "ShortcutsAPI.swift: class KeyTap", "ShortcutsAPI.swift: enum Mode", "ShortcutsAPI.swift: typealias Handler",
        "ShortcutsAPI.swift: let mode", "ShortcutsAPI.swift: init", "ShortcutsAPI.swift: var permission",
        "ShortcutsAPI.swift: var isRunning", "ShortcutsAPI.swift: func start", "ShortcutsAPI.swift: func stop",
        "ShortcutsAPI.swift: enum WindowActions", "ShortcutsAPI.swift: func perform",
        "WindowManager.swift: enum WindowAction",
    ]

    /// `public` only on the host API above (EngineTargetTests.publicDeclarations' rule), nothing `open`.
    func testProsperShortcutsDeclaresOnlyTheHostAPIPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+)?(?:let|var|func|init|struct|enum|class|protocol)\b/.wordBoundaryKind(.simple)).count
            hits += EngineTargetTests.publicDeclarations(text).map { "\(f.lastPathComponent): \($0)" }
        }
        XCTAssertTrue(packaged > 50, "the guard read the declarations")
        XCTAssertEqual(hits, Self.publicAPI, "public: the host API only")
    }

    /// AppDelegate binds Prosper's actions to closures and registers them through the registry: it builds no
    /// GlobalHotKey of its own and keeps no list of them.
    func testAppDelegateRegistersThroughTheRegistry() throws {
        let src = Self.code(try Self.appSource("AppDelegate.swift"))
        XCTAssertFalse(src.contains("GlobalHotKey("), "no hotkey built outside the registry")
        XCTAssertFalse(src.contains("[GlobalHotKey]"), "no hotkey list in AppDelegate")
        XCTAssertEqual(src.components(separatedBy: "hotKeyRegistry.register(").count - 1, 4,
                       "built-ins, custom, app and extension shortcuts each register through the registry")
        XCTAssertEqual(src.components(separatedBy: "hotKeyRegistry.unregisterAll()").count - 1, 2,
                       "before a rebuild and at quit")
        XCTAssertTrue(src.contains("reportHotKeyConflicts(hotKeyRegistry.failedLabels)"))
        XCTAssertTrue(src.contains("hotKeyRegistry.registeredChords.map"))
    }

    // MARK: The registry, through its seam

    private final class FakeHandle: ShortcutHandle {
        let isRegistered: Bool
        let keyCode: UInt32
        let modifiers: UInt32
        var unregisters = 0
        init(isRegistered: Bool, keyCode: UInt32, modifiers: UInt32) {
            self.isRegistered = isRegistered
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
        func unregister() { unregisters += 1 }
    }

    /// Records every claim instead of calling Carbon; `refused` ids come back unregistered (another app holds them).
    private final class Recorder {
        var claims: [(keyCode: UInt32, modifiers: UInt32, id: UInt32)] = []
        var handles: [FakeHandle] = []
        var actions: [UInt32: () -> Void] = [:]
        var refused: Set<UInt32> = []

        @MainActor func registry() -> ShortcutRegistry {
            ShortcutRegistry { [self] keyCode, modifiers, id, action in
                claims.append((keyCode, modifiers, id))
                actions[id] = action
                let h = FakeHandle(isRegistered: !refused.contains(id), keyCode: keyCode, modifiers: modifiers)
                handles.append(h)
                return h
            }
        }
    }

    private let optionSpace = KeyCombo(keyCode: 49, carbonModifiers: 2048, display: "\u{2325}Space")
    private let commandShiftD = KeyCombo(keyCode: 2, carbonModifiers: 768, display: "\u{21E7}\u{2318}D")
    private let controlL = KeyCombo(keyCode: 37, carbonModifiers: 4096, display: "\u{2303}L")

    /// Each registration claims its combo's key code and modifiers under its id, in the order made, and is kept.
    func testRegisterClaimsEachChordInOrder() {
        let rec = Recorder()
        let registry = rec.registry()
        XCTAssertTrue(registry.register(id: 1, combo: optionSpace, label: "Open Runner (\u{2325}Space)", action: {}))
        XCTAssertTrue(registry.register(id: 200, combo: commandShiftD, label: "Launch DB", action: {}))
        XCTAssertTrue(registry.register(id: 300, combo: controlL, label: "Run api", action: {}))
        XCTAssertEqual(rec.claims.map(\.id), [1, 200, 300])
        XCTAssertEqual(rec.claims.map(\.keyCode), [49, 2, 37])
        XCTAssertEqual(rec.claims.map(\.modifiers), [2048, 768, 4096])
        XCTAssertEqual(registry.bindings.map(\.id), [1, 200, 300])
        XCTAssertEqual(registry.bindings.map(\.combo), [optionSpace, commandShiftD, controlL])
        XCTAssertEqual(registry.bindings.map(\.label), ["Open Runner (\u{2325}Space)", "Launch DB", "Run api"])
        XCTAssertEqual(registry.failedLabels, [])
        XCTAssertEqual(registry.registeredChords.map(\.keyCode), [49, 2, 37])
        XCTAssertEqual(registry.registeredChords.map(\.modifiers), [2048, 768, 4096])
    }

    /// A chord the system refuses is kept as a binding, reported by its label and left out of the held chords; the
    /// ones around it are untouched.
    func testARefusedChordIsReportedAsAConflict() {
        let rec = Recorder()
        rec.refused = [200]
        let registry = rec.registry()
        XCTAssertTrue(registry.register(id: 1, combo: optionSpace, label: "Open Runner", action: {}))
        XCTAssertFalse(registry.register(id: 200, combo: commandShiftD, label: "Launch DB", action: {}))
        XCTAssertTrue(registry.register(id: 300, combo: controlL, label: "Run api", action: {}))
        XCTAssertEqual(registry.bindings.count, 3, "a refused chord is still a binding")
        XCTAssertEqual(registry.failedLabels, ["Launch DB"])
        XCTAssertEqual(registry.registeredChords.map(\.keyCode), [49, 37])
    }

    /// unregisterAll releases every chord once, refused ones included, and forgets the bindings, so a rebuild starts
    /// empty.
    func testUnregisterAllReleasesEveryChordAndForgets() {
        let rec = Recorder()
        rec.refused = [300]
        let registry = rec.registry()
        registry.register(id: 1, combo: optionSpace, label: "a", action: {})
        registry.register(id: 300, combo: controlL, label: "b", action: {})
        registry.unregisterAll()
        XCTAssertEqual(rec.handles.map(\.unregisters), [1, 1])
        XCTAssertTrue(registry.bindings.isEmpty)
        XCTAssertEqual(registry.failedLabels, [])
        XCTAssertTrue(registry.registeredChords.isEmpty)
        registry.register(id: 1, combo: optionSpace, label: "a", action: {})
        XCTAssertEqual(registry.bindings.map(\.id), [1], "the rebuild holds only its own bindings")
        XCTAssertEqual(rec.handles.first?.unregisters, 1, "a released handle is not released again")
    }

    /// The closure the host bound is the one the press runs; the default-runner flag rides along.
    func testAPressRunsTheBoundActionAndTheRunnerFlagIsKept() {
        let rec = Recorder()
        let registry = rec.registry()
        var fired: [String] = []
        registry.register(id: 1, combo: optionSpace, label: "runner", isDefaultRunner: true) { fired.append("runner") }
        registry.register(id: 2, combo: controlL, label: "translate") { fired.append("translate") }
        rec.actions[2]?()
        rec.actions[1]?()
        XCTAssertEqual(fired, ["translate", "runner"])
        XCTAssertEqual(registry.bindings.map(\.isDefaultRunner), [true, false])
    }

    // MARK: Secure input's holder

    /// #3115: the pid comes from the session dictionary. Made-up dictionaries only: no row turns secure input on or
    /// reads the real one.
    func testTheSecureInputHolderIsReadFromTheSessionDictionary() {
        let key = "kCGSSessionSecureInputPID"
        XCTAssertEqual(SecureInput.culpritPID(session: [key: NSNumber(value: 4321), "other": 7]), 4321)
        XCTAssertEqual(SecureInput.culpritPID(session: [key: Int(pid_t.max)]), pid_t.max)
    }

    /// No dictionary, no key, or a value that cannot be a pid gives none (and never traps).
    func testAnUnusableSecureInputHolderGivesNoPid() {
        let key = "kCGSSessionSecureInputPID"
        XCTAssertNil(SecureInput.culpritPID(session: nil), "no session")
        XCTAssertNil(SecureInput.culpritPID(session: ["other": 4321]), "missing")
        XCTAssertNil(SecureInput.culpritPID(session: [key: 0]), "zero")
        XCTAssertNil(SecureInput.culpritPID(session: [key: -5]), "negative")
        XCTAssertNil(SecureInput.culpritPID(session: [key: Int(pid_t.max) + 1]), "over pid_t")
        XCTAssertNil(SecureInput.culpritPID(session: [key: NSNumber(value: UInt64.max)]), "over Int")
        XCTAssertNil(SecureInput.culpritPID(session: [key: "4321"]), "a text")
    }
}
