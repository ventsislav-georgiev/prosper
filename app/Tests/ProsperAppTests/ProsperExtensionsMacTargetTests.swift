import Foundation
import XCTest

/// #2749 (OQ-257, plan #2745 phase 4): the extension host's Mac layer is the ProsperExtensionsMac target. These rows pin
/// its files, its boundary (the allowed system frameworks and Prosper targets only; never SwiftUI, ProsperApp, MLX or
/// ProsperHelperProtocol; `package` only, nothing public) and both manifests. They read sources as text only.
final class ProsperExtensionsMacTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let macDir = appDir.appendingPathComponent("Sources/ProsperExtensionsMac", isDirectory: true)

    /// #2750: the system services moved in from ProsperApp's ExtensionSystemServices.swift.
    static let macFiles = ["AppControl.swift", "ExtensionResources.swift", "FrontmostApp.swift", "KeyboardSource.swift",
                           "MacExtensionHostServices.swift", "Scripting.swift", "SystemInfo.swift"]
    /// #2750: UniformTypeIdentifiers (the picker's `.application` filter), IOKit's ps and pwr_mgt submodules (battery,
    /// power assertions) and the standard library's Synchronization (NetworkRoute's Atomic).
    static let allowedImports: Set<String> = [
        "Foundation", "os", "os.log", "AppKit", "ApplicationServices", "UserNotifications", "IOKit", "IOKit.ps",
        "IOKit.pwr_mgt", "Network", "SystemConfiguration", "Carbon", "UniformTypeIdentifiers", "Synchronization",
        "ProsperExtensions", "ProsperEngineKernel", "ProsperCore", "ProsperClipboard",
        "ProsperLauncher", "ProsperDCH", "ProsperSnippets", "ProsperShortcuts", "ProsperEngine",
    ]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.macDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: appDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    func testTheTargetHoldsTheMacServicesFile() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.macFiles)
        let text = Self.code(try Self.source("Sources/ProsperExtensionsMac/MacExtensionHostServices.swift"))
        XCTAssertTrue(text.contains("public final class MacExtensionHostServices: ExtensionHostServicesForwarding, @unchecked Sendable"))   // #2761
    }

    /// Imports only from the allowlist; no SwiftUI, ProsperApp, MLX or ProsperHelperProtocol word; nothing open, and
    /// nothing public past `publicAPI` and the requirement witnesses (#2761: the host surface).
    func testTheTargetImportsOnlyTheAllowlistAndDeclaresOnlyTheHostAPIPublic() throws {
        let banned = /\b(SwiftUI|ProsperApp|MLX\w*|ProsperHelperProtocol|LiveExtensionHostServices|URLServices|Preferences)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.macFiles.count, "the guard read ProsperExtensionsMac")
        var imports: [String] = [], hits: [String] = [], seen = 0, packaged = 0
        var publics: [String: [String]] = [:], witnesses: [String: Int] = [:], opens: [String] = []
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !Self.allowedImports.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: banned) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+)*(?:let|var|func|init|struct|enum|class|protocol)\b/.wordBoundaryKind(.simple)).count
            let name = f.lastPathComponent
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|indirect|mutating|nonisolated|convenience|package\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b\s*(\w*)/.wordBoundaryKind(.simple)) {
                if m.1 == "open" { opens.append("\(name): \(m.2) \(m.3)"); continue }
                // The requirement witnesses (func) are counted, not named: the protocol's own list is pinned by
                // ProsperExtensionsTargetTests.
                if Self.publicWitnesses[name] != nil, m.2 == "func" { witnesses[name, default: 0] += 1; continue }
                publics[name, default: []].append(m.3.isEmpty ? String(m.2) : "\(m.2) \(m.3)")
            }
        }
        XCTAssertTrue(seen >= 5, "the imports were read")
        XCTAssertEqual(imports, [], "ProsperExtensionsMac imports only the allowlist")
        XCTAssertEqual(hits, [], "no SwiftUI, app, MLX or helper word")
        XCTAssertTrue(packaged > 20, "the guard read the declarations")
        XCTAssertEqual(opens, [], "nothing open: composition through ExtensionHostServicesForwarding, no subclassing")
        XCTAssertEqual(publics, Self.publicAPI, "public: only the host surface (#2761)")
        XCTAssertEqual(witnesses, Self.publicWitnesses, "public witnesses: the requirements the Mac layer answers (#2761)")
    }

    /// #2761 (plan #2734 section 1b): the public declarations, per file in source order: the type, `base` and the
    /// host's init. Every seam (pickers, clipboard, workspace, calls, componentRuns, installDefaults) stays `package`.
    static let publicAPI: [String: [String]] = [
        "MacExtensionHostServices.swift": ["class MacExtensionHostServices", "let base", "init"],
    ]
    /// The public func count of MacExtensionHostServices.swift: one per requirement it answers (the two
    /// caffeinatePreventIdleSleep forms count twice).
    static let publicWitnesses = ["MacExtensionHostServices.swift": 35]

    /// Both manifests declare it over ProsperExtensions and ProsperClipboard; ProsperApp and the rows depend on it; the
    /// root has its product (#2761), it is not in the umbrella, and RootManifestTests lists it with the targets both
    /// manifests declare.
    func testBothManifestsDeclareTheTargetAndTheRootItsProduct() throws {
        let app = try Self.source("Package.swift")
        let target = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperExtensionsMac",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertEqual(String(target.1), #""ProsperExtensions", "ProsperClipboard", "ProsperEngine", "ProsperLauncher", "ProsperDCH""#)   // #2751
        let appTarget = try XCTUnwrap(app.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(appTarget.1.contains(#""ProsperExtensionsMac","#), "ProsperApp depends on it")
        let tests = try XCTUnwrap(app.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperExtensionsMac","#), "the rows import it")
        let umbrella = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(umbrella.1.contains("ProsperExtensionsMac"), "not in the umbrella")

        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        let rootTarget = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperExtensionsMac",\s*dependencies: \[([^\]]*)\],\s*path: "app\/Sources\/ProsperExtensionsMac"/))
        XCTAssertEqual(String(rootTarget.1), #""ProsperExtensions", "ProsperClipboard", "ProsperEngine", "ProsperLauncher", "ProsperDCH""#)   // #2751
        XCTAssertTrue(root.contains(#".library(name: "ProsperExtensionsMac", targets: ["ProsperExtensionsMac"])"#),
                      "the root product, over the same target (OQ-258)")
        let rootUmbrella = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(rootUmbrella.1.contains("ProsperExtensionsMac"), "not in the root umbrella")

        let rows = try Self.source("Tests/ProsperAppTests/RootManifestTests.swift")
        let engine = try XCTUnwrap(rows.firstMatch(of: /engineTargets: Set<String> = \[([^\]]*)\]/))
        XCTAssertTrue(engine.1.contains(#""ProsperExtensionsMac""#), "listed with the targets both manifests declare")
        let appOnly = try XCTUnwrap(rows.firstMatch(of: /appOnlyProsperTargets: Set<String> = \[([^\]]*)\]/))
        XCTAssertFalse(appOnly.1.contains("ProsperExtensionsMac"), "declared in the root too, so not app-only")
    }
}
