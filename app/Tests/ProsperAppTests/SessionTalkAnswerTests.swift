import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2874: the answers and the card, over sessions made here. Pure: no dch, no window, no store.
final class SessionTalkAnswerTests: XCTestCase {

    typealias Answer = SessionTalkAnswer
    typealias Card = SessionTalkCard
    typealias Status = DchListRow.ProgramStatus

    static let now: TimeInterval = 1_800_000_000

    static func session(_ name: String, _ state: AgentState = .idle, dir: String = "/tmp/dch-test", title: String = "",
                        agent: String? = "claude", id: String? = nil, ago: TimeInterval = 360, reason: String? = nil,
                        status: Status? = nil, questions: Int? = nil, fresh: Bool = true, block: DchListRow.Block? = nil,
                        cwd: String = "/Users/example/api", version: String = "1.299.1") -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: title, activity: now - ago, state: state, agents: 0, version: version,
                     claudeSessionID: id, cwd: cwd, fresh: fresh, block: block, stateReason: reason, programStatus: status,
                     agent: agent, questions: questions)
    }
    static func since(_ seconds: Int) -> Int { Int(now) - seconds }

    private func make(_ q: SessionTalkPhrase.Question, _ s: [AgentSession]) -> Answer { Answer.make(q, sessions: s, now: Self.now) }
    private func rows(_ a: Answer, _ kind: Answer.Kind) -> [Answer.Row] { a.groups.first { $0.kind == kind }?.rows ?? [] }

    // MARK: Who

    func testOnlyLocalClaudeAndCodexSessionsAreSpokenTo() {
        let edit = "edit-notes-0123456789abcdef"
        XCTAssertTrue(TerminalEditor.isEditSession(edit))
        let all = [Self.session("api"), Self.session("cdx", agent: "codex"), Self.session("sh", agent: ""), Self.session("vim", agent: "vim"),
                   Self.session("old", agent: nil, id: "c1"), Self.session("oldsh", agent: nil), Self.session("far", dir: "@mini"),
                   Self.session(edit), Self.session("web", block: DchListRow.Block(json: ["type": "web", "beside": "api"]))]
        XCTAssertTrue(all.last?.block != nil)
        XCTAssertEqual(Answer.sessions(all).map(\.name), ["api", "cdx", "old"])
        XCTAssertEqual(Answer.names(all).map(\.name), ["api", "cdx", "old"])
        XCTAssertEqual(make(.running, all).summary, "Nothing is working · 3 idle, no details")
    }

    // MARK: Answers

    private var mixed: [AgentSession] {
        [Self.session("n1", .blocked, title: "dobby", reason: "approve Bash: npm test",
                      status: Status(state: .blocked, kind: .permission, msg: "other", since: Self.since(240))),
         Self.session("api", .blocked, status: Status(state: .blocked, kind: .question, msg: "Which database?", since: Self.since(720))),
         Self.session("worker", reason: "API error 529", status: Status(state: .error, since: Self.since(60))),
         Self.session("docs", status: Status(state: .done, since: Self.since(120))), Self.session("qa", .done),
         Self.session("busy", .working, ago: 5, questions: 2), Self.session("shy")]
    }

    func testWhatWaitsOnMe() {
        let a = make(.waiting, mixed)
        XCTAssertEqual(a.summary, "2 wait on you · 1 error · 2 finished · +2 open questions")
        XCTAssertEqual(a.groups.map(\.kind), [.waiting, .asked, .errors, .finished])
        XCTAssertEqual(rows(a, .waiting).map(\.title), ["dobby", "api"])
        XCTAssertEqual(rows(a, .waiting).map(\.name), ["n1", "api"])
        XCTAssertEqual(rows(a, .waiting).map(\.text), ["approve Bash: npm test", "Which database?"])
        XCTAssertEqual(rows(a, .waiting).map(\.word), ["permission", "question"])
        XCTAssertEqual(rows(a, .waiting).map(\.age), ["4m", "12m"])
        XCTAssertEqual(rows(a, .asked).map(\.name), ["busy"])
        XCTAssertEqual(rows(a, .errors).map(\.text), ["API error 529"], "an error is never waiting")
        XCTAssertEqual(rows(a, .finished).map(\.age), ["2m", "last output 6m ago"])
        XCTAssertEqual(a.footer, "Other Macs are not included")
    }

    /// dch 1.319.0: idle although something runs in the background, with a bare word for what that is.
    func testWhatStillRunsInTheBackgroundIsSaidInWords() {
        let done = Status(state: .done, since: Self.since(60)), all = [
            Self.session("a", reason: "shell", status: done), Self.session("b", reason: "agent", status: done), Self.session("c", reason: "monitor", status: done),
            Self.session("d", reason: "shell", status: Status(state: .error, msg: "API error 529", since: Self.since(60))), Self.session("e", reason: "shell", status: Status(state: .working)),
            Self.session("f", .blocked, reason: "shell")]
        XCTAssertEqual(rows(make(.finished, all), .finished).map(\.text),
                       ["A command still runs in the background", "A subagent still runs in the background", "A monitor still runs in the background"])
        XCTAssertEqual(rows(make(.errors, all), .errors).map(\.text), ["API error 529"], "what went wrong goes first")
        XCTAssertEqual(rows(make(.waiting, all), .waiting).map(\.text), ["shell"], "a prompt is told as it is")
        XCTAssertTrue(rows(make(.running, all), .running).isEmpty, "the state decides, not what the program said last")
    }

    func testTheOtherQuestions() {
        XCTAssertEqual(make(.errors, mixed).summary, "1 error")
        XCTAssertEqual(make(.errors, mixed).groups.map(\.kind), [.errors])
        XCTAssertEqual(make(.finished, mixed).summary, "2 finished")
        XCTAssertEqual(make(.finished, mixed).groups.map(\.kind), [.finished])
        let running = make(.running, mixed)
        XCTAssertEqual(running.summary, "1 working · 2 wait on you · 1 error · 2 finished · 1 idle, no details")
        XCTAssertEqual(running.groups.map(\.kind), [.running])
        let idle = [Self.session("a")]
        XCTAssertEqual(SessionTalkAnswerTests.all.map { make($0, idle).summary },
                       ["Nothing waits on you", "No errors", "Nothing finished", "Nothing is working · 1 idle, no details"])
        XCTAssertEqual(make(.waiting, []).summary, "No Claude or Codex sessions")
    }
    private static let all: [SessionTalkPhrase.Question] = [.waiting, .errors, .finished, .running]

    func testAWorkingRowsOldReportIsIgnored() {
        for state in [Status.State.error, .done, .blocked] {
            let s = [Self.session("a", .working, ago: 5, status: Status(state: state, kind: .question, msg: "old words", since: Self.since(900)))]
            XCTAssertEqual(make(.waiting, s).groups, [], "\(state)")
            let row = rows(make(.running, s), .running).first
            XCTAssertEqual(row?.text, "")
            XCTAssertEqual(row?.word, nil)
            XCTAssertEqual(row?.age, "last output just now")
        }
    }

    func testAReportOfAnotherStateIsAnOldOne() {
        let s = [Self.session("a", .blocked, status: Status(state: .done, kind: .question, msg: "all green", since: Self.since(900)))]
        let row = rows(make(.waiting, s), .waiting).first
        XCTAssertEqual(row?.text, "Needs input")
        XCTAssertEqual(row?.word, nil)
        XCTAssertEqual(row?.age, "last output 6m ago")
        let idle = [Self.session("a", status: Status(state: .blocked, kind: .question, msg: "gone", since: Self.since(900)))]
        XCTAssertEqual(make(.waiting, idle).groups, [])
    }

    func testAges() {
        func age(_ since: Int?, ago: TimeInterval = 360) -> String? {
            rows(make(.waiting, [Self.session("a", .blocked, ago: ago, status: Status(state: .blocked, since: since))]), .waiting).first?.age
        }
        XCTAssertEqual(age(Self.since(-500)), "now", "a clock that moved back")
        XCTAssertEqual(age(Int.max), "now")
        XCTAssertEqual(age(1), "57y")
        XCTAssertEqual(age(nil), "last output 6m ago")
        XCTAssertEqual(age(nil, ago: Self.now), "", "no output known")
    }

    func testAKeptRowSaysThatDchDidNotAnswer() {
        let a = make(.waiting, [Self.session("a", .blocked, fresh: false), Self.session("b", .blocked)])
        XCTAssertEqual(rows(a, .waiting).map(\.old), [true, false])
    }

    func testOutsideTextIsOneShortLine() {
        let a = make(.waiting, [Self.session("a", .blocked, title: "do\u{202E}bby\n", reason: String(repeating: "x", count: 190))])
        XCTAssertEqual(rows(a, .waiting).first?.title, "dobby")
        XCTAssertEqual(rows(a, .waiting).first?.text.count, 160)
    }

    // MARK: The card

    private func card(_ sentence: String, _ s: [AgentSession]) -> Card? {
        guard case .order(let order) = SessionTalkPhrase.read(sentence, names: Answer.names(s)) else { return nil }
        return Card(order, sessions: s, text: sentence)
    }
    private var three: [AgentSession] {
        [Self.session("n1", title: "dobby", id: "c1"), Self.session("api", .working, id: "c2"), Self.session("web", .blocked, id: "c3")]
    }

    func testAMessageToOneIsOneEnterAndTheRestIsAskedAgain() {
        let one = card("tell dobby to run the tests", three)
        XCTAssertEqual(one?.next, .send)
        XCTAssertEqual(one?.action, .message("run the tests"))
        XCTAssertEqual(one?.source, "tell dobby to run the tests")
        XCTAssertEqual(one?.targets.map(\.key.name), ["n1"])
        XCTAssertEqual(one?.targets.map(\.label), ["dobby"])
        XCTAssertEqual(one?.targets.map(\.folder), ["/Users/example/api"])
        for sentence in ["tell dobby and api to rest", "tell all to rest", "stop dobby", "stop all", "tell dobby to stop"] {
            XCTAssertEqual(card(sentence, three)?.next, .ask, sentence)
        }
        XCTAssertEqual(card("tell all to rest", [Self.session("a")])?.next, .ask, "all is asked even when it is one")
        XCTAssertTrue(card("open dobby", three) == nil)
    }

    func testAllBecomesTheNamesOfThatMoment() {
        let all = card("tell all to rest", three + [Self.session("sh", agent: "")])
        XCTAssertEqual(all?.targets.map(\.name), ["n1", "api", "web"])
        XCTAssertTrue(card("stop all", [Self.session("sh", agent: "")]) == nil, "nobody to stop")
    }

    func testNobodyIsLeftOutForItsState() {
        XCTAssertEqual(card("tell all to rest", three)?.targets.map(\.note), [nil, .queued, .waits])
        XCTAssertEqual(card("stop all", three)?.targets.map(\.note), [nil, nil, .waits])
        XCTAssertEqual(card("tell all to rest", three)?.targets.map(\.state), [.idle, .working, .blocked])
        XCTAssertEqual(Card.Note.queued.text(stop: false), "will be queued")
        XCTAssertEqual(Card.Note.waits.text(stop: false), "waits for your answer; dch will not type over it")
        let dashed = Card(.stop(.all), sessions: [Self.session("-kl")], text: "stop all")
        XCTAssertEqual(dashed?.targets.map(\.note), [.dashed])
    }

    func testTheWordsAreTheFieldsWithoutKeys() {
        func words(_ s: String) -> Card.Action? { Card(.message(.all, words: s), sessions: three, text: s)?.action }
        for same in ["-x", "--all", "/model opus", "say  \"hi\"\n\tto them", "\u{201C}ok\u{201D}"] { XCTAssertEqual(words(same), .message(same)) }
        XCTAssertEqual(words("a\u{1B}[201~b\u{0}c"), .message("a[201~bc"), "an ESC could end dch's paste")
        XCTAssertEqual(words("a\r\nb"), .message("a\nb"))
        XCTAssertTrue(words("\u{1B}\u{0}") == nil)
    }

    func testWhatCannotGoOutToAnybody() {
        let long = String(repeating: "x", count: AgentIsland.messageCap + 1)
        XCTAssertEqual(Card(.message(.all, words: long), sessions: three, text: "")?.refusal, AgentIsland.messageTooLongText)
        XCTAssertEqual(card("tell all: ! git status", three)?.refusal, AgentIsland.messageShellGroupText)
        XCTAssertEqual(card("tell dobby: ! git status", three)?.refusal, nil)
        XCTAssertEqual(card("tell dobby: ! git status", three)?.action, .message("! git status"))
        XCTAssertEqual(card("tell all to rest", three)?.refusal, nil)
    }

    func testANamedSessionThatIsNotThereIsSaid() {
        let keys = [AgentSessionKey(dir: "/tmp/dch-test", name: "n1"), AgentSessionKey(dir: "/tmp/dch-test", name: "gone")]
        let c = Card(.message(.sessions(keys), words: "rest"), sessions: three, text: "")
        XCTAssertEqual(c?.targets.map(\.name), ["n1"])
        XCTAssertEqual(c?.missing.map(\.name), ["gone"])
        XCTAssertEqual(c?.next, .ask, "two were named")
        XCTAssertTrue(Card(.message(.sessions(Array(keys.suffix(1))), words: "rest"), sessions: three, text: "") == nil)
    }

    func testCheckLeavesOutTheGoneAndTheChangedAndAddsNobody() {
        let c = card("tell all to rest", three + [Self.session("cdx", agent: "codex"), Self.session("doc", id: "c5")])
        let now = [Self.session("n1", .working, title: "dobby", id: "c1"), Self.session("api", id: "c9"),
                   Self.session("web", title: "new title", id: "c3"), Self.session("cdx", agent: "codex"), Self.session("late", id: "c7")]
        let r = c?.check(now: now)
        XCTAssertEqual(r?.same.map(\.name), ["n1", "cdx"], "a new state is dch's to judge")
        XCTAssertEqual(r?.left.map(\.target.name), ["api", "web", "doc"])
        XCTAssertEqual(r?.left.map(\.why), [.changed, .changed, .gone])
    }
}
