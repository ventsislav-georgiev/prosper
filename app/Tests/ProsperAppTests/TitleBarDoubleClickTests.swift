import AppKit
import ProsperExtensions
import SwiftUI
import XCTest
@testable import ProsperApp

/// #3161: a double-click on the title bar of each of the app's windows runs the system setting on that window, taken in
/// MinimumKeepingWindow.sendEvent before any view. Red at base: only the Text Viewer's window had it (its own row is
/// TextViewerWindowTests.testTitleBarAndHeaderDoubleClickRunTheTitleBarSetting; what the setting does is pinned in
/// testHeaderDragViewDragsAndDoubleClickFollowsTheSetting). Windows are built, never shown; an event goes to sendEvent only
/// when the window takes it, and is never posted; the seam records, so nothing zooms or goes to the Dock.
@MainActor
final class TitleBarDoubleClickTests: XCTestCase {
    private func down(_ p: NSPoint, in win: NSWindow, clicks: Int = 2) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                                         windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    private func title(_ win: NSWindow) -> NSPoint {
        NSPoint(x: win.contentLayoutRect.midX, y: (win.contentLayoutRect.maxY + win.frame.height) / 2)
    }

    private func check(_ window: NSWindow?, _ name: String, line: UInt = #line) throws {
        let win = try XCTUnwrap(window as? MinimumKeepingWindow, "\(name) has the handling", line: line)
        var ran: [NSWindow] = []
        win.onTitleDoubleClick = { ran.append($0) }
        win.contentView?.layoutSubtreeIfNeeded()
        let r = win.contentLayoutRect
        XCTAssertGreaterThan(win.frame.height, r.maxY + 10, "\(name), control: a title bar above the content", line: line)
        XCTAssertTrue(win.titlebarAppearsTransparent, name, line: line)
        // The middle, the strip's lowest part and its right end: all of it is the title bar. Buttons at the right end keep their own (#3429).
        let buttons = win.titlebarAccessoryViewControllers.first?.view, right = buttons.map { $0.convert($0.bounds, to: nil).minX } ?? r.maxX
        let strip = [title(win), NSPoint(x: r.midX, y: r.maxY + 1), NSPoint(x: right - 12, y: title(win).y)]
        for p in strip {
            XCTAssertFalse(win.isTitleDoubleClick(try down(p, in: win, clicks: 1)), "\(name): a single click at \(p) is AppKit's", line: line)
            let event = try down(p, in: win)
            guard win.isTitleDoubleClick(event) else { XCTFail("\(name): a double-click at \(p)", line: line); continue }
            win.sendEvent(event)
        }
        XCTAssertEqual(ran.count, strip.count, "\(name): once for each double-click", line: line)
        XCTAssertTrue(ran.allSatisfy { $0 === win }, "\(name): on this window", line: line)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(win.standardWindowButton(kind), "\(name): button \(kind.rawValue)", line: line)
            let b = button.convert(button.bounds, to: nil)
            XCTAssertGreaterThan(b.midY, r.maxY, "\(name), control: button \(kind.rawValue) is in the strip", line: line)
            XCTAssertFalse(win.isTitleDoubleClick(try down(NSPoint(x: b.midX, y: b.midY), in: win)), "\(name): button \(kind.rawValue)", line: line)
        }
        for p in [NSPoint(x: r.midX, y: r.maxY - 2), NSPoint(x: r.midX, y: r.midY)] {
            XCTAssertFalse(win.isTitleDoubleClick(try down(p, in: win)), "\(name): the content at \(p) keeps its own", line: line)
        }
        XCTAssertEqual(ran.count, strip.count, name, line: line)
        XCTAssertFalse(win.isVisible, "\(name): built, never shown", line: line)
    }

    /// Process Inspector, System Information and one program's window, opened as the app opens them.
    func testTheProcessInspectorsWindows() async throws {
        let r = ProcessPagesTests.Rig([fakeProcess(1)])
        let mac = FakeMac(), detail = FakeDetail(), history = mac.history(), system = r.main.system
        system.present = { _ in }
        system.rememberFrame = { _ in }
        system.isCovered = { _ in false }
        system.isOnTop = { false }
        system.makeModel = { SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) }) }
        addTeardownBlock { @MainActor in
            r.fake.held = false
            r.done()
        }
        XCTAssertTrue(r.main.show())
        await eventually("first") { r.feed.waits.count >= 1 }
        try check(r.main.window, "Process Inspector")
        XCTAssertTrue(system.open())
        try check(system.window, "System Information")
        let row = fakeProcess(1)
        XCTAssertTrue(r.windows.open(row, [row]) == nil)
        try check(r.windows.window(row.id), "one program's window")
        r.windows.stuck.present = { _ in }
        r.windows.stuck.rememberFrame = { _, _ in }
        r.windows.stuck.keepFrame = { _ in }
        r.windows.stuck.sampler = ProcessStuckSampler(look: { _ in .ended })
        XCTAssertTrue(r.windows.stuck.open(row) == nil)
        try check(r.windows.stuck.window(row.id), "Why Is It Stuck")
        let notes = r.main.notes
        (notes.present, notes.rememberFrame, notes.isOnTop) = ({ _ in }, { _ in }, { false })
        XCTAssertTrue(notes.open())
        try check(notes.window, "Comments and Highlights")
        let windows = r.main.windowList
        (windows.present, windows.rememberFrame, windows.isOnTop) = ({ _ in }, { _ in }, { false })
        XCTAssertTrue(windows.open())
        try check(windows.window, "Windows")
        let finder = r.main.fileFinder
        (finder.present, finder.rememberFrame, finder.isOnTop) = ({ _ in }, { _ in }, { false })
        XCTAssertTrue(finder.open())
        try check(finder.window, "Find Open Files")
        let pings = r.main.pings, found = ProcessPingStage.found("192.0.2.10")
        (pings.present, pings.rememberFrame, pings.keepFrame, pings.isOnTop) = ({ _ in }, { _, _ in }, { _ in }, { false })
        XCTAssertTrue(pings.open(found) == nil)
        try check(pings.window(found.used), "one Ping window")
        let traces = r.main.traces
        (traces.present, traces.rememberFrame, traces.keepFrame, traces.isOnTop) = ({ _ in }, { _, _ in }, { _ in }, { false })
        XCTAssertTrue(traces.open(found) == nil)
        try check(traces.window(found.used), "one Traceroute window")
        let whois = r.main.whois
        (whois.present, whois.rememberFrame, whois.keepFrame, whois.isOnTop) = ({ _ in }, { _, _ in }, { _ in }, { false })
        XCTAssertTrue(whois.open(.name("example.com")) == nil)
        try check(whois.window(.name("example.com")), "one Whois window")
        let adapters = r.main.adapters
        (adapters.present, adapters.rememberFrame, adapters.keepFrame, adapters.isOnTop) = ({ _ in }, { _, _ in }, { _ in }, { false })
        XCTAssertTrue(adapters.open(SystemAdapterAsked(id: "en0", name: "Ethernet")) == nil)
        try check(adapters.window("en0"), "one adapter's window")
        let log = r.main.log, ended = r.main.ended, gone = ProcessEnded(id: fakeProcess(9).id, name: "shop")
        (log.present, log.rememberFrame, log.isOnTop, ended.present, ended.isOnTop) = ({ _ in }, { _ in }, { false }, { _ in }, { false })
        XCTAssertTrue(log.open())
        try check(log.window, "Process Log")
        XCTAssertTrue(ended.open(gone) == nil)
        try check(ended.window(gone.id), "an ended program")
        let services = r.windows.services, job = ServiceStage.job("com.example.one")
        (services.present, services.rememberFrame, services.keepFrame) = ({ _ in }, { _, _ in }, { _ in })
        XCTAssertTrue(services.open(job) == nil)
        try check(services.window(job), "one service's window")
    }

    func testSettingsMarketplaceAndChat() throws {
        for (name, win) in [("Settings", SettingsWindow.makeWindow(autosave: nil)),
                            ("Marketplace", MarketplaceWindow.makeWindow(Color.clear, autosave: nil)),   // the live root needs the registry
                            ("Chat", ChatWindow.makeWindow(autosave: nil))] {
            defer { win.contentViewController = nil }
            try check(win, name)
        }
    }

    func testAnExtensionsWindow() throws {
        let panel = ExtensionViewPanel()
        panel.onScreen = { _ in }
        panel.onScreenQuietly = { _ in }
        addTeardownBlock { @MainActor in
            panel.window?.close()
            panel.window?.contentViewController = nil
        }
        panel.present(node: .spinner("View"), onAction: { _, _, _ in nil })
        try check(panel.window, "an extension's window")
    }

    /// AppKit's own answer stays where a zoom has no place, and an accessory in the title bar keeps its double-click.
    func testNotResizableFullScreenAndAnAccessoryAreLeftToAppKit() throws {
        final class Window: MinimumKeepingWindow {
            var isFull = false, question: NSWindow?
            override var attachedSheet: NSWindow? { question }
            override var styleMask: NSWindow.StyleMask {
                get { isFull ? super.styleMask.union(.fullScreen) : super.styleMask }
                set { super.styleMask = newValue }
            }
        }
        let win = Window(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let event = try down(title(win), in: win)
        XCTAssertTrue(win.isTitleDoubleClick(event), "control")
        win.isFull = true
        XCTAssertFalse(win.isTitleDoubleClick(event), "full screen")
        win.isFull = false
        win.question = win
        XCTAssertFalse(win.isTitleDoubleClick(event), "a question hangs on it")
        win.question = nil
        win.styleMask.remove(.resizable)
        XCTAssertFalse(win.isTitleDoubleClick(event), "not resizable")
        win.styleMask.insert(.resizable)

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = NSView(frame: NSRect(x: 0, y: 0, width: 60, height: 20))
        accessory.layoutAttribute = .right
        win.addTitlebarAccessoryViewController(accessory)
        win.contentView?.superview?.layoutSubtreeIfNeeded()
        let a = accessory.view.convert(accessory.view.bounds, to: nil), p = NSPoint(x: a.midX, y: a.midY)
        XCTAssertTrue(p.y > win.contentLayoutRect.maxY && a.width > 0, "control: the accessory \(a) is in the strip")
        XCTAssertFalse(win.isTitleDoubleClick(try down(p, in: win)), "the accessory")
        XCTAssertTrue(win.isTitleDoubleClick(event), "the strip beside it")
    }

    /// The next window with a transparent title bar cannot forget it: each `x.titlebarAppearsTransparent = true` in the
    /// sources is followed to the class of x, and that class must come from MinimumKeepingWindow or ask isTitleDoubleClick
    /// itself, as Agent Sessions does (its rows: AgentWindowStyleTests.testADoubleClickOnTheTitleBarAndTheHeaders). Three are
    /// left out: the model download's notice (it cannot be resized, so there is nothing to zoom) and the Process Inspector's
    /// small window (#3441: it hangs under the menu bar without a title or buttons, and is not to fill the screen),
    /// and the small panel of Process Lab (#3468: it lies over another program and is not to fill the screen either).
    func testEveryWindowWithATransparentTitleBarHasTheHandling() throws {
        func found(_ pattern: String, _ text: String) throws -> [[String]] {
            let all = text as NSString
            return try NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(location: 0, length: all.length)).map { m in
                (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : all.substring(with: m.range(at: $0)) }
            }
        }
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 100, "control: the sources were walked")
        var parents: [String: String] = [:], asks: Set<String> = [], sites: [(file: String, type: String)] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("Window: ") {
                for m in try found(#"class (\w+Window): (\w+)"#, text) where m.count == 3 { parents[m[1]] = m[2] }
            }
            // The class around the first call of the shared handling.
            if let call = text.range(of: "isTitleDoubleClick(event"),
               let type = try found(#"class (\w+Window): "#, String(text[..<call.lowerBound])).last?.last { asks.insert(type) }
            guard text.contains("titlebarAppearsTransparent = true") else { continue }
            let lines = text.components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                guard let name = try found(#"(\w+)[?!]?\.titlebarAppearsTransparent = true"#, line).first?.last else { continue }
                // The nearest `let name = ... Type(` or parameter `name: Type` above.
                let above = lines[..<i].joined(separator: "\n")
                let type = try found(#"(?:let|var) \#(name) = (?:.*\?\? )?(\w+)\(|\b\#(name): (\w+)"#, above).last?.dropFirst().first { !$0.isEmpty }
                sites.append((file.lastPathComponent, type ?? "?"))
            }
        }
        XCTAssertGreaterThan(sites.count, 8, "control: the windows were found: \(sites)")
        XCTAssertEqual(asks, ["MinimumKeepingWindow", "AgentsNSWindow"], "control: the classes that ask")
        func hasIt(_ type: String) -> Bool {
            var type = type, steps = 0
            while !asks.contains(type), let parent = parents[type], steps < 10 { (type, steps) = (parent, steps + 1) }
            return asks.contains(type)
        }
        XCTAssertEqual(Set(sites.filter { !hasIt($0.type) }.map { "\($0.file): \($0.type)" }),
                       ["ModelSetup.swift: NSWindow", "ProcessSmallWindow.swift: ProcessSmallPanel", "ProcessLabSmallPanel.swift: ProcessLabFloatingPanel"])
    }
}
