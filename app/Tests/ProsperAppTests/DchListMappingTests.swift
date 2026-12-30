import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2708 (engine step 9b1): DchListMapping, the library's dch row to AgentSession mapping (a host engine's list and
/// follow-line default), and Prosper.app's AgentIsland mapping over it, unchanged. Every row runs on a captured-shape
/// `--ls-json` fixture through injected runners: no dch is ever run.
final class DchListMappingTests: XCTestCase {
    private static let dir = "/Users/example/dch-mapping"
    private static let sid = "0123abcd-0123-4abc-8def-0123456789ab"
    private static let transcript = "/Users/example/.claude/projects/-Users-example-api/\(sid).jsonl"

    /// The shape dch's `--ls-json` prints: a Claude row with every key the app decorates from (transcript, foreground,
    /// pty), a Codex row with an alias and no count keys, and a Text Viewer edit session.
    private static let fixture = """
    [{"name":"api","alias":"","harness":"Fix the login flow","activity_epoch":1700000000,"state":"working",
      "agents":1,"version":"1.240.0","meta_epoch":1700000100,"cwd":"/Users/example/api","agent":"claude",
      "group":"backend","group_manual":null,"questions":2,"schedules":1,"viewing":"main",
      "meta":{"prs":{"open":[],"merged":4}},
      "auto_allowed":{"at":1700000050,"title":"Bash command"},
      "subagents":[{"state":"running","id":"a1","type":"general-purpose","description":"scan"}],
      "claude_session_id":"\(sid)","transcript_path":"\(transcript)","claude_foreground":true,
      "cols":120,"rows":40,"clients":1},
     {"name":"api-qa","alias":"QA","activity_epoch":1700000200,"state":"blocked","agents":0,"version":"1.240.0",
      "cwd":"/Users/example/api-qa","agent":"codex","group":"","group_manual":"backend"},
     {"name":"edit-notes-0123456789abcdef","alias":"","activity_epoch":1700000300,"state":"working","agents":0,
      "version":"1.240.0","questions":3,"viewing":"main"}]
    """

    private static let noReads = AgentModelEffort.IO(size: { _ in nil }, read: { _, _, _ in nil })

    override func tearDown() {
        // AgentIsland's mapping records each answer for the extension feeds: this row's dir leaves them.
        let others = ExtensionFeedIslandRows.shared.snapshotByDir().map(\.dir).filter { $0 != Self.dir }
        ExtensionFeedIslandRows.shared.prune(keeping: others)
        super.tearDown()
    }

    /// The app's mapping at 9dc49ef0 (AgentIsland.sessions before #2708), copied verbatim: the reference the app's
    /// mapping over the library's plain fields must still give, field by field.
    private static func appMappingBefore(_ rows: [DchListRow], json: Data, dir: String,
                                         before: [AgentSessionKey: AgentSession], modelIO: AgentModelEffort.IO,
                                         known: AgentKnownCounts) -> [AgentSession] {
        let counts = known.merged(rows, dir: dir, before: before)
        let mapping = AgentTranscriptMapping.parse(json)
        // #3342: the reader of that time (AgentTranscriptMapping.foregrounds), now DchListRow.claudeForeground.
        var foreground: [String: Bool] = [:]
        for o in (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] ?? [] {
            guard let name = o["name"] as? String, let n = o["claude_foreground"] as? NSNumber,
                  CFGetTypeID(n) == CFBooleanGetTypeID() else { continue }
            foreground[name] = n.boolValue
        }
        let ptys = AgentTranscriptMapping.ptySizes(json)
        return rows.map { row -> AgentSession in
            let edit = TerminalEditor.isEditSession(row.name)
            let kept = before[AgentSessionKey(dir: dir, name: row.name)]?.meta
            let meta = row.meta?.hasPRs != true && kept?.hasPRs == true ? kept : row.meta
            let s = AgentSession(key: AgentSessionKey(dir: dir, name: row.name), alias: row.alias,
                         activity: TimeInterval(row.activityEpoch), state: edit ? .idle : AgentState(dch: row.state),
                         agents: row.agents, meta: meta, version: row.version, metaEpoch: row.metaEpoch,
                         autoAllowed: row.autoAllowed,
                         claudeSessionID: edit ? nil : mapping[row.name]?.sessionID,
                         transcriptPath: edit ? nil : mapping[row.name]?.path,
                         claudeForeground: foreground[row.name], cwd: row.cwd, harness: row.harness,
                         wireState: edit ? "idle" : row.state, pty: ptys[row.name],
                         subagents: edit ? nil : row.subagents, viewing: edit ? nil : row.viewing,
                         shells: edit ? [] : row.shells ?? [], agent: row.agent,
                         group: row.group, groupManual: row.groupManual, questions: edit ? nil : counts[row.name]?.questions,
                         schedules: edit ? nil : counts[row.name]?.schedules)
            return AgentModelEffort.carry(AgentModelEffort.resolve(s, previous: before[s.key], io: modelIO),
                                          previous: before[s.key])
        }
    }

    // MARK: The library mapping

    /// Each plain field is the row's own; nothing the app reads from elsewhere is set.
    func testTheLibraryMapsThePlainFieldsOfEachRow() throws {
        let rows = DchCommand.parseListJSON(Data(Self.fixture.utf8))
        XCTAssertEqual(rows.count, 3, "the fixture parses whole")
        let api = try XCTUnwrap(rows.first)
        let s = DchListMapping.session(api, dir: Self.dir)
        XCTAssertEqual(s.key, AgentSessionKey(dir: Self.dir, name: "api"))
        XCTAssertEqual(s.alias, "Fix the login flow", "an empty alias falls back to the harness title (the parse's rule)")
        XCTAssertEqual(s.activity, 1_700_000_000)
        XCTAssertEqual(s.state, .working)
        XCTAssertEqual(s.agents, 1)
        XCTAssertEqual(s.version, "1.240.0")
        XCTAssertEqual(s.metaEpoch, 1_700_000_100)
        XCTAssertEqual(s.autoAllowed, DchAutoAllowed(at: 1_700_000_050, title: "Bash command"))
        XCTAssertEqual(s.cwd, "/Users/example/api")
        XCTAssertEqual(s.harness, "Fix the login flow")
        XCTAssertEqual(s.wireState, "working")
        XCTAssertEqual(s.agent, "claude")
        XCTAssertEqual(s.group, "backend")
        XCTAssertEqual(s.groupManual, "")
        XCTAssertEqual(s.questions, 2)
        XCTAssertEqual(s.schedules, 1)
        XCTAssertEqual(s.viewing, "main")
        XCTAssertEqual(s.subagents?.count, 1)
        XCTAssertTrue(s.meta != nil && s.meta == api.meta, "the row's meta")
        XCTAssertTrue(s.claudeSessionID == nil && s.transcriptPath == nil, "no transcript mapping in the library")
        XCTAssertTrue(s.claudeForeground == nil && s.pty == nil, "no foreground or pty read in the library")
        XCTAssertTrue(s.model == nil && s.effort == nil, "no model or effort resolve in the library")
        XCTAssertTrue(s.fresh)

        let qa = DchListMapping.session(try XCTUnwrap(rows.dropFirst().first), dir: Self.dir)
        XCTAssertEqual(qa.alias, "QA")
        XCTAssertEqual(qa.state, .blocked)
        XCTAssertEqual(qa.wireState, "blocked")
        XCTAssertEqual(qa.agent, "codex")
        XCTAssertEqual(qa.group, "")
        XCTAssertEqual(qa.groupManual, "backend")
        XCTAssertTrue(qa.questions == nil && qa.schedules == nil, "a row without the keys carries no count")
    }

    /// The library list: `--ls-json` through the runner with DCH_SOCKET_DIR set to the dir, `-lj` when it gave no
    /// rows, and a dir whose `-lj` timed out keeps its rows from `previous`, not fresh.
    func testTheLibraryListReadsEachDirFallsBackAndKeepsATimedOutDir() {
        final class Calls: @unchecked Sendable { var seen: [String] = [] }
        let calls = Calls()
        let listed = DchListMapping.listed(dirs: [Self.dir], keeping: []) { args, env in
            calls.seen.append("\(args.joined(separator: " ")) \(env["DCH_SOCKET_DIR"] ?? "-")")
            return Data(Self.fixture.utf8)
        }
        XCTAssertEqual(calls.seen, ["--ls-json \(Self.dir)"])
        XCTAssertEqual(listed.map(\.name), ["api", "api-qa", "edit-notes-0123456789abcdef"])
        XCTAssertEqual(listed.first?.questions, 2)

        let tsv = DchListMapping.listed(dirs: [Self.dir], keeping: []) { args, _ in
            args == ["-lj"] ? Data("api\tAPI\t1700000000\n".utf8) : Data()
        }
        XCTAssertEqual(tsv.map(\.name), ["api"], "an empty --ls-json falls back to -lj")
        XCTAssertEqual(tsv.first?.alias, "API")

        let other = AgentSession(key: AgentSessionKey(dir: "/Users/example/other", name: "web"), alias: "",
                                 activity: 1, state: .idle, agents: 0)
        let kept = DchListMapping.listed(dirs: [Self.dir], keeping: listed + [other]) { _, _ in nil }
        XCTAssertEqual(kept.map(\.name), ["api", "api-qa", "edit-notes-0123456789abcdef"], "only this dir's rows are kept")
        XCTAssertTrue(kept.allSatisfy { !$0.fresh }, "kept rows are not fresh")
    }

    /// A follow line is a whole `--ls-json` array: mapped as a poll's answer; an empty array lists nothing; a line that
    /// is no array is nil (the poller keeps the dir's rows).
    func testTheLibraryFollowLineMapsAnArrayAndRefusesABadLine() {
        let mapped = DchListMapping.followed(Data(Self.fixture.utf8), dir: Self.dir)
        XCTAssertEqual(mapped?.map(\.name), ["api", "api-qa", "edit-notes-0123456789abcdef"])
        XCTAssertEqual(mapped?.first?.key.dir, Self.dir)
        XCTAssertEqual(DchListMapping.followed(Data("[]".utf8), dir: Self.dir)?.count, 0)
        XCTAssertTrue(DchListMapping.followed(Data("[{\"name\":".utf8), dir: Self.dir) == nil, "a cut line")
        XCTAssertTrue(DchListMapping.followed(Data("{}".utf8), dir: Self.dir) == nil, "no array")
    }

    /// #2802: the library's mapping and the app's (a poll and a follow line) both carry `relaunch` and `prompt`; a Text
    /// Viewer edit session gets neither from the app, whatever its row says.
    func testBothMappingsCarryRelaunchAndPromptButNotForAnEditSession() {
        let json = Data("""
        [{"name":"api","alias":"","activity_epoch":1,"state":"working","relaunch":"relaunching"},
         {"name":"api-qa","alias":"","activity_epoch":1,"state":"blocked","relaunch":"never_drew","prompt":"model_switch"},
         {"name":"edit-notes-0123456789abcdef","alias":"","activity_epoch":1,"state":"blocked","relaunch":"never_drew","prompt":"trust"}]
        """.utf8)
        let library = DchCommand.parseListJSON(json).map { DchListMapping.session($0, dir: Self.dir) }
        XCTAssertEqual(library.map(\.relaunch), [.relaunching, .neverDrew, .neverDrew])
        XCTAssertEqual(library.map(\.prompt), [nil, .modelSwitch, .trust])
        let polled = AgentIsland.list(dirs: [Self.dir], keeping: [], run: { args, _ in args == ["--ls-json"] ? json : nil },
                                      modelIO: Self.noReads, known: AgentKnownCounts())
        let followed = AgentIsland.followed(json, dir: Self.dir, keeping: [], modelIO: Self.noReads, known: AgentKnownCounts())
        for (way, got) in [("poll", polled), ("follow", followed ?? [])] {
            XCTAssertEqual(got.map(\.relaunch), [.relaunching, .neverDrew, nil], way)
            XCTAssertEqual(got.map(\.prompt), [nil, .modelSwitch, nil], way)
            XCTAssertEqual(got.last.map { AgentIsland.stateText($0) }, "Idle", "\(way): an edit session reads as today")
        }
    }

    /// #2790: the library's mapping and the app's (a poll and a follow line) both carry `block`; a Text Viewer edit session
    /// gets none from the app.
    func testBothMappingsCarryTheBlockButNotForAnEditSession() {
        let json = Data("""
        [{"name":"api","alias":"","activity_epoch":1,"state":"working","block":null},
         {"name":"api-view","alias":"","activity_epoch":1,"state":"idle","block":{"type":"review","title":"Changes","beside":"api"}},
         {"name":"edit-notes-0123456789abcdef","alias":"","activity_epoch":1,"state":"idle","block":{"type":"review","title":"","beside":"api"}}]
        """.utf8)
        let view = DchListRow.Block(type: "review", title: "Changes", beside: "api")
        let library = DchCommand.parseListJSON(json).map { DchListMapping.session($0, dir: Self.dir) }
        XCTAssertEqual(library.map(\.block), [nil, view, DchListRow.Block(type: "review", beside: "api")])
        let polled = AgentIsland.list(dirs: [Self.dir], keeping: [], run: { args, _ in args == ["--ls-json"] ? json : nil },
                                      modelIO: Self.noReads, known: AgentKnownCounts())
        let followed = AgentIsland.followed(json, dir: Self.dir, keeping: [], modelIO: Self.noReads, known: AgentKnownCounts())
        for (way, got) in [("poll", polled), ("follow", followed ?? [])] {
            XCTAssertEqual(got.map(\.block), [nil, view, nil], way)
        }
        // #3188: the phone's list frame says it, but not for the edit session.
        let sent = DchCommand.parseListJSON(DchFrame.listPayload(DchCommand.parseListJSON(json)))
        XCTAssertEqual(sent.map(\.block), [nil, view, nil], "the phone's list")
    }

    /// #2866: dch 1.299.1's rows of a program's own report (its tests/program_state_test.py "# 2"), one per kind of session.
    private static func reportRows(_ msg: String = "approve Bash: ls", with keys: Bool = true) -> Data {
        func keysOf(_ reason: String, _ status: String) -> String { keys ? #","state_reason":\#(reason),"program_status":\#(status)"# : "" }
        let ask = #"{"state":"blocked","kind":"permission","app":"claude-code","msg":"\#(msg)","progress":null,"since":1798060000,"children":0}"#
        let failed = #"{"state":"error","kind":null,"app":null,"msg":"no network","progress":null,"since":1798060005,"children":0}"#
        let asks = keysOf("\"\(msg)\"", ask), fails = keysOf("\"no network\"", failed)
        return Data("""
        [{"name":"api","alias":"","activity_epoch":1700000000,"state":"blocked"\(asks)},
         {"name":"api-qa","alias":"","activity_epoch":1700000000,"state":"idle"\(fails)},
         {"name":"edit-notes-0123456789abcdef","alias":"","activity_epoch":1700000000,"state":"blocked"\(asks)}]
        """.utf8)
    }

    private static func followed(_ json: Data) -> [AgentSession] {
        AgentIsland.followed(json, dir: dir, keeping: [], modelIO: noReads, known: AgentKnownCounts()) ?? []
    }

    /// #2866: the library's mapping and the app's (a poll and a follow line) both carry the reason and the report; a Text
    /// Viewer edit session gets neither from the app, and a row without the keys (as a --remote row's) has none.
    func testBothMappingsCarryTheReasonAndTheReportButNotForAnEditSession() {
        let json = Self.reportRows()
        let ask = DchListRow.ProgramStatus(state: .blocked, kind: .permission, msg: "approve Bash: ls", since: 1_798_060_000)
        let failed = DchListRow.ProgramStatus(state: .error, msg: "no network", since: 1_798_060_005)
        let library = DchCommand.parseListJSON(json).map { DchListMapping.session($0, dir: Self.dir) }
        XCTAssertEqual(library.map(\.stateReason), ["approve Bash: ls", "no network", "approve Bash: ls"])
        XCTAssertEqual(library.map(\.programStatus), [ask, failed, ask])
        let polled = AgentIsland.list(dirs: [Self.dir], keeping: [], run: { args, _ in args == ["--ls-json"] ? json : nil },
                                      modelIO: Self.noReads, known: AgentKnownCounts())
        for (way, got) in [("poll", polled), ("follow", Self.followed(json))] {
            XCTAssertEqual(got.map(\.stateReason), ["approve Bash: ls", "no network", nil], way)
            XCTAssertEqual(got.map(\.programStatus), [ask, failed, nil], way)
        }
        let without = Self.followed(Self.reportRows(with: false))
        XCTAssertEqual(without.count, 3)
        XCTAssertTrue(without.allSatisfy { $0.stateReason == nil && $0.programStatus == nil }, "no key")
    }

    /// #2866/#3342: the phone's list frame, from a fork's rows and from the island's list, says the reason (not for the edit
    /// session) and never the report; without the keys it is byte for byte the one from before them.
    func testThePhonesFrameSaysTheReasonAndNothingOfTheReport() throws {
        func want(edit: String, _ asks: String, _ fails: String) -> String {
            #"[{"activity":1699999980,"name":"api","state":"blocked"\#(asks)},"#
                + #"{"activity":1699999980,"name":"api-qa","state":"idle"\#(fails)},"#
                + #"{"activity":1699999980,"name":"edit-notes-0123456789abcdef","state":"\#(edit)"}]"#
        }
        for (json, asks, fails) in [(Self.reportRows(), #","state_reason":"approve Bash: ls""#, #","state_reason":"no network""#),
                                    (Self.reportRows(with: false), "", "")] {
            XCTAssertEqual(String(decoding: DchFrame.listPayload(DchCommand.parseListJSON(json)), as: UTF8.self),
                           want(edit: "blocked", asks, fails))
            let cache = try XCTUnwrap(DchWatchHub.cache(island: Self.followed(json), dirs: [Self.dir], remote: Self.dir))
            XCTAssertEqual(String(decoding: DchFrame.listPayload(cache.rows), as: UTF8.self), want(edit: "idle", asks, fails))
        }
    }

    /// #3227: the library's mapping and the app's both carry `usage`, but not for a Text Viewer edit session. A new count alone is
    /// no list change, and the phone's frame never says it.
    func testBothMappingsCarryTheUsageAndItIsNoListChange() throws {
        func json(_ out: Int?) -> Data {
            let key = out.map { #","usage":{"window_s":86400,"at":1798060000,"source":"codex","models":[{"model":"gpt-5","input":0,"output":\#($0),"cache_read":0}]}"# } ?? ""
            return Data(#"[{"name":"api","alias":"","activity_epoch":1,"state":"idle"\#(key)},{"name":"edit-notes-0123456789abcdef","alias":"","activity_epoch":1,"state":"idle"\#(key)}]"#.utf8)
        }
        func usage(_ out: Int) -> DchListRow.Usage { DchListRow.Usage(source: .codex, models: [.init(name: "gpt-5", output: out)]) }
        let five = json(5)
        XCTAssertEqual(DchCommand.parseListJSON(five).map { DchListMapping.session($0, dir: Self.dir).usage }, [usage(5), usage(5)])
        let polled = AgentIsland.list(dirs: [Self.dir], keeping: [], run: { args, _ in args == ["--ls-json"] ? five : nil },
                                      modelIO: Self.noReads, known: AgentKnownCounts())
        let first = Self.followed(json(5)), second = Self.followed(json(6)), none = Self.followed(json(nil))
        XCTAssertEqual(polled.map(\.usage), [usage(5), nil], "poll")
        XCTAssertEqual(first.map(\.usage), [usage(5), nil], "follow")
        XCTAssertEqual(none.map(\.usage), [nil, nil], "no key")
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(AgentIsland.onlyActivityMoved(second, first), "another count")
        XCTAssertTrue(AgentIsland.onlyActivityMoved(none, first), "none")
        let cache = try XCTUnwrap(DchWatchHub.cache(island: first, dirs: [Self.dir], remote: Self.dir))
        for frame in [DchFrame.listPayload(DchCommand.parseListJSON(json(5))), DchFrame.listPayload(cache.rows)] {
            XCTAssertFalse(String(decoding: frame, as: UTF8.self).contains("usage"))
        }
    }

    /// #2866: a new message alone, or a report where none was, is no change to the lists that do not show it (the collapsed
    /// island's store and the sidebar's build); the session's state still is one.
    func testAReportAloneIsNoListChange() {
        let first = Self.followed(Self.reportRows()), second = Self.followed(Self.reportRows("approve Bash: pwd"))
        XCTAssertEqual(first.count, 3)
        XCTAssertNotEqual(first, second, "the sessions themselves differ")
        XCTAssertTrue(AgentIsland.onlyActivityMoved(second, first), "another message")
        XCTAssertTrue(AgentIsland.onlyActivityMoved(Self.followed(Self.reportRows(with: false)), first), "no report")
        func rebuilt(_ state: AgentState?) -> [AgentSession] {
            first.map { AgentSession(key: $0.key, alias: $0.alias, activity: $0.activity, state: state ?? $0.state, agents: $0.agents,
                                     wireState: $0.wireState) }
        }
        XCTAssertTrue(AgentIsland.onlyActivityMoved(rebuilt(nil), first), "the same states")
        XCTAssertFalse(AgentIsland.onlyActivityMoved(rebuilt(.working), first), "another state")
    }

    // MARK: Prosper.app's mapping, unchanged

    /// The app's mapping (a follow line, a poll) gives the same sessions as its 9dc49ef0 body, field by field, with a
    /// previous list whose PR meta and counts carry.
    func testTheAppMappingIsTheOneBeforeTheLibraryMapping() throws {
        let json = Data(Self.fixture.utf8)
        let rows = DchCommand.parseListJSON(json)
        let want = Self.appMappingBefore(rows, json: json, dir: Self.dir, before: [:], modelIO: Self.noReads,
                                         known: AgentKnownCounts())
        let followed = try XCTUnwrap(AgentIsland.followed(json, dir: Self.dir, keeping: [], modelIO: Self.noReads,
                                                          known: AgentKnownCounts()))
        XCTAssertEqual(followed, want, "a follow line maps as before")
        let polled = AgentIsland.list(dirs: [Self.dir], keeping: [], run: { args, _ in args == ["--ls-json"] ? json : nil },
                                      modelIO: Self.noReads, known: AgentKnownCounts())
        XCTAssertEqual(polled, want, "a poll maps as before")
        // The app's decorations are there: the transcript mapping, the foreground, the pty and the edit session's idle.
        XCTAssertEqual(want.first?.transcriptPath, Self.transcript)
        XCTAssertEqual(want.first?.claudeSessionID, Self.sid)
        XCTAssertEqual(want.first?.claudeForeground, true)
        XCTAssertEqual(want.first?.pty, AgentSessionPty(cols: 120, rows: 40, clients: 1))
        XCTAssertEqual(want.last?.state, .idle)
        XCTAssertEqual(want.last?.wireState, "idle")
        XCTAssertTrue(want.last?.questions == nil && want.last?.viewing == nil, "an edit session shows no counts or view")

        // A second list over the first: a row without the count keys keeps the known count; the same as before.
        let second = Data("""
        [{"name":"api","alias":"","activity_epoch":1700000400,"state":"done","agents":0,"version":"1.240.0"}]
        """.utf8)
        let known = AgentKnownCounts(), knownBefore = AgentKnownCounts()
        _ = AgentIsland.followed(json, dir: Self.dir, keeping: [], modelIO: Self.noReads, known: known)
        _ = Self.appMappingBefore(rows, json: json, dir: Self.dir, before: [:], modelIO: Self.noReads, known: knownBefore)
        let previous = Dictionary(want.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let wantSecond = Self.appMappingBefore(DchCommand.parseListJSON(second), json: second, dir: Self.dir,
                                               before: previous, modelIO: Self.noReads, known: knownBefore)
        let gotSecond = AgentIsland.followed(second, dir: Self.dir, keeping: want, modelIO: Self.noReads, known: known)
        XCTAssertEqual(gotSecond, wantSecond, "a second list carries as before")
        XCTAssertEqual(gotSecond?.first?.questions, 2, "the known count carried")
    }

    /// The app keeps the library's plain fields for a row that is no edit session; the library's own session carries no
    /// transcript path or session id where the app's does.
    func testTheAppKeepsTheLibrarysPlainFields() throws {
        let json = Data(Self.fixture.utf8)
        let app = try XCTUnwrap(AgentIsland.followed(json, dir: Self.dir, keeping: [], modelIO: Self.noReads,
                                                     known: AgentKnownCounts()))
        let lib = try XCTUnwrap(DchListMapping.followed(json, dir: Self.dir))
        XCTAssertEqual(app.count, lib.count)
        for (a, l) in zip(app, lib) where !TerminalEditor.isEditSession(a.name) {
            XCTAssertEqual(a.key, l.key)
            XCTAssertEqual(a.alias, l.alias)
            XCTAssertEqual(a.activity, l.activity)
            XCTAssertEqual(a.state, l.state)
            XCTAssertEqual(a.agents, l.agents)
            XCTAssertTrue(a.meta == l.meta)
            XCTAssertEqual(a.version, l.version)
            XCTAssertEqual(a.metaEpoch, l.metaEpoch)
            XCTAssertEqual(a.autoAllowed, l.autoAllowed)
            XCTAssertEqual(a.cwd, l.cwd)
            XCTAssertEqual(a.harness, l.harness)
            XCTAssertEqual(a.wireState, l.wireState)
            XCTAssertEqual(a.agent, l.agent)
            XCTAssertEqual(a.group, l.group)
            XCTAssertEqual(a.groupManual, l.groupManual)
            XCTAssertEqual(a.viewing, l.viewing)
            XCTAssertEqual(a.questions, l.questions, "a fresh list's counts are the row's")
        }
        XCTAssertEqual(app.first?.transcriptPath, Self.transcript)
        XCTAssertTrue(lib.first?.transcriptPath == nil && lib.first?.claudeSessionID == nil)
    }
}
