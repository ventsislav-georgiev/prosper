import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3351: "Zoomed · 1 of 2" and "k panes hidden, window too small" stand in the header of the pane on screen, in the room
/// between its facts and its buttons, and move nothing. Offscreen only: windows never ordered in, no event posted, fake
/// sessions, the accessibility flags on this process only. The split gate, the sidebar's preferences and the scale are put
/// back by `rig`. Positions are compared with half a point of slack and one device pixel (CI draws one pixel for a point).
final class AgentPaneWordsTests: XCTestCase {
    let base = AgentWindowD1Tests()
    static let wide = CGSize(width: 1600, height: 900)

    /// What one hosted window drew: frames in window coordinates, top-left origin.
    struct Look {
        /// "<part> <pane's place in the layout>" (AgentPaneArea.probe).
        var parts: [String: CGRect] = [:]
        var band: [String: CGRect] = [:]
        var tree: [AXTreeNode] = []
        /// The pane area as the view measured it and as the click rule has it.
        var area = CGRect.zero, areaFrame = CGRect.zero
        var hit: NSView?

        func part(_ kind: String) -> CGRect? { parts.first { $0.key.hasPrefix(kind + " ") }?.value }
        func named(_ n: String) -> AXTreeNode? { tree.first { $0.reads(n) } }
        /// The elements an AX client reads inside the header, left to right.
        var header: [AXTreeNode] {
            guard let h = part("header") else { return [] }
            return tree.filter { !$0.ignored && !$0.names.isEmpty && $0.frame.width > 0 && h.insetBy(dx: -1, dy: -1).contains($0.frame) }
                .sorted { ($0.frame.minX, $0.frame.width) < ($1.frame.minX, $1.frame.width) }
        }
    }

    final class Box { var parts: [String: CGRect] = [:]; var band: [String: CGRect] = [:] }

    /// Gate on, scale 1, the sidebar's preferences unset, the AX tree on; all put back.
    @MainActor
    func rig(_ body: () throws -> Void) rethrows {
        let d = Preferences.defaults, mode = d.object(forKey: "agentSidebarMode"), ax = AXTreeSupport.axOn()
        defer { d.set(mode, forKey: "agentSidebarMode"); ax() }
        d.removeObject(forKey: "agentSidebarMode")
        try base.withSidebarRow(gate: true, body)
    }

    @MainActor
    func model(_ targets: [PaneTarget?], sessions: [AgentSession]? = nil, history: [DchHistoryRecord] = [], focus: Int = 0) throws -> AgentWindowModel {
        let m = base.windowModel(base.store(sessions ?? ["api", "web", "db"].map { base.session($0, .idle, agents: 2) }, history: history),
                                 layouts: base.layoutSuite())
        _ = base.splitTerminals(m)
        m.setVisible(true)
        m.paneArea = AgentWindowD1Tests.wideArea
        let l = base.paneLayout(targets)
        m.adopt(try l.focus(try XCTUnwrap(l.order.dropFirst(focus).first)).get())
        return m
    }

    /// The root view at `size`, laid out in a window never shown; `hit`: the view AppKit finds at that point of the look.
    @MainActor
    func look(_ m: AgentWindowModel, _ size: CGSize, still: Bool = true, hit: ((Look) -> CGPoint?)? = nil) -> Look {
        let box = Box(), order = m.layout.order
        AgentPaneArea.probe = { kind, pane, r in box.parts["\(kind) \(order.firstIndex(of: pane) ?? -1)"] = r }
        AgentWindowBand.probe = { kind, r in box.band[kind] = r }
        defer { AgentPaneArea.probe = nil; AgentWindowBand.probe = nil }
        let (win, host) = AXTreeSupport.hosted(AgentWindowRootView(model: m, scrolls: false)
            .environment(\._accessibilityReduceMotion, still), size)
        defer { win.contentView = nil; win.close() }
        var n = 0
        let tree = AXTreeSupport.poll(host) { _ in n += 1; return n >= 3 }
        XCTAssertFalse(win.isVisible, "never shown")
        let screen = win.convertToScreen(CGRect(origin: .zero, size: size))
        var out = Look()
        out.area = m.paneArea
        out.areaFrame = m.paneAreaFrame(in: size) ?? .zero
        out.parts = box.parts.mapValues { $0.offsetBy(dx: out.areaFrame.minX, dy: out.areaFrame.minY) }
        out.band = box.band
        out.tree = tree.map { t in
            AXTreeNode(role: t.role, label: t.label, title: t.title, value: t.value, help: t.help,
                       frame: CGRect(x: t.frame.minX - screen.minX, y: screen.maxY - t.frame.maxY, width: t.frame.width, height: t.frame.height),
                       ignored: t.ignored, enabled: t.enabled)
        }
        if let p = hit?(out) { out.hit = host.hitTest(CGPoint(x: p.x, y: size.height - p.y)) }
        return out
    }

    @MainActor
    func same(_ a: CGRect?, _ b: CGRect?, _ why: String, line: UInt = #line) {
        guard let a, let b else { return XCTAssertTrue(a == nil && b == nil, "\(why): \(String(describing: a)) and \(String(describing: b))", line: line) }
        let slack = max(0.5, AXTreeSupport.devicePixel) + 0.01
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.maxX, b.maxX), (a.maxY, b.maxY)] {
            XCTAssertEqual(x, y, accuracy: slack, "\(why): \(a) and \(b)", line: line)
        }
    }

    /// The words lie inside the header, after the facts, before every button, over nothing that is read there.
    @MainActor
    func placed(_ l: Look, _ why: String, line: UInt = #line) throws {
        let w = try XCTUnwrap(l.part("words"), "\(why): words drawn", line: line), h = try XCTUnwrap(l.part("header"), why, line: line)
        XCTAssertTrue(h.insetBy(dx: -0.5, dy: -0.5).contains(w), "\(why): in the header: \(w) in \(h)", line: line)
        XCTAssertLessThan(w.height, 1.6 * sz(11), "\(why): one line", line: line)
        if let f = l.part("facts") { XCTAssertLessThanOrEqual(f.maxX, w.minX + 0.5, "\(why): after the facts", line: line) }
        for e in l.header {
            let over = e.frame.intersection(w)
            XCTAssertTrue(over.isNull || over.width <= 0.5 || over.height <= 0.5, "\(why): over \(e.names): \(e.frame) and \(w)", line: line)
        }
        for e in l.header where e.reads("Session actions") {
            XCTAssertLessThanOrEqual(w.maxX, e.frame.minX + 0.5, "\(why): before the buttons", line: line)
        }
    }

    // MARK: - Nothing moves

    /// Zoom and unzoom: the sidebar's title, the header's top and left edge stay; the terminal is a one-pane layout's; the
    /// unzoom gives every frame back. Every sidebar mode, the sidebar shown and hidden, two scales, the wide window and the
    /// smallest (two panes too small there: the same words' place, the same rule).
    @MainActor
    func testZoomAndUnzoomMoveNothing() throws {
        try rig {
            for (mode, hidden) in [(AgentSidebarMode.full, false), (.full, true), (.mini, false), (.slide, false)] {
                Preferences.agentSidebarMode = mode
                Preferences.agentWindowSidebarHidden = hidden
                for scale: CGFloat in [1.0, 1.3] {
                    ThemeRuntime.scale = scale
                    let m = try model([base.paneTarget("api"), base.paneTarget("web")]), one = try model([base.paneTarget("api")])
                    defer { m.close(); one.close() }
                    for size in [Self.wide, AgentsWindow.contentMinSize(m, scale: scale)] {
                        let tag = "\(mode) hidden \(hidden) \(scale) \(size.width)"
                        let single = look(one, size), before = look(m, size)
                        XCTAssertTrue(m.perform(.zoom), tag)
                        let zoomed = look(m, size)
                        XCTAssertTrue(m.perform(.zoom), tag)
                        let after = look(m, size)
                        XCTAssertEqual(m.sidebarMode, mode, tag)
                        for l in [zoomed, after] {
                            same(l.named(AgentsWindow.title)?.frame, before.named(AgentsWindow.title)?.frame, "the sidebar's title \(tag)")
                            XCTAssertEqual(l.areaFrame, before.areaFrame, "the pane area \(tag)")
                            XCTAssertEqual(l.area, before.area, "the measured area \(tag)")
                        }
                        XCTAssertEqual(single.named(AgentsWindow.title) != nil, !hidden && mode == .full, "control: the title is read \(tag)")
                        XCTAssertEqual(zoomed.band.isEmpty, !hidden, "the band for the hidden sidebar's button only \(tag)")
                        let head = try XCTUnwrap(before.parts["header 0"], tag), zhead = try XCTUnwrap(zoomed.parts["header 0"], tag)
                        XCTAssertEqual(head.minY, zhead.minY, accuracy: 0.5, "the header's top \(tag)")
                        XCTAssertEqual(head.minX, zhead.minX, accuracy: 0.5, "the header's left edge \(tag)")
                        same(zhead, single.parts["header 0"], "the header, as in a layout of one pane \(tag)")
                        same(zoomed.parts["terminal 0"], single.parts["terminal 0"], "the terminal, as in a layout of one pane \(tag)")
                        XCTAssertTrue(single.parts["terminal 0"] != nil, "control: a terminal \(tag)")
                        XCTAssertEqual(Set(after.parts.keys), Set(before.parts.keys), "the same parts \(tag)")
                        for (k, r) in before.parts { same(after.parts[k], r, "\(k) after the unzoom \(tag)") }
                        if size == Self.wide { try placed(zoomed, tag) }
                    }
                }
            }
        }
    }

    // MARK: - The narrow header

    /// From wide to the narrowest: the words go first, once, and never come back; every other part of the header (the title,
    /// the state, the facts, the buttons) is where a layout of one pane has it, at every width.
    @MainActor
    func testTheWordsGiveWayFirstAndMoveNothing() throws {
        try rig {
            Preferences.agentWindowSidebarHidden = true
            for scale: CGFloat in [1.0, 1.3] {
                ThemeRuntime.scale = scale
                let m = try model([base.paneTarget("api"), base.paneTarget("web")]), one = try model([base.paneTarget("api")])
                defer { m.close(); one.close() }
                XCTAssertTrue(m.perform(.zoom))
                var steps: [String] = []
                for w in stride(from: 640 * scale, through: 160 * scale, by: -20 * scale) {
                    let size = CGSize(width: w.rounded(), height: 420 * scale), tag = "\(size.width) at \(scale)"
                    let z = look(m, size), s = look(one, size)
                    XCTAssertTrue(s.part("words") == nil, "one pane: no words \(tag)")
                    same(z.part("facts"), s.part("facts"), "the facts \(tag)")
                    XCTAssertEqual(z.header.map(\.role), s.header.map(\.role), "the same parts \(tag)")
                    for (a, b) in zip(z.header, s.header) { same(a.frame, b.frame, "\(b.names) \(tag)") }
                    if z.part("words") != nil { try placed(z, tag) }
                    let step = "\(z.part("words") != nil ? "words " : "")\(z.part("facts") != nil ? "facts" : "")"
                    if steps.last != step { steps.append(step) }
                }
                XCTAssertEqual(steps, ["words facts", "facts", ""], "the words before the facts, each once, at \(scale)")
            }
        }
    }

    // MARK: - A browser pane

    @MainActor
    func testAZoomedBrowserPaneHasTheWordsInItsOwnHeader() throws {
        try rig {
            let m = try model([base.paneTarget("api"), .web(dir: "/tmp/dch-test", name: "api")], focus: 1)
            defer { m.close() }
            let before = look(m, Self.wide)
            XCTAssertTrue(before.part("words") == nil)
            XCTAssertTrue(m.perform(.zoom))
            let z = look(m, Self.wide)
            try placed(z, "browser")
            XCTAssertEqual(z.parts.keys.filter { $0.hasPrefix("pane ") }, ["pane 1"])
            XCTAssertEqual(try XCTUnwrap(z.part("header")).height, AgentCompactHeader.height, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(z.part("header")).minY, try XCTUnwrap(before.parts["header 1"]).minY, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(z.parts["web 1"]).minY, try XCTUnwrap(before.parts["web 1"]).minY, accuracy: 0.5, "what is under the header stays")
        }
    }

    // MARK: - A click

    /// A click on the words is one on the empty header: AppKit finds the window-move view there, as with one pane.
    @MainActor
    func testAClickOnTheWordsReachesTheEmptyHeader() throws {
        try rig {
            let m = try model([base.paneTarget("api"), base.paneTarget("web")]), one = try model([base.paneTarget("api")])
            defer { m.close(); one.close() }
            XCTAssertTrue(m.perform(.zoom))
            var p: CGPoint?
            let z = look(m, Self.wide) { l in p = l.part("words").map { CGPoint(x: $0.midX, y: $0.midY) }; return p }
            XCTAssertTrue(z.hit is AgentWindowDragView, "\(String(describing: z.hit.map { type(of: $0) }))")
            let at = try XCTUnwrap(p)
            XCTAssertTrue(look(one, Self.wide) { _ in at }.hit is AgentWindowDragView, "control: one pane, the same point")
            m.keyFocus = .sidebar
            let was = m.layout
            XCTAssertFalse(m.mouseDown(at: at, in: Self.wide), "the click passes")
            XCTAssertEqual(m.keyFocus, .pane, "the panes take the keys")
            XCTAssertEqual(m.layout, was, "still zoomed")
        }
    }

    // MARK: - The root's least width

    /// The root without its GeometryReader still takes any width it is given (the window's own minimum is contentMinSize).
    @MainActor
    func testTheRootHasNoLeastWidthOfItsOwn() throws {
        try rig {
            Preferences.agentWindowSidebarHidden = true
            for targets in [[base.paneTarget("api")], [base.paneTarget("api"), base.paneTarget("web")]] {
                let m = try model(targets)
                defer { m.close() }
                for w: CGFloat in [40, 120, 200] {
                    let l = look(m, CGSize(width: w, height: 420))
                    XCTAssertEqual(l.area.width, w, accuracy: 0.5, "\(targets.count) panes")
                    XCTAssertEqual(l.areaFrame.width, w, "\(targets.count) panes")
                }
            }
        }
    }

    // MARK: - Every other pane

    /// Another Mac's session: it has no facts, so the words stand alone; from wide to narrow they go before the Mac's name,
    /// and the title, the badge and the buttons are where one pane has them.
    @MainActor
    func testAnotherMacsHeaderDropsTheWordsBeforeTheMacsName() throws {
        try rig {
            Preferences.agentWindowSidebarHidden = true
            let far = PaneTarget.remote(host: "host-b", name: "build")
            @MainActor func made(_ targets: [PaneTarget?]) throws -> AgentWindowModel {
                let (m, _, _) = AgentWindowRemoteArmTests.Rows().model(.init(AgentWindowRemoteRowsTests.fixture), sessions: [base.session("db", .idle)],
                                                                       layouts: base.layoutSuite())
                m.paneArea = AgentWindowD1Tests.wideArea
                m.adopt(base.paneLayout(targets))
                return m
            }
            let m = try made([far, base.paneTarget("db")]), one = try made([far])
            defer { m.close(); one.close() }
            XCTAssertTrue(m.perform(.zoom))
            func badge(_ l: Look) -> CGFloat? { l.header.first { $0.names.contains { $0.contains("host-b") } }?.frame.width }
            let named = try XCTUnwrap(badge(look(one, Self.wide)), "the Mac's badge is read")
            var words: [Bool] = [], nameAlone = 0, short = 0
            for w in stride(from: CGFloat(640), through: 180, by: -20) {
                let size = CGSize(width: w, height: 420), z = look(m, size), s = look(one, size)
                XCTAssertEqual(z.header.map(\.role), s.header.map(\.role), "the same parts \(w)")
                for (a, b) in zip(z.header, s.header) { same(a.frame, b.frame, "\(b.names) \(w)") }
                XCTAssertTrue(z.part("facts") == nil, "no facts \(w)")
                let has = z.part("words") != nil, full = (badge(z) ?? 0) > named - 1
                if has { try placed(z, "far \(w)"); XCTAssertTrue(full, "the name is there while the words are \(w)") }
                if !has && full { nameAlone += 1 }
                if !full { short += 1 }
                if words.last != has { words.append(has) }
            }
            XCTAssertEqual(words, [true, false])
            XCTAssertTrue(nameAlone > 0 && short > 0, "the sweep crossed both steps: \(nameAlone) \(short)")
        }
    }

    /// A History record, a session that is gone and an empty pane, zoomed: the one-line header with the words, read once: in
    /// the title's label, and where the title is empty the text itself.
    @MainActor
    func testAPaneWithNoSessionHasTheWordsToo() throws {
        try rig {
            let record = base.record("old")
            let kinds: [(String, PaneTarget?)] = [
                ("history", .history(dir: record.id.dir, id: record.id.name, seen: nil)), ("gone", base.paneTarget("gone")), ("empty", nil)]
            for (kind, target) in kinds {
                let m = try model([target, base.paneTarget("web")], history: [record])
                defer { m.close() }
                XCTAssertTrue(m.perform(.zoom), kind)
                let z = look(m, Self.wide), words = "Zoomed · 1 of 2"
                try placedOverNothing(z, kind)
                XCTAssertEqual(try XCTUnwrap(z.part("header"), kind).height, AgentCompactHeader.height, accuracy: 0.5, kind)
                let read = z.header.filter { $0.names.contains { $0.contains(words) } }
                XCTAssertEqual(read.count, 1, "\(kind): read once: \(read.map(\.names))")
                XCTAssertEqual(read.first?.reads(words), kind == "empty", "\(kind): \(read.map(\.names))")
            }
        }
    }

    /// `placed`, where the words themselves may be read (an empty title).
    @MainActor
    func placedOverNothing(_ l: Look, _ why: String, line: UInt = #line) throws {
        var l = l
        l.tree.removeAll { $0.reads("Zoomed · 1 of 2") }
        try placed(l, why, line: line)
    }

    // MARK: - VoiceOver and the tooltip

    /// No room for the text: the title's label and tooltip still say it. Drawn: the text is not read a second time.
    @MainActor
    func testTheTitleSaysTheWordsAlsoWhenTheyHaveNoRoom() throws {
        try rig {
            Preferences.agentWindowSidebarHidden = true
            let m = try model([base.paneTarget("api"), base.paneTarget("web")])
            defer { m.close() }
            XCTAssertTrue(m.perform(.zoom))
            for (w, drawn) in [(CGFloat(1000), true), (200, false)] {
                let z = look(m, CGSize(width: w, height: 420)), read = z.tree.filter { !$0.ignored && $0.names.contains { $0.contains("Zoomed") } }
                XCTAssertEqual(z.part("words") != nil, drawn, "\(w)")
                XCTAssertEqual(read.map(\.names.first), ["api, Zoomed · 1 of 2"], "\(w): read once, by the title")
                XCTAssertTrue(read.first?.help.contains("Zoomed · 1 of 2") == true, "\(w): the tooltip: \(read.first?.help ?? "")")
            }
        }
    }

    /// The panes kept mounted under a too-small window are not read: one header, the words once.
    @MainActor
    func testTheHiddenPanesAreNotRead() throws {
        try rig {
            let m = try model([base.paneTarget("api"), base.paneTarget("web")])
            defer { m.close() }
            let (win, host) = AXTreeSupport.hosted(AgentWindowRootView(model: m, scrolls: false).environment(\._accessibilityReduceMotion, true), Self.wide)
            defer { win.contentView = nil; win.close() }
            func count(_ t: [AXTreeNode], _ n: String) -> Int { t.filter { !$0.ignored && $0.names.contains { $0.contains(n) } }.count }
            let both = AXTreeSupport.poll(host) { count($0, "Session actions") == 2 }
            XCTAssertEqual(count(both, "Session actions"), 2, "control: two headers")
            win.setContentSize(CGSize(width: AgentWindowModel.fullSidebarWidth + 1 + 420, height: 900))
            let words = "1 pane hidden, window too small"
            let t = AXTreeSupport.poll(host) { count($0, words) > 0 && count($0, "Session actions") == 1 }
            XCTAssertEqual(count(t, words), 1, "the words once")
            XCTAssertEqual(count(t, "Session actions"), 1, "one header")
        }
    }

    // MARK: - The band and the form

    /// The sidebar hidden and a pane zoomed: the band has the button and nothing else, the words are in the header under it.
    /// Tiled, zoomed and too small, sidebar shown and hidden, both motion settings: the click rule's pane area is the drawn one.
    @MainActor
    func testTheHiddenSidebarsBandAndAZoomStandTogether() throws {
        try rig {
            for hidden in [false, true] {
                Preferences.agentWindowSidebarHidden = hidden
                let m = try model([base.paneTarget("api"), base.paneTarget("web")])
                defer { m.close() }
                for (state, size) in [("tiled", Self.wide), ("zoomed", Self.wide), ("small", CGSize(width: 590 + (hidden ? 0 : AgentWindowModel.fullSidebarWidth + 1), height: 420))] {
                    if state != "tiled" { XCTAssertTrue(m.perform(.zoom)) }
                    for still in [true, false] {
                        let l = look(m, size, still: still), tag = "\(state) hidden \(hidden) still \(still)", top = hidden ? AgentWindowBand.height : 0
                        XCTAssertEqual(l.band.keys.sorted(), hidden ? ["all", "band", "layout", "sidebar"] : [], tag)
                        XCTAssertEqual(l.areaFrame.minY, top, accuracy: 0.01, tag)
                        XCTAssertEqual(l.areaFrame.width, l.area.width, accuracy: 0.5, tag)
                        XCTAssertEqual(l.areaFrame.height, l.area.height, accuracy: 0.5, tag)
                        XCTAssertTrue(l.header.contains { $0.reads("Session actions") }, "the header is drawn where the click rule has it \(tag)")
                        if state == "small" {   // the longer words may have no room here: the title says them either way
                            XCTAssertEqual(l.header.filter { $0.names.contains { $0.contains("1 pane hidden, window too small") } }.count, 1, tag)
                        } else {
                            XCTAssertEqual(l.part("words") != nil, state == "zoomed", tag)
                        }
                        guard state != "tiled" else { continue }
                        if l.part("words") != nil { try placed(l, tag) }
                        same(l.part("pane"), l.areaFrame, "one pane over the area \(tag)")
                        if hidden {
                            let b = try XCTUnwrap(l.named("Show sidebar"), tag)
                            XCTAssertLessThanOrEqual(b.frame.maxY, top + 0.5, "the button in the band \(tag)")
                            if let w = l.part("words") { XCTAssertGreaterThanOrEqual(w.minY, top, "the words under it \(tag)") }
                        }
                    }
                }
            }
        }
    }

    /// The New session form over a zoomed pane has no header, so no words and no band; closed, they are back.
    @MainActor
    func testTheNewSessionFormShowsNoWords() throws {
        try rig {
            let m = try model([base.paneTarget("api"), base.paneTarget("web")])
            defer { m.close() }
            m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 46, 1])   // the form's gate (never run)
            XCTAssertTrue(m.perform(.zoom))
            m.openNewSession()
            XCTAssertTrue(m.newSession != nil && m.layout.zoomed != nil, "the form over the zoomed pane")
            let l = look(m, Self.wide)
            XCTAssertTrue(l.part("words") == nil && l.part("header") == nil && l.band.isEmpty, "\(l.parts.keys.sorted())")
            m.cancelNewSession()
            XCTAssertTrue(look(m, Self.wide).part("words") != nil, "closed: back")
        }
    }

    /// The split gate off: a zoomed layout from a file draws its focused pane with no words.
    @MainActor
    func testTheGateOffHasNoWords() throws {
        try rig {
            let m = try model([base.paneTarget("api"), base.paneTarget("web")])
            defer { m.close() }
            XCTAssertTrue(m.perform(.zoom))
            AgentPaneLayout.splitsEnabled = false
            let l = look(m, Self.wide)
            XCTAssertTrue(l.part("words") == nil && l.part("header") != nil && l.band.isEmpty, "\(l.parts.keys.sorted())")
        }
    }
}
