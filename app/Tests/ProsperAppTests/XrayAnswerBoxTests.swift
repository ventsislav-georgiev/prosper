import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3078 (operator 2026-12-27, a picture of the quake drawer): the answer box hung below a short drawer, its field cut off
/// and only macOS's focus ring left over the terminal. The Questions band at a real drawer's heights, hosted in a window
/// that is never shown, with room under it (the terminal's place).
@MainActor
final class XrayAnswerBoxTests: XCTestCase {
    final class Stage: ObservableObject {
        @Published var panel: XrayPanelModel
        @Published var drawer: CGFloat
        init(_ p: XrayPanelModel, _ h: CGFloat) { (panel, drawer) = (p, h) }
    }
    struct Root: View {
        @ObservedObject var stage: Stage
        let bottom: XrayBottomPane
        let still: Bool
        var body: some View {
            VStack(spacing: 0) {
                XrayBottomView(bottom: bottom, panel: stage.panel, total: stage.drawer, alone: true)
                Color.black
            }
            .environment(\._accessibilityReduceMotion, still)
        }
    }

    /// One hosted drawer and what is read from it.
    @MainActor final class Drawer {
        let stage: Stage, bottom = XrayBottomPane(), win: NSWindow, host: NSView
        init(_ p: XrayPanelModel, width: CGFloat, height: CGFloat, still: Bool = true) {
            stage = Stage(p, height)
            bottom.tab = .questions
            let size = CGSize(width: width, height: 1000)
            host = NSHostingView(rootView: Root(stage: stage, bottom: bottom, still: still))
            host.frame = CGRect(origin: .zero, size: size)
            win = AgentsNSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.contentView = host
            pump()
        }
        func pump(_ turns: Int = 3) {
            for _ in 0..<turns {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            }
        }
        var room: CGRect { CGRect(x: 0, y: 0, width: host.bounds.width, height: stage.drawer) }
        private func fields(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(fields) }
        /// The box's own field (the filter's reads "Filter").
        var field: NSTextField? {
            fields(host).filter { !$0.isHiddenOrHasHiddenAncestor && $0.isEditable }.first { ($0.placeholderString ?? $0.placeholderAttributedString?.string) != "Filter" }
        }
        var fieldFrame: CGRect? { field.map { host.convert($0.bounds, from: $0) } }
        /// An element's frame in the host (y down), as an accessibility client reads it.
        func frame(_ match: (AXTreeNode) -> Bool) -> CGRect? {
            var t: [AXTreeNode] = []
            AXTreeSupport.walk(host, &t)
            return t.last(where: match).map { host.convert(win.convertFromScreen($0.frame), from: nil) }
        }
        func button(_ n: String) -> CGRect? { frame { $0.role == "AXButton" && $0.named(n) } }
        func text(prefix: String) -> CGRect? { frame { $0.named(prefix: prefix) } }
        /// The list's row of the question (the box's title reads "Answer OQ-7: ...").
        var row: CGRect? { frame { n in n.names.contains { $0.contains("Which port?") && !$0.hasPrefix("Answer") } } }
        func image() throws -> NSBitmapImageRep {
            pump()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
    }

    private static var restore: (@MainActor () -> Void)?
    private static var scale: CGFloat = 1
    override func setUp() {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        MainActor.assumeIsolated { Self.restore = AXTreeSupport.axOn(); Self.scale = ThemeRuntime.scale }
    }
    override func tearDown() {
        XrayPanels.probed = nil
        MainActor.assumeIsolated { Self.restore?(); ThemeRuntime.scale = Self.scale }
    }

    static let short = "The proxy is off. Turning it on changes the port the api listens on."
    static let long = Array(repeating: "The proxy listens on one port and every session reads it from the same file, so a change is seen at once.", count: 40).joined(separator: " ")
    static func choices(_ n: Int) -> [String] { (0..<n).map { "Choice \($0 + 1): keep the port as it is and tell every session about it" } }

    func rows(_ body: String?, _ options: [String], status: String = "pending") throws -> Data {
        var q: [String: Any] = ["id": "OQ-7", "title": "Which port?", "status": status, "label": status == "done" ? "ANSWERED" : "OPEN", "options": options, "asker": "api-qa"]
        q["description"] = body
        let line = String(decoding: try JSONSerialization.data(withJSONObject: ["question": q]), as: UTF8.self)
        return XrayAnswerTests.out(rows: [line, XrayAnswerTests.answered])
    }
    func panel(_ body: String?, _ options: [String]) throws -> XrayPanelModel {
        let out = try rows(body, options)
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .questions)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, out))
        p.finishOpen()
        p.dch = "/fake/dch"
        p.run = { _, _, _ in (0, out) }
        p.liveNames = { [] }
        return p
    }
    func open(_ p: XrayPanelModel) throws {
        p.openAnswer(try XCTUnwrap(p.questions?.tasks.first { $0.id == "OQ-7" }))
    }
    /// The least height of a band a drag leaves unfolded, and of a whole drawer.
    func smallest() -> CGFloat {
        let b = XrayBottomPane(), total: CGFloat = 1000
        let from = b.drawn(b.fraction, in: total)
        b.dragged(by: from - XrayBottomPane.strip - XrayBottomPane.snap - 0.01, in: total)
        return min(b.drawn(b.fraction, in: total), XraySplit.minimum)
    }
    func check(_ d: Drawer, _ what: String, title: Bool = false, line: UInt = #line) {
        let room = d.room.insetBy(dx: -0.5, dy: -0.5)
        func inside(_ r: CGRect?, _ n: String) {
            XCTAssertTrue(r.map { $0.height > 5 && room.contains($0) } == true, "\(what): \(n) at \(String(describing: r)) in \(d.room)", line: line)
        }
        inside(d.fieldFrame, "the field")
        inside(d.button("Cancel"), "Cancel")
        inside(d.button("Send"), "Send")
        if title { inside(d.text(prefix: "Answer OQ-7"), "the title") }
    }

    /// The field, Cancel and Send are in the drawer at the least height a person can drag it to, the quake picture's and a
    /// tall one, narrow and wide, at every text size, for a short text, one over the cap, and 0, 2 and 8 long choices.
    func testTheFieldAndTheButtonsAreAlwaysInTheDrawer() throws {
        for s: CGFloat in [0.7, 0.8, 1, 1.45] {
            ThemeRuntime.scale = s
            let least = smallest()
            XCTAssertEqual(least, sz(56), accuracy: 0.5, "the least band a drag leaves")
            for (body, n) in [(Self.short, 0), (Self.long, 2), (Self.short, 8), (Self.long, 8)] {
                for width in [300 * s, 1000] {
                    for still in s == 1 ? [true, false] : [true] {
                        let p = try panel(body, Self.choices(n))
                        let d = Drawer(p, width: width, height: least, still: still)
                        defer { d.win.close(); p.stop() }
                        try open(p)
                        for h in [least, XraySplit.minimum, 229, 600 * s] {
                            d.stage.drawer = h
                            d.pump()
                            check(d, "size \(s), \(width) x \(h), \(body.count) characters, \(n) choices, still \(still)", title: h == 600 * s || (h == 229 && s <= 1))
                        }
                    }
                }
            }
        }
    }

    /// The question's text is as tall as its lines, a long one 170; in the quake picture's drawer never under two lines.
    func testTheTextTakesItsLinesUpToTheCap() throws {
        ThemeRuntime.scale = 1
        for (body, tall) in [(Self.short, false), (Self.long, true)] {
            let p = try panel(body, Self.choices(2))
            let d = Drawer(p, width: 1000, height: 700)
            defer { d.win.close(); p.stop() }
            try open(p)
            d.pump(6)
            let text = try XCTUnwrap(d.frame { $0.label == "Question" }), field = try XCTUnwrap(d.fieldFrame)
            let lines = NSHostingView(rootView: XrayQuestionBodyView(text: body).padding(sz(6)).frame(width: text.width)).fittingSize.height
            XCTAssertEqual(text.height, tall ? XrayAnswerEditor.bodyCap : lines, accuracy: 3)
            XCTAssertLessThan(field.minY - text.maxY, 60, "no empty field under the text")
            d.stage.drawer = 229
            d.pump()
            let small = try XCTUnwrap(d.frame { $0.label == "Question" })
            XCTAssertGreaterThanOrEqual(small.height, min(lines, 40), "about two lines are kept")
            XCTAssertLessThanOrEqual(small.height, text.height + 1)
            XCTAssertTrue(d.room.contains(small), "\(small)")
        }
    }

    /// Opening moves no row and closing leaves them where they were, in a tall and in a short drawer.
    func testOpeningAndClosingMoveNoRow() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.short, Self.choices(2))
        let d = Drawer(p, width: 700, height: 600)
        defer { d.win.close(); p.stop() }
        for h: CGFloat in [600, 229] {
            d.stage.drawer = h
            d.pump()
            let before = try XCTUnwrap(d.row, "\(h): the row is there")
            try open(p)
            d.pump()
            if h == 600 {
                XCTAssertEqual(try XCTUnwrap(d.row).minY, before.minY, accuracy: 0.5, "\(h): open")
            } else {
                XCTAssertTrue(d.row == nil, "\(h): the box lies over the whole pane, the row is not read (#3080)")
            }
            p.cancelAnswer()
            d.pump()
            XCTAssertEqual(try XCTUnwrap(d.row).minY, before.minY, accuracy: 0.5, "\(h): closed")
            XCTAssertTrue(d.field == nil, "\(h): the box is gone")
        }
    }

    /// The drawer gets shorter and tall again with the keys in the field: one and the same field, its text and the keys kept.
    func testTheFieldKeepsTheKeysWhileTheDrawerIsDragged() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.long, Self.choices(8))
        let d = Drawer(p, width: 700, height: 700)
        defer { d.win.close(); p.stop() }
        try open(p)
        d.pump()
        let field = try XCTUnwrap(d.field)
        XCTAssertTrue(d.win.firstResponder is NSTextView, "the field has the keys")
        (d.win.firstResponder as? NSTextView)?.insertText("9090", replacementRange: NSRange(location: 0, length: 0))
        for h: CGFloat in [400, 229, 120, 56, 229, 700] {
            d.stage.drawer = h
            d.pump()
            XCTAssertTrue(d.field === field, "\(h): the same field")
            XCTAssertTrue(d.win.firstResponder is NSTextView && p.answerFocused, "\(h): it keeps the keys")
            XCTAssertEqual(p.answerText, "9090", "\(h)")
            check(d, "dragged to \(h)")
        }
    }

    /// In the least drawer the whole question is reached by scrolling up from the field: its title, then all its text.
    func testInTheLeastDrawerTheQuestionIsReachedByScrolling() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.long, Self.choices(8))
        let d = Drawer(p, width: 700, height: smallest())
        defer { d.win.close(); p.stop() }
        try open(p)
        d.pump()
        check(d, "opened")
        XCTAssertFalse(d.text(prefix: "Answer OQ-7").map { d.room.contains($0) } == true, "control: the title is scrolled off")
        let scroll = try XCTUnwrap(d.field?.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.documentView?.isFlipped == false ? (scroll.documentView?.bounds.maxY ?? 0) - scroll.contentView.bounds.height : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        d.pump()
        let title = try XCTUnwrap(d.text(prefix: "Answer OQ-7"))
        XCTAssertTrue(title.minY >= 0 && title.minY < d.room.maxY, "the title at \(title)")
        let text = try XCTUnwrap(d.frame { $0.label == "Question" }), field = try XCTUnwrap(d.fieldFrame)
        XCTAssertGreaterThan(text.height, XrayAnswerEditor.bodyCap, "the text whole, no scroller of its own inside the box's")
        XCTAssertGreaterThan(field.minY, text.maxY)
    }

    /// Folded there is no field; unfolded the box is back with its text. Another session's panel has no box; back, it has.
    func testFoldedAndAnotherSession() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.short, Self.choices(2)), other = try panel(Self.short, [])
        let d = Drawer(p, width: 700, height: 229)
        defer { d.win.close(); p.stop(); other.stop() }
        try open(p)
        p.answerText = "9090"
        d.pump()
        d.bottom.fold(top: false, true)
        d.pump()
        XCTAssertTrue(d.field == nil, "folded: no field")
        d.bottom.fold(top: false, false)
        d.pump()
        check(d, "unfolded", title: true)
        d.stage.panel = other
        d.pump()
        XCTAssertTrue(d.field == nil, "another session: no box")
        XCTAssertTrue(d.row != nil, "its list")
        d.stage.panel = p
        d.pump()
        check(d, "back", title: true)
        XCTAssertEqual(p.answerText, "9090")
    }

    /// Answered elsewhere with the box open: the box stays with its line, at the picture's height and at the least.
    func testAnsweredElsewhereKeepsTheBoxAndSaysSo() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.short, Self.choices(2))
        let d = Drawer(p, width: 700, height: 229)
        defer { d.win.close(); p.stop() }
        try open(p)
        p.answerText = "9090"
        d.pump()
        p.takeQuestions((0, try rows(Self.short, [], status: "done")))
        p.run = nil
        p.tookAnswer((5, Data()), notify: "api")
        for h: CGFloat in [229, 56] {
            d.stage.drawer = h
            d.pump()
            check(d, "answered elsewhere, \(h)")
            let said = d.text(prefix: "Already answered elsewhere")
            XCTAssertTrue(said.map { d.room.insetBy(dx: -0.5, dy: -0.5).contains($0) } == true, "\(h): the line at \(String(describing: said))")
            XCTAssertFalse(p.canSend)
        }
    }

    /// Command-F while the box lies over the filter leaves the keys in the box; with the box closed it reaches the filter.
    func testTheCoveredFilterTakesNoKeys() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.long, Self.choices(2))
        let d = Drawer(p, width: 700, height: 229)
        defer { d.win.close(); p.stop() }
        try open(p)
        d.pump()
        p.bottomFilterFocused = true
        d.pump()
        XCTAssertFalse(p.bottomFilterFocused)
        XCTAssertTrue(d.win.firstResponder is NSTextView && p.answerFocused, "the box keeps the keys")
        p.cancelAnswer()
        d.pump()
        p.bottomFilterFocused = true
        d.pump()
        XCTAssertTrue(p.bottomFilterFocused && d.win.firstResponder is NSTextView, "the filter has them")
    }

    /// The field has no ring of macOS's (drawn over the window, never cut by the drawer; a window that is not shown draws
    /// none, so its type is read), and under the drawer not one pixel differs with the keys in the field or not.
    func testNothingOfTheFocusIsDrawnOutsideTheDrawer() throws {
        ThemeRuntime.scale = 1
        let p = try panel(Self.short, Self.choices(2))
        let d = Drawer(p, width: 700, height: 229)
        defer { d.win.close(); p.stop() }
        try open(p)
        for h: CGFloat in [229, 56] {
            d.stage.drawer = h
            p.answerFocused = true
            d.pump(6)
            XCTAssertTrue(p.answerFocused)
            XCTAssertEqual(try XCTUnwrap(d.field).focusRingType, NSFocusRingType.none, "\(h): no system ring")
            let on = try d.image()
            XCTAssertTrue(d.win.makeFirstResponder(nil))
            d.pump()
            XCTAssertFalse(p.answerFocused)
            let off = try d.image()
            let px = CGFloat(on.pixelsHigh) / d.host.bounds.height
            var inside = 0, below = 0
            for y in 0..<on.pixelsHigh where y < Int(300 * px) {
                for x in stride(from: 0, to: on.pixelsWide, by: 3) where on.colorAt(x: x, y: y) != off.colorAt(x: x, y: y) {
                    if CGFloat(y) >= h * px { below += 1 } else { inside += 1 }
                }
            }
            XCTAssertEqual(below, 0, "\(h): under the drawer")
            XCTAssertGreaterThan(inside, 200, "\(h): the field's own outline shows the focus")
        }
    }

    /// The outline reads 3:1 on the field in every bundled theme and tint, on the island's look and on the theme's, with and
    /// without Increase Contrast, and on a theme whose accent and text are both faint.
    func testTheOutlineReadsInEveryTheme() throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, ThemeRuntime.increaseContrast, Preferences.defaults.object(forKey: XrayLookTests.key))
        defer {
            (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = (saved.0, saved.1)
            if let v = saved.2 { Preferences.defaults.set(v, forKey: XrayLookTests.key) } else { Preferences.defaults.removeObject(forKey: XrayLookTests.key) }
        }
        var palettes: [(String, ThemePalette)] = [("Default", .default)]
        var faint = ThemePalette.default
        (faint.blue, faint.textPrimary) = (faint.card, faint.card)
        palettes.append(("faint", faint))
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        for d in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) where d.lastPathComponent.hasPrefix("theme-") {
            let spec = try ThemeSpec.decode(Data(contentsOf: d.appendingPathComponent("theme.json")))
            palettes.append((d.lastPathComponent, .resolve(spec)))
            palettes += spec.variants.map { ("\(d.lastPathComponent) \($0.label)", .resolve(spec, tint: $0.key)) }
        }
        XCTAssertGreaterThan(palettes.count, 20)
        for (name, p) in palettes {
            for ic in [false, true] {
                (ThemeRuntime.increaseContrast, ThemeRuntime.palette) = (ic, p)
                for follows in [false, true] {
                    Preferences.xrayFollowsTheme = follows
                    XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(XrayAnswerEditor.ring, XrayAnswerEditor.backdrop), 3, "\(name), contrast \(ic), follows \(follows)")
                }
            }
        }
    }

    /// Who gives way: the text to its least, then the choices, then the title; then nothing fits.
    func testTheOrderOfGivingWay() {
        let whole: [XrayAnswerStack.Kind: CGFloat] = [.title: 30, .body: 170, .chips: 100]
        let least: [XrayAnswerStack.Kind: CGFloat] = [.title: 17, .body: 42, .chips: 24]
        func at(_ r: CGFloat) -> [CGFloat]? {
            XrayAnswerStack.allot(whole, least: least, room: r).map { a in [XrayAnswerStack.Kind.title, .body, .chips].map { a[$0] ?? -1 } }
        }
        XCTAssertEqual(at(400), [30, 170, 100])
        XCTAssertEqual(at(200), [30, 70, 100])
        XCTAssertEqual(at(172), [30, 42, 100])
        XCTAssertEqual(at(100), [30, 42, 28])
        XCTAssertEqual(at(83), [17, 42, 24])
        XCTAssertTrue(at(82) == nil)
        XCTAssertEqual(XrayAnswerStack.allot([.body: 20], least: least, room: 20)?[.body], 20, "a text under two lines keeps its own")
    }

    /// On the list's foot, then on the pane's, then the whole pane, never past it.
    func testWhereTheBoxLies() {
        let pane = CGSize(width: 300, height: 200), list = CGRect(x: 10, y: 40, width: 280, height: 130)
        XCTAssertEqual(XrayAnswerPlace.frame(100, in: pane, list: list), CGRect(x: 0, y: 70, width: 300, height: 100))
        XCTAssertEqual(XrayAnswerPlace.frame(150, in: pane, list: list), CGRect(x: 0, y: 50, width: 300, height: 150))
        XCTAssertEqual(XrayAnswerPlace.frame(170, in: pane, list: list), CGRect(x: 0, y: 0, width: 300, height: 200))
        XCTAssertEqual(XrayAnswerPlace.frame(900, in: pane, list: list), CGRect(x: 0, y: 0, width: 300, height: 200))
    }
}
