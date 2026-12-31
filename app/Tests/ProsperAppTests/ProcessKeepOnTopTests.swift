import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3166: Keep on Top holds for every window of the Process Inspector. Red at base: only System Information followed the main
/// window. The windows are built and never shown; `present` is counted, so a row sees that nothing is ordered to the front.
@MainActor
final class ProcessKeepOnTopTests: XCTestCase {
    /// The eight windows with nothing of this Mac behind them.
    @MainActor final class Rig {
        let pages = ProcessPagesTests.Rig([fakeProcess(1)]), row = fakeProcess(1), job = ServiceStage.job("com.example.one"), pinged = ProcessPingStage.found("192.0.2.10"), asked = NetTarget.name("example.com"), gone = ProcessEnded(id: fakeProcess(9).id, name: "shop")
        let mac = FakeMac(), detail = FakeDetail(), history: MacHistory
        var main: ProcessInspectorWindow { pages.main }
        var onTop = false, presented: [String] = []

        init() {
            history = mac.history()
            let system = main.system, details = main.details, stuck = main.details.stuck
            main.present = { [unowned self] _ in presented.append("main") }
            system.present = { [unowned self] _ in presented.append("system") }
            details.present = { [unowned self] _ in presented.append("detail") }
            stuck.present = { [unowned self] _ in presented.append("stuck") }
            system.isOnTop = { [unowned self] in onTop }
            details.isOnTop = { [unowned self] in onTop }
            stuck.isOnTop = { [unowned self] in onTop }
            system.rememberFrame = { _ in }
            system.isCovered = { _ in false }
            system.makeModel = { [unowned self] in
                let detail = detail
                return SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) })
            }
            stuck.rememberFrame = { _, _ in }
            stuck.keepFrame = { _ in }
            stuck.sampler = ProcessStuckSampler(look: { _ in .ended })
            let services = main.details.services
            services.present = { [unowned self] _ in presented.append("service") }
            services.isOnTop = { [unowned self] in onTop }
            (services.rememberFrame, services.keepFrame) = ({ _, _ in }, { _ in })
            // Of the shared rig's book nothing reaches launchd.
            services.book.make = { nil }
            let notes = main.notes
            notes.present = { [unowned self] _ in presented.append("notes") }
            notes.isOnTop = { [unowned self] in onTop }
            notes.rememberFrame = { _ in }
            let windows = main.windowList
            windows.present = { [unowned self] _ in presented.append("windows") }
            windows.isOnTop = { [unowned self] in onTop }
            windows.rememberFrame = { _ in }
            let finder = main.fileFinder
            finder.present = { [unowned self] _ in presented.append("finder") }
            finder.isOnTop = { [unowned self] in onTop }
            finder.rememberFrame = { _ in }
            let pings = main.pings
            pings.present = { [unowned self] _ in presented.append("ping") }
            pings.isOnTop = { [unowned self] in onTop }
            (pings.rememberFrame, pings.keepFrame) = ({ _, _ in }, { _ in })
            let traces = main.traces
            traces.present = { [unowned self] _ in presented.append("trace") }
            traces.isOnTop = { [unowned self] in onTop }
            (traces.rememberFrame, traces.keepFrame) = ({ _, _ in }, { _ in })
            let whois = main.whois
            whois.present = { [unowned self] _ in presented.append("whois") }
            whois.isOnTop = { [unowned self] in onTop }
            (whois.rememberFrame, whois.keepFrame) = ({ _, _ in }, { _ in })
            let log = main.log, ended = main.ended
            log.present = { [unowned self] _ in presented.append("log") }
            log.isOnTop = { [unowned self] in onTop }
            log.rememberFrame = { _ in }
            ended.present = { [unowned self] _ in presented.append("ended") }
            ended.isOnTop = { [unowned self] in onTop }
        }
        func openChildren() {
            main.system.open()
            _ = main.details.open(row)
            _ = main.details.stuck.open(row)
            _ = main.details.services.open(job)
            main.notes.open()
            main.windowList.open()
            main.fileFinder.open()
            main.pings.open(pinged)
            main.traces.open(pinged)
            main.whois.open(asked)
            main.log.open()
            main.ended.open(gone)
        }
        var children: [(name: String, window: NSWindow?)] {
            [("System Information", main.system.window), ("one program", main.details.window(row.id)), ("stuck", main.details.stuck.window(row.id)), ("service", main.details.services.window(job)),
             ("Comments and Highlights", main.notes.window), ("Windows", main.windowList.window), ("Find Open Files", main.fileFinder.window), ("Ping", main.pings.window(pinged.used)), ("Traceroute", main.traces.window(pinged.used)),
             ("Whois", main.whois.window(asked)), ("Process Log", main.log.window), ("an ended program", main.ended.window(gone.id))]
        }
        func done() {
            pages.fake.held = false
            pages.done()
        }
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func check(_ r: Rig, _ level: NSWindow.Level, _ when: String, line: UInt = #line) {
        for (name, window) in r.children {
            XCTAssertTrue(window != nil, "\(name) is open", line: line)
            XCTAssertEqual(window?.level, level, "\(name) \(when)", line: line)
            XCTAssertEqual(window?.isVisible, false, "\(name) is never shown", line: line)
        }
    }

    func testOpenedWhileOn() {
        let r = rig()
        r.onTop = true
        // The level is there before the window is shown.
        var levels: [NSWindow.Level] = []
        r.main.details.present = { levels.append($0.level) }
        r.main.details.stuck.present = { levels.append($0.level) }
        r.main.details.services.present = { levels.append($0.level) }
        r.openChildren()
        check(r, .floating, "opened while on")
        XCTAssertEqual(levels, [.floating, .floating, .floating])
    }

    func testTheSwitchReachesTheOpenWindowsAndPresentsNone() throws {
        let r = rig()
        XCTAssertTrue(r.main.show())
        r.openChildren()
        check(r, .normal, "opened while off")
        let presented = ["main", "system", "detail", "stuck", "service", "notes", "windows", "finder", "ping", "trace", "whois", "log", "ended"]
        XCTAssertEqual(r.presented, presented)
        let model = try XCTUnwrap(r.main.model)
        ProcessCommand.onTop.run(in: model)
        XCTAssertEqual(r.main.window?.level, .floating)
        check(r, .floating, "switched on while open")
        ProcessCommand.onTop.run(in: model)
        XCTAssertEqual(r.main.window?.level, .normal)
        check(r, .normal, "switched off")
        XCTAssertEqual(r.presented, presented, "nothing came to the front")
    }

    /// A main window opened later brings its own word to windows that are already open.
    func testTheMainWindowOpenedLast() {
        let r = rig()
        r.onTop = true
        r.openChildren()
        XCTAssertTrue(r.main.show())
        check(r, .normal, "the main window says off")
        XCTAssertEqual(r.presented, ["system", "detail", "stuck", "service", "notes", "windows", "finder", "ping", "trace", "whois", "log", "ended", "main"])
    }
}
