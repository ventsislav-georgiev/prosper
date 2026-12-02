import Foundation
import XCTest
@testable import ProsperApp

/// #2286: perf.report over a fixture PerfStore in a temp dir (never the app's store), with the clock, store and switch
/// swapped through ControlPerf's seams.
@MainActor
final class ControlPerfTests: XCTestCase {
    private var saved: (now: () -> Date, store: @MainActor () -> PerfStore, enabled: @MainActor () -> Bool)?
    /// 2026-11-11 12:00 local: fixture days are local days, as the store's file names.
    private let noon = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 12))!

    override func setUp() async throws {
        saved = (ControlPerf.now, ControlPerf.store, ControlPerf.enabled)
        ControlPerf.enabled = { false }
    }

    override func tearDown() async throws {
        if let s = saved { (ControlPerf.now, ControlPerf.store, ControlPerf.enabled) = (s.now, s.store, s.enabled) }
    }

    private func tempStore(maxBytes: Int = 20_000_000) throws -> PerfStore {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "prosper-perf-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return PerfStore(dir: d, maxBytes: maxBytes)
    }

    private func at(_ days: Int, hours: Double = 0) -> Double {
        Calendar.current.date(byAdding: .day, value: days, to: noon)!.timeIntervalSince1970 + hours * 3600
    }

    private func line(_ r: PerfRecord) -> String {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return String(decoding: try! e.encode(r), as: UTF8.self) + "\n"
    }

    private func write(_ store: PerfStore, _ day: Int, _ text: String) throws {
        let url = store.dayFile(Date(timeIntervalSince1970: at(day)))
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try (old + text).write(to: url, atomically: true, encoding: .utf8)
    }

    private func op(_ name: String, _ ms: Double, _ t: Double) -> PerfRecord { PerfRecord(t: t, type: "op", ms: ms, op: name) }
    private func stall(_ ms: Double, _ t: Double, _ event: String = "key", panes: Int? = nil) -> PerfRecord {
        PerfRecord(t: t, type: "stall", ms: ms, event: event, windows: 2, panes: panes)
    }

    private func call(_ args: [String: ControlJSON] = [:]) async -> ControlReply {
        var r = ControlRegistry()
        ControlRegistry.registerPerf(&r)
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: "perf.report", args: args)))
    }

    private func object(_ r: ControlReply) -> [String: ControlJSON] {
        guard r.ok, case .object(let o)? = r.result else { XCTFail("not ok: \(r)"); return [:] }
        return o
    }

    // MARK: -

    func testPercentilesAreNearestRank() {
        let one20 = (1...20).map(Double.init)
        XCTAssertEqual(ControlPerf.percentile(one20, 0.5), 10)
        XCTAssertEqual(ControlPerf.percentile(one20, 0.95), 19)
        XCTAssertEqual(ControlPerf.percentile(one20, 1), 20)
        XCTAssertEqual(ControlPerf.percentile([7], 0.95), 7)
        XCTAssertEqual(ControlPerf.percentile([], 0.5), 0)
        XCTAssertEqual(ControlPerf.stats([3, 1, 2]), ["count": .number(3), "p50": .number(2), "p95": .number(3), "max": .number(3)])
    }

    func testRangeReadsOnlyItsDayFilesAndRecords() throws {
        let s = try tempStore()
        for d in 0..<3 { try write(s, d, line(op("agents.switch", Double(10 + d), at(d)))) }
        try write(s, 2, line(op("agents.switch", 99, at(2, hours: 11))))   // day 3 23:00, after until
        let r = s.read(since: at(1) - 1, until: at(2))
        XCTAssertEqual(r.days.map(\.day), [1, 2].map { s.dayFile(Date(timeIntervalSince1970: at($0))).deletingPathExtension().lastPathComponent })
        XCTAssertEqual(r.days.map(\.bytes), [1, 2].map { (try! FileManager.default.attributesOfItem(atPath: s.dayFile(Date(timeIntervalSince1970: at($0))).path)[.size] as! Int) })
        XCTAssertEqual(r.ops["agents.switch"], [11, 12])
        XCTAssertEqual(r.skipped, 0)
    }

    func testSlowestStallsAndEventCounts() throws {
        let s = try tempStore()
        var text = ""
        for i in 1...30 { text += line(stall(Double(i), at(0) + Double(i), i % 3 == 0 ? "click" : "key", panes: i == 30 ? 4 : nil)) }
        try write(s, 0, text)
        let j = ControlPerf.json(s.read(since: at(0), until: at(0) + 60), since: at(0), until: at(0) + 60, slowest: 3, enabled: true)
        guard case .object(let o) = j, case .object(let st)? = o["stalls"], case .array(let slow)? = o["slowest"] else { return XCTFail("\(j)") }
        XCTAssertEqual(st["count"], .number(30))
        XCTAssertEqual(st["p50"], .number(15))
        XCTAssertEqual(st["p95"], .number(29))
        XCTAssertEqual(st["max"], .number(30))
        XCTAssertEqual(st["events"], .object(["click": .number(10), "key": .number(20), "scroll": .number(0), "other": .number(0), "none": .number(0)]))
        XCTAssertEqual(slow, [
            .object(["t": .number(at(0) + 30), "ms": .number(30), "event": .string("click"), "windows": .number(2), "panes": .number(4)]),
            .object(["t": .number(at(0) + 29), "ms": .number(29), "event": .string("key"), "windows": .number(2), "panes": .null]),
            .object(["t": .number(at(0) + 28), "ms": .number(28), "event": .string("key"), "windows": .number(2), "panes": .null]),
        ])
        XCTAssertEqual(o["enabled"], .bool(true))
    }

    func testMalformedLinesCountAsSkipped() throws {
        let s = try tempStore()
        try write(s, 0, "not json\n" + #"{"t":1}"# + "\n\n" + line(op("x", 5, at(0))) + #"{"t":1,"type":"op","ms":2}"#)   // last: op without a name, no newline
        let r = s.read(since: at(0) - 1, until: at(0) + 1)
        XCTAssertEqual(r.skipped, 3)
        XCTAssertEqual(r.ops, ["x": [5]])
    }

    func testArgumentErrorsNameTheArgument() async throws {
        ControlPerf.store = { [s = try! self.tempStore()] in s }
        ControlPerf.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        let cases: [([String: ControlJSON], String)] = [
            (["since": .number(-1)], "'since'"),
            (["until": .number(1e11)], "'until'"),
            (["since": .number(1_800_000_000 - 15 * 86_400)], "'since'"),
            (["since": .number(1_800_000_100)], "'since'"),
            (["slowest": .number(201)], "'slowest'"),
            (["slowest": .number(1.5)], "'slowest'"),
            (["since": .string("yesterday")], "'since'"),
        ]
        for (args, name) in cases {
            let r = await call(args)
            XCTAssertFalse(r.ok, "\(args)")
            XCTAssertTrue(r.error?.contains(name) == true, "\(args): \(r.error ?? "")")
        }
        let ok = await call(["since": .number(1_800_000_000 - 14 * 86_400), "slowest": .number(200)])
        XCTAssertTrue(ok.ok, "\(ok)")
    }

    func testEmptyStoreGivesZeros() async throws {
        let s = try tempStore()
        ControlPerf.store = { s }
        ControlPerf.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        let reply = await call()
        let o = object(reply)
        XCTAssertEqual(o["enabled"], .bool(false))
        XCTAssertEqual(o["range"], .object(["since": .number(1_800_000_000 - 86_400), "until": .number(1_800_000_000)]))
        XCTAssertEqual(o["ops"], .array([]))
        XCTAssertEqual(o["slowest"], .array([]))
        XCTAssertEqual(o["days"], .array([]))
        XCTAssertEqual(o["skipped"], .number(0))
        guard case .object(let st)? = o["stalls"] else { return XCTFail("\(o)") }
        XCTAssertEqual(st["count"], .number(0))
        XCTAssertEqual(st["p50"], .number(0))
        XCTAssertEqual(st["p95"], .number(0))
        XCTAssertEqual(st["max"], .number(0))
    }

    /// Through the channel: the pending batch is flushed first, the default range is the last 24 h, ops by p95.
    func testReportFlushesAndSortsOpsByP95() async throws {
        let s = try tempStore()
        let now = Date().timeIntervalSince1970
        ControlPerf.store = { s }
        ControlPerf.now = { Date(timeIntervalSince1970: now) }
        for ms in [1.0, 2, 3] { s.append(op("fast", ms, now - 60)) }
        for ms in [5.0, 50] { s.append(op("slow", ms, now - 60)) }
        s.append(op("old", 900, now - 2 * 86_400))
        s.append(stall(40, now - 10))
        let reply = await call()
        let o = object(reply)   // no flush here: the command does it
        XCTAssertEqual(o["ops"], .array([
            .object(["op": .string("slow"), "count": .number(2), "p50": .number(5), "p95": .number(50), "max": .number(50)]),
            .object(["op": .string("fast"), "count": .number(3), "p50": .number(2), "p95": .number(3), "max": .number(3)]),
        ]))
        guard case .object(let st)? = o["stalls"] else { return XCTFail("\(o)") }
        XCTAssertEqual(st["count"], .number(1))
    }

    /// QA #2079 INFO 1: a day of sustained stalls stops at a quarter of the byte cap, so older days survive prune.
    func testNewestDayStopsAtItsShareAndKeepsOlderDays() throws {
        let s = try tempStore(maxBytes: 4000)
        let today = Date()
        let yesterday = s.dayFile(Calendar.current.date(byAdding: .day, value: -1, to: today)!)
        try Data(repeating: 0x20, count: 900).write(to: yesterday)
        for _ in 0..<200 { s.append(stall(12, today.timeIntervalSince1970)) }
        s.flush()
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: s.dayFile(today).path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, 1000)
        XCTAssertGreaterThan(size, 500)
        XCTAssertTrue(FileManager.default.fileExists(atPath: yesterday.path))
    }
}
