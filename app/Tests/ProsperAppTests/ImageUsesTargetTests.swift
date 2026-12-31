import Foundation
import XCTest

/// #3414: the reader of uses links the reader of libraries and, for Intel alone, the instruction reader. It opens nothing.
final class ImageUsesTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func text(_ path: String) throws -> String { try String(contentsOf: Self.appDir.appendingPathComponent(path), encoding: .utf8) }

    func testWhoLinksIt() throws {
        let app = try text("Package.swift")
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"ImageUsesCore",\s*dependencies:\s*\["ProcessMemoryCore", "InstructionCore"\]\s*\)/#))
        XCTAssertEqual(app.components(separatedBy: #""ImageUsesCore""#).count - 1, 3, "its own name, the app and the tests")
        let root = try text("../Package.swift")
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("ImageUsesCore"))
    }

    func testItIsPure() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ImageUsesCore")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertEqual(files.count, 10)
        var users: [String] = []
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8), modules = Set(ImportScan.modules(in: code))
            XCTAssertTrue(modules.isSubset(of: ["Foundation", "ProcessMemoryCore", "InstructionCore"]), "\(file.lastPathComponent): \(modules)")
            if modules.contains("InstructionCore") { users.append(file.lastPathComponent) }
            for word in ["print(", "NSLog", "Logger", "os_log", "dump(", "fatalError(", "precondition", "try!", "mach_vm", "task_", "_for_pid", "Process(", "FileHandle",
                         "FileManager", "Timer", "contentsOf:", "open("] {
                XCTAssertFalse(code.replacingOccurrences(of: "append(contentsOf:", with: "").contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
        XCTAssertEqual(users.sorted(), ["ImageUsesIntel.swift", "ImageUsesWork.swift"])
    }
}
