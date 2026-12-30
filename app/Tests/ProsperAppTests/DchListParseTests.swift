import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// The session list feeds the phone's UI, including each agent's state. dch 1.4
/// answers `--ls-json`; older binaries only have `-lj`'s TSV, so both shapes must
/// parse and a garbage/empty read must not invent sessions.
final class DchListParseTests: XCTestCase {

    func testParsesLsJson() {
        let json = """
        [{"name":"a","alias":"Agent A","activity_epoch":1784995163,"state":"blocked"},
         {"name":"b","alias":"","activity_epoch":0,"state":"idle"}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].name, "a")
        XCTAssertEqual(rows[0].alias, "Agent A")
        XCTAssertEqual(rows[0].activityEpoch, 1784995163)
        XCTAssertEqual(rows[0].state, "blocked")
        XCTAssertEqual(rows[1].alias, "")
        XCTAssertEqual(rows[1].state, "idle")
    }

    /// #2802: `relaunch` and `prompt` (dch 1.291+): each known word, and nil for null, "", another JSON type or a key left
    /// out, with the rest of the row read as without them. #2817: a later `relaunch` word is nil, a later `prompt` word is
    /// `unknown`.
    func testRelaunchAndPromptDecodeOnlyTheirKnownWords() {
        func row(_ keys: String) -> DchListRow? {
            DchCommand.parseListJSON(Data(#"[{"name":"api","alias":"","activity_epoch":1,"state":"blocked"\#(keys)}]"#.utf8)).first
        }
        XCTAssertEqual(row(#","relaunch":"relaunching""#)?.relaunch, .relaunching)
        XCTAssertEqual(row(#","relaunch":"never_drew""#)?.relaunch, .neverDrew)
        XCTAssertEqual(row(#","prompt":"trust""#)?.prompt, .trust)
        XCTAssertEqual(row(#","prompt":"model_switch""#)?.prompt, .modelSwitch)
        let both = row(#","relaunch":"relaunching","prompt":"trust""#)
        XCTAssertEqual(both?.relaunch, .relaunching)
        XCTAssertEqual(both?.prompt, .trust)
        let bare = row("")
        XCTAssertEqual(bare?.state, "blocked")
        XCTAssertTrue(bare?.relaunch == nil && bare?.prompt == nil, "no key")
        XCTAssertEqual(row(#","prompt":"resume_summary""#)?.prompt, .resumeSummary)
        for value in ["null", "\"\"", "1", "true", #"["trust"]"#, #"{"trust":1}"#] {
            XCTAssertEqual(row(#","relaunch":\#(value),"prompt":\#(value)"#), bare, "\(value): the row as without the keys")
        }
        for value in [#""later_word""#, #""Trust""#] {
            XCTAssertEqual(row(#","relaunch":\#(value)"#), bare, "\(value): no relaunch word")
            let later = row(#","prompt":\#(value)"#)
            XCTAssertEqual(later?.prompt, .unknown, value)
            var same = later
            same?.prompt = nil
            XCTAssertEqual(same, bare, "\(value): the word is not kept")
        }
    }

    /// #2790: `block` (dch 1.293): an object with a type is a block, its `title` and `beside` "" when not given; nil for
    /// null, no key, another JSON type and an empty or unprintable type, with the rest of the row read as without it.
    func testBlockDecodesAnObjectWithATypeOnly() {
        func row(_ keys: String) -> DchListRow? {
            DchCommand.parseListJSON(Data(#"[{"name":"api-view","alias":"","activity_epoch":1,"state":"idle"\#(keys)}]"#.utf8)).first
        }
        let full = row(#","block":{"type":"review","title":"Changes","beside":"api"}"#)?.block
        XCTAssertEqual(full?.type, "review")
        XCTAssertEqual(full?.title, "Changes")
        XCTAssertEqual(full?.beside, "api")
        for given in [#"{"type":"review","title":"","beside":""}"#, #"{"type":"review"}"#, #"{"type":"review","title":1,"beside":null}"#] {
            let b = row(#","block":\#(given)"#)?.block
            XCTAssertEqual(b?.type, "review", given)
            XCTAssertEqual(b?.title, "", given)
            XCTAssertEqual(b?.beside, "", given)
        }
        let bare = row("")
        XCTAssertTrue(bare != nil && bare?.block == nil, "an older dch: no key")
        for value in ["null", #""review""#, "1", "true", #"["review"]"#, "{}", #"{"type":""}"#, #"{"type":" "}"#, #"{"type":7}"#,
                      #"{"type":"\u0007","title":"x"}"#] {
            XCTAssertEqual(row(#","block":\#(value)"#), bare, "\(value): the row as without the key")
        }
    }

    /// #2790: the block's type and title are outside text: no control or format character, at most 120 characters. The
    /// session name in `beside` is only matched, so it stays whole.
    func testBlockTextIsCleanedAndCapped() {
        let long = String(repeating: "a", count: 200)
        let b = DchListRow.Block(json: ["type": "re\u{1B}view\u{202E}", "title": long, "beside": long])
        XCTAssertEqual(b?.type, "review")
        XCTAssertEqual(b?.title.count, 120)
        XCTAssertEqual(b?.beside, long)
        XCTAssertEqual(DchListRow.Block(type: long)?.type.count, 120)
    }

    /// #2851: dch 1.299.1's rows, with a program's own report, one of an error, with none, and without the key (a remote row): the state
    /// is dch's word for it, and the report changes nothing else.
    func testAProgramsOwnReportLeavesTheRowAsItIs() {
        func row(_ name: String, _ state: String, _ rest: String) -> String {
            #"{"name":"\#(name)","alias":"","activity_epoch":7,"state":"\#(state)","agents":1,"block":null\#(rest),"cwd":"/p"}"#
        }
        let report = #","state_source":"program","state_reason":"approve Bash: npm test","program_status":"#
            + #"{"state":"blocked","kind":"permission","app":"claude-code","msg":"approve Bash: npm test","progress":null,"since":1798060000,"children":2}"#
        let rows = DchCommand.parseListJSON(Data(("[" + [
            row("a", "blocked", report),
            row("b", "idle", #","state_source":"output","state_reason":null,"program_status":null"#),
            row("c", "working", ""),
            row("d", "idle", #","state_source":"program","state_reason":"API Error: Connection refused","program_status":"#
                + #"{"state":"error","kind":null,"app":"claude-code","msg":"API Error: Connection refused","progress":null,"since":1798060000,"children":0}"#)
        ].joined(separator: ",") + "]").utf8))
        XCTAssertEqual(rows.map(\.name), ["a", "b", "c", "d"])
        XCTAssertEqual(rows.map(\.state), ["blocked", "idle", "working", "idle"])
        XCTAssertEqual(rows.map(\.cwd), ["/p", "/p", "/p", "/p"])
        XCTAssertEqual(rows.map(\.agents), [1, 1, 1, 1])
    }

    /// #2866: one row of dch 1.299.1 with a `state_reason` and a `program_status`, the keys in ls_row's order.
    private func reported(_ keys: String, state: String = "blocked") -> DchListRow? {
        DchCommand.parseListJSON(Data((#"[{"name":"api","alias":"","harness":"","activity_epoch":7,"state":"\#(state)","state_source":"program""#
            + keys + #","cwd":"/p"}]"#).utf8)).first
    }

    /// #2866: each report dch's own tests send (dch 1.299.1 tests/program_state_test.py "# 2", tests/program_status_test.py
    /// "# B"), printed as ls_put_status prints it: the session's state, its reason and the program's own words are read.
    func testAProgramsReportIsReadInEachState() {
        typealias S = DchListRow.ProgramStatus
        let rows: [(state: String, reason: String, status: String, want: String?, says: S)] = [
            ("working", "null", #"{"state":"working","kind":null,"app":"claude-code","msg":null,"progress":null,"since":1798060000,"children":1}"#,
             nil, S(state: .working, since: 1_798_060_000)),
            ("working", "null", #"{"state":"working","kind":null,"app":null,"msg":"Reading","progress":40,"since":1798060001,"children":0}"#,
             nil, S(state: .working, msg: "Reading", since: 1_798_060_001)),
            ("blocked", #""approve Bash: touch made.txt && sleep 3""#,
             #"{"state":"blocked","kind":"permission","app":"claude-code","msg":"approve Bash: touch made.txt && sleep 3","progress":null,"since":1798060002,"children":0}"#,
             "approve Bash: touch made.txt && sleep 3",
             S(state: .blocked, kind: .permission, msg: "approve Bash: touch made.txt && sleep 3", since: 1_798_060_002)),
            ("blocked", #""answer: Tea or coffee? (Tea · Coffee)""#,
             #"{"state":"blocked","kind":"question","app":"claude-code","msg":"answer: Tea or coffee? (Tea · Coffee)","progress":null,"since":1798060003,"children":0}"#,
             "answer: Tea or coffee? (Tea · Coffee)",
             S(state: .blocked, kind: .question, msg: "answer: Tea or coffee? (Tea · Coffee)", since: 1_798_060_003)),
            ("blocked", #""say \"hi\"""#, #"{"state":"blocked","kind":"auth","app":"claude-code","msg":"say \"hi\"","progress":null,"since":1798060004,"children":0}"#,
             #"say "hi""#, S(state: .blocked, kind: .auth, msg: #"say "hi""#, since: 1_798_060_004)),
            ("idle", #""no network""#, #"{"state":"error","kind":null,"app":null,"msg":"no network","progress":null,"since":1798060005,"children":0}"#,
             "no network", S(state: .error, msg: "no network", since: 1_798_060_005)),
            ("idle", "null", #"{"state":"done","kind":null,"app":"claude-code","msg":null,"progress":null,"since":1798060006,"children":0}"#,
             nil, S(state: .done, since: 1_798_060_006)),
            ("idle", "null", #"{"state":"idle","kind":null,"app":"claude-code","msg":null,"progress":null,"since":1798060007,"children":0}"#,
             nil, S(state: .idle, since: 1_798_060_007)),
        ]
        for r in rows {
            let row = reported(#","state_reason":\#(r.reason),"program_status":\#(r.status)"#, state: r.state)
            XCTAssertEqual(row?.state, r.state, r.status)
            XCTAssertEqual(row?.stateReason, r.want, r.status)
            XCTAssertEqual(row?.programStatus, r.says, r.status)
        }
    }

    // MARK: usage (#3227)

    /// One `usage` as dch 1.311 prints it, with one part at a time changed.
    private static func usage(window: String = "86400", at: String = "1798060000", source: String = #""claude""#, models: String) -> String {
        #","usage":{"window_s":\#(window),"at":\#(at),"source":\#(source),"models":\#(models)}"#
    }
    private static let model = #"{"model":"claude-opus-5","input":10,"output":20,"cache_read":30,"cache_write_5m":40,"cache_write_1h":50}"#

    func testUsageIsReadWhole() {
        typealias U = DchListRow.Usage
        func read(_ keys: String) -> U? { reported(keys)?.usage }
        XCTAssertEqual(read(Self.usage(models: "[\(Self.model),\(Self.model)]")),
                       U(source: .claude, models: Array(repeating: .init(name: "claude-opus-5", input: 10, output: 20, cacheRead: 30, cacheWrite5m: 40,
                                                                         cacheWrite1h: 50), count: 2)))
        XCTAssertEqual(read(Self.usage(models: #"[{"model":"claude-opus-5","input":10,"output":20,"cache_read":30,"cache_write":40}]"#)),
                       U(source: .claude, models: [.init(name: "claude-opus-5", input: 10, output: 20, cacheRead: 30, cacheWrite5m: 40)]),
                       "not told apart: 5 minutes")
        XCTAssertEqual(read(Self.usage(source: #""codex""#, models: #"[{"model":"gpt-5-codex","input":1,"output":2,"cache_read":3}]"#)),
                       U(source: .codex, models: [.init(name: "gpt-5-codex", input: 1, output: 2, cacheRead: 3)]), "Codex has no cache writes")
        XCTAssertEqual(read(Self.usage(models: "[]")), U(source: .claude, models: []), "known, and nothing used")
        XCTAssertTrue(read("") == nil, "no key: not known")
        let most = Array(repeating: Self.model, count: U.maxModels).joined(separator: ",")
        XCTAssertEqual(read(Self.usage(models: "[\(most)]"))?.models.count, U.maxModels)
    }

    /// Anything wrong anywhere in it: no usage at all, and the row as without the key.
    func testAWrongUsageIsDroppedWholeAndTheRowStays() {
        let bare = reported("")
        XCTAssertTrue(bare != nil)
        func models(_ old: String, _ new: String) -> String { "[\(Self.model),\(Self.model.replacingOccurrences(of: old, with: new))]" }
        let good = "[\(Self.model)]"
        var bad = ["null", "7", "[]", "{}", #""x""#].map { #","usage":\#($0)"# }
        bad += ["null", "3600", "18000", "86401", "-86400", "true", #""86400""#].map { Self.usage(window: $0, models: good) }
        bad += ["null", "0", "-5", "1.5", "true", "1e300", "253402300800", #""1798060000""#].map { Self.usage(at: $0, models: good) }
        bad += ["null", "1", #""""#, #""gemini""#].map { Self.usage(source: $0, models: good) }
        bad += ["null", "{}", "3", "[null]", "[[]]", #"["x"]"#].map { Self.usage(models: $0) }
        for key in ["input\":10", "output\":20", "cache_read\":30", "cache_write_5m\":40", "cache_write_1h\":50"] {
            let name = String(key.prefix { $0 != "\"" })
            for value in ["null", "-1", "1.5", "true", "\"7\"", "1000000000001", "99999999999999999999", "[]"] {
                bad.append(Self.usage(models: models(key, "\(name)\":\(value)")))
            }
            bad.append(Self.usage(models: models(key, "other\":1")))   // missing
        }
        bad += ["7", "null", "\"\(String(repeating: "m", count: DchListRow.Usage.maxName + 1))\""].map { Self.usage(models: models("\"claude-opus-5\"", $0)) }
        bad.append(Self.usage(models: #"[{"model":"claude-opus-5","input":1,"output":2,"cache_read":3}]"#))   // Claude has cache writes
        bad.append(Self.usage(models: #"[{"model":"claude-opus-5","input":1,"output":2,"cache_read":3,"cache_write":-1}]"#))
        let many = Array(repeating: Self.model, count: DchListRow.Usage.maxModels + 1).joined(separator: ",")
        bad.append(Self.usage(models: "[\(many)]"))
        for keys in bad { XCTAssertEqual(reported(keys), bare, String(keys.prefix(260))) }
    }

    /// #2866: null, no key (an older dch, a --remote row) and another JSON type are nil for that value alone, the rest of the
    /// row read as without it.
    func testAMissingOrWrongReportValueIsNilAlone() {
        let bare = reported("")
        XCTAssertTrue(bare != nil && bare?.stateReason == nil && bare?.programStatus == nil, "no key")
        for value in ["null", "7", "true", "\"\"", "\" \"", #"["x"]"#, #"{"a":"b"}"#, #""\u202e\u0007""#] {
            XCTAssertEqual(reported(#","state_reason":\#(value)"#), bare, "state_reason \(value)")
        }
        for value in ["null", "7", "true", #""working""#, #"["working"]"#, "{}", #"{"app":"claude-code","progress":3,"children":2}"#,
                      #"{"state":null,"kind":1,"msg":[],"since":"1798060000"}"#] {
            XCTAssertEqual(reported(#","program_status":\#(value)"#), bare, "program_status \(value)")
        }
        // One bad value leaves the other three, and the reason beside them.
        typealias S = DchListRow.ProgramStatus
        let at = 1_798_060_000
        for (json, want) in [(#""state":3,"kind":"auth","msg":"m","since":1798060000"#, S(state: nil, kind: .auth, msg: "m", since: at)),
                             (#""state":"blocked","kind":{},"msg":"m","since":1798060000"#, S(state: .blocked, msg: "m", since: at)),
                             (#""state":"blocked","kind":"auth","msg":9,"since":1798060000"#, S(state: .blocked, kind: .auth, since: at)),
                             (#""state":"blocked","kind":"auth","msg":"m""#, S(state: .blocked, kind: .auth, msg: "m"))] {
            let row = reported(#","state_reason":"why","program_status":{\#(json)}"#)
            XCTAssertEqual(row?.programStatus, want, json)
            XCTAssertEqual(row?.stateReason, "why", json)
        }
        for since in ["0", "-5", "true", "1.5", "1e300", "99999999999999999999", #""1798060000""#, "null"] {
            XCTAssertEqual(reported(#","program_status":{"state":"done","since":\#(since)}"#)?.programStatus, S(state: .done), "since \(since)")
        }
    }

    /// #2866: a later dch's state or kind is `unknown`, as a later `prompt` word is; its text is not kept.
    func testALaterReportWordIsUnknown() {
        let s = reported(#","program_status":{"state":"paused","kind":"payment","msg":"m","since":1798060000}"#)?.programStatus
        XCTAssertEqual(s, DchListRow.ProgramStatus(state: .unknown, kind: .unknown, msg: "m", since: 1_798_060_000))
    }

    /// #2866: `state_reason` and `msg` are outside text: one line, no control or bidi character (the hidden characters of
    /// dch's tests/program_status_test.py "# C"), at most 200 characters.
    func testReasonAndMsgAreOneCleanCappedLine() {
        for (raw, want) in [(#"\u202ea\u200b\u2066\ufeff\udb40\udc41bc"#, "abc"), (#" one\u001b[31m\u2028two\n "#, "one[31mtwo"),
                            (String(repeating: "x", count: 200), String(repeating: "x", count: 200)),
                            (String(repeating: "x", count: 5000), String(repeating: "x", count: 199) + "…")] {
            let row = reported(#","state_reason":"\#(raw)","program_status":{"state":"blocked","msg":"\#(raw)"}"#)
            XCTAssertEqual(row?.stateReason, want)
            XCTAssertEqual(row?.programStatus?.msg, want)
        }
    }

    /// `dch -l` labels a session with its alias, else the Claude Code session name
    /// running inside it. The phone shows the same, so an empty alias falls back to
    /// `harness` and only then to the raw socket name.
    func testHarnessNameFillsInForEmptyAlias() {
        let json = """
        [{"name":"prosper-main","alias":"","harness":"prosper","state":"working"},
         {"name":"a","alias":"Agent A","harness":"ignored","state":"idle"},
         {"name":"b","alias":"","harness":"","state":"idle"}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows[0].alias, "prosper")
        XCTAssertEqual(rows[1].alias, "Agent A")   // explicit alias still wins
        XCTAssertEqual(rows[2].alias, "")          // neither: the client shows the name
        XCTAssertEqual(rows.map(\.harness), ["prosper", "ignored", ""], "#1210: kept on its own for the Sidekicks split")
    }

    /// Newer dch counts the live subagents on Claude Code's agent panel; older dch
    /// omits the field, which reads as none rather than failing the row.
    func testParsesAgentCount() {
        let json = """
        [{"name":"a","state":"working","agents":3},
         {"name":"b","state":"idle"}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows[0].agents, 3)
        XCTAssertEqual(rows[1].agents, 0)
    }

    /// #1467 m1: `agents` is dch's unbounded Int: kept to 0...DchListRow.maxAgents at parse, so no sum over the
    /// sessions can overflow; a bool or a non-integer reads as none.
    func testAgentCountIsClampedAtParse() {
        let json = """
        [{"name":"a","agents":9223372036854775807},{"name":"b","agents":-5},{"name":"c","agents":true},
         {"name":"d","agents":1e300},{"name":"e","agents":9999},{"name":"f","agents":10000}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.map(\.name), ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(rows.map(\.agents), [9_999, 0, 0, 0, 9_999, 9_999])
    }

    /// #2087: dch 1.195's `subagents` is the truth when it is an array: its "running" entries, whatever the
    /// panel-scraped `agents` says (0 while the panel is hidden or covered); `agents` only when the key is missing or
    /// not an array. Junk entries (not an object, no state, a non-string state) are not running. The phone's wire
    /// key carries the count.
    func testSubagentsRunningCountWinsOverPanelAgents() {
        let json = """
        [{"name":"a","agents":0,"subagents":[{"id":"1","state":"running"},{"id":"2","state":"done","ended":5},
          {"id":"3","state":"failed","ended":6},{"id":"4","state":"running","row":null}]},
         {"name":"b","agents":3,"subagents":[]},
         {"name":"c","agents":3},
         {"name":"d","agents":4,"subagents":["running",{"id":"5"},{"state":5},{"state":"running"},7,null,[]]},
         {"name":"e","agents":2,"subagents":{"state":"running"}},
         {"name":"f","agents":2,"subagents":null}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.map(\.name), ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(rows.map(\.agents), [2, 0, 3, 1, 2, 2])
        let wire = (try? JSONSerialization.jsonObject(with: DchFrame.listPayload(rows))) as? [[String: Any]] ?? []
        XCTAssertEqual(wire.count, 6)
        XCTAssertEqual(wire.first?["agents"] as? Int, 2, "the phone gets the running count")
        XCTAssertTrue(wire.dropFirst().first?["agents"] == nil, "an empty array is none on the wire too")
    }

    /// #2087: the running count is kept to DchListRow.maxAgents like `agents`.
    func testSubagentsRunningCountIsCapped() {
        let entries = Array(repeating: #"{"state":"running"}"#, count: DchListRow.maxAgents + 1).joined(separator: ",")
        let rows = DchCommand.parseListJSON(Data(#"[{"name":"a","agents":0,"subagents":[\#(entries)]}]"#.utf8))
        XCTAssertEqual(rows.map(\.agents), [DchListRow.maxAgents])
    }

    /// #2130: dch 1.218.0's "background" (turn ended, a background shell still runs) is live like "running"; done, failed
    /// and an unknown state are not.
    func testSubagentsBackgroundCountsAsLive() {
        let json = """
        [{"name":"a","agents":0,"subagents":[{"state":"background"}]},
         {"name":"b","agents":9,"subagents":[{"state":"running"},{"state":"background"},{"state":"done"},{"state":"failed"}]},
         {"name":"c","agents":3,"subagents":[{"state":"paused"},{"state":"Background"},{"state":"done"}]}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.map(\.agents), [1, 2, 0])
    }

    /// #2130: background entries are kept to DchListRow.maxAgents too.
    func testSubagentsBackgroundCountIsCapped() {
        let entries = Array(repeating: #"{"state":"background"}"#, count: DchListRow.maxAgents + 1).joined(separator: ",")
        let rows = DchCommand.parseListJSON(Data(#"[{"name":"a","agents":0,"subagents":[\#(entries)]}]"#.utf8))
        XCTAssertEqual(rows.map(\.agents), [DchListRow.maxAgents])
    }

    /// An older dch prints nothing for `--ls-json` — the caller must see "no rows"
    /// and fall back to the TSV list, not a half-built row.
    /// #2146, red at TIP (no DchListRow.subagents). Mutants sub-keep-all (no state check: a non-object or a state-less
    /// entry kept) and sub-text-uncapped fail here: an entry is kept when it is an object with a string state; each text is
    /// kept within DchShell.maxTextBytes, else ""; `started` only a whole number >= 0; no key or a non-array is nil, [] is [].
    func testSubagentListKeepsWellFormedEntriesAndCapsText() {
        let long = String(repeating: "x", count: DchShell.maxTextBytes + 1)
        let ok = String(repeating: "y", count: DchShell.maxTextBytes)
        let json = """
        [{"name":"a","subagents":[{"id":"s1","type":"worker-opus-medium","description":"Fix the parser","started":100,"state":"running"},
            {"id":"s2","type":"\(long)","description":"\(ok)","started":-4,"state":"background"},
            {"id":"s3","state":"done","started":1.5,"ended":9},{"id":7,"type":true,"started":true,"state":"failed"},
            "running",{"id":"s4"},{"state":5},7,null,[]]},
         {"name":"b","subagents":[]},{"name":"c"},{"name":"d","subagents":{"state":"running"}},{"name":"e","subagents":null}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.count, 5)
        let a = rows.first?.subagents ?? []
        XCTAssertEqual(a.map(\.state), ["running", "background", "done", "failed"], "malformed entries dropped")
        XCTAssertEqual(a.first, DchSubagent(state: "running", id: "s1", type: "worker-opus-medium", description: "Fix the parser", started: 100))
        XCTAssertEqual(a.dropFirst().first?.type, "", "over the cap: dropped, the entry kept")
        XCTAssertEqual(a.dropFirst().first?.description, ok, "at the cap: kept")
        XCTAssertTrue(a.dropFirst().first?.started == nil, "a negative start is unknown")
        XCTAssertTrue(a.dropFirst(2).first?.started == nil, "a fraction is unknown")
        XCTAssertEqual(a.last.map { [$0.id, $0.type] }, ["", ""], "non-string texts are empty")
        XCTAssertTrue(a.last?.started == nil, "a bool is not a start")
        XCTAssertEqual(rows.dropFirst().first?.subagents, [], "[]: none")
        XCTAssertTrue(rows.dropFirst(2).allSatisfy { $0.subagents == nil }, "no key, a non-array, null: unknown")
    }

    /// #2146: the list's live entries are runningSubagents' count over the same array (the header's robot count), for
    /// well-formed, malformed and unknown-state entries alike. Mutant sub-live-running-only (live drops "background") fails.
    func testSubagentListLiveCountEqualsRunningSubagents() throws {
        let arrays = [#"[{"state":"running"},{"state":"background"},{"state":"done"},{"state":"failed"}]"#,
                      #"[{"state":"Background"},{"state":"paused"},{"id":"x"},"running",{"state":"running","started":"5"}]"#,
                      #"[{"state":"background","type":7},{"state":"background"},null]"#, "[]"]
        for text in arrays {
            let v = try JSONSerialization.jsonObject(with: Data(text.utf8))
            XCTAssertEqual(DchSubagent.list(v)?.filter(\.live).count, DchListRow.runningSubagents(v), text)
            let row = DchCommand.parseListJSON(Data(#"[{"name":"a","agents":0,"subagents":\#(text)}]"#.utf8)).first
            XCTAssertEqual(row?.subagents?.filter(\.live).count, row?.agents, text)
        }
    }

    func testEmptyAndGarbageJsonYieldNoRows() {
        XCTAssertTrue(DchCommand.parseListJSON(Data()).isEmpty)
        XCTAssertTrue(DchCommand.parseListJSON(Data("dch: unknown option\n".utf8)).isEmpty)
        XCTAssertTrue(DchCommand.parseListJSON(Data("[{\"alias\":\"no name\"}]".utf8)).isEmpty)
    }

    // MARK: - Session meta (#506, dch 1.22)

    /// The README's exact rows, and a dch 1.21.1 row without either key.
    func testMetaDecodesWithAndWithoutTheKeys() {
        let json = """
        [{"name":"prosper-main","alias":"","harness":"prosper","activity_epoch":1792841476,"state":"working","version":"1.21.1","agents":2,"meta":{"tasks":{"done":485,"total":503,"in_progress":5,"queued":13},"prs":{"open":[],"merged":0}},"meta_epoch":1792841470},
         {"name":"b","alias":"","activity_epoch":1,"state":"idle","meta":{"tasks":{"done":22,"total":26,"in_progress":2,"queued":2},"prs":{"open":[{"url":"https://github.com/o/r/pull/12","repo":"o/r","num":12,"title":"Fix the thing"}],"merged":18}},"meta_epoch":1792841470},
         {"name":"old","alias":"A","activity_epoch":7,"state":"blocked","agents":1},
         {"name":"nul","alias":"","state":"idle","meta":null,"meta_epoch":0}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.map(\.name), ["prosper-main", "b", "old", "nul"])
        XCTAssertEqual(rows[0].meta, DchSessionMeta(openPRs: [], merged: 0), "#772: tasks parses fine and is dropped")
        XCTAssertEqual(rows[0].metaEpoch, 1792841470)
        XCTAssertEqual(rows[0].alias, "prosper")
        XCTAssertEqual(rows[0].agents, 2)
        XCTAssertEqual(rows[1].meta?.openPRs, [DchSessionMeta.PR(url: "https://github.com/o/r/pull/12", repo: "o/r",
                                                                 num: 12, title: "Fix the thing")])
        XCTAssertEqual(rows[1].meta?.merged, 18)
        XCTAssertEqual(rows[2], DchListRow(name: "old", alias: "A", activityEpoch: 7, state: "blocked", agents: 1),
                       "dch 1.21.1: no meta, epoch 0, the rest as before")
        XCTAssertNil(rows[3].meta)
        XCTAssertEqual(rows[3].metaEpoch, 0)
    }

    /// Any program in the session writes meta: a wrong type drops that key only.
    func testWrongTypedMetaKeysDropOnlyThemselves() {
        let json = """
        [{"name":"a","alias":"A","activity_epoch":5,"state":"working","agents":3,"meta_epoch":"soon",
          "meta":{"tasks":{"done":"5","total":true,"in_progress":2.5,"queued":4,"extra":{}},
                  "prs":{"open":[1,"x",{"url":5,"repo":"o/r","num":"7","title":["t"]},{"repo":"o/q","num":3}],"merged":"many"},
                  "unknown":[1,2]}},
         {"name":"b","state":"idle","meta":"not an object"},
         {"name":"c","state":"idle","meta":{"tasks":[],"prs":{"open":{"url":"x"},"merged":2}}}]
        """
        let rows = DchCommand.parseListJSON(Data(json.utf8))
        XCTAssertEqual(rows.map(\.name), ["a", "b", "c"], "no row dropped")
        XCTAssertEqual(rows[0].alias, "A"); XCTAssertEqual(rows[0].activityEpoch, 5)
        XCTAssertEqual(rows[0].state, "working"); XCTAssertEqual(rows[0].agents, 3)
        XCTAssertEqual(rows[0].metaEpoch, 0)
        XCTAssertEqual(rows[0].meta?.openPRs, [.init(url: "", repo: "o/r", num: nil, title: ""),
                                               .init(url: "", repo: "o/q", num: 3, title: "")])
        XCTAssertNil(rows[0].meta?.merged)
        XCTAssertNil(rows[1].meta, "not an object: no meta, row kept")
        XCTAssertEqual(rows[1].state, "idle")
        XCTAssertEqual(rows[2].meta?.openPRs, [])
        XCTAssertEqual(rows[2].meta?.merged, 2)
    }

    func testNegativeMetaCountsClampToZero() {
        let json = """
        [{"name":"a","meta_epoch":-9,"meta":{"tasks":{"done":-1,"total":-2,"in_progress":-3,"queued":-4},
          "prs":{"open":[{"url":"u","repo":"o/r","num":-5,"title":""}],"merged":-6}}}]
        """
        let row = DchCommand.parseListJSON(Data(json.utf8))[0]
        XCTAssertEqual(row.meta?.merged, 0)
        XCTAssertEqual(row.meta?.openPRs.first?.num, 0)
        XCTAssertEqual(row.metaEpoch, 0)
    }

    func testOpenPRListIsCappedAtFiftyOnDecode() {
        let open = (1...60).map { #"{"url":"https://github.com/o/r/pull/\#($0)","repo":"o/r","num":\#($0)}"# }
        let json = #"[{"name":"a","meta":{"prs":{"open":[\#(open.joined(separator: ","))]}}}]"#
        let prs = DchCommand.parseListJSON(Data(json.utf8))[0].meta?.openPRs ?? []
        XCTAssertEqual(prs.count, 50)
        XCTAssertEqual(prs.last?.num, 50)
    }

    /// Only https://github.com/<owner>/<repo>/pull/<digits> opens; everything else is a label.
    func testPullURLAllowlist() {
        func url(_ s: String) -> URL? { DchSessionMeta.PR(url: s, repo: "", num: nil, title: "").pullURL }
        XCTAssertEqual(url("https://github.com/o/r/pull/12"), URL(string: "https://github.com/o/r/pull/12"))
        XCTAssertNotNil(url("https://github.com/acme/web-shop.web2-x_y/pull/12794"))
        XCTAssertNotNil(url("https://github.com/\(String(repeating: "o", count: 39))/\(String(repeating: "r", count: 100))/pull/1"),
                        "GitHub's own limits: owner 39, repo 100")
        for bad in ["http://github.com/o/r/pull/12",            // scheme
                    "HTTPS://github.com/o/r/pull/12",
                    "https://github.com.evil.com/o/r/pull/12",  // lookalike host
                    "https://evilgithub.com/o/r/pull/12",
                    "https://www.github.com/o/r/pull/12",
                    "https://GitHub.com/o/r/pull/12",
                    "https://user@github.com/o/r/pull/12",      // userinfo
                    "https://user:pw@github.com/o/r/pull/12",
                    "https://github.com:443/o/r/pull/12",       // port
                    "https://github.com/o/r/issues/12",         // non-pull path
                    "https://github.com/o/r/pulls/12",
                    "https://github.com/o/r/pull",
                    "https://github.com/o/pull/12",
                    "https://github.com/o/r/pull/12/files",     // extra segment
                    "https://github.com/o/r/pull/12/",
                    "https://github.com//o/r/pull/12",
                    "https://github.com/o/r/pull/12?x=1",       // query
                    "https://github.com/o/r/pull/12?",
                    "https://github.com/o/r/pull/12#x",         // fragment
                    "https://github.com/o/r/pull/12#",
                    "https://github.com/o/r/pull/1a",           // non-digits
                    "https://github.com/o/r/pull/-1",
                    "https://github.com/o/r/pull/%31",
                    "https://github.com/o/r/pull/١٢",
                    "https://github.com/o/r/pull/1234567890",   // longer than any real PR number
                    "https://github.com/\(String(repeating: "o", count: 40))/r/pull/1",   // owner over 39
                    "https://github.com/o/\(String(repeating: "r", count: 101))/pull/1",  // repo over 100
                    "https://github.com/o/../pull/12",
                    "https://github.com/o/r%2Fx/pull/12",
                    "javascript:alert(1)", "file:///etc/passwd", "", "github.com/o/r/pull/12"] {
            XCTAssertNil(url(bad), bad)
        }
    }

    func testPRLabelNamesWhatOpens() {
        typealias PR = DchSessionMeta.PR
        XCTAssertEqual(PR(url: "https://github.com/o/prosper/pull/12", repo: "x/other", num: 99, title: "").label,
                       "prosper#12", "an allowlisted URL is the label's source")
        XCTAssertEqual(PR(url: "http://github.com/o/prosper/pull/12", repo: "o/r", num: 3, title: "").label, "r#3")
        XCTAssertNil(PR(url: "nope", repo: "o/r", num: nil, title: "").label)
        XCTAssertNil(PR(url: "", repo: "", num: 4, title: "").label)
    }

    func testParsesTsvWithoutState() {
        let rows = DchCommand.parseListTSV("a\tAgent A\t1784995163\nb\t\t0\n")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].name, "a")
        XCTAssertEqual(rows[0].alias, "Agent A")
        XCTAssertEqual(rows[0].activityEpoch, 1784995163)
        XCTAssertEqual(rows[0].state, "")   // unknown, and the UI shows nothing for it
        XCTAssertEqual(rows[1].name, "b")
    }

    // MARK: - Remote Terminal list wire (#507)

    private func wire(_ row: DchListRow) -> String {
        let d = try! JSONSerialization.data(withJSONObject: row.metaWire, options: [.sortedKeys])
        return String(decoding: d, as: UTF8.self)
    }

    private func row(_ json: String) -> DchListRow {
        DchCommand.parseListJSON(Data(json.utf8))[0]
    }

    /// The phone gets dch's meta re-encoded from the decode: the PRs Agent Island shows. #772: dch's
    /// tasks parse fine and never reach the wire (iOS #763 stopped reading them).
    func testMetaWireReencodesDecodedMeta() {
        let r = row("""
        [{"name":"a","state":"idle","meta_epoch":1784995200,"meta":{"tasks":{"done":3,"total":7,"in_progress":1,"queued":2,"x":9},
          "prs":{"open":[{"url":"https://github.com/o/prosper/pull/12","repo":"o/prosper","num":12,"title":"Fix it","extra":1}],"merged":4},
          "junk":true}}]
        """)
        XCTAssertEqual(wire(r), #"{"meta":{"prs":{"merged":4,"open":[{"num":12,"repo":"o\/prosper","title":"Fix it","url":"https:\/\/github.com\/o\/prosper\/pull\/12"}]}},"meta_epoch":1784995200}"#)
    }

    /// #2162: prs.open_total (kit 0.4.2) rides to the phone: whole number kept, 0 included, never below the list.
    func testMetaWireCarriesOpenTotal() {
        func total(_ v: String, open: String = "[]") -> Int? {
            let r = row(#"[{"name":"a","meta":{"prs":{"merged":1,"open":"# + open + #","open_total":"# + v + #"}}}]"#)
            return ((r.metaWire["meta"] as? [String: Any])?["prs"] as? [String: Any])?["open_total"] as? Int
        }
        XCTAssertEqual(total("73"), 73, "present: passed through")
        XCTAssertEqual(total("0"), 0, "zero is a count, the key stays")
        XCTAssertTrue(total("true") == nil, "a bool is not a count")
        XCTAssertTrue(total("2.5") == nil, "a fraction is not a count")
        XCTAssertTrue(total(#""7""#) == nil, "a string is not a count")
        XCTAssertEqual(total("-4"), 0, "negative clamps to 0 as count() does")
        let two = #"[{"url":"https://github.com/o/r/pull/1"},{"url":"https://github.com/o/r/pull/2"}]"#
        XCTAssertEqual(total("1", open: two), 2, "below the listed count: raised to it")
        XCTAssertEqual(total("9", open: two), 9)
        XCTAssertEqual(row(#"[{"name":"a","meta":{"prs":{"open":[],"open_total":5}}}]"#).meta?.openTotal, 5)
        let absent = row(#"[{"name":"a","meta":{"prs":{"merged":1}}}]"#)
        XCTAssertTrue(absent.meta?.openTotal == nil, "absent: unknown")
        XCTAssertFalse(wire(absent).contains("open_total"), "absent: no key")
    }

    func testMetaWireOpenTotalAloneKeepsTheMeta() {
        let r = row(#"[{"name":"a","meta_epoch":3,"meta":{"prs":{"open_total":60}}}]"#)
        XCTAssertEqual(wire(r), #"{"meta":{"prs":{"open":[],"open_total":60}},"meta_epoch":3}"#)
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open_total":0}}}]"#)), #"{"meta":{"prs":{"open":[],"open_total":0}}}"#)
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open_total":"x"}}}]"#)), #"{"meta":{"prs":{"open":[]}}}"#,
                       "#2209: a prs object with a bad open_total is a known-empty list: open [], no open_total")
    }

    func testMetaWireAbsentWithoutMeta() {
        var r = row(#"[{"name":"a","state":"idle","meta_epoch":5}]"#)
        XCTAssertNil(r.meta)
        XCTAssertEqual(r.metaEpoch, 5)
        XCTAssertTrue(r.metaWire.isEmpty)
        r.metaEpoch = 0
        r.meta = DchSessionMeta(hasPRs: false)
        XCTAssertTrue(r.metaWire.isEmpty, "an empty meta sends no keys")
    }

    /// #522: no PR fact at all means no meta and no meta_epoch, as with no meta at all. #772: tasks alone counts as
    /// nothing. #2212: PRs the allowlist all dropped are a fact: their count goes out, no rows.
    func testMetaWireAbsentWhenNothingSurvives() {
        let r = row("""
        [{"name":"a","meta_epoch":9,"meta":{"tasks":{"total":"7"},"prs":{"open":[{"url":"javascript:alert(1)","num":1}]}}}]
        """)
        XCTAssertNotNil(r.meta)
        XCTAssertEqual(wire(r), #"{"meta":{"prs":{"open_total":1}},"meta_epoch":9}"#)
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"merged":0}}}]"#)), #"{"meta":{"prs":{"merged":0,"open":[]}}}"#)
        XCTAssertTrue(row(#"[{"name":"a","meta_epoch":9,"meta":{"tasks":{"done":1,"total":2,"in_progress":3,"queued":0}}}]"#).metaWire.isEmpty,
                      "#772: a meta with only tasks sends no meta and no meta_epoch")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"tasks":{},"prs":{"open":[{"url":"https://github.com/o/r/pull/1"}]}}}]"#)),
                       #"{"meta":{"prs":{"open":[{"num":1,"repo":"o\/r","title":"","url":"https:\/\/github.com\/o\/r\/pull\/1"}]}}}"#)
    }

    /// #2209: a known-empty PR list (a prs object, no open PR) goes out as open [] (merged/open_total as known); a meta
    /// without a prs object sends no meta key (unknown, never "none"). #2212: open PRs the allowlist ALL dropped go
    /// out as their count with no open key, never open [].
    func testMetaWireKnownEmptyIsOpenEmptyOthersStayUnknown() {
        let empty = row(#"[{"name":"a","meta_epoch":4,"meta":{"prs":{"open":[]}}}]"#)
        XCTAssertEqual(wire(empty), #"{"meta":{"prs":{"open":[]}},"meta_epoch":4}"#, "known empty: open []")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{}}}]"#)), #"{"meta":{"prs":{"open":[]}}}"#, "prs {} is a prs object")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":[],"merged":3,"open_total":0}}}]"#)),
                       #"{"meta":{"prs":{"merged":3,"open":[],"open_total":0}}}"#, "merged/open_total as known")
        XCTAssertTrue(row(#"[{"name":"a","meta_epoch":4,"meta":{"tasks":{"total":2}}}]"#).metaWire["meta"] == nil,
                      "no prs object: unknown, no key")
        XCTAssertTrue(row(#"[{"name":"a","meta":{"prs":"x"}}]"#).metaWire["meta"] == nil, "prs not an object: unknown")
        let filtered = row(#"[{"name":"a","meta_epoch":4,"meta":{"prs":{"open":[{"url":"javascript:alert(1)","num":1}]}}}]"#)
        XCTAssertEqual(filtered.meta?.openPRs.count, 1)
        XCTAssertEqual(wire(filtered), #"{"meta":{"prs":{"open_total":1}},"meta_epoch":4}"#,
                       "#2212: every open PR dropped by the allowlist: the count, never none")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":[{"url":"javascript:alert(1)"},{"url":"https://github.com/o/r/pull/7","title":"ok"}]}}}]"#)),
                       #"{"meta":{"prs":{"open":[{"num":7,"repo":"o\/r","title":"ok","url":"https:\/\/github.com\/o\/r\/pull\/7"}],"open_total":2}}}"#,
                       "mixed: only the allowlisted one, #2212: the dropped one still counted")
    }

    func testMetaWireDropsNonAllowlistedPRs() {
        let r = row("""
        [{"name":"a","meta":{"prs":{"open":[
          {"url":"javascript:alert(1)","repo":"o/evil","num":1,"title":"x"},
          {"url":"https://github.com/o/r/pull/7","repo":"o/r","title":"ok"},
          {"url":"https://github.com.evil.example/o/r/pull/8","repo":"o/r","num":8,"title":"x"}]}}}]
        """)
        XCTAssertEqual(r.meta?.openPRs.count, 3)
        XCTAssertEqual(wire(r), #"{"meta":{"prs":{"open":[{"num":7,"repo":"o\/r","title":"ok","url":"https:\/\/github.com\/o\/r\/pull\/7"}],"open_total":3}}}"#)
    }

    /// #2212 (QA v960 INFO 3): open PRs the allowlist all dropped never go out as open [] (the phone's "No open pull
    /// requests"), merged or open_total known or not: no open key, open_total = dch's count (the phone's "+N more
    /// open"). A truly empty list stays open []; merged alone is kept.
    func testMetaWireAllowlistEmptiedListIsNotNone() {
        let bad = #"{"url":"javascript:alert(1)","num":1}"#, bad2 = #"{"url":"https://github.com.evil.example/o/r/pull/8"}"#
        let merged = row(#"[{"name":"a","meta_epoch":4,"meta":{"prs":{"open":["# + bad + #"],"merged":4}}}]"#)
        XCTAssertEqual(wire(merged), #"{"meta":{"prs":{"merged":4,"open_total":1}},"meta_epoch":4}"#, "merged known: count, no open []")
        let prs = (merged.metaWire["meta"] as? [String: Any])?["prs"] as? [String: Any]
        XCTAssertTrue(prs?["open"] == nil, "no open key at all")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":["# + bad + #"],"open_total":5}}}]"#)),
                       #"{"meta":{"prs":{"open_total":5}}}"#, "dch's open_total wins over the list")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":["# + bad + "," + bad2 + #"]}}}]"#)),
                       #"{"meta":{"prs":{"open_total":2}}}"#, "nothing else known: still the count, not unknown")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":["# + bad + #",{"url":"https://github.com/o/r/pull/7"}],"open_total":9}}}]"#)),
                       #"{"meta":{"prs":{"open":[{"num":7,"repo":"o\/r","title":"","url":"https:\/\/github.com\/o\/r\/pull\/7"}],"open_total":9}}}"#,
                       "mixed with dch's total: dch's total, not the list's 2")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":[],"merged":3}}}]"#)), #"{"meta":{"prs":{"merged":3,"open":[]}}}"#,
                       "truly empty: open [] stays")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"merged":2}}}]"#)), #"{"meta":{"prs":{"merged":2,"open":[]}}}"#,
                       "merged alone is kept")
        XCTAssertEqual(wire(row(#"[{"name":"a","meta":{"prs":{"open":[{"url":"https://github.com/o/r/pull/7"}]}}}]"#)),
                       #"{"meta":{"prs":{"open":[{"num":7,"repo":"o\/r","title":"","url":"https:\/\/github.com\/o\/r\/pull\/7"}]}}}"#,
                       "nothing dropped: no open_total added")
    }

    /// #2300: the status keys go out under dch's own names with real JSON types; false/unknown stays out.
    func testMetaWireRelaysStatusKeys() {
        let r = row("""
        [{"name":"a","meta":{"prs":{"checked":1784995100,"open":[
         {"url":"https://github.com/o/r/pull/1","repo":"o/r","num":1,"title":"A","ci":"fail","review":"changes_requested","threads":3,
          "draft":true,"mergeable":"conflict","autoMerge":true,"approvers":["alice","bad name","bob"]},
         {"url":"https://github.com/o/r/pull/2","repo":"o/r","num":2,"title":"B","draft":false,"mergeable":"ok","autoMerge":false,"ci":"nope","approvers":[]}]}}}]
        """)
        let w = wire(r)
        for k in [#""checked":1784995100"#, #""ci":"fail""#, #""review":"changes_requested""#, #""threads":3"#, #""draft":true"#,
                  #""mergeable":"conflict""#, #""autoMerge":true"#, #""approvers":["alice","bob"]"#] {
            XCTAssertTrue(w.contains(k), "\(k) in \(w)")
        }
        XCTAssertEqual(w.components(separatedBy: #""draft""#).count, 2, "false draft omitted")
        XCTAssertEqual(w.components(separatedBy: #""autoMerge""#).count, 2)
        XCTAssertEqual(w.components(separatedBy: #""mergeable""#).count, 2)
        XCTAssertEqual(w.components(separatedBy: #""ci""#).count, 2, "unknown ci omitted")
        XCTAssertEqual(w.components(separatedBy: #""approvers""#).count, 2, "empty approvers omitted")
        let none = wire(row(#"[{"name":"a","meta":{"prs":{"open":[{"url":"https://github.com/o/r/pull/2","title":"B"}]}}}]"#))
        XCTAssertFalse(none.contains("checked") || none.contains("ci") || none.contains("threads\""), none)
    }

    /// #2300 (mutant list 2300). `threads` goes out as the unresolved count even when `threads_total` differs (each key on
    /// its own), and `checked` stays on the prs object: one stamp, never copied onto each open row.
    func testMetaWireKeepsThreadsApartFromTotalAndCheckedOffTheRows() {
        let w = wire(row("""
        [{"name":"a","meta":{"prs":{"checked":1784995100,"open":[
         {"url":"https://github.com/o/r/pull/1","repo":"o/r","num":1,"title":"A","threads":2,"threads_total":4},
         {"url":"https://github.com/o/r/pull/2","repo":"o/r","num":2,"title":"B"}]}}}]
        """))
        XCTAssertTrue(w.contains(#""threads":2"#) && w.contains(#""threads_total":4"#), w)
        XCTAssertEqual(w.components(separatedBy: #""checked""#).count, 2, "checked once, on prs: \(w)")
        XCTAssertTrue(w.contains(#""prs":{"checked":1784995100"#), w)
    }

    func testMetaWireTruncatesRepoAndTitle() {
        let repo = String(repeating: "r", count: 100), title = String(repeating: "t", count: 300)
        var r = DchListRow(name: "a", alias: "", activityEpoch: 0, state: "", agents: 0)
        r.meta = DchSessionMeta(openPRs: [.init(url: "https://github.com/o/\(repo)/pull/1", repo: "o/r", num: 1, title: title)])
        let pr = ((r.metaWire["meta"] as? [String: Any])?["prs"] as? [String: Any])?["open"] as? [[String: Any]]
        XCTAssertEqual(pr?.first?["repo"] as? String, "o/" + String(repeating: "r", count: 98))
        XCTAssertEqual(pr?.first?["title"] as? String, String(repeating: "t", count: 200))
    }

    /// #522: the title cap counts unicode scalars, so combining marks cannot grow it:
    /// 300 "e" + U+0301 pairs are 300 Characters but 600 scalars; 200 scalars go out.
    func testMetaWireTitleCapCountsScalars() {
        var r = DchListRow(name: "a", alias: "", activityEpoch: 0, state: "", agents: 0)
        let title = String(repeating: "e\u{301}", count: 300)
        r.meta = DchSessionMeta(openPRs: [.init(url: "https://github.com/o/r/pull/1", repo: "o/r", num: 1, title: title)])
        let pr = ((r.metaWire["meta"] as? [String: Any])?["prs"] as? [String: Any])?["open"] as? [[String: Any]]
        let sent = try? XCTUnwrap(pr?.first?["title"] as? String)
        XCTAssertEqual(sent?.unicodeScalars.count, 200)
        XCTAssertEqual(sent, String(repeating: "e\u{301}", count: 100))
    }

    /// dch's repo/num are untrusted: a chip reading "o/safe#1" must not open evil/x#9.
    func testMetaWireRepoAndNumComeFromURL() {
        let r = row("""
        [{"name":"a","meta":{"prs":{"open":[{"url":"https://github.com/evil/x/pull/9","repo":"o/safe","num":1,"title":"t"}]}}}]
        """)
        XCTAssertEqual(wire(r), #"{"meta":{"prs":{"open":[{"num":9,"repo":"evil\/x","title":"t","url":"https:\/\/github.com\/evil\/x\/pull\/9"}]}}}"#)
    }

    // MARK: - cwd (#877, dch 1.52+ --ls-json, dch serve's listResp)

    private func rows(_ cwd: String) -> [[String: Any]] {
        let row = DchListRow(name: "a", alias: "", activityEpoch: 1, state: "", agents: 0, cwd: cwd)
        return (try? JSONSerialization.jsonObject(with: DchFrame.listPayload([row]))) as? [[String: Any]] ?? []
    }

    /// --ls-json's "cwd": a string, null with no live record, missing from an older dch.
    func testParsesCwd() {
        let json = #"[{"name":"a","cwd":"/Users/me/src"},{"name":"b","cwd":null},{"name":"c"}]"#
        XCTAssertEqual(DchCommand.parseListJSON(Data(json.utf8)).map(\.cwd), ["/Users/me/src", "", ""])
    }

    /// serve.c:374-378@v1.54.0: the key in sorted place, with the other strings' escaping; absent when unknown.
    func testCwdIsOnTheWireWhenKnownAndAbsentOtherwise() {
        let row = DchListRow(name: "a", alias: "A", activityEpoch: 0, state: "idle", agents: 2, cwd: "rel")
        XCTAssertEqual(String(decoding: DchFrame.listPayload([row]), as: UTF8.self),
                       #"[{"agents":2,"alias":"A","cwd":"rel","name":"a","state":"idle"}]"#)
        XCTAssertEqual(rows("/Users/me/src").first?["cwd"] as? String, "/Users/me/src")
        XCTAssertEqual(rows("/w \"q\"\n").first?["cwd"] as? String, "/w \"q\"\n", "escaped as JSON, read back the same")
        XCTAssertEqual(String(decoding: DchFrame.listPayload([DchListRow(name: "a", alias: "", activityEpoch: 0, state: "", agents: 0)]),
                              as: UTF8.self), #"[{"name":"a"}]"#, "unknown: no key, never null or \"\"")
    }

    /// dch serve's cwd[512]: 511 bytes go out, 512 do not. Bytes, not Characters: "/" + 255 "é" is 511 bytes.
    func testCwdBoundIsBytesNotCharacters() {
        let at511 = "/" + String(repeating: "x", count: 510), at512 = "/" + String(repeating: "x", count: 511)
        XCTAssertEqual(rows(at511).first?["cwd"] as? String, at511)
        XCTAssertNil(rows(at512).first?["cwd"])
        let wide511 = "/" + String(repeating: "\u{e9}", count: 255), wide513 = wide511 + "\u{e9}"
        XCTAssertEqual(wide511.utf8.count, 511)
        XCTAssertEqual(rows(wide511).first?["cwd"] as? String, wide511)
        XCTAssertEqual(wide513.count, 257, "257 Characters, 513 bytes")
        XCTAssertNil(rows(wide513).first?["cwd"])
        XCTAssertNil(rows(wide511 + "x").first?["cwd"], "512 bytes")
    }

    /// dch serve checks nothing else: a relative or trailing-slash value goes out as dch gave it.
    func testCwdIsPassedOnAsDchGaveIt() {
        for cwd in ["rel/dir", "/tmp/x/", "/", "~/src"] {
            XCTAssertEqual(rows(cwd).first?["cwd"] as? String, cwd)
        }
    }
}
