import Foundation
import ProsperEngineKernel
import ProsperExtensionKit
import XCTest
@testable import ProsperExtensions

/// #2687 (docs/prosper-as-library.md section 3 step 14, phase 1): the extension host's data half without Lua is the
/// ProsperExtensions target: the manifest, the loader, the grants model, the audit log, the TOML guard and KitTOML.
/// BoundedFileRead is in the kernel; ExtensionRecord.grantHolder stays with the registry in ProsperApp. These rows pin
/// where each part lives, the boundary (Foundation, os, the kernel, the kit and TOMLDecoder; no UI or app word;
/// `package` only, nothing public), both manifests, and that a host loads an extension folder and checks a grant with
/// no app type. This file imports no ProsperApp. Every folder is a tempDir(), every store a scratch suite.
final class ProsperExtensionsTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let extensionsDir = appDir.appendingPathComponent("Sources/ProsperExtensions", isDirectory: true)

    static let extensionsFiles = ["ExtensionAuditLog.swift", "ExtensionGrants.swift", "ExtensionLoader.swift",
                                  "ExtensionManifest.swift", "KitTOML.swift", "TOMLGuard.swift"]
    static let movedTypes = ["ExtensionAuditLog", "GrantHolder", "GrantSession", "GrantScope", "GrantEntry",
                             "ExtensionGrantStore", "LoadedExtension", "ExtensionLoadError", "ExtensionLoader",
                             "SemanticVersion", "ExtensionManifest", "ManifestGrants", "ExtensionMeta", "HostRequirement",
                             "KitTOML", "TOMLGuard", "BoundedFileRead"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.extensionsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: appDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    private static func swiftFiles(_ dir: String) -> [URL] {
        let root = appDir.appendingPathComponent(dir, isDirectory: true)
        return (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
    }

    // MARK: Where each part lives

    /// The six files are in ProsperExtensions, and neither ProsperApp nor ProsperExtensions declares a moved type a
    /// second time (a copy left in the app would compile beside the moved one). BoundedFileRead is declared once, in
    /// the kernel; the registry keeps ExtensionRecord.grantHolder.
    func testThePartsLiveInProsperExtensionsAndTheAppDeclaresNone() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.extensionsFiles)
        let app = Self.swiftFiles("Sources/ProsperApp")
        XCTAssertTrue(app.count > 100, "the guard walked ProsperApp")
        let moved = try Regex("\\b(?:struct|enum|class|actor|protocol|typealias)\\s+(\(Self.movedTypes.joined(separator: "|")))\\b")
        var appDecls: [String] = [], homes: [String: [String]] = [:]
        for f in app {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) { appDecls.append("\(f.lastPathComponent): \(text[m.range])") }
        }
        XCTAssertEqual(appDecls, [], "declared once, outside ProsperApp")
        for f in try files() + Self.swiftFiles("Sources/ProsperEngineKernel") {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) {
                homes[f.lastPathComponent, default: []].append(String(text[m.range].split(separator: " ").last ?? ""))
            }
        }
        XCTAssertEqual(homes["BoundedFileRead.swift"], ["BoundedFileRead"], "the bounded read is the kernel's")
        XCTAssertEqual(homes.values.flatMap { $0 }.sorted(), Self.movedTypes.sorted(), "each moved type declared once")
        let registry = Self.code(try Self.source("Sources/ProsperApp/Extensions/ExtensionRegistry.swift"))
        XCTAssertTrue(registry.contains("var grantHolder: GrantHolder"), "grantHolder stays next to ExtensionRecord")
    }

    // MARK: The boundary

    /// ProsperExtensions imports Foundation, os, the kernel, the kit and TOMLDecoder only, names no AppKit, SwiftUI,
    /// Lua or app type, and declares nothing public or open: everything is `package` until the product lands (#2734).
    func testTheTargetImportsNoUIAndDeclaresNothingPublic() throws {
        let allowed: Set<String> = ["Foundation", "os", "os.log", "ProsperEngineKernel", "ProsperExtensionKit", "TOMLDecoder"]
        let ui = /\b(AppKit|SwiftUI|NSApp|NSApplication|NSWorkspace|NSScreen|NSWindow|NSPanel|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View|ProsperApp|Preferences|LuaRuntime|CLua|ExtensionRegistry|ExtensionRecord)\b/
        let files = try files()
        XCTAssertEqual(files.count, Self.extensionsFiles.count, "the guard read ProsperExtensions")
        var imports: [String] = [], hits: [String] = [], publics: [String] = [], seen = 0, packaged = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: /(?m)^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func|var|protocol)\s+)?([\w.]+)/) {
                seen += 1
                if !allowed.contains(String(m.1)) { imports.append("\(f.lastPathComponent): \(m.1)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|mutating\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+)*(?:let|var|func|init|struct|enum|class|protocol)\b/).count
            for m in text.matches(of: /\b(?:public|open)\s+(?:(?:static|final|indirect|mutating|nonisolated|convenience)\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b/) {
                publics.append("\(f.lastPathComponent): \(m.1)")
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperExtensions builds without AppKit, SwiftUI, Lua or ProsperApp")
        XCTAssertEqual(hits, [], "no UI, Lua or app type in ProsperExtensions")
        XCTAssertTrue(packaged > 200, "the guard read the declarations")
        XCTAssertEqual(publics, [], "nothing public before the product (#2734)")
    }

    /// Both manifests declare the target over the kernel, the kit and TOMLDecoder; ProsperApp and the rows depend on
    /// it; it has no product yet, is not in the umbrella and is not app-only (OQ-257).
    func testBothManifestsDeclareTheTargetWithNoProduct() throws {
        let app = try Self.source("Package.swift")
        let target = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperExtensions",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(target.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                       [#""ProsperEngineKernel""#, ##".product(name: "ProsperExtensionKit""##, #"package: "ExtensionKit")"#,
                        ##".product(name: "TOMLDecoder""##, #"package: "TOMLDecoder")"#])
        let appTarget = try XCTUnwrap(app.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(appTarget.1.contains(#""ProsperExtensions","#), "ProsperApp depends on ProsperExtensions")
        let tests = try XCTUnwrap(app.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperExtensions","#), "the rows import ProsperExtensions")
        let umbrella = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(umbrella.1.contains("ProsperExtensions"), "not in the umbrella")
        let rootRows = try Self.source("Tests/ProsperAppTests/RootManifestTests.swift")
        let appOnly = try XCTUnwrap(rootRows.firstMatch(of: /appOnlyProsperTargets: Set<String> = \[([^\]]*)\]/))
        XCTAssertFalse(appOnly.1.contains("ProsperExtensions"), "declared in the root too, so not app-only")

        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertFalse(root.contains(#"targets: ["ProsperExtensions"]"#), "no product before #2734")
        let rootTarget = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperExtensions",\s*dependencies: \[([^\]]*)\],\s*path: "app\/Sources\/ProsperExtensions"\s*\)/))
        XCTAssertEqual(rootTarget.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                       [#""ProsperEngineKernel""#, #""ProsperExtensionKit""#, ##".product(name: "TOMLDecoder""##,
                        #"package: "TOMLDecoder")"#])
        let rootUmbrella = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(rootUmbrella.1.contains("ProsperExtensions"), "not in the root umbrella")
    }

    // MARK: A host with no app type

    /// A host loads an extension folder of its own (a tempDir() with one extension.toml and its entry file) through
    /// ExtensionLoader.load, then grants its requested feed on an ExtensionGrantStore over a scratch suite and checks
    /// it. Untrusted holds nothing; an action stays off until answered. No ProsperApp symbol.
    func testAHostLoadsAFolderAndChecksAGrantWithNoAppType() throws {
        let dir = tempDir("extload")
        try """
        [extension]
        id = "com.example.host"
        name = "host"
        title = "Host Fixture"
        description = "Test fixture"
        version = "1.2.0"
        author = "example"
        grants = ["feed.sessions", "act.answer"]

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent(ExtensionLoader.manifestFileName), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)

        let loaded = try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "2.1.0")
        XCTAssertEqual(loaded.manifest.extension.id, "com.example.host")
        XCTAssertEqual(loaded.manifest.requestedGrants, [.feedSessions, .actAnswer])
        XCTAssertEqual(loaded.entryURL.lastPathComponent, "init.lua")
        XCTAssertThrowsError(try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "1.9.0"),
                             "a host below min_version refuses the folder")

        let suite = scratchDefaults("exthost")
        let store = ExtensionGrantStore(defaults: suite, center: NotificationCenter())
        let holder = GrantHolder(id: loaded.manifest.extension.id, trusted: true, isSystem: false,
                                 requested: loaded.manifest.requestedGrants)
        XCTAssertFalse(store.isGranted(holder, .feedSessions), "nothing before the grant")
        XCTAssertEqual(store.grantFeeds(holder), [.feedSessions], "the requested feed, not the action")
        XCTAssertTrue(store.isGranted(holder, .feedSessions))
        XCTAssertTrue(store.isGranted(holder, .feedSessions, session: GrantSession(name: "api")))
        XCTAssertFalse(store.isGranted(holder, .actAnswer), "an action stays off until its first-use answer")
        XCTAssertTrue(store.needsFirstUse(holder, .actAnswer))
        let untrusted = GrantHolder(id: holder.id, trusted: false, isSystem: false, requested: holder.requested)
        XCTAssertFalse(store.isGranted(untrusted, .feedSessions), "an untrusted record holds nothing")
        XCTAssertEqual(ExtensionGrantStore(defaults: suite, center: NotificationCenter()).storedGrants(holder.id),
                       [Grant.feedSessions.rawValue], "a second store over the same suite reads the grant back")
    }
}
