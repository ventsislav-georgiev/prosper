import AppKit
import CryptoKit
import XCTest

/// #3405: who links the C reader, that its files are upstream's, and that its licences are shown. Read as text only.
final class InstructionTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let repo = appDir.deletingLastPathComponent()
    private static let cDir = appDir.appendingPathComponent("Sources/CCapstone", isDirectory: true)

    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func files(_ dir: URL) throws -> [URL] {
        let all = try XCTUnwrap(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles))
        return try all.compactMap { $0 as? URL }.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
    }

    func testOnlyTheCoverLinksTheCReaderAndOnlyItsFourUsersTheCover() throws {
        let app = try text(Self.appDir.appendingPathComponent("Package.swift"))
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"InstructionCore",\s*dependencies:\s*\["CCapstone"\]\s*\)/#))
        XCTAssertEqual(app.components(separatedBy: #""CCapstone""#).count - 1, 2, "its own name and the cover's one dependency")
        XCTAssertEqual(app.components(separatedBy: #""InstructionCore""#).count - 1, 6, "its own name, the encoder, the list of lines (#3412), the reader of uses (#3414), the app (#3481) and the tests")
        XCTAssertNotNil(app.firstMatch(of: #/\.target\(\s*name:\s*"InstructionEncoderCore",\s*dependencies:\s*\["InstructionCore"\]\s*\)/#))
        XCTAssertEqual(app.components(separatedBy: #""InstructionEncoderCore""#).count - 1, 2, "its own name and the tests")
        for word in ["CAPSTONE_HAS_ARM64", "CAPSTONE_HAS_X86", "NDEBUG"] { XCTAssertTrue(app.contains(".define(\"\(word)\")"), word) }
        let root = try text(Self.repo.appendingPathComponent("Package.swift"))
        XCTAssertTrue(root.contains("ProsperEngineKernel"), "the root manifest was read")
        XCTAssertFalse(root.contains("CCapstone") || root.contains("InstructionCore") || root.contains("InstructionEncoderCore"))
    }

    /// `internal import`: with it the compiler lets no C type out of the cover.
    func testTheCoverIsPureOutsideAndNobodyElseImportsTheCReader() throws {
        let own = try files(Self.appDir.appendingPathComponent("Sources/InstructionCore"))
        XCTAssertEqual(own.map(\.lastPathComponent).sorted(), ["Instruction.swift", "InstructionParts.swift", "InstructionReader.swift"])
        for file in own {
            let code = try text(file)
            XCTAssertEqual(ImportScan.modules(in: code), ["Foundation"], file.lastPathComponent)
            for line in code.split(separator: "\n") where line.contains("import CCapstone") { XCTAssertEqual(line, "internal import CCapstone") }
            for word in ["_for_pid", "mach_vm_", "Process(", "FileHandle", "Logger", "print(", "fatalError", "precondition", "try!"] {
                XCTAssertFalse(code.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
        let swift = try files(Self.appDir.appendingPathComponent("Sources")).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(swift.count, 100)
        let users = try swift.filter { try text($0).contains("import CCapstone") }.map(\.lastPathComponent).sorted()
        XCTAssertEqual(users, ["InstructionParts.swift", "InstructionReader.swift"])
    }

    /// #3413
    func testTheEncoderIsPure() throws {
        let own = try files(Self.appDir.appendingPathComponent("Sources/InstructionEncoderCore"))
        XCTAssertEqual(own.map(\.lastPathComponent).sorted(), ["ArmForms.swift", "ArmOrder.swift", "InstructionEncoder.swift", "InstructionFault.swift",
                                                               "InstructionLine.swift", "InstructionOverwrite.swift"])
        for file in own {
            let code = try text(file)
            XCTAssertTrue([["Foundation"], ["Foundation", "InstructionCore"]].contains(ImportScan.modules(in: code)), file.lastPathComponent)
            for word in ["_for_pid", "mach_vm_", "Process(", "FileHandle", "Logger", "print(", "fatalError", "precondition", "try!"] {
                XCTAssertFalse(code.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }

    func testEachFileIsTheOneInTheList() throws {
        let note = try text(Self.cDir.appendingPathComponent("VENDORED.txt"))
        XCTAssertTrue(note.contains("Capstone 5.0.7, commit 52c66920fc7bfa15fd9626dfd9f646c698aaa99b"))
        var listed: [String: String] = [:]
        for match in note.matches(of: #/(?m)^([0-9a-f]{64})  (\S+)$/#) { listed[String(match.2)] = String(match.1) }
        XCTAssertEqual(listed.count, 105)
        var found: [String: String] = [:]
        let prefix = Self.cDir.standardizedFileURL.path + "/"
        for file in try files(Self.cDir) {
            let path = String(file.standardizedFileURL.path.dropFirst(prefix.count))
            found[path] = SHA256.hash(data: try Data(contentsOf: file)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
        }
        for own in ["VENDORED.txt", "include/module.modulemap"] { XCTAssertNotNil(found.removeValue(forKey: own), own) }
        XCTAssertEqual(found.keys.sorted(), listed.keys.sorted())
        for (path, sum) in listed { XCTAssertEqual(found[path], sum, path) }
    }

    /// The About panel shows Credits.rtf (scripts/bundle.sh copies it).
    func testBothLicencesAreShown() throws {
        func words(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).filter { !$0.allSatisfy { $0 == "=" } }.joined(separator: " ")
        }
        let credits = try Data(contentsOf: Self.repo.appendingPathComponent("scripts/Credits.rtf"))
        let shown = words(try NSAttributedString(data: credits, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil).string)
        XCTAssertTrue(shown.contains("Capstone (reading of processor instructions)"))
        let own = words(try text(Self.cDir.appendingPathComponent("LICENSE.TXT")))
        XCTAssertGreaterThan(own.count, 1000)
        XCTAssertTrue(shown.contains(own))
        // The rest of that file is a list of parts which are not here.
        let tables = try XCTUnwrap(text(Self.cDir.appendingPathComponent("LICENSE_LLVM.TXT")).components(separatedBy: "Copyrights and Licenses for Third Party").first)
        XCTAssertGreaterThan(words(tables).count, 1000)
        XCTAssertTrue(shown.contains(words(tables)))
        XCTAssertTrue(try text(Self.repo.appendingPathComponent("scripts/bundle.sh")).contains("cp \"$ROOT/scripts/Credits.rtf\""))
    }
}
