import AppKit
import XCTest
@testable import ProsperApp

/// #2546: the Agent Sessions window opens on the screen under the pointer, not the one it was last on; "Reopen on the
/// screen it was last on" (off by default) keeps the old way. Offscreen only: the frame math runs over injected screen
/// frames and an injected pointer (no NSScreen or NSEvent is read), and show() runs with every on-screen effect behind
/// AgentsWindow's seams (built, never shown, ordered or made key). The setting lives in Preferences.defaults, the private
/// in-memory test store; every row that sets it puts it back.
@MainActor
final class AgentWindowPointerScreenTests: XCTestCase {
    typealias Screen = AgentsWindow.ScreenFrames

    /// The main display, 1920x1080, a 25 pt menu bar on top.
    static let main = Screen(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), visible: CGRect(x: 0, y: 0, width: 1920, height: 1055))
    /// A larger display to the right, the Dock along its bottom (visibleFrame starts 60 pt up).
    static let right = Screen(frame: CGRect(x: 1920, y: 0, width: 2560, height: 1440),
                              visible: CGRect(x: 1920, y: 60, width: 2560, height: 1355))
    /// A smaller display to the left: a negative origin.
    static let left = Screen(frame: CGRect(x: -1440, y: 0, width: 1440, height: 900), visible: CGRect(x: -1440, y: 0, width: 1440, height: 875))
    /// A display above the main one.
    static let above = Screen(frame: CGRect(x: 0, y: 1080, width: 1920, height: 1080), visible: CGRect(x: 0, y: 1080, width: 1920, height: 1080))

    static let key = "agentWindowKeepsLastScreen"

    private func assertRect(_ r: CGRect?, _ want: CGRect, _ msg: String = "", line: UInt = #line) {
        guard let r else { return XCTFail("no move; wanted \(want) \(msg)", line: line) }
        for (a, b, n) in [(r.minX, want.minX, "x"), (r.minY, want.minY, "y"), (r.width, want.width, "w"), (r.height, want.height, "h")] {
            XCTAssertEqual(a, b, accuracy: 0.001, "\(n): got \(r), wanted \(want) \(msg)", line: line)
        }
    }

    // MARK: - The frame math

    func testPointerOnAnotherScreenMovesTheWindowKeepingItsPlace() {
        let screens = [Self.main, Self.right]
        // Centred across, flush to the bottom of main's visibleFrame (room 920 x 375): centred and flush on the right one.
        assertRect(AgentsWindow.frameOnPointerScreen(CGRect(x: 460, y: 0, width: 1000, height: 680), screens: screens,
                                                     pointer: NSPoint(x: 2500, y: 700)),
                   CGRect(x: 1920 + 780, y: 60, width: 1000, height: 680))
        // A quarter across and a fifth up: the same fractions of the right screen's room (1560 x 675).
        assertRect(AgentsWindow.frameOnPointerScreen(CGRect(x: 230, y: 75, width: 1000, height: 680), screens: screens,
                                                     pointer: NSPoint(x: 2500, y: 700)),
                   CGRect(x: 1920 + 390, y: 60 + 135, width: 1000, height: 680))
        // And back: from the right screen to main.
        assertRect(AgentsWindow.frameOnPointerScreen(CGRect(x: 1920 + 390, y: 60 + 135, width: 1000, height: 680), screens: screens,
                                                     pointer: NSPoint(x: 10, y: 10)),
                   CGRect(x: 230, y: 75, width: 1000, height: 680))
    }

    func testThreeScreensNegativeOriginAndAScreenAbove() {
        let screens = [Self.main, Self.left, Self.above]
        let win = CGRect(x: 460, y: 375, width: 1000, height: 680)   // centred across, flush to main's top under the menu bar
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: -700, y: 400)),
                   CGRect(x: -1440 + 220, y: 195, width: 1000, height: 680), "to the left screen (room 440 x 195)")
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: 500, y: 1500)),
                   CGRect(x: 460, y: 1080 + 400, width: 1000, height: 680), "to the screen above (room 920 x 400)")
        // From the left screen up: the window is found on its negative-origin screen.
        assertRect(AgentsWindow.frameOnPointerScreen(CGRect(x: -1440, y: 0, width: 1000, height: 680), screens: screens,
                                                     pointer: NSPoint(x: 500, y: 1500)),
                   CGRect(x: 0, y: 1080, width: 1000, height: 680), "bottom-left corner to bottom-left corner")
    }

    func testAlreadyOnThePointersScreenStaysPut() {
        let screens = [Self.main, Self.right, Self.left]
        XCTAssertTrue(AgentsWindow.frameOnPointerScreen(CGRect(x: 100, y: 100, width: 1000, height: 680), screens: screens,
                                                        pointer: NSPoint(x: 1800, y: 1000)) == nil)
        XCTAssertTrue(AgentsWindow.frameOnPointerScreen(CGRect(x: -1300, y: 50, width: 800, height: 600), screens: screens,
                                                        pointer: NSPoint(x: -10, y: 10)) == nil, "negative origin, same screen")
        // Straddling main and right, most of it on right: its screen is right, so a pointer there leaves it.
        let straddle = CGRect(x: 1700, y: 100, width: 1000, height: 680)
        XCTAssertEqual(AgentsWindow.screenIndex(of: straddle, in: screens), 1)
        XCTAssertTrue(AgentsWindow.frameOnPointerScreen(straddle, screens: screens, pointer: NSPoint(x: 3000, y: 700)) == nil)
        XCTAssertNotNil(AgentsWindow.frameOnPointerScreen(straddle, screens: screens, pointer: NSPoint(x: 500, y: 500)),
                        "the pointer on main moves it there")
    }

    func testAnOversizeWindowIsClampedToTheTargetsVisibleFrame() {
        let screens = [Self.main, Self.right]
        let big = CGRect(x: 1920 + 50, y: 100, width: 2400, height: 1300)
        assertRect(AgentsWindow.frameOnPointerScreen(big, screens: screens, pointer: NSPoint(x: 500, y: 500)),
                   Self.main.visible, "the whole of main's visibleFrame, never past it")
        // One axis only: a wide window keeps its height and its place up the screen.
        let wide = CGRect(x: 1920, y: 60 + 675 / 3, width: 2560, height: 680)
        assertRect(AgentsWindow.frameOnPointerScreen(wide, screens: screens, pointer: NSPoint(x: 500, y: 500)),
                   CGRect(x: 0, y: 125, width: 1920, height: 680))
    }

    func testTheMenuBarAndDockAreRespected() {
        let screens = [Self.main, Self.right]
        // Flush to the top of the right screen's visibleFrame: on main it sits under the menu bar, not under the screen top.
        let top = CGRect(x: 1920, y: 1415 - 680, width: 1000, height: 680)
        let moved = AgentsWindow.frameOnPointerScreen(top, screens: screens, pointer: NSPoint(x: 500, y: 500))
        XCTAssertEqual(moved?.maxY ?? 0, 1055, accuracy: 0.001)
        // Flush to main's bottom: on the right screen it sits on the Dock's edge, not under it.
        let bottom = CGRect(x: 0, y: 0, width: 1000, height: 680)
        XCTAssertEqual(AgentsWindow.frameOnPointerScreen(bottom, screens: screens, pointer: NSPoint(x: 3000, y: 500))?.minY ?? 0, 60, accuracy: 0.001)
    }

    func testEveryMovedFrameLiesInsideTheTargetsVisibleFrame() {
        let screens = [Self.main, Self.right, Self.left, Self.above]
        let pointers = [NSPoint(x: 500, y: 500), NSPoint(x: 3000, y: 700), NSPoint(x: -700, y: 400), NSPoint(x: 500, y: 1500)]
        let frames = [CGRect(x: -50, y: -40, width: 1000, height: 680), CGRect(x: 1500, y: 900, width: 900, height: 700),
                      CGRect(x: 1920, y: 0, width: 2560, height: 1440), CGRect(x: -1440, y: 600, width: 700, height: 500),
                      CGRect(x: 100, y: 1900, width: 1200, height: 900), CGRect(x: 9000, y: 9000, width: 1000, height: 680)]
        var moves = 0
        for p in pointers {
            let target = screens.first { $0.frame.contains(p) }?.visible ?? .null
            for f in frames {
                guard let r = AgentsWindow.frameOnPointerScreen(f, screens: screens, pointer: p) else { continue }
                moves += 1
                XCTAssertTrue(target.insetBy(dx: -0.001, dy: -0.001).contains(r), "\(f) to \(p) gave \(r), outside \(target)")
            }
        }
        XCTAssertGreaterThan(moves, 12)
    }

    func testOffEveryScreenCentresAndNoScreenUnderThePointerLeavesIt() {
        let screens = [Self.main, Self.right]
        assertRect(AgentsWindow.frameOnPointerScreen(CGRect(x: 9000, y: 9000, width: 1000, height: 680), screens: screens,
                                                     pointer: NSPoint(x: 500, y: 500)),
                   CGRect(x: 460, y: 187.5, width: 1000, height: 680), "a window off every screen centres on the pointer's")
        XCTAssertTrue(AgentsWindow.frameOnPointerScreen(CGRect(x: 100, y: 100, width: 1000, height: 680), screens: screens,
                                                        pointer: NSPoint(x: 1000, y: 1300)) == nil, "the dead space above main")
        XCTAssertTrue(AgentsWindow.frameOnPointerScreen(CGRect(x: 100, y: 100, width: 1000, height: 680), screens: [],
                                                        pointer: NSPoint(x: 0, y: 0)) == nil)
    }

    // MARK: - #2547: the window's minimum

    func testAMinimumLargerThanTheTargetKeepsItAndPinsToTheTopLeft() {
        let small = Screen(frame: CGRect(x: 2000, y: 0, width: 700, height: 500), visible: CGRect(x: 2000, y: 0, width: 700, height: 475))
        let screens = [Self.main, small]
        let win = CGRect(x: 460, y: 200, width: 1000, height: 680)
        // Without a minimum: clamped to the whole visibleFrame, as before.
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: 2300, y: 300)),
                   small.visible, "no minimum: the target's visibleFrame")
        // Minimum 800 x 520 beats the room (700 x 475): kept, the top-left corner on the visibleFrame's top-left.
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: 2300, y: 300),
                                                     minimum: CGSize(width: 800, height: 520)),
                   CGRect(x: 2000, y: 475 - 520, width: 800, height: 520), "the minimum, pinned top-left")
        // One axis only: the width fits (floor below the room), the height does not.
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: 2300, y: 300),
                                                     minimum: CGSize(width: 400, height: 520)),
                   CGRect(x: 2000, y: 475 - 520, width: 700, height: 520), "width clamped, height at its minimum")
        // A minimum the room holds changes nothing.
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: 2300, y: 300),
                                                     minimum: CGSize(width: 300, height: 300)),
                   small.visible, "a minimum under the room")
    }

    func testTheMinimumFloorsASmallWindowToo() {
        let screens = [Self.main, Self.right]
        let win = CGRect(x: 100, y: 100, width: 300, height: 200)
        assertRect(AgentsWindow.frameOnPointerScreen(win, screens: screens, pointer: NSPoint(x: 2500, y: 700),
                                                     minimum: CGSize(width: 500, height: 420)).map { CGRect(origin: .zero, size: $0.size) },
                   CGRect(x: 0, y: 0, width: 500, height: 420), "never smaller than the minimum")
    }

    func testThePointerOnTheTopPixelRowMovesTheWindowThere() {
        let win = CGRect(x: 100, y: 100, width: 1000, height: 680)
        // Nothing above: y == 1440 is the right screen's top row.
        XCTAssertNotNil(AgentsWindow.frameOnPointerScreen(win, screens: [Self.main, Self.right], pointer: NSPoint(x: 2500, y: 1440)))
        // A screen above main: y == 1080 is main's top row, the window (on main) stays; y == 2160 is the upper's.
        XCTAssertTrue(AgentsWindow.frameOnPointerScreen(win, screens: [Self.main, Self.above], pointer: NSPoint(x: 500, y: 1080)) == nil)
        XCTAssertNotNil(AgentsWindow.frameOnPointerScreen(win, screens: [Self.main, Self.above], pointer: NSPoint(x: 500, y: 2160)))
    }

    // MARK: - The setting

    func testTheSettingIsOffWhenUnsetAndRoundTrips() {
        let d = Preferences.defaults, saved = d.object(forKey: Self.key)
        defer { if let saved { d.set(saved, forKey: Self.key) } else { d.removeObject(forKey: Self.key) } }
        d.removeObject(forKey: Self.key)
        XCTAssertFalse(Preferences.agentWindowKeepsLastScreen)
        Preferences.agentWindowKeepsLastScreen = true
        XCTAssertEqual(d.object(forKey: Self.key) as? Bool, true)
        XCTAssertTrue(Preferences.agentWindowKeepsLastScreen)
        Preferences.agentWindowKeepsLastScreen = false
        XCTAssertFalse(Preferences.agentWindowKeepsLastScreen)
        XCTAssertEqual(AgentSessionsSection.lastScreenLabel, "Reopen on the screen it was last on")
    }

    func testTheLiveScreenReadIsOffUnderTests() {
        XCTAssertTrue(AgentsWindow().pointerScreens() == nil, "no real pointer or screen is read under XCTest")
    }

    // MARK: - show() wiring

    /// A window on main, 1000x680 at (460, 0): centred across and flush to main's bottom.
    static let onMain = CGRect(x: 460, y: 0, width: 1000, height: 680)
    /// Where `onMain` lands with the pointer on the right screen.
    static let onRight = CGRect(x: 1920 + 780, y: 60, width: 1000, height: 680)

    /// An AgentsWindow whose island, build, present and dismiss are fakes, the screens main and right, the pointer
    /// `pointer()`; the built windows land in `built`. Torn down (window closed, grace fired) and the setting put back after.
    private func fakeOwner(pointer: @escaping () -> NSPoint, shown: @escaping (NSWindow) -> Bool = { _ in false },
                           contentMinimum: NSSize = .zero)
        -> (AgentsWindow, Box) {
        nonisolated(unsafe) let saved = Preferences.defaults.object(forKey: Self.key)
        let w = AgentsWindow(), box = Box()
        let c = AgentIslandController()
        c.io = AgentWindowInteractionTests.FormSim(.plain("")).io
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        c.autoAllowOn = { false }
        c.after = { _, _ in }
        c.onSessions = { _ in }
        w.island = { c }
        w.present = { _ in box.presents += 1 }
        w.presentQuietly = { _ in box.quiet += 1 }
        w.dismissed = { _ in }
        w.onScreen = shown
        w.pointerScreens = { (pointer(), [Self.main, Self.right]) }
        w.build = { m in
            let win = AgentsNSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                                     backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.model = m
            win.minimum = contentMinimum   // #2548: the window's content minimum (zero by default)
            win.setFrame(Self.onMain, display: false)   // the autosave restore's stand-in
            box.built.append(win)
            return win
        }
        addTeardownBlock { @MainActor in
            w.window?.close()
            w.grace?.fire()
            let d = Preferences.defaults
            if let saved { d.set(saved, forKey: Self.key) } else { d.removeObject(forKey: Self.key) }
        }
        return (w, box)
    }

    @MainActor final class Box { var built: [NSWindow] = []; var presents = 0; var quiet = 0 }

    func testAFreshOpenWithTheSettingOffMovesToThePointersScreen() throws {
        Preferences.defaults.removeObject(forKey: Self.key)
        let (w, box) = fakeOwner(pointer: { NSPoint(x: 2500, y: 700) })
        w.show()
        let win = try XCTUnwrap(box.built.last)
        assertRect(win.frame, Self.onRight)
        XCTAssertEqual(box.presents, 1)
    }

    func testTheSettingOnKeepsTheLastScreen() throws {
        let (w, box) = fakeOwner(pointer: { NSPoint(x: 2500, y: 700) })
        Preferences.agentWindowKeepsLastScreen = true
        w.show()
        let win = try XCTUnwrap(box.built.last)
        assertRect(win.frame, Self.onMain, "today's path: the restored frame as it is")
        win.close()   // kept hidden under the grace
        w.show()
        XCTAssertTrue(w.window === win)
        assertRect(win.frame, Self.onMain, "a kept window comes back where it was")
        XCTAssertEqual(box.built.count, 1)
    }

    func testAKeptHiddenWindowMovesAndAVisibleOneDoesNot() throws {
        Preferences.defaults.removeObject(forKey: Self.key)
        var pointer = NSPoint(x: 500, y: 500), shown = false
        let (w, box) = fakeOwner(pointer: { pointer }, shown: { _ in shown })
        w.show()
        let win = try XCTUnwrap(box.built.last)
        assertRect(win.frame, Self.onMain, "already on the pointer's screen: unchanged")
        // On screen (the hotkey's focus path): the pointer elsewhere does not move it.
        shown = true
        pointer = NSPoint(x: 2500, y: 700)
        w.show()
        assertRect(win.frame, Self.onMain, "a visible window never jumps")
        // Closed: kept hidden under the #1784 grace; the next open follows the pointer, the same window.
        shown = false
        win.close()
        XCTAssertNotNil(w.grace)
        w.show()
        XCTAssertTrue(w.window === win)
        assertRect(win.frame, Self.onRight)
        XCTAssertEqual(box.built.count, 1)
    }

    func testAnAgentsQuietShowFollowsThePointerToo() throws {
        Preferences.defaults.removeObject(forKey: Self.key)
        let (w, box) = fakeOwner(pointer: { NSPoint(x: 2500, y: 700) })
        w.show(quietly: true)
        let win = try XCTUnwrap(box.built.last)
        assertRect(win.frame, Self.onRight)
        XCTAssertEqual(box.quiet, 1)
        XCTAssertEqual(box.presents, 0)
    }

    /// Minimized and full screen are not reached offscreen (a never-shown window can be neither); see the report.
    func testNoScreenReadLeavesTheWindow() throws {
        Preferences.defaults.removeObject(forKey: Self.key)
        let (w, box) = fakeOwner(pointer: { NSPoint(x: 2500, y: 700) })
        w.pointerScreens = { nil }
        w.show()
        let win = try XCTUnwrap(box.built.last)
        assertRect(win.frame, Self.onMain, "no screen read: no move")
    }

    /// #2548 (QA q1479 n1 on #2547): followPointer hands frameOnPointerScreen the window's own minimum (its content
    /// minimum as a frame size), so a target smaller than the minimum cannot shrink the window under it.
    func testFollowPointerPassesTheWindowMinimumToTheFrameMath() throws {
        Preferences.defaults.removeObject(forKey: Self.key)
        let small = Screen(frame: CGRect(x: 2000, y: 0, width: 700, height: 500), visible: CGRect(x: 2000, y: 0, width: 700, height: 475))
        let content = NSSize(width: 800, height: 520)   // larger than the small screen's room on both axes
        let (w, box) = fakeOwner(pointer: { NSPoint(x: 2300, y: 300) }, contentMinimum: content)
        w.pointerScreens = { (NSPoint(x: 2300, y: 300), [Self.main, small]) }   // the window is on main, the pointer on small
        w.show()
        let win = try XCTUnwrap(box.built.last)
        XCTAssertEqual(win.contentMinSize, content, "the window carries the content minimum")
        let floor = win.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        XCTAssertGreaterThanOrEqual(floor.width, 800)
        XCTAssertGreaterThanOrEqual(floor.height, 520)
        XCTAssertGreaterThanOrEqual(win.frame.width, floor.width, "not narrower than the minimum: \(win.frame)")
        XCTAssertGreaterThanOrEqual(win.frame.height, floor.height, "not shorter than the minimum: \(win.frame)")
        XCTAssertEqual(win.frame.minX, small.visible.minX, accuracy: 0.001, "pinned to the visibleFrame's left")
        XCTAssertEqual(win.frame.maxY, small.visible.maxY, accuracy: 0.001, "pinned to the visibleFrame's top")
    }
}
