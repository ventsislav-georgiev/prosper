import Foundation
import XCTest

/// #3408: ProcessMemoryRestore is app-only, needs Foundation alone, makes no call of the system, and only its wire (#3416) and its calls (#3421) link it.
final class ProcessMemoryRestoreTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testTheAppDeclaresTheTargetWithoutDependenciesAndTheRootDoesNotOfferIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessMemoryRestore"\s*\)/#), "a name and nothing else")
        XCTAssertEqual(app.matches(of: #/"ProcessMemoryRestore"/#).count, 5, "its own declaration, its wire, its calls, the stand-in tool and the tests")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessMemoryRestore"))
    }

    func testTheSourcesImportFoundationOnlyAndCallNoSystem() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessMemoryRestore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 6)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], file.lastPathComponent)
            for word in ["mach_", "task_", "thread_", "ptrace", "posix_spawn", "Process(", "kill(", "exit(", "Timer", "Task {", "DispatchQueue", "Date(", "FileHandle",
                         "FileManager", "UserDefaults", "Logger", "os_log", "NSLog", "print(", "fatalError", "precondition", "try!"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }
}
