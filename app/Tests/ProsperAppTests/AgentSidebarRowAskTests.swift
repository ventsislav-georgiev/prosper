import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

/// A hosting view whose layout can be held back, as a slow machine does for a few turns.
private final class HeldHost<V: View>: NSHostingView<V> {
    var held = false { didSet { if !held { needsLayout = true } } }
    override func layout() { if !held { super.layout() } }
}

/// #3656: a row asked for from the agents map comes into view also when the list is not laid out yet as it is asked for.
/// The sidebar is hosted offscreen, never shown; counted by scrollProbe calls and by turns, never timed.
@MainActor
final class AgentSidebarRowAskTests: XCTestCase {
    private let w = AgentWindowD1Tests()

    @MainActor private struct Rig {
        let m: AgentWindowModel, win: NSWindow, host: HeldHost<AgentSidebarView>, last: AgentSidebar.RowID, item: AgentSidebarList.ItemID, section: String
        func turn(_ n: Int = 1) { for _ in 0..<n { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        var clip: NSClipView? {
            func find(_ v: NSView) -> NSScrollView? { (v as? NSScrollView) ?? v.subviews.lazy.compactMap { find($0) }.first }
            return find(host)?.contentView
        }
        var inView: Bool { m.sidebarFullyVisible.contains(item) }
    }

    private func withRig(height: CGFloat = 600, oneLine: Bool = false, _ body: (Rig) throws -> Void) throws {
        try w.withCachePrefs {
            let (st, m, win, _) = w.rowRig((1...40).map { "s\($0)" })
            defer { win.contentView = nil; win.close(); m.close(); AgentSidebarList.scrollProbe = nil }
            if oneLine { st.details = AgentIslandRowDetailsSection.toggles.reduce(into: st.details) { $0[keyPath: $1.path] = false } }
            m.makeMap = {   // nothing of this Mac is read
                AgentMapModel(pool: {
                    AgentMapPool(open: { AgentMapReader(read: { _, _ in Task { nil } }, close: {}) }, levels: { _ in [] }, limits: { _, _ in AgentPlanLimits(groups: []) })
                }, power: MapPowerFake().power, now: { 1_000_000 }, after: { _, _ in AnyCancellable {} })
            }
            m.statsBins = { [] }
            m.statsAXPost = { _, _ in }
            m.setMapOn(true)
            let host = HeldHost(rootView: AgentSidebarView(model: m))
            host.frame = CGRect(x: 0, y: 0, width: 320, height: height)
            win.setContentSize(host.frame.size)
            win.contentView = host
            let last = try XCTUnwrap(m.sections.flatMap(\.rows).last { if case .live = $0.id { true } else { false } }).id
            let item = try XCTUnwrap(AgentSidebarList.item(last, m))
            let r = Rig(m: m, win: win, host: host, last: last, item: item, section: item.section)
            r.turn(8)
            XCTAssertFalse(r.inView, "precondition: out of view")
            try body(r)
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    private func ask(_ r: Rig) {
        guard case .live(let k) = r.last else { return XCTFail("a live row") }
        r.m.openMap()
        XCTAssertTrue(r.m.map != nil, "precondition: the map is open")
        r.m.fromRowMenu(k, uncovers: true) {}
    }

    private func said(_ r: Rig, _ scrolled: [AgentSidebarList.ItemID]) -> String {
        guard case .live(let k) = r.last else { return "" }
        let f = w.sidebarFrames(r.host, [k.name])
        return "the row \(f.rows[k.name].map { "\($0)" } ?? "not drawn") in \(f.area), scrolled \(scrolled.count) times, still waiting: \(r.m.rowToShow != nil), offset \(r.clip?.bounds.minY ?? -1)"
    }

    /// An ask that waits: the list is too low for a whole row, so each scroll leaves the row cut.
    private func waiting(_ r: Rig, _ scrolled: () -> Int) {
        r.m.setCollapsed(r.section, true)
        r.turn(8)
        height(r, 110)
        ask(r)
        r.turn(12)
        XCTAssertFalse(r.inView, "precondition: no room for the row")
        XCTAssertTrue((1..<AgentRowAsk.most).contains(scrolled()), "asked \(scrolled()) times, not in every turn")
        XCTAssertEqual(r.m.rowToShow, r.last, "it waits")
    }

    private func height(_ r: Rig, _ h: CGFloat) {
        r.win.setContentSize(CGSize(width: 320, height: h))
        r.host.frame = CGRect(x: 0, y: 0, width: 320, height: h)
        r.turn(6)
    }

    func testARowAskedForBeforeTheListIsLaidOutComesIntoView() throws {
        for (turns, oneLine) in [(0, false), (1, false), (3, false), (12, false), (3, true)] {
            try withRig(oneLine: oneLine) { r in
                r.m.setCollapsed(r.section, true)
                r.turn(8)
                var scrolled: [AgentSidebarList.ItemID] = []
                AgentSidebarList.scrollProbe = { scrolled.append($0) }
                r.host.held = true
                ask(r)
                r.turn(turns)
                r.host.held = false
                for _ in 0..<200 where !r.inView || r.m.rowToShow != nil { r.turn() }
                XCTAssertTrue(r.inView, "held back for \(turns) turns, one line: \(oneLine): \(said(r, scrolled))")
                XCTAssertEqual(Set(scrolled), [r.item])
                XCTAssertLessThanOrEqual(scrolled.count, AgentRowAsk.most)
                XCTAssertTrue(r.m.rowToShow == nil && r.m.rowAsk == nil, "done: \(said(r, scrolled))")
            }
        }
    }

    /// The scroll that gets lost: the first one moves nothing, and no change of the list follows it. The sidebar is taken
    /// down here and the row's scroll stands in for it.
    func testAScrollThatMovedNothingIsAskedForAgain() throws {
        try withRig { r in
            r.win.contentView = NSView()
            r.turn(4)
            r.m.sidebarFullyVisible = []
            ask(r)
            XCTAssertEqual(r.m.rowToShow, r.last, "precondition")
            var scrolls = 0
            r.m.rowAsk = AgentRowAsk(r.last, r.m) { item in
                scrolls += 1
                if scrolls == 2 { r.m.sidebarFullyVisible = [item] }
            }
            r.m.rowAsk?.look()
            r.turn(8)
            XCTAssertEqual(scrolls, 2)
            XCTAssertTrue(r.m.rowToShow == nil && r.m.rowAsk == nil, "in view: done")
        }
    }

    func testAWaitingRowIsDoneOnceThereIsRoomForIt() throws {
        try withRig { r in
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            waiting(r) { scrolled.count }
            height(r, 600)
            for _ in 0..<200 where !r.inView || r.m.rowToShow != nil { r.turn() }
            XCTAssertTrue(r.inView, said(r, scrolled))
            XCTAssertTrue(r.m.rowToShow == nil, "done: \(said(r, scrolled))")
        }
    }

    func testAfterAFewAsksTheRowIsGivenUpAndAskingAnewStartsOver() throws {
        try withRig { r in
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            waiting(r) { scrolled.count }
            let first = scrolled.count
            ask(r)   // the same row while it waits
            r.turn(12)
            XCTAssertGreaterThan(scrolled.count, first, "asked anew")
            XCTAssertEqual(r.m.rowToShow, r.last)
            scrolled = []
            for i in 0..<20 where r.m.rowToShow != nil { height(r, 110 + CGFloat(i % 2)) }
            XCTAssertTrue(r.m.rowToShow == nil && r.m.rowAsk == nil, "given up: \(scrolled.count)")
            XCTAssertLessThan(scrolled.count, AgentRowAsk.most)
            scrolled = []
            height(r, 600)
            XCTAssertEqual(scrolled.count, 0)
        }
    }

    func testWhatThePersonDoesMeanwhileEndsTheAsk() throws {
        func wheel(_ r: Rig, _ phase: Int64) throws {
            let e = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: phase == 0 ? .line : .pixel, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))   // never posted
            if phase != 0 { e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
            try XCTUnwrap(r.clip?.enclosingScrollView).scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: e)))
        }
        let acts: [(String, (Rig) throws -> Void)] = [
            ("a wheel", { try wheel($0, 0) }),
            ("two fingers", { r in try wheel(r, 1); try wheel(r, 2); try wheel(r, 4) }),
            ("the scroller's knob", { NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: try XCTUnwrap($0.clip?.enclosingScrollView)) }),
            ("another session", { r in r.m.select(self.w.live("s2"), manual: true) }),
            ("the fold", { $0.m.setCollapsed($0.section, true) }),
        ]
        for (name, act) in acts {
            try withRig { r in
                var scrolled = 0
                AgentSidebarList.scrollProbe = { _ in scrolled += 1 }
                waiting(r) { scrolled }
                try act(r)
                r.turn(6)
                r.m.rowAsk?.look()
                r.turn(2)
                XCTAssertTrue(r.m.rowToShow == nil && r.m.rowAsk == nil, "\(name) ends it")
            }
        }
    }

    /// Another list's scroll is not this one's.
    func testAScrollElsewhereEndsNothing() throws {
        try withRig { r in
            var scrolled = 0
            AgentSidebarList.scrollProbe = { _ in scrolled += 1 }
            waiting(r) { scrolled }
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: NSScrollView())
            XCTAssertEqual(r.m.rowToShow, r.last)
            XCTAssertTrue(r.m.rowAsk != nil)
        }
    }

    /// Nothing is asked for: a scroll and a new height publish nothing, walk no list and scroll nowhere.
    func testWithNothingAskedForTheListStaysAsCheapAsBefore() throws {
        try withRig { r in
            var published = 0, scrolled = 0
            let sink = r.m.objectWillChange.sink { published += 1 }
            defer { sink.cancel() }
            AgentSidebarList.scrollProbe = { _ in scrolled += 1 }
            try w.withListBodies { take in
                _ = take()
                let clip = try XCTUnwrap(r.clip)
                clip.scroll(to: CGPoint(x: 0, y: 200))
                r.turn(4)
                height(r, 500)
                XCTAssertEqual(take().list, 0, "no list is walked")
            }
            XCTAssertEqual(published, 0)
            XCTAssertEqual(scrolled, 0)
            XCTAssertTrue(r.m.rowAsk == nil)
        }
    }
}
