import Foundation
import XCTest
@testable import ProsperApp
import ProsperLauncher

/// #2686: rows that run the live file actions or the search's viewable rule install the app's launcher seams
/// (`LauncherSeams.install()`: the viewer, the scratch board under XCTest, the document rule) and put back what was
/// there. XCTest runs setUp and tearDown on the main thread. The class is main-actor-isolated because most of its
/// subclasses are (a main-actor class may not subclass a nonisolated Swift class); XCTestCase's setUp and tearDown are
/// nonisolated, so the overrides are too (AgentWindowIslandReturnTests' shape) and enter the main actor by assertion.
@MainActor
class LauncherSeamsTestCase: XCTestCase {
    nonisolated(unsafe) private static var saved: [LauncherSeams.Saved] = []

    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            Self.saved.append(LauncherSeams.Saved())
            LauncherSeams.install()
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            Self.saved.popLast()?.restore()
        }
        super.tearDown()
    }
}

/// #2686 (docs/prosper-as-library.md section 3 step 12, part 12a): ProsperLauncher is the Launcher component's internal
/// target: the Mac services behind ProsperCore's launcher seams, moved out of ProsperApp/Commands. It depends on the
/// kernel and ProsperCore (AppKit for NSWorkspace, ApplicationServices for menu commands), never imports SwiftUI or
/// ProsperApp, and declares nothing `public`. CommandRouter and CoreServices stay in the app.
final class LauncherTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let launcherDir = appDir.appendingPathComponent("Sources/ProsperLauncher", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)
    static let launcherFiles = ["AppIndex.swift", "FileActions.swift", "FileSearchEngine.swift", "LauncherShared.swift",
                                "MenuCommandIndex.swift", "Quickdirs.swift", "SystemCommands.swift"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.launcherDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    // MARK: The target

    /// The services are in ProsperLauncher; ProsperApp/Commands keeps CommandRouter and CoreServices only, and no copy
    /// of a moved file or declaration is left in the app.
    func testTheServicesLiveInProsperLauncherAndAreGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.launcherFiles)
        let commands = try FileManager.default.contentsOfDirectory(
            at: Self.prosperAppDir.appendingPathComponent("Commands", isDirectory: true), includingPropertiesForKeys: nil)
        XCTAssertEqual(commands.map(\.lastPathComponent).sorted(), ["CommandRouter.swift", "CoreServices.swift"])
        let all = (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects
            as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        XCTAssertEqual(all.map(\.lastPathComponent).filter { Self.launcherFiles.contains($0) }, [], "no copy in ProsperApp")
        var left: [String] = []
        for f in all {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for gone in ["final class AppIndex", "final class MenuCommandIndex", "enum FileSearchEngine", "enum FileActions",
                         "enum QuickdirStore", "enum QuicklinkStore", "enum ShellRunner", "enum AppLauncher",
                         "static let shared = FrecencyStore(", "static let shared = CurrencyService("]
            where text.contains(gone) { left.append("\(f.lastPathComponent): \(gone)") }
        }
        XCTAssertEqual(left, [], "the moved declarations are gone from ProsperApp")
    }

    /// ProsperLauncher imports Foundation, AppKit, ApplicationServices, UniformTypeIdentifiers, os, ProsperCore and the
    /// kernel only: never SwiftUI or ProsperApp.
    func testProsperLauncherImportsNoSwiftUIAndNoApp() throws {
        let allowed: Set<String> = ["Foundation", "AppKit", "ApplicationServices", "UniformTypeIdentifiers", "os",
                                    "ProsperCore", "ProsperEngineKernel"]
        let files = try files()
        XCTAssertEqual(files.count, Self.launcherFiles.count, "the guard read ProsperLauncher")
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
        XCTAssertEqual(imports, [], "ProsperLauncher builds without SwiftUI or ProsperApp")
    }

    /// Package.swift: the target depends on exactly the kernel and ProsperCore, ProsperApp, the umbrella and the tests
    /// depend on it, and the package still has no product.
    func testThePackageWiresProsperLauncherAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperLauncher",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", .product(name: "ProsperCore", package: "Core")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperLauncher","#), "ProsperApp depends on ProsperLauncher")
        let umbrella = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(umbrella.1.contains(#""ProsperLauncher""#), "the umbrella depends on ProsperLauncher")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperLauncher""#), "the rows import ProsperLauncher")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// `package` access at most, never `public` or `open`.
    func testProsperLauncherDeclaresNothingPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files() {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|nonisolated\s+)?(?:let|var|func|init|struct|enum|class|protocol)\b/).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(?:let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/) {
                hits.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(packaged > 40, "the guard read the declarations")
        XCTAssertEqual(hits, [], "package access, not public")
    }

    // MARK: The seams

    /// Unset, the seams are inert: the viewer views nothing, the copy actions copy nothing and answer not handled,
    /// and no search hit is viewable. Each row puts back what it replaced.
    @MainActor
    func testTheSeamsAreInertUntilTheAppSetsThem() throws {
        let saved = LauncherSeams.Saved()
        defer { saved.restore() }
        FileActions.viewText = { _, _ in false }
        FileActions.copyBoard = { nil }
        FileSearchEngine.documentRule = { _, _ in false }
        let file = tempDir("launcher-inert").appendingPathComponent("a.md")
        try Data("# a\n".utf8).write(to: file)
        XCTAssertFalse(FileActions.perform(FileActions.ID.view, path: file.path, viewable: true), "no viewer: not handled")
        XCTAssertFalse(FileActions.perform(FileActions.ID.copyPath, path: file.path), "no board: not handled")
        XCTAssertFalse(FileActions.perform(FileActions.ID.copyFile, path: file.path), "no board: not handled")
        XCTAssertFalse(FileSearchEngine.isViewable(path: file.path, isDir: false, contentTypeTree: []))
    }

    /// Set (as AppDelegate does at launch), the viewer seam gets the URL and the mark, the copy actions write the
    /// board the seam hands out (a named scratch board here, never the general one), and the document rule answers.
    @MainActor
    func testTheSeamsCarryWhatTheAppSets() throws {
        let saved = LauncherSeams.Saved()
        defer { saved.restore() }
        var viewed: [(String, Bool)] = []
        FileActions.viewText = { url, viewable in viewed.append((url.lastPathComponent, viewable)); return true }
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.launcher-tests.\(getpid())"))
        defer { board.releaseGlobally() }
        FileActions.copyBoard = { board }
        var asked: [String] = []
        FileSearchEngine.documentRule = { url, _ in asked.append(url.lastPathComponent); return true }
        let file = tempDir("launcher-set").appendingPathComponent("a.md")
        try Data("# a\n".utf8).write(to: file)
        XCTAssertTrue(FileActions.perform(FileActions.ID.view, path: file.path, viewable: true))
        XCTAssertEqual(viewed.map(\.0), ["a.md"])
        XCTAssertEqual(viewed.map(\.1), [true])
        XCTAssertTrue(FileActions.perform(FileActions.ID.copyPath, path: file.path))
        XCTAssertEqual(board.string(forType: .string), file.path)
        XCTAssertTrue(FileSearchEngine.isViewable(path: file.path, isDir: false, contentTypeTree: []))
        XCTAssertEqual(asked, ["a.md"])
        XCTAssertFalse(FileSearchEngine.isViewable(path: file.path, isDir: true, contentTypeTree: []), "never a folder")
    }

    /// AppDelegate installs the seams at launch, right after ProsperDCH's.
    func testAppDelegateInstallsTheSeamsAtLaunch() throws {
        let text = Self.code(try String(contentsOf: Self.prosperAppDir.appendingPathComponent("AppDelegate.swift"),
                                        encoding: .utf8))
        // The comment line between the two calls is stripped to blanks, so whitespace of any length separates them.
        XCTAssertTrue(text.contains(/ProsperDCHWiring\.install\(\)\s*LauncherSeams\.install\(\)/))
    }
}
