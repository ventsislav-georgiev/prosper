import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2159: dch 1.223's `--ls-json` / serve list `schedules` (dch #766), same contract as `questions` (#2138): decoded in
/// DchListRow, carried by the island's cached list, passed to the phone in listPayload. No Mac UI. Fakes only: no dch.
final class SessionSchedulesWireTests: XCTestCase {

    func row(_ value: String?) -> DchListRow? {
        let q = value.map { #","schedules":\#($0)"# } ?? ""
        return DchCommand.parseListJSON(Data(#"[{"name":"api","alias":"","activity_epoch":1,"state":"idle","agents":0\#(q)}]"#.utf8)).first
    }

    func payload(_ rows: [DchListRow], limit: Int = DchFrame.maxListFrame) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: DchFrame.listPayload(rows, limit: limit))) as? [[String: Any]] ?? []
    }

    /// Red at TIP (no DchListRow.schedules). A whole number >= 0 only, capped at maxSchedules; anything else is nil.
    func testParseTable() {
        let table: [(String, String?, Int?)] = [
            ("int", "3", 3), ("zero", "0", 0), ("absent", nil, nil), ("negative", "-1", nil), ("bool", "true", nil),
            ("false", "false", nil), ("string", #""3""#, nil), ("float", "1.5", nil), ("whole float", "2.0", nil),
            ("at cap", "9999", 9_999), ("above cap", "10000", DchListRow.maxSchedules), ("huge", "100000000", DchListRow.maxSchedules),
            ("huge float", "1e30", nil), ("null", "null", nil), ("array", "[1]", nil),
        ]
        for (name, value, want) in table {
            let r = row(value)
            XCTAssertTrue(r != nil, "\(name): the row stays")
            XCTAssertTrue(r?.schedules == want, "\(name): \(String(describing: r?.schedules)) != \(String(describing: want))")
            XCTAssertTrue(r?.questions == nil, "\(name): questions untouched")
        }
        XCTAssertEqual(DchListRow.maxSchedules, 9_999)
    }

    /// Red at TIP (listPayload sends no "schedules"). 0 and 3 go out as whole numbers; nil leaves the key out.
    func testListPayloadSendsTheCountExactlyWhenKnown() {
        func r(_ n: Int?) -> DchListRow {
            var r = DchListRow(name: "api", alias: "", activityEpoch: 0, state: "idle", agents: 0)
            r.schedules = n
            return r
        }
        XCTAssertTrue(payload([r(0)]).first?["schedules"] as? Int == 0, "0 is sent")
        XCTAssertTrue(payload([r(3)]).first?["schedules"] as? Int == 3, "3 is sent")
        XCTAssertTrue(payload([r(nil)]).first?.keys.contains("schedules") == false, "nil leaves the key out")
        XCTAssertTrue(String(decoding: DchFrame.listPayload([r(3)]), as: UTF8.self).contains(#""schedules":3"#), "a whole number")
        XCTAssertEqual(String(decoding: DchFrame.listPayload([r(nil)]), as: UTF8.self), #"[{"name":"api","state":"idle"}]"#,
                       "no key: the frame is the old bytes")
        let parsed = DchCommand.parseListJSON(Data(#"[{"name":"api","state":"idle","schedules":2}]"#.utf8))
        XCTAssertTrue(payload(parsed).first?["schedules"] as? Int == 2, "from dch's --ls-json row")
    }

    /// #1136's frame limit: "harness" is dropped, "schedules" never.
    func testFrameLimitKeepsSchedules() {
        var r = DchListRow(name: "api", alias: "a", activityEpoch: 0, state: "idle", agents: 0, harness: "the harness title")
        r.schedules = 2
        let p = payload([r], limit: 0)
        XCTAssertTrue(p.first?["harness"] == nil, "control: harness dropped")
        XCTAssertTrue(p.first?["schedules"] as? Int == 2, "schedules kept")
    }

    /// The island's cached list (the phone's list without a fork) carries the session's count: 0, 3, nil.
    func testIslandCacheCarriesTheCount() {
        for n in [0, 3, nil] as [Int?] {
            var s = AgentSession(key: AgentSessionKey(dir: "/Users/example/.dch", name: "api"), alias: "", activity: 0,
                                 state: .working, agents: 1, meta: DchSessionMeta(openPRs: [], merged: 2))
            s.schedules = n
            let rows = DchWatchHub.cache(island: [s], dirs: ["/Users/example/.dch"], remote: "/Users/example/.dch")?.rows
            XCTAssertTrue(rows?.first?.schedules == n, "\(String(describing: n))")
        }
    }

    /// AgentIsland.list carries dch's count to the session; a Text Viewer editor session gets none. A fake runner.
    @MainActor
    func testIslandListCarriesTheCountAndAnEditSessionGetsNone() throws {
        let edit = TerminalEditor.sessionName(path: "/Users/example/notes.md")
        let json = "[{\"name\":\"\(edit)\",\"alias\":\"\",\"activity_epoch\":1,\"state\":\"working\",\"agents\":0,\"schedules\":4},"
            + "{\"name\":\"api\",\"alias\":\"\",\"activity_epoch\":1,\"state\":\"working\",\"agents\":0,\"schedules\":4}]"
        let list = AgentIsland.list(dirs: ["/Users/example/.dch"]) { _, _ in Data(json.utf8) }
        XCTAssertTrue(try XCTUnwrap(list.first { $0.key.name == edit }).schedules == nil, "an editor session: none")
        XCTAssertTrue(try XCTUnwrap(list.first { $0.key.name == "api" }).schedules == 4)
    }

    @MainActor
    func testAnsweringKeepsTheCount() {
        var s = AgentSession(key: AgentSessionKey(dir: "/Users/example/.dch", name: "api"), alias: "", activity: 0,
                             state: .working, agents: 1, meta: DchSessionMeta(openPRs: [], merged: 2))
        s.schedules = 5
        XCTAssertTrue(AgentIslandController.answering(s).schedules == 5)
    }
}
