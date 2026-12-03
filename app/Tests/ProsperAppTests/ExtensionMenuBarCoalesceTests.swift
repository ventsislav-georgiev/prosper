import XCTest
import AppKit
@testable import ProsperApp

/// #2365 (stalls R6): extensions re-set their status item from timers, mostly with
/// the same state. `set` leaves an unchanged title/icon and an unchanged menu alone.
/// Counter seam: `titleSets` / `menuBuilds`. Private NSStatusBar, no real menu.
@MainActor
final class ExtensionMenuBarCoalesceTests: XCTestCase {

    private let bar = ExtensionMenuBar.shared
    private var extID = ""
    private var savedBar: NSStatusBar?

    override func setUp() async throws {
        extID = "test.coalesce.\(UUID().uuidString)"
        savedBar = bar.statusBar
        bar.statusBar = NSStatusBar()
    }

    override func tearDown() async throws {
        bar.removeAll(extensionID: extID)
        if let savedBar { bar.statusBar = savedBar }
    }

    private var item: NSStatusItem? { bar.items.first { $0.key.hasPrefix(extID) }?.value }
    private func set(_ json: String) { bar.set(extensionID: extID, id: "main", json: json) }
    private func counts() -> (Int, Int) { (bar.titleSets, bar.menuBuilds) }

    private let menuJSON = #"[{"title":"Keep awake","handler":"on","payload":{"secs":60,"why":"x"},"stay":true},{"separator":true},{"title":"Quit","handler":"q","enabled":false}]"#

    /// N identical sets (keys in another order, as a Lua table may encode them) make
    /// one title set and one menu build; the menu and its rows are the same objects.
    func testIdenticalSetsMakeOneTitleSetAndOneMenuBuild() throws {
        let (t0, m0) = counts()
        set(#"{"title":"On","icon":"bolt","menu":\#(menuJSON)}"#)
        let menu = try XCTUnwrap(item?.menu)
        let rows = menu.items
        let reordered = #"{"menu":[{"stay":true,"payload":{"why":"x","secs":60},"handler":"on","title":"Keep awake"},{"separator":true},{"enabled":false,"handler":"q","title":"Quit"}],"icon":"bolt","title":"On"}"#
        for i in 0..<50 { set(i % 2 == 0 ? reordered : #"{"title":"On","icon":"bolt","menu":\#(menuJSON)}"#) }
        XCTAssertEqual(bar.titleSets - t0, 1, "an unchanged title/icon was set again")
        XCTAssertEqual(bar.menuBuilds - m0, 1, "an unchanged menu was rebuilt")
        XCTAssertTrue(item?.menu === menu)
        XCTAssertEqual(item?.menu?.items.count, rows.count)
        XCTAssertTrue(zip(rows, item?.menu?.items ?? []).allSatisfy { $0 === $1 }, "rows were replaced")
        XCTAssertEqual(item?.button?.title, "On")
        XCTAssertTrue(item?.button?.image != nil)
    }

    /// Timing row (generous bound, debug build): a no-op set costs a JSON decode only.
    /// Done-when of #2365 is < 0.2 ms in release; the bound here is 2 ms per call.
    func testNoOpSetIsCheap() {
        let json = #"{"title":"On","icon":"bolt","menu":\#(menuJSON)}"#
        let first = Date()
        set(json)
        let firstMs = Date().timeIntervalSince(first) * 1000
        let n = 200
        let start = Date()
        for _ in 0..<n { set(json) }
        let perCallMs = Date().timeIntervalSince(start) * 1000 / Double(n)
        print("ext.menubar.set first=\(String(format: "%.3f", firstMs)) ms, no-op=\(String(format: "%.4f", perCallMs)) ms/call")
        XCTAssertLessThan(perCallMs, 2.0)
    }

    /// A title-only change (a ticking countdown) updates the button and keeps the menu.
    func testTitleChangeKeepsTheMenu() throws {
        set(#"{"title":"5:00","menu":\#(menuJSON)}"#)
        let menu = try XCTUnwrap(item?.menu)
        let first = try XCTUnwrap(menu.items.first)
        let (t0, m0) = counts()
        set(#"{"title":"4:59","menu":\#(menuJSON)}"#)
        XCTAssertEqual(item?.button?.title, "4:59")
        XCTAssertEqual(bar.titleSets - t0, 1)
        XCTAssertEqual(bar.menuBuilds - m0, 0)
        XCTAssertTrue(item?.menu?.items.first === first)
    }

    /// An icon change alone redraws the button; removing the icon clears the image.
    func testIconChangeRedrawsTheButton() {
        set(#"{"title":"T","icon":"bolt"}"#)
        XCTAssertTrue(item?.button?.image != nil)
        let (t0, m0) = counts()
        set(#"{"title":"T"}"#)
        XCTAssertTrue(item?.button?.image == nil, "icon removed but the image stayed")
        XCTAssertEqual(bar.titleSets - t0, 1)
        XCTAssertEqual(bar.menuBuilds - m0, 0)
    }

    /// A menu-only change refills the same menu and leaves the button alone; `true`
    /// and `1` are different values (stay:1 is not a stay row) and so a change.
    func testMenuChangeRebuildsTheSameMenuOnly() throws {
        set(#"{"title":"T","menu":[{"title":"A","handler":"h","stay":true}]}"#)
        let menu = try XCTUnwrap(item?.menu)
        XCTAssertTrue(menu.items.first?.view != nil)
        let (t0, m0) = counts()
        set(#"{"title":"T","menu":[{"title":"A","handler":"h","stay":1}]}"#)
        XCTAssertTrue(item?.menu === menu)
        XCTAssertTrue(item?.menu?.items.first?.view == nil, "stay:1 kept the stay row")
        XCTAssertEqual(bar.titleSets - t0, 0)
        XCTAssertEqual(bar.menuBuilds - m0, 1)
        set(#"{"title":"T","menu":[]}"#)
        XCTAssertTrue(item?.menu == nil, "an empty menu still clears it")
        XCTAssertEqual(bar.menuBuilds - m0, 2)
    }

    /// remove / removeAll forget the last draw: the same json then draws a fresh item in full.
    func testRemoveAndRemoveAllForgetTheLastDraw() throws {
        let json = #"{"title":"T","menu":[{"title":"A","handler":"h"}]}"#
        set(json)
        bar.remove(extensionID: extID, id: "main")
        var (t0, m0) = counts()
        set(json)
        XCTAssertEqual(item?.button?.title, "T")
        XCTAssertEqual(item?.menu?.items.count, 1)
        XCTAssertEqual(bar.titleSets - t0, 1, "remove kept the last draw")
        XCTAssertEqual(bar.menuBuilds - m0, 1, "remove kept the last draw")

        bar.removeAll(extensionID: extID)
        (t0, m0) = counts()
        set(json)
        XCTAssertEqual(item?.button?.title, "T")
        XCTAssertEqual(item?.menu?.items.count, 1)
        XCTAssertEqual(bar.titleSets - t0, 1, "removeAll kept the last draw")
        XCTAssertEqual(bar.menuBuilds - m0, 1, "removeAll kept the last draw")
    }
}
