import Foundation
import XCTest
@testable import ProsperApp
import ProsperCore
import ProsperEngine
import ProsperSnippets

/// #2702: the base class of rows that need the app's halves of ProsperSnippets' seams (the snippet preferences, the
/// registry, the tap queue, the phone cap): they are set before each row and put back after it, as the app sets them at
/// launch. LauncherSeamsTestCase's shape: XCTestCase's setUp and tearDown are nonisolated, so the overrides are too and
/// enter the main actor by assertion.
@MainActor
class SnippetsSeamsTestCase: XCTestCase {
    nonisolated(unsafe) private static var saved: [SnippetsSeams.Saved] = []

    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            Self.saved.append(SnippetsSeams.Saved())
            SnippetsSeams.install()
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            Self.saved.popLast()?.restore()
        }
        super.tearDown()
    }
}

extension XCTestCase {
    /// #2702: the app's halves of ProsperSnippets' seams for this row only (for classes that cannot take
    /// SnippetsSeamsTestCase as their base): installed now, put back at teardown.
    nonisolated func useSnippetsSeams() {
        let saved = MainActor.assumeIsolated { () -> SnippetsSeams.Saved in
            let s = SnippetsSeams.Saved()
            SnippetsSeams.install()
            return s
        }
        addTeardownBlock { @MainActor in saved.restore() }
    }
}

/// #2702 (docs/prosper-as-library.md section 3 step 12, part 12c): ProsperSnippets is the Snippets component's internal
/// target: the Mac snippet keyboard, library and expander (SnippetServices.swift), rich snippets, the phones' sets and
/// the Text Replacements read (PhoneSnippetStore.swift), moved out of ProsperApp (SecureInput went to ProsperShortcuts
/// and E2EConfig to the kernel), with the app's reaches behind MacSnippetHost. It depends on the kernel, ProsperCore, ProsperShortcuts and ProsperClipboard
/// (AppKit for key events), never imports SwiftUI or ProsperApp, and declares nothing `public`. The fill-in panel and
/// the Snippets pane stay in the app. No row presents the fill-in panel, posts a key event or touches a real board.
final class SnippetsTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let snippetsDir = appDir.appendingPathComponent("Sources/ProsperSnippets", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
    static let snippetsFiles = ["MacSnippetHost.swift", "PhoneSnippetStore.swift", "RichSnippet.swift", "SnippetServices.swift"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.snippetsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    /// Set a `Preferences.defaults` key (the XCTest in-memory store) for the row only.
    @MainActor
    private func setPref(_ value: Any, _ key: String) {
        let d = Preferences.defaults
        let old = d.object(forKey: key)
        d.set(value, forKey: key)
        addTeardownBlock {
            if let old { d.set(old, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }

    // MARK: The target

    /// The services are in ProsperSnippets; ProsperApp/Snippets keeps the fill-in panel and the app's seam half only, and
    /// no copy of a moved file or declaration is left in the app.
    func testTheServicesLiveInProsperSnippetsAndAreGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.snippetsFiles)
        let folder = try FileManager.default.contentsOfDirectory(
            at: Self.prosperAppDir.appendingPathComponent("Snippets", isDirectory: true), includingPropertiesForKeys: nil)
        XCTAssertEqual(folder.map(\.lastPathComponent).sorted(), ["SnippetFillInPanel.swift", "SnippetsSeams.swift"])
        let all = (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects
            as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        XCTAssertEqual(all.map(\.lastPathComponent).filter { Self.snippetsFiles.contains($0) }, [], "no copy in ProsperApp")
        var left: [String] = []
        for f in all {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for gone in ["enum RichSnippet", "struct PhoneSnippetStore", "struct MacSnippetKeyboard", "struct MacSnippetLibrary",
                         "struct MacSnippetPreferences", "enum SecureInput", "enum E2EConfig", "static let shared = SnippetExpander(",
                         "static var read: @MainActor () -> [String: String]"]
            where text.contains(gone) { left.append("\(f.lastPathComponent): \(gone)") }
        }
        XCTAssertEqual(left, [], "the moved declarations are gone from ProsperApp")
    }

    /// ProsperSnippets imports Foundation, AppKit, CoreGraphics, os, ProsperCore, the kernel, ProsperShortcuts and
    /// ProsperClipboard only: never SwiftUI or ProsperApp.
    func testProsperSnippetsImportsNoSwiftUIAndNoApp() throws {
        let allowed: Set<String> = ["Foundation", "AppKit", "CoreGraphics", "os", "ProsperCore",
                                    "ProsperEngineKernel", "ProsperClipboard", "ProsperShortcuts"]
        let files = try files()
        XCTAssertEqual(files.count, Self.snippetsFiles.count, "the guard read ProsperSnippets")
        var imports: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?m)^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func|var|protocol)\s+)?([\w.]+)/) {
                seen += 1
                let name = String(m.1)
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperSnippets builds without SwiftUI or ProsperApp")
    }

    /// Package.swift: the target depends on exactly the kernel, ProsperShortcuts, ProsperClipboard and ProsperCore and
    /// links AppKit; ProsperApp, the umbrella and the tests depend on it; the package still has no product.
    func testThePackageWiresProsperSnippetsAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperSnippets",\s*dependencies: \[([^\]]*)\],\s*linkerSettings: \[([^\]]*)\]/))
        XCTAssertEqual(String(target.1),
                       #""ProsperEngineKernel", "ProsperShortcuts", "ProsperClipboard", .product(name: "ProsperCore", package: "Core")"#)
        XCTAssertEqual(String(target.2), #".linkedFramework("AppKit")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperSnippets","#), "ProsperApp depends on ProsperSnippets")
        let umbrella = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(umbrella.1.contains(#""ProsperSnippets""#), "the umbrella depends on ProsperSnippets")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperSnippets""#), "the rows import ProsperSnippets")
        let clipboard = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperClipboard",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(clipboard.1.contains("ProsperSnippets"), "the board never reaches back into the snippets")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// `package` access at most, never `public` or `open`.
    func testProsperSnippetsDeclaresNothingPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+|mutating\s+|convenience\s+)*(?:let|var|func|init|struct|enum|class|protocol)\b/).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(?:let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/) {
                hits.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(packaged > 60, "the guard read the declarations")
        XCTAssertEqual(hits, [], "package access, not public")
    }

    /// The Engine links the target but cannot start the component without the app's switches, tap queue and panel yet.
    func testTheEngineKeepsTheSnippetsUnavailable() {
        XCTAssertFalse(EngineComponent.snippets.isAvailable)
        XCTAssertEqual(EngineComponent.snippets.dependencies, [.shortcuts])
    }

    // MARK: The seams

    /// Unset, every seam is inert: expansion off, no Text Replacements read, no after-tap work, a fill-in answered as
    /// cancelled without a panel, and every phone put refused with nothing written.
    @MainActor
    func testTheSeamsAreInertUntilTheAppSetsThem() {
        XCTAssertFalse(MacSnippetHost.enabled())
        XCTAssertFalse(MacSnippetHost.autoExpand())
        XCTAssertFalse(MacSnippetHost.expandOnWordBoundary())
        XCTAssertEqual(MacSnippetHost.ignoredBundleIds(), [])
        XCTAssertFalse(MacSnippetHost.compatInsertion("com.example.ed"))
        XCTAssertTrue(MacSnippetHost.restoreClipboard(), "a paste puts the user's clipboard back")
        XCTAssertFalse(MacSnippetHost.textReplacements())
        XCTAssertEqual(MacSnippetHost.phonePutCap, 0)
        XCTAssertTrue(MacSnippetHost.extensionLive() == nil)
        XCTAssertTrue(MacSnippetHost.extensionHost() == nil)
        XCTAssertFalse(SnippetExpander.autoExpandActive, "no expansion before the app's switches")
        XCTAssertFalse(MacSnippetPreferences().expandOnWordBoundary)

        let box = SeamBox()
        MacSnippetKeyboard().afterKey { box.bump() }
        XCTAssertEqual(box.count, 0, "the work is dropped, never run")
        var answered: [[String: String]?] = []
        MacSnippetHost.presentFillIn("t", []) { answered.append($0) }
        XCTAssertEqual(answered.count, 1, "answered at once")
        XCTAssertTrue(answered.first == .some(nil), "as cancelled")

        let url = tempDir("snippets-inert-put").appendingPathComponent(PhoneSnippetStore.fileName)
        let put = #"{"device_id":"dev-1","hash":"h","snippets":[{"name":"a","text":"b"}]}"#
        XCTAssertEqual(PhoneSnippetStore(url: url).put(Data(put.utf8)), .refused("too large"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing written")

        let savedRead = TextReplacements.read
        defer { TextReplacements.read = savedRead }
        TextReplacements.read = { box.bump(); return ["zq2702": "x"] }
        TextReplacements.refresh()
        XCTAssertEqual(box.count, 0, "no Text Replacements read")
        XCTAssertEqual(TextReplacements.items(), [:])
    }

    /// Installed, each seam reads the app's value at the call.
    @MainActor
    func testInstallCarriesTheAppsValues() throws {
        useSnippetsSeams()
        setPref(true, "snippetsEnabled")
        setPref(true, "snippetsAutoExpand")
        setPref(true, "snippetsExpandOnWordBoundary")
        setPref(["com.example.skip"], "snippetsIgnoredBundleIds")
        setPref(["com.example.compat"], "improveCompatBundleIds")
        setPref(false, "snippetsRestoreClipboard")
        setPref(true, "snippetsTextReplacements")
        let previous = CommandRouter.registry
        CommandRouter.registry = nil
        defer { CommandRouter.registry = previous }

        XCTAssertTrue(MacSnippetHost.enabled())
        XCTAssertTrue(MacSnippetHost.autoExpand())
        XCTAssertTrue(MacSnippetHost.expandOnWordBoundary())
        XCTAssertEqual(MacSnippetHost.ignoredBundleIds(), ["com.example.skip"])
        XCTAssertTrue(MacSnippetHost.compatInsertion("com.example.compat"))
        XCTAssertFalse(MacSnippetHost.compatInsertion(nil))
        XCTAssertFalse(MacSnippetHost.restoreClipboard())
        XCTAssertTrue(MacSnippetHost.textReplacements())
        XCTAssertEqual(MacSnippetHost.phonePutCap, DchLibraryOps.fileCap)
        XCTAssertTrue(MacSnippetHost.extensionLive() == nil, "no registry: ungated")
        XCTAssertTrue(SnippetExpander.autoExpandActive)
        setPref(false, "snippetsEnabled")
        XCTAssertFalse(MacSnippetHost.enabled(), "read at the call")

        let reg = try gateFixture([(CommandRouter.calcID, [])]).registry()   // no Snippets extension
        CommandRouter.registry = reg
        XCTAssertTrue(MacSnippetHost.extensionLive() == false, "the registry set now, read at the call")
        XCTAssertTrue(MacSnippetHost.extensionHost() === reg)

        let box = SeamBox()
        var queued: [@MainActor @Sendable () -> Void] = []
        let savedTap = AutocompleteEngine.afterTap
        defer { AutocompleteEngine.afterTap = savedTap }
        AutocompleteEngine.afterTap = { queued.append($0) }
        MacSnippetHost.afterTap { box.bump() }
        XCTAssertEqual(queued.count, 1, "the work goes on the tap's after-callback queue")
        queued.first?()
        XCTAssertEqual(box.count, 1)
    }

    /// The fill-in seams reach the app's panel; read, never called here (a row never shows the panel).
    func testInstallHandsTheFillInPanelToTheTarget() throws {
        let text = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("Snippets/SnippetsSeams.swift"),
                                        encoding: .utf8))
        XCTAssertTrue(text.contains(/MacSnippetHost\.presentFillIn = \{ title, fields, done in\s*SnippetFillInPanel\.shared\.present\(title: title, fields: fields, done: done\)\s*\}/))
        XCTAssertTrue(text.contains("MacSnippetHost.revealFillIn = { SnippetFillInPanel.shared.reveal() }"))
    }

    /// `Saved` puts back every seam a row replaced.
    @MainActor
    func testSavedRestoresEverySeam() {
        let outer = SnippetsSeams.Saved()
        defer { outer.restore() }
        let box = SeamBox()
        func mark(_ on: Bool) {
            MacSnippetHost.enabled = { on }
            MacSnippetHost.autoExpand = { on }
            MacSnippetHost.expandOnWordBoundary = { on }
            MacSnippetHost.ignoredBundleIds = { on ? ["on"] : [] }
            MacSnippetHost.compatInsertion = { _ in on }
            MacSnippetHost.restoreClipboard = { on }
            MacSnippetHost.textReplacements = { on }
            MacSnippetHost.phonePutCap = on ? 7 : 1
            MacSnippetHost.extensionLive = { on }
            MacSnippetHost.extensionHost = { if on { box.bump() }; return nil }
            MacSnippetHost.afterTap = { _ in if on { box.bump() } }
            MacSnippetHost.presentFillIn = { _, _, _ in if on { box.bump() } }
            MacSnippetHost.revealFillIn = { if on { box.bump() } }
        }
        mark(true)
        let saved = SnippetsSeams.Saved()
        mark(false)
        saved.restore()
        XCTAssertTrue(MacSnippetHost.enabled())
        XCTAssertTrue(MacSnippetHost.autoExpand())
        XCTAssertTrue(MacSnippetHost.expandOnWordBoundary())
        XCTAssertEqual(MacSnippetHost.ignoredBundleIds(), ["on"])
        XCTAssertTrue(MacSnippetHost.compatInsertion(nil))
        XCTAssertTrue(MacSnippetHost.restoreClipboard())
        XCTAssertTrue(MacSnippetHost.textReplacements())
        XCTAssertEqual(MacSnippetHost.phonePutCap, 7)
        XCTAssertTrue(MacSnippetHost.extensionLive() == true)
        _ = MacSnippetHost.extensionHost()
        XCTAssertEqual(box.count, 1, "extensionHost")
        MacSnippetHost.afterTap {}
        XCTAssertEqual(box.count, 2, "afterTap")
        MacSnippetHost.presentFillIn("t", []) { _ in }
        XCTAssertEqual(box.count, 3, "presentFillIn")
        MacSnippetHost.revealFillIn()
        XCTAssertEqual(box.count, 4, "revealFillIn")
    }

    /// AppDelegate installs the seams at launch, right after the Clipboard's.
    func testAppDelegateInstallsTheSeamsAtLaunch() throws {
        let text = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("AppDelegate.swift"),
                                        encoding: .utf8))
        // The comment line between the two calls is stripped to blanks, so whitespace of any length separates them.
        XCTAssertTrue(text.contains(/ClipboardSeams\.install\(\)\s*SnippetsSeams\.install\(\)/))
    }
}

/// A call counter a @Sendable seam can bump.
private final class SeamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}
