import Foundation
import XCTest

/// #3421: ProcessMemoryRestoreMach is app-only, only the clean-up process, its stand-in tool and the tests link it, and it opens no program: it works on the port it is handed.
final class ProcessMemoryRestoreMachTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testTheAppDeclaresTheTargetAndWhoLinksIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ProcessMemoryRestoreMach",\s*dependencies: \["ProcessMemoryCore", "ProcessMemoryRestore", "ProcessMemoryRestoreWire", "ProsperAppStageCore"\]\s*\)/#))
        XCTAssertEqual(app.matches(of: #/"ProcessMemoryRestoreMach"/#).count, 4, "its own declaration, the clean-up process, the stand-in and the tests")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ProcessMemoryRestoreMach"))
    }

    func testTheSourcesOpenNoProgramAndLeaveNoHoldBehind() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProcessMemoryRestoreMach", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), ["MachMarkTarget.swift", "MachMarkPorts.swift", "MachMarkTraps.swift", "MachMarkCopies.swift", "MachMarkStart.swift", "MachMarkProgram.swift"])
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8), name = file.lastPathComponent
            let uses: Set<String> = switch name {
            case "MachMarkPorts.swift": ["Foundation", "ProcessMemoryCore", "ProcessMemoryRestore", "ProcessMemoryRestoreWire"]
            case "MachMarkTarget.swift": ["Foundation", "ProcessMemoryCore", "ProcessMemoryRestore"]
            case "MachMarkTraps.swift": ["Foundation", "ProcessMemoryRestore"]
            case "MachMarkStart.swift": ["Foundation", "ProcessMemoryRestoreWire"]
            case "MachMarkProgram.swift": ["Foundation", "ProcessMemoryRestore", "ProcessMemoryRestoreWire", "ProsperAppStageCore"]
            default: ["Foundation"]
            }
            XCTAssertEqual(Set(ImportScan.modules(in: text)), uses, name)
            // Every call that opens a program has "_for_pid" in its name, or walks the processor sets. task_suspend and
            // thread_suspend are not lifted, or not surely, when this process dies.
            for word in ["_for_pid", "processor_set", "ptrace", "posix_spawn", "Process(", "bootstrap_", "task_suspend", "thread_suspend", "task_terminate", "kill(", "exit(",
                         "MACH_MSG_TYPE_COPY_RECEIVE", "MACH_MSG_TYPE_MOVE_RECEIVE", "Timer", "Task {", "DispatchQueue", "sleep(", "FileHandle", "FileManager", "UserDefaults",
                         "Logger", "os_log", "NSLog", "print(", "fatalError", "precondition", "try!", "public "] {
                // The one start is the clean-up process itself.
                if word == "posix_spawn", name == "MachMarkStart.swift" { continue }
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
    }
}
