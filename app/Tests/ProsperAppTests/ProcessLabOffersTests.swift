import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProtectedPrograms
@testable import StatsCore

/// #3511: a program with the tick is offered once it runs. Made-up programs, Dock and tool; nothing of this Mac is watched.
@MainActor
final class ProcessLabOffersTests: XCTestCase {
    private static let shopPath = "/Applications/Shop.app/Contents/MacOS/Shop", writerPath = "/Applications/Writer.app/Contents/MacOS/Writer"
    private static let shop = ProcessLabRecent(path: shopPath, bundleID: "com.example.shop", isOffered: true), writer = ProcessLabRecent(path: writerPath, bundleID: nil, isOffered: true)
    private func shop(_ pid: Int32 = 412, start: Int = 10) -> ProcessLabSeen { labSeen(pid, "Shop", path: Self.shopPath, start: start) }
    private func writer(_ pid: Int32 = 977, start: Int = 10) -> ProcessLabSeen { labSeen(pid, "Writer", path: Self.writerPath, start: start) }

    private struct Lab {
        let rig: LabSessionRig, mac: LabMac, hands: LabRig.Hands, picker: ProcessLabPicker, model: ProcessLabModel
        /// `LabRig` holds them.
        let keeper: LabRig
        @MainActor var offers: ProcessLabOffers { picker.offers }
        @MainActor var offered: ProcessIdentity? { offers.offer?.id }
        @MainActor func come(_ one: ProcessLabSeen, _ dock: String?) {
            if let dock { hands.apps[one.id.pid] = dock }
            mac.start(one)
            hands.appsChanged()
        }
        @MainActor func go(_ pid: Int32) {
            mac.end(pid)
            hands.apps[pid] = nil
            hands.ended(pid)
        }
        /// Nobody listens to the Dock or to an end, and no list is read at a start.
        @MainActor func isAsleep() async -> Bool {
            await rig.settle()
            return hands.dock.isEmpty && hands.ends.isEmpty && offers.offer == nil
        }
    }
    private func lab(_ programs: [ProcessLabSeen] = [], apps: [Int32: String] = [:], _ recents: [ProcessLabRecent], isVisible: Bool = true) -> Lab {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), picker = LabRig(programs, apps: apps, recents: recents)
        let model = ProcessLabModel(session: rig.session, picker: picker.picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")),
                                    icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        model.isVisible = isVisible
        addTeardownBlock { @MainActor in model.close() }
        return Lab(rig: rig, mac: picker.mac, hands: picker.hands, picker: picker.picker, model: model, keeper: picker)
    }

    // MARK: kept with the recent programs

    func testTheTickIsKeptAndOldDataHasNone() {
        let defaults = scratchDefaults("3511"), store = ProcessLabRecents(in: defaults, key: "lab")
        defaults.set([["path": "/opt/a", "bundleID": "com.example.a"], ["path": "/opt/b", "isOffered": "x"]] as [Any], forKey: "lab")
        XCTAssertEqual(store.load(), [ProcessLabRecent(path: "/opt/a", bundleID: "com.example.a"), ProcessLabRecent(path: "/opt/b", bundleID: nil)])
        let two = [Self.shop, ProcessLabRecent(path: "/opt/b", bundleID: nil)]
        store.save(two)
        XCTAssertEqual(store.load(), two)
    }

    func testOneWithTheTickIsPushedOutLast() {
        func open(_ path: String, _ all: [ProcessLabRecent]) -> [ProcessLabRecent] {
            ProcessLabRecent.adding(ProcessLabChoice(id: labID(7), path: path, bundleID: nil, name: "tool"), to: all)
        }
        var all = [ProcessLabRecent(path: "/opt/0", bundleID: nil, isOffered: true)]
        for n in 1..<14 { all = open("/opt/\(n)", all) }
        XCTAssertEqual(all.map(\.path), (5..<14).reversed().map { "/opt/\($0)" } + ["/opt/0"])
        XCTAssertEqual(all.filter(\.isOffered).map(\.path), ["/opt/0"])
        all = open("/opt/0", all)
        XCTAssertEqual(all.first, ProcessLabRecent(path: "/opt/0", bundleID: nil, isOffered: true), "opened again, it keeps the tick")
        XCTAssertEqual(all.count, 10)
        let full = (0..<10).map { ProcessLabRecent(path: "/opt/t\($0)", bundleID: nil, isOffered: true) }
        XCTAssertEqual(open("/opt/new", full), full, "only the new one has none")
    }

    func testTheMenuHasTheTickOfAProgramOpenedBefore() async throws {
        let recents = [ProcessLabRecent(path: Self.shopPath, bundleID: "com.example.shop"), ProcessLabRecent(path: "/opt/server", bundleID: nil)]
        let s = lab([shop(), writer(), labSeen(50, "server", path: "/opt/server")], apps: [412: "Shop", 977: "Writer"], recents)
        s.model.open(.picker)
        await eventually("the list is there") { s.picker.rows.count == 3 }
        await s.keeper.settle()
        let table = ProcessLabTable(s.picker)
        table.update()
        func item(_ pid: Int32) throws -> ProcessMenuItem? {
            let menu = try XCTUnwrap(table.menu(row: XCTUnwrap(s.picker.rows.firstIndex { $0.id.pid == pid })))
            XCTAssertEqual(menu.items.first?.title, "Open")
            XCTAssertEqual(menu.items.last?.title, "Copy")
            return menu.items.first { $0.title == "Offer It When It Starts" } as? ProcessMenuItem
        }
        XCTAssertTrue(try item(977) == nil, "never opened here")
        XCTAssertEqual(try item(412)?.state, .off)
        XCTAssertEqual(try item(412)?.toolTip?.contains("Dock"), false)
        for pid in [Int32(412), 50] { XCTAssertEqual(try item(pid)?.toolTip?.contains("While the window of Process Lab can be seen and no program is open in it"), true, "#3529") }
        XCTAssertEqual(try item(50)?.toolTip?.contains("no Dock icon: it is found only while this list is open"), true)
        try item(412)?.press()
        XCTAssertEqual(try item(412)?.state, .on)
        XCTAssertEqual(s.hands.kept.map(\.isOffered), [true, false])
        await eventually("it runs already") { s.offered == labID(412) }
        try item(412)?.press()
        XCTAssertEqual(try item(412)?.state, .off)
        XCTAssertEqual(s.hands.kept, recents)
        XCTAssertTrue(s.offers.offer == nil)
        XCTAssertEqual(s.hands.picked, [])
    }

    // MARK: what is offered

    func testOneThatRunsAlreadyIsOfferedAndOnlyWithTheTick() async {
        var without = Self.shop
        without.isOffered = false
        let s = lab([shop(), writer()], apps: [412: "Shop", 977: "Writer"], [without, Self.writer])
        await eventually("offered") { s.offered == labID(977) }
        XCTAssertEqual(s.hands.spoken, ["\u{201C}Writer\u{201D} is running."])
        XCTAssertEqual(s.mac.judged, 1, "nothing is asked about the other one")
        XCTAssertEqual(s.mac.watches, 0, "only the Dock tells of a start")
        XCTAssertEqual(s.mac.onMain, 0)
        XCTAssertTrue(s.rig.tools.isEmpty && s.rig.session.state == .none, "not opened without a press")
    }

    func testNothingIsWatchedWithoutATick() async {
        let s = lab([shop()], apps: [412: "Shop"], [ProcessLabRecent(path: Self.shopPath, bundleID: "com.example.shop")])
        let isAsleep = await s.isAsleep()
        XCTAssertTrue(isAsleep)
        XCTAssertEqual(s.mac.lists, 0)
    }

    func testOneThatStartsLaterIsOfferedAndGoesWithItsEnd() async {
        let s = lab([], [Self.shop, Self.writer])
        await eventually("the first list") { s.mac.lists == 1 }
        XCTAssertTrue(s.offers.offer == nil)
        s.come(shop(), "Shop")
        await eventually("offered") { s.offered == labID(412) }
        XCTAssertTrue(s.rig.tools.isEmpty, "not opened without a press")
        s.go(412)
        XCTAssertTrue(s.offers.offer == nil)
        XCTAssertTrue(s.hands.ends.isEmpty)
        s.offers.open()
        XCTAssertTrue(s.rig.tools.isEmpty, "a late press")
        // The list and the Dock still have it for a moment.
        s.mac.start(shop())
        s.hands.apps[412] = "Shop"
        s.come(writer(), "Writer")
        await eventually("only the other one") { s.offered == labID(977) }
        XCTAssertEqual(s.hands.spoken.count, 2)
    }

    /// The one opened last first; the others after it was declined.
    func testSeveralAtOnce() async {
        let s = lab([writer(), shop(412), shop(413, start: 20)], apps: [412: "Shop", 413: "Shop", 977: "Writer"], [Self.shop, Self.writer])
        await eventually("the later start of the one opened last") { s.offered == labID(413, start: 20) }
        s.offers.decline()
        XCTAssertEqual(s.offered, labID(412))
        s.offers.decline()
        XCTAssertEqual(s.offered, labID(977))
        s.offers.decline()
        XCTAssertTrue(s.offers.offer == nil)
        s.offers.decline()
        XCTAssertEqual(s.hands.spoken.count, 3)
    }

    func testNotNowHoldsForThisStartOnly() async {
        let s = lab([shop()], apps: [412: "Shop"], [Self.shop, Self.writer])
        await eventually("offered") { s.offered == labID(412) }
        s.offers.decline()
        XCTAssertTrue(s.offers.offer == nil)
        // Read again in the same run, also by a window that was covered: only the other one comes.
        s.come(writer(), "Writer")
        await eventually("the other one") { s.offered == labID(977) }
        (s.model.isVisible, s.hands.spoken) = (false, [])
        s.model.isVisible = true
        await eventually("the other one again") { s.offered == labID(977) }
        XCTAssertEqual(s.hands.spoken, [], "heard once")
        // The same pid with another start time.
        s.go(412)
        s.come(shop(412, start: 300), "Shop")
        await eventually("the next start") { s.offered == labID(412, start: 300) }
        XCTAssertEqual(s.hands.spoken, ["\u{201C}Shop\u{201D} is running."])
    }

    /// By the signature, by the protected programs, and one of another user.
    func testARefusedProgramIsNotOffered() async {
        let refused: [(ProcessLabSeen, (LabMac) -> Void)] = [
            (shop(), { $0.set(412, flags: LabMac.hardened) }), (shop(), { $0.set(412, flags: LabMac.apple) }), (shop(), { $0.set(412, .never(.listed(.passwords))) }),
            (labSeen(412, "Shop", path: Self.shopPath, user: 502), { _ in }),
        ]
        for (one, set) in refused {
            let s = lab([], [Self.shop, Self.writer])
            set(s.mac)
            s.come(one, "Shop")
            await eventually("looked at") { s.mac.lists >= 1 }
            s.come(writer(), "Writer")
            await eventually("the other one") { s.offered == labID(977) }
            XCTAssertEqual(s.hands.spoken, ["\u{201C}Writer\u{201D} is running."])
            s.model.close()
        }
    }

    /// Only the open list finds it. After that its end is heard as any other.
    func testAProgramWithoutADockIconIsFoundByTheOpenList() async {
        let s = lab([labSeen(50, "server", path: "/opt/server")], [ProcessLabRecent(path: "/opt/server", bundleID: nil, isOffered: true), Self.writer])
        s.come(writer(), "Writer")
        await eventually("the other one") { s.offered == labID(977) }
        s.model.open(.picker)
        await eventually("found") { s.offered == labID(50) }
        s.model.close(.picker)
        XCTAssertEqual(s.offered, labID(50))
        s.go(50)
        XCTAssertEqual(s.offered, labID(977))
    }

    // MARK: when it is watched

    func testAHiddenWindowWatchesNothing() async {
        let s = lab([shop()], apps: [412: "Shop"], [Self.shop], isVisible: false)
        var isAsleep = await s.isAsleep()
        XCTAssertTrue(isAsleep)
        XCTAssertEqual(s.mac.lists, 0)
        s.model.isVisible = true
        await eventually("offered") { s.offered == labID(412) }
        XCTAssertEqual([s.hands.dock.count, s.hands.ends.count], [1, 1])
        s.model.isVisible = false
        isAsleep = await s.isAsleep()
        XCTAssertTrue(isAsleep)
        s.model.isVisible = true
        s.model.close()
        isAsleep = await s.isAsleep()
        XCTAssertTrue(isAsleep, "closed before the first list came")
    }

    func testAnOpenProgramWatchesNothingAndItsEndBeginsAgain() async {
        let s = lab([shop()], apps: [412: "Shop"], [Self.writer, Self.shop])
        await eventually("offered") { s.offered == labID(412) }
        s.rig.session.open(LabSessionRig.program(7, "/opt/other", bundleID: nil))
        var isAsleep = await s.isAsleep()
        XCTAssertTrue(isAsleep, "while it is asked")
        await s.rig.say(.opened)
        s.come(writer(), "Writer")
        isAsleep = await s.isAsleep()
        XCTAssertTrue(isAsleep)
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        await eventually("offered") { s.offered == labID(977) }
    }

    // MARK: the press

    func testOpenGoesTheWayOfThePicker() async {
        let s = lab([shop()], apps: [412: "Shop"], [Self.writer, Self.shop])
        await eventually("offered") { s.offered == labID(412) }
        s.offers.open()
        XCTAssertEqual(s.rig.session.program, ProcessLabChoice(id: labID(412), path: Self.shopPath, bundleID: "com.example.shop", name: "Shop"))
        XCTAssertEqual(s.rig.session.state, .opening)
        XCTAssertEqual(s.rig.tools.map(\.said), [["start"]], "the tool asks the person")
        XCTAssertEqual(s.hands.kept, [Self.shop, Self.writer], "opened last, with its tick")
        XCTAssertTrue(s.offers.offer == nil)
    }

    /// It ended, and nobody has heard of it yet: the same words as for a row of the picker.
    func testAPressAfterTheEndSaysSo() async {
        let s = lab([shop()], apps: [412: "Shop"], [Self.shop])
        await eventually("offered") { s.offered == labID(412) }
        s.rig.isThere = false
        s.offers.open()
        XCTAssertEqual(s.rig.session.state, .over)
        XCTAssertEqual(s.rig.session.status, ProcessLabSession.notTheChosen)
    }

    /// The same start is offered by the line or by "Open Again", never by both.
    func testOpenAgainStepsBackForTheLine() async {
        let s = lab([], [Self.shop])
        await s.rig.open(LabSessionRig.program(7))
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        s.come(shop(), "Shop")
        await eventually("both know it") { s.offered == labID(412) && s.rig.session.openAgain?.id == labID(412) }
        XCTAssertTrue(s.model.openAgain == nil)
        s.offers.decline()
        XCTAssertEqual(s.model.openAgain?.id, labID(412))
    }

    // MARK: the live end

    /// A program that this row starts itself: its end is told, also to one who asks after it.
    func testTheEndOfARealProgramIsHeard() async throws {
        let child = Process(), input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        (child.standardInput, child.standardOutput) = (input, FileHandle.nullDevice)
        try child.run()
        let pid = child.processIdentifier
        final class Heard { var early = 0, late = 0, dropped = 0 }
        let heard = Heard()
        let early = ProcessLabApps.live.ends(pid) { heard.early += 1 }
        var dropped: AnyObject? = ProcessLabApps.live.ends(pid) { heard.dropped += 1 }
        XCTAssertNotNil(dropped)
        dropped = nil
        XCTAssertEqual(heard.early, 0)
        try input.fileHandleForWriting.close()
        await eventually("heard") { heard.early == 1 }
        await eventually("it is gone") { !child.isRunning }
        let late = ProcessLabApps.live.ends(pid) { heard.late += 1 }
        await eventually("heard late") { heard.late == 1 }
        XCTAssertEqual([heard.early, heard.dropped], [1, 0])
        withExtendedLifetime((early, late)) {}
    }

    // MARK: the line

    private static let long = "Example Studio With A Very Long Name For Its Window, The Edition For Schools And Universities, Release Candidate 14.2"
    private func window(_ s: Lab, _ size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProcessLabView(model: s.model).environment(\._accessibilityReduceMotion, true))
        window.setContentSize(size)
        addTeardownBlock { @MainActor in
            window.contentView = nil
            window.close()
        }
        return window
    }
    private func draw(_ window: NSWindow) async { for _ in 0..<8 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }

    /// The button as VoiceOver finds it; a node of SwiftUI is no NSAccessibilityProtocol.
    private func press(_ name: String, in e: Any, depth: Int = 0) -> Bool {
        guard depth < 60, let o = e as? NSObject else { return false }
        let press = NSSelectorFromString("accessibilityPerformPress")
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == name, o.responds(to: press) {
            if let p = o as? NSAccessibilityProtocol { return p.accessibilityPerformPress() }
            _ = o.perform(press)
            return true
        }
        return (o.value(forKey: "accessibilityChildren") as? [Any] ?? []).contains { self.press(name, in: $0, depth: depth + 1) }
    }

    func testTheLineStandsInTheBarAndItsButtonsHaveFullNames() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let s = lab([writer()], apps: [977: "Writer"], [Self.shop, Self.writer]), window = window(s, ProcessLabView.smallestSize(scale: ThemeRuntime.scale))
        let page = try XCTUnwrap(window.contentView), focus = window.firstResponder
        await eventually("offered") { s.offered == labID(977) }
        await draw(window)
        var tree = AXTreeSupport.poll(page) { $0.contains { $0.named("Open \u{201C}Writer\u{201D} in Process Lab") } }
        XCTAssertTrue(tree.contains { $0.reads("\u{201C}Writer\u{201D} is running.") })
        XCTAssertFalse(tree.contains { $0.reads(ProcessLabView.none) }, "in its place")
        XCTAssertTrue(window.firstResponder === focus, "the keyboard stays")
        XCTAssertTrue(press("Do not open \u{201C}Writer\u{201D} now", in: page))
        XCTAssertTrue(s.offers.offer == nil)
        await draw(window)
        tree = AXTreeSupport.poll(page) { $0.contains { $0.reads(ProcessLabView.none) } }
        XCTAssertTrue(tree.contains { $0.reads(ProcessLabView.none) })
        s.come(shop(), "Shop")
        await eventually("offered") { s.offered == labID(412) }
        await draw(window)
        _ = AXTreeSupport.poll(page) { $0.contains { $0.named("Open \u{201C}Shop\u{201D} in Process Lab") } }
        XCTAssertTrue(press("Open \u{201C}Shop\u{201D} in Process Lab", in: page))
        XCTAssertEqual(s.rig.session.program?.id, labID(412))
        XCTAssertEqual(s.hands.spoken.count, 2)
    }

    /// The name gives way, never a button: also under a program that has ended.
    func testALongNameFitsTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let smallest = ProcessLabView.smallestSize(scale: size), s = lab([shop()], apps: [412: Self.long], [Self.shop])
            for hasEnded in [false, true] {
                if hasEnded {
                    await s.rig.open(LabSessionRig.program(7, "/opt/other", bundleID: nil))
                    await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
                }
                await eventually("offered") { s.offered == labID(412) }
                let wide = NSHostingController(rootView: ProcessLabView(model: s.model)).sizeThatFits(in: NSSize(width: 1, height: smallest.height)).width
                XCTAssertLessThanOrEqual(wide, smallest.width - 150 * size, "ended \(hasEnded) at \(size)")
            }
            s.model.close()
        }
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        try await looks { try $1.write(to: URL(fileURLWithPath: dir).appendingPathComponent($0)) }
    }
    private func looks(_ take: (String, Data) throws -> Void) async throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.2); NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            for size in [1, 1.15] {
                ThemeRuntime.scale = size
                for (what, name) in [("short", "Shop"), ("long", Self.long), ("ended", Self.long)] {
                    let s = lab([shop()], apps: [412: name], [Self.shop])
                    if what == "ended" {
                        await s.rig.open(LabSessionRig.program(7, "/opt/other", bundleID: nil, name: "Writer"))
                        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
                    }
                    await eventually("offered") { s.offered == labID(412) }
                    let window = window(s, ProcessLabView.smallestSize(scale: size))
                    window.contentView?.appearance = NSApp?.appearance
                    await draw(window)
                    let page = try XCTUnwrap(window.contentView), bar = NSRect(x: 0, y: page.isFlipped ? 0 : page.bounds.height - 150, width: page.bounds.width, height: 150)
                    let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: bar))
                    page.cacheDisplay(in: bar, to: picture)
                    try take("offer-\(what)-\(isDark ? "dark" : "light")-\(size).png", try XCTUnwrap(picture.representation(using: .png, properties: [:])))
                    s.model.close()
                }
            }
        }
    }
}
