import AppKit
import ProsperControl
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperWebBlock

/// #3255: the switch "Sign in from iPhone", the list with End and Refuse, and the update that waits. Made-up targets, sessions and
/// clocks (SignInRig); the settings are a store of the row's own.
@MainActor final class AgentSignInsTests: XCTestCase {
    /// The settings' side on the rig's requests. `isOn` is the real rule here: the choice and the confirmed phone.
    @MainActor private final class Side {
        let rig = SignInRig(), signIns = AgentSignIns(), dirty = TextViewerDirty(), defaults: UserDefaults
        var isConfirmed = true

        init(_ defaults: UserDefaults) {
            self.defaults = defaults
            signIns.defaults = { defaults }
            signIns.isConfirmed = { [unowned self] in isConfirmed }
            signIns.holdsUpdate = { [dirty] in dirty.signIn(isOpen: $0) }
            let s = rig.signIns
            s.isChosen = { EngineSettings(store: defaults).phoneSignIn }
            s.isOn = { [unowned s] in s.isChosen() && s.isConfirmed() }
            signIns.follow(s)
        }
        var isOn: Bool { signIns.isOn(browserPane: true) }
        var states: [WebSignInState] { signIns.rows.map(\.state) }
    }

    private func side(on: Bool = true) -> Side {
        let side = Side(scratchDefaults("sign-ins-\(UUID().uuidString)"))
        if on { side.signIns.choose(true, browserPane: true) }
        return side
    }

    // MARK: the switch

    func testItNeedsTheBrowserPaneAndAConfirmedPhone() {
        let s = side(on: false)
        XCTAssertFalse(s.isOn, "off at first")
        s.isConfirmed = false
        XCTAssertEqual(s.signIns.missing(browserPane: false), AgentSignIns.needsBrowser)
        XCTAssertEqual(s.signIns.missing(browserPane: true), AgentSignIns.needsPhone)
        s.signIns.choose(true, browserPane: true)
        s.isConfirmed = true
        s.signIns.choose(true, browserPane: false)
        XCTAssertFalse(s.defaults.bool(forKey: "phoneSignIn"), "nothing is written while something is missing")
        XCTAssertNil(s.signIns.missing(browserPane: true))
        s.signIns.choose(true, browserPane: true)
        XCTAssertTrue(s.isOn)
        XCTAssertFalse(s.signIns.isOn(browserPane: false))
    }

    func testTheEngineCountsTheChoiceOnlyWithAConfirmedPhone() {
        let real = WebSignIns()
        real.isChosen = { true }
        XCTAssertFalse(real.isOn(), "nothing tells the Mac of a confirmed phone yet")
        real.isConfirmed = { true }
        XCTAssertTrue(real.isOn())
        real.isChosen = { false }
        XCTAssertFalse(real.isOn())
    }

    func testAPhoneThatIsNoLongerConfirmedEndsAllAndKeepsTheChoice() async throws {
        let s = side(), login = try await s.rig.login(), open = try s.rig.ask("mail")
        s.isConfirmed = false
        s.signIns.phoneChanged()
        XCTAssertEqual([login.state, open.state], [.gone, .gone])
        XCTAssertFalse(s.isOn)
        XCTAssertEqual(s.rig.code(), "unavailable")
        XCTAssertTrue(s.defaults.bool(forKey: "phoneSignIn"), "what the person chose")
        s.isConfirmed = true
        s.signIns.phoneChanged()
        XCTAssertTrue(s.isOn)
    }

    func testOffEndsEveryLoginAndEveryRequest() async throws {
        let s = side(), login = try await s.rig.login(), open = try await s.rig.page("mail"), line = try s.rig.ask("wiki", "db")
        s.signIns.choose(false, browserPane: true)
        XCTAssertEqual([login.state, open.state, line.state], [.gone, .gone, .gone])
        XCTAssertEqual(Set(s.rig.closed), ["w-1", "w-2"])
        XCTAssertEqual(s.signIns.rows, [])
        XCTAssertFalse(s.isOn)
    }

    /// settings.set, the list of settings, sync, and every command that takes a key.
    func testNoAgentReadsOrWritesTheSwitch() async throws {
        let key = EngineSettings.Key.phoneSignIn, before = Preferences.defaults.object(forKey: key) as? Bool
        XCTAssertThrowsError(try ControlSettings.apply([key: .bool(true)]))
        var registry = ControlRegistry()
        ControlRegistry.registerSettings(&registry)
        for (command, args) in [("settings.set", ["values": ControlJSON.object([key: .bool(true)])]), ("settings.set", [key: .bool(true)]), ("settings.get", ["key": .string(key)])] {
            let reply = await registry.reply(to: try JSONEncoder().encode(ControlRequest(cmd: command, args: args)))
            XCTAssertFalse(reply.ok, "\(command) \(args)")
        }
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? Bool, before)
        XCTAssertFalse(ControlSettings.all().contains { $0.key == key || $0.title == AgentSignIns.setting })
        XCTAssertNotNil(ControlSettings.notSettings[AgentSignIns.setting])
        XCTAssertFalse(SyncedKeys.keys.contains(key))
        XCTAssertFalse(SyncedKeys.prefixes.contains { key.hasPrefix($0) })
    }

    /// Goes with #3254, which turns the constant.
    func testSettingsShowNothingWithoutTheFramesOfThePhone() throws {
        XCTAssertFalse(WebSignIns.hasPhoneFrames)
        XCTAssertFalse(WebSignIns.phoneIsConfirmed())
        XCTAssertFalse(nativeSettingsIndex.contains { $0.keywords.contains(AgentSignIns.setting) }, "nor does the search")
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/SettingsWindow.swift"), encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "AgentSignInRows(").count, 2)
        XCTAssertTrue(source.contains("if WebSignIns.hasPhoneFrames { AgentSignInRows("))
    }

    // MARK: the list

    func testARowSaysWhoSinceWhenAndUntilWhen() async throws {
        let s = side(), login = try await s.rig.login()
        let began = s.rig.date
        s.rig.passes(.seconds(3600))
        let row = try XCTUnwrap(s.signIns.rows.first)
        XCTAssertEqual([row.id, row.target, row.session], [login.id, "work-vault", "api"])
        XCTAssertEqual(row.since, began)
        XCTAssertEqual(try XCTUnwrap(row.ends).timeIntervalSince(began), 8 * 3600, accuracy: 1)
        s.rig.signIns.uses("w-1")
        XCTAssertEqual(try XCTUnwrap(s.signIns.rows.first?.ends).timeIntervalSince(began), 9 * 3600, accuracy: 1, "a command used it")
        XCTAssertEqual(AgentSignInText.line(row) { "\(Int($0.timeIntervalSince(began)) / 3600) h" }, "api, since 0 h. Ends at 8 h unless it is used.")
        XCTAssertEqual(AgentSignInText.spoken(row), "End the sign-in to work-vault of api")
    }

    /// No address, host or part of the question, in any state.
    func testNothingOfTheTargetOrTheQuestionIsShown() async throws {
        let s = side(), request = try await s.rig.page()
        try s.rig.question(request)
        XCTAssertEqual(s.states, [.question])
        var out = ""
        dump(s.signIns.rows, to: &out)
        out += s.signIns.rows.map { AgentSignInText.line($0) + AgentSignInText.spoken($0) }.joined()
        for part in ["example", "https", "other.test", "challenge", "w-1"] { XCTAssertFalse(out.contains(part), part) }
        XCTAssertEqual(Set(WebSignInState.allCases.map(AgentSignInText.words)).count, WebSignInState.allCases.count)
    }

    func testEndClosesOneAndTwiceDoesNothingMore() async throws {
        let s = side(), one = try await s.rig.login(), two = try await s.rig.login("mail", "db")
        s.signIns.end(one.id)
        s.signIns.end(one.id)
        XCTAssertEqual([one.state, two.state], [.gone, .signedIn])
        XCTAssertEqual(s.rig.closed, ["w-1"])
        XCTAssertEqual(s.signIns.rows.map(\.id), [two.id])
    }

    func testEndAllLeavesTheOpenRequest() async throws {
        let s = side()
        _ = try await s.rig.login()
        _ = try await s.rig.login("mail", "db")
        let open = try s.rig.ask("wiki")
        s.signIns.endAllLogins()
        XCTAssertEqual(s.signIns.rows.map(\.id), [open.id])
        XCTAssertEqual(open.state, .waiting)
    }

    func testALoginThatDoesNotCloseStaysAndEndTriesAgain() async throws {
        let s = side(), login = try await s.rig.login()
        s.rig.stuck = ["w-1"]
        s.signIns.end(login.id)
        let row = try XCTUnwrap(s.signIns.rows.first)
        XCTAssertEqual(row.state, .failed)
        XCTAssertTrue(row.isLogin)
        XCTAssertTrue(AgentSignInText.line(row).contains("could not be closed"))
        s.rig.stuck = []
        s.signIns.end(login.id)
        XCTAssertEqual(s.signIns.rows, [])
        XCTAssertEqual(s.rig.closed, ["w-1"])
    }

    func testRefuseInEachStateAndNeverALogin() async throws {
        for step in 0..<3 {
            let s = side(), request = step == 0 ? try s.rig.ask() : try await s.rig.page()
            if step == 2 { try s.rig.question(request) }
            s.signIns.refuse(request.id)
            XCTAssertEqual(request.state, .refused, "\(step)")
            XCTAssertEqual(s.rig.code("mail"), "refused", "the phone is quiet")
        }
        let s = side(), login = try await s.rig.login()
        s.signIns.refuse(login.id)
        XCTAssertEqual(login.state, .signedIn, "it landed before the press")
    }

    func testRefuseInLineLeavesTheOneThatIsOpen() async throws {
        let s = side(), open = try await s.rig.page(), line = try s.rig.ask("mail")
        s.signIns.refuse(line.id)
        XCTAssertEqual([open.state, line.state], [.page, .refused])
    }

    /// The list is told of each step, so it changes while Settings is open.
    func testEveryStepIsTold() async throws {
        let s = side()
        var told = 0
        let watch = s.signIns.objectWillChange.sink { told += 1 }
        defer { watch.cancel() }
        func tells(_ what: String, _ step: () async throws -> Void) async rethrows {
            let before = told
            try await step()
            XCTAssertGreaterThan(told, before, what)
        }
        var request: WebSignInRequest?
        try await tells("asked") { request = try s.rig.ask() }
        let one = try XCTUnwrap(request)
        await tells("opened") { _ = s.rig.signIns.open(one.id, SignInRig.raw()) }
        await tells("its block is there") { await s.rig.until { one.block != nil } }
        var question = UUID()
        try await tells("question") { question = try s.rig.question(one) }
        try await tells("sent") { try s.rig.ends(question, .answered) }
        await tells("landed") { s.rig.signIns.landed("w-1", on: "shop.example") }
        await tells("used") { s.rig.signIns.uses("w-1") }
        await tells("closed") { s.rig.signIns.closed("w-1") }
        XCTAssertEqual(s.signIns.rows, [])
    }

    /// Drawn without a window, with one pixel per point and in the dark, at the width of the pane.
    func testTheListIsDrawnWithItsButtons() async throws {
        _ = ThemeStore.shared
        let s = side()
        func height() -> CGFloat {
            let host = NSHostingView(rootView: AgentSignInRows(signIns: s.signIns, browserPane: true)
                .environment(\._accessibilityReduceMotion, true).environment(\.colorScheme, .dark).frame(width: 460))
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let empty = height()
        _ = try await s.rig.login()
        let one = height()
        _ = try await s.rig.login("mail", "db")
        let two = height()
        XCTAssertGreaterThan(one, empty)
        XCTAssertGreaterThan(two, one)
        s.signIns.choose(false, browserPane: true)
        XCTAssertLessThan(height(), empty, "off: the switch alone")
    }

    func testTheTabsMenuEndsItsLogin() {
        var tab = AgentWebPages.Tab(id: "w-1")
        XCTAssertFalse(AgentWebTabItem.of(tab).contains { $0.verb == .endSignIn })
        tab.login = "si-1"
        XCTAssertEqual(AgentWebTabItem.of(tab).last?.title, "End Sign-in")
    }

    /// The pages hand the engine's sign-ins on, and the browser pane's own switch ends them.
    func testThePagesFollowTheEngine() async throws {
        let pages = AgentWebPages(), rig = SignInRig()
        var holds: [Bool] = []
        pages.signIns.holdsUpdate = { holds.append($0) }
        pages.isOn = { true }
        pages.makeEngine = { host in
            let engine = StubEngine(host)
            engine.signIns = rig.signIns
            return engine
        }
        _ = try? await pages.run("web.list", ControlRegistry(), [:])
        let login = try await rig.login()
        XCTAssertEqual(pages.signIns.rows.map(\.id), [login.id])
        _ = try rig.ask("mail")
        XCTAssertEqual(holds.last, true)
        pages.switched(on: false)
        XCTAssertEqual(pages.signIns.rows, [])
        XCTAssertEqual(holds.last, false, "no engine holds an update")
    }

    // MARK: an update waits

    func testAnUpdateWaitsForARequestAndNotForALogin() async throws {
        let s = side(), driver = SilentUserDriver()
        driver.dirtyViewers = s.dirty
        var installs = 0
        let request = try await s.rig.page()
        driver.installOnQuit { installs += 1 }
        XCTAssertEqual(installs, 0, "held while it is open")
        XCTAssertTrue(s.dirty.isHoldingUpdate)
        XCTAssertEqual(s.dirty.holdReason, TextViewerDirty.updateHeldBySignIn)
        XCTAssertEqual(MenuBarController.versionTitle("Prosper v1", downloading: true, held: true, by: s.dirty.holdReason),
                       "Prosper v1 \u{2014} Update waits for a sign-in from iPhone")
        try s.rig.sent(request)
        XCTAssertEqual(installs, 0, "not before the landing")
        s.rig.signIns.landed("w-1", on: "shop.example")
        XCTAssertEqual(installs, 1)
        driver.installOnQuit { installs += 1 }
        XCTAssertEqual(installs, 2, "a login holds nothing")
        XCTAssertTrue(s.signIns.hasLogins)
    }

    func testEveryEndLetsTheUpdateGo() async throws {
        for step in 0..<3 {
            let s = side(), request = try await s.rig.page()
            var installs = 0
            s.dirty.holdUpdate { installs += 1 }
            switch step {
            case 0: s.signIns.refuse(request.id)
            case 1: s.signIns.choose(false, browserPane: true)
            default:
                s.rig.passes(.seconds(5 * 60))
                s.rig.signIns.tick()
            }
            XCTAssertEqual(installs, 1, "\(step)")
        }
    }

    /// An open file and a sign-in: both have to be over, and the file is what the person can do something about.
    func testAnOpenFileAndASignIn() {
        let dirty = TextViewerDirty(), file = NSObject()
        var installs = 0
        dirty.signIn(isOpen: true)
        dirty.report(file, dirty: true)
        dirty.holdUpdate { installs += 1 }
        XCTAssertEqual(dirty.holdReason, TextViewerDirty.updateHeld)
        dirty.report(file, dirty: false)
        XCTAssertEqual(installs, 0)
        dirty.signIn(isOpen: false)
        XCTAssertEqual(installs, 1)
    }

    func testSignInsHoldAnUpdateNoLongerThanOneCanLast() async throws {
        XCTAssertEqual(WebSignIns.longest, .seconds(48 * 60))
        let dirty = TextViewerDirty()
        var installs = 0, isOver = false, naps = 0
        dirty.signInNap = { naps += 1; while !isOver, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) } }
        dirty.signIn(isOpen: true)
        dirty.holdUpdate { installs += 1 }
        dirty.signIn(isOpen: true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(installs, 0)
        isOver = true
        let end = ContinuousClock.now + .seconds(20)
        while installs == 0, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual([installs, naps], [1, 1])
        isOver = false
        dirty.holdUpdate { installs += 1 }
        XCTAssertEqual(installs, 1, "the next update waits anew")
        dirty.signIn(isOpen: false)
        XCTAssertEqual(installs, 2)
    }

    func testASignInNeverHoldsQuit() {
        let dirty = TextViewerDirty()
        var installs = 0, ended = 0
        dirty.prompt = { _, _, _ in XCTFail("no question") }
        dirty.signIn(isOpen: true)
        dirty.holdUpdate { installs += 1 }
        XCTAssertEqual(dirty.terminateReply(endSessions: { ended += 1 }, reply: { _ in }), .terminateNow)
        dirty.signIn(isOpen: false)
        XCTAssertEqual([ended, installs], [1, 0], "the held install does not start in the middle of the quit")
    }

    func testTheTextOfTheUpdateNamesTheLoginsOnlyWhenThereAreSome() {
        func note(_ held: Bool, _ logins: Bool) -> String { TextViewerDirty.updateNote(downloading: true, held: held, by: TextViewerDirty.updateHeldBySignIn, logins: logins) ?? "" }
        XCTAssertEqual([false, true].map { note($0, false).contains(TextViewerDirty.loginsEnd) }, [false, false])
        XCTAssertEqual([false, true].map { note($0, true).contains(TextViewerDirty.loginsEnd) }, [true, true])
        XCTAssertTrue(TextViewerDirty.updateNote(downloading: false, held: false, logins: true) == nil)
    }
}
