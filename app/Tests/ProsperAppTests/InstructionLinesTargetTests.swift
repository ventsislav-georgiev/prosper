import Foundation
import XCTest

/// #3412: what the target of the instruction list links, and that it opens nothing and writes nothing down. Read as text only.
final class InstructionLinesTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testItLinksTheReaderAndTheMemoryCoreAndOnlyTheAppAndTheTestsLinkIt() throws {
        let app = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"InstructionLines",\s*dependencies:\s*\["InstructionCore", "ProcessMemoryCore"\]\s*\)/#))
        XCTAssertEqual(app.components(separatedBy: #""InstructionLines""#).count - 1, 3, "its own name, the app and the tests")
        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("InstructionLines"))
    }

    func testTheSourcesArePure() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/InstructionLines", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 9)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(Set(ImportScan.modules(in: text)).subtracting(["Foundation", "InstructionCore", "ProcessMemoryCore"]), [], file.lastPathComponent)
            for word in ["_for_pid", "mach_vm_", "Process(", "FileHandle", "Logger", "print(", "fatalError", "precondition", "try!", "Timer", "Task", "UserDefaults"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }
}
