import Foundation
import XCTest

/// #3416: ProcessMemoryRestoreWire is app-only, links the journal and the frames alone, and calls nothing but its own pipes.
final class ProcessMemoryRestoreWireTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testTheAppDeclaresTheTargetAndOnlyTheTestsLinkIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessMemoryRestoreWire",\s*dependencies: \["ProcessMemoryRestore", "ProsperAppStageCore"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessMemoryRestoreWire"/#).count, 5, "its own declaration, the calls behind it, the clean-up process, its stand-in tool and the tests")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessMemoryRestoreWire"))
    }

    func testTheSourcesHaveNoWindowNoScanNoPortCallAndNoLog() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessMemoryRestoreWire", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), ["MarkWire.swift", "MarkPipe.swift", "MarkHandOver.swift", "MarkEnds.swift", "MarkSizes.swift", "MarkStart.swift"])
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8), name = file.lastPathComponent
            let allowed: Set<String> = ["Foundation", "ProcessMemoryRestore", "ProsperAppStageCore"]
            XCTAssertEqual(Set(ImportScan.modules(in: text)), name == "MarkPipe.swift" ? allowed.union(["Darwin"]) : name == "MarkStart.swift" ? ["ProsperAppStageCore"] : allowed, name)
            for word in ["mach_", "task_", "thread_", "bootstrap_", "ptrace", "posix_spawn", "Process(", "kill(", "exit(", "proc_", "sysctl", "Timer", "Task {", "DispatchQueue",
                         "FileHandle", "FileManager", "UserDefaults", "Logger", "os_log", "NSLog", "print(", "String(", "fatalError", "precondition", "try!", "skipsSignature", "public "] {
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
    }
}
