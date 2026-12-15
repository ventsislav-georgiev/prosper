import Foundation
import XCTest
@testable import ProsperApp

/// #2624: the extensions' audit log: append and read, the line format, the 10,000-line cap with one rotation, and that
/// message text is never written. Each row uses its own tempDir().
final class ExtensionAuditLogTests: XCTestCase {
    private func log(maxLines: Int = ExtensionAuditLog.defaultMaxLines) -> ExtensionAuditLog {
        ExtensionAuditLog(directory: tempDir().appendingPathComponent("Prosper", isDirectory: true), maxLines: maxLines,
                          now: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testTheDefaultsAreTheDesignsNumbersAndPlace() {
        XCTAssertEqual(ExtensionAuditLog.defaultMaxLines, 10_000)
        XCTAssertEqual(ExtensionAuditLog.defaultDirectory.lastPathComponent, "Prosper")
        XCTAssertEqual(ExtensionAuditLog.defaultDirectory.deletingLastPathComponent().lastPathComponent, "Application Support")
        XCTAssertEqual(ExtensionAuditLog(directory: tempDir()).maxLines, 10_000)
    }

    func testAppendWritesOneJSONLineWithEveryField() throws {
        let l = log()
        XCTAssertTrue(l.append(ext: "com.example.a", grant: "act.answer", op: "questions.answer", session: "api",
                               outcome: "ok", detail: .reason("first use allowed")))
        XCTAssertTrue(l.append(ext: "com.example.a", grant: "feed.sessions", op: "subscribe", outcome: "ok"))
        let got = lines(l.fileURL)
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(got.first, #"{"detail":"first use allowed","ext":"com.example.a","grant":"act.answer","op":"questions.answer","outcome":"ok","session":"api","ts":"2027-01-15T08:00:00.000Z"}"#)
        XCTAssertEqual(got.last, #"{"ext":"com.example.a","grant":"feed.sessions","op":"subscribe","outcome":"ok","ts":"2027-01-15T08:00:00.000Z"}"#,
                       "absent session and detail are left out")
        let attrs = try FileManager.default.attributesOfItem(atPath: l.fileURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testReadFiltersByExtensionAndKeepsTheLastLimitOldestFirst() {
        let l = log()
        for i in 0..<5 { l.append(ext: i % 2 == 0 ? "com.example.a" : "com.example.b", grant: "feed.prs", op: "op\(i)", outcome: "ok") }
        XCTAssertEqual(l.read(limit: 100).map(\.op), ["op0", "op1", "op2", "op3", "op4"])
        XCTAssertEqual(l.read(limit: 2).map(\.op), ["op3", "op4"])
        XCTAssertEqual(l.read(ext: "com.example.a", limit: 100).map(\.op), ["op0", "op2", "op4"])
        XCTAssertEqual(l.read(ext: "com.example.a", limit: 1).map(\.op), ["op4"])
        XCTAssertEqual(l.read(ext: "com.example.none", limit: 10).count, 0)
        XCTAssertEqual(l.read(limit: 0).count, 0)
        XCTAssertEqual(l.read(limit: -3).count, 0)
    }

    func testMessageTextIsLoggedAsItsLengthOnly() throws {
        let l = log()
        let secret = "deploy the hotfix to example-prod now"
        l.append(ext: "com.example.a", grant: "act.answer", op: "questions.answer", session: "api", outcome: "ok",
                 detail: .text(secret))
        let raw = try String(contentsOf: l.fileURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("hotfix"), raw)
        XCTAssertEqual(l.read(limit: 1).last?.detail, "length \(secret.count)")
    }

    func testOutsideFieldsAreCleanedAndCut() {
        let l = log()
        l.append(ext: "com.example.\u{7}a", grant: "act.answer", op: "x", session: String(repeating: "s", count: 500),
                 outcome: "ok", detail: .reason(String(repeating: "r", count: 500)))
        let e = l.read(limit: 1).last
        XCTAssertEqual(e?.ext, "com.example.a")
        XCTAssertEqual(e?.session?.count, ExtensionAuditLog.fieldMax)
        XCTAssertEqual(e?.detail?.count, ExtensionAuditLog.fieldMax)
        XCTAssertEqual(l.read(ext: "com.example.\u{7}a", limit: 5).count, 1, "the filter is cleaned as the lines are")
    }

    func testTheLiveFileKeepsMaxLinesThenRotatesOnce() {
        let l = log(maxLines: 3)
        for i in 0..<3 { l.append(ext: "e", grant: "g", op: "a\(i)", outcome: "ok") }
        XCTAssertEqual(lines(l.fileURL).count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: l.rotatedURL.path), "full, not passed: no rotation yet")
        l.append(ext: "e", grant: "g", op: "b0", outcome: "ok")
        XCTAssertEqual(lines(l.fileURL).count, 1, "the append past the cap starts a new file")
        XCTAssertEqual(lines(l.rotatedURL).count, 3, "the full one is kept once")
        XCTAssertEqual(l.read(limit: 100).map(\.op), ["a0", "a1", "a2", "b0"], "read spans both, oldest first")
        for i in 1..<4 { l.append(ext: "e", grant: "g", op: "b\(i)", outcome: "ok") }
        XCTAssertEqual(l.read(limit: 100).map(\.op), ["b0", "b1", "b2", "b3"], "the second rotation drops the oldest generation")
        XCTAssertEqual(lines(l.rotatedURL).count, 3)
        XCTAssertEqual(lines(l.fileURL).count, 1)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: l.directory.path)) ?? []
        XCTAssertEqual(names.sorted(), [ExtensionAuditLog.fileName, ExtensionAuditLog.rotatedName], "one older file only")
    }

    /// A new log over an existing file counts its lines first, so the cap holds across app launches.
    func testTheCapCountsLinesAlreadyOnDisk() {
        let dir = tempDir()
        let first = ExtensionAuditLog(directory: dir, maxLines: 2)
        first.append(ext: "e", grant: "g", op: "a0", outcome: "ok")
        first.append(ext: "e", grant: "g", op: "a1", outcome: "ok")
        let second = ExtensionAuditLog(directory: dir, maxLines: 2)
        second.append(ext: "e", grant: "g", op: "b0", outcome: "ok")
        XCTAssertEqual(lines(second.fileURL).count, 1)
        XCTAssertEqual(lines(second.rotatedURL).count, 2)
    }

    func testTenThousandLinesFitAndTheNextRotates() throws {
        let l = log()
        // Seed 9,999 lines directly (10,000 single appends would open the file 10,000 times), then append across the cap.
        let line = #"{"ext":"e","grant":"g","op":"seed","outcome":"ok","ts":"t"}"# + "\n"
        try FileManager.default.createDirectory(at: l.directory, withIntermediateDirectories: true)
        try String(repeating: line, count: 9_999).write(to: l.fileURL, atomically: true, encoding: .utf8)
        l.append(ext: "e", grant: "g", op: "last", outcome: "ok")
        XCTAssertEqual(lines(l.fileURL).count, 10_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: l.rotatedURL.path))
        l.append(ext: "e", grant: "g", op: "next", outcome: "ok")
        XCTAssertEqual(lines(l.fileURL).count, 1)
        XCTAssertEqual(lines(l.rotatedURL).count, 10_000)
        XCTAssertEqual(l.read(limit: 2).map(\.op), ["last", "next"])
    }

    func testAnUndecodableLineIsSkipped() throws {
        let l = log()
        l.append(ext: "e", grant: "g", op: "good", outcome: "ok")
        let h = try FileHandle(forWritingTo: l.fileURL)
        try h.seekToEnd()
        try h.write(contentsOf: Data("not json\n".utf8))
        try h.close()
        l.append(ext: "e", grant: "g", op: "after", outcome: "ok")
        XCTAssertEqual(l.read(limit: 10).map(\.op), ["good", "after"])
    }

    func testAnUnwritableDirectoryFailsTheAppendWithoutThrowing() throws {
        let file = tempDir().appendingPathComponent("blocker")
        try Data().write(to: file)
        let l = ExtensionAuditLog(directory: file.appendingPathComponent("Prosper"))
        XCTAssertFalse(l.append(ext: "e", grant: "g", op: "x", outcome: "ok"), "a file where the folder should be")
        XCTAssertEqual(l.read(limit: 5).count, 0)
    }
}
