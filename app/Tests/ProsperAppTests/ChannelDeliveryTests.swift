import Foundation
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2779 (phase B2 of #2774): the channel's delivery. Every row runs on ChannelDelivery.Env fakes over a virtual clock
/// (a sleep or a wait moves `World.t`; nothing sleeps in real time): the session list is a scripted timeline, the say,
/// the interrupt, the prompt read and the dismissal are recorders, and the client is a recorder sink (one row uses a
/// real ChannelClient with a tempDir() state dir, scratch defaults and no transport). No dch, no store, no window, no
/// event, no real defaults.
@MainActor
final class ChannelDeliveryTests: XCTestCase {

    @MainActor final class Sink: ChannelDeliverySink {
        var generation = 1
        var defaultSession = ""
        var posts: [(kind: String, body: [String: Any])] = []
        var finishedIDs: [String] = []
        func post(_ kind: String, body: [String: Any]) -> Bool { posts.append((kind, body)); return true }
        func finished(id: String) { finishedIDs.append(id) }
        var receipts: [[String: Any]] { posts.filter { $0.kind == "receipt" }.map(\.body) }
    }

    struct Said { let name: String; let text: String; let at: TimeInterval }

    @MainActor final class World {
        static let dir = "/Users/example/.local/state/dch"
        var t: TimeInterval = 0
        /// Per session name: (from time, state); nil = ended.
        var timelines: [String: [(at: TimeInterval, state: AgentState?)]] = [:]
        var titles: [String: String] = [:]
        /// #2809: per session name, dch's startup question word on the list: (from time, word); nil = none named.
        var words: [String: [(at: TimeInterval, word: DchListRow.Prompt?)]] = [:]
        /// #2809: a dismissal leaves the session blocked (another prompt comes up behind it).
        var staysBlocked = false
        var said: [Said] = []
        var sayAnswer: @MainActor (String, ControlChanges) throws -> ControlSessionsTalk.Said = { _, _ in .delivered }
        /// A say into one of these names waits until `release`.
        var holdSay: Set<String> = []
        var held: [String: CheckedContinuation<Void, Never>] = [:]
        var refusal: (until: TimeInterval, text: String)?
        var interrupts: [(name: String, at: TimeInterval)] = []
        var interruptThrows = false
        /// After a successful interrupt the session is idle this much later; nil: it stays working.
        var idleAfterInterrupt: TimeInterval? = 3
        var promptReads: [ChannelDelivery.PromptRead] = []
        var dismissed: [AgentPrompt] = []
        var dismissAnswer: AgentWindowDriver.Dismiss = .dismissed
        var waits: [(name: String, limit: TimeInterval)] = []
        var sleeps: [TimeInterval] = []
        var changes: [ControlChanges] = []
        var pendingWait = false

        func set(_ name: String, _ steps: [(TimeInterval, AgentState?)]) { timelines[name] = steps.map { (at: $0.0, state: $0.1) } }
        func add(_ name: String, at: TimeInterval, _ s: AgentState?) {
            timelines[name, default: []].append((at: at, state: s))
            timelines[name]?.sort { $0.at < $1.at }
        }
        func state(_ name: String, at time: TimeInterval) -> AgentState? {
            timelines[name]?.last(where: { $0.at <= time })?.state
        }
        func key(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: Self.dir, name: name) }
        func session(_ name: String, _ st: AgentState) -> AgentSession {
            AgentSession(key: key(name), alias: titles[name] ?? "", activity: 0, state: st, agents: 0,
                         prompt: words[name]?.last(where: { $0.at <= t })?.word)
        }
        var live: [AgentSession] {
            timelines.keys.sorted().compactMap { n in state(n, at: t).map { session(n, $0) } }
        }
        func release(_ name: String) {
            holdSay.remove(name)
            held.removeValue(forKey: name)?.resume()
        }

        func waitIdle(_ key: AgentSessionKey, _ limit: TimeInterval) -> ChannelDelivery.WaitEnd {
            waits.append((key.name, limit))
            let steps = (timelines[key.name] ?? []).map(\.at).filter { $0 > t && $0 <= t + limit }
            for at in [t] + steps {
                let s = state(key.name, at: at)
                if s == nil { t = at; return .ended }
                if s == .idle || s == .done { t = at; return .reached }
            }
            t += limit
            return .timedOut
        }

        var env: ChannelDelivery.Env {
            ChannelDelivery.Env(
                sessions: { [unowned self] in self.live },
                lookup: { name, list in try DCHControl.session(name, in: list) },
                refusal: { [unowned self] _ in self.refusal.flatMap { self.t < $0.until ? $0.text : nil } },
                say: { [unowned self] s, text, changes in
                    self.changes.append(changes)
                    if self.holdSay.contains(s.name) { await withCheckedContinuation { self.held[s.name] = $0 } }
                    self.said.append(Said(name: s.name, text: text, at: self.t))
                    return try self.sayAnswer(s.name, changes)
                },
                dismiss: { [unowned self] s, p in
                    self.dismissed.append(p)
                    if self.dismissAnswer == .dismissed, !self.staysBlocked { self.add(s.name, at: self.t + 1, .idle) }
                    return self.dismissAnswer
                },
                prompt: { [unowned self] _ in
                    guard let first = self.promptReads.first else { return .reading }
                    if self.promptReads.count > 1 { self.promptReads.removeFirst() }
                    return first
                },
                interrupt: { [unowned self] s, changes in
                    self.changes.append(changes)
                    self.interrupts.append((s.name, self.t))
                    if self.interruptThrows { throw ControlError("\(s.title) did not stop") }
                    if let d = self.idleAfterInterrupt { self.add(s.name, at: self.t + d, .idle) }
                },
                waitIdle: { [unowned self] key, limit in self.waitIdle(key, limit) },
                sleep: { [unowned self] d in self.sleeps.append(d); self.t += d },
                now: { [unowned self] in Date(timeIntervalSince1970: 1_800_000_000 + self.t) },
                pendingWait: { [unowned self] _, _, _ in self.pendingWait })
        }
    }

    override func setUp() {
        super.setUp()
        executionTimeAllowance = 60
    }

    func msg(_ id: String = "m_1", seq: Int = 1, text: String? = "hello", session: String? = nil, setDefault: Bool = false,
             kind: String = "send") -> ChannelMessage {
        ChannelMessage(id: id, seq: seq, kind: kind, clientID: "c-\(id)", createdAt: 1_800_000_000, text: text,
                       session: session, setDefault: setDefault, originTS: 1_800_000_000)
    }

    func rig(_ sessions: [String: AgentState] = ["api": .idle]) -> (World, ChannelDelivery, Sink) {
        let w = World()
        for (n, s) in sessions { w.set(n, [(0, s)]) }
        return (w, ChannelDelivery(env: w.env), Sink())
    }

    func run(_ d: ChannelDelivery, _ sink: Sink, _ messages: ChannelMessage...) async {
        for m in messages { d.accept(m, sink: sink) }
        await d.settled()
    }

    static let expectedHeader = """
        [Prosper Remote: message m_1 from the operator, sent 2027-01-15 08:00 UTC]
        The operator is away from this Mac and reads only the Prosper remote app.
        Act on this message as their instruction.
        Do not use AskUserQuestion: they cannot see it.
        Reply with: ProsperApp ctl remote.reply --json '{"to":"m_1","text":"<your reply>"}'
        Never send a token, password or other secret in a reply.
        ---
        """

    func status(_ sink: Sink) -> String? { sink.receipts.last?["status"] as? String }
    func reason(_ sink: Sink) -> String? { sink.receipts.last?["reason"] as? String }

    // MARK: - Routing (3.1)

    func testRoutesByBodySessionBeforeAnAtName() async {
        let (w, d, sink) = rig(["api": .idle, "web": .idle])
        sink.defaultSession = "web"
        await run(d, sink, msg(text: "@web hello", session: "api"))
        XCTAssertEqual(w.said.map(\.name), ["api"])
        XCTAssertEqual(w.said.last?.text, Self.expectedHeader + "\n@web hello", "body.session wins; the text is unchanged")
        XCTAssertEqual(status(sink), "delivered")
    }

    func testRoutesByAtNameAndStripsIt() async {
        let (w, d, sink) = rig(["api": .idle, "web": .idle])
        sink.defaultSession = "web"
        await run(d, sink, msg(text: "@api hello there"))
        XCTAssertEqual(w.said.map(\.name), ["api"])
        XCTAssertEqual(w.said.last?.text, Self.expectedHeader + "\nhello there")
    }

    func testRoutesBySpacedQuotedName() async {
        let (w, d, sink) = rig(["api-qa": .idle, "web": .idle])
        w.titles["api-qa"] = "Api QA"
        sink.defaultSession = "web"
        await run(d, sink, msg(text: #"@"Api QA" run it"#))
        XCTAssertEqual(w.said.map(\.name), ["api-qa"])
        XCTAssertEqual(w.said.last?.text, Self.expectedHeader + "\nrun it")
    }

    func testRoutesByDefault() async {
        let (w, d, sink) = rig(["api": .idle, "web": .idle])
        sink.defaultSession = "web"
        await run(d, sink, msg(text: "@api"))  // no space after the name: not a prefix
        XCTAssertEqual(w.said.map(\.name), ["web"])
        XCTAssertEqual(w.said.last?.text, Self.expectedHeader + "\n@api")
    }

    func testNoNameIsNoSuchSessionWithTheList() async {
        let (w, d, sink) = rig(["api": .idle])
        await run(d, sink, msg())
        XCTAssertTrue(w.said.isEmpty)
        XCTAssertEqual(status(sink), "no_such_session")
        XCTAssertTrue(reason(sink) == nil)
        let rows = sink.receipts.last?["sessions"] as? [[String: Any]]
        XCTAssertEqual(rows?.compactMap { $0["name"] as? String }, ["api"])
        XCTAssertEqual(rows?.first?["state"] as? String, "idle")
    }

    func testDeadDefaultIsNoSuchSession() async {
        let (w, d, sink) = rig(["api": .idle])
        sink.defaultSession = "gone"
        await run(d, sink, msg())
        XCTAssertTrue(w.said.isEmpty)
        XCTAssertEqual(status(sink), "no_such_session")
    }

    func testAmbiguousNameIsNoSuchSessionWithReason() async {
        let (w, d, sink) = rig(["a1": .idle, "a2": .idle])
        w.titles = ["a1": "API", "a2": "api"]
        await run(d, sink, msg(session: "Api"))
        XCTAssertTrue(w.said.isEmpty)
        XCTAssertEqual(status(sink), "no_such_session")
        XCTAssertEqual(reason(sink), "ambiguous")
        XCTAssertEqual((sink.receipts.last?["sessions"] as? [[String: Any]])?.count, 2)
    }

    // MARK: - set_default (contract with the phone)

    func testSetDefaultStoresTheSessionAndTypesNothing() async {
        let (w, d, sink) = rig(["api": .idle])
        await run(d, sink, msg(text: "Set as default", session: "api", setDefault: true))
        XCTAssertTrue(w.said.isEmpty, "set_default types nothing")
        XCTAssertEqual(sink.defaultSession, "api")
        XCTAssertEqual(status(sink), "delivered")
        XCTAssertEqual(sink.receipts.last?["via"] as? String, "set_default")
        XCTAssertEqual(sink.finishedIDs, ["m_1"])

        let (w2, d2, sink2) = rig(["api": .idle])
        sink2.defaultSession = "api"
        await run(d2, sink2, msg(text: "Set as default", setDefault: true))
        XCTAssertTrue(w2.said.isEmpty)
        XCTAssertEqual(status(sink2), "no_such_session", "a set_default with no session")
        XCTAssertEqual(sink2.defaultSession, "api")
    }

    // MARK: - The state machine (3.2) and the text (3.4)

    func testIdleIsTypedAtOnceWithTheExactText() async {
        let (w, d, sink) = rig(["api": .idle])
        sink.defaultSession = "api"
        await run(d, sink, msg(text: "deploy it\nthen report"))
        XCTAssertEqual(w.said.count, 1)
        XCTAssertEqual(w.said.last?.text, Self.expectedHeader + "\ndeploy it\nthen report")
        XCTAssertEqual(w.said.last?.at, 0)
        XCTAssertEqual(status(sink), "delivered")
        XCTAssertEqual(sink.receipts.last?["via"] as? String, "say")
        XCTAssertEqual((sink.receipts.last?["session"] as? [String: Any])?["name"] as? String, "api")
        XCTAssertTrue(w.waits.isEmpty && w.interrupts.isEmpty)
    }

    func testWorkingIsTypedOnceIdleWithin120s() async {
        let (w, d, sink) = rig()
        w.set("api", [(0, .working), (100, .idle)])
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.waits.first?.limit, 120)
        XCTAssertTrue(w.interrupts.isEmpty, "idle at 100 s, inside the 120 s wait")
        XCTAssertEqual(w.said.last?.at, 100)
        XCTAssertEqual(status(sink), "delivered")
    }

    func testWorkingPast120sIsInterruptedThenTyped() async {
        let (w, d, sink) = rig()
        w.set("api", [(0, .working)])
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.interrupts.count, 1)
        XCTAssertEqual(w.interrupts.first?.at, 120)
        XCTAssertEqual(w.waits.map(\.limit), [120, 15])
        XCTAssertEqual(w.said.last?.at, 123)
        XCTAssertEqual(status(sink), "delivered")
    }

    func testInterruptFailingTwiceGivesInterruptFailedNothingTyped() async {
        let (w, d, sink) = rig()
        w.set("api", [(0, .working)])
        w.interruptThrows = true
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.interrupts.map(\.at), [120, 130], "one retry, 10 s after the first failure")
        XCTAssertTrue(w.said.isEmpty)
        XCTAssertEqual(status(sink), "not_delivered")
        XCTAssertEqual(reason(sink), "interrupt_failed")
        XCTAssertEqual(sink.receipts.last?["detail"] as? String, "api did not stop")
    }

    func testBlockedPostsThePromptDismissesThatSamePromptThenTypes() async {
        let (w, d, sink) = rig(["api": .blocked])
        let p = AgentPrompt(question: "Do you want to proceed?", context: ["Bash command", "rm -rf build"],
                            options: [AgentPromptOption(digit: 1, label: "Yes", hint: nil),
                                      AgentPromptOption(digit: 2, label: "No", hint: "esc")])
        w.promptReads = [.reading, .prompt(p)]
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.sleeps, [2], "a read still reading is asked again 2 s later")
        XCTAssertEqual(sink.posts.map(\.kind), ["prompt", "receipt"], "the prompt goes before the receipt")
        let posted = sink.posts.first?.body
        XCTAssertEqual(posted?["question"] as? String, "Do you want to proceed?")
        XCTAssertEqual(posted?["for"] as? String, "m_1")
        XCTAssertEqual((posted?["options"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(w.dismissed, [p], "dismissPrompt gets the prompt as parsed and posted")
        XCTAssertEqual(w.waits.map(\.limit), [15])
        XCTAssertEqual(w.said.count, 1)
        XCTAssertEqual(status(sink), "delivered")
    }

    func testBlockedWithNothingParsedPostsTheScreenTail() async {
        let (w, d, sink) = rig(["api": .blocked])
        w.promptReads = [.lines(["Select files", "[ ] a.txt"])]
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(sink.posts.first?.kind, "prompt")
        XCTAssertEqual(sink.posts.first?.body["lines"] as? [String], ["Select files", "[ ] a.txt"])
        XCTAssertTrue(w.dismissed.isEmpty && w.said.isEmpty)
        XCTAssertEqual(reason(sink), "prompt_dismiss_failed")
    }

    func testDismissFailureGivesPromptDismissFailedNothingTyped() async {
        let p = AgentPrompt(question: "Do you want to proceed?", context: [], options: [AgentPromptOption(digit: 1, label: "Yes", hint: nil)])
        for answer in [AgentWindowDriver.Dismiss.wrongPrompt, .notBlocked, .unconfirmed] {
            let (w, d, sink) = rig(["api": .blocked])
            w.promptReads = [.prompt(p)]
            w.dismissAnswer = answer
            await run(d, sink, msg(session: "api"))
            XCTAssertTrue(w.said.isEmpty, "\(answer)")
            XCTAssertEqual(status(sink), "not_delivered")
            XCTAssertEqual(reason(sink), "prompt_dismiss_failed")
            XCTAssertEqual(sink.receipts.last?["detail"] as? String, answer.rawValue)
            XCTAssertEqual(w.dismissed.count, 1)
        }
    }

    /// #2810: a menu the driver left to the person: our sentence, not the case's word, on the same receipt.
    func testAMenuLeftToThePersonIsNotDeliveredWithOurSentence() async {
        let (w, d, sink) = rig(["api": .blocked])
        w.promptReads = [.prompt(Self.question)]
        w.dismissAnswer = .confirmMenu
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(sink.posts.map(\.kind), ["prompt", "receipt"])
        XCTAssertEqual(w.dismissed.count, 1)
        XCTAssertTrue(w.said.isEmpty && w.interrupts.isEmpty)
        XCTAssertEqual(status(sink), "not_delivered")
        XCTAssertEqual(reason(sink), "prompt_dismiss_failed")
        XCTAssertEqual(sink.receipts.last?["detail"] as? String, "Claude shows a menu that waits for your answer on the Mac.")
    }

    // MARK: - Startup questions (#2809)

    static let trustDetail = "Claude asks \"Trust this folder?\" and waits for your answer on the Mac."
    static let switchDetail = "Claude asks \"Switch model?\" and waits for your answer on the Mac."
    static let resumeDetail = "Claude asks \"Resume from summary?\" and waits for your answer on the Mac."
    static let unknownDetail = "Claude shows a menu that waits for your answer on the Mac."
    static let startup: [(word: DchListRow.Prompt, detail: String)] = [
        (.trust, trustDetail), (.modelSwitch, switchDetail), (.resumeSummary, resumeDetail), (.unknown, unknownDetail),
    ]
    static let question = AgentPrompt(question: "Do you want to proceed?", context: ["line"],
                                      options: [AgentPromptOption(digit: 1, label: "Yes", hint: nil),
                                                AgentPromptOption(digit: 2, label: "No", hint: "esc")])

    /// Not delivered with the exact reason and detail; nothing dismissed, typed or interrupted; the id is finished.
    func assertRefused(_ w: World, _ sink: Sink, _ detail: String, _ what: String, line: UInt = #line) {
        XCTAssertTrue(w.dismissed.isEmpty && w.said.isEmpty && w.interrupts.isEmpty, "no key: \(what)", line: line)
        XCTAssertEqual(sink.receipts.count, 1, what, line: line)
        XCTAssertEqual(status(sink), "not_delivered", what, line: line)
        XCTAssertEqual(reason(sink), "prompt_dismiss_failed", what, line: line)
        XCTAssertEqual(sink.receipts.last?["detail"] as? String, detail, what, line: line)
        XCTAssertEqual(sink.finishedIDs, ["m_1"], what, line: line)
    }

    func testStartupQuestionThatParsesIsPostedNeverDismissed() async {
        for (word, detail) in Self.startup {
            let (w, d, sink) = rig(["api": .blocked])
            w.words["api"] = [(0, word)]
            w.promptReads = [.reading, .prompt(Self.question)]
            await run(d, sink, msg(session: "api"))
            XCTAssertEqual(sink.posts.map(\.kind), ["prompt", "receipt"], "\(word)")
            XCTAssertEqual(sink.posts.first?.body["question"] as? String, "Do you want to proceed?")
            XCTAssertEqual((sink.posts.first?.body["options"] as? [[String: Any]])?.count, 2)
            assertRefused(w, sink, detail, "\(word)")
        }
    }

    func testStartupQuestionThatDoesNotParsePostsItsLines() async {
        for (word, detail) in Self.startup {
            let (w, d, sink) = rig(["api": .blocked])
            w.words["api"] = [(0, word)]
            w.promptReads = [.lines(["a line", "another"])]
            await run(d, sink, msg(session: "api"))
            XCTAssertEqual(sink.posts.map(\.kind), ["prompt", "receipt"], "\(word)")
            XCTAssertEqual(sink.posts.first?.body["lines"] as? [String], ["a line", "another"])
            assertRefused(w, sink, detail, "\(word)")
        }
    }

    func testStartupQuestionNeverReadNamesTheQuestion() async {
        for (word, detail) in Self.startup {
            let (w, d, sink) = rig(["api": .blocked])
            w.words["api"] = [(0, word)]
            w.promptReads = [.reading]
            await run(d, sink, msg(session: "api"))
            XCTAssertEqual(sink.posts.map(\.kind), ["receipt"], "nothing was read, so nothing is posted")
            assertRefused(w, sink, detail, "\(word)")
        }
    }

    /// The word goes while the prompt is read: that message is still refused (what was read may be the question); the
    /// next message finds no word and is dismissed and typed as today.
    func testWordGoneOnTheNextListRefusesThisMessageAndDeliversTheNext() async {
        let (w, d, sink) = rig(["api": .blocked])
        w.words["api"] = [(0, .trust), (1, nil)]
        w.promptReads = [.reading, .prompt(Self.question)]
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.t, 2, "the list changed during the read")
        assertRefused(w, sink, Self.trustDetail, "word gone")
        await run(d, sink, msg("m_2", seq: 2, session: "api"))
        XCTAssertEqual(w.dismissed, [Self.question])
        XCTAssertEqual(w.said.count, 1)
        XCTAssertEqual(status(sink), "delivered")
    }

    /// A startup question after an ordinary prompt was dismissed: no second dismissal (as today), the detail names it.
    func testStartupQuestionAfterADismissalNamesTheQuestion() async {
        let rows: [(DchListRow.Prompt?, String)] = [(.trust, Self.trustDetail), (.modelSwitch, Self.switchDetail),
                                                    (.resumeSummary, Self.resumeDetail), (.unknown, Self.unknownDetail),
                                                    (nil, "another prompt came up")]
        for (word, detail) in rows {
            let (w, d, sink) = rig(["api": .blocked])
            w.set("api", [(0, .blocked), (2, .blocked), (100, .idle)])
            w.words["api"] = [(0, nil), (2, word)]
            w.staysBlocked = true
            w.promptReads = [.prompt(Self.question)]
            await run(d, sink, msg(session: "api"))
            XCTAssertEqual(w.dismissed.count, 1, detail)
            XCTAssertTrue(w.said.isEmpty, detail)
            XCTAssertEqual(reason(sink), "prompt_dismiss_failed")
            XCTAssertEqual(sink.receipts.last?["detail"] as? String, detail)
        }
    }

    /// The word on a row that is not blocked changes nothing.
    func testWordOnAnIdleOrDoneRowIsTypedAsToday() async {
        for state in [AgentState.idle, .done] {
            let (w, d, sink) = rig(["api": state])
            w.words["api"] = [(0, .trust)]
            await run(d, sink, msg(session: "api"))
            XCTAssertEqual(w.said.count, 1)
            XCTAssertEqual(status(sink), "delivered")
        }
    }

    func testBusyRowIsRetriedEvery10sThenTheRefusal() async {
        let (w, d, sink) = rig(["api": .idle])
        w.refusal = (until: 30, text: AgentWindowText.busy)
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.sleeps, [10, 10, 10])
        XCTAssertEqual(w.said.last?.at, 30, "typed once the row is free")

        let (w2, d2, sink2) = rig(["api": .idle])
        w2.refusal = (until: 10_000, text: AgentWindowText.busy)
        await run(d2, sink2, msg(session: "api"))
        XCTAssertEqual(w2.sleeps.count, 12, "every 10 s for 2 minutes")
        XCTAssertTrue(w2.said.isEmpty)
        XCTAssertEqual(reason(sink2), "busy")
        XCTAssertEqual(sink2.receipts.last?["detail"] as? String, AgentWindowText.busy)
    }

    func testHeldRowOnTheSayIsTheBusyRowToo() async {
        let (w, d, sink) = rig(["api": .idle])
        var calls = 0
        w.sayAnswer = { _, _ in
            calls += 1
            if calls == 1 { throw ControlError(AgentWindowText.busy) }
            return .delivered
        }
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.sleeps, [10])
        XCTAssertEqual(status(sink), "delivered")
    }

    func testSessionGoneBeforeTypingIsNoSuchSessionNeverRerouted() async {
        let (w, d, sink) = rig(["api": .idle, "web": .idle])
        sink.defaultSession = "web"
        d.accept(msg(session: "api"), sink: sink)
        w.add("api", at: 0, nil)  // ended between routing and the queue's turn (row 5)
        await d.settled()
        XCTAssertTrue(w.said.isEmpty, "never rerouted to the default")
        XCTAssertEqual(status(sink), "no_such_session")
        XCTAssertEqual(sink.finishedIDs, ["m_1"])
    }

    func testSessionEndingDuringTheWaitIsNoSuchSession() async {
        let (w, d, sink) = rig()
        w.set("api", [(0, .working), (50, nil)])
        await run(d, sink, msg(session: "api"))
        XCTAssertTrue(w.interrupts.isEmpty && w.said.isEmpty)
        XCTAssertEqual(status(sink), "no_such_session")
        XCTAssertEqual(sink.finishedIDs, ["m_1"])
    }

    func testTwoSessionsRunInParallelWhileOneSessionIsFIFO() async {
        let (w, d, sink) = rig(["api": .idle, "web": .idle])
        w.holdSay = ["api"]
        defer { w.release("api") }
        d.accept(msg("m_2", seq: 2, session: "api"), sink: sink)
        d.accept(msg("m_1", seq: 1, session: "api"), sink: sink)
        d.accept(msg("m_3", seq: 3, session: "web"), sink: sink)
        for _ in 0..<200 where !(w.held["api"] != nil && w.said.count == 1) { await Task.yield() }
        XCTAssertEqual(w.said.map(\.name), ["web"], "web is typed while api's say is still out")
        XCTAssertEqual(sink.finishedIDs, ["m_3"])
        w.release("api")
        await d.settled()
        XCTAssertEqual(w.said.map(\.name), ["web", "api", "api"])
        XCTAssertEqual(Array(w.said.compactMap { $0.text.split(separator: "\n").first.map(String.init) }.suffix(2)),
                       ["[Prosper Remote: message m_1 from the operator, sent 2027-01-15 08:00 UTC]",
                        "[Prosper Remote: message m_2 from the operator, sent 2027-01-15 08:00 UTC]"], "FIFO by seq")
        XCTAssertEqual(sink.finishedIDs, ["m_3", "m_1", "m_2"])
    }

    func testUnknownOutcomeIsUnconfirmedAndNeverRetyped() async {
        let (w, d, sink) = rig(["api": .idle])
        w.sayAnswer = { _, _ in .unknown }
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.said.count, 1)
        XCTAssertEqual(status(sink), "delivered_unconfirmed")
        XCTAssertEqual(sink.receipts.count, 1)
    }

    func testFailedSayIsSayFailedAndRaisesNoNotice() async {
        let saved = ControlChanges.shared.present
        defer { ControlChanges.shared.present = saved }
        var notices: [String] = []
        ControlChanges.shared.present = { c, _, _ in notices.append(c.text) }
        let (w, d, sink) = rig(["api": .idle])
        w.sayAnswer = { name, changes in
            // As ControlSessionsTalk.start does on a failed outcome.
            changes.presentFailure(command: "sessions.say", title: "Message to \(name) failed", why: "a draft is in the composer", session: name)
            throw ControlError("\(name): not delivered: a draft is in the composer")
        }
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.said.count, 1)
        XCTAssertEqual(reason(sink), "say_failed")
        XCTAssertEqual(sink.receipts.last?["detail"] as? String, "api: not delivered: a draft is in the composer")
        XCTAssertTrue(notices.isEmpty, "the channel reports through its receipt only")
        XCTAssertTrue(w.changes.allSatisfy { $0 !== ControlChanges.shared })
    }

    func testInterruptRaisesNoNoticeEither() async {
        let (w, d, sink) = rig()
        w.set("api", [(0, .working)])
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.changes.count, 2)
        XCTAssertTrue(w.changes.allSatisfy { $0 === d.quiet })
    }

    func testFinishedIsCalledOncePerMessageOnEveryPath() async {
        let p = AgentPrompt(question: "Proceed?", context: [], options: [AgentPromptOption(digit: 1, label: "Yes", hint: nil)])
        let cases: [(String, @MainActor (World, Sink) -> Void, ChannelMessage)] = [
            ("delivered", { _, _ in }, msg(session: "api")),
            ("unconfirmed", { w, _ in w.sayAnswer = { _, _ in .unknown } }, msg(session: "api")),
            ("say failed", { w, _ in w.sayAnswer = { _, _ in throw ControlError("no") } }, msg(session: "api")),
            ("no name", { _, _ in }, msg()),
            ("empty text", { _, _ in }, msg(text: "@api ")),
            ("set default", { _, _ in }, msg(session: "api", setDefault: true)),
            ("unknown kind", { _, _ in }, msg(kind: "mystery")),
            ("list request", { _, _ in }, msg(kind: "list_request")),
            ("interrupt failed", { w, _ in w.set("api", [(0, .working)]); w.interruptThrows = true }, msg(session: "api")),
            ("dismiss failed", { w, _ in w.set("api", [(0, .blocked)]); w.promptReads = [.prompt(p)]; w.dismissAnswer = .unconfirmed }, msg(session: "api")),
            ("busy", { w, _ in w.refusal = (until: 10_000, text: "held") }, msg(session: "api")),
            ("ended", { w, _ in w.set("api", [(0, .working), (5, nil)]) }, msg(session: "api")),
        ]
        for (name, setup, m) in cases {
            let (w, d, sink) = rig(["api": .idle])
            setup(w, sink)
            await run(d, sink, m)
            XCTAssertEqual(sink.finishedIDs, ["m_1"], name)
            XCTAssertEqual(sink.posts.filter { $0.kind != "prompt" }.count, 1, name)
            XCTAssertLessThanOrEqual(w.said.count, 1, name)
        }
    }

    func testListRequestAnswersTheSessions() async {
        let (w, d, sink) = rig(["api": .working])
        sink.defaultSession = "api"
        await run(d, sink, msg(kind: "list_request"))
        XCTAssertEqual(sink.posts.first?.kind, "sessions")
        XCTAssertEqual(sink.posts.first?.body["default"] as? String, "api")
        XCTAssertEqual((sink.posts.first?.body["sessions"] as? [[String: Any]])?.first?["state"] as? String, "working")
        XCTAssertTrue(w.said.isEmpty)
    }

    func testPendingWaitSeamTakesTheMessageUntyped() async {
        let (w, d, sink) = rig(["api": .working])
        w.pendingWait = true
        await run(d, sink, msg(session: "api"))
        XCTAssertTrue(w.said.isEmpty && w.waits.isEmpty)
        XCTAssertEqual(sink.receipts.last?["via"] as? String, "wait")
    }

    // MARK: - Lifecycle

    /// Stop during start: a client stopped while a delivery runs answers nothing more; the next start answers the id
    /// prosper_restarted (ChannelClientTests.testInFlightAtLaunchComesBackAsProsperRestartedNeverRehanded's path).
    func testClientStoppedMidDeliveryAnswersNothingMore() async {
        let (w, d, sink) = rig(["api": .idle])
        w.holdSay = ["api"]
        defer { w.release("api") }
        d.accept(msg("m_1", seq: 1, session: "api"), sink: sink)
        d.accept(msg("m_2", seq: 2, session: "api"), sink: sink)
        for _ in 0..<200 where w.held["api"] == nil { await Task.yield() }
        XCTAssertTrue(w.held["api"] != nil)
        sink.generation += 1  // ChannelClient.stop
        w.release("api")
        await d.settled()
        XCTAssertEqual(w.said.count, 1, "the queued message is not typed")
        XCTAssertTrue(sink.posts.isEmpty)
        XCTAssertTrue(sink.finishedIDs.isEmpty)
    }

    /// Early exit: a prompt still being read after 10 s ends the message, nothing dismissed or typed.
    func testPromptStillReadingAfter10sEndsEarly() async {
        let (w, d, sink) = rig(["api": .blocked])
        w.promptReads = [.reading]
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(w.sleeps, [2, 2, 2, 2, 2])
        XCTAssertTrue(w.dismissed.isEmpty && w.said.isEmpty)
        XCTAssertEqual(reason(sink), "prompt_dismiss_failed")
        XCTAssertEqual(sink.finishedIDs, ["m_1"])
    }

    /// Failed rollback: a throw mid-queue settles that id and the queue goes on.
    func testThrowMidQueueFinishesThatIdAndTheQueueGoesOn() async {
        let (w, d, sink) = rig(["api": .idle])
        w.sayAnswer = { _, _ in
            if w.said.count == 1 { throw ControlError("boom") }
            return .delivered
        }
        await run(d, sink, msg("m_1", seq: 1, session: "api"), msg("m_2", seq: 2, session: "api"))
        XCTAssertEqual(w.said.count, 2)
        XCTAssertEqual(sink.receipts.compactMap { $0["status"] as? String }, ["not_delivered", "delivered"])
        XCTAssertEqual(sink.finishedIDs, ["m_1", "m_2"])
    }

    /// Through a real ChannelClient (no transport, a tempDir() state, scratch defaults): the receipt joins its outbox.
    func testDeliverThroughTheClientQueuesTheReceipt() async {
        let c = ChannelClient(dir: tempDir(), defaults: scratchDefaults("channel-delivery"), center: NotificationCenter())
        c.transport = { _ in nil }
        c.writeState = { _, _ in true }
        let (w, d, _) = rig(["api": .idle])
        d.deliver(msg(session: "api"), client: c)
        await d.settled()
        XCTAssertEqual(w.said.count, 1)
        XCTAssertEqual(c.state.outbox.count, 1)
        XCTAssertEqual(c.state.outbox.first?.kind, "receipt")
        XCTAssertTrue(c.state.outbox.first?.bodyJSON.contains(#""status":"delivered""#) == true)
    }

    // MARK: - The relay's limits (channelLogic.mjs: UTF-16 units, body_json at most 24000)

    func units(_ b: [String: Any]?) -> Int { b.map { ChannelDelivery.jsonLength($0) } ?? Int.max }

    /// A Bash dialog over a long heredoc: 250 context lines of 3000 characters. The phone gets at most 200 entries, each
    /// within 2000 units, the last saying how many were left out, the whole body under the cap; dismiss gets the original.
    func testLongPromptIsClippedToTheRelayLimitsAndDismissGetsTheParsedOne() async {
        let (w, d, sink) = rig(["api": .blocked])
        let context = (0..<250).map { "line \($0) " + String(repeating: "x", count: 3000) }
        let p = AgentPrompt(question: "Do you want to proceed?", context: context,
                            options: [AgentPromptOption(digit: 1, label: "Yes", hint: nil),
                                      AgentPromptOption(digit: 2, label: "No", hint: "esc")])
        w.promptReads = [.prompt(p)]
        await run(d, sink, msg(session: "api"))
        let posted = sink.posts.first { $0.kind == "prompt" }?.body
        let list = posted?["context"] as? [String] ?? []
        XCTAssertFalse(list.isEmpty)
        XCTAssertLessThanOrEqual(list.count, 200)
        XCTAssertTrue(list.allSatisfy { $0.utf16.count <= 2000 })
        XCTAssertTrue(list.last?.hasSuffix("left out") == true, "the last kept entry says lines were left out")
        XCTAssertLessThan(units(posted), 24000)
        XCTAssertEqual(w.dismissed, [p], "dismissPrompt gets the prompt as parsed, not the clipped one")
        XCTAssertEqual(w.dismissed.last?.context.count, 250)
        XCTAssertEqual(status(sink), "delivered")
    }

    func testLongTitleIsClippedTo400InTheReceipt() async {
        let (w, d, sink) = rig(["api": .idle])
        w.titles["api"] = String(repeating: "t", count: 500)
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(status(sink), "delivered")
        let title = (sink.receipts.last?["session"] as? [String: Any])?["title"] as? String
        XCTAssertEqual(title?.utf16.count, 400)
    }

    /// 400 emoji are 400 Characters but 800 UTF-16 units: the detail keeps 500 units at most, never half a pair.
    func testEmojiDetailStaysWithin500UnitsAndIsNotSplit() async {
        let (w, d, sink) = rig(["api": .idle])
        w.sayAnswer = { _, _ in throw ControlError(String(repeating: "😀", count: 400)) }
        await run(d, sink, msg(session: "api"))
        XCTAssertEqual(reason(sink), "say_failed")
        let detail = sink.receipts.last?["detail"] as? String ?? ""
        XCTAssertGreaterThan(detail.utf16.count, 400)
        XCTAssertLessThanOrEqual(detail.utf16.count, 500)
        XCTAssertTrue(detail.unicodeScalars.allSatisfy { $0 == "😀" || $0 == "…" }, "no half surrogate pair")
        XCTAssertEqual(ChannelDelivery.clip("😀😀😀", 3), "😀…")
        XCTAssertEqual(ChannelDelivery.clip("😀😀😀", 6), "😀😀😀")
    }

    /// 50 sessions with 128-unit names and 400-unit titles are over 24000 as rows: the last rows go, the receipt fits.
    func testLongSessionListKeepsTheReceiptUnderTheBodyCap() async {
        var all: [String: AgentState] = [:]
        for i in 0..<50 { all[String(format: "api-%03d-", i) + String(repeating: "n", count: 120)] = .idle }
        let (w, d, sink) = rig(all)
        for n in all.keys { w.titles[n] = String(repeating: "T", count: 400) }
        await run(d, sink, msg())
        XCTAssertEqual(status(sink), "no_such_session")
        let rows = sink.receipts.last?["sessions"] as? [[String: Any]] ?? []
        XCTAssertFalse(rows.isEmpty)
        XCTAssertLessThan(rows.count, 50, "rows were dropped to fit")
        XCTAssertLessThan(units(sink.receipts.last), 24000)
    }
}
