import Foundation
import XCTest

/// #3433: ProsperMemoryCleaner is built for tests and development only. When it goes into the bundle (C6 of #3211), signed and
/// without an entitlement, the second row here changes with it.
final class ProcessMemoryCleanerTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testTheProgramIsItsMainAndIgnoresSignalsBeforeAnythingElse() throws {
        let dir = Self.appDir.appendingPathComponent("Sources/ProsperMemoryCleaner", isDirectory: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }, ["main.swift"])
        let text = try String(contentsOf: dir.appendingPathComponent("main.swift"), encoding: .utf8)
        XCTAssertEqual(Set(ImportScan.modules(in: text)), ["Darwin", "ProcessMemoryRestoreMach", "ProcessMemoryRestoreWire", "ProsperAppStageCore"])
        let code = text.split(separator: "\n").filter { !$0.hasPrefix("//") && !$0.hasPrefix("import ") }
        XCTAssertEqual(code.first, "signal(SIGPIPE, SIG_IGN)")
        for word in ["_for_pid", "getenv", "ProcessInfo", "print(", "Logger", "FileManager", "UserDefaults"] { XCTAssertFalse(text.contains(word), word) }
        // The word for tests exists in a debug build alone.
        let debug = try XCTUnwrap(text.firstRange(of: "#if DEBUG")), over = try XCTUnwrap(text.firstRange(of: "#endif"))
        let skip = text.ranges(of: "skipsSignature")
        XCTAssertEqual(skip.count, 1)
        for place in skip { XCTAssertTrue(debug.upperBound < place.lowerBound && place.upperBound < over.lowerBound) }
    }

    func testNeitherTheAppNorTheToolNorTheBundleKnowsIt() throws {
        let root = Self.appDir.deletingLastPathComponent()
        var files: [URL] = []
        for folder in ["app/Sources/ProsperApp", "app/Sources/ProsperMemoryTool", "app/Sources/ProcessMemoryToolCore", "app/Sources/ProcessMemoryToolAppSide", "app/Sources/ProcessMemoryToolQuestion"] {
            let all = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            files += (all?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
        }
        XCTAssertGreaterThan(files.count, 100)
        files += ["scripts/bundle.sh", "scripts/build.sh", "scripts/nested-entitlements.sh", "app/project.yml"].map { root.appendingPathComponent($0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertTrue(files.contains { $0.lastPathComponent == "bundle.sh" })
        for file in files {
            var text = try String(contentsOf: file, encoding: .utf8)
            // The tool never touches a program of ours, and knows the cleaner by name for that alone.
            if file.lastPathComponent == "LabBrakes.swift" { text = text.replacing("\"ProsperHelper\", \"ProsperExtensionBroker\", \"CCPoolKeeper\", \"ProsperAppStage\", \"ProsperProcessHelper\", \"ProsperMemoryCleaner\", ", with: "", maxReplacements: 1) }
            for word in ["ProsperMemoryCleaner", "MemoryPracticeTool", "ProcessMemoryRestoreMach"] { XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)") }
        }
        let manifest = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertEqual(manifest.matches(of: #/"ProsperMemoryCleaner"/#).count, 1, "nothing depends on it, and it is no product")
        XCTAssertEqual(manifest.matches(of: #/"MemoryPracticeTool"/#).count, 1)
    }
}
