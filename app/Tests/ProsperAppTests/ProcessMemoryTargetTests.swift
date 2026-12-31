import Foundation
import XCTest

/// #3048: ProcessMemoryCore is app-only, needs Foundation alone and opens no program. Its Mach calls (#3052) lie in one
/// file and work on a port that is handed in.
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
            XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(["Foundation"]), [], file.lastPathComponent)
            // #3052: nothing opens a program (each such call has "_for_pid" in its name, or walks the processor sets),
            // starts one, changes a protection, or holds one in the way that outlives a crash of ours.
            for word in ["_for_pid", "processor_set", "ptrace", "Process(", "posix_spawn", "mach_vm_protect", "task_suspend("] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
            if file.lastPathComponent != "MachCalls.swift" {
                for word in ["mach_vm_", "task_suspend", "task_resume", "task_info(", "mach_port_deallocate"] {
                    XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
                }
            }
        }
        let reader = try String(contentsOf: dir.appendingPathComponent("MachTarget.swift"), encoding: .utf8)
        XCTAssertTrue(reader.contains("class MachReader"))
        for word in ["func write", "calls.write", "calls.hold"] { XCTAssertFalse(reader.contains(word), "a reader: \(word)") }
    }
}
