import Foundation
import XCTest
@testable import ProsperApp
import ProsperDCH
import ProsperEngineKernel

/// #2726: `TranscriptReader.entries(session:tail:)`, a session's last transcript entries as a host gets them. A fake dch
/// whose `--ls-json` rows point at fixture transcripts in a temp dir; no real dch, no real transcript.
final class TranscriptReaderTargetTests: XCTestCase {
    /// The fixture's session id (dch's `claude_session_id`; the file is `<id>.jsonl`).
    private static let sid = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    private static let longSid = "1a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    private static let goneSid = "2a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"

    /// The main conversation, a subagent's line between, a bookkeeping line and a failed tool result.
    private static let lines: [String] = [
        #"{"type":"user","sessionId":"S","message":{"role":"user","content":"first prompt"}}"#,
        #"{"type":"assistant","message":{"content":[{"type":"text","text":"reply one"},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#,
        #"{"type":"user","isSidechain":true,"agentId":"ag","message":{"role":"user","content":"subagent prompt"}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"boom","is_error":true}]}}"#,
        #"{"type":"file-history-snapshot"}"#,
        #"{"type":"assistant","message":{"content":"last reply"}}"#,
    ]

    /// Where each line starts (its entries' `at`).
    private static var starts: [UInt64] {
        var at: UInt64 = 0, out: [UInt64] = []
        for l in lines { out.append(at); at += UInt64(l.utf8.count + 1) }
        return out
    }

    private struct Fake {
        let reader: TranscriptReader
        let sockets: String
        let log: URL
        let transcript: URL
        func row(_ name: String) -> SessionRow {
            SessionRow(AgentSession(key: AgentSessionKey(dir: sockets, name: name), alias: "", activity: 0, state: .blocked, agents: 1))
        }
        var calls: [String] {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
    }

    /// A fake dch: `--ls-json` logs its argv and socket dir and prints rows for `api` (the fixture), `api-long` (one
    /// 3,000-character reply), `api-qa` (no transcript path: dch mapped none), `api-gone` (a path with no file) and
    /// `api-many` (`many` lines of "m<i>"); anything else prints nothing.
    private func fake(many: Int = 0) throws -> Fake {
        let dir = tempDir()
        let projects = dir.appendingPathComponent("projects/p", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let transcript = projects.appendingPathComponent("\(Self.sid).jsonl")
        try Data((Self.lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
        let long = projects.appendingPathComponent("\(Self.longSid).jsonl")
        let say = #"{"type":"assistant","message":{"content":"\#(String(repeating: "x", count: 3_000))"}}"#
        try Data((say + "\n").utf8).write(to: long)
        let manySid = "3a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
        let manyFile = projects.appendingPathComponent("\(manySid).jsonl")
        let manyLines = (0..<many).map { #"{"type":"assistant","message":{"content":"m\#($0)"}}"# }
        try Data((manyLines.joined(separator: "\n") + "\n").utf8).write(to: manyFile)
        let gone = projects.appendingPathComponent("\(Self.goneSid).jsonl")
        let rows = """
        [{"name":"api","claude_session_id":"\(Self.sid)","transcript_path":"\(transcript.path)"},
         {"name":"api-long","claude_session_id":"\(Self.longSid)","transcript_path":"\(long.path)"},
         {"name":"api-many","claude_session_id":"\(manySid)","transcript_path":"\(manyFile.path)"},
         {"name":"api-qa","claude_session_id":null,"transcript_path":null},
         {"name":"api-gone","claude_session_id":"\(Self.goneSid)","transcript_path":"\(gone.path)"}]
        """
        try Data(rows.utf8).write(to: dir.appendingPathComponent("rows.json"))
        let log = dir.appendingPathComponent("calls.log")
        try Data().write(to: log)
        let script = """
        #!/bin/sh
        echo "$*|sock=$DCH_SOCKET_DIR" >> '\(log.path)'
        if [ "$1" = "--ls-json" ]; then /bin/cat '\(dir.path)/rows.json'; fi
        exit 0
        """
        let dch = dir.appendingPathComponent("dch")
        try Data(script.utf8).write(to: dch)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dch.path)
        let sockets = dir.appendingPathComponent("sockets").path
        return Fake(reader: TranscriptReader(backend: DchBackend(path: dch.path)), sockets: sockets, log: log, transcript: transcript)
    }

    /// The fixture's main-thread entries, oldest first: the prompt, the reply's text and its tool call (one line, one
    /// `at`), the failed result; the subagent's line and the bookkeeping line give none.
    private var expected: [TranscriptEntry] {
        let s = Self.starts
        return [
            TranscriptEntry(at: s.first ?? 0, kind: "user", text: "first prompt", error: false),
            TranscriptEntry(at: s.dropFirst(1).first ?? 0, kind: "assistant", text: "reply one", error: false),
            TranscriptEntry(at: s.dropFirst(1).first ?? 0, kind: "tool_use", text: "Bash", error: false),
            TranscriptEntry(at: s.dropFirst(3).first ?? 0, kind: "tool_result", text: "boom", error: true),
            TranscriptEntry(at: s.last ?? 0, kind: "assistant", text: "last reply", error: false),
        ]
    }

    /// entries() runs one `dch --ls-json` in the row's socket dir and gives the transcript's main-thread entries in
    /// order: when, kind, text and error.
    func testEntriesGiveTheMainThreadInOrder() throws {
        let f = try fake()
        let got = try XCTUnwrap(f.reader.entries(session: f.row("api"), tail: 50))
        XCTAssertEqual(got, expected)
        XCTAssertEqual(f.calls, ["--ls-json|sock=\(f.sockets)"], "one list in the row's dir, nothing else run")
    }

    /// #3605: a list that nests deeper than 64 levels is no answer, as a broken one.
    func testEntriesAreUnknownWhenTheListNestsTooDeep() throws {
        let f = try fake()
        let file = f.log.deletingLastPathComponent().appendingPathComponent("rows.json")
        let rows = try String(contentsOf: file, encoding: .utf8)
        func nest(_ n: Int) throws {
            let deep = String(repeating: "[", count: n - 3) + String(repeating: "]", count: n - 3)
            try Data(rows.replacing(#"{"name":"api","#, with: #"{"name":"api","meta":{"other":\#(deep)},"#).utf8).write(to: file)
        }
        try nest(64)
        XCTAssertEqual(f.reader.entries(session: f.row("api"), tail: 50), expected)
        try nest(65)
        XCTAssertTrue(f.reader.entries(session: f.row("api"), tail: 50) == nil)
        XCTAssertEqual(f.calls.count, 2)
    }

    /// A subagent's (sidechain) line is left out, as ctl sessions.transcript leaves it out.
    func testEntriesLeaveOutASidechainLine() throws {
        let f = try fake()
        let got = try XCTUnwrap(f.reader.entries(session: f.row("api"), tail: 50))
        XCTAssertFalse(got.contains { $0.text == "subagent prompt" }, "the subagent's prompt")
        XCTAssertFalse(got.contains { $0.at == Self.starts.dropFirst(2).first }, "nothing from the subagent's line")
        XCTAssertEqual(got.count, 5)
    }

    /// `tail` is clamped to 1...maxTail (ctl's limit bounds): 2 gives the last two, 0 and below give the last one, a
    /// huge tail gives at most 200; an entry's text is cut to 2,000 characters.
    func testTailIsClampedToTheCtlBounds() throws {
        let f = try fake(many: 250)
        XCTAssertEqual(f.reader.entries(session: f.row("api"), tail: 2), Array(expected.suffix(2)))
        XCTAssertEqual(f.reader.entries(session: f.row("api"), tail: 0), Array(expected.suffix(1)), "0: one")
        XCTAssertEqual(f.reader.entries(session: f.row("api"), tail: -5), Array(expected.suffix(1)), "below 0: one")
        let many = try XCTUnwrap(f.reader.entries(session: f.row("api-many"), tail: .max))
        XCTAssertEqual(many.count, TranscriptReader.maxTail, "at most maxTail")
        XCTAssertEqual(many.last?.text, "m249", "the newest")
        XCTAssertEqual(many.first?.text, "m50", "the 200 newest, oldest first")
        XCTAssertEqual(f.reader.entries(session: f.row("api-many"), tail: TranscriptReader.maxTail - 1)?.count, TranscriptReader.maxTail - 1)
        let long = try XCTUnwrap(f.reader.entries(session: f.row("api-long"), tail: 5))
        XCTAssertEqual(long.map { $0.text?.count }, [TranscriptReader.entryChars])
    }

    /// nil when unknown: a row with no transcript path (dch mapped none), a session dch does not list.
    func testEntriesAreNilWithNoTranscriptPath() throws {
        let f = try fake()
        XCTAssertTrue(f.reader.entries(session: f.row("api-qa"), tail: 10) == nil, "no transcript_path")
        XCTAssertTrue(f.reader.entries(session: f.row("ghost"), tail: 10) == nil, "not listed")
    }

    /// nil when the transcript dch names is not there.
    func testEntriesAreNilForAMissingFile() throws {
        let f = try fake()
        XCTAssertTrue(f.reader.entries(session: f.row("api-gone"), tail: 10) == nil, "no file")
    }

    /// The engine's read is ctl sessions.transcript's tail: the same bounds, and the same entries for the same file.
    @MainActor
    func testEntriesMatchCtlSessionsTranscript() throws {
        XCTAssertEqual(TranscriptReader.maxTail, ControlSessionsRead.maxLimit)
        XCTAssertEqual(TranscriptReader.entryChars, ControlSessionsRead.entryChars)
        XCTAssertEqual(TranscriptReader.maxChars, ControlSessionsRead.transcriptMaxChars)
        XCTAssertEqual(TranscriptReader.pageBytes, ControlSessionsRead.transcriptPage)
        XCTAssertEqual(TranscriptReader.chunkBytes, ControlSessionsRead.transcriptChunk)
        let f = try fake()
        guard case .success(.object(let o)) = ControlSessionsRead.readTranscript(path: f.transcript.path, since: nil, limit: 50),
              case .array(let rows)? = o["entries"] else { return XCTFail("ctl's read") }
        let ctl = rows.compactMap { r -> TranscriptEntry? in
            guard case .object(let e) = r, case .number(let at)? = e["at"], case .string(let kind)? = e["kind"] else { return nil }
            var text: String?
            if case .string(let t)? = e["text"] { text = t }
            return TranscriptEntry(at: UInt64(at), kind: kind, text: text, error: e["error"] == .bool(true))
        }
        XCTAssertEqual(f.reader.entries(session: f.row("api"), tail: 50), ctl)
    }

    /// #2727: ctl's tail is `readPage`: the same entries as `read`, `next` the end of the last line plus one (the file's
    /// size here), `.missing` for no file and `.cancelled` when the check says so, asked before the read and per line.
    func testReadPageGivesTheTailNextAndTheCancelAndMissingOutcomes() throws {
        let f = try fake()
        let size = UInt64((try? Data(contentsOf: f.transcript).count) ?? 0)
        let all = TranscriptReader.read(path: f.transcript.path, tail: 50) ?? []
        XCTAssertFalse(all.isEmpty)
        XCTAssertTrue(TranscriptReader.readPage(path: f.transcript.path, tail: 50, isCancelled: { false })
                      == .page(all, next: size), "the same entries and next = the file's end")
        XCTAssertTrue(TranscriptReader.readPage(path: f.transcript.path + ".x", tail: 50, isCancelled: { false }) == .missing)
        XCTAssertTrue(TranscriptReader.readPage(path: f.transcript.path, tail: 50, isCancelled: { true }) == .cancelled, "before the read")
        var asked = 0
        let mid = TranscriptReader.readPage(path: f.transcript.path, tail: 50, isCancelled: { asked += 1; return asked > 1 })
        XCTAssertTrue(mid == .cancelled, "between two lines")
        var decoded = 0
        _ = TranscriptReader.readPage(path: f.transcript.path, tail: 1, isCancelled: { false }, onDecode: { decoded += 1 })
        XCTAssertEqual(decoded, 1, "newest line only")
    }
}
