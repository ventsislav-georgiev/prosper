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
        XCTAssertTrue(text.contains("package final class MacExtensionHostServices: ExtensionHostServicesForwarding, @unchecked Sendable"))
    }

    /// Imports only from the allowlist; no SwiftUI, ProsperApp, MLX or ProsperHelperProtocol word; nothing public or open.
    func testTheTargetImportsOnlyTheAllowlistAndDeclaresNothingPublic() throws {
        let banned = /\b(SwiftUI|ProsperApp|MLX\w*|ProsperHelperProtocol|LiveExtensionHostServices|URLServices|Preferences)\b/
        let files = try files()
        XCTAssertEqual(files.count, Self.macFiles.count, "the guard read ProsperExtensionsMac")
        var imports: [String] = [], hits: [String] = [], publics: [String] = [], seen = 0, packaged = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !Self.allowedImports.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: banned) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+)*(?:let|var|func|init|struct|enum|class|protocol)\b/).count
            for m in text.matches(of: /\b(?:public|open)\s+(?:(?:static|final|indirect|mutating|nonisolated|convenience)\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/) {
                publics.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(seen >= 5, "the imports were read")
        XCTAssertEqual(imports, [], "ProsperExtensionsMac imports only the allowlist")
        XCTAssertEqual(hits, [], "no SwiftUI, app, MLX or helper word")
        XCTAssertTrue(packaged > 20, "the guard read the declarations")
        XCTAssertEqual(publics, [], "package access only")
    }

    /// Both manifests declare it over ProsperExtensions and ProsperClipboard; ProsperApp and the rows depend on it; no
    /// product, not in the umbrella, and RootManifestTests lists it with the targets both manifests declare.
    func testBothManifestsDeclareTheTargetWithNoProduct() throws {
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
        XCTAssertFalse(root.contains(#"targets: ["ProsperExtensionsMac"]"#), "no product")

        let rows = try Self.source("Tests/ProsperAppTests/RootManifestTests.swift")
        let engine = try XCTUnwrap(rows.firstMatch(of: /engineTargets: Set<String> = \[([^\]]*)\]/))
        XCTAssertTrue(engine.1.contains(#""ProsperExtensionsMac""#), "listed with the targets both manifests declare")
        let appOnly = try XCTUnwrap(rows.firstMatch(of: /appOnlyProsperTargets: Set<String> = \[([^\]]*)\]/))
        XCTAssertFalse(appOnly.1.contains("ProsperExtensionsMac"), "declared in the root too, so not app-only")
    }
}
