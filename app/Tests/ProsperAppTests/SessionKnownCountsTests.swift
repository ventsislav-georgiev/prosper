import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2199 (operator 2026-11-30: the questions count "show up only when i focus a session" and "disappear seconds later"):
/// a `--ls-json` row without `questions` / `schedules` (dch's count pass failed: unknown, not 0) keeps the count the app
/// knows, from the last list or the focused session's X-ray read; a list value (0 included) replaces it; an ended session
/// drops it. Fakes only: a fake list runner, a private AgentKnownCounts, no dch.
final class SessionKnownCountsTests: XCTestCase {
    static let dir = "/Users/example/.dch"
    static let key = AgentSessionKey(dir: dir, name: "api")

    static func json(_ rows: [(name: String, questions: Int?, schedules: Int?)]) -> Data {
        let items = rows.map { r in
            "{\"name\":\"\(r.name)\",\"alias\":\"\",\"activity_epoch\":1,\"state\":\"idle\",\"agents\":0"
                + (r.questions.map { ",\"questions\":\($0)" } ?? "") + (r.schedules.map { ",\"schedules\":\($0)" } ?? "") + "}"
        }
        return Data("[\(items.joined(separator: ","))]".utf8)
    }

    /// One list answer of the fake dir; `calls` counts the runner's forks (one `--ls-json` per list, no extra read).
    func list(_ rows: [(name: String, questions: Int?, schedules: Int?)], keeping previous: [AgentSession] = [],
              known: AgentKnownCounts, calls: inout Int) -> [AgentSession] {
        let data = Self.json(rows)
        var n = 0
        let out = AgentIsland.list(dirs: [Self.dir], keeping: previous, run: { _, _ in n += 1; return data }, known: known)
        calls += n
        return out
    }

    func api(_ l: [AgentSession]) -> AgentSession? { l.first { $0.key == Self.key } }

    /// Red at TIP (sessions() took row.questions as is: nil). A list row without the keys keeps the last list's counts.
    func testListRowWithoutTheKeyKeepsTheLastListCount() {
        let known = AgentKnownCounts()
        var calls = 0
        let first = list([("api", 3, 2)], known: known, calls: &calls)
        XCTAssertTrue(api(first)?.questions == 3 && api(first)?.schedules == 2)
        let second = list([("api", nil, nil)], keeping: first, known: known, calls: &calls)
        XCTAssertTrue(api(second)?.questions == 3, "no key: the last list count stays")
        XCTAssertTrue(api(second)?.schedules == 2, "no key: the last schedules count stays")
        let third = list([("api", nil, nil)], keeping: second, known: known, calls: &calls)
        XCTAssertTrue(api(third)?.questions == 3, "and through more polls without the key")
        XCTAssertEqual(calls, 3, "one --ls-json per poll: the carry reads nothing more")
    }

    /// Guard row (green at TIP in behaviour, red at TIP only by the new `known:` argument). Unknown stays unknown: never 0 for a session the app never had a count for.
    func testNoCountKnownStaysNil() {
        let known = AgentKnownCounts()
        var calls = 0
        let l = list([("api", nil, nil)], known: known, calls: &calls)
        XCTAssertTrue(api(l) != nil && api(l)?.questions == nil && api(l)?.schedules == nil)
    }

    /// Red at TIP (no X-ray count reached the row). The focused session's X-ray read survives list polls without the key,
    /// and wins over an older list value.
    func testXrayReadCountSurvivesAListPollWithoutTheKey() {
        let known = AgentKnownCounts()
        var calls = 0
        let before = list([("api", 3, nil)], known: known, calls: &calls)
        known.note(Self.key, questions: 5)
        let l = list([("api", nil, nil)], keeping: before, known: known, calls: &calls)
        XCTAssertTrue(api(l)?.questions == 5, "the X-ray read is newer than the list's 3")
        let again = list([("api", nil, nil)], keeping: l, known: known, calls: &calls)
        XCTAssertTrue(api(again)?.questions == 5, "and stays")
        let fresh = AgentKnownCounts()
        fresh.note(Self.key, questions: 4)
        XCTAssertTrue(api(list([("api", nil, nil)], known: fresh, calls: &calls))?.questions == 4, "with no list count before")
    }

    /// A later list value replaces the X-ray's and the last list's, 0 included; the X-ray entry goes.
    func testALaterListValueReplacesItZeroIncluded() {
        let known = AgentKnownCounts()
        var calls = 0
        known.note(Self.key, questions: 5, schedules: 1)
        let zero = list([("api", 0, 0)], known: known, calls: &calls)
        XCTAssertTrue(api(zero)?.questions == 0 && api(zero)?.schedules == 0, "the list's 0 replaces the X-ray's 5")
        XCTAssertTrue(known.held(Self.key) == nil, "the replaced X-ray count is dropped")
        let next = list([("api", nil, nil)], keeping: zero, known: known, calls: &calls)
        XCTAssertTrue(api(next)?.questions == 0, "then a row without the key keeps the list's 0, not the old X-ray 5")
        let two = list([("api", 2, nil)], keeping: next, known: known, calls: &calls)
        XCTAssertTrue(api(two)?.questions == 2 && api(two)?.schedules == 0, "one key replaced, the other kept")
    }

    /// An ended session (no longer listed in its dir) drops its counts; another dir's entry stays.
    func testAnEndedSessionDropsItsCounts() {
        let known = AgentKnownCounts()
        var calls = 0
        let other = AgentSessionKey(dir: "/Users/example/.dch-other", name: "api")
        known.note(Self.key, questions: 5)
        known.note(other, questions: 1)
        let gone = list([("web", nil, nil)], known: known, calls: &calls)
        XCTAssertTrue(api(gone) == nil)
        XCTAssertTrue(known.held(Self.key) == nil, "the ended session's X-ray count is dropped")
        XCTAssertTrue(known.held(other)?.questions == 1, "another dir's session is not judged by this list")
        let back = list([("api", nil, nil)], keeping: gone, known: known, calls: &calls)
        XCTAssertTrue(api(back)?.questions == nil, "a session of the same name started again has no count")
    }

    /// The follow stream's line maps as a poll does: the same carry.
    func testFollowedLineKeepsTheCount() {
        let known = AgentKnownCounts()
        var calls = 0
        let first = list([("api", 3, nil)], known: known, calls: &calls)
        let line = AgentIsland.followed(Self.json([("api", nil, nil)]), dir: Self.dir, keeping: first, known: known)
        XCTAssertTrue(line.flatMap { api($0) }?.questions == 3)
    }

    /// A Text Viewer editor session never gets a count, an X-ray one either.
    func testAnEditSessionGetsNone() {
        let known = AgentKnownCounts()
        var calls = 0
        let edit = TerminalEditor.sessionName(path: "/Users/example/notes.md")
        known.note(AgentSessionKey(dir: Self.dir, name: edit), questions: 2)
        let l = list([(edit, nil, nil)], known: known, calls: &calls)
        XCTAssertTrue(l.first != nil && l.first?.questions == nil)
    }

    /// note caps as the list does; a negative is 0.
    func testNoteCaps() {
        let known = AgentKnownCounts()
        known.note(Self.key, questions: 100_000, schedules: -3)
        XCTAssertTrue(known.held(Self.key) == AgentKnownCounts.Counts(questions: DchListRow.maxQuestions, schedules: 0))
        known.note(Self.key)
        XCTAssertTrue(known.held(Self.key)?.questions == DchListRow.maxQuestions, "a note of nothing changes nothing")
        let web = AgentSessionKey(dir: Self.dir, name: "web")
        known.note(web)
        XCTAssertTrue(known.held(web) == nil, "and adds no entry")
    }

    // MARK: The X-ray read

    static let header = XrayQuestionsTabTests.header
    static func ndjson(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }
    static func done(_ n: Int, _ dropped: Int) -> String { "{\"done\":true,\"count\":\(n),\"dropped\":\(dropped)}" }
    static let question = #"{"question":{"id":"OQ-3","title":"Ship the flag on?","status":"pending","label":"OPEN"}}"#

    /// Red at TIP (no XrayParsed.open). A whole schema-1 Questions read gives its open count, 0 for no row; none otherwise.
    func testParsedOpenCount() {
        let (nd, done) = (Self.ndjson, Self.done)
        XCTAssertTrue(XrayPanelModel.parse(.questions, (0, nd([Self.header, Self.question, done(1, 0)]))).open == 1)
        XCTAssertTrue(XrayPanelModel.parse(.questions, (0, nd([Self.header, done(0, 0)]))).open == 0, "no row: 0, known")
        XCTAssertTrue(XrayPanelModel.parse(.questions, (0, Data("not json".utf8))).open == nil, "no header: unknown")
        XCTAssertTrue(XrayPanelModel.parse(.tasks, (0, nd([Self.header, Self.question, done(1, 0)]))).open == nil, "Tasks: none")
        // #2199 QA n2: dch's list counts pending questions only: an active one is not noted (mutant 2199-pending-only-to-open)
        let active = Self.question.replacingOccurrences(of: #""id":"OQ-3""#, with: #""id":"OQ-4""#)
            .replacingOccurrences(of: #""status":"pending""#, with: #""status":"active""#)
        XCTAssertNotEqual(active, Self.question)
        XCTAssertTrue(XrayPanelModel.parse(.questions, (0, nd([Self.header, active, Self.question, done(2, 0)]))).open == 1,
                      "one active and one pending: 1, as dch's list")
    }

    /// Red at TIP (take noted nothing). A whole read of a live local session goes to noteCounts; a partial read, a
    /// failure, a remote or a History target does not.
    @MainActor
    func testXrayQuestionsReadIsNoted() {
        let was = XrayPanelModel.noteCounts
        defer { XrayPanelModel.noteCounts = was }
        var noted: [(AgentSessionKey, Int)] = []
        XrayPanelModel.noteCounts = { noted.append(($0, $1)) }
        let (nd, done) = (Self.ndjson, Self.done)
        let whole = nd([Self.header, Self.question, done(1, 0)])
        let local = XrayTarget(name: "api", dir: Self.dir)
        let p = XrayPanelModel(target: local, tab: .tasks)
        p.takeQuestions((0, whole))
        XCTAssertEqual(noted.count, 1)
        XCTAssertTrue(noted.last?.0 == Self.key && noted.last?.1 == 1, "the live session's key and its open count")
        let partial = Self.header.replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
        XCTAssertNotEqual(partial, Self.header)
        p.takeQuestions((0, nd([partial, Self.question, done(1, 0)])))
        XCTAssertEqual(noted.count, 1, "a partial read is no count")
        p.takeQuestions((3, Data()))
        XCTAssertEqual(noted.count, 1, "a failed read is no count")
        XrayPanelModel(target: XrayTarget(name: "example-host:api", dir: nil), tab: .tasks).takeQuestions((0, whole))
        XCTAssertEqual(noted.count, 1, "a remote target is not a local row")
        var record = local
        record.record = true
        XrayPanelModel(target: record, tab: .tasks).takeQuestions((0, whole))
        XCTAssertEqual(noted.count, 1, "a History record is no live session")
    }
}
