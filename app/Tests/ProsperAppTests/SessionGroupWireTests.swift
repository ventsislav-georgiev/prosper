import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3176: the phone's list frame says each session's "group" and "group_manual" as dch serve does (serve.c:529-537):
/// the name, null for none (manual: Automatic), no key when dch did not say (older than 1.196.0). Fakes only: no dch.
final class SessionGroupWireTests: XCTestCase {
    private static let dir = "/Users/example/.dch"
    private static let edit = TerminalEditor.sessionName(path: "/Users/example/notes.md")
    /// 32 bytes: quotes, a backslash and an emoji.
    private static let odd = #"a"b\c🙂"# + String(repeating: "x", count: 23)

    private func row(_ name: String = "api", group: String?, manual: String?) -> DchListRow {
        DchListRow(name: name, alias: "", activityEpoch: 0, state: "idle", agents: 0, group: group, groupManual: manual)
    }

    private func text(_ rows: [DchListRow]) -> String { String(decoding: DchFrame.listPayload(rows), as: UTF8.self) }

    private func objects(_ data: Data) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }

    /// One row of dch's --ls-json; `keys` is appended as written.
    private func json(_ name: String, _ keys: String) -> String {
        #"{"name":"\#(name)","alias":"","activity_epoch":1,"state":"idle","agents":0\#(keys)}"#
    }

    private func cached(_ sessions: [AgentSession]) -> Data {
        DchWatchHub.cache(island: sessions, dirs: [Self.dir], remote: Self.dir).map { DchFrame.listPayload($0.rows) } ?? Data()
    }

    private func session(group: String?, manual: String?, state: AgentState = .idle) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: Self.dir, name: "api"), alias: "", activity: 0, state: state, agents: 0,
                     group: group, groupManual: manual)
    }

    func testListPayloadSendsNameNullOrNoKey() {
        XCTAssertEqual(text([row(group: "Work", manual: "Work")]),
                       #"[{"group":"Work","group_manual":"Work","name":"api","state":"idle"}]"#)
        XCTAssertEqual(text([row(group: "", manual: "")]),
                       #"[{"group":null,"group_manual":null,"name":"api","state":"idle"}]"#)
        XCTAssertEqual(text([row(group: nil, manual: nil)]), #"[{"name":"api","state":"idle"}]"#, "the old bytes")
        XCTAssertEqual(text([row(group: "Work", manual: nil)]), #"[{"group":"Work","name":"api","state":"idle"}]"#)
        XCTAssertEqual(text([row(group: nil, manual: "Work")]), #"[{"group_manual":"Work","name":"api","state":"idle"}]"#)
    }

    func testAnEditorSessionIsInNoGroup() {
        let want = #"[{"group":null,"group_manual":null,"name":"\#(Self.edit)","state":"idle"}]"#
        XCTAssertEqual(text([row(Self.edit, group: "Work", manual: "Work")]), want)
        XCTAssertEqual(text([row(Self.edit, group: "", manual: "")]), want)
        XCTAssertEqual(text([row(Self.edit, group: nil, manual: nil)]), #"[{"name":"\#(Self.edit)","state":"idle"}]"#,
                       "dch did not say: still no key")
    }

    /// The fork's rows and the island's cached ones: the same bytes, from the same dch output.
    @MainActor
    func testBothPathsSayTheSame() {
        let table: [(keys: String, want: String)] = [
            (#","group":"Work","group_manual":"Work""#, #""group":"Work","group_manual":"Work","#),
            (#","group":"Sidekicks","group_manual":null"#, #""group":"Sidekicks","group_manual":null,"#),
            (#","group":null,"group_manual":null"#, #""group":null,"group_manual":null,"#),
            ("", ""),
        ]
        for (keys, want) in table {
            for name in ["api", Self.edit] {
                let out = "[\(json(name, keys))]"
                let fork = DchFrame.listPayload(DchCommand.parseListJSON(Data(out.utf8)))
                let island = AgentIsland.list(dirs: [Self.dir]) { args, _ in args == ["--ls-json"] ? Data(out.utf8) : nil }
                XCTAssertEqual(island.count, 1, "\(name) \(keys)")
                XCTAssertEqual(cached(island), fork, "\(name) \(keys)")
                let shown = name == Self.edit && !keys.isEmpty ? #""group":null,"group_manual":null,"# : want
                XCTAssertEqual(String(decoding: fork, as: UTF8.self), "[{\(shown)\"name\":\"\(name)\",\"state\":\"idle\"}]")
            }
        }
    }

    @MainActor
    func testANameWithQuotesEmojiAndABackslashArrivesUnchanged() throws {
        XCTAssertEqual(Self.odd.utf8.count, 32)
        let word = String(decoding: try JSONSerialization.data(withJSONObject: Self.odd, options: .fragmentsAllowed), as: UTF8.self)
        let out = "[\(json("api", #","group":\#(word),"group_manual":\#(word)"#))]"
        let fork = DchFrame.listPayload(DchCommand.parseListJSON(Data(out.utf8)))
        let island = AgentIsland.list(dirs: [Self.dir]) { args, _ in args == ["--ls-json"] ? Data(out.utf8) : nil }
        XCTAssertEqual(cached(island), fork)
        XCTAssertEqual(objects(fork).first?["group"] as? String, Self.odd)
        XCTAssertEqual(objects(fork).first?["group_manual"] as? String, Self.odd)
    }

    /// The island publishes a session it is answering as working; its group stays.
    @MainActor
    func testAnAnsweredSessionKeepsItsGroup() {
        let s = AgentIslandController.answering(session(group: "Work", manual: "Work", state: .blocked))
        let o = objects(cached([s])).first
        XCTAssertEqual(o?["group"] as? String, "Work")
        XCTAssertEqual(o?["group_manual"] as? String, "Work")
    }

    /// A move by hand is a new payload: the stream sends it, at most one a second.
    func testAMoveIsSentToTheWatchStream() {
        final class Box: @unchecked Sendable {
            var t: TimeInterval = 0
            var jobs: [(due: TimeInterval, work: @Sendable () -> Void)] = []
            var frames: [Data] = []
        }
        let box = Box()
        let h = DchWatchHub(now: { box.t }, schedule: { delay, work in
            box.jobs.append((box.t + delay, work))
            return {}
        })
        h.remoteDir = { Self.dir }
        h.sidekick = { DchSidekickOps.Value(pattern: "-qa", updated: 0) }
        h.groups = { DchGroupsOps.Value(groups: [], updated: 0) }
        func publish(_ group: String, _ manual: String) {
            h.island(DchWatchHub.cache(island: [session(group: group, manual: manual)], dirs: [Self.dir], remote: Self.dir))
        }
        func lists() -> [Data] { box.frames.filter { $0.first == DchFrame.listResp } }
        publish("", "")
        let sink = NSObject()
        XCTAssertTrue(h.open(ObjectIdentifier(sink), device: "phone",
                             send: { f, done in box.frames.append(f); done() }, close: {}))
        XCTAssertEqual(lists().count, 1)
        box.t = 2
        publish("", "")
        XCTAssertEqual(lists().count, 1, "no change, nothing sent")
        publish("Work", "Work")
        XCTAssertEqual(lists().count, 2)
        box.t = 2.5
        publish("Ops", "Ops")
        XCTAssertEqual(lists().count, 2, "under a second after the last one")
        let due = box.jobs.filter { $0.due == 3 }
        XCTAssertEqual(due.count, 1)
        box.t = 3
        due.first?.work()
        XCTAssertEqual(lists().count, 3)
        XCTAssertTrue(String(decoding: lists().last ?? Data(), as: UTF8.self).contains(#""group":"Ops","group_manual":"Ops""#))
    }

    /// #1136: the frame limit drops "harness" only; 1,000 rows keep both new keys.
    func testTheFrameLimitKeepsTheGroups() {
        let name = String(repeating: "\"", count: 32)
        let rows = (0..<1_000).map { i in
            DchListRow(name: String(format: "s%04d", i), alias: "", activityEpoch: 0, state: "idle", agents: 0,
                       harness: String(repeating: "t", count: 1_000), group: name, groupManual: name)
        }
        XCTAssertGreaterThan(DchFrame.listPayload(rows, limit: DchFrame.maxFrame).count, DchFrame.maxListFrame)
        let got = DchFrame.listPayload(rows)
        XCTAssertLessThanOrEqual(got.count, DchFrame.maxListFrame)
        let o = objects(got)
        XCTAssertEqual(o.count, 1_000)
        XCTAssertEqual(o.filter { $0["group"] as? String == name && $0["group_manual"] as? String == name }.count, 1_000)
        let titled = o.filter { $0["harness"] != nil }.count
        XCTAssertTrue(titled > 0 && titled < 1_000, "\(titled)")
    }
}
