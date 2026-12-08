import AppKit
import XCTest
@testable import ProsperApp

/// #2477: a link opened while Safari was focused sometimes landed in a NEW Safari window. Prosper is
/// the active app when it re-opens a link (the palette and the GURL hop activate it), and the open
/// raced the browser's activation. The hand-off activates a running browser first and opens after.
/// Every closure is a fake: nothing is activated or opened.
@MainActor
final class LinkHandoffTests: XCTestCase {
    private var events: [String] = []
    private var configurations: [NSWorkspace.OpenConfiguration] = []
    private var pendingActivation: (@MainActor () -> Void)?
    private let url = URL(string: "https://example.com/a")!
    private let safari = URL(fileURLWithPath: "/Applications/Safari.app")

    private func handoff(front: pid_t?, running: pid_t?) -> LinkHandoff {
        LinkHandoff(
            frontmostPID: { front },
            runningPID: { _ in running },
            activateThen: { [unowned self] pid, then in
                events.append("activate \(pid)")
                pendingActivation = then
            },
            open: { [unowned self] url, app, configuration in
                events.append("open \(url.absoluteString) in \(app.lastPathComponent)")
                configurations.append(configuration)
            })
    }

    /// The race itself: Prosper (pid 1) is frontmost, the browser (pid 42) runs behind it. The URL
    /// goes to the browser only after its activation, never before it.
    func testRunningBrowserBehindProsperIsActivatedBeforeTheOpen() {
        handoff(front: 1, running: 42).deliver(url, to: safari)
        XCTAssertEqual(events, ["activate 42"], "nothing opens while the browser is not yet active")
        pendingActivation?()
        XCTAssertEqual(events, ["activate 42", "open https://example.com/a in Safari.app"])
        XCTAssertEqual(configurations.count, 1)
        XCTAssertTrue(configurations.last?.activates == true)
        XCTAssertTrue(configurations.last?.createsNewApplicationInstance == false)
    }

    func testBrowserAlreadyFrontmostOpensAtOnce() {
        handoff(front: 42, running: 42).deliver(url, to: safari)
        XCTAssertEqual(events, ["open https://example.com/a in Safari.app"])
        XCTAssertTrue(pendingActivation == nil)
    }

    /// Not running: the open launches it, its first window is the one the link lands in.
    func testBrowserNotRunningOpensAtOnce() {
        handoff(front: 1, running: nil).deliver(url, to: safari)
        XCTAssertEqual(events, ["open https://example.com/a in Safari.app"])
        XCTAssertTrue(pendingActivation == nil)
    }

    /// The live wait fires on the activation and on the timeout: the link opens once, the observer goes once.
    func testOnceActionRunsOnceAndCleansUpOnce() {
        var runs = 0, cleanups = 0
        let once = OnceAction { runs += 1 }
        once.cleanup = { cleanups += 1 }
        once.fire()
        once.fire()
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(cleanups, 1)
    }

    // The live wait on fakes: nothing is activated, observed or timed for real.
    private var waitEvents: [String] = []
    private var onActive: (@MainActor () -> Void)?
    private var timers: [(delay: TimeInterval, body: @MainActor () -> Void)] = []

    private func runWait(activateResult: Bool) {
        LinkHandoff.wait(42, { [unowned self] in waitEvents.append("open") },
                         activate: { [unowned self] pid in waitEvents.append("activate \(pid)"); return activateResult },
                         observe: { [unowned self] _, cb in
                             waitEvents.append("observe"); onActive = cb
                             return { [unowned self] in waitEvents.append("remove") }
                         },
                         after: { [unowned self] delay, body in timers.append((delay, body)) })
    }

    func testRefusedActivationOpensAtOnceWithoutATimer() {
        runWait(activateResult: false)
        XCTAssertEqual(waitEvents, ["observe", "activate 42", "remove", "open"])
        XCTAssertTrue(timers.isEmpty, "no 0.3 s wait after a refusal")
        onActive?()
        XCTAssertEqual(waitEvents.filter { $0 == "open" }.count, 1)
    }

    func testNoActivationNoteOpensOnlyWhenTheTimeoutFires() {
        runWait(activateResult: true)
        XCTAssertEqual(waitEvents, ["observe", "activate 42"])
        XCTAssertEqual(timers.count, 1)
        XCTAssertEqual(timers.last?.delay, LinkHandoff.activationTimeout)
        timers.last?.body()
        XCTAssertEqual(waitEvents, ["observe", "activate 42", "remove", "open"])
        timers.last?.body()
        XCTAssertEqual(waitEvents.filter { $0 == "open" }.count, 1)
    }

    func testActivationThenTimeoutOpensOnceAndRemovesTheObserverOnce() {
        runWait(activateResult: true)
        onActive?()
        XCTAssertEqual(waitEvents, ["observe", "activate 42", "remove", "open"], "the note alone opens it, before the timer")
        timers.last?.body()
        onActive?()
        XCTAssertEqual(waitEvents, ["observe", "activate 42", "remove", "open"])
    }

    /// Every URLServices.open with a resolved browser goes through the hand-off (QuickLinks, the
    /// dispatcher and the router's own fallback all reach it), never straight to NSWorkspace.
    func testURLServicesOpenRoutesThroughTheHandoff() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/Extensions/ExtensionSystemServices.swift")
        let text = try String(contentsOf: src, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "static func open(_ urlString: String, bundleID: String?) -> Bool {"))
        let end = try XCTUnwrap(text.range(of: "static func openTarget(", range: start.upperBound..<text.endIndex))
        let body = String(text[start.upperBound..<end.lowerBound])
        XCTAssertTrue(body.contains("LinkHandoff.live.deliver(url, to: appURL)"))
        XCTAssertFalse(body.contains("withApplicationAt"))
    }
}
