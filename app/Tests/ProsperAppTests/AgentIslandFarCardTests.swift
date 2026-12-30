import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel

/// #3285: the question of another Mac's session, read and answered from its row in the island. Fakes only: every call is
/// recorded and answered here, the list's child is AgentWindowRemoteFollowTests' fake, the panel is bare and never ordered.
@MainActor
final class AgentIslandFarCardTests: XCTestCase {
    typealias Far = AgentIslandFarTests
    typealias Follows = AgentWindowRemoteFollowTests.Rig
    nonisolated static let key = AgentSessionKey(dir: "@studio", name: "api")
    static let front = #","claude_foreground":true"#

    nonisolated static func bash(_ command: String) -> String {
        """
        ──────────────────────────────────────────────────────────────────────────────────────────
         Bash command

           \(command)
           Clean and rebuild

         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for make commands in /Users/example/proj
           3. No, and tell Claude what to do differently (esc)
        """
    }
    nonisolated static let screen = bash("make clean"), other = bash("make release")
    nonisolated static let codex = """
      Would you like to run the following command?

      Reason: clean the build directory

      $ rm -rf build

    › 1. Yes, proceed (y)
      2. Yes, and don't ask again for this command in this session (a)
      3. No, and tell Codex what to do differently (esc)

      Press enter to confirm or esc to cancel
    """

    override func setUp() async throws {
        let saved = (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed, ThemeRuntime.scale)
        _ = ThemeStore.shared
        ThemeRuntime.scale = 1
        (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed) = (true, true)
        addTeardownBlock { @MainActor in
            (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed, ThemeRuntime.scale) = saved
        }
    }

    // MARK: The rig

    /// The other Macs: what each verb answers, and what happens on this Mac while it runs.
    final class Macs: @unchecked Sendable {
        private let lock = NSLock()
        private var _args: [[String]] = [], _withErrors: [[String]] = [], _limits: [Int] = []
        private var _replies: [String: (Int32, String)] = ["--status": (0, "blocked\n"), "--read": (0, AgentIslandFarCardTests.screen), "--send": (0, "")]
        private var _during: [String: @MainActor @Sendable () -> Void] = [:]
        var args: [[String]] { lock.withLock { _args } }
        var withErrors: [[String]] { lock.withLock { _withErrors } }
        var limits: [Int] { lock.withLock { _limits } }
        var verbs: [String] { args.map { $0.count > 2 ? $0[2] : "?" } }
        var sends: [[String]] { args.filter { $0.contains("--send") } }
        func says(_ verb: String, _ status: Int32 = 0, _ out: String = "") { lock.withLock { _replies[verb] = (status, out) } }
        /// Once, on main, while the next `verb` runs.
        func during(_ verb: String, _ f: @escaping @MainActor @Sendable () -> Void) { lock.withLock { _during[verb] = f } }
        func run(_ a: [String], _ max: Int, errors: Bool) -> (status: Int32, out: Data) {
            let verb = a.count > 2 ? a[2] : "?"
            let (reply, f) = lock.withLock {
                _args.append(a)
                _limits.append(max)
                if errors { _withErrors.append(a) }
                return (_replies[verb] ?? (2, ""), _during.removeValue(forKey: verb))
            }
            if let f { DispatchQueue.main.sync { MainActor.assumeIsolated { f() } } }
            return (reply.0, Data(reply.1.utf8))
        }
    }

    final class Rig {
        let c: AgentIslandController, l: AgentRemoteSessions, f: Follows, macs = Macs(), st: AgentIslandStore
        var layouts = 0
        init(_ c: AgentIslandController, _ l: AgentRemoteSessions, _ f: Follows, _ st: AgentIslandStore) { (self.c, self.l, self.f, self.st) = (c, l, f, st) }
        @MainActor func list(_ rows: [String]) { f.follows.last?.send(Far.line(rows)) }
        @MainActor var card: AgentCard? { st.farAnswers.cards[AgentIslandFarCardTests.key]?.card }
        @MainActor var word: String? { st.farAnswers.words[AgentIslandFarCardTests.key] }
        @MainActor var remote: AgentSidebar.Remote? { st.far.rows.first { $0.name == "api" } }
    }

    static func api(_ state: String? = "blocked", activity: Int = 1_767_000_060, stale: Bool = false, more: String = front) -> String {
        Far.row("api", state, activity: activity, stale: stale, more: more)
    }

    private func until(_ what: String, _ seconds: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(done(), what, file: file, line: line)
    }

    /// Time for a call that must not come.
    private func quiet() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }

    private func rig(dch: [Int]? = [1, 310, 0]) throws -> Rig {
        let f = Follows(), l = AgentRemoteSessions()
        l.remoteRun = { _, _ in nil }
        l.remoteHistoryRun = { _, _ in nil }
        l.remoteClock = { f.clock }
        l.remoteFollowVersion = { [1, 310, 0] }
        l.remoteFollowStart = { args, _, data, exit in
            let child = AgentWindowRemoteFollowTests.FakeFollow(args, data, exit)
            f.follows.append(child)
            return child
        }
        l.remoteAfter = { delay, work in f.delays.append(delay); f.pending.append(work) }
        let c = AgentIslandController(remotes: l)
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.after = { _, _ in }
        c.noteAfter = { _, _ in }
        c.monitorClicks = { _ in nil }
        c.monitorOwnClicks = { _ in "local" }
        c.removeMonitor = { _ in }
        c.pollEvery = 3600
        c.makePoller = { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }) }
        c.orderPanelFront = { _ in }
        c.planUsage = { _, _ in nil }
        c.historyDirs = { [] }
        c.readHistory = { _, _ in [] }
        c.listSessions = { _ in [] }
        c.runDch = { _, _, _ in nil }
        var ticked = false
        c.onSessions = { if $0 != nil { ticked = true } }
        let panel = AgentIslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.currentGeometry = { AgentIslandControllerTests.geometry }
        c.extLive = true
        c.reload()
        until("the launch tick applied") { ticked }
        c.panel = panel
        let r = Rig(c, l, f, try XCTUnwrap(c.store))
        c.currentGeometry = { [weak r] in r?.layouts += 1; return AgentIslandControllerTests.geometry }
        c.controlDch = { dch.map { DchCommand.Binary(path: "/fake/dch", version: $0) } }
        let macs = XrayFarMacs(), fake = r.macs
        macs.run = { _, path, args, _, max in path == "/fake/dch" ? fake.run(args, max, errors: false) : (2, Data()) }
        macs.runWithErrors = { _, path, args, _, max in path == "/fake/dch" ? fake.run(args, max, errors: true) : (2, Data()) }
        c.farReads.macs = macs
        // The launch tick's empty list still waits for the first opening; the control dch comes with the History.
        // An island with no row does not open: a quiet one of another Mac opens it, and is gone after.
        r.list([Far.row("web")])
        c.setExpanded(true)
        until("the control dch is known") { r.st.controlDch?.version == dch }
        c.setExpanded(false)
        r.list([])
        XCTAssertTrue(c.deferred == nil && !r.st.expanded && r.st.far.rows.isEmpty && r.macs.args.isEmpty, "a clean start")
        return r
    }

    /// The island open, api of studio waiting, its card up.
    private func open(_ rows: [String]? = nil) throws -> (r: Rig, p: AgentPrompt) {
        let r = try rig()
        r.list(rows ?? [Self.api()])
        r.c.setExpanded(true)
        until("its card") { r.card != nil }
        guard case .prompt(let p)? = r.card else { XCTFail("no prompt: \(String(describing: r.card))"); throw XCTSkip("no prompt") }
        return (r, p)
    }

    private func press(_ r: Rig, _ p: AgentPrompt, _ digit: Int = 1) throws {
        r.c.answer(far: try XCTUnwrap(r.remote), p, try XCTUnwrap(p.options.first { $0.digit == digit }))
    }

    private func settled(_ r: Rig, file: StaticString = #filePath, line: UInt = #line) {
        until("the answer ended", file: file, line: line) { r.c.farReads.answering.isEmpty }
    }

    // MARK: The calls

    func testTheThreeCallsInTheirOrderAndOneKey() throws {
        let (r, p) = try open()
        let read = ["--host", "studio", "--read", "api"]
        XCTAssertEqual(r.macs.args, [read])
        try press(r, p)
        XCTAssertTrue(r.card == nil, "the buttons go at once")
        settled(r)
        XCTAssertEqual(r.macs.args, [read, ["--host", "studio", "--status", "api"], read, ["--host", "studio", "--send", "api", "--", "1"]])
        XCTAssertEqual(r.macs.withErrors, r.macs.sends, "only there dch says a text was dropped")
        XCTAssertEqual(r.macs.limits.first, 1 << 20)
        XCTAssertEqual(r.macs.limits.dropFirst(2).first, 1 << 20)
        quiet()
        XCTAssertTrue(r.word == nil && r.card == nil, "sent: the next list says the rest")
        XCTAssertEqual(r.macs.verbs.count, 4, "the same list reads nothing again")
        r.list([Self.api(activity: 1_767_000_070)])
        until("a new question") { r.card != nil }
        XCTAssertEqual(r.macs.verbs.last, "--read")
    }

    func testCodexGetsItsLetter() throws {
        let r = try rig()
        r.macs.says("--read", 0, Self.codex)
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("its card") { r.card != nil }
        guard case .prompt(let p)? = r.card else { return XCTFail("no prompt") }
        XCTAssertTrue(p.codex)
        try press(r, p, 3)
        quiet()
        XCTAssertEqual(r.macs.sends, [], "(esc) has no letter")
        try press(r, p, 2)
        settled(r)
        XCTAssertEqual(r.macs.sends, [["--host", "studio", "--send", "api", "--", "a"]])
    }

    func testAnythingButTheSameDialogStillWaitingTypesNothing() throws {
        let typing = Self.screen.replacingOccurrences(of: "3. No, and tell Claude what to do differently (esc)", with: "3. Type something.")
        for (name, status, screen) in [("works", "working", Self.screen), ("idle", "idle\n", Self.screen), ("no word", "", Self.screen),
                                       ("another command", "blocked", Self.other), ("no dialog", "blocked", "$ "), ("other options", "blocked", typing)] {
            let (r, p) = try open()
            r.macs.says("--status", 0, status)
            r.macs.says("--read", 0, screen)
            try press(r, p)
            settled(r)
            XCTAssertEqual(r.macs.sends, [], name)
            XCTAssertEqual(r.card, .changed, name)
            if status != "blocked" { XCTAssertEqual(r.macs.verbs, ["--read", "--status"], name) }
        }
    }

    func testHowEachCallCanEnd() throws {
        let unknown = "studio did not answer: it may have been answered. Look at it there."
        let old = "Not sent: Prosper or dch on that Mac is too old"
        let dropped = "dch: api: input dropped: the program is not reading (4 MB held); the text's start may still be in its input\n"
        let table: [(verb: String, status: Int32, out: String, word: String?, sends: Int)] = [
            ("--status", 1, "", "Not sent: that Mac could not read it", 0), ("--status", 4, "", "Not sent: that Mac does not answer", 0),
            ("--status", 6, "", old, 0), ("--status", 7, "", "Not sent: that Mac does not answer", 0), ("--status", -1, "", "Not sent: that Mac does not answer", 0),
            ("--read", 3, "", "Not sent: that Mac could not read it", 0), ("--read", 6, "", old, 0), ("--read", 7, Self.screen, "Not sent: that Mac does not answer", 0),
            ("--read", -1, "", "Not sent: that Mac does not answer", 0), ("--read", DchCommand.overCap, "", "Not sent: that Mac could not read it", 0),
            ("--send", 0, "", nil, 1), ("--send", 1, dropped, AgentWindowText.notDelivered, 1), ("--send", 1, "dch: studio: busy\n", unknown, 1),
            ("--send", 4, "", unknown, 1), ("--send", 6, "", old, 1), ("--send", 7, "", unknown, 1), ("--send", -1, "", unknown, 1),
            ("--send", 137, "", unknown, 1),
        ]
        for t in table {
            let (r, p) = try open(), name = "\(t.verb) \(t.status)"
            r.macs.says(t.verb, t.status, t.out)
            try press(r, p)
            settled(r)
            XCTAssertEqual(r.word, t.word, name)
            quiet()
            XCTAssertEqual(r.macs.sends.count, t.sends, "\(name): never again by itself")
            XCTAssertNotEqual(r.card, .changed, name)
        }
    }

    // MARK: Not known whether it arrived

    func testAfterAnUnclearAnswerNothingMoreUntilTheRowMoves() throws {
        let (r, p) = try open()
        r.macs.says("--send", -1)
        try press(r, p)
        settled(r)
        let calls = r.macs.verbs.count, word = r.word
        XCTAssertTrue(word?.contains("may have been answered") == true, word ?? "no word")
        let line = try XCTUnwrap(AgentIslandView(store: r.st).lines.compactMap { if case .far(let x) = $0 { x } else { nil } }.first)
        XCTAssertEqual(line.notice, word, "the row says it")
        r.list([Self.api(), Far.row("web")])   // the next list, api as it was
        r.c.refreshCards()
        r.list([Self.api(stale: true), Far.row("web")])   // quiet for a moment
        r.list([Far.row("web")])   // and away
        r.list([Self.api(), Far.row("web")])
        r.c.setExpanded(false)
        r.c.setExpanded(true)
        quiet()
        XCTAssertEqual(r.macs.verbs.count, calls, "not read, not sent")
        XCTAssertTrue(r.card == nil)
        XCTAssertEqual(r.word, word)
        try press(r, p)
        quiet()
        XCTAssertEqual(r.macs.sends.count, 1)
        r.list([Self.api(activity: 1_767_000_090)])
        XCTAssertTrue(r.word == nil, "it moved")
        until("its card is back") { r.card != nil }
        XCTAssertEqual(r.macs.sends.count, 1)
    }

    func testAnIslandSwitchedOffAndOnStillSaysSo() throws {
        let (r, p) = try open()
        r.macs.says("--send", 7)
        try press(r, p)
        settled(r)
        let calls = r.macs.verbs.count
        r.c.extLive = false
        r.c.reload()
        XCTAssertTrue(r.c.store == nil)
        r.c.extLive = true
        r.c.reload()
        r.list([Self.api(), Far.row("web")])
        let st = try XCTUnwrap(r.c.store)
        r.c.setExpanded(true)
        quiet()
        XCTAssertTrue(st.farAnswers.words[Self.key]?.contains("may have been answered") == true, "\(st.farAnswers.words)")
        XCTAssertEqual(r.macs.verbs.count, calls)
    }

    func testTwoClicksSendOnce() throws {
        let (r, p) = try open()
        try press(r, p)
        try press(r, p, 3)
        r.macs.during("--read") { [weak r] in   // and one while the calls run, from a card drawn before
            guard let r, let x = r.remote, let o = p.options.first else { return }
            r.c.answer(far: x, p, o)
        }
        settled(r)
        quiet()
        XCTAssertEqual(r.macs.sends, [["--host", "studio", "--send", "api", "--", "1"]])
        try press(r, p)
        quiet()
        XCTAssertEqual(r.macs.sends.count, 1, "the card of an answer that went is no card")
    }

    // MARK: Who is in front

    func testOnlyASaidTrueGivesButtons() throws {
        for (more, why) in [("", "does not say"), (#","claude_foreground":false"#, "not in front"), (#","claude_foreground":null"#, "does not say"),
                            (#","claude_foreground":1"#, "does not say"), (#","claude_foreground":"true""#, "does not say")] {
            let r = try rig()
            r.list([Self.api(more: more + #","state_reason":"Trust this folder?""#)])
            r.c.setExpanded(true)
            quiet()
            XCTAssertEqual(r.macs.args, [], more)
            let p = try XCTUnwrap(AgentPrompt.parse(Self.screen)), x = try XCTUnwrap(r.remote)
            r.st.farAnswers.cards[Self.key] = .init(.prompt(p), of: x)
            let row = try XCTUnwrap(r.st.drawnRows.first)
            XCTAssertTrue(r.st.farCard(for: row) == nil, "never drawn: \(more)")
            XCTAssertEqual(r.st.farCardsHeight, 0)
            r.c.answer(far: x, p, try XCTUnwrap(p.options.first))
            quiet()
            XCTAssertEqual(r.macs.args, [], "nor answered when asked outright: \(more)")
            XCTAssertEqual(r.st.farWhy(row).first, "Trust this folder?")
            XCTAssertTrue(r.st.farWhy(row).last?.contains(why) == true, "\(r.st.farWhy(row))")
        }
    }

    func testItTurnsFalseAfterTheCard() throws {
        let gone = Self.api(more: #","claude_foreground":false"#)
        let (r, p) = try open()
        let was = try XCTUnwrap(r.remote)
        r.list([gone])
        XCTAssertTrue(r.card == nil, "the card goes")
        r.c.answer(far: was, p, try XCTUnwrap(p.options.first))
        quiet()
        XCTAssertEqual(r.macs.verbs, ["--read"])
        for verb in ["--status", "--read"] {
            let (r, p) = try open()
            r.macs.during(verb) { [weak r] in r?.list([gone]) }
            try press(r, p)
            settled(r)
            XCTAssertEqual(r.macs.sends, [], "during \(verb)")
            XCTAssertEqual(r.word, "Not sent: Claude is not in front in that session", verb)
        }
    }

    // MARK: What can happen meanwhile

    func testWhatEndsAnAnswerOnItsWay() throws {
        let ways: [(String, @MainActor @Sendable (Rig) -> Void)] = [
            ("quiet", { $0.list([Self.api(stale: true)]) }), ("gone", { $0.list([Far.row("web")]) }),
            ("on another Mac", { $0.list([Far.row("api", "blocked", host: "mini", more: Self.front)]) }), ("works", { $0.list([Self.api("working")]) }),
            ("the list's child ended", { $0.f.follows.last?.exit(1) }),
            ("switched off", { AgentIslandPane.otherMacsToggled(false, $0.c) }),
            ("the island off", { $0.c.extLive = false; $0.c.reload() }), ("dark", { $0.c.screenChanged(.sleep) }),
        ]
        for (name, happens) in ways {
            Preferences.agentIslandOtherMacs = true
            let (r, p) = try open()
            r.macs.during("--read") { [weak r] in if let r { happens(r) } }
            try press(r, p)
            settled(r)
            quiet()
            XCTAssertEqual(r.macs.sends, [], name)
        }
    }

    /// As a local answer: the click was a person's, and closing takes no click back.
    func testAClosedIslandLetsTheAnswerGoOn() throws {
        let (r, p) = try open()
        r.macs.during("--status") { [weak r] in r?.c.setExpanded(false) }
        try press(r, p)
        settled(r)
        XCTAssertEqual(r.macs.sends.count, 1)
        XCTAssertTrue(r.card == nil)
    }

    func testAReadThatComesTooLateIsNoCard() throws {
        let ways: [(String, @MainActor @Sendable (Rig) -> Void)] = [
            ("closed", { $0.c.setExpanded(false) }), ("quiet", { $0.list([Self.api(stale: true)]) }), ("gone", { $0.list([Far.row("web")]) }),
            ("on another Mac", { $0.list([Far.row("api", "idle", host: "mini")]) }), ("dark", { $0.c.screenChanged(.sleep) }),
        ]
        for (name, happens) in ways {
            let r = try rig()
            r.list([Self.api()])
            r.macs.during("--read") { [weak r] in if let r { happens(r) } }
            r.c.setExpanded(true)
            until("read") { r.macs.verbs == ["--read"] }
            quiet()
            XCTAssertTrue(r.card == nil, name)
            XCTAssertTrue(r.c.farReads.out.isEmpty && r.c.farReads.readAt.isEmpty, name)
            guard name == "closed" else { continue }
            r.c.setExpanded(true)
            until("read anew") { r.card != nil }
        }
    }

    func testAMoveWhileItIsReadReadsOnceMore() throws {
        let r = try rig()
        r.list([Self.api()])
        r.macs.during("--read") { [weak r] in
            r?.list([Self.api(activity: 1_767_000_061)])
            r?.macs.says("--read", 0, AgentIslandFarCardTests.other)
        }
        r.c.setExpanded(true)
        until("both reads") { r.macs.verbs.count == 2 && r.c.farReads.out.isEmpty }
        XCTAssertEqual(r.card, .prompt(try XCTUnwrap(AgentPrompt.parse(Self.other))))
        r.c.refreshCards()
        quiet()
        XCTAssertEqual(r.macs.verbs.count, 2)
    }

    // MARK: A read that failed, and a click during a read (#3360)

    private static func notRead(_ why: String) -> AgentCard { .context(["Not read: " + why]) }

    func testAFailedReadSaysWhyAndIsTriedAgainOnlyByAClick() throws {
        let r = try rig()
        r.macs.says("--read", 1)
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("why") { r.card != nil }
        XCTAssertEqual(r.card, Self.notRead("that Mac could not read it"))
        XCTAssertTrue(r.st.farAnswers.cards[Self.key]?.failed == true)
        r.c.refreshCards()
        r.list([Self.api(), Far.row("web")])
        quiet()
        XCTAssertEqual(r.macs.verbs, ["--read"], "never again by itself")
        let x = try XCTUnwrap(r.remote)
        r.macs.says("--read", 4)
        r.c.readAgain(far: x)
        XCTAssertTrue(r.card == nil, "its button goes at once")
        r.c.readAgain(far: x)
        until("why again") { r.card != nil }
        XCTAssertEqual(r.card, Self.notRead("that Mac does not answer"))
        quiet()
        XCTAssertEqual(r.macs.verbs.count, 2, "two clicks, one read")
        r.macs.says("--read", 0, Self.screen)
        r.list([Self.api(activity: 1_767_000_070), Far.row("web")])
        until("it moved: read as before") { r.card == .prompt(AgentPrompt.parse(Self.screen)!) }
        XCTAssertTrue(r.st.farAnswers.cards[Self.key]?.failed == false)
        r.c.readAgain(far: x)
        quiet()
        XCTAssertEqual(r.macs.verbs.count, 3, "a card with a question has no Try again")
    }

    func testTryAgainIsTheCardsOneButtonAndBringsTheQuestion() throws {
        let r = try rig()
        r.macs.says("--read", 7)
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("why") { r.card != nil }
        r.macs.says("--read", 0, Self.screen)
        var view = AgentIslandView(store: r.st)
        view.onFarAgain = { r.c.readAgain(far: $0) }
        let line = try XCTUnwrap(view.lines.compactMap { if case .far(let x) = $0 { x } else { nil } }.first), c = try XCTUnwrap(line.card)
        XCTAssertTrue(c.failed)
        let drawn = AgentPromptCardView(card: c.card, title: c.title, again: line.again)
            .frame(width: AgentIslandGeometry.expandedWidth - 2 * AgentIslandGeometry.listInset)
        XCTAssertEqual(NSHostingView(rootView: drawn).fittingSize.height, c.height, accuracy: 1)
        line.again()
        until("the question") { r.st.farAnswers.cards[Self.key]?.failed == false }
        XCTAssertEqual(r.card, .prompt(try XCTUnwrap(AgentPrompt.parse(Self.screen))))
        XCTAssertEqual(r.macs.verbs, ["--read", "--read"])
    }

    /// The read worked and shows no question: the card a session of this Mac gets, no failure. Not waiting any more: no card.
    func testAReadWithoutAQuestionIsNoFailure() throws {
        let r = try rig(), text = "$ make\nok\n"
        r.macs.says("--read", 0, text)
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("its card") { r.card != nil }
        XCTAssertEqual(r.card, AgentPrompt.card(screen: text))
        XCTAssertTrue(r.st.farAnswers.cards[Self.key]?.failed == false)
        for status in [Int32(0), 1] {
            let r = try rig()
            r.macs.says("--read", status, text)
            r.macs.during("--read") { [weak r] in r?.list([Self.api("working")]) }
            r.list([Self.api()])
            r.c.setExpanded(true)
            until("read") { r.macs.verbs == ["--read"] && r.c.farReads.out.isEmpty }
            quiet()
            XCTAssertTrue(r.card == nil, "\(status): it moved on")
        }
    }

    func testAClickThatCutsAReadBringsTheNewQuestion() throws {
        let (r, p) = try open()
        r.macs.says("--read", 0, Self.other)
        r.list([Self.api(activity: 1_767_000_070)])
        XCTAssertFalse(r.c.farReads.out.isEmpty, "control: the new question is being read")
        try press(r, p)
        settled(r)
        let new = AgentCard.prompt(try XCTUnwrap(AgentPrompt.parse(Self.other)))
        until("the new question") { r.card == new }
        let reads = r.macs.verbs.count
        quiet()
        XCTAssertEqual(r.macs.verbs.count, reads, "read once more, not in a loop")
        XCTAssertEqual(r.macs.sends, [])
    }

    func testAnOldCardWithNoReadCutIsNotReadAgain() throws {
        let (r, p) = try open()
        r.macs.says("--read", 0, Self.other)
        try press(r, p)
        settled(r)
        quiet()
        XCTAssertEqual(r.card, .changed)
        XCTAssertEqual(r.macs.verbs, ["--read", "--status", "--read"])
    }

    // MARK: This Mac beside it

    final class Here: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.withLock { _calls } }
        func add(_ s: String) { lock.withLock { _calls.append(s) } }
        var io: AgentPromptIO {
            AgentPromptIO(read: { self.add("read \($0.dir)"); return AgentIslandFarCardTests.other }, status: { self.add("status \($0.dir)"); return "blocked" },
                          send: { self.add("send \($0.dir) \($1)") })
        }
    }

    private static let own = AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api"), alias: "", activity: 1_767_000_000, state: .blocked, agents: 0)

    func testTheSameNameHereAndThereNeverMeet() throws {
        let r = try rig(), here = Here(), own = Self.own
        r.c.io = here.io
        r.st.sessions = [own]
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("both cards") { r.card != nil && r.st.cards[own.key] != nil }
        XCTAssertEqual(here.calls, ["read /tmp/dch-test"])
        XCTAssertEqual(r.macs.verbs, ["--read"])
        guard case .prompt(let p)? = r.card, case .prompt(let q)? = r.st.cards[own.key] else { return XCTFail("no prompts") }
        XCTAssertNotEqual(p, q)
        XCTAssertEqual(r.st.cardsHeight, AgentIslandGeometry.cardHeight(.prompt(q)) + (r.st.farAnswers.cards[Self.key]?.height ?? 0))
        try press(r, p)
        settled(r)
        XCTAssertEqual(here.calls, ["read /tmp/dch-test"], "nothing here")
        XCTAssertEqual(r.macs.sends.count, 1)
        XCTAssertEqual(r.st.cards[own.key], .prompt(q), "its card stays")
        r.c.answer(own, q, try XCTUnwrap(q.options.first))
        until("typed here") { here.calls.last == "send /tmp/dch-test 1" }
        quiet()
        XCTAssertEqual(r.macs.verbs.count, 4, "nothing there")
    }

    func testASlowMacHoldsBackNoLocalCard() throws {
        let r = try rig(), here = Here(), own = Self.own, go = DispatchSemaphore(value: 0), fake = r.macs
        r.c.farReads.macs.run = { _, _, args, _, max in
            go.wait()
            return fake.run(args, max, errors: false)
        }
        r.c.io = here.io
        r.st.sessions = [own]
        r.list([Self.api(), Far.row("web", "blocked", more: Self.front)])
        r.c.setExpanded(true)
        until("the local card") { r.st.cards[own.key] != nil }
        XCTAssertTrue(r.card == nil)
        XCTAssertEqual(r.macs.args, [])
        go.signal()
        until("the first of the two") { r.macs.args.count == 1 && r.st.farAnswers.cards.count == 1 }
        quiet()
        XCTAssertEqual(r.macs.args.count, 1, "one read at a time for a Mac")
        go.signal()
        until("the second") { r.st.farAnswers.cards.count == 2 }
    }

    /// OQ-2837: Always allow stays with the Mac that runs the session.
    func testAlwaysAllowTypesNothingThere() throws {
        let r = try rig()
        r.c.autoAllowOn = { true }
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("its card") { r.card != nil }
        r.c.refreshCards()
        r.list([Self.api(activity: 1_767_000_070)])
        until("read again") { r.macs.verbs.count == 2 && r.c.farReads.out.isEmpty }
        quiet()
        XCTAssertEqual(r.macs.verbs, ["--read", "--read"], "a plain permission prompt waits for a person")
        XCTAssertTrue(r.word == nil && r.st.actions.isEmpty)
        XCTAssertFalse(r.c.heldByAutoAllow(Self.key))
    }

    // MARK: What the card and the row show

    func testTheCardNamesItsMacAndTakesTheHeightItCounts() throws {
        let (r, p) = try open()
        let c = try XCTUnwrap(r.st.farCard(for: try XCTUnwrap(r.st.drawnRows.first)))
        XCTAssertEqual(c.title, ["api on studio"])
        XCTAssertEqual(c.height, AgentIslandGeometry.cardHeight(.prompt(p)) + AgentIslandGeometry.cardQuestion)
        let view = AgentPromptCardView(card: c.card, title: c.title).frame(width: AgentIslandGeometry.expandedWidth - 2 * AgentIslandGeometry.listInset)
        XCTAssertEqual(NSHostingView(rootView: view).fittingSize.height, c.height, accuracy: 1)
        XCTAssertEqual(r.st.size.height, r.st.geometry.expandedSize(rows: r.st.rowHeights, cards: c.height, tabs: r.st.showsTabRow).height)
        var x = try XCTUnwrap(r.remote)
        x.alias = String(repeating: "long name ", count: 15) + "\u{202E}"
        let long = AgentIslandFarAnswers.Card(.changed, of: x)
        XCTAssertGreaterThan(long.title.count, 1)
        XCTAssertTrue(long.title.last?.hasSuffix("on studio") == true, "\(long.title)")
        XCTAssertFalse(long.named.unicodeScalars.contains { OutsideText.isUnseen($0) })
        r.list([Self.api().replacingOccurrences(of: #""alias":"""#, with: #""alias":"build""#)])
        XCTAssertEqual(r.st.farAnswers.cards[Self.key]?.title, ["build on studio"], "renamed there")
    }

    /// Off on a local card, off here.
    func testAnOptionTheCardDoesNotEnableSendsNothing() throws {
        let mode = Self.screen.replacingOccurrences(of: "make clean", with: "make " + String(repeating: "x", count: 4000))
        let r = try rig()
        r.macs.says("--read", 0, mode)
        r.list([Self.api()])
        r.c.setExpanded(true)
        until("its card") { r.card != nil }
        guard case .prompt(let p)? = r.card else { return XCTFail("no prompt") }
        let yes = try XCTUnwrap(p.options.first)
        XCTAssertFalse(p.isEnabled(yes), "too long to show")
        try press(r, p)
        quiet()
        XCTAssertEqual(r.macs.verbs, ["--read"])
        let no = try XCTUnwrap(p.options.last)
        XCTAssertTrue(p.farKey(yes) == nil && p.farKey(no) == "3", "a No is always on")
    }

    func testWhatCannotBeAnsweredHereSaysWhy() throws {
        for (dch, name, status, why) in [([1, 40, 0], "api", 0, "1.41.0"), ([1, 310, 0], "a:b", 0, "\":\""), ([1, 310, 0], "api", 6, "too old")] as [([Int], String, Int32, String)] {
            let r = try rig(dch: dch)
            r.macs.says("--read", status)
            r.list([Far.row(name, "blocked", more: Self.front)])
            r.c.setExpanded(true)
            if status == 6 { until("asked") { !r.st.farAnswers.old.isEmpty } } else { quiet() }
            XCTAssertEqual(r.macs.args.count, status == 6 ? 1 : 0, why)
            XCTAssertTrue(r.st.farAnswers.cards.isEmpty, why)
            let words = r.st.farWhy(try XCTUnwrap(r.st.drawnRows.first))
            XCTAssertTrue(words.count == 1 && words.last?.contains(why) == true, "\(words)")
        }
    }

    func testTheReasonAsItsMacSaysIt() throws {
        func reason(_ json: String, stale: Bool = false) throws -> String? {
            let line = Far.line([Self.api(stale: stale, more: Self.front + #","state_reason":"# + json)])
            let x = try XCTUnwrap(AgentRemoteList.parse(Data(line.utf8))?.rows.first)
            XCTAssertEqual(x.claudeForeground, stale ? nil : true)
            return x.stateReason
        }
        let full = String(repeating: "a", count: 200)
        XCTAssertEqual(try reason("\"\(full)\""), full)
        XCTAssertEqual(try reason("\"\(full)b\"")?.count, 200)
        XCTAssertEqual(try reason(#"" Trust\u0007 this\n\u202efolder? ""#), "Trust thisfolder?")
        for none in [#""""#, #"" \u200b""#, "3", "null", "true", #"["a"]"#] { XCTAssertTrue(try reason(none) == nil, none) }
        XCTAssertTrue(try reason(#""Trust this folder?""#, stale: true) == nil)
        let x = try XCTUnwrap(AgentRemoteList.parse(Data(Far.line([Self.api(more: Self.front + #","state_reason":"why""#)]).utf8))?.rows.first)
        XCTAssertTrue(x.asStale.stateReason == nil && x.asStale.claudeForeground == nil)
    }

    func testTheRowSaysWhyInItsTooltipAndToVoiceOver() throws {
        let (r, _) = try open([Self.api(more: Self.front + #","state_reason":"Trust this folder?""#)])
        func row() throws -> AgentIslandFarRow {
            let x = try XCTUnwrap(AgentIslandView(store: r.st).lines.compactMap { if case .far(let x) = $0 { x } else { nil } }.first)
            return AgentIslandFarRow(light: x.row, now: 1_767_000_100, show: .all, notice: x.notice, why: x.why, action: {})
        }
        XCTAssertTrue(try row().help.hasSuffix("\nTrust this folder?"))
        XCTAssertTrue(try row().words.hasSuffix("Trust this folder?"))
        var published = 0
        let sink = r.st.objectWillChange.sink { published += 1 }
        defer { sink.cancel() }
        let layouts = r.layouts, reads = r.macs.verbs.count
        r.list([Self.api(more: Self.front + #","state_reason":"Run make?""#)])
        XCTAssertEqual(published, 1, "one redraw")
        XCTAssertEqual(r.layouts, layouts, "and no layout")
        XCTAssertTrue(try row().help.hasSuffix("\nRun make?"))
        XCTAssertEqual(r.macs.verbs.count, reads)
        r.list([Self.api("working", more: Self.front + #","state_reason":"tool""#)])
        XCTAssertFalse(try row().help.contains("tool"), "only while it waits")
    }

    func testAReasonAloneIsNoBuildOfTheWindow() throws {
        let one = try XCTUnwrap(AgentRemoteList.parse(Data(Far.line([Self.api()]).utf8)))
        var why = one, front = one
        why.rows[0].stateReason = "Run make?"
        front.rows[0].claudeForeground = false
        XCTAssertEqual(why.change(from: one), .times)
        XCTAssertEqual(front.change(from: one), .content, "its card goes")
    }

    // MARK: Pictures

    /// Skipped unless PROSPER_ISLAND_FAR_CARD_PNG_DIR names a folder: an open island, a card of each Mac, dark and light.
    func testPictures() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_ISLAND_FAR_CARD_PNG_DIR"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("#3285 pictures: set PROSPER_ISLAND_FAR_CARD_PNG_DIR")
        }
        let follows = Preferences.agentIslandFollowsTheme
        defer { Preferences.agentIslandFollowsTheme = follows }
        Preferences.agentIslandFollowsTheme = true
        let now = Int(Date().timeIntervalSince1970)
        let list = try XCTUnwrap(AgentRemoteList.parse(Data(Far.line([
            Self.api(activity: now - 40), Far.row("web", "blocked", activity: now - 90, more: Self.front)]).utf8)))
        try AgentIslandFollowThemeTests().onTwoThemes { theme, _ in
            var own = Self.own
            own.activity = TimeInterval(now - 60)
            let st = AgentIslandStore(geometry: AgentIslandControllerTests.geometry)
            st.sort = .name
            st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 310, 0])
            st.sessions = [own]
            st.far = AgentIslandFar(rows: list.rows, counted: true)
            st.cards[own.key] = .prompt(try XCTUnwrap(AgentPrompt.parse(Self.other)))
            st.farAnswers.cards[Self.key] = .init(.prompt(try XCTUnwrap(AgentPrompt.parse(Self.screen))), of: try XCTUnwrap(list.rows.first))
            st.farAnswers.words[AgentSessionKey(dir: "@studio", name: "web")] = "studio did not answer: it may have been answered. Look at it there."
            st.expanded = true
            let rep = try AgentWindowD1Tests().render(AgentIslandView(store: st), size: st.size, dark: theme == "Default", margin: 0)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: dir.appendingPathComponent("far-card-\(theme == "Default" ? "dark" : "light").png"))
        }
    }
}
