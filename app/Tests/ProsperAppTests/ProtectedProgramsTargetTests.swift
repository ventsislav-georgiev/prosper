import Foundation
import XCTest

/// #3072: ProtectedPrograms links Foundation and Security only (a root helper may link it) and only reads.
final class ProtectedProgramsTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testBothManifestsDeclareTheTargetWithoutDependenciesAndTheRootHasNoProduct() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProtectedPrograms",\s*linkerSettings:\s*\[\.linkedFramework\("Security"\)\]\s*\)/#))
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertNotNil(root.firstMatch(of: #/\.target\(\s*name:\s*"ProtectedPrograms",\s*path:\s*"app\/Sources\/ProtectedPrograms",\s*linkerSettings:\s*\[\.linkedFramework\("Security"\)\]\s*\)/#))
        XCTAssertFalse(root.contains(#".library(name: "ProtectedPrograms""#) || root.contains(#"targets: ["ProtectedPrograms""#))
    }

    func testTheSourcesImportFoundationAndSecurityAndOnlyRead() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProtectedPrograms", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 6)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(["Foundation", "Security"]), [], file.lastPathComponent)
            for word in ["SecItem", "SecKeychain", "task_for_pid", "Process(", "write(", "removeItem", "createFile", "UserDefaults"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }

    /// The ids stand once in the app: AppProfile has no list of its own.
    func testAppProfileReadsTheTable() throws {
        let text = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperApp/Autocomplete/AppProfile.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains("ProtectedTable.noCompletionIDs"))
        XCTAssertFalse(text.contains("com.1password"))
    }
}
