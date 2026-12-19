@testable import ProsperExtensions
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

/// #2660 (QA q1675 n1, n2): refused lines coalesce per (ext, grant, op, reason) and window, so an extension calling in
/// a loop without its grant cannot rotate the other lines out. A movable clock; each row its own tempDir().
final class ExtensionAuditLogCoalesceTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _t: TimeInterval = 1_800_000_000
        var t: TimeInterval { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
    }

    private func log(_ clock: Clock) -> ExtensionAuditLog {
        ExtensionAuditLog(directory: tempDir("audit-coalesce"), now: { Date(timeIntervalSince1970: clock.t) })
    }

    private func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @discardableResult
    private func refuse(_ l: ExtensionAuditLog, ext: String = "com.example.a", grant: String = "feed.sessions",
                        op: String = "sessions.list", reason: String = "not_granted") -> Bool {
        l.append(ext: ext, grant: grant, op: op, outcome: "refused", detail: .reason(reason))
    }

    /// 20 refusals in one window write one line, without a count; the first one of the next window carries the 19
    /// dropped. The window is half-open: a refusal at 59 s is still dropped, one at exactly 60 s opens the next.
    func testTwentyRefusalsInAWindowWriteOneLineAndTheNextCarriesTheCount() throws {
        let clock = Clock(), l = log(clock)
        for _ in 0..<20 { XCTAssertTrue(refuse(l), "a dropped line is not a failed append") }
        XCTAssertEqual(lines(l.fileURL).count, 1)
        XCTAssertFalse(lines(l.fileURL).first?.contains("dropped") ?? true, "the window's first line has no count")
        XCTAssertTrue(l.read(limit: 5).last?.dropped == nil)

        clock.t += 60
        refuse(l)
        XCTAssertEqual(lines(l.fileURL).count, 2)
        XCTAssertTrue(lines(l.fileURL).last?.contains(#""dropped":19"#) == true, lines(l.fileURL).last ?? "")
        let next = try XCTUnwrap(l.read(limit: 5).last)
        XCTAssertEqual(next.dropped, 19)
        XCTAssertEqual([next.outcome, next.detail], ["refused", "not_granted"], "the reason stays the bare reason")

        clock.t += 59
        refuse(l)
        XCTAssertEqual(lines(l.fileURL).count, 2, "59 s into the window: dropped")
        clock.t += 1
        refuse(l)
        XCTAssertEqual(l.read(limit: 5).count, 3)
        XCTAssertEqual(l.read(limit: 5).last?.dropped, 1)
    }

    /// The Settings reader (ExtensionGrantsModel.line) still shows a line that carries a count.
    func testTheSettingsReaderShowsALineWithACount() throws {
        let clock = Clock(), l = log(clock)
        refuse(l)
        refuse(l)
        clock.t += 60
        refuse(l)
        let e = try XCTUnwrap(l.read(ext: "com.example.a", limit: 5).last)
        XCTAssertEqual(e.dropped, 1)
        let shown = ExtensionGrantsModel.line(e, timeZone: TimeZone(identifier: "UTC") ?? .current)
        XCTAssertTrue(shown.contains("sessions.list") && shown.contains("refused"), shown)
    }

    /// Each of ext, grant, op and reason is its own key; a repeat of the first is dropped.
    func testEachPartOfTheKeyIsItsOwnWindow() {
        let clock = Clock(), l = log(clock)
        refuse(l)
        refuse(l, ext: "com.example.b")
        refuse(l, grant: "feed.prs")
        refuse(l, op: "prs.list")
        refuse(l, reason: "out_of_scope")
        refuse(l)
        XCTAssertEqual(l.read(limit: 10).count, 5)
        XCTAssertEqual(l.read(limit: 10).map(\.op), ["sessions.list", "sessions.list", "sessions.list", "prs.list",
                                                     "sessions.list"])
    }

    /// "ok" and "failed" lines are never coalesced, nor do they take a refused key's place.
    func testOkAndFailedLinesAreNeverCoalesced() {
        let clock = Clock(), l = log(clock)
        for _ in 0..<5 {
            l.append(ext: "com.example.a", grant: "act.answer", op: "questions.answer", outcome: "ok",
                     detail: .reason("not_granted"))
            l.append(ext: "com.example.a", grant: "act.answer", op: "questions.answer", outcome: "failed",
                     detail: .reason("not_granted"))
        }
        XCTAssertEqual(l.read(limit: 20).count, 10)
        XCTAssertTrue(l.read(limit: 20).allSatisfy { $0.dropped == nil })
        XCTAssertEqual(l.refusedKeyCount, 0)
    }

    /// A person's Don't Allow (op "grant", the first-use strip) is never coalesced.
    func testAPersonsAnswerIsNeverCoalesced() {
        let clock = Clock(), l = log(clock)
        for _ in 0..<3 {
            l.append(ext: "com.example.a", grant: "act.answer", op: "grant", outcome: "refused",
                     detail: .reason("first use: not allowed"))
        }
        XCTAssertEqual(l.read(limit: 10).count, 3)
    }

    /// The map stays bounded: new keys past refusedKeysMax evict the oldest; a key whose window passed with nothing
    /// dropped is forgotten on the next refusal, one holding a count is kept for its next line.
    func testTheMapStaysBounded() {
        let clock = Clock(), l = log(clock)
        for i in 0..<(ExtensionAuditLog.refusedKeysMax + 44) {
            clock.t += 0.001
            refuse(l, op: "op\(i)")
        }
        XCTAssertEqual(lines(l.fileURL).count, ExtensionAuditLog.refusedKeysMax + 44, "each new key writes its line")
        XCTAssertEqual(l.refusedKeyCount, ExtensionAuditLog.refusedKeysMax)
        refuse(l, op: "op299")
        XCTAssertEqual(l.refusedKeyCount, ExtensionAuditLog.refusedKeysMax)
        XCTAssertEqual(lines(l.fileURL).count, ExtensionAuditLog.refusedKeysMax + 44, "the newest key is still held")
        refuse(l, op: "op0")
        XCTAssertEqual(lines(l.fileURL).count, ExtensionAuditLog.refusedKeysMax + 45, "the oldest key was evicted")

        clock.t += 61
        refuse(l, op: "fresh")
        XCTAssertEqual(l.refusedKeyCount, 2, "every passed window with no count is pruned; op299 holds 1, fresh is new")
        refuse(l, op: "op299")
        XCTAssertEqual(l.read(limit: 1).last?.dropped, 1)
    }

    /// A refused line that could not be written opens no window: the next one is tried, not dropped.
    func testAFailedWriteOpensNoWindow() throws {
        let file = tempDir("audit-coalesce-blocked").appendingPathComponent("blocker")
        try Data().write(to: file)
        let l = ExtensionAuditLog(directory: file.appendingPathComponent("Prosper"))
        XCTAssertFalse(refuse(l))
        XCTAssertFalse(refuse(l), "tried again, not dropped as written")
    }
}
