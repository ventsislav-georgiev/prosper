import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2549: a ref whose text is the id of a ledger item the X-ray holds (an OQ question in the drawer's Questions, a task
/// in its Tasks or the --ref read's tasks) opens on a first tab drawing that item as the task card does; no such item:
/// the card as before (Mentions first, four tabs). Hosted only in never-shown windows; Copy writes a scratch pasteboard;
/// the --ref read is XrayRefRunTests' fake; no key or mouse event, no dch, no URL opened.
@MainActor
final class XrayRefItemTabTests: XCTestCase {
    override func setUp() { XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 84, 0]) }
    override func tearDown() { XrayPanels.probed = nil }
    typealias T = XrayRefStreamTests
    typealias Card = XrayRefPopover

    nonisolated static let refs = #"""
    [{"key":"ticket:OQ-2728","shape":"ticket","text":"OQ-2728","count":3,"title":"Retry policy"},\#
    {"key":"ticket:PROJ-7","shape":"ticket","text":"PROJ-7","count":1},\#
    {"key":"issue:#12","shape":"issue","text":"#12","count":2,"last_offset":376,"title":"Login retries"}]
    """#

    nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)

    func entry(_ text: String) throws -> XrayRefs.Entry {
        let r = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: Self.refs)))
        return try XCTUnwrap(r.entries.first { $0.text == text })
    }

    static func list(_ rows: [XrayTasks.Task]) -> XrayTasks {
        XrayTasks(schema: 1, source: "claude", sessionTitle: nil, partial: false, headerWarn: nil, doneWarn: nil,
                  droppedCount: 0, skippedLines: 0, tasks: rows)
    }

    static func question(_ id: String = "OQ-2728", title: String = "Pick the retry policy") -> XrayTasks.Task {
        var t = XrayTasks.Task(id: id, title: title, status: .pending, label: "OPEN", blockedBy: [])
        t.description = "Retries are unbounded today.\n(a) cap at 3\n(b) cap at 5"
        t.created = now.addingTimeInterval(-3600)
        return t
    }

    static func task(_ id: String, title: String) -> XrayTasks.Task {
        var t = XrayRefContextTests.task(id, title: title)
        t.description = "Ship it behind the flag."
        return t
    }

    /// XrayRefPopoverTests' panel (tasks 1-3, two memories, the fake read), on a fixed clock.
    func panel(_ run: XrayRefRunTests.Run, _ cards: XrayRefPopoverTests.Cards, _ panels: XrayPanels) -> XrayPanelModel {
        let p = XrayRefPopoverTests().panel(run, cards, panels)
        p.now = { Self.now }
        return p
    }

    func rig() -> (XrayRefRunTests.Run, XrayRefPopoverTests.Cards, XrayPanels, XrayPanelModel) {
        let run = XrayRefRunTests.Run(), cards = XrayRefPopoverTests.Cards(), panels = XrayPanels()
        return (run, cards, panels, panel(run, cards, panels))
    }

    func chipTitles(_ p: XrayPanelModel, _ e: XrayRefs.Entry) -> [String] {
        let item = Card.item(e.text, p)
        return Card.chips(item).map { Card.title($0, item: item, p) }
    }

    /// The question loaded in the drawer before the click: the card opens on it at once (no read landed), titled
    /// "Question", first in the strip and shown, with the task card's Title, Status and structured Description, Copy,
    /// and no filter field. Red with: no item tab, the item matched loosely, Mentions as the default, the kind swapped.
    func testMatchingQuestionOpensOnTheItemTabWithItsFields() throws {
        let (_, cards, _, p) = rig()
        p.questions = Self.list([Self.question("OQ-27280", title: "Not this one"), Self.question()])
        let e = try entry("OQ-2728")
        p.openRef(e)
        XCTAssertEqual(cards.views.count, 1, "the card is up")
        XCTAssertTrue(p.refContext == nil, "the read has not landed yet")
        let item = try XCTUnwrap(Card.item(e.text, p), "shown at once from the drawer's Questions")
        XCTAssertEqual(item.task.title, "Pick the retry policy", "the exact id, not OQ-27280")
        XCTAssertTrue(item.question)
        XCTAssertEqual(Card.chips(item).first, .item, "the item's tab is first")
        XCTAssertEqual(Card.shown(nil, item: item), .item, "and shown at open")
        XCTAssertEqual(chipTitles(p, e), ["Question", "Mentions", "Definition", "Tasks", "Memory"])
        let fields = XrayTaskCard.fields(item.task, now: Self.now)
        XCTAssertEqual(fields.map(\.label).prefix(3), ["Title", "Status", "Description"])
        let status = try XCTUnwrap(fields.first { $0.label == "Status" }?.value)

        let v = Card(panel: p, entry: e, complete: true)
        let tree = AXTreeSupport.tree(v, Card.size) { t in t.contains { $0.reads("Copy the question") } }
        XCTAssertTrue(tree.contains { $0.reads("Question") && $0.selected }, "the Question chip is the shown tab")
        XCTAssertTrue(tree.contains { $0.named(prefix: "Mentions") && !$0.selected }, "Mentions follows, not shown")
        for n in ["Title: Pick the retry policy", "Status: \(status)", "Description", "Copy the question"] {
            XCTAssertTrue(tree.contains { $0.reads(n) }, n)
        }
        XCTAssertTrue(tree.contains { $0.names.contains { $0.contains("Retries are unbounded today.") } }, "the description's text")
        XCTAssertFalse(tree.contains { $0.reads("Filter this card") }, "no filter on the item tab")
    }

    /// No item with the ref's exact id (another id, a longer one, other case): the strip is today's four, Mentions
    /// shown, no Copy. Red with the item matched by contains or case-insensitively, or an item chip always drawn.
    func testNoExactMatchKeepsMentionsFirstAndTheFourTabs() async throws {
        let (_, _, panels, p) = rig()
        p.questions = Self.list([Self.question("oq-2728"), Self.question("OQ-27281"), Self.question("XOQ-2728")])
        p.tasks = Self.list([Self.task("#120", title: "About #12")])
        for text in ["OQ-2728", "#12"] {
            let e = try entry(text)
            p.openRef(e)
            await panels.refReading?.value
            XCTAssertTrue(Card.item(e.text, p) == nil, "\(text): no exact id")
            XCTAssertEqual(Card.chips(nil), Card.Tab.allCases.map { Card.Chip.list($0) }, "the four tabs, in today's order")
            XCTAssertEqual(Card.chips(Card.item(e.text, p)).count, 4)
            XCTAssertEqual(Card.shown(nil, item: nil), .list(.mentions), "Mentions first")
        }
        let e = try entry("#12")
        let v = Card(panel: p, entry: e, complete: true)
        let tree = AXTreeSupport.tree(v, Card.size) { t in t.contains { $0.reads("Filter this card") } }
        XCTAssertTrue(tree.contains { $0.reads("Mentions, 2") && $0.selected }, "Mentions is the shown tab")
        XCTAssertFalse(tree.contains { $0.reads("Question") || $0.reads("Task") }, "no item chip")
        XCTAssertFalse(tree.contains { $0.names.contains { $0.hasPrefix("Copy") } }, "no Copy (#1760)")
    }

    /// An entry/task id: the drawer's Tasks row with the exact id is the item, titled "Task" (Copy "the task"); a
    /// question with the same id wins over a task (Questions first). Red with the kind title swapped.
    func testTaskIdMatchIsTitledTask() throws {
        let (_, _, _, p) = rig()
        p.tasks = Self.list([XrayRefContextTests.task("2", title: "Ship PROJ-7"), Self.task("PROJ-7", title: "The PROJ-7 entry")])
        let e = try entry("PROJ-7")
        let item = try XCTUnwrap(Card.item(e.text, p))
        XCTAssertFalse(item.question)
        XCTAssertEqual(item.task.title, "The PROJ-7 entry")
        XCTAssertEqual(item.title, "Task")
        XCTAssertEqual(XrayRefItem(task: Self.question(), question: true).title, "Question")
        XCTAssertEqual(chipTitles(p, e), ["Task", "Mentions", "Definition", "Tasks", "Memory"])
        XCTAssertEqual(Card.spoken(.item, item: item, p), "Task")
        let v = Card(panel: p, entry: e, complete: true)
        let tree = AXTreeSupport.tree(v, Card.size) { t in t.contains { $0.reads("Copy the task") } }
        XCTAssertTrue(tree.contains { $0.reads("Task") && $0.selected }, "the Task chip is shown")
        XCTAssertTrue(tree.contains { $0.reads("Title: The PROJ-7 entry") })
        // the same id in both lists: the question
        let both = Card.item("PROJ-7", questions: [Self.question("PROJ-7", title: "Asked")], tasks: [Self.task("PROJ-7", title: "Done")])
        XCTAssertEqual(both?.question, true)
        XCTAssertEqual(both?.task.title, "Asked")
        // the id twice in one list: the first
        XCTAssertEqual(Card.item("PROJ-7", questions: [], tasks: [Self.task("PROJ-7", title: "A"), Self.task("PROJ-7", title: "B")])?.task.title, "A")
    }

    /// Loaded before vs landed later. Nothing loaded and no read: no item tab (never an empty "Question" chip). The read's
    /// tasks alone name it: it appears. The drawer's Tasks hold a newer row for the id: that one wins. Red with the read's
    /// tasks preferred over the loaded list, or without the read's tasks as a source.
    func testLoadedBeforeVsLandedLater() throws {
        let (_, _, _, p) = rig()
        p.tasks = nil
        let e = try entry("PROJ-7")
        XCTAssertTrue(Card.item(e.text, p) == nil, "nothing loaded, nothing read: no item")
        XCTAssertEqual(chipTitles(p, e), ["Mentions", "Definition", "Tasks", "Memory"], "no empty item chip while loading")
        // the read lands with a task naming its own id
        let read = Self.list([Self.task("PROJ-7", title: "Ship PROJ-7 (as read)")])
        p.refContext = XrayRefContext(T.parse(T.golden), ref: "PROJ-7", tasks: read, memory: nil)
        XCTAssertEqual(p.refContext?.tasks.map(\.id), ["PROJ-7"])
        XCTAssertEqual(Card.item(e.text, p)?.task.title, "Ship PROJ-7 (as read)", "landed later: the read's task")
        // the drawer's Tasks load a newer row for the same id: the loaded one is shown
        p.tasks = Self.list([Self.task("PROJ-7", title: "Ship PROJ-7 (loaded)")])
        XCTAssertEqual(Card.item(e.text, p)?.task.title, "Ship PROJ-7 (loaded)", "the panel's loaded row first")
        // a question loaded later for an OQ ref
        let oq = try entry("OQ-2728")
        XCTAssertTrue(Card.item(oq.text, p) == nil)
        p.questions = Self.list([Self.question()])
        XCTAssertEqual(Card.item(oq.text, p)?.question, true, "the Questions read landed: the item appears")
    }

    /// The item that lands after open moves the card to it only while nothing was picked or typed: a picked tab stays,
    /// typing pins the shown one, a picked item that goes falls back to Mentions. Hosted: the card drawn on Mentions
    /// switches to "Question" when the Questions read lands, untouched.
    func testALateItemMovesAnUntouchedCardOnly() throws {
        let q = XrayRefItem(task: Self.question(), question: true)
        XCTAssertEqual(Card.shown(nil, item: nil), .list(.mentions))
        XCTAssertEqual(Card.shown(nil, item: q), .item, "untouched: the late item is shown")
        XCTAssertEqual(Card.shown(.list(.mentions), item: q), .list(.mentions), "a picked tab stays")
        XCTAssertEqual(Card.shown(.list(.memory), item: q), .list(.memory))
        XCTAssertEqual(Card.shown(.item, item: q), .item)
        XCTAssertEqual(Card.shown(.item, item: nil), .list(.mentions), "the item went: Mentions")
        XCTAssertEqual(Card.pin(nil, shown: .list(.mentions)), .list(.mentions), "typing on Mentions pins Mentions")
        XCTAssertEqual(Card.pin(.list(.tasks), shown: .item), .list(.tasks), "a picked chip stays picked")

        let (_, _, _, p) = rig()
        let e = try entry("OQ-2728")
        p.refContext = XrayRefContext(T.parse(T.golden), ref: "OQ-2728", tasks: nil, memory: nil)
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(Card(panel: p, entry: e, complete: true), Card.size)
        defer { win.close() }
        let before = AXTreeSupport.poll(host) { t in t.contains { $0.reads("Filter this card") } }
        XCTAssertTrue(before.contains { $0.named(prefix: "Mentions") && $0.selected }, "no item yet: Mentions")
        XCTAssertFalse(before.contains { $0.reads("Question") })
        p.questions = Self.list([Self.question()])
        let after = AXTreeSupport.poll(host) { t in t.contains { $0.reads("Copy the question") } }
        XCTAssertTrue(after.contains { $0.reads("Question") && $0.selected }, "landed later, untouched: shown")
        XCTAssertTrue(after.contains { $0.reads("Title: Pick the retry policy") })
        XCTAssertFalse(win.isVisible, "never shown")

        // picked Mentions (an opener's pick, as a click leaves it): the late item does not move the card
        let (_, _, _, k) = rig()
        k.refContext = XrayRefContext(T.parse(T.golden), ref: "OQ-2728", tasks: nil, memory: nil)
        let (win2, host2) = AXTreeSupport.hosted(Card(panel: k, entry: e, complete: true, picked: .list(.mentions)), Card.size)
        defer { win2.close() }
        _ = AXTreeSupport.poll(host2) { t in t.contains { $0.reads("Filter this card") } }
        k.questions = Self.list([Self.question()])
        let kept = AXTreeSupport.poll(host2) { t in t.contains { $0.reads("Question") } }
        XCTAssertTrue(kept.contains { $0.reads("Question") && !$0.selected }, "the chip is there, not shown")
        XCTAssertTrue(kept.contains { $0.named(prefix: "Mentions") && $0.selected }, "picked Mentions stays")
        XCTAssertTrue(kept.contains { $0.reads("Filter this card") }, "the list tab keeps its filter")
        XCTAssertFalse(kept.contains { $0.reads("Copy the question") }, "Copy is the item tab's only")
    }

    /// Copy on the item tab writes the task card's text for the same item (to the card's pasteboard, a scratch one here).
    func testCopyWritesTheTaskCardsText() throws {
        let (_, _, _, p) = rig()
        p.questions = Self.list([Self.question()])
        let e = try entry("OQ-2728")
        let item = try XCTUnwrap(Card.item(e.text, p))
        let want = XrayTaskCard.copyText(item.task, now: Self.now)
        XCTAssertEqual(Card.copyText(item, now: Self.now), want)
        XCTAssertTrue(want.hasPrefix("Title: Pick the retry policy\nStatus: "), want)
        XCTAssertTrue(want.contains("Description: Retries are unbounded today."), want)
        let pb = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.ref2549.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        Card(panel: p, entry: e, complete: true, pasteboard: pb).copyItem(item)
        XCTAssertEqual(pb.string(forType: .string), want, "the card's pasteboard holds the task card's text")
    }

    /// The strip with the item chip fits the card at every scale (as XrayRefPopoverTests.testTabStripFitsTheCardAtEveryScale).
    func testFiveChipStripFitsTheCardAtEveryScale() throws {
        let (_, _, _, p) = rig()
        p.questions = Self.list([Self.question()])
        p.refContext = XrayRefContext(T.parse(T.golden), ref: "OQ-2728", tasks: p.tasks, memory: p.memory)
        let e = try entry("OQ-2728"), pixel = AXTreeSupport.devicePixel
        XCTAssertEqual(Card.chips(Card.item(e.text, p)).count, 5)
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale: CGFloat in [0.7, 0.85, 1.0] {
            ThemeRuntime.scale = scale
            let box = XrayRefPopoverTests.Box()
            AgentPaneArea.probe = { k, _, r in box.d[k] = r }
            let v = Card(panel: p, entry: e, complete: true)
                .environment(\.agentPaneID, UUID()).coordinateSpace(.named(agentPaneAreaSpace))
            let (win, host) = AXTreeSupport.hosted(v, Card.size)
            for i in 0..<43 where i >= 40 || box.d["xrayRefTabs"] == nil {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            AgentPaneArea.probe = nil
            win.contentView = nil
            win.close()
            let f = box.d["xrayRefTabs"] ?? .zero
            XCTAssertGreaterThan(f.width, 0, "drawn at \(scale)")
            XCTAssertGreaterThanOrEqual(f.minX, sz(12) - pixel, "not clipped at the left at \(scale)")
            XCTAssertLessThanOrEqual(f.maxX, Card.size.width - sz(12) + pixel, "not clipped at the right at \(scale)")
        }
    }

    // MARK: #2551 typing on the item tab

    /// A printable character on the item tab picks Mentions and starts the filter with it (the field is drawn next, focused).
    func testPrintableCharacterOnTheItemTabPicksMentionsWithTheFilter() {
        for c in ["a", "A", "7", "#", "\u{E9}", "ab"] {
            let r = Card.typed(c, modifiers: [], shown: .item)
            XCTAssertTrue(r?.chip == .list(.mentions), "\(c) picks Mentions")
            XCTAssertEqual(r?.filter, c, "the filter holds \(c)")
        }
        let shift = Card.typed("A", modifiers: .shift, shown: .item), option = Card.typed("\u{E5}", modifiers: .option, shown: .item)
        XCTAssertEqual(shift?.filter, "A", "Shift makes characters")
        XCTAssertEqual(option?.filter, "\u{E5}", "Option makes characters")
    }

    /// On a list tab the filter field takes the key itself, so the seam answers nil for every tab.
    func testTheSeamIgnoresAListTab() {
        for t in Card.Tab.allCases { XCTAssertTrue(Card.typed("a", modifiers: [], shown: .list(t)) == nil, "\(t)") }
    }

    /// Command or Control chords, control characters, Esc, Return, Tab, arrows' private-use characters, blanks: nil.
    func testNoCharacterForChordsControlsAndBlanks() {
        XCTAssertTrue(Card.typed("c", modifiers: .command, shown: .item) == nil, "Command-C is the copy")
        XCTAssertTrue(Card.typed("a", modifiers: [.command, .shift], shown: .item) == nil)
        XCTAssertTrue(Card.typed("a", modifiers: .control, shown: .item) == nil)
        for c in ["", "\u{1B}", "\r", "\n", "\t", "\u{7F}", "\u{3}", " ", "  ", "\u{F700}", "\u{F701}", "\u{F703}", "a\u{1B}"] {
            XCTAssertTrue(Card.typed(c, modifiers: [], shown: .item) == nil, "\(c.unicodeScalars.map { $0.value })")
        }
    }

    /// The view wires the seam on the item tab (a real key cannot be sent offscreen): a focusable content with
    /// onKeyPress calling typeOnItem, which uses the seam and sets the pick and the filter; no filter field and no
    /// field-editor focus on the item tab (Esc stays XrayCardPanel's).
    func testItemTabViewWiresTheSeam() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/AgentWindow/XrayRefPopover.swift")
        let src = try String(contentsOf: url, encoding: .utf8)
        let branch = try XCTUnwrap(src.components(separatedBy: "} else if let item {").last?.components(separatedBy: "hairline").first)
        XCTAssertTrue(branch.contains(".onKeyPress(phases: .down) { typeOnItem($0, shown: shown) }"), "the item tab takes key presses")
        XCTAssertTrue(branch.contains(".focusable().focused($itemFocused)"), "and is focusable")
        XCTAssertFalse(branch.contains("TextField") || branch.contains("filterField") || branch.contains("filterFocused = true"),
                       "no field editor on the item tab")
        let fn = try XCTUnwrap(src.components(separatedBy: "func typeOnItem(").last?.components(separatedBy: "/// A tab's count").first)
        XCTAssertTrue(fn.contains("Self.typed(press.characters, modifiers: press.modifiers, shown: shown)"), "through the seam")
        XCTAssertTrue(fn.contains("picked = t.chip") && fn.contains("filter = t.filter"), "picks the chip, fills the filter")
        XCTAssertTrue(fn.contains("filterFocused = true") && fn.contains("return .handled") && fn.contains("return .ignored"))
        // QA q1489 f1: the caret is set in the same update as the text and from the typed string: set later (async) or
        // from the old filter, the next render draws the new text with an index into the old string (a trap)
        let async = try XCTUnwrap(fn.components(separatedBy: "DispatchQueue.main.async").last)
        let sync = try XCTUnwrap(fn.components(separatedBy: "DispatchQueue.main.async").first)
        XCTAssertTrue(sync.contains("filterSelection = TextSelection(insertionPoint: t.filter.endIndex)"),
                      "the caret is set synchronously, from the typed filter")
        XCTAssertFalse(async.contains("filterSelection"), "never inside the async closure")
        XCTAssertTrue(async.contains("filterFocused = true"), "only the focus waits for the field to be drawn")
        // QA n1: the card's open focus goes to the filter only when a list chip is shown (the item content takes it)
        let appear = try XCTUnwrap(src.components(separatedBy: "\n        .onAppear {").last?.components(separatedBy: "\n").first)
        XCTAssertTrue(appear.contains("if Self.shown(picked, item: Self.item(entry.text, panel)) != .item { filterFocused = true }"),
                      "the body's open focus is conditioned on a non-item chip: \(appear)")
    }
}
