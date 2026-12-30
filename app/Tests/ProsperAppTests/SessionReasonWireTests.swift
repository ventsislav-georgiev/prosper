import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3342: the list frame Prosper serves says who is in front (`claude_foreground`) and why a session waits
/// (`state_reason`), as dch serve's does. Fakes only: no dch, no socket.
final class SessionReasonWireTests: XCTestCase {
    private static let dir = "/Users/example/.dch-3342"
    private static let edit = TerminalEditor.sessionName(path: "/Users/example/notes.md")

    override func tearDown() {
        // AgentIsland's mapping records each answer for the extension feeds: this class's dir leaves them.
        let others = ExtensionFeedIslandRows.shared.snapshotByDir().map(\.dir).filter { $0 != Self.dir }
        ExtensionFeedIslandRows.shared.prune(keeping: others)
        super.tearDown()
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// One `--ls-json` row; `keys` are written as given, after a comma.
    private func json(_ name: String = "api", _ keys: String...) -> String {
        #"{"name":"\#(name)","alias":"","activity_epoch":0,"state":"blocked","agents":0"# + keys.map { "," + $0 }.joined() + "}"
    }

    private func fork(_ rows: String...) -> Data {
        DchFrame.listPayload(DchCommand.parseListJSON(Data("[\(rows.joined(separator: ","))]".utf8)))
    }

    private func island(_ rows: String...) -> Data {
        let out = Data("[\(rows.joined(separator: ","))]".utf8)
        let sessions = AgentIsland.list(dirs: [Self.dir]) { args, _ in args == ["--ls-json"] ? out : nil }
        return DchWatchHub.cache(island: sessions, dirs: [Self.dir], remote: Self.dir).map { DchFrame.listPayload($0.rows) } ?? Data()
    }

    private func row(_ name: String = "api", reason: String? = nil, front: Bool? = nil, title: String = "") -> DchListRow {
        DchListRow(name: name, alias: "", activityEpoch: 0, state: "blocked", agents: 0, harness: title, stateReason: reason,
                   claudeForeground: front)
    }

    /// What dch lists is passed on; anything but a JSON true or false is no key, never a guess.
    func testTheForegroundIsSentOnlyWhenDchGaveABool() {
        for (value, want) in [("true", #""claude_foreground":true,"#), ("false", #""claude_foreground":false,"#),
                              ("1", ""), ("0", ""), (#""true""#, ""), ("null", "")] {
            let r = json("api", #""claude_foreground":\#(value)"#)
            XCTAssertEqual(text(fork(r)), #"[{\#(want)"name":"api","state":"blocked"}]"#, "dch: \(value)")
            XCTAssertEqual(text(island(r)), #"[{\#(want)"name":"api","state":"blocked"}]"#, "island: \(value)")
        }
    }

    /// Rows without both keys: byte for byte the payload from before #3342.
    func testWithoutBothKeysThePayloadIsAsBefore() {
        let want = #"[{"name":"api","state":"blocked"},{"name":"api-qa","state":"blocked"}]"#
        XCTAssertEqual(text(fork(json(), json("api-qa"))), want)
        XCTAssertEqual(text(island(json(), json("api-qa"))), want)
    }

    /// The reason on the payload's own bytes: one line, no control or direction character, at most 200 characters; no key
    /// when nothing of it can be seen or it is no string.
    func testTheReasonIsOneCleanCutLineOnTheWire() {
        let long = String(repeating: "x", count: 201), cut = String(repeating: "x", count: 199) + "\u{2026}"
        let whole = String(repeating: "y", count: 200)
        for (value, want) in [(#""approve Bash:\n ls""#, "approve Bash: ls"), (#""a\u0007b\u001bc\u202ed\u2066e\u2028f""#, "abcdef"),
                              (#"" padded ""#, "padded"), ("\"\(long)\"", cut), ("\"\(whole)\"", whole),
                              (#""""#, nil), (#"" \n\u200f""#, nil), ("null", nil), ("7", nil)] as [(String, String?)] {
            let r = json("api", #""state_reason":\#(value)"#)
            let end = want.map { #","state_reason":"\#($0)""# } ?? ""
            XCTAssertEqual(text(fork(r)), #"[{"name":"api","state":"blocked"\#(end)}]"#, "dch: \(value)")
            XCTAssertEqual(text(island(r)), #"[{"name":"api","state":"blocked"\#(end)}]"#, "island: \(value)")
        }
        // listPayload cleans on its own: a row built by hand with a raw text is no way around it.
        XCTAssertEqual(text(DchFrame.listPayload([row(reason: "a\n\u{202E}b" + long)])),
                       #"[{"name":"api","state":"blocked","state_reason":"ab\#(String(repeating: "x", count: 197))…"}]"#)
        XCTAssertEqual(text(DchFrame.listPayload([row(reason: "")])), #"[{"name":"api","state":"blocked"}]"#)
    }

    func testAnEditorSessionHasNeitherKey() {
        let r = json(Self.edit, #""claude_foreground":true"#, #""state_reason":"approve Bash: ls""#)
        XCTAssertEqual(text(fork(r)), #"[{"name":"\#(Self.edit)","state":"blocked"}]"#)
        XCTAssertEqual(text(island(r)), #"[{"name":"\#(Self.edit)","state":"idle"}]"#)
    }

    /// Over the limit: the reasons go first, the longest first; only then the titles; `claude_foreground` stays.
    /// A reason costs `"state_reason":"…"` and a comma: its text and 18 bytes.
    func testOverTheLimitTheReasonsGoBeforeTheTitles() throws {
        let t = String(repeating: "t", count: 100), x30 = String(repeating: "x", count: 30)
        let rows = [row("a", reason: "short", front: true, title: t), row("b", reason: x30, front: false, title: "small")]
        let full = DchFrame.listPayload(rows)
        XCTAssertEqual(DchFrame.listPayload(rows, limit: full.count), full, "at the limit nothing is dropped")
        let table: [(over: Int, reasons: [String?], titles: [String?])] = [
            (1, ["short", nil], [t, "small"]), (48, ["short", nil], [t, "small"]),
            (49, [nil, nil], [t, "small"]), (71, [nil, nil], [t, "small"]),
            (72, [nil, nil], [nil, "small"]),
        ]
        for (over, reasons, titles) in table {
            let got = DchFrame.listPayload(rows, limit: full.count - over)
            XCTAssertLessThanOrEqual(got.count, full.count - over, "\(over)")
            let read = try XCTUnwrap(JSONSerialization.jsonObject(with: got) as? [[String: Any]])
            XCTAssertEqual(read.map { $0["state_reason"] as? String }, reasons, "\(over)")
            XCTAssertEqual(read.map { $0["harness"] as? String }, titles, "\(over)")
            XCTAssertEqual(read.map { $0["claude_foreground"] as? Bool }, [true, false], "\(over)")
        }
    }

    /// The watch stream: the same rows send nothing, another reason or another foreground sends one new list.
    func testAChangedReasonOrForegroundIsANewWatchPayload() {
        final class Box: @unchecked Sendable { var now: TimeInterval = 0; var lists: [String] = [] }
        let box = Box()
        let hub = DchWatchHub(now: { box.now }, schedule: { _, _ in {} })
        hub.remoteDir = { Self.dir }
        hub.sidekick = { DchSidekickOps.Value(pattern: "", updated: 0) }
        hub.groups = { DchGroupsOps.Value(groups: [], updated: 0) }
        func publish(_ r: DchListRow) {
            box.now += 2   // past the stream's gap
            hub.island(DchWatchHub.Cache(dir: Self.dir, rows: [r]))
        }
        publish(row(reason: "approve Bash: ls", front: true))
        XCTAssertTrue(hub.open(ObjectIdentifier(box), device: "d", send: { frame, done in
            if frame.first == DchFrame.listResp { box.lists.append(String(decoding: frame.dropFirst(5), as: UTF8.self)) }
            done()
        }, close: {}))
        publish(row(reason: "approve Bash: ls", front: true))
        XCTAssertEqual(box.lists.count, 1, "the same rows are the same bytes")
        publish(row(reason: "approve Bash: pwd", front: true))
        publish(row(reason: "approve Bash: pwd", front: false))
        publish(row(reason: "approve Bash: pwd"))
        XCTAssertEqual(box.lists, [
            #"[{"claude_foreground":true,"name":"api","state":"blocked","state_reason":"approve Bash: ls"}]"#,
            #"[{"claude_foreground":true,"name":"api","state":"blocked","state_reason":"approve Bash: pwd"}]"#,
            #"[{"claude_foreground":false,"name":"api","state":"blocked","state_reason":"approve Bash: pwd"}]"#,
            #"[{"name":"api","state":"blocked","state_reason":"approve Bash: pwd"}]"#,
        ])
        hub.remove(ObjectIdentifier(box))
    }

    /// The whole way: this Mac's frame, each row with the "host" the other Mac's dch adds, read by its AgentRemoteList.
    func testTheOtherMacReadsBothKeys() throws {
        let rows = [json("api", #""claude_foreground":true"#, #""state_reason":"approve Bash:\n \"ls\"""#),
                    json("api-qa", #""claude_foreground":false"#), json("api-view")]
        for (way, sent) in [("dch", fork(rows[0], rows[1], rows[2])), ("island", island(rows[0], rows[1], rows[2]))] {
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [[String: Any]])
            let hosted = try JSONSerialization.data(withJSONObject: frame.map { $0.merging(["host": "mac-b"]) { a, _ in a } })
            let read = try XCTUnwrap(AgentRemoteList.parse(hosted)).rows
            XCTAssertEqual(read.map(\.name), ["api", "api-qa", "api-view"], way)
            XCTAssertEqual(read.map(\.claudeForeground), [true, false, nil], way)
            XCTAssertEqual(read.map(\.stateReason), [#"approve Bash: "ls""#, nil, nil], way)
        }
    }
}
