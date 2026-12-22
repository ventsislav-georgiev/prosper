import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2799: the status line's model and effort (dch's `meta.claude`, written by the agent kit) shown when newer than what the
/// transcript says. Every row goes through AgentIsland.list with a fake dch answer and an in-memory transcript: no real
/// dch, transcript or file.
final class AgentModelStatusLineTests: XCTestCase {
    private static let sid = "0b7c2f3e-aaaa-bbbb-cccc-0123456789ab", otherSID = "1b7c2f3e-aaaa-bbbb-cccc-0123456789ab"
    private static let dir = "/Users/example/dch"
    /// 2026-01-01T00:00:00Z; a row's times are seconds after it.
    private static let base = 1_767_225_600

    private static func path(_ sid: String) -> String { "/Users/example/.claude/projects/p/\(sid).jsonl" }

    /// The transcripts, in memory; counts the reads.
    private final class Files: @unchecked Sendable {
        private let lock = NSLock()
        private var data: [String: Data] = [:]
        private var count = 0
        var reads: Int { lock.withLock { count } }
        func set(_ sid: String, _ lines: [Data]) { lock.withLock { data[AgentModelStatusLineTests.path(sid)] = lines.reduce(Data(), +) } }
        var io: AgentModelEffort.IO {
            AgentModelEffort.IO(
                size: { [self] p in lock.withLock { data[p].map { UInt64($0.count) } } },
                read: { [self] p, off, len in
                    lock.withLock {
                        count += 1
                        guard let d = data[p], off <= UInt64(d.count), len <= d.count - Int(off) else { return nil }
                        return d.subdata(in: Int(off)..<(Int(off) + len))
                    }
                })
        }
    }

    // MARK: - Transcript lines and list answers

    private func stamp(_ s: Int, _ fraction: String = ".000") -> String {
        String(Date(timeIntervalSince1970: TimeInterval(Self.base + s)).ISO8601Format().dropLast()) + fraction + "Z"
    }

    private func line(_ o: [String: Any], _ time: Any?) -> Data {
        var o = o
        if let time { o["timestamp"] = time }
        return try! JSONSerialization.data(withJSONObject: o) + Data("\n".utf8)
    }

    private func answer(_ model: String, _ effort: String?, at time: Any?) -> Data {
        var o: [String: Any] = ["type": "assistant", "message": ["model": model, "role": "assistant"]]
        if let effort { o["effort"] = effort }
        return line(o, time)
    }

    private func said(_ text: String, at time: Any?) -> Data {
        line(["type": "user", "message": ["role": "user", "content": "<local-command-stdout>\(text)</local-command-stdout>"]], time)
    }

    private func claude(_ model: String, _ effort: String?, at s: Int, sid: String = AgentModelStatusLineTests.sid) -> [String: Any] {
        var o: [String: Any] = ["claude_session_id": sid, "model": model, "at": Self.base + s]
        if let effort { o["effort"] = effort }
        return o
    }

    private static var prs: [String: Any] { ["open": [["url": "https://github.com/example/api/pull/7", "repo": "api", "num": 7,
                                                       "title": "t"] as [String: Any]], "merged": 2] }

    /// The next list answer for the one session, over `rows`. `sid` nil: dch names no Claude session.
    private func list(_ f: Files, _ rows: [AgentSession] = [], sid: String? = AgentModelStatusLineTests.sid, state: String = "idle",
                      name: String = "api", claude: Any? = nil, prs: Any? = nil) -> [AgentSession] {
        var o: [String: Any] = ["name": name, "alias": "", "activity_epoch": 1, "state": state, "version": "1.240.0", "agents": 0]
        if let sid { o["claude_session_id"] = sid; o["transcript_path"] = Self.path(sid) }
        var meta: [String: Any] = [:]
        if let claude { meta["claude"] = claude }
        if let prs { meta["prs"] = prs }
        if !meta.isEmpty { o["meta"] = meta }
        let json = try! JSONSerialization.data(withJSONObject: [o])
        return AgentIsland.list(dirs: [Self.dir], keeping: rows, run: { _, _ in json }, modelIO: f.io)
    }

    /// "model effort" as the row holds them, "-" for none.
    private func shown(_ rows: [AgentSession]) -> String {
        guard rows.count == 1, let s = rows.first else { return "\(rows.count) rows" }
        return "\(s.model ?? "-") \(s.effort ?? "-")"
    }

    // MARK: - A restart, and time

    /// The entry's case: idle, the transcript unchanged, only `claude` new. No file is read for it.
    func testARestartWithAnotherEffortShowsOnTheNextListOfAnIdleRow() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "medium", at: stamp(100))])
        var rows = list(f, claude: claude("claude-opus-5-6", "medium", at: 50))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 medium")
        let reads = f.reads, before = rows
        rows = list(f, rows, claude: claude("claude-opus-5-6", "high", at: 200))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high")
        XCTAssertEqual(f.reads, reads, "no file read")
        XCTAssertTrue(rows != before, "the row differs, so its views redraw")
        XCTAssertEqual(rows.first.map { AgentSidebar.row($0, details: .all, now: 1).modelText }, "Opus 5.6 · high")
    }

    func testARestartWithAnotherModelShows() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "medium", at: stamp(100))])
        let rows = list(f, list(f), claude: claude("claude-sonnet-5-1", "medium", at: 200))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 medium")
    }

    /// Older than the answer, the same second (also with the answer later within it), and one second later.
    func testTheStatusWinsOnlyWhenLaterInWholeSeconds() {
        for (at, fraction, want) in [(99, ".000", "claude-opus-5-6 medium"), (100, ".000", "claude-opus-5-6 medium"),
                                     (100, ".900", "claude-opus-5-6 medium"), (101, ".900", "claude-sonnet-5-1 high")] {
            let f = Files()
            f.set(Self.sid, [answer("claude-opus-5-6", "medium", at: stamp(100, fraction))])
            XCTAssertEqual(shown(list(f, claude: claude("claude-sonnet-5-1", "high", at: at))), want, "at \(at), answer 100\(fraction)")
        }
        let plain = Files()   // no fraction in the line's time
        plain.set(Self.sid, [answer("claude-opus-5-6", "medium", at: stamp(100, ""))])
        XCTAssertEqual(shown(list(plain, claude: claude("claude-opus-5-6", "high", at: 101))), "claude-opus-5-6 high")
    }

    /// A switch is dated by its own line, each field apart from the answer before it.
    func testASwitchIsComparedByItsOwnTimePerField() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "medium", at: stamp(100)), said("Set effort level to low", at: stamp(300))])
        XCTAssertEqual(shown(list(f, claude: claude("claude-sonnet-5-1", "high", at: 200))), "claude-sonnet-5-1 low",
                       "older than the effort switch, newer than the answer's model")
        XCTAssertEqual(shown(list(f, claude: claude("claude-sonnet-5-1", "high", at: 301))), "claude-sonnet-5-1 high")
        f.set(Self.sid, [answer("claude-opus-5-6", "medium", at: stamp(100)), said("Set model to `Haiku 5`", at: stamp(300))])
        XCTAssertEqual(shown(list(f, claude: claude("claude-opus-5-6", "high", at: 200))), "claude-haiku-5 high",
                       "older than the model switch, newer than the answer's effort")
        // Two switches and no answer: the newest one's time counts.
        f.set(Self.sid, [said("Set effort level to low", at: stamp(100)), said("Set effort level to max", at: stamp(300)),
                         said("Set model to `Haiku 5`", at: stamp(300))])
        XCTAssertEqual(shown(list(f, claude: claude("claude-opus-5-6", "high", at: 200))), "claude-haiku-5 max")
        XCTAssertEqual(shown(list(f, claude: claude("claude-opus-5-6", "high", at: 301))), "claude-opus-5-6 high")
    }

    /// A line with no readable time keeps winning, as before.
    func testAValueWithNoReadableTimeKeepsWinning() {
        for time in [nil, "yesterday", "", 1_767_225_700] as [Any?] {
            let f = Files()
            f.set(Self.sid, [answer("claude-opus-5-6", "medium", at: time)])
            XCTAssertEqual(shown(list(f, claude: claude("claude-sonnet-5-1", "high", at: 900))), "claude-opus-5-6 medium", "\(String(describing: time))")
        }
    }

    // MARK: - A status value is never the transcript's

    /// high, medium, high again over one unchanged file: each shows, and the transcript's own value comes back.
    func testStatusValuesReplaceOneAnotherOverAnUnchangedFile() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        var rows = list(f)
        for (at, effort) in [(200, "high"), (300, "medium"), (400, "high")] {
            rows = list(f, rows, claude: claude("claude-opus-5-6", effort, at: at))
            XCTAssertEqual(shown(rows), "claude-opus-5-6 \(effort)")
            XCTAssertTrue(rows.first?.said == AgentTranscriptSaid(model: "claude-opus-5-6", effort: "low", modelAt: Self.base + 100,
                                                                  effortAt: Self.base + 100, effortModel: "claude-opus-5-6"), "the transcript's values stay its own")
        }
        rows = list(f, rows, claude: claude("claude-opus-5-6", "max", at: 90))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high", "an older set is ignored")
    }

    func testStatusThenANewerAnswerThenANewerStatus() {
        let f = Files()
        let first = answer("claude-opus-5-6", "low", at: stamp(100))
        f.set(Self.sid, [first])
        var rows = list(f, list(f), claude: claude("claude-opus-5-6", "high", at: 200))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high")
        f.set(Self.sid, [first, answer("claude-sonnet-5-1", "medium", at: stamp(300))])
        rows = list(f, rows, claude: claude("claude-opus-5-6", "high", at: 200))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 medium")
        rows = list(f, rows, claude: claude("claude-sonnet-5-1", "max", at: 400))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 max")
    }

    /// A read that finds nothing keeps the transcript's own earlier values, not the shown ones; an effort switch alone
    /// takes the switch's time and the known model keeps its own.
    func testAReadThatFindsNothingKeepsTheTranscriptsValuesAndTimes() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        var rows = list(f, list(f), claude: claude("claude-sonnet-5-1", "high", at: 200))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 high")
        f.set(Self.sid, [line(["type": "user", "message": ["content": "hi"]], stamp(250))])
        rows = list(f, rows, claude: claude("claude-sonnet-5-1", "high", at: 90))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 high")
        XCTAssertTrue(rows.first?.said == AgentTranscriptSaid(model: "claude-opus-5-6", effort: "low", modelAt: Self.base + 100,
                                                              effortAt: Self.base + 100, effortModel: "claude-opus-5-6"))
        f.set(Self.sid, [said("Set effort level to max", at: stamp(300))])
        rows = list(f, rows, claude: claude("claude-sonnet-5-1", "high", at: 200))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 max")
    }

    /// A working row whose transcript had no answer yet is read again though the status line already filled the badge.
    func testAWorkingRowWithOnlyAStatusValueIsStillReadAgain() {
        let f = Files()
        let user = line(["type": "user", "message": ["content": "hi"]], stamp(100))
        f.set(Self.sid, [user])
        var rows = list(f, state: "working", claude: claude("claude-opus-5-6", "high", at: 50))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high")
        f.set(Self.sid, [user, answer("claude-sonnet-5-1", "low", at: stamp(110))])
        rows = list(f, rows, state: "working", claude: claude("claude-opus-5-6", "high", at: 50))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 low")
    }

    /// Two pushes can land out of order: for one session id the later `at` stays.
    func testAnOlderSetOfTheSameSessionNeverReplacesALaterOne() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        var rows = list(f, claude: claude("claude-opus-5-6", "high", at: 400))
        rows = list(f, rows, claude: claude("claude-opus-5-6", "medium", at: 300))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high")
    }

    // MARK: - Whose status it is

    func testABrandNewSessionShowsTheStatusWithNoAnswerAndNoFile() {
        let f = Files()   // the transcript is mapped, not there yet
        var rows = list(f, claude: claude("claude-opus-5-6", "high", at: 10))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high")
        XCTAssertEqual(rows.first.map { AgentSidebar.row($0, details: .all, now: 1).modelText }, "Opus 5.6 · high")
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(20))])
        rows = list(f, rows, claude: claude("claude-opus-5-6", "high", at: 10))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 low", "the first answer is read")
    }

    /// After /clear the row has a new id: neither the old id's status in dch's meta nor a kept one is used.
    func testAnotherSessionsStatusIsNeverUsed() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        f.set(Self.otherSID, [answer("claude-haiku-5", nil, at: stamp(300))])
        let old = claude("claude-opus-5-6", "max", at: 900)
        var rows = list(f, claude: old)
        XCTAssertEqual(shown(rows), "claude-opus-5-6 max")
        XCTAssertEqual(shown(list(f, rows, sid: Self.otherSID, claude: claude("claude-sonnet-5-1", "high", at: 400, sid: Self.otherSID))),
                       "claude-sonnet-5-1 high", "the new id's set replaces at once, though its at is earlier")
        XCTAssertEqual(shown(list(f, rows, sid: Self.otherSID, claude: old)), "claude-haiku-5 -")
        rows = list(f, rows, sid: Self.otherSID)
        XCTAssertEqual(shown(rows), "claude-haiku-5 -")
        XCTAssertTrue(rows.first?.meta?.claude == nil, "the old id's value is dropped")
        rows = list(f, rows, sid: Self.otherSID, claude: claude("claude-sonnet-5-1", "high", at: 400, sid: Self.otherSID))
        XCTAssertEqual(shown(rows), "claude-sonnet-5-1 high")
    }

    /// No mapping: a new row shows nothing; a carried one keeps its label (#1267), and the value it carried is not the
    /// transcript's when the mapping is back.
    func testNoMappingUsesNoStatusAndACarriedValueIsNotTheTranscripts() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        let high = claude("claude-opus-5-6", "high", at: 200)
        XCTAssertEqual(shown(list(f, sid: nil, claude: high)), "- -")
        var rows = list(f, list(f, claude: high), sid: nil, claude: claude("claude-opus-5-6", "max", at: 300))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high", "kept as shown, no new status taken")
        XCTAssertTrue(rows.first.map { $0.said == nil && $0.modelCarried == 1 } == true)
        rows = list(f, rows, claude: claude("claude-opus-5-6", "max", at: 90))
        XCTAssertEqual(shown(rows), "claude-opus-5-6 max", "the set at 300 is held")
        XCTAssertEqual(rows.first?.said?.effort, "low")
    }

    func testAnEditSessionUsesNoStatus() {
        let f = Files()
        let name = TerminalEditor.prefix + "a-0123456789abcdef"
        XCTAssertTrue(TerminalEditor.isEditSession(name))
        XCTAssertEqual(shown(list(f, name: name, claude: claude("claude-opus-5-6", "high", at: 10))), "- -")
    }

    // MARK: - No effort

    func testAStatusWithNoEffort() {
        let table: [(String, String?, String?, Int, String)] = [
            // (status model, transcript effort, status effort, at, want) over an Opus 5.6 answer at 100
            ("claude-opus-5-6", "low", nil, 200, "claude-opus-5-6 low"),              // the same model: never cleared
            ("claude-opus-5-6-20260101", "low", nil, 200, "claude-opus-5-6-20260101 low"),   // the same model, dated
            ("claude-haiku-5", "low", nil, 200, "claude-haiku-5 -"),                  // another model: the old effort goes
            ("claude-haiku-5", "low", nil, 100, "claude-opus-5-6 low"),               // a tie changes nothing
            ("claude-opus-5-6", nil, "high", 50, "claude-opus-5-6 high"),             // no transcript effort: the status one
            ("claude-sonnet-5-1", nil, "high", 50, "claude-opus-5-6 -"),              // never beside a newer other model
            ("claude-sonnet-5-1", nil, "high", 200, "claude-sonnet-5-1 high"),
        ]
        for (model, effort, status, at, want) in table {
            let f = Files()
            f.set(Self.sid, [answer("claude-opus-5-6", effort, at: stamp(100))])
            XCTAssertEqual(shown(list(f, claude: claude(model, status, at: at))), want, "\(model) \(status ?? "-") at \(at)")
        }
        // An effort switched after the status line's set stays, whatever its model.
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100)), said("Set effort level to max", at: stamp(300))])
        XCTAssertEqual(shown(list(f, claude: claude("claude-haiku-5", nil, at: 200))), "claude-haiku-5 max")
    }

    // MARK: - #2805: whose effort it is

    /// The entry's case, over list answers: an answer with an effort, /model to one that has none, then its status set.
    func testAStatusWithNoEffortDropsTheEffortOfTheModelBeforeASwitch() {
        let f = Files()
        let first = answer("claude-opus-5-6", "high", at: stamp(100))
        f.set(Self.sid, [first])
        let old = claude("claude-opus-5-6", "high", at: 90)
        var rows = list(f, claude: old)
        XCTAssertEqual(shown(rows), "claude-opus-5-6 high")
        f.set(Self.sid, [first, said("Set model to `Haiku 5`", at: stamp(200))])
        rows = list(f, rows, claude: old)
        XCTAssertEqual(shown(rows), "claude-haiku-5 high", "no newer status set yet: as before")
        XCTAssertTrue(rows.first?.said == AgentTranscriptSaid(model: "claude-haiku-5", effort: "high", modelAt: Self.base + 200,
                                                              effortAt: Self.base + 100, effortModel: "claude-opus-5-6"))
        let reads = f.reads
        rows = list(f, rows, claude: claude("claude-haiku-5", nil, at: 201))
        XCTAssertEqual(shown(rows), "claude-haiku-5 -")
        XCTAssertEqual(f.reads, reads, "from the kept values, no file read")
        XCTAssertEqual(rows.first.map { AgentSidebar.row($0, details: .all, now: 1).modelText }, "Haiku 5")
        XCTAssertEqual(shown(list(f, rows, claude: claude("claude-haiku-5", "low", at: 300))), "claude-haiku-5 low")
    }

    /// Lines in file order, then one status set with no effort at 400 unless given.
    func testAStatusWithNoEffortKeepsOnlyAnEffortOfItsOwnOrAnUnknownModel() {
        let opus = answer("claude-opus-5-6", "high", at: stamp(100))
        func model(_ name: String, _ s: Int) -> Data { said("Set model to `\(name)`", at: stamp(s)) }
        func effort(_ level: String, _ s: Int) -> Data { said("Set effort level to \(level)", at: stamp(s)) }
        let table: [(String, [Data], String, Int, String)] = [
            ("/effort after /model is the new model's", [opus, model("Haiku 5", 200), effort("max", 300)], "claude-haiku-5", 400, "claude-haiku-5 max"),
            ("/effort before /model is the old model's", [opus, effort("max", 200), model("Haiku 5", 300)], "claude-haiku-5", 400, "claude-haiku-5 -"),
            ("/effort between two /model lines is the first one's", [opus, model("Sonnet 5.1", 200), effort("max", 250), model("Haiku 5", 300)],
             "claude-sonnet-5-1", 400, "claude-sonnet-5-1 max"),
            ("the same, status of the second", [opus, model("Sonnet 5.1", 200), effort("max", 250), model("Haiku 5", 300)],
             "claude-haiku-5", 400, "claude-haiku-5 -"),
            ("/effort after two /model lines is the last one's", [opus, model("Sonnet 5.1", 200), model("Haiku 5", 250), effort("max", 300)],
             "claude-haiku-5", 400, "claude-haiku-5 max"),
            ("/effort with no /model is the answer's", [opus, effort("max", 200)], "claude-opus-5-6", 400, "claude-opus-5-6 max"),
            ("the same model", [opus], "claude-opus-5-6", 400, "claude-opus-5-6 high"),
            ("the same model, dated", [opus, model("Opus 5.6", 200)], "claude-opus-5-6-20260101", 400, "claude-opus-5-6-20260101 high"),
            ("an unknown effort model, the status's model", [effort("max", 200), model("Haiku 5", 300)], "claude-haiku-5", 400, "claude-haiku-5 max"),
            ("an unknown effort model, another model", [effort("max", 200), model("Haiku 5", 300)], "claude-sonnet-5-1", 400, "claude-sonnet-5-1 -"),
            ("no model anywhere", [effort("max", 200)], "claude-haiku-5", 400, "claude-haiku-5 max"),
            ("/model and /effort alone", [model("Haiku 5", 200), effort("max", 300)], "claude-sonnet-5-1", 400, "claude-sonnet-5-1 -"),
            ("/effort between two /model lines, no answer", [model("Sonnet 5.1", 200), effort("max", 250), model("Haiku 5", 300)],
             "claude-haiku-5", 400, "claude-haiku-5 -"),
            ("a restart to a third model", [opus, model("Haiku 5", 200)], "claude-sonnet-5-1", 400, "claude-sonnet-5-1 -"),
            ("a restart back to the effort's model", [opus, model("Haiku 5", 200)], "claude-opus-5-6", 400, "claude-opus-5-6 high"),
            ("a set between the answer and /model", [opus, model("Haiku 5", 300)], "claude-sonnet-5-1", 200, "claude-haiku-5 -"),
            ("a set older than the effort", [opus, model("Haiku 5", 200)], "claude-haiku-5", 100, "claude-haiku-5 high"),
        ]
        for (why, lines, status, at, want) in table {
            let f = Files()
            f.set(Self.sid, lines)
            XCTAssertEqual(shown(list(f, claude: claude(status, nil, at: at))), want, why)
        }
    }

    /// #2468's kept values: an effort switch alone belongs to the known model; a read that finds nothing keeps the
    /// effort's own model.
    func testKeptValuesKeepTheModelOfTheEffort() {
        let f = Files()
        let first = [answer("claude-opus-5-6", "high", at: stamp(100)), said("Set model to `Haiku 5`", at: stamp(200))]
        f.set(Self.sid, first)
        let known = list(f)
        f.set(Self.sid, [line(["type": "user", "message": ["content": "hi"]], stamp(250))])
        let nothing = list(f, known)
        XCTAssertEqual(nothing.first?.said?.effortModel, "claude-opus-5-6")
        XCTAssertEqual(shown(list(f, nothing, claude: claude("claude-haiku-5", nil, at: 400))), "claude-haiku-5 -")
        f.set(Self.sid, [said("Set effort level to max", at: stamp(300))])
        let kept = list(f, known)
        XCTAssertEqual(kept.first?.said?.effortModel, "claude-haiku-5")
        XCTAssertEqual(shown(list(f, kept, claude: claude("claude-haiku-5", nil, at: 400))), "claude-haiku-5 max")
        XCTAssertEqual(shown(list(f, kept, claude: claude("claude-opus-5-6", nil, at: 400))), "claude-opus-5-6 -")
    }

    /// An answer with no effort names no effort model.
    func testNoEffortHasNoEffortModel() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", nil, at: stamp(100))])
        XCTAssertTrue(list(f).first?.said == AgentTranscriptSaid(model: "claude-opus-5-6", effort: nil, modelAt: Self.base + 100))
    }

    /// QA note n1 on #2797: wording for a 1M model this reader does not know leaves the badge old; the status corrects it.
    func testAStatusCorrectsTheBadgeAfterASwitchWithUnknownWording() {
        let f = Files()
        f.set(Self.sid, [answer("claude-sonnet-5-1", "high", at: stamp(100)), said("Set model to something not known", at: stamp(200))])
        XCTAssertEqual(shown(list(f)), "claude-sonnet-5-1 high")
        XCTAssertEqual(shown(list(f, claude: claude("claude-opus-5-6[1m]", "high", at: 201))), "claude-opus-5-6 high")
    }

    // MARK: - prs and claude, each on its own

    func testPRsAndClaudeEachKeepTheOther() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        var rows = list(f, claude: claude("claude-opus-5-6", "high", at: 200), prs: Self.prs)
        func check(_ effort: String, _ why: String) {
            XCTAssertEqual(shown(rows), "claude-opus-5-6 \(effort)", why)
            XCTAssertEqual(rows.first?.meta?.openPRs.map(\.num), [7], why)
            XCTAssertEqual(rows.first?.meta?.merged, 2, why)
        }
        check("high", "both")
        rows = list(f, rows, prs: Self.prs)
        check("high", "an older kit wrote meta: claude missing")
        rows = list(f, rows)
        check("high", "no meta at all")
        rows = list(f, rows, claude: claude("claude-opus-5-6", "max", at: 300))
        check("max", "claude without prs: the PRs stay, and the old claude does not come back")
        rows = list(f, rows, claude: ["claude_session_id": 5])
        check("max", "a bad claude is a missing one")
        rows = list(f, rows, sid: nil)
        rows = list(f, rows)
        check("max", "kept through an answer with no mapping")
        // Claude alone, then missing: kept with no PR facts made up.
        var alone = list(f, claude: claude("claude-opus-5-6", "high", at: 200))
        alone = list(f, alone)
        XCTAssertEqual(shown(alone), "claude-opus-5-6 high")
        XCTAssertEqual(alone.first?.meta?.hasPRs, false)
        XCTAssertTrue(list(f).first?.meta == nil, "nothing known: no meta, as before")
        // Another process's claude beside a kept one of the row's own session: the row's own stays.
        alone = list(f, alone, claude: claude("claude-haiku-5", nil, at: 500, sid: Self.otherSID))
        XCTAssertEqual(shown(alone), "claude-opus-5-6 high")
    }

    // MARK: - Decode

    private func decoded(_ claude: Any, prs: Any? = nil) -> DchSessionMeta? {
        var o: [String: Any] = ["claude": claude]
        if let prs { o["prs"] = prs }
        // Through JSON text, so numbers and bools arrive as dch's bytes give them.
        let json = try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: o))
        return DchSessionMeta(json: json, now: TimeInterval(Self.base))
    }

    func testDecodeIsAllOrNothingForTheIdTheModelAndTheTime() {
        let good = claude("claude-opus-5-6", "high", at: 0)
        func with(_ k: String, _ v: Any?) -> [String: Any] { var o = good; o[k] = v; return o }
        let want = DchSessionMeta.Claude(sessionID: Self.sid, model: "claude-opus-5-6", effort: "high", at: Self.base)
        XCTAssertTrue(decoded(good)?.claude == want)
        XCTAssertTrue(decoded(with("model", "claude-opus-5-6[1m]"))?.claude == want, "one suffix is dropped")
        XCTAssertTrue(decoded(with("model", String(repeating: "m", count: 128)))?.claude != nil)
        for at in [0, Self.base + 3600] { XCTAssertEqual(decoded(with("at", at))?.claude?.at, at) }
        let bad: [(String, Any?)] = [
            ("claude_session_id", nil), ("claude_session_id", ""), ("claude_session_id", 5), ("claude_session_id", true), ("claude_session_id", NSNull()),
            ("model", nil), ("model", ""), ("model", 5), ("model", true), ("model", ["id": "claude-opus-5-6"]),
            ("model", "claude opus"), ("model", "claude-opus-5-6\u{202E}"), ("model", "claude-opus-5-6[1m][2m]"),
            ("model", "claude-opus-5-6[]"), ("model", String(repeating: "m", count: 129)),
            ("at", nil), ("at", true), ("at", "1767225600"), ("at", 1.5), ("at", -1), ("at", Self.base + 3601), ("at", 1e30), ("at", NSNull()),
        ]
        for (k, v) in bad {
            let m = decoded(with(k, v), prs: Self.prs)
            XCTAssertTrue(m?.claude == nil, "\(k) \(String(describing: v))")
            XCTAssertEqual(m?.openPRs.count, 1, "the PRs stand")
        }
        var oldKey = with("claude_session_id", nil)
        oldKey["session_id"] = Self.sid
        let ignored = decoded(oldKey, prs: Self.prs)
        XCTAssertTrue(ignored?.claude == nil, "nothing reads session_id")
        XCTAssertEqual(ignored?.openPRs.count, 1, "the PRs stand")
        for v in ["x", 5, true, [good], NSNull()] as [Any] { XCTAssertTrue(decoded(v)?.claude == nil, "\(v)") }
        for e in ["turbo", "HIGH", "", 5, true, NSNull()] as [Any] {
            XCTAssertTrue(decoded(with("effort", e))?.claude == DchSessionMeta.Claude(sessionID: Self.sid, model: "claude-opus-5-6",
                                                                                     effort: nil, at: Self.base), "\(e)")
        }
        for level in AgentModelEffort.levelOrder { XCTAssertEqual(decoded(with("effort", level))?.claude?.effort, level) }
        // Bad PRs leave claude standing.
        let m = decoded(good, prs: "none")
        XCTAssertTrue(m?.claude == want && m?.hasPRs == false)
    }

    // MARK: - The phone

    private func phoneRow(_ rows: [AgentSession]) -> [String: Any]? {
        guard let c = DchWatchHub.cache(island: rows, dirs: [Self.dir], remote: Self.dir) else { return nil }
        let list = try? JSONSerialization.jsonObject(with: DchFrame.listPayload(c.rows))
        return ((list as? [[String: Any]]) ?? ((list as? [String: Any])?["sessions"] as? [[String: Any]]))?.first
    }

    /// The phone gets the corrected values in the row's own keys, and never a `claude` key or an empty PR list for it.
    func testThePhoneGetsTheShownValuesAndNoClaudeKey() {
        let f = Files()
        f.set(Self.sid, [answer("claude-opus-5-6", "low", at: stamp(100))])
        let alone = phoneRow(list(f, claude: claude("claude-sonnet-5-1", "high", at: 200)))
        XCTAssertEqual(alone?["model"] as? String, "Sonnet 5.1")
        XCTAssertEqual(alone?["effort"] as? String, "high")
        XCTAssertTrue(alone != nil && alone?["meta"] == nil, "only claude: no meta key, never \"no pull requests\"")
        let both = phoneRow(list(f, claude: claude("claude-sonnet-5-1", "high", at: 200), prs: Self.prs))
        XCTAssertEqual((both?["meta"] as? [String: Any]).map { $0.keys.sorted() }, ["prs"])
    }
}
