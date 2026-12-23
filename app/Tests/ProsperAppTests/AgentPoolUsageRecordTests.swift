import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool

// #1482 (#1183 R1): the usage record. Literal rows through the proxy (a UsageTapStub upstream on an ephemeral loopback
// port, fake secrets, a fixed store clock, the wait recorder installed FIRST, the record under the row's tempDir()), then
// the writer alone: the day cap, the folder cap, the 35-day removal and the row cap. No row sleeps.

private let recNow = 1_800_000_000.25
/// recNow's UTC day.
private let recDay = "2027-01-15"
private let recJSON = Data(#"{"id":"msg_example_1","type":"message","model":"claude-opus-5","content":[{"type":"text","text":"body-byte-example"}],"usage":{"input_tokens":1000,"cache_creation_input_tokens":400,"cache_read_input_tokens":2000,"output_tokens":500}}"#.utf8)
private let recStop = "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
private let recSSEHead = "event: message_start\n"
    + "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":1000,\"cache_creation_input_tokens\":400,\"cache_read_input_tokens\":2000,\"output_tokens\":1}}}\n\n"
    + "event: content_block_delta\n"
    + "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"body-byte-example\"}}\n\n"
    + "event: message_delta\n"
    + "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":500}}\n\n"
private let recSSE = Data((recSSEHead + recStop).utf8)
private let recCounts = #""in":1000,"out":500,"cr":2000,"cw5":400,"cw1":0"#
private let recLim = #""lim":{"five_hour":{"u":0.1,"r":1900000000,"s":"a"}}"#

/// The store clock of a rig: recNow, plus the waits when the row lets them pass.
private final class RecClock: @unchecked Sendable {
    private let lock = NSLock()
    private var passed = 0
    var now: Double { recNow + Double(lock.withLock { passed }) }
    func pass(_ seconds: Int) { lock.withLock { passed += seconds } }
}

final class AgentPoolUsageRecordTests: XCTestCase {
    struct Rig {
        let stub: UsageTapStub
        let store: AgentPoolStore
        let service: AgentPoolService
        let log: ThrottleLog
        let port: UInt16
        let ids: [String]
        var file: URL { store.usageDirectory.appendingPathComponent("usage-\(recDay).jsonl") }
        func post(_ body: Data = throttleWork, headers: [(String, String)] = [("content-type", "application/json")]) -> AgentPoolClientResponse? {
            AgentPoolTestClient.request(port: port, headers: headers, body: body)
        }
        /// Flushes the writer, then the day file's lines.
        func rows() -> [String] {
            service.usageRecord.flush()
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init)
        }
    }

    /// `waitsPass`: each throttle wait moves the store clock on by its seconds.
    private func rig(accounts: [String] = ["Example Org A"], waitsPass: Bool = false) throws -> Rig {
        let rec = ThrottleWaitRecorder()
        let clock = RecClock()
        let saved = AgentPoolConnection.throttleWait
        AgentPoolConnection.throttleWait = { s, q, go in
            if waitsPass { clock.pass(s) }
            rec.wait(s, q, go)
        }
        addTeardownBlock { AgentPoolConnection.throttleWait = saved }
        let stub = try UsageTapStub()
        XCTAssertNotEqual(stub.port, 0)
        let store = AgentPoolStore(directory: tempDir().appendingPathComponent("ccpool"), clock: { clock.now })
        let secrets = AgentPoolMemorySecrets()
        var ids: [String] = []
        for (i, label) in accounts.enumerated() {
            _ = try store.addAccount(label: label, token: "tok-example-\(i)", secrets: secrets)
            ids.append(try XCTUnwrap(store.snapshot.accounts[label]?.id))
        }
        store.mutate { $0.current = accounts.first }
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:\(stub.port)")!
        cfg.timeout = 10
        let log = ThrottleLog()
        let service = AgentPoolService(config: cfg, store: store, secrets: secrets, logger: log)
        guard case .running(let p) = service.start(), p != 0 else {
            XCTFail("proxy did not start: \(service.status)")
            throw XCTSkip("no listener")
        }
        addTeardownBlock { service.stop(); stub.stop() }
        return Rig(stub: stub, store: store, service: service, log: log, port: p, ids: ids)
    }

    private func row(_ acct: String, sess: String = "", qc: Bool = false, done: Bool = true, att: Int = 1, thr: Int = 0,
                     mv: Bool = false, routed: String = "pick", counts: Bool = true, st: Int = 200,
                     answered: Bool = false, path: String = "messages", harness: String = "claude",
                     t: String = "1800000000.250", ms: Int = 0, ref: [String] = []) -> String {
        "{\"v\":1,\"t\":\(t),\"acct\":\"\(acct)\",\"model\":\"claude-opus-5\"\(sess),\"path\":\"\(path)\",\"st\":\(st),\"ms\":\(ms),"
            + "\"done\":\(done),\"qc\":\(qc),\"att\":\(att),\"thr\":\(thr),\"mv\":\(mv),\"routed\":\"\(routed)\",\"harness\":\"\(harness)\""
            + (counts && !answered ? "," + recCounts : "") + (answered ? "" : "," + recLim)
            + (ref.isEmpty ? "" : ",\"ref\":[\(ref.joined(separator: ","))]") + "}"
    }

    /// One object of `ref` as text (#2724).
    private func refusal(_ acct: String?, ra: Int? = nil, sr: String = "absent", e: String = "overloaded_error", ms: Int = 0) -> String {
        "{\"a\":\"\(acct ?? "")\"" + (ra.map { ",\"ra\":\($0)" } ?? "") + ",\"sr\":\"\(sr)\",\"e\":\"\(e)\",\"ms\":\(ms)}"
    }

    // MARK: Through the proxy

    func testJSONReplyRowIsLiteralAndClientBytesIdentical() throws {
        let r = try rig()
        r.stub.push(UsageTapReply(body: recJSON))
        let resp = try XCTUnwrap(r.post())
        XCTAssertEqual(resp.body, recJSON, "the client gets the upstream's bytes, identical, with the record on")
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "")])
        let dir = try FileManager.default.attributesOfItem(atPath: r.store.usageDirectory.path)
        let file = try FileManager.default.attributesOfItem(atPath: r.file.path)
        XCTAssertEqual((dir[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((file[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testEventStreamRowIsLiteralAndClientBytesIdentical() throws {
        let r = try rig()
        r.stub.push(UsageTapReply(contentType: "text/event-stream", body: recSSE))
        let resp = try XCTUnwrap(r.post())
        XCTAssertEqual(resp.body, recSSE)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "")])
    }

    func testCutStreamRowIsNotDoneAndHasNoCounts() throws {
        let r = try rig()
        r.stub.push(UsageTapReply(contentType: "text/event-stream", body: Data(recSSEHead.utf8), cut: true))
        _ = r.post()
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", done: false, counts: false)])
    }

    /// The tap is widened for the record; learn keeps its gate (D5): a quota check is recorded, flagged, and learns nothing.
    func testQuotaCheckRowIsFlaggedWithCountsAndLearnsNothing() throws {
        let r = try rig()
        r.stub.push(UsageTapReply(body: recJSON))
        let resp = try XCTUnwrap(r.post(throttleQuotaCheck))
        XCTAssertEqual(resp.body, recJSON)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", qc: true)])
        XCTAssertTrue(r.store.snapshot.capacity.isEmpty, "\(r.store.snapshot.capacity)")
    }

    /// Three same-account retries of a throughput 429 on the pinned account, then the one move: one row, by the account
    /// that served it, placed.
    func testThrottledThenMovedRowIsLiteral() throws {
        let r = try rig(accounts: ["Example Org A", "Example Org B"])
        r.store.mutate { _ = $0.pin("s-0001/", to: "Example Org A", now: recNow) }
        let busy = Data(#"{"type":"error","error":{"type":"overloaded_error","message":"body-byte-example"}}"#.utf8)
        for _ in 0..<4 { r.stub.push(UsageTapReply(status: 429, body: busy)) }
        r.stub.push(UsageTapReply(body: recJSON))
        let resp = try XCTUnwrap(r.post(headers: [("content-type", "application/json"), ("x-claude-code-session-id", "s-0001")]))
        XCTAssertEqual(resp.status, 200, resp.text)
        XCTAssertEqual(resp.body, recJSON)
        XCTAssertEqual(r.rows(), [row(r.ids.last ?? "", sess: #","sess":"s-0001","agent":"""#, att: 5, thr: 3, mv: true, routed: "place",
                                      ref: Array(repeating: refusal(r.ids.first), count: 4))])
    }

    func testNoTokenLabelHeaderValueOrBodyByteReachesTheFile() throws {
        let r = try rig()
        let extra = "request-id: req-example-1\r\ncf-ray: ray-example-1\r\nanthropic-organization-id: org-example-1\r\n"
        r.stub.push(UsageTapReply(body: recJSON, extra: extra))
        let body = Data(#"{"model":"claude-opus-5","max_tokens":4096,"messages":[{"role":"user","content":"prompt-byte-example"}]}"#.utf8)
        let resp = try XCTUnwrap(r.post(body, headers: [("content-type", "application/json"),
                                                        ("authorization", "Bearer client-secret-example"),
                                                        ("x-api-key", "key-secret-example"), ("x-example", "hdr-value-example"),
                                                        ("x-claude-code-session-id", "s-0002"), ("x-claude-code-agent-id", "agent-0001")]))
        XCTAssertEqual(resp.body, recJSON)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", sess: #","sess":"s-0002","agent":"agent-0001""#, routed: "place")])
        let text = try String(contentsOf: r.file, encoding: .utf8)
        for never in ["tok-example", "client-secret-example", "key-secret-example", "hdr-value-example", "prompt-byte-example",
                      "body-byte-example", "req-example-1", "ray-example-1", "org-example-1", "Example Org", "application/json",
                      "Bearer"] {
            XCTAssertFalse(text.contains(never), never)
        }
    }

    // MARK: Answers the pool makes itself (step b): one row each, no usage, done, the status sent

    private let busy = Data(#"{"type":"error","error":{"type":"overloaded_error","message":"body-byte-example"}}"#.utf8)

    /// The pass-through 429 (finishSnippet -> answerThrottle): a quota check is never retried.
    func testPassThrough429HasOneRow() throws {
        let r = try rig()
        r.stub.push(UsageTapReply(status: 429, body: busy))
        let resp = try XCTUnwrap(r.post(throttleQuotaCheck))
        XCTAssertEqual(resp.status, 429)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", qc: true, done: true, st: 429, answered: true, ref: [refusal(r.ids.first)])])
    }

    /// The 429 the pool sends after the three same-account retries: att 4, thr 3.
    func testThrottle429AfterRetriesHasOneRow() throws {
        let r = try rig()
        for _ in 0..<4 { r.stub.push(UsageTapReply(status: 429, body: busy)) }
        let resp = try XCTUnwrap(r.post())
        XCTAssertEqual(resp.status, 429)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", att: 4, thr: 3, st: 429, answered: true,
                                      ref: Array(repeating: refusal(r.ids.first), count: 4))])
    }

    // MARK: #2724: the upstream 429s on the row

    private let keyed = [("content-type", "application/json"), ("x-claude-code-session-id", "s-0001")]
    private let limited = Data(#"{"type":"error","error":{"type":"rate_limit_error","message":"body-byte-example"}}"#.utf8)

    /// A startup quota check refused on A, answered by B: the row of the 200 keeps A and what A said.
    func testRefusedThenAnsweredRowNamesTheRefusal() throws {
        let r = try rig(accounts: ["Example Org A", "Example Org B"])
        r.stub.push(UsageTapReply(status: 429, body: limited, extra: "Retry-After: 2\r\nx-should-retry: true\r\nrequest-id: req-example-1\r\n"))
        r.stub.push(UsageTapReply(body: recJSON))
        XCTAssertEqual(try XCTUnwrap(r.post(throttleQuotaCheck, headers: keyed)).status, 200)
        let rows = r.rows()
        XCTAssertEqual(rows, [row(r.ids.last ?? "", sess: #","sess":"s-0001","agent":"""#, qc: true, att: 2, routed: "place",
                                  ref: [refusal(r.ids.first, ra: 2, sr: "true", e: "rate_limit_error")])])
        for never in ["body-byte-example", "req-example-1", "Example Org"] { XCTAssertFalse(rows.joined().contains(never), never) }
    }

    /// The 2026-12-22 case: refused on A and again on B (att 2, 429). Both are named, in order, each with its own words.
    func testTwiceRefusedQuotaCheckRowNamesBothAccountsInOrder() throws {
        let r = try rig(accounts: ["Example Org A", "Example Org B"])
        r.stub.push(UsageTapReply(status: 429, body: limited, extra: "Retry-After: 2\r\nx-should-retry: true\r\n"))
        r.stub.push(UsageTapReply(status: 429, body: busy, extra: "Retry-After: Wed, 21 Oct 2026 07:28:00 GMT\r\nx-should-retry: false\r\n"))
        XCTAssertEqual(try XCTUnwrap(r.post(throttleQuotaCheck, headers: keyed)).status, 429)
        XCTAssertEqual(r.rows(), [row(r.ids.last ?? "", sess: #","sess":"s-0001","agent":"""#, qc: true, att: 2, routed: "place", st: 429,
                                      answered: true, ref: [refusal(r.ids.first, ra: 2, sr: "true", e: "rate_limit_error"),
                                                            refusal(r.ids.last, sr: "false")])])
    }

    /// Five refusals (A four times, then B after the one move): the first four are kept, each with the time it came.
    func testFifthRefusalIsNotWrittenAndEachHasItsTime() throws {
        let r = try rig(accounts: ["Example Org A", "Example Org B"], waitsPass: true)
        r.store.mutate { _ = $0.pin("s-0001/", to: "Example Org A", now: recNow) }
        for _ in 0..<4 { r.stub.push(UsageTapReply(status: 429, body: busy)) }
        r.stub.push(UsageTapReply(status: 429, body: limited))
        XCTAssertEqual(try XCTUnwrap(r.post(headers: keyed)).status, 429)
        XCTAssertEqual(r.rows(), [row(r.ids.last ?? "", sess: #","sess":"s-0001","agent":"""#, att: 5, thr: 3, mv: true, routed: "place",
                                      st: 429, answered: true, t: "1800000007.250", ms: 7000,
                                      ref: [0, 1000, 3000, 7000].map { refusal(r.ids.first, ms: $0) })])
    }

    /// A 429 that benches its account rotates before its body is read: on the row too, its error word "none".
    func testBenchingRefusalThenAnsweredIsOnTheRow() throws {
        let r = try rig(accounts: ["Example Org A", "Example Org B"])
        r.stub.push(UsageTapReply(status: 429, body: limited, extra: "Retry-After: 7200\r\n"))
        r.stub.push(UsageTapReply(body: recJSON))
        XCTAssertEqual(try XCTUnwrap(r.post()).status, 200)
        XCTAssertEqual(r.rows(), [row(r.ids.last ?? "", att: 2, ref: [refusal(r.ids.first, ra: 7200, e: "none")])])
    }

    /// Retry-After is outside text: only a plain whole number is kept, at most 8 days; each line stays one JSON object.
    func testOddRetryAfterIsLeftOutOrBounded() throws {
        let cases: [(String?, Int?)] = [(nil, nil), ("", nil), (" ", nil), ("0", 0), ("7", 7), (" 7 ", 7), ("007", 7), ("-5", nil), ("+5", nil),
                                        ("1.5", nil), ("1e3", nil), ("NaN", nil), ("soon", nil), ("7,\"x\":1", nil), ("\u{0667}", nil),
                                        ("Wed, 21 Oct 2026 07:28:00 GMT", nil), ("691200", 691_200), ("691201", 691_200),
                                        ("99999999999999999999999", 691_200)]
        for (raw, want) in cases {
            let name = raw ?? "absent"
            let got = AgentPoolUsageRow.Refusal.seconds(raw)
            XCTAssertEqual(got, want, name)
            var one = writerRow()
            one.refusals = [.init(acct: "acct-example-2", retryAfter: got, shouldRetry: "absent", ms: -1)]
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(one.line())) as? [String: Any], name)
            let first = try XCTUnwrap((obj["ref"] as? [[String: Any]])?.first, name)
            XCTAssertEqual(first["ra"] as? Int, want, name)
            XCTAssertEqual(first["ms"] as? Int, 0, name)
        }
    }

    /// No refusal: the line is the one written before #2724, byte for byte.
    func testLineWithoutARefusalIsUnchanged() throws {
        XCTAssertEqual(String(decoding: try XCTUnwrap(writerRow().line()), as: UTF8.self),
                       #"{"v":1,"t":1800000000.250,"acct":"acct-example-1","model":"claude-opus-5","path":"messages","st":200,"ms":7,"done":true,"qc":false,"att":1,"thr":0,"mv":false,"routed":"pick","harness":"claude"}"#)
    }

    /// Refusals that would take the line over the row cap are left off; the row itself is still written.
    func testRefusalsNeverPushTheRowOverItsCap() throws {
        var row = writerRow()
        let plain = try XCTUnwrap(row.line())
        let rest = #","ref":[{"a":"","sr":"absent","e":"none","ms":0}]"#.utf8.count
        let room = AgentPoolUsageRecord.rowMax - plain.count - rest
        row.refusals = [.init(acct: String(repeating: "a", count: room), retryAfter: nil, shouldRetry: "absent", ms: 0)]
        XCTAssertEqual(row.line()?.count, AgentPoolUsageRecord.rowMax, "exactly at the cap: kept")
        row.refusals = [.init(acct: String(repeating: "a", count: room + 1), retryAfter: nil, shouldRetry: "absent", ms: 0)]
        XCTAssertEqual(row.line(), plain)
    }

    /// Every account benched: no account was reached, so acct is empty.
    func testAllBenched429HasOneRow() throws {
        let r = try rig()
        r.store.mutate { $0.bench("Example Org A", claim: AgentPoolCore.fiveHour, until: Int(recNow) + 3600, now: recNow) }
        let resp = try XCTUnwrap(r.post())
        XCTAssertEqual(resp.status, 429)
        XCTAssertEqual(r.rows(), [row("", st: 429, answered: true)])
    }

    /// The upstream is gone: connection refused, the pool's 502.
    func testUnreachable502HasOneRow() throws {
        let r = try rig()
        r.stub.stop()
        let resp = try XCTUnwrap(r.post())
        XCTAssertEqual(resp.status, 502)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", st: 502, answered: true)])
    }

    /// An answer before any relay (a page's Origin header: 403) leaves no row, and no folder.
    func testAnswerBeforeARelayHasNoRow() throws {
        let r = try rig()
        let resp = try XCTUnwrap(r.post(headers: [("content-type", "application/json"), ("origin", "http://example.com")]))
        XCTAssertEqual(resp.status, 403)
        XCTAssertEqual(r.rows(), [])
    }

    /// #1572 (O11): a path that cannot form a URL gets the pool's own 400 after the relay began: one row (st 400, path
    /// "other", no counts, the account of the attempt), the client's bytes the 400 it always got.
    func testBadRequestPath400HasOneRowAndTheClientBytesAreUnchanged() throws {
        let r = try rig()
        // #1588: since macOS 14 (below the app's floor) URL(string:) percent-encodes what it once refused, so no request-line
        // path (a leading "/", no space) fails it and the guard is not reached: the path is relayed, the pool's 400 never
        // sent. The guard stays; the 400 case below runs on an OS whose URL(string:) refuses one of these again.
        let candidates = ["/v1/messages%zz", "/%", "/v1/%GG", "/v1/messages%"]
        guard let bad = candidates.first(where: { URL(string: "http://127.0.0.1:1" + $0) == nil }) else {
            r.stub.push(UsageTapReply(body: recJSON))
            let resp = try XCTUnwrap(AgentPoolTestClient.request(port: r.port, path: "/v1/messages%zz", body: throttleWork))
            XCTAssertEqual(resp.status, 200, resp.text)
            XCTAssertEqual(resp.body, recJSON, "the upstream's answer, not the pool's bad-path 400")
            XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", path: "other")])
            return
        }
        let resp = try XCTUnwrap(AgentPoolTestClient.request(port: r.port, path: bad, body: throttleWork))
        XCTAssertEqual(resp.status, 400, resp.text)
        XCTAssertEqual(resp.header("content-type"), "application/json")
        XCTAssertEqual(resp.text, #"{"error":{"message":"ccpool: bad request path","type":"invalid_request_error"},"type":"error"}"#)
        XCTAssertEqual(r.rows(), [row(r.ids.first ?? "", st: 400, answered: true, path: "other")])
    }

    /// The health path is answered locally: no relay began, so no row.
    func testHealthAnswerHasNoRow() throws {
        let r = try rig()
        let resp = try XCTUnwrap(AgentPoolTestClient.request(port: r.port, method: "GET", path: AgentPoolService.healthPath, headers: []))
        XCTAssertEqual(resp.status, 200)
        XCTAssertEqual(r.rows(), [])
    }

    // MARK: The buffered flushes and a write failure

    func testSixtyFourthRowFlushesWithoutTheTimer() throws {
        let dir = tempDir().appendingPathComponent("usage")
        let w = AgentPoolUsageRecord(directory: dir, logger: ThrottleLog())
        let file = dir.appendingPathComponent("usage-\(recDay).jsonl")
        for _ in 0..<(AgentPoolUsageRecord.flushRows - 1) { w.add(writerRow()) }
        w.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "63 rows are still held")
        w.add(writerRow())
        w.settle()
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        XCTAssertEqual(text.split(separator: "\n").count, AgentPoolUsageRecord.flushRows)
    }

    func testTimerFlushesAHeldRow() throws {
        let dir = tempDir().appendingPathComponent("usage")
        let w = AgentPoolUsageRecord(directory: dir, logger: ThrottleLog(), flushDelay: 0.05)
        let file = dir.appendingPathComponent("usage-\(recDay).jsonl")
        w.add(writerRow())
        // A bounded wait on the file; it ends at once when the timer has written.
        let end = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: file.path), Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        w.settle()
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        XCTAssertEqual(text.split(separator: "\n").count, 1, "written by the timer, no flush() and no stop()")
    }

    /// A folder that cannot be written drops the row with one log line; the request still gets its reply.
    func testWriteFailureDropsTheRowWithOneLineAndFailsNoRequest() throws {
        let r = try rig()
        let dir = r.store.usageDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        r.stub.push(UsageTapReply(body: recJSON))
        let resp = try XCTUnwrap(r.post())
        XCTAssertEqual(resp.status, 200)
        XCTAssertEqual(resp.body, recJSON)
        XCTAssertEqual(r.rows(), [])
        XCTAssertEqual(r.log.lines.filter { $0.contains("usage record") }, ["-: usage record could not be opened; 1 row(s) dropped"])
    }

    /// R1482-r1: a session id with a space, or a key over pinKeyMax, is no pin key: no sess and no agent in the row.
    func testInvalidPinKeyLeavesNoSessionOrAgentInTheRow() throws {
        let bad = ["s 0001", String(repeating: "k", count: AgentPoolState.pinKeyMax + 1)]
        for sid in bad {
            let r = try rig()
            r.stub.push(UsageTapReply(body: recJSON))
            let resp = try XCTUnwrap(r.post(headers: [("content-type", "application/json"), ("x-claude-code-session-id", sid),
                                                      ("x-claude-code-agent-id", "agent-0001")]))
            XCTAssertEqual(resp.status, 200, "\(sid.count)")
            XCTAssertEqual(r.rows(), [row(r.ids.first ?? "")], "\(sid.count)")
        }
    }

    // MARK: The writer alone

    /// R1482-s1: a FIFO under today's name must not block the writer's queue (and with it stop()).
    func testFifoUnderADayNameDoesNotBlockTheWriter() throws {
        let dir = tempDir().appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fifo = dir.appendingPathComponent("usage-\(recDay).jsonl").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let log = ThrottleLog()
        let w = AgentPoolUsageRecord(directory: dir, logger: log)
        w.add(writerRow())
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { w.flush(); done.signal() }
        let finished = done.wait(timeout: .now() + 2) == .success
        // Nothing stays blocked if the writer did wait for a reader.
        let reader = open(fifo, O_RDONLY | O_NONBLOCK)
        defer { if reader >= 0 { Darwin.close(reader) } }
        XCTAssertTrue(finished, "flush() returned within 2 s")
        XCTAssertEqual(log.lines.filter { $0.contains("usage record") }, ["-: usage record could not be opened; 1 row(s) dropped"])
    }

    /// R1482b-r1: with a reader already open the O_NONBLOCK open succeeds, so only the fstat check refuses the FIFO.
    func testFifoWithAReaderOpenIsRefusedByFstat() throws {
        let dir = tempDir().appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fifo = dir.appendingPathComponent("usage-\(recDay).jsonl").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let reader = open(fifo, O_RDONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(reader, 0)
        defer { if reader >= 0 { Darwin.close(reader) } }
        let log = ThrottleLog()
        let w = AgentPoolUsageRecord(directory: dir, logger: log)
        w.add(writerRow())
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { w.flush(); done.signal() }
        XCTAssertTrue(done.wait(timeout: .now() + 2) == .success, "flush() returned within 2 s")
        var buf = [UInt8](repeating: 0, count: 64)
        // No writer ever held the FIFO, so the reader sees end of file: 0 bytes.
        XCTAssertEqual(read(reader, &buf, buf.count), 0)
        XCTAssertEqual(log.lines.filter { $0.contains("usage record") }, ["-: usage record could not be opened; 1 row(s) dropped"])
    }

    /// i2: the time stays below year 9999, so a day file name always matches isOwnName.
    /// #2042: the line names the account's harness right after `routed`; every other key keeps its place.
    func testLineCarriesTheHarnessAfterRouted() throws {
        for id in ["claude", "codex"] {
            var row = writerRow()
            row.harness = id
            let text = String(decoding: try XCTUnwrap(row.line()), as: UTF8.self)
            XCTAssertTrue(text.contains("\"routed\":\"pick\",\"harness\":\"\(id)\"}"), text)
        }
    }

    func testRowTimeIsBelowYear9999() {
        var row = writerRow()
        row.t = 253402300799
        XCTAssertNotNil(row.line())
        row.t = 253402300800
        XCTAssertTrue(row.line() == nil)
        row.t = 1e12
        XCTAssertTrue(row.line() == nil)
    }

    private func writerRow(_ acct: String = "acct-example-1") -> AgentPoolUsageRow {
        AgentPoolUsageRow(t: recNow, acct: acct, model: "claude-opus-5", sess: nil, agent: nil, path: "messages", st: 200, ms: 7,
                       done: true, qc: false, att: 1, thr: 0, mv: false, routed: "pick", harness: "claude", usage: nil, lim: [:])
    }

    private func names(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func sparse(_ url: URL, size: Int) throws {
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]))
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: UInt64(size))
        try h.close()
    }

    func testDayCapDropsAndCountsInOneLogLine() throws {
        let dir = tempDir().appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let line = try XCTUnwrap(writerRow().line())
        let file = dir.appendingPathComponent("usage-\(recDay).jsonl")
        // Room for exactly one more row and its newline.
        try sparse(file, size: AgentPoolUsageRecord.dayMax - line.count - 1)
        let log = ThrottleLog()
        let w = AgentPoolUsageRecord(directory: dir, logger: log)
        for _ in 0..<3 { w.add(writerRow()) }
        w.stop()
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
        XCTAssertEqual(size?.intValue, AgentPoolUsageRecord.dayMax)
        XCTAssertEqual(log.lines.filter { $0.contains("usage record") }, ["-: usage record for \(recDay) reached 16 MiB; 2 row(s) dropped"])
    }

    func testFolderCapRemovesTheOldestDayFirst() throws {
        let dir = tempDir().appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Eight days inside the 35 kept, 64 MiB each: the folder is at its cap.
        for d in 7...14 { try sparse(dir.appendingPathComponent(String(format: "usage-2027-01-%02d.jsonl", d)), size: 64 << 20) }
        let w = AgentPoolUsageRecord(directory: dir, logger: ThrottleLog())
        w.add(writerRow())
        w.stop()
        XCTAssertEqual(names(dir), (8...15).map { String(format: "usage-2027-01-%02d.jsonl", $0) })
    }

    func testThirtyFiveDayRemovalTouchesOnlyOwnNames() throws {
        let dir = tempDir().appendingPathComponent("usage")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let foreign = ["usage-2020-01-01.jsonl.bak", "usage-2020-01-01.json", "Usage-2020-01-01.jsonl", "usage-2020-1-1.jsonl",
                       "xusage-2020-01-01.jsonl", "notes.txt"]
        for n in foreign + ["usage-2026-12-10.jsonl", "usage-2026-12-11.jsonl", "usage-2026-12-12.jsonl", "usage-2027-01-02.jsonl"] {
            try Data("x\n".utf8).write(to: dir.appendingPathComponent(n))
        }
        // A folder that carries an own name is never removed.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("usage-2020-01-03.jsonl"), withIntermediateDirectories: false)
        let w = AgentPoolUsageRecord(directory: dir, logger: ThrottleLog())
        w.add(writerRow())
        w.stop()
        XCTAssertEqual(names(dir), (foreign + ["usage-2020-01-03.jsonl", "usage-2026-12-12.jsonl", "usage-2027-01-02.jsonl", "usage-\(recDay).jsonl"]).sorted())
    }

    func testRowOverTwoKiBIsNotWritten() throws {
        let dir = tempDir().appendingPathComponent("usage")
        let base = try XCTUnwrap(writerRow("").line()).count
        let fits = writerRow(String(repeating: "a", count: AgentPoolUsageRecord.rowMax - base))
        let over = writerRow(String(repeating: "b", count: AgentPoolUsageRecord.rowMax - base + 1))
        XCTAssertEqual(fits.line()?.count, AgentPoolUsageRecord.rowMax)
        let w = AgentPoolUsageRecord(directory: dir, logger: ThrottleLog())
        w.add(over)
        w.add(fits)
        w.stop()
        let text = try String(contentsOf: dir.appendingPathComponent("usage-\(recDay).jsonl"), encoding: .utf8)
        XCTAssertEqual(text, String(decoding: try XCTUnwrap(fits.line()), as: UTF8.self) + "\n")
    }
}
