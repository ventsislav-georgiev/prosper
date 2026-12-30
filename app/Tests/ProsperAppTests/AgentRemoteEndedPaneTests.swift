import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #3308: a pane whose session of another Mac ended keeps its last picture, as a local one's does, until the record of that
/// session comes. Fakes only: a JSON list, a recording terminal; no dch, no host, windows that are never shown.
@MainActor
final class AgentRemoteEndedPaneTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister
    private typealias Screen = AgentTerminalTests.FakeScreen
    private static let host = "studio.local"
    private static let far = AgentSidebar.RowID.remote(host: host, name: "api")
    private static let farKey = AgentSessionKey(dir: "@" + host, name: "api")
    private static let farTarget = PaneTarget.remote(host: host, name: "api")
    private static let farWeb = AgentSidebar.RowID.remote(host: host, name: "web")
    private static let here = AgentSidebar.RowID.live(AgentWindowRemoteRowsTests.localKey)
    private static let last = Array("last words".utf8)
    private static let area = CGRect(x: 0, y: 0, width: 3000, height: 1000)

    private static func row(_ name: String, _ host: String = host, stale: Bool = false) -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"working","stale":\#(stale),"cwd":"/Users/example/far"}"#
    }
    private static let record = #"[{"name":"api","alias":"","cwd":"/Users/example/far","started":100,"ended":\#(Int(AgentWindowD1Tests.now) + 1),"#
        + #""end":"exit 0","file":"api","pinned":false,"host":"studio.local","stale":false}]"#

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved }
    }

    @MainActor
    private final class Bench {
        let m: AgentWindowModel, store: AgentIslandStore, log: AgentWindowRemoteRowsTests.Log
        let lister: Lister, history = Lister("[]"), rows = AgentWindowRemoteArmTests.Rows()
        init(_ list: String, local: Bool) {
            lister = Lister(list)
            (m, store, log) = rows.model(lister, sessions: local ? [rows.session("api")] : [])
            m.remoteHistoryRun = { [history] args, _ in history.run(args) }
            m.paneArea = AgentRemoteEndedPaneTests.area
        }
        /// A later poll's answers.
        func come(_ rows: [String], hosts: [(String, stale: Bool)]? = nil, records: String? = nil) {
            let list = "[" + rows.joined(separator: ",") + "]"
            let said = hosts?.map { #"{"host":"\#($0.0)","stale":\#($0.stale),"groups":[]}"# }.joined(separator: ",")
            lister.answer(said.map { #"{"sessions":\#(list),"hosts":[\#($0)]}"# } ?? list)
            if let records { history.answer(records) }
            log.clock += AgentWindowModel.remoteHistoryEvery + 1
            m.refresh()
        }
        var screen: Screen? { m.terminal.screen as? Screen }
        func runtime(_ pane: UUID? = nil) throws -> AgentPaneRuntime { try XCTUnwrap(m.runtimes[pane ?? m.layout.focused]) }
        /// The focused pane's client says `last`.
        func feed() throws {
            store.sessions = store.sessions   // a publish: the pane saw its session
            try XCTUnwrap(log.ios.last).output(AgentRemoteEndedPaneTests.last)
            rows.spin { self.screen?.fed == AgentRemoteEndedPaneTests.last }
            XCTAssertEqual(screen?.fed, AgentRemoteEndedPaneTests.last, "control: something was drawn")
        }
        func exit(_ code: Int32) throws {
            try XCTUnwrap(log.ios.last).exit(code)
            rows.spin { self.m.terminal.phase != .live }
            XCTAssertNotEqual(m.terminal.phase, .live, "control")
        }
    }

    private func bench(_ rows: [String]? = nil, local: Bool = false) -> Bench {
        let b = Bench("[" + (rows ?? [Self.row("api"), Self.row("web")]).joined(separator: ",") + "]", local: local)
        addTeardownBlock { @MainActor in b.m.close() }
        return b
    }
    /// The far session attached in the one pane, with something drawn.
    private func attached(_ rows: [String]? = nil, local: Bool = false) throws -> Bench {
        let b = bench(rows, local: local)
        b.m.click(Self.far)
        XCTAssertEqual(b.m.terminal.phase, .live, "control: attached")
        try b.feed()
        return b
    }
    private func shownEnded(_ b: Bench, _ pane: UUID? = nil) throws -> Bool {
        let r = try b.runtime(pane)
        guard case let .remote(_, x)? = AgentPaneTerminalColumn.shown(b.m, r, focused: r.pane == b.m.layout.focused) else { return false }
        return x.ended && b.m.keptFrame(r.pane) === r.terminal && r.terminal?.phase == .ended
    }
    private func assertNotRunning(_ b: Bench, _ why: String, line: UInt = #line) throws {
        XCTAssertTrue(try b.runtime().ended == nil, why, line: line)
        XCTAssertEqual(AgentPanePlaceholder.title(b.m.content), "api isn't running", why, line: line)
        XCTAssertTrue(AgentPaneTerminalColumn.shown(b.m, try b.runtime(), focused: true) == nil, why, line: line)
        XCTAssertTrue(b.m.terminal.screen == nil, why, line: line)
    }

    // MARK: The end, the record

    func testThePictureStaysUntilTheRecordComes() throws {
        let b = try attached(), t = b.m.terminal, screen = b.screen, child = try XCTUnwrap(b.log.children.last)
        try b.exit(0)
        for round in 0..<3 {   // it never comes: the same, for as long as it takes
            b.come([Self.row("web")])
            XCTAssertTrue(try shownEnded(b), "\(round)")
            XCTAssertTrue(b.screen === screen && screen != nil, "\(round)")
            XCTAssertTrue(b.m.terminal === t)
        }
        XCTAssertTrue(b.m.focusedEnded)
        XCTAssertFalse(b.m.paneHasTerminal)
        t.input([0x61])
        t.writer.flush()
        XCTAssertEqual(child.written, [], "nothing typed goes anywhere")
        XCTAssertFalse(b.m.attachShown(), "Return attaches nothing")
        XCTAssertFalse(t.isSelected(Self.farKey), "a copy of its own (OSC 52) lands nowhere")
        XCTAssertTrue(b.m.xrayShown.target == nil, "nothing is read there for it")
        XCTAssertTrue(b.m.newSessionFocused == nil)
        XCTAssertEqual(b.log.spawns.count, 1)
        b.come([Self.row("web")], records: Self.record)
        XCTAssertEqual(b.m.selection, .history(Self.farKey), "its History card")
        XCTAssertTrue(try b.runtime().ended == nil)
        XCTAssertTrue(t.screen == nil, "the picture is let go")
        XCTAssertEqual(b.log.spawns.count, 1)
    }

    func testTheListIsBeforeTheClientsExit() throws {
        let b = try attached(), t = b.m.terminal, child = try XCTUnwrap(b.log.children.last)
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b))
        XCTAssertEqual(child.terminated, 1, "no client is left behind the picture")
        t.input([0x61])
        t.writer.flush()
        XCTAssertEqual(child.written, [])
        try XCTUnwrap(b.log.ios.last).exit(1)   // late: a lost link, which would connect again
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(t.phase, .ended)
        XCTAssertFalse(t.reconnecting)
        XCTAssertTrue(try shownEnded(b))
    }

    func testAPaneThatDrewNothingHasNoPicture() throws {
        let held = bench()
        held.m.select(Self.far, arms: false)
        XCTAssertEqual(held.m.terminal.held, Self.farKey, "control: never attached")
        held.come([Self.row("web")])
        try assertNotRunning(held, "never attached")
        let early = bench()
        early.m.click(Self.far)
        early.come([Self.row("web")])
        try assertNotRunning(early, "it ended during the attach")
        XCTAssertEqual(early.log.spawns.count, 1)
    }

    // MARK: No end

    func testASilentMacIsNoEnd() throws {
        let web = Self.row("web", "mini.local"), mini = ("mini.local", stale: false)
        let stale = try attached()
        stale.come([Self.row("api", stale: true)], hosts: [(Self.host, stale: true)])
        XCTAssertTrue(try stale.runtime().ended == nil, "listed, stale")
        XCTAssertEqual(stale.m.terminal.phase, .live, "as before")
        for (why, hosts) in [("it does not answer", [(Self.host, stale: true), mini]), ("it is not known", [mini])] {
            for exits in [false, true] {
                let b = try attached()
                if exits { try b.exit(0) }
                b.come([web], hosts: hosts)
                try assertNotRunning(b, "\(why), \(exits)")
            }
        }
        // The bare list: with no row of that Mac only the client's own exit says it.
        for (code, last, ends) in [(nil, false, false), (1, false, false), (0, true, false), (0, false, true)] as [(Int32?, Bool, Bool)] {
            let b = try attached()
            if let code { try b.exit(code) }
            if last { b.come([Self.row("api", stale: true)]) }
            b.come([web])
            if ends { XCTAssertTrue(try shownEnded(b)) } else { try assertNotRunning(b, "\(String(describing: code)) \(last)") }
        }
        // It answers again, and the session is gone: the lost client's picture.
        let back = try attached()
        try back.exit(1)
        back.come([Self.row("api", stale: true)], hosts: [(Self.host, stale: true)])
        back.come([], hosts: [(Self.host, stale: false)])
        XCTAssertTrue(try shownEnded(back))
        XCTAssertFalse(back.m.terminal.reconnecting)
    }

    // MARK: Whose picture

    func testANewSessionOfThatNameDoesNotTakeThePicture() throws {
        let b = try attached(), old = b.screen
        try b.exit(0)
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b), "control")
        b.come([Self.row("api"), Self.row("web")])
        XCTAssertTrue(try b.runtime().ended == nil)
        XCTAssertEqual(b.m.selection, Self.far, "the new one")
        XCTAssertTrue(b.m.terminal.screen == nil, "never under the new one's name")
        XCTAssertTrue(b.m.terminal.key == nil)
        XCTAssertEqual(b.m.terminal.held, Self.farKey, "its card with Attach")
        XCTAssertEqual(b.log.spawns.count, 1, "nothing attaches by itself")
        XCTAssertTrue(b.m.attachShown(), "Return does")
        XCTAssertEqual(b.log.spawns.count, 2)
        XCTAssertFalse(b.screen === old)
    }

    func testBesideAnotherPaneANewSessionOffersConnect() throws {
        let b = try attached(local: true), pane = b.m.layout.focused
        b.m.openToTheSide(Self.here)
        XCTAssertNotEqual(b.m.layout.focused, pane, "control")
        let t = try XCTUnwrap(try b.runtime(pane).terminal)
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b, pane), "beside the focused one too")
        XCTAssertFalse(b.m.connectPanes.contains(pane))
        XCTAssertFalse(b.m.focusedEnded, "the local session of that name is not the one that ended")
        XCTAssertEqual(b.m.selection, Self.here)
        b.come([Self.row("api"), Self.row("web")])
        XCTAssertTrue(try b.runtime(pane).ended == nil)
        XCTAssertTrue(t.screen == nil && t.key == nil)
        XCTAssertTrue(b.m.connectPanes.contains(pane))
    }

    func testAThirdMacsAndALocalNamesakeNeverShowIt() throws {
        let b = try attached([Self.row("api"), Self.row("api", "mini.local"), Self.row("web")], local: true), old = b.screen
        b.come([Self.row("api", "mini.local"), Self.row("web")])
        XCTAssertTrue(try shownEnded(b), "control")
        XCTAssertEqual(try b.runtime().ended?.row.id, Self.far)
        b.m.select(.remote(host: "mini.local", name: "api"), arms: false)
        XCTAssertTrue(try b.runtime().ended == nil)
        XCTAssertTrue(b.m.terminal.screen == nil, "the third Mac's: its card")
        XCTAssertEqual(b.m.terminal.held, AgentSessionKey(dir: "@mini.local", name: "api"))
        b.m.select(Self.here)
        XCTAssertEqual(b.m.terminal.key, AgentWindowRemoteRowsTests.localKey)
        XCTAssertFalse(b.screen === old)
        XCTAssertFalse(b.m.focusedEnded)
    }

    func testOfTwoPanesOnOneSessionTheAttachedOneKeepsIt() throws {
        let b = bench(), one = Pane(id: UUID(), target: Self.farTarget), two = Pane(id: UUID(), target: Self.farTarget)
        b.m.adopt(PaneLayout(id: UUID(), name: nil, tree: .split(.columns, ratio: 0.5, .leaf(one), .leaf(two)), focused: one.id, zoomed: nil))
        b.m.refresh()
        b.m.connectPane(one.id)
        try b.feed()
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b, one.id))
        XCTAssertTrue(try b.runtime(two.id).ended == nil)
        XCTAssertTrue(AgentPaneTerminalColumn.shown(b.m, try b.runtime(two.id), focused: false) == nil, "isn't running")
    }

    // MARK: The person goes elsewhere, the window hides

    func testAnotherSessionOrAClosedPaneEndsIt() throws {
        let b = try attached(), old = b.screen
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b), "control")
        b.m.click(Self.farWeb)
        XCTAssertTrue(try b.runtime().ended == nil)
        XCTAssertEqual(b.m.terminal.key, AgentSessionKey(dir: "@" + Self.host, name: "web"), "a click attaches the other one")
        XCTAssertEqual(b.log.spawns.count, 2)
        XCTAssertFalse(b.screen === old)

        let c = try attached(local: true), pane = c.m.layout.focused, t = c.m.terminal
        c.m.openToTheSide(Self.here)
        c.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(c, pane), "control")
        c.m.closePane(pane)
        XCTAssertTrue(c.m.runtimes[pane] == nil)
        XCTAssertTrue(t.screen == nil && t.key == nil)
        c.come([Self.row("web")], records: Self.record)
        XCTAssertEqual(c.m.selection, Self.here, "a late record moves nothing")
    }

    func testTheWindowHiddenMeanwhile() throws {
        let b = try attached()
        b.m.setVisible(false)
        b.lister.answer("[\(Self.row("web"))]")
        b.log.clock += AgentWindowModel.remoteHistoryEvery + 1
        b.m.setVisible(true)
        b.come([Self.row("web")])
        try assertNotRunning(b, "a hidden pane let its client and its screen go")

        let c = try attached(), old = c.screen
        c.come([Self.row("web")])
        c.m.setVisible(false)
        c.m.setVisible(true)
        XCTAssertTrue(try shownEnded(c), "one that was shown stays")
        XCTAssertTrue(c.screen === old)
    }

    func testAPaneZoomedAwayKeepsWhatItLastDrew() throws {
        let b = try attached(local: true), pane = b.m.layout.focused, old = b.screen
        b.m.openToTheSide(Self.here)
        let t = try XCTUnwrap(try b.runtime(pane).terminal)
        b.m.adopt(b.m.layout.toggleZoom())
        XCTAssertTrue(t.key == nil && t.screen != nil, "control: no client, the last frame kept")
        b.come([Self.row("web")])
        b.m.adopt(b.m.layout.toggleZoom())
        XCTAssertTrue(try shownEnded(b, pane))
        XCTAssertTrue((t.screen as? Screen) === old)
        b.come([Self.row("api"), Self.row("web")])
        XCTAssertTrue(t.screen == nil, "not the new one's")
    }

    /// A parked screen is only its own session's: the pane shows another one by then, which it never attached.
    func testAScreenOfAnEarlierSessionIsNotThePictureOfTheNext() throws {
        let b = try attached(local: true), pane = b.m.layout.focused
        b.m.openToTheSide(Self.here)
        b.m.adopt(b.m.layout.toggleZoom())
        b.m.adopt(b.m.layout.toggleZoom())
        b.m.focusPane(pane)
        b.m.select(Self.farWeb, arms: false)
        XCTAssertEqual(try b.runtime(pane).terminal?.held, AgentSessionKey(dir: "@" + Self.host, name: "web"), "control")
        b.come([Self.row("api")])
        XCTAssertTrue(try b.runtime(pane).ended == nil)
        XCTAssertTrue(AgentPaneTerminalColumn.shown(b.m, try b.runtime(pane), focused: true) == nil)
    }

    /// The pane in a window: its X-ray marks follow the far session while it runs, and nothing there once it ended.
    func testNoFollowGoesThereForThePicture() throws {
        let decorate = XrayRefLink.decorate
        defer { XrayRefLink.decorate = decorate }
        XrayRefLink.decorate = { true }
        let b = try attached(), t = b.m.terminal
        var asked: [XrayTarget?] = []
        t.focusFollow = { target, _ in asked.append(target); return nil }
        let win = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let view = AgentTerminalHostView.make(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        view.owner = t
        win.contentView = view
        t.view = view
        defer { win.close() }
        b.m.refresh()
        XCTAssertEqual(asked.last??.session, "api", "control: followed while it runs")
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b), "control")
        XCTAssertTrue(asked.last.map { $0 == nil } ?? false)
        XCTAssertFalse(win.isVisible)
    }

    // MARK: What it says

    private func tree(_ v: some View, _ size: CGSize, until: String) -> [AXTreeNode] {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (win, host) = AXTreeSupport.hosted(v.frame(width: size.width, height: size.height), size)
        defer { win.close() }
        return AXTreeSupport.poll(host) { $0.contains { $0.named(until) } }.filter { !$0.ignored }
    }

    func testTheHeaderSaysEndedAndOffersNoVerbOfTheSession() throws {
        let b = try attached()
        XCTAssertFalse(AgentRemoteHeader.verbs(b.m, try XCTUnwrap(b.m.selectedRow?.remote)).isEmpty, "control")
        b.come([Self.row("web")])
        let row = try XCTUnwrap(b.m.selectedRow), far = try XCTUnwrap(row.remote)
        XCTAssertEqual(AgentRemoteHeader.verbs(b.m, far), [])
        for compact in [false, true] {
            let h = AgentRemoteHeader.of(b.m, row: row, remote: far, pane: b.m.layout.focused, focused: true, compact: compact)
            let t = tree(h, CGSize(width: 700, height: 60), until: "Ended")
            XCTAssertTrue(t.contains { $0.named("Ended") }, "\(compact)")
            XCTAssertFalse(t.contains { $0.named("Working") }, "\(compact)")
            XCTAssertTrue(t.contains { $0.named("On " + Self.host) }, "its Mac: \(compact)")
        }
    }

    /// The local and the far pane say the same; with PROSPER_FAR_ENDED_PNG_DIR they are drawn side by side.
    func testALocalAndAFarPaneSayTheSame() throws {
        let b = bench(local: true)
        b.m.click(Self.here)
        try b.feed()
        let local = b.m.layout.focused
        try b.exit(0)
        b.m.openToTheSide(Self.far)
        let pane = b.m.layout.focused
        XCTAssertNotEqual(local, pane, "control")
        b.m.connectPane(pane)
        try b.feed()
        try b.exit(0)
        b.store.sessions = []
        b.come([Self.row("web")])
        XCTAssertTrue(try shownEnded(b, pane))
        XCTAssertTrue(try b.runtime(local).ended != nil, "control: the local one ended too")
        func column(_ id: UUID) throws -> AgentPaneTerminalColumn {
            let r = try b.runtime(id), focused = id == b.m.layout.focused
            let shown = try XCTUnwrap(AgentPaneTerminalColumn.shown(b.m, r, focused: focused))
            return AgentPaneTerminalColumn(model: b.m, runtime: r, transcript: r.transcript, shown: shown, focused: focused, scrolls: false, compact: true)
        }
        for reduce in [false, true] {
            for id in [local, pane] {
                let t = tree(try column(id).environment(\._accessibilityReduceMotion, reduce), CGSize(width: 480, height: 300), until: "Session ended")
                XCTAssertEqual(t.filter { $0.named("Session ended") }.count, 1, "\(id == pane) \(reduce)")
                XCTAssertTrue(t.contains { $0.named("Ended") }, "\(id == pane) \(reduce)")
                XCTAssertFalse(t.contains { n in ["Attach", "Connect", "Reconnect", "Take back", "Working"].contains { n.named($0) } })
            }
        }
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_FAR_ENDED_PNG_DIR"] else { return }
        let both = HStack(spacing: 1) { try? column(local); try? column(pane) }
        let rep = try AgentWindowD1Tests().render(both, size: CGSize(width: 960, height: 300), dark: true, margin: 0)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("ended-local-and-far.png"))
    }
}
