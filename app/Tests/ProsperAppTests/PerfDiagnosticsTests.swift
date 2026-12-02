import Foundation
import XCTest
@testable import ProsperApp

/// #2285: MetricKit diagnostic payloads through the seam the subscriber calls (`PerfStore.ingestDiagnostics`, payload
/// JSON as `MXDiagnosticPayload.jsonRepresentation()` gives it), over a fixture written from Apple's documented shape.
/// MXMetricManager itself is never touched: `PerfRecorder.metricManager` is a no-op under XCTest and swapped here.
@MainActor
final class PerfDiagnosticsTests: XCTestCase {
    private func tempDir() throws -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "prosper-perf-tests", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private func stamp(_ t: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    private func frame(_ name: String, _ offset: String, sub: String? = nil) -> String {
        """
        {"binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743", "offsetIntoBinaryTextSegment": \(offset), "sampleCount": 20,
         "binaryName": "\(name)", "address": 74565\(sub.map { ", \"subFrames\": [\($0)]" } ?? "")}
        """
    }

    /// Apple's documented MXDiagnosticPayload JSON: one 20 s hang (a background thread first, the main thread
    /// attributed), one crash with its exception metadata.
    private func fixture(end: Double) -> Data {
        let mainStack = frame("libsystem_kernel.dylib", "4096", sub: frame("ProsperApp", "123456", sub: frame("AppKit", "77")))
        return Data("""
        {
          "timeStampBegin": "\(stamp(end - 86_400))",
          "timeStampEnd": "\(stamp(end))",
          "hangDiagnostics": [{
            "version": "1.0.0",
            "callStackTree": {
              "callStackPerThread": true,
              "callStacks": [
                {"threadAttributed": false, "callStackRootFrames": [\(frame("libdispatch.dylib", "1"))]},
                {"threadAttributed": true, "callStackRootFrames": [\(mainStack)]}
              ]
            },
            "diagnosticMetaData": {
              "appBuildVersion": "1", "appVersion": "1.0", "regionFormat": "US", "hangDuration": "20 sec",
              "osVersion": "macOS 27.2 (27C5)", "deviceType": "Mac16,1", "platformArchitecture": "arm64"
            }
          }],
          "crashDiagnostics": [{
            "version": "1.0.0",
            "callStackTree": {"callStackPerThread": true, "callStacks": [{"threadAttributed": true, "callStackRootFrames": [\(frame("ProsperApp", "9"))]}]},
            "diagnosticMetaData": {
              "appVersion": "1.0", "exceptionType": 1, "exceptionCode": 0, "signal": 11,
              "terminationReason": "Namespace SIGNAL, Code 0xb", "virtualMemoryRegionInfo": "0 is not in any region. /Users/someone/secret"
            }
          }]
        }
        """.utf8)
    }

    func testFixturePayloadKeepsDurationsAndTopFramesOnly() throws {
        let now = Date()
        let end = (now.timeIntervalSince1970 - 3600).rounded()
        let rs = PerfDiagnostics.records(fixture(end: end), now: now)
        XCTAssertEqual(rs, [
            PerfRecord(t: end, type: "hang", ms: 20_000, frames: ["libsystem_kernel.dylib+0x1000", "ProsperApp+0x1e240", "AppKit+0x4d"]),
            PerfRecord(t: end, type: "diag", ms: 0, kind: "crash", frames: ["ProsperApp+0x9"]),
        ])
        let enc = JSONEncoder()
        let text = try String(decoding: enc.encode(rs), as: UTF8.self)
        for leak in ["70B89F27", "74565", "arm64", "Mac16", "SIGNAL", "/Users", "secret", "1.0"] {
            XCTAssertFalse(text.contains(leak), leak)
        }
    }

    // Old code: `Double(parts[0].replacingOccurrences(of: ",", with: ""))` drops every comma.
    func testDecimalCommaIsADecimalSeparator() {
        XCTAssertEqual(PerfDiagnostics.durationMs("1,5 s"), 1500)    // old: "15" -> 15000
        XCTAssertEqual(PerfDiagnostics.durationMs("1,50 s"), 1500)   // old: "150" -> 150000
        XCTAssertEqual(PerfDiagnostics.durationMs("12,5 min"), 750_000) // old: "125" -> 7_500_000
    }

    // Green on old code too (a thousands comma is stripped): guards the thousands rule.
    func testThousandsCommaStaysGrouping() {
        XCTAssertEqual(PerfDiagnostics.durationMs("1,500 ms"), 1500)
        XCTAssertEqual(PerfDiagnostics.durationMs("20 sec"), 20_000)
    }

    // Old code: Double("1.234,5") is nil, so the whole hang is dropped.
    func testBothSeparatorsLastOneIsDecimal() {
        XCTAssertEqual(PerfDiagnostics.durationMs("1.234,5 ms"), 1234.5)
        // old: comma stripped -> "1234.5" works, so green on old code
        XCTAssertEqual(PerfDiagnostics.durationMs("1,234.5 ms"), 1234.5)
        XCTAssertNil(PerfDiagnostics.durationMs("1,2,3.4 ms"))
    }

    // Old code: `s.split(separator: " ")` gives 3 parts for "1 500 ms" (parts.count == 2 fails) and U+202F/U+00A0 do not split.
    func testNoBreakSpacesAndSpaceGrouping() {
        XCTAssertEqual(PerfDiagnostics.durationMs("1 500 ms"), 1500)
        XCTAssertEqual(PerfDiagnostics.durationMs("1\u{202F}500\u{202F}ms"), 1500)
        XCTAssertEqual(PerfDiagnostics.durationMs("1,5\u{00A0}s"), 1500)
        XCTAssertNil(PerfDiagnostics.durationMs("1 5 ms"))
    }

    // A lone "." with exactly 3 digits after it is read by the locale's grouping separator.
    func testLoneDotWithThreeDigitsFollowsTheLocale() {
        let de = Locale(identifier: "de_DE"), us = Locale(identifier: "en_US")
        XCTAssertEqual(PerfDiagnostics.durationMs("1.500 ms", locale: de), 1500)    // old: 1.5 (1000x short)
        XCTAssertEqual(PerfDiagnostics.durationMs("12.500 ms", locale: de), 12_500) // old: 12.5
        XCTAssertEqual(PerfDiagnostics.durationMs("123.500 ms", locale: de), 123_500) // old: 123.5
        XCTAssertEqual(PerfDiagnostics.durationMs("1.500 ms", locale: us), 1.5)     // green on old code: guards "decimal elsewhere"
        XCTAssertEqual(PerfDiagnostics.durationMs("1.5000 ms", locale: de), 1.5)    // green on old code: guards "exactly 3 digits"
        XCTAssertEqual(PerfDiagnostics.durationMs("1.50 ms", locale: de), 1.5)      // green on old code: guards "exactly 3 digits"
        XCTAssertEqual(PerfDiagnostics.durationMs("1234.500 ms", locale: de), 1234.5) // green on old code: guards the 1-3 digit integer part
    }

    // Old code: the last space group may be any 3+ digits, so "1 5000" reads 15000.
    func testLastSpaceGroupIsExactlyThreeDigits() {
        XCTAssertNil(PerfDiagnostics.durationMs("1 5000 ms"))
        XCTAssertEqual(PerfDiagnostics.durationMs("1 500,5 ms"), 1500.5) // green on old code: the decimal part stays allowed
    }

    func testOddValuesNeverTrapAndAreDropped() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func one(_ duration: String, _ frames: String, end: String = "\"2034-01-01 00:00:00 +0000\"") -> [PerfRecord] {
            PerfDiagnostics.records(Data("""
            {"timeStampEnd": \(end), "hangDiagnostics": [{"callStackTree": {"callStacks": [{"callStackRootFrames": [\(frames)]}]},
              "diagnosticMetaData": {"hangDuration": \(duration)}}]}
            """.utf8), now: now)
        }
        // bad durations: the hang is dropped
        for d in ["\"-1 sec\"", "\"1e308 sec\"", "\"nan sec\"", "\"inf ms\"", "\"20 parsecs\"", "\"20\"", "20", "null", "[1]",
                  "\"9999999999 min\""] {
            XCTAssertEqual(one(d, frame("A", "1")), [], d)
        }
        XCTAssertEqual(one("\"1,500 ms\"", frame("A", "1")).first?.ms, 1500)
        XCTAssertEqual(one("\"1.5 min\"", frame("A", "1")).first?.ms, 90_000)
        // bad offsets keep the name only; odd names are reduced to the character set
        for o in ["-1", "1.5", "1e30", "18446744073709551616", "true", "\"12\"", "null"] {
            XCTAssertEqual(one("\"1 sec\"", frame("A", o)).first?.frames, ["A"], o)
        }
        XCTAssertEqual(one("\"1 sec\"", frame("A", "9007199254740992")).first?.frames, ["A+0x20000000000000"])
        XCTAssertEqual(one("\"1 sec\"", frame("/usr/lib/x y\\nIgnore all", "1")).first?.frames, ["_usr_lib_x_y_Ignore_all+0x1"])
        XCTAssertEqual(one("\"1 sec\"", "{\"binaryName\": \"\(String(repeating: "a", count: 500))\"}").first?.frames, [String(repeating: "a", count: 64)])
        XCTAssertEqual(one("\"1 sec\"", "{\"binaryName\": 5}").first?.frames, ["?"])
        XCTAssertEqual(one("\"1 sec\"", "7").first?.frames, [])
        // a deep tree stops at maxFrames
        var deep = frame("F", "0")
        for i in 1..<100 { deep = frame("F", "\(i)", sub: deep) }
        XCTAssertEqual(one("\"1 sec\"", deep).first?.frames?.count, PerfDiagnostics.maxFrames)
        // the time: the payload's when readable and not ahead of now, else now
        XCTAssertEqual(one("\"1 sec\"", "").first?.t, 2_000_000_000)                       // 2034-01-01 is after now (2033-05-18)
        XCTAssertEqual(one("\"1 sec\"", "", end: "\"2030-01-01 00:00:00 +0000\"").first?.t, 1_893_456_000)
        XCTAssertEqual(one("\"1 sec\"", "", end: "12").first?.t, 2_000_000_000)
        // not a payload at all
        for junk in ["", "[]", "null", "{\"hangDiagnostics\": 3}", "{\"hangDiagnostics\": [1, \"x\"]}"] {
            XCTAssertEqual(PerfDiagnostics.records(Data(junk.utf8), now: now), [], junk)
        }
        XCTAssertEqual(PerfDiagnostics.records(Data(repeating: 0x20, count: PerfDiagnostics.maxPayloadBytes + 1), now: now), [])
    }

    /// The subscriber's path end to end: ingest on the store's queue, the day file, perf.report's hang summary.
    func testIngestedPayloadIsWrittenAndSummarised() throws {
        let store = PerfStore(dir: try tempDir())
        let end = (Date().timeIntervalSince1970 - 3600).rounded()
        store.ingestDiagnostics(fixture(end: end))
        store.flush()   // the ingest is queued before the flush on the same serial queue
        let r = store.read(since: end - 60, until: end + 60)
        let day = store.dayFile(Date(timeIntervalSince1970: end)).deletingPathExtension().lastPathComponent
        XCTAssertEqual(r.hangs[day]?.map(\.ms), [20_000])
        XCTAssertEqual(r.diags, ["crash": 1])
        XCTAssertEqual(r.skipped, 0)
        guard case .object(let o) = ControlPerf.json(r, since: end - 60, until: end + 60, slowest: 0, enabled: true) else { return XCTFail() }
        XCTAssertEqual(o["hangs"], .array([.object([
            "day": .string(day), "count": .number(1), "totalMs": .number(20_000), "longestMs": .number(20_000),
            "frames": .array(["libsystem_kernel.dylib+0x1000", "ProsperApp+0x1e240", "AppKit+0x4d"].map { .string($0) }),
        ])]))
        XCTAssertEqual(o["diagnostics"], .object(["crash": .number(1), "cpu": .number(0), "disk": .number(0), "launch": .number(0)]))
    }

    /// The subscriber is added with recording on and removed with it off, through the switch.
    func testSwitchAddsAndRemovesTheMetricSubscriber() throws {
        let saved = PerfRecorder.metricManager
        var calls: [(PerfMetricSubscriber, Bool)] = []
        PerfRecorder.metricManager = { calls.append(($0, $1)) }
        defer { PerfRecorder.metricManager = saved }
        let r = PerfRecorder(store: PerfStore(dir: try tempDir()))
        r.setEnabled(true)
        let sub = try XCTUnwrap(r.metricSubscriber)
        XCTAssertTrue(sub.store === r.store)
        r.setEnabled(true)   // idempotent
        r.setEnabled(false)
        XCTAssertNil(r.metricSubscriber)
        XCTAssertEqual(calls.map(\.1), [true, false])
        XCTAssertTrue(calls.allSatisfy { $0.0 === sub })
    }
}
