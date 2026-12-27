import Foundation
import XCTest

/// #3048: ProcessMemoryCore is pure (Foundation, no target of ours, no Mach call) and app-only.
final class ProcessMemoryTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testTheAppDeclaresTheTargetWithoutDependenciesAndTheRootDoesNotOfferIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessMemoryCore"\s*\)/#), "a name and nothing else")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"),
                              encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessMemoryCore"))
    }

    func testTheSourcesImportFoundationOnlyAndCallNoOtherProcess() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessMemoryCore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 4)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], file.lastPathComponent)
            for word in ["task_for_pid", "task_read_for_pid", "mach_vm_", "ptrace", "Process("] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }
}
