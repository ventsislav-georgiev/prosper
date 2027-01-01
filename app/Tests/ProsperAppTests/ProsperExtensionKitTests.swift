// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import XCTest
@testable import ProsperExtensionKit

/// #2623: ProsperExtensionKit, the extension API v2 wire types and client (docs/extension-api-v2.md §4-§6).
final class ProsperExtensionKitTests: XCTestCase {

    private func data(_ s: String) -> Data { Data(s.utf8) }

    private func envelopeError(_ s: String, file: StaticString = #filePath, line: UInt = #line) -> EnvelopeError? {
        do {
            _ = try Envelope.decode(data(s))
            XCTFail("decoded: \(s)", file: file, line: line)
            return nil
        } catch {
            return error   // typed throws: `error` is the EnvelopeError
        }
    }

    // MARK: envelopes

    func testEveryEnvelopeShapeRoundTrips() throws {
        let shapes: [Envelope] = [
            .request(Request(id: "r-1", op: .sessionsList)),
            .request(Request(id: "r-2", op: .questionsList, args: .object(["session": .string("api")]))),
            .reply(.success(id: "r-1", result: .object(["rows": .array([])]))),
            .reply(.success(id: "r-3", result: .null)),
            .reply(.failure(id: "r-2", code: .notGranted, message: "feed.questions is not granted")),
            .push(Push(event: .sessionsChanged, seq: 7, data: .object(["rows": .array([])]))),
            .push(Push(event: .ccpoolChanged, seq: 0, data: .object(["running": .bool(true), "port": .int(8080),
                                                                     "ratio": .double(0.5)]))),
        ]
        for e in shapes {
            let bytes = try e.encoded()
            XCTAssertEqual(try Envelope.decode(bytes), e, String(decoding: bytes, as: UTF8.self))
            // The Codable path agrees with the interpreter.
            XCTAssertEqual(try JSONDecoder().decode(Envelope.self, from: bytes), e)
        }
        // Each struct's own Codable conformance round-trips too.
        let req = Request(id: "r-9", op: .subscribe, args: .object(["events": .array([.string("sessions.changed")])]))
        XCTAssertEqual(try JSONDecoder().decode(Request.self, from: JSONEncoder().encode(req)), req)
        let rep = Reply.failure(id: "r-9", code: .tooLarge, message: "big")
        XCTAssertEqual(try JSONDecoder().decode(Reply.self, from: JSONEncoder().encode(rep)), rep)
        let push = Push(event: .prsChanged, seq: 3, data: .null)
        XCTAssertEqual(try JSONDecoder().decode(Push.self, from: JSONEncoder().encode(push)), push)
    }

    func testEncodedShapesAreTheDesignsWireShapes() throws {
        func object(_ e: Envelope) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: e.encoded()) as? [String: Any])
        }
        let req = try object(.request(Request(id: "u", op: .sessionsList)))
        XCTAssertEqual(Set(req.keys), ["v", "id", "op", "args"])
        XCTAssertEqual(req["v"] as? Int, 2)
        XCTAssertEqual(req["op"] as? String, "sessions.list")
        let ok = try object(.reply(.success(id: "u", result: .int(1))))
        XCTAssertEqual(Set(ok.keys), ["id", "ok", "result"])
        let bad = try object(.reply(.failure(id: "u", code: .rateLimited, message: "slow down")))
        XCTAssertEqual(Set(bad.keys), ["id", "ok", "error"])
        XCTAssertEqual((bad["error"] as? [String: Any])?["code"] as? String, "rate_limited")
        let push = try object(.push(Push(event: .sessionsState, seq: 4, data: .null)))
        XCTAssertEqual(Set(push.keys), ["v", "event", "seq", "data"])
        XCTAssertEqual(push["v"] as? Int, 2)
    }

    /// The examples §4 writes, verbatim where they are whole JSON.
    func testDecodesTheDesignsExamples() throws {
        let req = try Envelope.decode(data(#"{"v":2, "id":"6F1C2A54-0000-4000-8000-000000000001", "op":"sessions.list", "args":{}}"#))
        XCTAssertEqual(req, .request(Request(id: "6F1C2A54-0000-4000-8000-000000000001", op: .sessionsList)))
        let sub = try Envelope.decode(data(#"{"v":2, "id":"s1", "op":"subscribe","args":{"events":["sessions.changed","ccpool.changed"]}}"#))
        guard case .request(let r) = sub else { return XCTFail("\(sub)") }
        XCTAssertEqual(r.op, .subscribe)
        XCTAssertEqual(r.args, .object(["events": .array([.string("sessions.changed"), .string("ccpool.changed")])]))
        let push = try Envelope.decode(data(#"{"v":2, "event":"sessions.changed", "seq":12, "data":{"rows":[{"name":"api"}]}}"#))
        guard case .push(let p) = push else { return XCTFail("\(push)") }
        XCTAssertEqual(p.event, .sessionsChanged)
        XCTAssertEqual(p.seq, 12)
        XCTAssertEqual(try p.decodeData(SessionsList.self).rows.first?.name, "api")
        let ok = try Envelope.decode(data(#"{"id":"s1", "ok":true, "result":{}}"#))
        XCTAssertEqual(ok, .reply(.success(id: "s1", result: .object([:]))))
        let fail = try Envelope.decode(data(#"{"id":"s2", "ok":false, "error":{"code":"out_of_scope","message":"api-qa is outside the grant's scope"}}"#))
        XCTAssertEqual(fail, .reply(.failure(id: "s2", code: .outOfScope, message: "api-qa is outside the grant's scope")))
        // Left-out parts: args are an empty object, a result or data is null.
        XCTAssertEqual(try Envelope.decode(data(#"{"v":2,"id":"a","op":"sessions.list"}"#)),
                       .request(Request(id: "a", op: .sessionsList, args: .object([:]))))
        XCTAssertEqual(try Envelope.decode(data(#"{"id":"a","ok":true}"#)), .reply(.success(id: "a", result: .null)))
        XCTAssertEqual(try Envelope.decode(data(#"{"v":2,"event":"prs.changed","seq":1}"#)),
                       .push(Push(event: .prsChanged, seq: 1, data: .null)))
    }

    func testFeedFixturesDecodeInTheirTypedShapes() throws {
        let questions = try JSONDecoder().decode(QuestionsList.self, from: data(#"""
            {"session":"api","questions":[{"qid":"q-1","text":"Ship it?","asker":"api-qa","options":["yes","no"],
             "asked_at":"2026-12-15T10:00:00+02:00","state":"open"},{"qid":"q-2","text":"Which port?","state":"open"}]}
            """#))
        XCTAssertEqual(questions.session, "api")
        XCTAssertEqual(questions.questions.count, 2)
        XCTAssertEqual(questions.questions.first, Question(qid: "q-1", text: "Ship it?", asker: "api-qa", options: ["yes", "no"],
                                                          askedAt: "2026-12-15T10:00:00+02:00", state: "open"))
        XCTAssertEqual(questions.questions.last?.options, [])
        let prs = try JSONDecoder().decode(PRsList.self, from: data(#"""
            {"session":"api","prs":[{"url":"https://github.com/example/app/pull/12","repo":"example/app","number":12,
             "title":"Fix the thing","state":"open","mergeable":"conflict","checks":{"ci":"pass"}}]}
            """#))
        XCTAssertEqual(prs.prs.first, PullRequest(url: "https://github.com/example/app/pull/12", repo: "example/app", number: 12,
                                                  title: "Fix the thing", state: "open", mergeable: "conflict",
                                                  checks: .object(["ci": .string("pass")])))
        let pool = try JSONDecoder().decode(CCPoolStatus.self, from: data(#"""
            {"running":true,"port":8787,"current":"work","accounts":[{"label":"work","state":"active"},
             {"label":"spare","state":"limited","until":1799999999}]}
            """#))
        XCTAssertEqual(pool, CCPoolStatus(running: true, port: 8787, current: "work",
                                          accounts: [CCPoolAccount(label: "work", state: "active"),
                                                     CCPoolAccount(label: "spare", state: "limited", until: 1799999999)]))
        let state = try JSONDecoder().decode(SessionStateChange.self, from: data(#"{"name":"api","from":"working","to":"idle","reason":"turn ended","at":1799999000}"#))
        XCTAssertEqual(state, SessionStateChange(name: "api", from: "working", to: "idle", reason: "turn ended", at: 1799999000))
        let sub = try sortedJSON(SubscribeArgs(events: [.sessionsChanged, .prsChanged]))
        XCTAssertEqual(sub, #"{"events":["sessions.changed","prs.changed"]}"#)
        XCTAssertEqual(try sortedJSON(SessionFilter(session: "api")), #"{"session":"api"}"#)
    }

    private func sortedJSON<T: Encodable>(_ v: T) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return String(decoding: try e.encode(v), as: UTF8.self)
    }

    // MARK: rejections

    func testRejectsAnEnvelopeOfAnotherVersionOrWithoutAnID() {
        XCTAssertEqual(envelopeError(#"{"v":1,"id":"a","op":"sessions.list","args":{}}"#), .unsupportedVersion(1))
        XCTAssertEqual(envelopeError(#"{"id":"a","op":"sessions.list","args":{}}"#), .unsupportedVersion(nil))
        XCTAssertEqual(envelopeError(#"{"v":"2","id":"a","op":"sessions.list"}"#), .unsupportedVersion(nil))
        XCTAssertEqual(envelopeError(#"{"v":1,"event":"sessions.changed","seq":1,"data":{}}"#), .unsupportedVersion(1))
        XCTAssertEqual(envelopeError(#"{"event":"sessions.changed","seq":1,"data":{}}"#), .unsupportedVersion(nil))
        XCTAssertEqual(envelopeError(#"{"v":3,"id":"a","ok":true,"result":{}}"#), .unsupportedVersion(3))
        XCTAssertEqual(envelopeError(#"{"v":2,"op":"sessions.list","args":{}}"#), .missingID)
        XCTAssertEqual(envelopeError(#"{"v":2,"id":"","op":"sessions.list","args":{}}"#), .missingID)
        XCTAssertEqual(envelopeError(#"{"v":2,"id":7,"op":"sessions.list","args":{}}"#), .missingID)
        XCTAssertEqual(envelopeError(#"{"ok":true,"result":{}}"#), .missingID)
    }

    func testRejectsShapesThatAreNoEnvelope() {
        XCTAssertEqual(envelopeError("not json"), .notAnObject)
        XCTAssertEqual(envelopeError("[1,2]"), .notAnObject)
        XCTAssertEqual(envelopeError(#"{"v":2,"id":"a"}"#), .unknownShape)
        XCTAssertEqual(envelopeError(#"{"v":2,"id":"a","op":"x","ok":true}"#), .ambiguousShape)
        XCTAssertEqual(envelopeError(#"{"v":2,"event":"e","op":"x","id":"a"}"#), .ambiguousShape)
        XCTAssertEqual(envelopeError(#"{"v":2,"id":"a","op":""}"#), .malformed("op"))
        XCTAssertEqual(envelopeError(#"{"v":2,"event":"","seq":1}"#), .malformed("event"))
        XCTAssertEqual(envelopeError(#"{"v":2,"event":"sessions.changed","data":{}}"#), .malformed("seq"))
        XCTAssertEqual(envelopeError(#"{"v":2,"event":"sessions.changed","seq":-1,"data":{}}"#), .malformed("seq"))
        XCTAssertEqual(envelopeError(#"{"id":"a","ok":"yes"}"#), .malformed("ok"))
        XCTAssertEqual(envelopeError(#"{"id":"a","ok":false}"#), .malformed("error"))
        // The Codable path reports the same reason as its underlying error.
        XCTAssertThrowsError(try JSONDecoder().decode(Envelope.self, from: data(#"{"v":1,"id":"a","op":"x"}"#))) { error in
            guard case DecodingError.dataCorrupted(let ctx) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(ctx.underlyingError as? EnvelopeError, .unsupportedVersion(1))
        }
        // A request is no reply.
        XCTAssertThrowsError(try JSONDecoder().decode(Reply.self, from: data(#"{"v":2,"id":"a","op":"x"}"#)))
    }

    // MARK: names

    func testErrorCodesMapToTheirWireNames() throws {
        let wire = ["not_granted", "out_of_scope", "rate_limited", "too_large", "not_found", "failed", "unsupported"]
        XCTAssertEqual(ErrorCode.allCases.map(\.rawValue), wire)
        for (code, name) in zip(ErrorCode.allCases, wire) {
            XCTAssertEqual(ErrorCode(wire: name), code)
            let e = try Envelope.decode(data(#"{"id":"a","ok":false,"error":{"code":"\#(name)","message":"m"}}"#))
            XCTAssertEqual(e, .reply(.failure(id: "a", code: code, message: "m")))
        }
        // A code from a newer host still reads as a typed error.
        XCTAssertEqual(ErrorCode(wire: "quota_exceeded"), .failed)
        XCTAssertEqual(try JSONDecoder().decode(ErrorCode.self, from: data(#""quota_exceeded""#)), .failed)
        // The raw code string stays with the error, for logs, and goes back on the wire as sent.
        let unknown = try Envelope.decode(data(#"{"id":"a","ok":false,"error":{"code":"quota_exceeded","message":"m"}}"#))
        guard case .reply(let reply) = unknown, case .failure(let e) = reply.outcome else { return XCTFail("\(unknown)") }
        XCTAssertEqual(e.code, .failed)
        XCTAssertEqual(e.rawCode, "quota_exceeded")
        let back = try XCTUnwrap(JSONSerialization.jsonObject(with: unknown.encoded()) as? [String: Any])
        XCTAssertEqual((back["error"] as? [String: Any])?["code"] as? String, "quota_exceeded")
        XCTAssertEqual(ReplyError(code: .notFound, message: "m").rawCode, "not_found")
        // ReplyError's own Codable keeps it too.
        let coded = try JSONDecoder().decode(ReplyError.self, from: data(#"{"code":"quota_exceeded"}"#))
        XCTAssertEqual(coded, ReplyError(wireCode: "quota_exceeded", message: ""))
        XCTAssertEqual(try sortedJSON(coded), #"{"code":"quota_exceeded","message":""}"#)
        // A missing message is an empty one.
        XCTAssertEqual(try Envelope.decode(data(#"{"id":"a","ok":false,"error":{"code":"not_found"}}"#)),
                       .reply(.failure(id: "a", code: .notFound, message: "")))
    }

    func testGrantOpAndEventNamesAreTheDesigns() {
        XCTAssertEqual(Grant.allCases.map(\.rawValue), [
            "feed.sessions", "feed.questions", "feed.prs", "feed.files", "feed.ledger", "feed.ccpool",
            "act.answer", "act.sessions.start", "act.sessions.stop", "terminal.read", "terminal.write", "system.helper",
        ])
        XCTAssertEqual(Op.known.map(\.rawValue), [
            "subscribe", "sessions.list", "questions.list", "prs.list", "refs.list", "files.open", "ledger.questions",
            "ccpool.status", "questions.answer", "sessions.start", "sessions.stop", "panel.open", "panel.close",
            "terminal.attach", "terminal.focus", "terminal.input", "terminal.resize", "terminal.ack", "helper.send",
            "sessions.history", "sessions.revive", "sessions.read", "ledger.projects", "terminal.detach",
            "files.close",
        ])
        XCTAssertEqual(Event.known.map(\.rawValue), [
            "sessions.changed", "sessions.state", "questions.changed", "prs.changed", "ledger.changed", "ccpool.changed",
            "terminal.output", "terminal.resync", "helper.message", "sessions.history.changed", "refs.changed",
        ])
        // An op this kit does not know still decodes, so the host can answer unsupported.
        XCTAssertEqual(try Envelope.decode(data(#"{"v":2,"id":"a","op":"forge.prs","args":{}}"#)),
                       .request(Request(id: "a", op: Op(rawValue: "forge.prs"))))
    }

    func testLimitsAreTheDesigns() {
        XCTAssertEqual(ProsperExtensionLimits.sessionsMaxRows, 2_000)
        XCTAssertEqual(ProsperExtensionLimits.sessionsMaxStringBytes, 4_096)
        XCTAssertEqual(ProsperExtensionLimits.questionTextMaxBytes, 8_192)
        XCTAssertEqual(ProsperExtensionLimits.questionsMaxPerSession, 200)
        XCTAssertEqual(ProsperExtensionLimits.prsMaxPerSession, 100)
        XCTAssertEqual(ProsperExtensionLimits.answerTextMaxBytes, 4000)
        XCTAssertEqual(ProsperExtensionLimits.terminalOutputChunkMaxBytes, 65_536)
        XCTAssertEqual(ProsperExtensionLimits.terminalBufferMaxBytes, 4_194_304)
        XCTAssertEqual(ProsperExtensionLimits.terminalSizeRange, 1...1_000)
        XCTAssertEqual(prosperExtensionProtocolVersion, 2)
    }

    // MARK: SessionRow

    func testSessionRowDecodesEveryDesignField() throws {
        let row = try JSONDecoder().decode(SessionRow.self, from: data(#"""
            {"name":"api","alias":"API","state":"working","state_reason":"tool","activity_epoch":1799999000,"agents":2,
             "cwd":"/Users/example/api","group":"work","harness":"Fix the build","shells":[{"pid":1}],
             "subagents":[{"state":"running"}],"meta":{"prs":{"open":[]}},"clients":1,"passive_clients":2,
             "cols":120,"rows":40,"host":"host-a"}
            """#))
        XCTAssertEqual(row, SessionRow(name: "api", alias: "API", state: "working", stateReason: "tool",
                                       activityEpoch: 1799999000, agents: 2, cwd: "/Users/example/api", group: "work",
                                       harness: "Fix the build", shells: .array([.object(["pid": .int(1)])]),
                                       subagents: .array([.object(["state": .string("running")])]),
                                       meta: .object(["prs": .object(["open": .array([])])]), clients: .int(1),
                                       passiveClients: .int(2), cols: 120, rows: 40, host: "host-a"))
        XCTAssertTrue(row.extra.isEmpty)
        XCTAssertEqual(SessionRow.knownKeys.count, 17)
    }

    /// #2670: a sessions.history row decodes its §4 fields, keeps every other key, and drops a never-exposed key at
    /// decode and encode; the revive args and result are `{name}`.
    func testHistoryRowDecodesItsFieldsAndDropsNeverExposedKeys() throws {
        let src = #"{"rows":[{"name":"api-old","title":"fix","cwd":"/Users/example/api","group":null,"harness":"claude","ended_at":1800000000,"end":"exit 0","pinned":false,"agent":{"kind":"claude"},"claude_session_id":"x","transcript_path":"/Users/example/t.jsonl"}]}"#
        let h = try JSONDecoder().decode(SessionsHistory.self, from: data(src))
        let row = try XCTUnwrap(h.rows.first)
        XCTAssertEqual(row.name, "api-old")
        XCTAssertEqual(row.harness, "claude")
        XCTAssertEqual(row.endedAt, 1_800_000_000)
        XCTAssertEqual(row.pinned, false)
        XCTAssertTrue(row.group == nil)
        XCTAssertEqual(row.extra["agent"], .object(["kind": .string("claude")]))
        XCTAssertTrue(row.extra["claude_session_id"] == nil && row.extra["transcript_path"] == nil)
        let made = HistoryRow(name: "a", extra: ["codex_session_id": .string("y"), "k": .int(1)])
        XCTAssertEqual(made.json, .object(["name": .string("a"), "k": .int(1)]))
        let again = try JSONDecoder().decode(SessionsHistory.self, from: JSONEncoder().encode(h))
        XCTAssertEqual(again, h)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(SessionName(name: "api-old")), as: UTF8.self), #"{"name":"api-old"}"#)
    }

    /// #2674: terminal.detach's args and result keep their wire names.
    func testTerminalDetachKeepsItsWireNames() throws {
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(TerminalStreamID(stream: "t3")), as: UTF8.self), #"{"stream":"t3"}"#)
        XCTAssertEqual(try JSONDecoder().decode(TerminalDetached.self, from: data(#"{"detached":true}"#)), TerminalDetached(detached: true))
    }

    /// #2675: files.close's args and result keep their wire names.
    func testFilesCloseKeepsItsWireNames() throws {
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(FileHandleID(handle: "f3")), as: UTF8.self), #"{"handle":"f3"}"#)
        XCTAssertEqual(try JSONDecoder().decode(FilesClosed.self, from: data(#"{"closed":true}"#)), FilesClosed(closed: true))
    }

    /// #2671: sessions.read's args and result, refs.list's (and refs.changed's) list and ledger.projects' rows keep the
    /// wire names the host sends.
    func testScrollbackRefsAndLedgerProjectsKeepTheirWireNames() throws {
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(SessionReadArgs(name: "api", recent: 500)), as: UTF8.self)
                           .contains(#""recent":500"#), true)
        let read = try JSONDecoder().decode(SessionScrollback.self, from: data(#"{"name":"api","text":"a\nb","truncated":true}"#))
        XCTAssertEqual(read, SessionScrollback(name: "api", text: "a\nb", truncated: true))
        let refs = try JSONDecoder().decode(RefsList.self, from: data(#"{"session":"api","refs":[{"kind":"file","value":"/Users/example/a.swift","defined":false,"count":2}]}"#))
        XCTAssertEqual(refs.refs.first, SessionRef(kind: "file", value: "/Users/example/a.swift", defined: false, count: 2))
        let projects = try JSONDecoder().decode(LedgerProjects.self, from: data(#"{"rows":[{"name":"api","paths":["/Users/example/api"]}]}"#))
        XCTAssertEqual(projects.rows.first, LedgerProject(name: "api", paths: ["/Users/example/api"]))
    }

    func testUnknownSessionRowFieldsSurviveARoundTrip() throws {
        let src = #"{"name":"api","state":"idle","future_key":{"a":[1,2.5,"x",null,true]},"version":"1.240.0","cwd":null,"agents":"many","meta":null}"#
        let row = try JSONDecoder().decode(SessionRow.self, from: data(src))
        XCTAssertEqual(row.extra["future_key"], .object(["a": .array([.int(1), .double(2.5), .string("x"), .null, .bool(true)])]))
        XCTAssertEqual(row.extra["version"], .string("1.240.0"))
        // A known key of another type or null stays as sent, in extra.
        XCTAssertTrue(row.cwd == nil)
        XCTAssertEqual(row.extra["cwd"], .null)
        XCTAssertTrue(row.agents == nil)
        XCTAssertEqual(row.extra["agents"], .string("many"))
        XCTAssertTrue(row.meta == nil)
        XCTAssertEqual(row.extra["meta"], .null)
        let again = try JSONDecoder().decode(SessionRow.self, from: JSONEncoder().encode(row))
        XCTAssertEqual(again, row)
        let original = try JSONDecoder().decode(JSONValue.self, from: data(src))
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(row)), original)
    }

    func testSessionRowNeverCarriesTranscriptPathOrSessionIDs() throws {
        let row = try JSONDecoder().decode(SessionRow.self, from: data(#"""
            {"name":"api","transcript_path":"/Users/example/.claude/projects/x.jsonl","claude_session_id":"abc",
             "codex_session_id":"def","kept":1}
            """#))
        XCTAssertEqual(Set(row.extra.keys), ["kept"])
        // Nor can a caller put one back through init or extra.
        var built = SessionRow(name: "api", extra: ["transcript_path": .string("/x"), "kept": .int(1)])
        XCTAssertEqual(Set(built.extra.keys), ["kept"])
        built.extra["claude_session_id"] = .string("abc")
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(built)) as? [String: Any])
        XCTAssertEqual(Set(out.keys), ["name", "kept"])
    }

    func testSessionRowWithoutANameIsRejected() {
        XCTAssertThrowsError(try JSONDecoder().decode(SessionRow.self, from: data(#"{"alias":"x"}"#)))
        XCTAssertThrowsError(try JSONDecoder().decode(SessionRow.self, from: data(#"[1]"#)))
    }

    // MARK: client

    func testCallSendsARequestAndReturnsTheTypedResult() async throws {
        let transport = MemoryTransport { req in
            XCTAssertEqual(req.op, .ccpoolStatus)
            XCTAssertEqual(req.args, .object([:]))
            return .success(id: req.id, result: .object(["running": .bool(false), "port": .int(0), "accounts": .array([])]))
        }
        let client = ProsperExtensionClient(transport: transport, makeID: { "id-1" })
        let status = try await client.ccpoolStatus()
        XCTAssertEqual(status, CCPoolStatus(running: false, port: 0, accounts: []))
        let sent = await transport.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.last, Request(id: "id-1", op: .ccpoolStatus))
        let rows = MemoryTransport { req in
            XCTAssertEqual(req.args, .object(["session": .string("api")]))
            return .success(id: req.id, result: .object(["session": .string("api"), "questions": .array([])]))
        }
        let q = try await ProsperExtensionClient(transport: rows).questionsList(session: "api")
        XCTAssertEqual(q, QuestionsList(session: "api", questions: []))
    }

    func testAFailedReplyThrowsItsTypedCode() async {
        for code in ErrorCode.allCases {
            let client = ProsperExtensionClient(transport: MemoryTransport { .failure(id: $0.id, code: code, message: "no") })
            do {
                _ = try await client.sessionsList()
                XCTFail("no throw for \(code)")
            } catch {
                XCTAssertEqual(error as? ProsperExtensionError, .host(ReplyError(code: code, message: "no")))
            }
        }
        // A code this kit does not know: typed as failed, the raw string kept for the caller's log.
        let newer = MemoryTransport.raw { bytes in
            guard case .request(let r) = try Envelope.decode(bytes) else { throw ProsperExtensionError.notAReply }
            return Data(#"{"id":"\#(r.id)","ok":false,"error":{"code":"quota_exceeded","message":"later"}}"#.utf8)
        }
        do { _ = try await ProsperExtensionClient(transport: newer).sessionsList(); XCTFail("no throw") } catch {
            guard case .host(let e)? = error as? ProsperExtensionError else { return XCTFail("\(error)") }
            XCTAssertEqual(e.code, .failed)
            XCTAssertEqual(e.rawCode, "quota_exceeded")
            XCTAssertEqual(e.message, "later")
        }
    }

    func testAReplyToAnotherRequestOrNoReplyIsRefused() async {
        let other = ProsperExtensionClient(transport: MemoryTransport { _ in .success(id: "someone-else", result: .null) },
                                           makeID: { "mine" })
        do { _ = try await other.call(.sessionsList); XCTFail("accepted") } catch {
            XCTAssertEqual(error as? ProsperExtensionError, .replyIDMismatch(expected: "mine", received: "someone-else"))
        }
        let raw = MemoryTransport.raw { _ in Data(#"{"v":2,"event":"sessions.changed","seq":1,"data":{}}"#.utf8) }
        do { _ = try await ProsperExtensionClient(transport: raw).call(.sessionsList); XCTFail("accepted") } catch {
            XCTAssertEqual(error as? ProsperExtensionError, .notAReply)
        }
        let v1 = MemoryTransport.raw { _ in Data(#"{"v":1,"id":"x","ok":true}"#.utf8) }
        do { _ = try await ProsperExtensionClient(transport: v1).call(.sessionsList); XCTFail("accepted") } catch {
            XCTAssertEqual(error as? ProsperExtensionError, .envelope(.unsupportedVersion(1)))
        }
        let wrongShape = MemoryTransport { .success(id: $0.id, result: .string("not a status")) }
        do { _ = try await ProsperExtensionClient(transport: wrongShape).ccpoolStatus(); XCTFail("accepted") } catch {
            guard case .badResult? = error as? ProsperExtensionError else { return XCTFail("\(error)") }
        }
    }

    func testSubscribeDeliversEachEventToItsOwnStream() async throws {
        let transport = MemoryTransport { .success(id: $0.id, result: .object([:])) }
        let client = ProsperExtensionClient(transport: transport)
        let streams = try await client.subscribe([.sessionsChanged, .ccpoolChanged])
        let sent = await transport.sent
        XCTAssertEqual(sent.last?.op, .subscribe)
        XCTAssertEqual(sent.last?.args, .object(["events": .array([.string("sessions.changed"), .string("ccpool.changed")])]))
        XCTAssertEqual(Set(streams.keys), [.sessionsChanged, .ccpoolChanged])

        transport.push(Push(event: .ccpoolChanged, seq: 1, data: .object(["running": .bool(true), "port": .int(1), "accounts": .array([])])))
        transport.push(Push(event: .prsChanged, seq: 2, data: .null))   // not subscribed: dropped
        transport.push(Push(event: .sessionsChanged, seq: 3, data: .object(["rows": .array([.object(["name": .string("api")])])])))
        transport.finish()

        let sessions = try await collect(try XCTUnwrap(streams[.sessionsChanged]))
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(try sessions.first?.decodeData(SessionsList.self).rows.first?.name, "api")
        let pool = try await collect(try XCTUnwrap(streams[.ccpoolChanged]))
        XCTAssertEqual(pool.count, 1)
        XCTAssertEqual(try pool.first?.decodeData(CCPoolStatus.self).running, true)
        let dropped = await client.droppedPushes
        XCTAssertEqual(dropped, 1)
        // The pushes 1, 2, 3 are one run on the connection, the dropped one included: no gap.
        let gaps = try await collect(client.gaps)
        XCTAssertEqual(gaps, [])
    }

    func testRefusedSubscribeOpensNoStream() async throws {
        let transport = MemoryTransport { .failure(id: $0.id, code: .notGranted, message: "feed.ledger") }
        let client = ProsperExtensionClient(transport: transport)
        do { _ = try await client.subscribe([.ledgerChanged]); XCTFail("subscribed") } catch {
            XCTAssertEqual(error as? ProsperExtensionError, .host(ReplyError(code: .notGranted, message: "feed.ledger")))
        }
        transport.push(Push(event: .ledgerChanged, seq: 1, data: .null))
        await client.route(try Envelope.push(Push(event: .ledgerChanged, seq: 2, data: .null)).encoded())
        let dropped = await client.droppedPushes
        XCTAssertEqual(dropped, 1)
        // Bytes that are no push envelope are dropped and counted too.
        await client.route(Data("not json".utf8))
        await client.route(try Envelope.reply(.success(id: "x", result: .null)).encoded())
        let droppedAfter = await client.droppedPushes
        XCTAssertEqual(droppedAfter, 3)
    }

    /// One counter per connection: a break shows across kinds, a push nobody streams still counts, and the gap names
    /// the kind of the push that showed it.
    func testASeqGapIsReportedPerConnectionAndThePushStillArrives() async throws {
        let transport = MemoryTransport { .success(id: $0.id, result: .null) }
        let client = ProsperExtensionClient(transport: transport)
        let streams = try await client.subscribe([.sessionsChanged, .prsChanged])
        let order: [(Event, Int)] = [(.sessionsChanged, 1), (.prsChanged, 2), (.ledgerChanged, 3), (.sessionsChanged, 4),
                                     (.prsChanged, 6), (.sessionsChanged, 7), (.sessionsChanged, 1)]
        for (event, seq) in order {
            transport.push(Push(event: event, seq: seq, data: .null))
        }
        transport.finish()
        let delivered = try await collect(try XCTUnwrap(streams[.sessionsChanged]))
        XCTAssertEqual(delivered.map(\.seq), [1, 4, 7, 1])
        let prs = try await collect(try XCTUnwrap(streams[.prsChanged]))
        XCTAssertEqual(prs.map(\.seq), [2, 6])
        let gaps = try await collect(client.gaps)
        XCTAssertEqual(gaps, [SequenceGap(event: .prsChanged, expected: 5, received: 6),
                              SequenceGap(event: .sessionsChanged, expected: 8, received: 1)])
        let dropped = await client.droppedPushes
        XCTAssertEqual(dropped, 1)
    }

    func testASeqAtTheTopOfTheRangeDoesNotOverflow() async throws {
        let transport = MemoryTransport { .success(id: $0.id, result: .null) }
        let client = ProsperExtensionClient(transport: transport)
        let streams = try await client.subscribe([.sessionsChanged])
        transport.push(Push(event: .sessionsChanged, seq: Int.max, data: .null))
        transport.push(Push(event: .sessionsChanged, seq: 0, data: .null))
        transport.finish()
        let seqs = try await collect(try XCTUnwrap(streams[.sessionsChanged])).map(\.seq)
        XCTAssertEqual(seqs, [Int.max, 0])
        let gaps = try await collect(client.gaps)
        XCTAssertEqual(gaps, [])
    }

    func testResubscribingKeepsTheConnectionsSeqCountAndEndsTheOldStream() async throws {
        let transport = MemoryTransport { .success(id: $0.id, result: .null) }
        let client = ProsperExtensionClient(transport: transport)
        let first = try await client.subscribe([.sessionsChanged])
        await client.route(try Envelope.push(Push(event: .sessionsChanged, seq: 9, data: .null)).encoded())
        let second = try await client.subscribe([.sessionsChanged])
        let firstSeqs = try await collect(try XCTUnwrap(first[.sessionsChanged])).map(\.seq)
        XCTAssertEqual(firstSeqs, [9])
        // The count runs on from 9: 11 is a break (10 was lost), 12 is not.
        await client.route(try Envelope.push(Push(event: .sessionsChanged, seq: 11, data: .null)).encoded())
        await client.route(try Envelope.push(Push(event: .sessionsChanged, seq: 12, data: .null)).encoded())
        await client.close()
        let secondSeqs = try await collect(try XCTUnwrap(second[.sessionsChanged])).map(\.seq)
        XCTAssertEqual(secondSeqs, [11, 12])
        let gaps = try await collect(client.gaps)
        XCTAssertEqual(gaps, [SequenceGap(event: .sessionsChanged, expected: 10, received: 11)])
    }

    func testCloseEndsEveryStream() async throws {
        let transport = MemoryTransport { .success(id: $0.id, result: .null) }
        let client = ProsperExtensionClient(transport: transport)
        let streams = try await client.subscribe([.sessionsChanged, .ccpoolChanged])
        await client.close()
        for s in streams.values { let n = try await collect(s).count; XCTAssertEqual(n, 0) }
        transport.finish()
    }

    // MARK: #2672 typed wrappers and ProsperTerminalStream

    private func json(_ s: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data(s)) }

    /// #2672: each new wrapper sends its op with the keys the host handler reads, and decodes the host's reply shape
    /// (captured from ExtensionActions, ExtensionLedger, ExtensionHelperSupervisor and ExtensionTerminalStreams).
    @available(*, deprecated, message: "calls sessionsStart with its deprecated host (#3607)")
    func testEachWrapperSendsTheHostsArgsAndDecodesItsReply() async throws {
        let replies: [String: String] = [
            "ledger.questions": #"{"questions":[{"id":"q1","project":"api","text":"Ship it?","body":"details","asked_at":"2026-12-01T10:00:00Z","state":"open","session":"api"}]}"#,
            "questions.answer": #"{"delivered":true}"#,
            "sessions.start": #"{"name":"api-2"}"#,
            "sessions.stop": #"{"stopped":true}"#,
            "helper.send": #"{"sent":true}"#,
            "terminal.attach": #"{"stream":"t1","cols":80,"rows":24}"#,
            "terminal.ack": #"{"stream":"t1","unacked":7}"#,
            "terminal.input": #"{"stream":"t1","written":0,"dropped":true}"#,
            "terminal.focus": #"{"stream":"t1","focused":true}"#,
            "terminal.resize": #"{"stream":"t1","cols":100,"rows":30}"#,
        ]
        var parsed: [String: JSONValue] = [:]
        for (k, v) in replies { parsed[k] = try json(v) }
        let table = parsed
        let transport = MemoryTransport { req in
            guard let r = table[req.op.rawValue] else { return .failure(id: req.id, code: .unsupported, message: "no") }
            return .success(id: req.id, result: r)
        }
        let client = ProsperExtensionClient(transport: transport)

        let ledger = try await client.ledgerQuestions()
        XCTAssertEqual(ledger.questions, [LedgerQuestion(id: "q1", project: "api", text: "Ship it?", body: "details",
                                                         askedAt: "2026-12-01T10:00:00Z", state: "open", session: "api")])
        _ = try await client.ledgerQuestions(project: "api", state: "open")
        let answered = try await client.questionsAnswer(session: "api", qid: "q7", text: "yes")
        XCTAssertEqual(answered, AnswerDelivered(delivered: true))
        let started = try await client.sessionsStart(name: "api", cwd: "/Users/example/api", harness: "claude")
        XCTAssertEqual(started, SessionName(name: "api-2"))
        _ = try await client.sessionsStart(name: "api-qa", cwd: "/Users/example/api", harness: "shell", group: "qa",
                                           host: "mini")
        let stopped = try await client.sessionsStop(name: "api")
        XCTAssertEqual(stopped, SessionStopped(stopped: true))
        let sent = try await client.helperSend(.object(["ping": .int(1)]))
        XCTAssertEqual(sent, HelperSent(sent: true))
        let attached = try await client.terminalAttach(session: "api", cols: 80, rows: 24, mode: .active)
        XCTAssertEqual(attached, TerminalSize(stream: "t1", cols: 80, rows: 24))
        let acked = try await client.terminalAck(stream: "t1", bytes: 5)
        XCTAssertEqual(acked, TerminalAcked(stream: "t1", unacked: 7))
        let written = try await client.terminalInput(stream: "t1", bytes: Data("ls\r".utf8))
        XCTAssertEqual(written, TerminalWritten(stream: "t1", written: 0, dropped: true))
        let focused = try await client.terminalFocus(stream: "t1", focused: true)
        XCTAssertEqual(focused, TerminalFocus(stream: "t1", focused: true))
        let resized = try await client.terminalResize(stream: "t1", cols: 100, rows: 30)
        XCTAssertEqual(resized, TerminalSize(stream: "t1", cols: 100, rows: 30))

        let requests = await transport.sent
        let got = requests.map { "\($0.op.rawValue) \(String(decoding: try! WireCoder.encode($0.args), as: UTF8.self))" }
        XCTAssertEqual(got, [
            #"ledger.questions {}"#,
            #"ledger.questions {"project":"api","state":"open"}"#,
            #"questions.answer {"qid":"q7","session":"api","text":"yes"}"#,
            #"sessions.start {"cwd":"/Users/example/api","harness":"claude","name":"api"}"#,
            #"sessions.start {"cwd":"/Users/example/api","group":"qa","harness":"shell","host":"mini","name":"api-qa"}"#,
            #"sessions.stop {"name":"api"}"#,
            #"helper.send {"message":{"ping":1}}"#,
            #"terminal.attach {"cols":80,"mode":"active","rows":24,"session":"api"}"#,
            #"terminal.ack {"bytes":5,"stream":"t1"}"#,
            #"terminal.input {"data":"bHMN","stream":"t1"}"#,
            #"terminal.focus {"focused":true,"stream":"t1"}"#,
            #"terminal.resize {"cols":100,"rows":30,"stream":"t1"}"#,
        ])
        // A host before #2671 sends no body: still a row.
        let old = try WireCoder.typed(LedgerQuestion.self, from: try json(#"{"id":"q2","project":"p","text":"t","asked_at":"x","state":"open"}"#))
        XCTAssertTrue(old.body == nil && old.session == nil)
    }

    /// The first `n` elements of `stream`, failing (never hanging) after `seconds`.
    private func first<T: Sendable>(_ n: Int, of stream: AsyncStream<T>, seconds: Double = 5,
                                    file: StaticString = #filePath, line: UInt = #line) async -> [T] {
        let out = await withTaskGroup(of: [T]?.self) { group -> [T]? in
            group.addTask {
                var all: [T] = []
                for await x in stream {
                    all.append(x)
                    if all.count == n { break }
                }
                return all
            }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let out else {
            XCTFail("no \(n) elements within \(seconds) s", file: file, line: line)
            return []
        }
        return out
    }

    /// Polls `cond` under a deadline.
    private func until(_ seconds: Double = 5, _ cond: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await cond() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    /// A client box the transport's handler reads (the client is made after the transport).
    private final class ClientBox: @unchecked Sendable {
        private let lock = NSLock()
        private var c: ProsperExtensionClient?
        var client: ProsperExtensionClient? { get { lock.withLock { c } } set { lock.withLock { c = newValue } } }

        /// Two counts the handler records for the test to read after.
        final class Counts: @unchecked Sendable {
            private let lock = NSLock()
            private var v: [Int] = []
            func set(_ a: Int, _ b: Int) { lock.withLock { v = [a, b] } }
            var value: [Int] { lock.withLock { v } }
        }
    }

    /// The transport the handler pushes through (made after the handler).
    private final class TransportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var t: MemoryTransport?
        var transport: MemoryTransport? { get { lock.withLock { t } } set { lock.withLock { t = newValue } } }
    }

    private func output(_ stream: String, _ seq: Int, _ bytes: Data) -> Push {
        Push(event: .terminalOutput, seq: seq,
             data: .object(["stream": .string(stream), "seq": .int(seq), "data": .string(bytes.base64EncodedString())]))
    }

    /// #2672: the stream gets output the host pushed before the attach reply (held for it), every chunk in order,
    /// acks at the cadence (once ackEvery bytes are unacknowledged, all of them, one ack), passes resync on, forwards
    /// input, focus and resize with its id, and detach sends terminal.detach and ends the updates.
    func testTerminalStreamTakesEarlyOutputAcksAtTheCadenceAndDetaches() async throws {
        let box = ClientBox()
        let transportBox = TransportBox()
        let transport = MemoryTransport.raw { bytes in
            guard case .request(let r) = try Envelope.decode(bytes) else { throw ProsperExtensionError.notAReply }
            let result: JSONValue
            switch r.op {
            case .terminalAttach:
                // the dch redraw goes out before the reply (ExtensionTerminalStreams start pumps before attach answers)
                transportBox.transport?.push(Push(event: .terminalOutput, seq: 1, data: .object([
                    "stream": .string("t1"), "seq": .int(1), "data": .string(Data("hello".utf8).base64EncodedString())])))
                var held = false
                let end = Date().addingTimeInterval(5)
                while !held, Date() < end {
                    held = await (box.client?.heldCount ?? 0) == 1
                    if !held { try? await Task.sleep(nanoseconds: 2_000_000) }
                }
                result = .object(["stream": .string("t1"), "cols": .int(80), "rows": .int(24)])
            case .terminalAck: result = .object(["stream": .string("t1"), "unacked": .int(0)])
            case .terminalDetach: result = .object(["detached": .bool(true)])
            case .terminalResize: result = .object(["stream": .string("t1"), "cols": .int(120), "rows": .int(40)])
            case .terminalInput: result = .object(["stream": .string("t1"), "written": .int(2)])
            case .terminalFocus: result = .object(["stream": .string("t1"), "focused": .bool(false)])
            default: return try Envelope.reply(.failure(id: r.id, code: .unsupported, message: "no")).encoded()
            }
            return try Envelope.reply(.success(id: r.id, result: result)).encoded()
        }
        transportBox.transport = transport
        let client = ProsperExtensionClient(transport: transport)
        box.client = client
        let stream = try await ProsperTerminalStream.attach(client: client, session: "api", cols: 80, rows: 24)
        XCTAssertEqual(stream.id, "t1")
        let chunk = Data(repeating: 0x41, count: ProsperExtensionLimits.terminalOutputChunkMaxBytes)
        for seq in 2...4 { transport.push(output("t1", seq, chunk)) }
        let noAckYet = await until(0.3) { await transport.sent.contains { $0.op == .terminalAck } }
        XCTAssertFalse(noAckYet, "under ackEvery: no ack")
        transport.push(output("t1", 5, chunk))   // 5 + 4 x 64 KiB: past a quarter of the credit
        transport.push(Push(event: .terminalResync, seq: 6, data: .object(["stream": .string("t1")])))
        transport.push(output("other", 7, Data("x".utf8)))   // another stream's: not this one's
        let got = await first(6, of: stream.updates)
        XCTAssertEqual(got.first, .output(Data("hello".utf8)), "the output pushed before the reply")
        XCTAssertEqual(got.count, 6)
        XCTAssertEqual(got.last, .resync)
        let acks = await transport.sent.filter { $0.op == .terminalAck }
        XCTAssertEqual(acks.count, 1)
        XCTAssertEqual(acks.last?.args, .object(["stream": .string("t1"), "bytes": .int(5 + 4 * chunk.count)]))
        let pending = await stream.unacked
        XCTAssertEqual(pending, 0)

        try await stream.input(Data("ls".utf8))
        try await stream.focus(false)
        try await stream.resize(cols: 120, rows: 40)
        let cols = await stream.cols, rows = await stream.rows
        XCTAssertEqual([cols, rows], [120, 40])
        try await stream.detach()
        let ended = await stream.ended
        XCTAssertTrue(ended)
        let tail = await transport.sent.suffix(4).map { "\($0.op.rawValue) \($0.args["stream"]?.stringValue ?? "-")" }
        XCTAssertEqual(tail, ["terminal.input t1", "terminal.focus t1", "terminal.resize t1", "terminal.detach t1"])
        let input = await transport.sent.first { $0.op == .terminalInput }
        XCTAssertEqual(input?.args["data"], .string(Data("ls".utf8).base64EncodedString()))
        transport.finish()
    }

    /// #2672: an ack the host answers not_found (the session's client exited) ends the stream; a detach the host
    /// refuses still ends it here and throws.
    func testTerminalStreamEndsOnANotFoundAckAndOnARefusedDetach() async throws {
        let transport = MemoryTransport { req in
            switch req.op {
            case .terminalAttach: return .success(id: req.id, result: .object(["stream": .string(req.args["session"]?.stringValue ?? ""),
                                                                              "cols": .int(80), "rows": .int(24)]))
            default: return .failure(id: req.id, code: .notFound, message: "no such terminal stream")
            }
        }
        let client = ProsperExtensionClient(transport: transport)
        let gone = try await ProsperTerminalStream.attach(client: client, session: "api", cols: 80, rows: 24)
        let big = Data(repeating: 0x42, count: ProsperTerminalStream.ackEvery)
        transport.push(output("api", 1, big))
        let all = await first(2, of: gone.updates)
        XCTAssertEqual(all, [.output(big)], "one chunk, then the end")
        let ended = await gone.ended
        XCTAssertTrue(ended)
        let detachedBefore = await transport.sent.contains { $0.op == .terminalDetach }
        XCTAssertFalse(detachedBefore)

        let refused = try await ProsperTerminalStream.attach(client: client, session: "api-qa", cols: 80, rows: 24)
        do { try await refused.detach(); XCTFail("not_found is thrown") } catch {
            guard case .host(let e)? = error as? ProsperExtensionError else { return XCTFail("\(error)") }
            XCTAssertEqual(e.code, .notFound)
        }
        let refusedEnded = await refused.ended
        XCTAssertTrue(refusedEnded)
        let rest = await first(1, of: refused.updates, seconds: 1)
        XCTAssertEqual(rest.count, 0)
        transport.finish()
    }

    /// #2672: while an attach is in flight, pushes of an unknown stream are held up to heldMax and the rest dropped;
    /// with no attach in flight they are not held, and what no attach claimed is dropped when the last one answers.
    func testHeldTerminalPushesAreBoundedAndOnlyWhileAnAttachIsInFlight() async throws {
        let box = ClientBox()
        let transportBox = TransportBox()
        let atReply = ClientBox.Counts()
        let over = ProsperExtensionClient.heldMax + 3
        let transport = MemoryTransport.raw { bytes in
            guard case .request(let r) = try Envelope.decode(bytes) else { throw ProsperExtensionError.notAReply }
            for seq in 1...over { transportBox.transport?.push(Push(event: .terminalResync, seq: seq,
                                                                  data: .object(["stream": .string("ghost")]))) }
            let end = Date().addingTimeInterval(5)
            while Date() < end {
                let held = await box.client?.heldCount ?? 0, dropped = await box.client?.droppedPushes ?? 0
                atReply.set(held, dropped)
                if held + dropped == over { break }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            return try Envelope.reply(.success(id: r.id, result: .object(["stream": .string("t9"), "cols": .int(1), "rows": .int(1)]))).encoded()
        }
        transportBox.transport = transport
        let client = ProsperExtensionClient(transport: transport)
        box.client = client
        _ = try await client.openTerminal(session: "api", cols: 1, rows: 1)
        XCTAssertEqual(atReply.value, [ProsperExtensionClient.heldMax, 3], "heldMax held while the attach ran, the rest dropped")
        var dropped = await client.droppedPushes
        XCTAssertEqual(dropped, over, "what no attach claimed is dropped when the attach answered")
        let left = await client.heldCount
        XCTAssertEqual(left, 0)
        // no attach in flight: an unknown stream's push is not held
        transport.push(Push(event: .terminalResync, seq: over + 1, data: .object(["stream": .string("ghost")])))
        let one = await until { await client.droppedPushes == over + 1 }
        XCTAssertTrue(one)
        let none = await client.heldCount
        XCTAssertEqual(none, 0)
        dropped = await client.droppedPushes
        XCTAssertEqual(dropped, over + 1)
        transport.finish()
    }

    /// Every element until the stream ends, failing (never hanging) after `seconds`. The reader is a group child, so
    /// cancelAll reaches it and an AsyncStream iterator returns nil on cancellation.
    private func collect<T: Sendable>(_ stream: AsyncStream<T>, seconds: Double = 5,
                                      file: StaticString = #filePath, line: UInt = #line) async throws -> [T] {
        let out = await withTaskGroup(of: [T]?.self) { group -> [T]? in
            group.addTask { var all: [T] = []; for await x in stream { all.append(x) }; return all }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let out else {
            XCTFail("stream did not end within \(seconds) s", file: file, line: line)
            return []
        }
        return out
    }
}

/// An in-memory transport: a handler answers each request; `push` feeds the push stream.
private final class MemoryTransport: ProsperExtensionTransport, Sendable {
    private let handler: @Sendable (Data) async throws -> Data
    private let recorder: Recorder
    let pushes: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    actor Recorder {
        var sent: [Request] = []
        func add(_ r: Request) { sent.append(r) }
    }

    /// Two parameters, so a bare trailing closure always means `init(_ reply:)`.
    private init(handler raw: @escaping @Sendable (Data) async throws -> Data, recording: Recorder) {
        recorder = recording
        handler = { bytes in
            if case .request(let r)? = try? Envelope.decode(bytes) { await recording.add(r) }
            return try await raw(bytes)
        }
        (pushes, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
    }

    /// Answers with these bytes, whatever they are.
    static func raw(_ raw: @escaping @Sendable (Data) async throws -> Data) -> MemoryTransport {
        MemoryTransport(handler: raw, recording: Recorder())
    }

    /// Answers each decoded request with `reply`.
    convenience init(_ reply: @escaping @Sendable (Request) -> Reply) {
        self.init(handler: { bytes in
            guard case .request(let r) = try Envelope.decode(bytes) else { throw ProsperExtensionError.notAReply }
            return try Envelope.reply(reply(r)).encoded()
        }, recording: Recorder())
    }

    var sent: [Request] { get async { await recorder.sent } }

    func send(_ envelope: Data) async throws -> Data { try await handler(envelope) }
    func push(_ p: Push) { continuation.yield(try! Envelope.push(p).encoded()) }
    func finish() { continuation.finish() }
}
