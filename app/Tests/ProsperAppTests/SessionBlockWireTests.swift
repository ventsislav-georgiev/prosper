import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3188: the phone's list frame says which session is a block, and a session the island answers is published whole.
/// Fakes only: no dch.
final class SessionBlockWireTests: XCTestCase {
    private static let dir = "/Users/example/.dch"
    private static let edit = TerminalEditor.sessionName(path: "/Users/example/notes.md")

    private func row(_ block: DchListRow.Block?, name: String = "api-qa") -> DchListRow {
        DchListRow(name: name, alias: "", activityEpoch: 0, state: "idle", agents: 0, block: block)
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private func cached(_ sessions: [AgentSession]) -> Data {
        DchWatchHub.cache(island: sessions, dirs: [Self.dir], remote: Self.dir).map { DchFrame.listPayload($0.rows) } ?? Data()
    }

    /// The block of the one row, read back as another Mac reads it.
    private func readBack(_ data: Data) -> DchListRow.Block? { DchCommand.parseListJSON(data).first?.block }

    func testAllThreeTextsAreSentEmptyOnesToo() throws {
        let full = try XCTUnwrap(DchListRow.Block(type: "review", title: "Changes", beside: "api"))
        XCTAssertEqual(text(DchFrame.listPayload([row(full)])),
                       #"[{"block":{"beside":"api","title":"Changes","type":"review"},"name":"api-qa","state":"idle"}]"#)
        XCTAssertEqual(readBack(DchFrame.listPayload([row(full)])), full)
        let bare = try XCTUnwrap(DchListRow.Block(type: "review"))
        XCTAssertEqual(text(DchFrame.listPayload([row(bare)])),
                       #"[{"block":{"beside":"","title":"","type":"review"},"name":"api-qa","state":"idle"}]"#)
        XCTAssertEqual(readBack(DchFrame.listPayload([row(bare)])), bare)
    }

    func testAnEditSessionAndAnOrdinaryOneSendNoKey() {
        XCTAssertEqual(text(DchFrame.listPayload([row(nil)])), #"[{"name":"api-qa","state":"idle"}]"#)
        XCTAssertEqual(text(DchFrame.listPayload([row(DchListRow.Block(type: "review", title: "Changes", beside: "api"), name: Self.edit)])),
                       #"[{"name":"\#(Self.edit)","state":"idle"}]"#)
    }

    func testQuotesABackslashAndAnEmojiArriveUnchanged() throws {
        let odd = #"a "b" \c 🙂"#
        let block = try XCTUnwrap(DchListRow.Block(type: "review", title: odd, beside: "api"))
        XCTAssertEqual(block.title, odd)
        XCTAssertEqual(readBack(DchFrame.listPayload([row(block)])), block)
    }

    /// The fork's rows and the island's cached ones: the same bytes, from the same dch output.
    @MainActor
    func testBothPathsSayTheSame() {
        func json(_ name: String, _ block: String) -> String {
            #"{"name":"\#(name)","alias":"","activity_epoch":120,"state":"idle","agents":0\#(block)}"#
        }
        let block = #","block":{"type":"review","title":"Changes","beside":"api"}"#
        let out = Data("[\(json("api", #","block":null"#)),\(json("api-qa", block)),\(json("api-view", "")),\(json(Self.edit, block))]".utf8)
        let fork = DchFrame.listPayload(DchCommand.parseListJSON(out))
        let island = AgentIsland.list(dirs: [Self.dir]) { args, _ in args == ["--ls-json"] ? out : nil }
        XCTAssertEqual(island.count, 4)
        XCTAssertEqual(text(cached(island)), text(fork))
        XCTAssertEqual(DchCommand.parseListJSON(fork).map(\.block),
                       [nil, DchListRow.Block(type: "review", title: "Changes", beside: "api"), nil, nil])
    }

    /// #1136: the frame limit drops "state_reason" (#3342) and "harness" only; a list of 1,000 blocks still fits and keeps each one.
    func testTheFrameLimitKeepsTheBlocks() throws {
        let block = try XCTUnwrap(DchListRow.Block(type: "review", title: String(repeating: "\"", count: DchListRow.Block.maxText), beside: "api"))
        let rows = (0..<1_000).map { i in
            DchListRow(name: String(format: "s%04d", i), alias: "", activityEpoch: 0, state: "idle", agents: 0,
                       harness: String(repeating: "t", count: 1_000), block: block)
        }
        XCTAssertGreaterThan(DchFrame.listPayload(rows, limit: DchFrame.maxFrame).count, DchFrame.maxListFrame)
        let got = DchFrame.listPayload(rows)
        XCTAssertLessThanOrEqual(got.count, DchFrame.maxListFrame)
        let read = DchCommand.parseListJSON(got)
        XCTAssertEqual(read.count, 1_000)
        XCTAssertTrue(read.allSatisfy { $0.block == block })
        let titled = read.filter { !$0.harness.isEmpty }.count
        XCTAssertTrue(titled > 0 && titled < 1_000, "\(titled)")
    }

    // MARK: - The session the island answers

    /// A blocked session with every stored field set to a value that is not its default.
    private static func full(_ key: AgentSessionKey) -> AgentSession {
        var s = AgentSession(
            key: key, alias: "API", activity: 120, state: .blocked, agents: 2, meta: DchSessionMeta(merged: 3), version: "1.299.1",
            metaEpoch: 7, autoAllowed: DchAutoAllowed(at: 5, title: "Bash"), claudeSessionID: "00000000-0000-4000-8000-000000000001",
            transcriptPath: "/Users/example/t.jsonl", claudeForeground: true, cwd: "/Users/example/src", fresh: false,
            model: "claude-opus-4-7", effort: "high", modelReadSize: 9, modelCarried: 1, harness: "web-qa", wireState: "blocked",
            pty: AgentSessionPty(cols: 80, rows: 24, clients: 1), subagents: [DchSubagent(state: "running")], viewing: "main",
            relaunch: .neverDrew, prompt: .trust, block: DchListRow.Block(type: "review", title: "Changes", beside: "api"),
            stateReason: "approve Bash: ls", programStatus: DchListRow.ProgramStatus(state: .blocked, kind: .permission),
            usage: DchListRow.Usage(source: .claude, models: [.init(name: "claude-opus-5", output: 5)]),
            shells: [DchShell(id: "b1", pid: 42, started: 100, command: "sleep 5")], agent: "claude", group: "Work",
            groupManual: "Work", questions: 4, schedules: 6)
        s.said = AgentTranscriptSaid(model: "claude-opus-4-7", effort: "high")
        return s
    }

    private func fields(_ s: AgentSession) -> [String: String] {
        Dictionary(Mirror(reflecting: s).children.map { ($0.label ?? "?", String(reflecting: $0.value)) }) { a, _ in a }
    }

    /// published() while the island answers: every stored field is the session's own but the four named. A field added to
    /// AgentSession later fails here until `full` gives it a value.
    @MainActor
    func testAnAnsweredSessionIsPublishedWhole() throws {
        let key = AgentSessionKey(dir: Self.dir, name: "api-qa"), s = Self.full(key)
        let before = fields(s)
        let empty = fields(AgentSession(key: AgentSessionKey(dir: "", name: ""), alias: "", activity: 0, state: .idle, agents: 0))
        XCTAssertGreaterThan(before.count, 30, "Mirror sees the stored fields")
        for (name, value) in before { XCTAssertNotEqual(value, empty[name], "\(name) has its default: give it a value in full()") }

        let c = AgentIslandController()
        c.io = AgentPromptIO(read: { _ in "" }, status: { _ in "blocked" }, send: { _, _ in })
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32),
            safeTop: 32))
        c.autoAllowOn = { true }
        c.after = { _, _ in }
        XCTAssertEqual(c.published([s]), [s], "not held: as it is")
        // The hold is the island's own: it checks a plain blocked session of this key (one with a startup question it leaves alone).
        c.store?.sessions = [AgentSession(key: key, alias: "", activity: 1, state: .blocked, agents: 0,
                                          claudeSessionID: "00000000-0000-4000-8000-000000000001")]
        c.checkAutoAllow()
        let out = try XCTUnwrap(c.published([s]).first)
        XCTAssertEqual(out.state, .working)
        XCTAssertEqual(out.wireState, "working")
        XCTAssertTrue(out.prompt == nil)
        XCTAssertTrue(out.stateReason == nil)
        let differ: Set<String> = ["state", "wireState", "prompt", "stateReason"]
        let after = fields(out)
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for (name, value) in before where !differ.contains(name) { XCTAssertEqual(after[name], value, name) }
        XCTAssertEqual(readBack(cached([out])), s.block, "the phone's list while the island answers")
        c.queue.sync {}
    }
}
