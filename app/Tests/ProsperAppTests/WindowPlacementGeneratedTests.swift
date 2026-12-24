import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperShortcuts

/// #2897: the pure window placement calculations, checked against rules over generated screens instead of picked
/// values. Everything is plain numbers from a fixed seed: no real screen is read and no window is made, so a case
/// that fails here fails on every run. A failure names the seed, the case and the smallest case that still fails.
///
/// Where a general rule is not a function's own promise, the row says so at the check.
@MainActor
final class WindowPlacementGeneratedTests: XCTestCase {
    typealias Screen = AgentsWindow.ScreenFrames
    private static let seed: UInt64 = 2897
    private static let cases = 500
    /// Sums of halves are exact; thirds and fractions of the room are not.
    private static let eps: CGFloat = 1e-6

    // MARK: - The cases

    /// SplitMix64 (Steele, Lea, Flood 2014).
    private struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func pick<T>(_ all: [T]) -> T { all[below(all.count)] }
        /// A whole or half point in lo...hi (lo when the range is empty).
        mutating func half(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
            hi > lo ? lo + CGFloat(below(Int((hi - lo) * 2) + 1)) / 2 : lo
        }
        /// A coordinate at, just inside, beyond or between two edges.
        mutating func around(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
            switch below(10) {
            case 0: return lo
            case 1: return hi
            case 2: return lo + 0.5
            case 3: return hi - 0.5
            case 4: return lo - half(0.5, 400)
            case 5: return hi + half(0.5, 400)
            case 6: return (lo + hi) / 2
            default: return half(lo, hi)
            }
        }
        /// A window's length for a room of `len`: tiny, exactly the room, a little less, larger, or ordinary.
        mutating func length(_ len: CGFloat) -> CGFloat {
            switch below(9) {
            case 0: return half(1, 20)
            case 1: return len
            case 2: return len - 16
            case 3: return len - half(0, 16)
            case 4: return len + half(0.5, 800)
            default: return half(100, min(len, 900))
            }
        }
    }

    private struct Case: Equatable, CustomStringConvertible {
        /// AppKit coordinates (y up); the first is the primary, at the origin.
        var screens: [Screen]
        /// The pointer, a remembered top-left corner, or the corner of what a card hangs on.
        var anchor: CGPoint
        var size: CGSize
        /// Another window: a saved frame, or the one a card belongs to.
        var window: CGRect
        var pick: Int

        var description: String {
            func f(_ r: CGRect) -> String { "(\(r.origin.x), \(r.origin.y), \(r.size.width), \(r.size.height))" }
            return "screens [" + screens.map { "\(f($0.frame)) visible \(f($0.visible))" }.joined(separator: "; ")
                + "] anchor (\(anchor.x), \(anchor.y)) size \(size.width) x \(size.height) window \(f(window)) pick \(pick)"
        }

        /// What the generator promises, so that a smaller case is never a new kind of case.
        var isValid: Bool {
            for (i, s) in screens.enumerated() {
                guard s.frame.contains(s.visible), s.visible.width >= 500, s.visible.height >= 260,
                      !screens[(i + 1)...].contains(where: { WindowPlacementGeneratedTests.overlaps($0.frame, s.frame) }) else { return false }
            }
            return size.width >= 1 && size.height >= 1 && window.width >= 1 && window.height >= 1
        }

        /// The same case with a screen less, then with rounder numbers (edges, so that neighbours still touch).
        var smaller: [Case] {
            let fewer = screens.indices.dropFirst().map { i -> Case in
                var c = self
                c.screens.remove(at: i)
                return c
            }
            let rounder = [CGFloat(100), 10, 1].map { step -> Case in
                func n(_ v: CGFloat) -> CGFloat { (v / step).rounded() * step }
                func r(_ q: CGRect) -> CGRect {
                    CGRect(x: n(q.minX), y: n(q.minY), width: n(q.maxX) - n(q.minX), height: n(q.maxY) - n(q.minY))
                }
                return Case(screens: screens.map { Screen(frame: r($0.frame), visible: r($0.visible)) },
                            anchor: CGPoint(x: n(anchor.x), y: n(anchor.y)),
                            size: CGSize(width: n(size.width), height: n(size.height)), window: r(window), pick: pick)
            }
            return (fewer + rounder).filter { $0 != self && $0.isValid }
        }
    }

    nonisolated private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let r = a.intersection(b)
        return !r.isNull && r.width > 0 && r.height > 0
    }

    /// Case `n` alone: it does not depend on the cases before it.
    private static func make(_ n: Int) -> Case {
        var g = Random(state: seed &+ UInt64(n) &* 0xD134_2543_DE82_EF95)
        func size() -> CGSize {
            let odd = CGSize(width: g.half(640, 3000), height: g.half(400, 2000))
            let s = g.pick([CGSize(width: 640, height: 400), CGSize(width: 1280, height: 800), CGSize(width: 1440, height: 900),
                            CGSize(width: 1512, height: 982), CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920),
                            CGSize(width: 2560, height: 1440), odd])
            let more: CGFloat = g.below(4) == 0 ? 0.5 : 0
            return CGSize(width: s.width + more, height: s.height + more)
        }
        var frames = [CGRect(origin: .zero, size: size())]
        for _ in 0..<g.below(4) {
            for _ in 0..<8 {   // a place that is taken: another try, then a screen less
                let host = g.pick(frames), s = size()
                let alongX = host.minX + g.half(50 - s.width, host.width - 50)
                let alongY = host.minY + g.half(50 - s.height, host.height - 50)
                let at = g.pick([CGPoint(x: host.minX - s.width, y: alongY), CGPoint(x: host.maxX, y: alongY),
                                 CGPoint(x: alongX, y: host.minY - s.height), CGPoint(x: alongX, y: host.maxY)])
                let f = CGRect(origin: at, size: s)
                if !frames.contains(where: { overlaps($0, f) }) { frames.append(f); break }
            }
        }
        let screens = frames.map { f -> Screen in
            let bar = g.pick([CGFloat(0), 24, 25, 37, 38.5]), dock = g.pick([CGFloat(0), 4, 60.5, 80])
            var v = CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height - bar)
            switch g.below(4) {
            case 0: v.origin.y += dock; v.size.height -= dock
            case 1: v.origin.x += dock; v.size.width -= dock
            case 2: v.size.width -= dock
            default: v.size.height -= dock
            }
            return Screen(frame: f, visible: v)
        }
        let near = g.pick(screens), other = g.pick(screens).visible
        let anchor = CGPoint(x: g.around(near.frame.minX, near.frame.maxX), y: g.around(near.frame.minY, near.frame.maxY))
        let wanted = CGSize(width: g.length(near.visible.width), height: g.length(near.visible.height))
        let w = g.length(other.width), h = g.length(other.height)
        let window = CGRect(x: g.around(other.minX, other.maxX - w), y: g.around(other.minY, other.maxY - h), width: w, height: h)
        return Case(screens: screens, anchor: anchor, size: wanted, window: window, pick: g.below(10_000))
    }

    /// The first case `rule` finds a fault in, as the text of the failure; nil: none of them.
    private func firstFault(_ rule: (Case) -> String?) -> (text: String, smallest: Case)? {
        for n in 0..<Self.cases {
            let c = Self.make(n)
            guard let why = rule(c) else { continue }
            var s = c
            while let next = s.smaller.first(where: { rule($0) != nil }) { s = next }
            return ("seed \(Self.seed) case \(n): \(why)\n  the case: \(c)\n  smallest: \(rule(s) ?? "")\n  \(s)", s)
        }
        return nil
    }

    private func check(line: UInt = #line, _ rule: (Case) -> String?) {
        if let fault = firstFault(rule) { XCTFail(fault.text, line: line) }
    }

    // MARK: - The rules' words

    /// Finite, and no negative size (CGRect.width would hide the sign).
    private func sane(_ r: CGRect) -> Bool {
        [r.origin.x, r.origin.y, r.size.width, r.size.height].allSatisfy(\.isFinite) && r.size.width >= 0 && r.size.height >= 0
    }

    private func inside(_ r: CGRect, _ v: CGRect, inset: CGFloat = 0, rounding: CGFloat = 0) -> Bool {
        let e = Self.eps + rounding - inset
        return sane(r) && r.minX >= v.minX - e && r.maxX <= v.maxX + e && r.minY >= v.minY - e && r.maxY <= v.maxY + e
    }

    private func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < Self.eps && abs(a.minY - b.minY) < Self.eps
            && abs(a.size.width - b.size.width) < Self.eps && abs(a.size.height - b.size.height) < Self.eps
    }

    private func fits(_ s: CGSize, _ v: CGRect) -> Bool { s.width <= v.width && s.height <= v.height }

    /// The screen of a point as every caller takes it: the one it is on, else the main one.
    private func screen(_ c: Case, _ p: CGPoint) -> Screen {
        c.screens[PanelGeometry.screenIndex(for: p, frames: c.screens.map(\.frame)) ?? 0]
    }

    /// PanelGeometry's promise: inside the visible frame less the inset; a panel with no room for that is centred on it
    /// (testPanelLargerThanScreenCentersInsteadOfNonsense). So "the top left corner stays reachable" is NOT its promise
    /// for a panel larger than the screen; one that fits without the inset still lies inside, by being centred.
    private func panelFault(_ r: CGRect, _ v: CGRect) -> String? {
        func ok(_ lo: CGFloat, _ len: CGFloat, _ vlo: CGFloat, _ vlen: CGFloat) -> Bool {
            let inset = PanelGeometry.edgeInset
            guard len + 2 * inset <= vlen else { return abs(lo + len / 2 - vlo - vlen / 2) < Self.eps }
            return lo >= vlo + inset - Self.eps && lo + len <= vlo + vlen - inset + Self.eps
        }
        guard sane(r) else { return "not a frame: \(r)" }
        guard ok(r.minX, r.width, v.minX, v.width), ok(r.minY, r.height, v.minY, v.height) else { return "\(r) is not in \(v)" }
        return fits(r.size, v) && !inside(r, v) ? "\(r) fits but is not inside \(v)" : nil
    }

    // MARK: - The generator itself

    func testTheCasesHoldWhatTheRulesNeed() {
        let all = (0..<Self.cases).map { Self.make($0) }, again = (0..<Self.cases).map { Self.make($0) }
        XCTAssertTrue(all == again, "the same cases on every run")
        XCTAssertTrue(all.allSatisfy(\.isValid), "no two screens overlap and each keeps room for windows")
        XCTAssertEqual(Set(all.map(\.screens.count)), [1, 2, 3, 4])
        func expectSome(_ what: String, _ test: (Case) -> Bool) { XCTAssertGreaterThan(all.filter(test).count, 20, what) }
        expectSome("negative origins") { $0.screens.contains { $0.frame.minX < 0 } && $0.screens.contains { $0.frame.minY < 0 } }
        expectSome("a tiny screen") { $0.screens.contains { $0.frame.width < 641 && $0.frame.height < 401 } }
        expectSome("half points") { $0.screens.contains { $0.frame.width != $0.frame.width.rounded() } }
        expectSome("a window larger than every screen") { c in !c.screens.contains { self.fits(c.size, $0.visible) } }
        expectSome("an anchor on no screen") { c in !c.screens.contains { $0.frame.contains(c.anchor) } }
        expectSome("an anchor on an edge") { c in c.screens.contains { $0.frame.minX == c.anchor.x || $0.frame.maxY == c.anchor.y } }
    }

    func testAFaultIsReportedWithItsSeedCaseAndSmallestCase() throws {
        let fault = try XCTUnwrap(firstFault { $0.size.width > 300 ? "wide" : nil })
        XCTAssertTrue(fault.text.hasPrefix("seed 2897 case "), fault.text)
        XCTAssertEqual(fault.smallest.screens.count, 1)
        XCTAssertGreaterThan(fault.smallest.size.width, 300)
        XCTAssertEqual(fault.smallest.size.width, fault.smallest.size.width.rounded())
        XCTAssertTrue(firstFault { _ in nil } == nil)
    }

    // MARK: - Launcher, Clipboard History, windows opened in the middle

    func testAPointIsOnTheScreenThatHoldsIt() {
        check { c in
            let frames = c.screens.map(\.frame), p = c.anchor
            guard let i = PanelGeometry.screenIndex(for: p, frames: frames) else {
                return frames.contains { $0.insetBy(dx: 0.25, dy: 0.25).contains(p) } ? "the pointer's screen was not found" : nil
            }
            return p.x >= frames[i].minX && p.x <= frames[i].maxX && p.y >= frames[i].minY && p.y <= frames[i].maxY
                ? nil : "screen \(i) does not hold the pointer"
        }
    }

    /// The launcher and Clipboard History under the cursor (the default), with and without a remembered place.
    func testPanelsOpenOnThePointersScreen() {
        check { c in
            let s = screen(c, c.anchor)
            for saved in [nil, (x: c.window.minX, top: c.window.maxY)] as [(x: CGFloat, top: CGFloat)?] {
                for raise in [CGFloat(0), 0.1] {
                    @MainActor func place(_ saved: (x: CGFloat, top: CGFloat)?) -> CGRect {
                        CGRect(origin: PanelGeometry.followCursorOrigin(size: c.size, raiseFraction: raise, cursorFrame: s.frame,
                                                                        cursorVisible: s.visible, saved: saved), size: c.size)
                    }
                    let r = place(saved)
                    if let why = panelFault(r, s.visible) { return why }
                    // Only for a panel that fits: a larger one's corner may be off the screen, which reads as "not on this
                    // screen", and only a drag by the person is remembered, never this answer.
                    if fits(c.size, s.visible), !same(place((r.minX, r.maxY)), r) { return "\(r) moves when placed again" }
                }
            }
            return nil
        }
    }

    /// The launcher where it was last left (`.lastPosition`), found by the point one below its top centre.
    func testTheLauncherComesBackWhereItWasLeft() {
        check { c in
            let size = CGSize(width: RunnerPanel.runnerWidth, height: c.size.height)
            @MainActor func place(_ x: CGFloat, _ top: CGFloat) -> (CGRect, CGRect) {
                let v = screen(c, CGPoint(x: x + size.width / 2, y: top - 1)).visible
                return (CGRect(origin: PanelGeometry.clampedOrigin(CGPoint(x: x, y: top - size.height), size: size, in: v), size: size), v)
            }
            let (r, v) = place(c.anchor.x, c.anchor.y)
            if let why = panelFault(r, v) { return why }
            let left = CGRect(origin: CGPoint(x: c.anchor.x, y: c.anchor.y - size.height), size: size)
            if inside(left, v, inset: PanelGeometry.edgeInset + 2 * Self.eps), !same(left, r) { return "\(left) was fine and moved to \(r)" }
            return fits(size, v) && !same(place(r.minX, r.maxY).0, r) ? "\(r) moves when placed again" : nil
        }
    }

    /// Clipboard History beside the launcher (`.lastPosition`). Its place comes from the launcher's, never from its own,
    /// so there is no "placed again".
    func testTheClipboardOpensOnTheLaunchersScreen() {
        check { c in
            let width = RunnerPanel.runnerWidth
            let v = screen(c, CGPoint(x: c.anchor.x + width / 2, y: c.anchor.y - 1)).visible
            let o = PanelGeometry.runnerRelativeOrigin(size: c.size, runnerTopLeft: (c.anchor.x, c.anchor.y), runnerWidth: width,
                                                       screenVisible: v)
            return panelFault(CGRect(origin: o, size: c.size), v)
        }
    }

    /// NSWindow.centerOnScreen: the exact middle; an axis with no room keeps the left edge, or the title row.
    func testACentredWindowKeepsItsTitleRow() {
        check { c in
            for v in c.screens.map(\.visible) {
                let r = CGRect(origin: PanelGeometry.middleOrigin(size: c.size, in: v), size: c.size)
                guard sane(r) else { return "not a frame: \(r)" }
                guard abs(c.size.width <= v.width ? r.midX - v.midX : r.minX - v.minX) < Self.eps else { return "\(r) across \(v)" }
                guard abs(c.size.height <= v.height ? r.midY - v.midY : r.maxY - v.maxY) < Self.eps else { return "\(r) up \(v)" }
                if fits(c.size, v), !inside(r, v) { return "\(r) fits but is not inside \(v)" }
            }
            return nil
        }
    }

    func testAWindowTallerThanTheScreenOpensWithItsTitleRowOnIt() {
        // 480 on 400: the bottom hangs below, not the title row above
        XCTAssertEqual(PanelGeometry.middleOrigin(size: CGSize(width: 400, height: 480), in: CGRect(x: 0, y: 0, width: 600, height: 400)),
                       CGPoint(x: 100, y: -80))
        XCTAssertEqual(PanelGeometry.middleOrigin(size: CGSize(width: 700, height: 300), in: CGRect(x: 0, y: 0, width: 600, height: 400)),
                       CGPoint(x: 0, y: 50))
    }

    // MARK: - Layout palette

    /// The strip at the top of the screen. Its thumbnails have one size, so with more rows than the screen is high the
    /// lower ones hang off; the top row stays.
    func testThePaletteStaysOnItsScreen() {
        check { c in
            for v in c.screens.map(\.visible) {
                let count = 1 + c.pick % 40
                let (panel, thumbs) = LayoutPaletteWindow.stripGeometry(count: count, visible: v)
                guard sane(panel), panel.minX >= v.minX, panel.maxX <= v.maxX, abs(panel.maxY - (v.maxY - 8)) < Self.eps
                else { return "\(count) layouts: \(panel) in \(v)" }
                if panel.height + 8 <= v.height, !inside(panel, v) { return "\(count) layouts: \(panel) fits but is not inside \(v)" }
                let own = CGRect(origin: .zero, size: panel.size)
                guard thumbs.count == count, thumbs.allSatisfy({ inside($0, own) }) else { return "a thumbnail is outside the strip" }
                for (i, t) in thumbs.prefix(12).enumerated() where thumbs.prefix(12).dropFirst(i + 1).contains(where: { Self.overlaps($0, t) }) {
                    return "thumbnail \(i) lies over another"
                }
            }
            return nil
        }
    }

    // MARK: - X-ray card

    func testTheXrayCardStaysOnItsScreenAndOffTheDrawer() {
        check { c in
            let v = screen(c, c.anchor).visible, gap = XrayCardPanelPresenter.gap, w = c.window
            let anchor = CGRect(origin: c.anchor, size: CGSize(width: 20, height: 20))
            let third = CGSize(width: w.width / 3, height: w.height / 3)
            let left = CGRect(x: w.minX, y: w.minY, width: third.width, height: w.height)
            let right = CGRect(x: w.maxX - third.width, y: w.minY, width: third.width, height: w.height)
            let drawers: [(CGRect?, Edge?)] = [
                (nil, nil), (left, nil), (right, nil), (left, .leading), (right, .trailing),
                (CGRect(x: w.minX, y: w.minY, width: w.width, height: third.height), .bottom),
                (CGRect(x: w.minX, y: w.maxY - third.height, width: w.width, height: third.height), .top),
            ]
            for (drawer, edge) in drawers {
                let r = XrayCardPanelPresenter.frame(size: c.size, anchor: anchor, drawer: drawer, edge: edge, window: w, screen: v)
                guard inside(r, v, inset: gap) else { return "\(r) is not in \(v), drawer \(String(describing: drawer))" }
                guard abs(r.width - min(c.size.width, v.width - 2 * gap)) < Self.eps,
                      abs(r.height - min(c.size.height, v.height - 2 * gap)) < Self.eps else { return "\(r) has another size" }
                // room for the card between the drawer (or what it hangs on) and the screen's edge: it covers neither
                let room: Bool
                switch (drawer, edge) {
                case (nil, _): room = anchor.minY - gap - r.height >= v.minY + gap
                case (let d?, .bottom): room = d.maxY + gap + r.height <= v.maxY - gap
                case (let d?, .top): room = d.minY - gap - r.height >= v.minY + gap
                case (let d?, _): room = d.minX - gap - r.width >= v.minX + gap || d.maxX + gap + r.width <= v.maxX - gap
                }
                if room, Self.overlaps(r, drawer ?? anchor) { return "\(r) covers \(drawer ?? anchor) with room beside it" }
            }
            return nil
        }
    }

    // MARK: - Agents window and extension panels

    /// #2546: nil leaves the window alone, so "placed again" is nil too. For a window that must stay larger than the
    /// pointer's screen that is not promised: most of it may lie on the next screen.
    func testTheAgentsWindowMovesToThePointersScreen() {
        check { c in
            let target = PanelGeometry.screenIndex(for: c.anchor, frames: c.screens.map(\.frame))
            for minimum in [CGSize.zero, CGSize(width: 760, height: 480)] {
                @MainActor func place(_ f: CGRect) -> CGRect? {
                    AgentsWindow.frameOnPointerScreen(f, screens: c.screens, pointer: c.anchor, minimum: minimum)
                }
                guard let r = place(c.window) else {
                    if let target, AgentsWindow.screenIndex(of: c.window, in: c.screens) != target { return "left on another screen" }
                    continue
                }
                guard let target, sane(r) else { return "\(r) with the pointer on \(String(describing: target))" }
                let v = c.screens[target].visible
                guard r.width <= v.width ? r.minX >= v.minX - Self.eps && r.maxX <= v.maxX + Self.eps : abs(r.minX - v.minX) < Self.eps
                else { return "\(r) across \(v)" }
                guard r.height <= v.height ? r.minY >= v.minY - Self.eps && r.maxY <= v.maxY + Self.eps : abs(r.maxY - v.maxY) < Self.eps
                else { return "\(r) up \(v)" }
                guard r.width >= minimum.width, r.height >= minimum.height else { return "\(r) is under the minimum" }
                if fits(r.size, v), let again = place(r) { return "\(r) moves to \(again) when placed again" }
            }
            return nil
        }
    }

    /// A panel the person left partly off a screen stays there (its promise is "still on some screen", not "inside"), as
    /// long as its title row can be reached. Its centre is rounded to whole points: half a point over is not a fault.
    func testAnExtensionPanelKeepsItsTitleRowOnAScreen() {
        check { c in
            let active = screen(c, c.anchor).visible, screens = c.screens.map(\.visible)
            for anchor in [ExtensionPanelAnchor.top, .center] {
                for saved in [nil, c.window] {
                    @MainActor func place(_ saved: CGRect?) -> CGRect {
                        ExtensionPanelGeometry.frame(size: c.size, anchor: anchor, saved: saved, active: active, screens: screens)
                    }
                    let r = place(saved)
                    guard sane(r), r.width >= 320, r.height >= 240, fits(r.size, active) else { return "\(r) has a wrong size" }
                    if anchor == .top, abs(r.maxY - active.maxY) > Self.eps { return "\(r) is not at the top of \(active)" }
                    if anchor == .top || saved == nil, !inside(r, active, rounding: 0.5) { return "\(r) is not in \(active)" }
                    let title = CGRect(x: r.minX, y: r.maxY - 28, width: r.width, height: 28)
                    guard screens.contains(where: { Self.overlaps($0, title) }) else { return "the title row of \(r) is on no screen" }
                    if anchor == .center, let saved, saved.size == r.size, screens.contains(where: { $0.contains(saved) }), r != saved {
                        return "\(saved) was fine and moved to \(r)"
                    }
                    if !same(place(r), r) { return "\(r) moves when placed again" }
                }
            }
            return nil
        }
    }

    func testAnExtensionPanelWhoseTitleRowIsGoneComesBackToTheMiddle() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        func place(_ saved: CGRect) -> CGRect {
            ExtensionPanelGeometry.frame(size: saved.size, anchor: .center, saved: saved, active: screen, screens: [screen])
        }
        // left on a taller screen that is gone: only its lower edge would show
        XCTAssertEqual(place(CGRect(x: 100, y: 800, width: 900, height: 600)), CGRect(x: 270, y: 138, width: 900, height: 600))
        // left on a wider one: cut to this screen's width it would lie wholly to the left of it
        XCTAssertEqual(place(CGRect(x: -2000, y: 100, width: 2500, height: 600)), CGRect(x: 0, y: 138, width: 1440, height: 600))
        // partly over the side, its title row in reach: where it was
        let over = CGRect(x: -400, y: 100, width: 900, height: 600)
        XCTAssertEqual(place(over), over)
    }

    // MARK: - Snapping (the calculations only, in the Accessibility space: y down from the primary's top)

    private static let actions: [WindowAction] = [
        .leftHalf, .rightHalf, .topHalf, .bottomHalf, .maximize, .center,
        .topLeftQuarter, .topRightQuarter, .bottomLeftQuarter, .bottomRightQuarter,
    ]

    func testTheTwoCoordinateSystemsConvertBothWays() {
        check { c in
            let h = c.screens[0].frame.height
            @MainActor func flip(_ r: CGRect) -> CGRect { WindowManager.toAX(r, primaryHeight: h) }
            guard flip(c.screens[0].frame).origin == .zero else { return "the primary does not start at zero" }
            for r in c.screens.flatMap({ [$0.frame, $0.visible] }) + [c.window] {
                guard same(flip(flip(r)), r), abs(flip(r).minY - (h - r.maxY)) < Self.eps else { return "\(r) became \(flip(flip(r)))" }
            }
            return c.screens.allSatisfy { inside(flip($0.visible), flip($0.frame)) } ? nil : "a visible frame left its screen"
        }
    }

    func testASnappedWindowIsInsideItsScreen() {
        check { c in
            for s in c.screens {
                let v = WindowManager.toAX(s.visible, primaryHeight: c.screens[0].frame.height)
                for action in Self.actions {
                    for fraction in [CGFloat(0.5), 0.25] {
                        @MainActor func place(_ now: CGRect) -> CGRect {
                            WindowManager.targetFrame(for: action, visible: v, current: now, fraction: fraction)
                        }
                        let r = place(c.window)
                        guard inside(r, v) else { return "\(action): \(r) is not in \(v)" }
                        guard same(place(r), r) else { return "\(action): \(r) moves when placed again" }
                    }
                }
            }
            return nil
        }
    }

    func testAWindowDraggedToAnEdgeSnapsOnThatScreen() {
        check { c in
            let h = c.screens[0].frame.height, p = CGPoint(x: c.anchor.x, y: h - c.anchor.y)
            // as WindowManager.screenContaining: on no screen, no snap
            guard let on = c.screens.first(where: { WindowManager.toAX($0.frame, primaryHeight: h).contains(p) }) else { return nil }
            let s = WindowManager.toAX(on.frame, primaryHeight: h)
            let zone = SnapZone.at(cursorAX: p, screenAX: s, edgeMargin: 8, cornerSize: 70)
            let near = min(p.x - s.minX, s.maxX - p.x, p.y - s.minY, s.maxY - p.y) <= 8
            guard (zone != nil) == near else { return "\(String(describing: zone)) for the cursor at \(p) of \(s)" }
            guard let zone else { return nil }
            let target = WindowManager.targetFrame(for: zone.action, visible: WindowManager.toAX(on.visible, primaryHeight: h), current: .zero)
            let shown = WindowManager.toAX(target, primaryHeight: h)
            return inside(shown, on.visible) ? nil : "\(zone): the preview \(shown) is not in \(on.visible)"
        }
    }

    /// Layout zones and Quick Positions. Zones land on whole points, so on a screen that starts at a half point one may
    /// begin half a point before it; it never ends past the screen's far edges.
    func testALayoutZoneIsInsideItsScreen() {
        check { c in
            let columns = 1 + c.pick % 4, rows = 1 + c.pick / 4 % 3
            var zones = [CGRect(x: 0.45, y: 0, width: 0.02, height: 1)]
            for i in 0..<columns * rows {
                zones.append(CGRect(x: CGFloat(i % columns) / CGFloat(columns), y: CGFloat(i / columns) / CGFloat(rows),
                                    width: 1 / CGFloat(columns), height: 1 / CGFloat(rows)))
            }
            for s in c.screens {
                let v = WindowManager.toAX(s.visible, primaryHeight: c.screens[0].frame.height)
                for gap in [CGFloat(0), 1, 8, 40] {
                    for zone in zones {
                        let r = WindowManager.targetFrame(zone: zone, visible: v, gap: gap)
                        guard inside(r, v, rounding: 0.5), r.maxX <= v.maxX + Self.eps, r.maxY <= v.maxY + Self.eps,
                              r.size.width >= 1, r.size.height >= 1 else { return "zone \(zone) gap \(gap): \(r) is not in \(v)" }
                        // Quick Positions: the window keeps its size; one larger than the screen keeps its top left corner
                        let o = WindowManager.moveOnlyOrigin(zoneOrigin: r.origin, size: c.size, visible: v)
                        guard c.size.width <= v.width ? o.x >= v.minX && o.x + c.size.width <= v.maxX + Self.eps : o.x == v.minX,
                              c.size.height <= v.height ? o.y >= v.minY && o.y + c.size.height <= v.maxY + Self.eps : o.y == v.minY
                        else { return "zone \(zone) gap \(gap): moved to \(o), not in \(v)" }
                        guard WindowManager.moveOnlyOrigin(zoneOrigin: o, size: c.size, visible: v) == o else { return "\(o) moves again" }
                    }
                }
            }
            return nil
        }
    }

    func testAZoneWithNoGapEndsAtTheScreensEdgeOnAnOddSize() {
        // 875 points under a 25 point menu bar: the lower half began at 463 and was 438 high, a point past 900
        let v = CGRect(x: 0, y: 25, width: 1441, height: 875)
        XCTAssertEqual(WindowManager.targetFrame(zone: CGRect(x: 0, y: 0.5, width: 1, height: 0.5), visible: v, gap: 0),
                       CGRect(x: 0, y: 463, width: 1441, height: 437))
        XCTAssertEqual(WindowManager.targetFrame(zone: CGRect(x: 0.5, y: 0, width: 0.5, height: 1), visible: v, gap: 0),
                       CGRect(x: 721, y: 25, width: 720, height: 875))
    }
}
