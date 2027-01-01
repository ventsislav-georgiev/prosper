import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3080: the five filter and search fields of the X-ray have no focus ring of macOS's (drawn over the window, never cut
/// by the drawer): the answer field's own outline, at the height and place they had. Questions is hosted by the Drawer of
/// XrayAnswerBoxTests, the upper band's four by `Upper`; neither window is ever shown.
@MainActor
final class XrayFieldBoxTests: XCTestCase {
    /// The upper band as Quake draws it: `height` tall, not clipped, the terminal under it. `below`: the lower band's height,
    /// drawn over the upper one's foot as in a drawer with both.
    @MainActor final class Upper {
        final class Stage: ObservableObject { @Published var drawer: CGFloat = 0; @Published var below: CGFloat = 0 }
        struct Root: View {
            @ObservedObject var stage: Stage
            let panel: XrayPanelModel, still: Bool
            var body: some View {
                ZStack(alignment: .top) {
                    Color.black
                    XrayPanelView(panel: panel)
                        .padding(.bottom, stage.below)
                        .overlay(alignment: .bottom) { XrayInk.surface.frame(height: stage.below) }
                        .modifier(XrayIslandScheme())
                        .frame(height: stage.drawer + stage.below)
                        .background(XrayInk.surface)
                }
                .environment(\._accessibilityReduceMotion, still)
            }
        }
        let stage = Stage(), win: NSWindow, host: NSView
        init(_ p: XrayPanelModel, height: CGFloat, still: Bool = true) {
            stage.drawer = height
            host = NSHostingView(rootView: Root(stage: stage, panel: p, still: still))
            host.frame = CGRect(x: 0, y: 0, width: 700, height: 1000)
            win = AgentsNSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.contentView = host
        }
    }

    /// One of the five, hosted.
    @MainActor struct Site {
        let tab: XrayTab, panel: XrayPanelModel, win: NSWindow, host: NSView
        /// The y its pane starts at, and what stands between the field and the list (Tasks' title).
        let top: CGFloat, between: CGFloat
        let resize: (CGFloat) -> Void
        var bottom: Bool { tab == .questions }
        var focused: Bool { bottom ? panel.bottomFilterFocused : panel.filterFocused }
        var hasKeys: Bool { (win.firstResponder as? NSText)?.delegate as AnyObject? === field }
        func pump(_ turns: Int = 4) {
            for _ in 0..<turns {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            }
        }
        private func all<V: NSView>(_ v: NSView, _: V.Type) -> [V] { ((v as? V).map { [$0] } ?? []) + v.subviews.flatMap { all($0, V.self) } }
        var fields: [NSTextField] { all(host, NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor && $0.isEditable } }
        var field: NSTextField? { fields.first }
        func rect(_ v: NSView) -> CGRect { host.convert(v.bounds, from: v) }
        /// The list's scroll view: the widest under the field.
        var list: CGRect? {
            guard let f = field.map(rect) else { return nil }
            return all(host, NSScrollView.self).map(rect).filter { $0.minY >= f.maxY - 1 && $0.width > 600 }.min { $0.minY < $1.minY }
        }
        /// Where the field's text starts.
        var textX: CGFloat? { field.flatMap { f in f.cell.map { host.convert($0.drawingRect(forBounds: f.bounds), from: f).minX } } }
        func close() { win.close(); panel.stop() }
        func image() throws -> NSBitmapImageRep {
            pump()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
    }

    static let tabs: [XrayTab] = [.tasks, .questions, .prompts, .search, .refs, .memory]
    static let labels: [XrayTab: (label: String, placeholder: String)] = [
        .tasks: ("Filter tasks", "Filter"), .questions: ("Filter questions", "Filter"), .prompts: ("Filter prompts", "Filter"),
        .search: ("Search this project", "Search"), .refs: ("Filter refs", "Filter"), .memory: ("Filter memory", "Filter")]

    private static var saved: (scale: CGFloat, refs: @MainActor () -> Bool, ax: @MainActor () -> Void)?
    override func setUp() {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        MainActor.assumeIsolated {
            Self.saved = (ThemeRuntime.scale, XrayPanels.refsTab, AXTreeSupport.axOn())
            XrayPanels.refsTab = { true }
            ThemeRuntime.scale = 1
        }
    }
    override func tearDown() {
        XrayPanels.probed = nil
        MainActor.assumeIsolated {
            guard let s = Self.saved else { return }
            (ThemeRuntime.scale, XrayPanels.refsTab) = (s.scale, s.refs)
            s.ax()
        }
    }

    func fitting<V: View>(_ v: V) -> CGSize { NSHostingView(rootView: v).fittingSize }

    func site(_ tab: XrayTab, height: CGFloat = 600, still: Bool = true) async throws -> Site {
        if tab == .questions {
            let p = try XrayAnswerBoxTests().panel(XrayAnswerBoxTests.short, XrayAnswerBoxTests.choices(2))
            p.below = { .questions }
            p.bottomFolded = { false }
            let d = XrayAnswerBoxTests.Drawer(p, width: 700, height: height, still: still)
            return Site(tab: tab, panel: p, win: d.win, host: d.host, top: XrayBottomPane.strip + 1, between: 0) { d.stage.drawer = $0 }
        }
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: tab)
        p.now = { XrayPanelTasksTests.now }
        p.fromDch = { true }
        p.searchable = true
        p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)),
                chapters: (0, XrayRefsParseTests.object(refs: XrayRefsTabTests.three)))
        if tab == .search {
            let run = XraySearchTabTests.Run()
            p.dch = "/fake/dch"
            p.run = run.run
            p.query = "login test"
            p.runSearch()
            await p.reading?.value
            XCTAssertTrue(p.search != nil, "control: hits, so the list is there")
        }
        let u = Upper(p, height: height, still: still), v = XrayPanelView(panel: p)
        let title = tab == .tasks ? p.listTitle.map { fitting(v.listTitle($0)).height + sz(4) } ?? 0 : 0
        let s = Site(tab: tab, panel: p, win: u.win, host: u.host, top: fitting(v.header.frame(width: 700)).height + 1, between: title) { h in
            // under Quake's least height the upper band is only ever drawn with the lower one over its foot
            u.stage.drawer = h
            u.stage.below = h < XraySplit.minimum ? 300 : 0
        }
        s.resize(height)
        s.pump()
        return s
    }

    /// The five as they were, macOS's own bordered field: its line and 8 points (measured at the parent on macOS 27: 18, 20, 23
    /// and 30 at the four text sizes), its text 4 points in. Another macOS may draw its own bordered field otherwise, so
    /// that field itself is held to these numbers on macOS 27 alone. The line comes from the font, not from a plain field:
    /// once in CI such a field, measured before any layout, was 12 high at text size 1 (the height at 0.8) and not 15.
    func before(_ placeholder: String) throws -> (height: CGFloat, text: CGFloat) {
        let line = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: XrayText.row * ThemeRuntime.scale))
        let old: (height: CGFloat, text: CGFloat) = (line + 8, 4)
        if #available(macOS 27, *) {
            let stock = try measure(TextField(placeholder, text: .constant("")).font(Neon.font(XrayText.row)).textFieldStyle(.roundedBorder))
            XCTAssertLessThanOrEqual(min(abs(stock.height - old.height), abs(stock.cell - old.height)), 0.1, "control: macOS's own: \(stock)")
            XCTAssertEqual(stock.text, old.text, accuracy: 0.1, "control: macOS's own")
        }
        return old
    }
    /// #3144: `cell`: the height the field's own cell asks for. With many fonts in one process SwiftUI now and then gives a field
    /// the height of another font (measured outside Prosper on macOS 27), and measuring a new one gives the same again.
    func measure<V: View>(_ v: V) throws -> (height: CGFloat, cell: CGFloat, text: CGFloat) {
        let host = NSHostingView(rootView: v.frame(width: 300))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        func field(_ v: NSView) -> NSTextField? { (v as? NSTextField) ?? v.subviews.lazy.compactMap(field).first }
        let f = try XCTUnwrap(field(host)), cell = try XCTUnwrap(f.cell)
        return (host.fittingSize.height, cell.cellSize.height, host.convert(cell.drawingRect(forBounds: f.bounds), from: f).minX)
    }

    /// The list under each field is where it was with macOS's bordered field, at every text size, and so is the field's text;
    /// its label, its placeholder and that it is one field for VoiceOver.
    func testTheFieldsKeepTheirHeightAndPlace() async throws {
        for scale: CGFloat in [0.7, 0.8, 1, 1.45] {
            ThemeRuntime.scale = scale
            for tab in Self.tabs {
                let s = try await site(tab)
                defer { s.close() }
                let want = try XCTUnwrap(Self.labels[tab]), old = try before(want.placeholder)
                let field = try XCTUnwrap(s.field), at = s.rect(field), list = try XCTUnwrap(s.list, "\(tab)")
                let what = "\(tab) at \(scale): pane \(s.top), field \(at), list \(list.minY), text \(s.textX ?? -1), between \(s.between), before \(old)"
                // the pane's top is a header measured alone, rounded up under text size 1; at 1 every number is whole
                let close = scale == 1 ? 0.1 : 0.95
                // and with one pixel to the point, as in CI, a field of 10 points stands on a whole one: up to 1 more
                let middle = scale == 1 ? 0.6 : 1.1
                // #3144: a field that macOS gave the height of another font moves the list by what is missing; its cell knows it
                let missing = try XCTUnwrap(field.cell).cellSize.height - at.height
                if abs(missing) > 1 { print("#3144 FIELDS \(what), its cell \(at.height + missing)") }
                let off = abs(missing) > 1 ? missing : 0
                let under = s.top + sz(10) + old.height + sz(4) + s.between, centre = s.top + sz(10) + old.height / 2
                // what is missing is a whole number of points where a pixel is one: up to 1 more
                XCTAssertEqual(list.minY + off, under, accuracy: off == 0 ? close : close + 1, what)
                XCTAssertEqual(at.midY + off / 2, centre, accuracy: middle, what)
                XCTAssertEqual(s.textX ?? -1, sz(10) + old.text, accuracy: 1.1, what)
                XCTAssertEqual(s.fields.count, 1, what)
                XCTAssertEqual(field.placeholderString ?? field.placeholderAttributedString?.string, want.placeholder, what)
                var tree: [AXTreeNode] = []
                AXTreeSupport.walk(s.host, &tree)
                XCTAssertTrue(tree.contains { !$0.ignored && $0.role == "AXTextField" && $0.label == want.label }, "\(what): its label")
            }
        }
    }

    /// Command-F and "/" give the field the keys; Escape empties it, then closes the drawer, and the keys leave it.
    func testTheKeysReachTheFieldAndEscapeLeavesIt() async throws {
        for tab in Self.tabs {
            for (chars, command) in [("f", true), ("/", false)] {
                let s = try await site(tab)
                defer { s.close() }
                var closed = 0
                s.panel.close = { closed += 1 }
                if s.bottom { s.panel.noteFocus(.bottom) }
                XCTAssertFalse(s.hasKeys, "\(tab): control")
                XCTAssertTrue(s.panel.key(chars, command: command))
                s.pump()
                XCTAssertTrue(s.hasKeys && s.focused, "\(tab): \(chars) gives it the keys")
                func escape() { (s.win.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:))); s.pump() }
                if tab != .search {   // the search text is a query, not a filter
                    (s.win.firstResponder as? NSTextView)?.insertText("po", replacementRange: NSRange(location: 0, length: 0))
                    s.pump()
                    XCTAssertEqual(s.panel[filter: XrayPane(tab)], "po", "\(tab): typed")
                    escape()
                    XCTAssertEqual(s.panel[filter: XrayPane(tab)], "", "\(tab): Escape empties it")
                    XCTAssertEqual(closed, 0, "\(tab)")
                    if !s.hasKeys { XCTAssertTrue(s.panel.key("f", command: true)); s.pump() }
                }
                escape()
                XCTAssertEqual(closed, 1, "\(tab): Escape in an empty field closes")
                XCTAssertTrue(s.win.makeFirstResponder(nil))
                s.pump()
                XCTAssertFalse(s.focused, "\(tab): the model knows the keys left")
            }
        }
    }

    /// No ring of macOS's; the field's own outline shows the keys, and not one pixel under the drawer differs with them.
    func testNothingOfTheFocusIsDrawnOutsideTheDrawer() async throws {
        for tab in Self.tabs {
            for still in [true, false] {
                let s = try await site(tab, height: 229, still: still)
                defer { s.close() }
                for h: CGFloat in [229, 120, 56] {
                    s.resize(h)
                    s.pump()
                    if s.bottom { s.panel.bottomFilterFocused = true } else { s.panel.filterFocused = true }
                    s.pump()
                    XCTAssertTrue(s.hasKeys && s.focused, "\(tab), \(h)")
                    XCTAssertEqual(try XCTUnwrap(s.field).focusRingType, NSFocusRingType.none, "\(tab), \(h): no system ring")
                    let on = try s.image()
                    XCTAssertTrue(s.win.makeFirstResponder(nil))
                    s.pump()
                    XCTAssertFalse(s.focused, "\(tab), \(h)")
                    let off = try s.image()
                    let px = CGFloat(on.pixelsHigh) / s.host.bounds.height
                    var inside = 0, below = 0
                    let (a, b) = (try XCTUnwrap(on.bitmapData), try XCTUnwrap(off.bitmapData))
                    XCTAssertEqual(on.bytesPerRow, off.bytesPerRow)
                    for y in 0..<min(on.pixelsHigh, Int(400 * px)) where memcmp(a + y * on.bytesPerRow, b + y * on.bytesPerRow, on.bytesPerRow) != 0 {
                        for x in stride(from: 0, to: on.pixelsWide, by: 3) where on.colorAt(x: x, y: y) != off.colorAt(x: x, y: y) {
                            if CGFloat(y) >= h * px { below += 1 } else { inside += 1 }
                        }
                    }
                    XCTAssertEqual(below, 0, "\(tab), \(h): under the drawer")
                    if h > 100 { XCTAssertGreaterThan(inside, 200, "\(tab), \(h): its own outline shows the keys") }
                }
            }
        }
    }

    /// The four edges of a field, 1 point in, as the window finds the view under a click. (AppKit hands no click on in a
    /// window that is never shown, so the view found gets it; the field's own text view never: it would wait for the mouse.)
    func click(_ s: Site, _ box: CGRect, _ what: String, keys: () -> Bool) throws {
        let edges = [CGPoint(x: box.minX + 1, y: box.midY), CGPoint(x: box.maxX - 1, y: box.midY),
                     CGPoint(x: box.midX, y: box.minY + 1), CGPoint(x: box.midX, y: box.maxY - 1)]
        for p in edges {
            XCTAssertTrue(s.win.makeFirstResponder(nil))
            s.pump()
            XCTAssertFalse(keys(), "\(what): control")
            press(s, p)
            XCTAssertTrue(keys(), "\(what): a click at \(p) of \(box) gives it the keys")
        }
    }
    func press(_ s: Site, _ p: CGPoint) {
        let at = s.host.convert(p, to: nil), root = s.host.superview ?? s.host
        guard let hit = root.hitTest(root.convert(at, from: nil)), !(hit is NSTextField), !(hit is NSTextView),
              let down = NSEvent.mouseEvent(with: .leftMouseDown, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: s.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
        hit.mouseDown(with: down)
        s.pump()
    }

    /// A click on the edge, outside of the text, gives each field the keys; under the answer box the filter's edge takes none.
    func testAClickAtTheEdgeGivesTheKeys() async throws {
        for tab in Self.tabs {
            let s = try await site(tab)
            defer { s.close() }
            let text = s.rect(try XCTUnwrap(s.field)), line = fitting(TextField("", text: .constant("")).textFieldStyle(.plain).font(Neon.font(XrayText.row)).frame(width: 300)).height
            let box = CGRect(x: 10, y: text.midY - line / 2 - 4, width: 680, height: line + 8)
            try click(s, box, "\(tab)") { s.hasKeys && s.focused }
            guard s.bottom else { continue }
            try XrayAnswerBoxTests().open(s.panel)
            s.pump()
            s.resize(200)
            s.pump()
            press(s, CGPoint(x: box.minX + 1, y: box.midY))
            XCTAssertFalse(s.focused, "under the box")
        }
    }

    /// The open box at the list's foot leaves the footer and the filter; at the pane's foot it lies over the footer; over the
    /// whole pane, over the rows and the filter too. What it lies over is not read, and is back when it closes.
    func testWhatTheBoxLiesOverIsNotRead() async throws {
        let s = try await site(.questions)
        defer { s.close() }
        s.panel.bottomFilter = "port"   // the footer says how many of all
        s.pump()
        let count = try XCTUnwrap(s.panel.questionFilterNote(s.panel.questionLines).first)
        func read() -> (filter: Bool, row: Bool, footer: Bool) {
            var t: [AXTreeNode] = []
            AXTreeSupport.walk(s.host, &t)
            t = t.filter { !$0.ignored }
            return (t.contains { $0.label == "Filter questions" }, t.contains { n in n.names.contains { $0.contains("Which port?") && !$0.hasPrefix("Answer") } },
                    t.contains { n in n.names.contains { $0.contains(count) } })
        }
        XCTAssertTrue(read() == (true, true, true), "control: \(read()), \(count)")
        try XrayAnswerBoxTests().open(s.panel)
        var seen: [String: CGFloat] = [:]
        for h in [CGFloat(600)] + Array(stride(from: CGFloat(300), through: 190, by: -2)) + [120, 56] {
            s.resize(h)
            s.pump(2)
            let answer = try XCTUnwrap(s.fields.first { ($0.placeholderString ?? $0.placeholderAttributedString?.string) == "Your ruling" }, "\(h)")
            let box = s.rect(try XCTUnwrap(answer.enclosingScrollView, "\(h)"))
            let place = box.maxY < h - 1 ? "list's foot" : box.minY > s.top + 1 ? "pane's foot" : "whole pane"
            seen[place] = seen[place] ?? h
            let want = place == "list's foot" ? (true, true, true) : place == "pane's foot" ? (true, true, false) : (false, false, false)
            XCTAssertTrue(read() == want, "\(h), \(place), box \(box): read \(read()), want \(want)")
        }
        XCTAssertEqual(seen.count, 3, "\(seen)")
        for (place, h) in seen {
            s.resize(h)
            s.pump()
            s.panel.cancelAnswer()
            s.pump()
            XCTAssertTrue(read() == (true, true, true), "\(place) at \(h), closed: \(read())")
            try XrayAnswerBoxTests().open(s.panel)
            s.pump()
        }
    }
}
