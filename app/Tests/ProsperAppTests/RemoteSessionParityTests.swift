import AppKit
import GhosttyTerminal
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #3282: a session of another Mac: a program's own copy (OSC 52), the row's and the header's menu, a full header, the
/// layout's name. Fakes only: a JSON list, a recording terminal, private pasteboards, windows that are never shown.
@MainActor
final class RemoteSessionParityTests: XCTestCase {
    typealias Lister = AgentWindowRemoteRowsTests.Lister
    typealias Remote = AgentSidebar.Remote
    private let base = AgentWindowD1Tests()
    private let arm = AgentWindowRemoteArmTests()

    private static let far = AgentSidebar.RowID.remote(host: "studio.local", name: "api")
    private static let farKey = AgentSessionKey(dir: "@studio.local", name: "api")
    private static let here = AgentSidebar.RowID.live(AgentWindowRemoteRowsTests.localKey)
    private static let farAPI = #"{"name":"api","alias":"api-qa","host":"studio.local","state":"idle","stale":false,"cwd":"/Users/example/far"}"#
    private static let farWeb = #"{"name":"web","alias":"","host":"studio.local","state":"idle","stale":false,"cwd":null}"#
    private static let list = "[\(farAPI),\(farWeb)]"

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved }
    }

    /// A local "api" beside the other Mac's list; room for every pane.
    private func model(_ json: String = RemoteSessionParityTests.list, layouts: UserDefaults? = nil) -> (m: AgentWindowModel, lister: Lister, log: AgentWindowRemoteRowsTests.Log) {
        let lister = Lister(json)
        var local = arm.rows.session("api")
        local.cwd = "/Users/example/here"
        let (m, _, log) = arm.rows.model(lister, sessions: [local], layouts: layouts)
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        return (m, lister, log)
    }

    private func pane(_ m: AgentWindowModel, _ t: PaneTarget) throws -> UUID {
        try XCTUnwrap(m.layout.panes.first { $0.target == t }?.id, "\(m.layout.panes.map(\.target))")
    }

    // MARK: R6, a program's own copy

    /// A view of `t`'s with a pasteboard of its own; `write` hands it one OSC 52 write and says whether it landed.
    @MainActor
    private final class Clip {
        private nonisolated let board = "eu.illegible.prosper.xctest.far.\(UUID().uuidString)"
        let pb: NSPasteboard
        let host = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let t: AgentTerminalController
        var window: AgentTerminalWindowState? = .init(onScreen: true, miniaturized: false, occlusionVisible: true)
        var on = true
        init(_ t: AgentTerminalController) {
            pb = NSPasteboard(name: NSPasteboard.Name(board))
            self.t = t
            host.pasteboard = { [pb] in pb }
            host.owner = t
            t.windowState = { [unowned self] _ in window }
            t.clipboardWrites = { [unowned self] in on }
        }
        func write(_ text: String, _ kind: TerminalClipboardRequestKind = .osc52Write) -> Bool {
            pb.clearContents()
            let r = AgentTerminalTests.ClipRequest(kind, text)
            host.confirmClipboard(r)
            XCTAssertEqual(r.answers, [false], "the library itself is always told no")
            return pb.string(forType: .string) == text
        }
        deinit { NSPasteboard(name: NSPasteboard.Name(board)).releaseGlobally() }
    }

    func testAFarProgramsCopyLandsOnlyWhileThePersonLooksAtThatSession() throws {
        let (m, lister, log) = model()
        defer { m.close() }
        m.click(Self.far)
        XCTAssertEqual(m.terminal.key, Self.farKey)
        XCTAssertEqual(m.terminal.phase, .live, "control: attached")
        let c = Clip(m.terminal)
        XCTAssertTrue(c.write("looked at"))
        XCTAssertFalse(c.write("reading stays refused", .osc52Read))
        c.window?.occlusionVisible = false
        XCTAssertFalse(c.write("covered"))
        c.window = .init(onScreen: true, miniaturized: true, occlusionVisible: true)
        XCTAssertFalse(c.write("minimised"))
        c.window = .init(onScreen: false, miniaturized: false, occlusionVisible: true)
        XCTAssertFalse(c.write("not on screen"))
        c.window = nil
        XCTAssertFalse(c.write("no window"))
        c.window = .init(onScreen: true, miniaturized: false, occlusionVisible: true)
        c.on = false
        XCTAssertFalse(c.write("the Setting off"))
        c.on = true
        XCTAssertTrue(c.write("looked at again"))
        // Its Mac's list has it no longer: not a listed session, as a local one that ended.
        lister.answer("[\(Self.farWeb)]")
        log.clock += AgentWindowModel.remoteEvery
        m.refresh()
        XCTAssertTrue(m.row(Self.far) == nil, "control")
        XCTAssertFalse(m.terminal.isSelected(Self.farKey), "gone from the list")
        XCTAssertFalse(c.write("gone"))
    }

    func testAFarSessionShownButNotAttachedOrTakenByAnotherDeviceWritesNothing() throws {
        let (m, _, log) = model()
        defer { m.close() }
        m.select(Self.far, arms: false)
        let c = Clip(m.terminal)
        XCTAssertEqual(m.terminal.held, Self.farKey, "control: the card with Attach")
        XCTAssertFalse(c.write("held"))
        m.terminal.attachHeld()
        XCTAssertTrue(c.write("attached"))
        try XCTUnwrap(log.ios.last).exit(5)
        arm.rows.spin { m.terminal.phase != .live }
        XCTAssertNotEqual(m.terminal.phase, .live, "control: another device took it")
        XCTAssertTrue(m.terminal.isSelected(Self.farKey), "control: still the focused pane's")
        XCTAssertFalse(c.write("taken"))
    }

    func testOnlyTheFocusedPanesSessionCountsAndANamesakeHereIsAnother() throws {
        let (m, _, _) = model()
        defer { m.close() }
        m.click(Self.far)
        let t = m.terminal, c = Clip(t)
        XCTAssertTrue(c.write("alone"))
        XCTAssertFalse(t.isSelected(AgentWindowRemoteRowsTests.localKey), "the session of that name here is not the one looked at")
        XCTAssertFalse(t.isSelected(AgentSessionKey(dir: "@studio.local", name: "web")), "another of that Mac")
        XCTAssertFalse(t.isSelected(AgentSessionKey(dir: "@mini.local", name: "api")), "that name on a third Mac")
        m.openToTheSide(Self.here)
        XCTAssertEqual(m.layout.panes.count, 2, "control")
        XCTAssertEqual(m.selection, Self.here, "control: the local one has the focus")
        XCTAssertEqual(t.key, Self.farKey, "control: the far one keeps its client beside it")
        XCTAssertEqual(t.phase, .live)
        XCTAssertFalse(c.write("beside the focused one"))
        XCTAssertTrue(m.terminal.isSelected(AgentWindowRemoteRowsTests.localKey), "a local one's rule stands")
        m.focusPane(try pane(m, .remote(host: "studio.local", name: "api")))
        XCTAssertTrue(c.write("focused again"))
    }

    func testAClosedWindowCountsNoSessionAsLookedAt() {
        let (m, _, _) = model()
        m.click(Self.far)
        let t = m.terminal
        XCTAssertTrue(t.isSelected(Self.farKey), "control")
        m.close()
        XCTAssertFalse(t.isSelected(Self.farKey))
    }

    // MARK: R7, the row's menu

    private func menu(_ m: AgentWindowModel, _ id: AgentSidebar.RowID) throws -> [AgentWindowMenuEntry] {
        AgentRowMenu.snapshot(try XCTUnwrap(m.row(id)), store: try XCTUnwrap(m.store), model: m).entries
    }

    func testAFarRowsMenuHasTheLocalOnesItemsThatWorkThere() throws {
        let (m, _, _) = model()
        defer { m.close() }
        let side = AgentWindowMenuEntry.side("Open to the Side", enabled: true)
        func plain(_ e: [AgentWindowMenuEntry]) -> [AgentWindowMenuEntry] {    // #3283: the verbs and the note on dch have rows of their own
            e.filter { switch $0 { case .item, .note, .divider: false; default: true } }
        }
        let open = AgentWindowMenuEntry.open(enabled: true)
        XCTAssertEqual(plain(try menu(m, Self.far)), [open, side, .copyCwd(enabled: true)])
        let local = try menu(m, Self.here)
        XCTAssertTrue(local.contains(side) && local.contains(.copyCwd(enabled: true)), "the local row's own: \(local)")
        XCTAssertEqual(plain(try menu(m, .remote(host: "studio.local", name: "web"))), [open, side, .copyCwd(enabled: false)],
                       "a folder its Mac did not say: off, as a local unknown one")
        AgentPaneLayout.splitsEnabled = false
        XCTAssertEqual(plain(try menu(m, Self.far)), [open, .copyCwd(enabled: true)], "splits off: as a local row")
    }

    func testAFolderWithAControlOrBidiCharacterIsNotCopied() throws {
        for bad in [#"/Users/example\nrm"#, #"/Users/example\u202Egnp"#, #"/Users/example\u001b[2J"#] {
            let (m, _, _) = model(#"[{"name":"api","alias":"","host":"studio.local","state":"idle","stale":false,"cwd":"\#(bad)"}]"#)
            defer { m.close() }
            XCTAssertTrue(try menu(m, Self.far).contains(.copyCwd(enabled: false)), bad)
        }
    }

    func testOpenToTheSideTakesTheFarRowAndNothingOnceItsRowIsGone() throws {
        let (m, lister, log) = model()
        defer { m.close() }
        m.click(Self.here)
        let before = log.spawns.count
        m.openToTheSide(Self.far)
        XCTAssertEqual(m.layout.panes.map(\.target), [.session(dir: AgentWindowRemoteRowsTests.dir, name: "api"),
                                                      .remote(host: "studio.local", name: "api")])
        XCTAssertEqual(m.selection, Self.far)
        XCTAssertEqual(log.spawns.count, before + 1, "the person's own pick attaches it, as a click does")
        XCTAssertEqual(log.spawns.last?.args.prefix(5), ["-E", "--host", "studio.local", "-a", "api"])
        // The menu of "web" is open while its row goes.
        lister.answer("[\(Self.farAPI)]")
        log.clock += AgentWindowModel.remoteEvery
        m.refresh()
        let web = AgentSidebar.RowID.remote(host: "studio.local", name: "web"), was = m.layout, spawns = log.spawns.count
        XCTAssertTrue(m.row(web) == nil, "control")
        m.openToTheSide(web)
        XCTAssertEqual(m.layout, was, "nothing takes the focused pane's place")
        XCTAssertEqual(log.spawns.count, spawns)
        XCTAssertTrue(m.terminal.armed != AgentSessionKey(dir: "@studio.local", name: "web"))
    }

    // MARK: R8, the header's menu

    func testAFarPanesMenuHasTheLocalPaneItemsAndActsOnItsOwnPane() throws {
        let (m, _, _) = model()
        defer { m.close() }
        m.click(Self.far)
        let alone = m.layout.focused
        func items(_ p: UUID) throws -> [AgentWindowMenuEntry] {
            let row = try XCTUnwrap(m.row(Self.far))
            let h = AgentRemoteHeader.of(m, row: row, remote: try XCTUnwrap(row.remote), pane: p, focused: p == m.layout.focused, compact: false)
            return AgentSessionMenuButton.snapshot(nil, store: nil, ended: false, panes: h.panes).entries.filter {
                if case .xray = $0 { false } else { true }   // only with a dch that has it
            }
        }
        func titles(_ e: [AgentWindowMenuEntry]) -> [String] {
            e.compactMap { if case let .pane(t, true, _) = $0 { t } else { nil } }
        }
        XCTAssertEqual(titles(try items(alone)), ["Split Right", "Split Down", "Swap Session\u{2026}"])
        XCTAssertFalse(try items(alone).first == .divider, "no line above the first item")
        m.openToTheSide(Self.here)
        let far = try pane(m, .remote(host: "studio.local", name: "api")), local = m.layout.focused
        XCTAssertEqual(titles(try items(far)), ["Split Right", "Split Down", "Zoom Pane", "Equalize", "Close Pane", "Swap Session\u{2026}"])
        let localPane = AgentWindowControls.paneMenu(m, pane: local).filter { if case .pane(_, _, .web) = $0 { false } else { true } }
        let own = localPane + AgentWindowControls.swapMenu(m, pane: local)
        XCTAssertEqual(Array(try items(far).suffix(own.count)), own, "the local pane's items")
        // Chosen in the unfocused far pane's header: that pane, not the namesake beside it.
        let row = try XCTUnwrap(m.row(Self.far))
        AgentRemoteHeader.of(m, row: row, remote: try XCTUnwrap(row.remote), pane: far, focused: false, compact: true).run(.action(.closePane))
        XCTAssertEqual(m.layout.panes.map(\.id), [local])
        XCTAssertEqual(AgentSessionMenuButton.help(nil, ended: false, panes: localPane), "Split, zoom, equalize or close this pane")
    }

    // MARK: R9, the header

    private static let long = String(repeating: "session-", count: 12), folder = "/Users/example/" + String(repeating: "folder/", count: 30)

    /// The same session here and there, every count set.
    private func twins(_ title: String, host: String = "studio.local") -> (local: AgentSidebar.Row, session: AgentSession, far: AgentSidebar.Row) {
        var s = arm.rows.session("api", .working)
        s.alias = title
        s.questions = 3
        s.cwd = Self.folder
        var local = AgentSidebar.row(s, details: .all, now: AgentWindowD1Tests.now)
        (local.agents, local.merged) = (12, 192)
        var r = Remote(host: host, name: "api", alias: title, stale: false, cwd: Self.folder, state: .working)
        (r.agent, r.agents, r.questions) = (.claude, 12, 3)
        var far = AgentSidebar.row(r, names: [host: AgentSidebar.shortHost(host)])
        far.merged = 192
        return (local, s, far)
    }

    private func tree(_ v: some View, _ size: CGSize, until: String = "Session actions") -> [AXTreeNode] {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (win, host) = AXTreeSupport.hosted(v.frame(width: size.width), size)
        defer { win.close() }
        return AXTreeSupport.poll(host) { $0.contains { $0.named(until) } }.filter { !$0.ignored }
    }

    private static let panes: [AgentWindowMenuEntry] = [.divider, .pane("Split Right", enabled: true, verb: .action(.split(.columns)))]

    func testBothHeadersShowTheSameAndGiveWayInOneOrder() throws {
        for scale: CGFloat in [0.7, 1, 1.4] {
            ThemeRuntime.scale = scale
            for (title, width) in [("api", sz(700)), (Self.long, sz(700)), (Self.long, sz(420)), (Self.long, sz(320)), ("api", sz(320))] {
                let t = twins(title), pane = UUID(), size = CGSize(width: width, height: sz(60)), tag = "\(title.count) \(width) at \(scale)"
                let l = tree(AgentSessionHeader(row: t.local, session: t.session, cwd: Self.folder, open: {}, panes: Self.panes, xrayPane: pane), size)
                let f = tree(AgentRemoteHeader(row: t.far, remote: try XCTUnwrap(t.far.remote), pane: pane, panes: Self.panes), size)
                let lt = try XCTUnwrap(l.first { $0.named(title) }, tag), ft = try XCTUnwrap(f.first { $0.named(title) }, tag)
                let badges = f.filter { $0.named("On studio.local") }
                XCTAssertEqual(badges.count, 1, tag)
                let badge = try XCTUnwrap(badges.first).frame
                XCTAssertLessThanOrEqual(ft.frame.maxX, badge.minX + 1, tag)
                XCTAssertEqual(ft.frame.minX, lt.frame.minX, accuracy: 1, tag)
                // The badge's symbol and the task list's button are all the title gives.
                XCTAssertGreaterThanOrEqual(ft.frame.width, lt.frame.width - sz(24 + 8 + 16 + 8) - 2, "not pushed out: \(tag)")
                if title == Self.long { XCTAssertLessThan(badge.width, sz(24), "the symbol alone beside a cut title: \(tag)") }
                let dots = try XCTUnwrap(f.first { $0.named("Session actions") }, tag).frame
                XCTAssertEqual(dots.maxX, try XCTUnwrap(l.first { $0.named("Session actions") }, tag).frame.maxX, accuracy: 1, tag)
                XCTAssertLessThanOrEqual(dots.maxX, width + 1, "inside: \(tag)")
                XCTAssertTrue(f.contains { $0.named("Working") } && l.contains { $0.named("Working") }, "the state: \(tag)")
                let words = ["12 agents", "3 open questions", "192 merged pull requests"]
                let shown = words.map { w in f.contains { $0.named(w) } }, here = words.map { w in l.contains { $0.named(w) } }
                if width == sz(700) { XCTAssertEqual(shown, here, tag) }
                if title == Self.long { XCTAssertEqual(shown, [false, false, false], "the counts go first: \(tag)") }
                if title == "api", width == sz(700) { XCTAssertEqual(shown, [true, true, true], tag) }
            }
        }
    }

    /// From wide to narrow the Mac's name goes before the counts do: it never stands where they would have fitted.
    func testTheMacsNameGivesWayBeforeTheCounts() throws {
        let words = ["12 agents", "3 open questions", "192 merged pull requests"], t = twins("api")
        for scale: CGFloat in [0.7, 1, 1.4] {
            ThemeRuntime.scale = scale
            var steps: [String] = []
            for w in stride(from: CGFloat(460), through: 320, by: -20) {
                let f = tree(AgentRemoteHeader(row: t.far, remote: try XCTUnwrap(t.far.remote), pane: UUID(), panes: Self.panes),
                             CGSize(width: sz(w), height: sz(60)))
                let badge = try XCTUnwrap(f.first { $0.named("On studio.local") }, "\(w) at \(scale)").frame
                let step = (badge.width > sz(24) ? "name" : "symbol") + (words.allSatisfy { x in f.contains { $0.named(x) } } ? " counts" : "")
                if steps.last != step { steps.append(step) }
            }
            XCTAssertEqual(steps, ["name counts", "symbol counts", "symbol"], "at \(scale)")
        }
    }

    func testTheFolderIsTheTitlesTooltipAndValueAsItsMacSaysIt() throws {
        func header(_ cwd: String?) -> AgentFarHeader {
            let r = Remote(host: "studio.local", name: "api", alias: "", stale: false, cwd: cwd)
            return AgentFarHeader(row: AgentSidebar.row(r), remote: r)
        }
        XCTAssertEqual(header("/Users/example/far").project, "/Users/example/far")
        XCTAssertEqual(header("/Users/example/far").help, "api\n/Users/example/far")
        XCTAssertEqual(header(NSHomeDirectory() + "/far").project, NSHomeDirectory() + "/far", "no ~: that is this Mac's home")
        XCTAssertEqual(header("/a\nb\u{202E}c\u{1B}[2J").project, "/abc[2J", "one line, nothing unseen")
        XCTAssertEqual(header(Self.folder).project?.count, 160, "its length is held")
        for none in [nil, "", "\u{200B}"] { XCTAssertTrue(header(none).project == nil); XCTAssertEqual(header(none).help, "api") }
        let t = twins("api")
        for compact in [false, true] {
            let f = tree(AgentRemoteHeader(row: t.far, remote: try XCTUnwrap(t.far.remote), pane: UUID(), compact: compact, panes: Self.panes),
                         CGSize(width: 700, height: 60))
            XCTAssertEqual(f.first { $0.named("api") }?.value, String(Self.folder.prefix(159)) + "\u{2026}", "compact \(compact)")
        }
    }

    /// A dch that says none of the new fields, and a host that stopped answering: nothing is made up.
    func testWhatItsMacDidNotSayIsLeftOut() throws {
        let old = Remote(host: "studio.local", name: "api", alias: "", stale: false, cwd: nil)
        var stale = Remote(host: "studio.local", name: "api", alias: "", stale: false, cwd: nil, state: .working)
        stale.agents = 4
        for r in [old, stale.asStale] {
            for compact in [false, true] {
                let f = tree(AgentRemoteHeader(row: AgentSidebar.row(r), remote: r, pane: UUID(), compact: compact, panes: Self.panes),
                             CGSize(width: 700, height: 60))
                XCTAssertTrue(f.contains { $0.named("api") } && f.contains { $0.named("On studio.local") })
                for word in AgentState.allCases.map(\.label) + ["4 agents", "0 agents"] {
                    XCTAssertFalse(f.contains { $0.named(word) }, "\(word), compact \(compact)")
                }
            }
        }
    }

    func testSeveralPanesDrawTheOneLineHeaderWithTheBadge() throws {
        for (title, whole) in [("api", true), (Self.long, false)] {
            let t = twins(title), size = CGSize(width: 320, height: 26)
            let v = AgentRemoteHeader(row: t.far, remote: try XCTUnwrap(t.far.remote), pane: UUID(), compact: true, panes: Self.panes)
            XCTAssertEqual(NSHostingView(rootView: v.frame(width: 320)).fittingSize.height, AgentCompactHeader.height, "as a local one's")
            let f = tree(v, size)
            let badge = try XCTUnwrap(f.first { $0.named("On studio.local") }).frame
            XCTAssertEqual(badge.width > 30, whole, "the Mac's name only beside a whole title: \(badge)")
            XCTAssertGreaterThan(try XCTUnwrap(f.first { $0.named(title) }).frame.width, whole ? 10 : 80)
            XCTAssertLessThanOrEqual(try XCTUnwrap(f.first { $0.named("Session actions") }).frame.maxX, 321)
        }
    }

    // MARK: R10, the layout's name

    func testALayoutIsNamedByTheFarSessionsTitle() throws {
        let (m, _, _) = model(layouts: base.layoutSuite())
        defer { m.close() }
        m.adopt(base.paneLayout([.remote(host: "studio.local", name: "api"), .remote(host: "studio.local", name: "web"),
                                 .remote(host: "studio.local", name: "gone")]))
        XCTAssertEqual(m.layoutRows?.first { $0.active }?.name, "api-qa + web + gone", "its title, its name with none, its name once unlisted")
    }

    // MARK: R11, R12, the lines of a far row

    /// The state mark and the number stand on line one, where a local row has them.
    func testTheMarkAndTheNumberOfAFarRowStandOnLineOne() throws {
        for scale: CGFloat in [0.7, 1, 1.4] {
            ThemeRuntime.scale = scale
            let r = Remote(host: "studio.local", name: "api", alias: "", stale: false, cwd: nil, state: .idle, agent: .claude)
            let far = AgentSidebar.row(r)
            var here = AgentSidebar.row(arm.rows.session("api", .idle), details: .all, now: AgentWindowD1Tests.now)
            here.agentKind = .claude
            let rig = AgentSidebarRemoteStateTests(), width = AgentWindowModel.fullSidebarWidth - sz(16)
            let f = rig.frames(far, width: width), l = rig.frames(here, width: width)
            for kind in ["title", "chipColumn", "digitChip"] {
                XCTAssertEqual(try XCTUnwrap(f[kind], "\(f.keys)").midY, try XCTUnwrap(l[kind], "\(l.keys)").midY, accuracy: 0.5, "\(kind) at \(scale)")
            }
            // The mark has no probe: the rows of ink left of the title.
            func mark(_ row: AgentSidebar.Row, _ title: CGRect) throws -> ClosedRange<Int> {
                let size = CGSize(width: width.rounded(.up), height: 80)
                let (win, host) = AXTreeSupport.hosted(AgentSidebarRowView(row: row, selected: false, number: 4).frame(width: width), size)
                defer { win.close() }
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let px = CGFloat(rep.pixelsWide) / size.width
                let ys = (0..<rep.pixelsHigh).filter { y in
                    (0..<Int((title.minX - 1) * px)).contains { x in (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 }
                }
                return try XCTUnwrap(ys.first, "no mark at \(scale)")...XCTUnwrap(ys.last)
            }
            let a = try mark(far, try XCTUnwrap(f["title"])), b = try mark(here, try XCTUnwrap(l["title"]))
            XCTAssertEqual(Double(a.lowerBound), Double(b.lowerBound), accuracy: 1, "at \(scale)")
            XCTAssertEqual(Double(a.upperBound), Double(b.upperBound), accuracy: 1, "at \(scale)")
        }
    }

    /// Line two is wider than the width offered: line one keeps the form picked for that width, so the Mac stays shown.
    func testAnOverflowingLineIsPlacedByTheWidthOffered() {
        final class Box { var seen: [String: CGRect] = [:] }
        let box = Box()
        func part(_ name: String, _ w: CGFloat, _ h: CGFloat = 20) -> some View {
            Color.red.frame(width: w, height: h).onGeometryChange(for: CGRect.self) { $0.frame(in: .named("lines")) } action: { box.seen[name] = $0 }
        }
        let lines = AgentRemoteLines(spacing: 2, gap: 5) {
            ViewThatFits(in: .horizontal) {
                part("with the Mac", 100).alignmentGuide(.remoteMacHere) { _ in 0 }
                part("without", 50)
            }
            part("two", 120)
            ViewThatFits(in: .horizontal) { part("symbol", 10, 10); Color.clear.frame(width: 0, height: 0) }
        }
        let (win, host) = AXTreeSupport.hosted(lines.frame(width: 60, alignment: .leading).coordinateSpace(.named("lines")),
                                               CGSize(width: 200, height: 60))
        defer { win.close() }
        let end = Date().addingTimeInterval(5)
        while box.seen["two"] == nil || box.seen["without"] == nil, Date() < end {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(box.seen["without"]?.width, 50, "\(box.seen)")
        XCTAssertTrue(box.seen["with the Mac"] == nil, "the form that needs 100 of the 60 offered: \(box.seen)")
        XCTAssertEqual(box.seen["two"]?.minY, 22)
        XCTAssertEqual(box.seen["symbol"]?.width, 10, "the Mac on line two: \(box.seen)")
        XCTAssertGreaterThan(box.seen["symbol"]?.minY ?? 0, 20)
    }

    // MARK: Pictures

    /// Skipped unless PROSPER_FAR_HEADER_PNG_DIR names a folder: a local header over the same session's of another Mac.
    func testHeaderPictures() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_FAR_HEADER_PNG_DIR"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("#3282 pictures: set PROSPER_FAR_HEADER_PNG_DIR")
        }
        let palette = ThemeRuntime.palette
        defer { ThemeRuntime.palette = palette }
        for dark in [true, false] {
            ThemeRuntime.palette = dark ? palette : AgentWindowD1Tests.lightPalette
            for (name, width) in [("wide", CGFloat(720)), ("narrow", 380)] {
                let v = VStack(spacing: 0) {
                    ForEach(["api", "api release with a rather long session name"], id: \.self) { title in
                        let t = self.twins(title)
                        AgentSessionHeader(row: t.local, session: t.session, cwd: Self.folder, open: {}, panes: Self.panes, xrayPane: UUID())
                        AgentRemoteHeader(row: t.far, remote: t.far.remote!, pane: UUID(), panes: Self.panes)
                        AgentCompactHeader.of(t.local, t.session, cwd: nil, ended: false, store: nil, ask: { _ in }, open: {},
                                              panes: Self.panes, xrayPane: UUID())
                        AgentRemoteHeader(row: t.far, remote: t.far.remote!, pane: UUID(), compact: true, panes: Self.panes)
                    }
                }
                let rep = try base.render(v, size: CGSize(width: width, height: 300), dark: dark, margin: 0)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: dir.appendingPathComponent("look-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
