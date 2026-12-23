import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2843: an ended view waits before it is let go, because its last release must not meet the Mac's answer about Screen
/// Time. The exception itself is too rare for a row; these are about what the wait may not change.
@MainActor final class WebEndedViewsTests: WebBlockTestCase {
    /// Ended views wait for 5 s in this row, so a slow Mac cannot take one away under it.
    private func waitLonger() {
        let real = WebEndedViews.wait
        WebEndedViews.wait = { try? await Task.sleep(for: .seconds(5)) }
        addTeardownBlock { @MainActor in WebEndedViews.wait = real }
    }

    private func setup() throws -> (site: WebTestSite, local: WebTestServer, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/one", "<title>one</title><input id=i>")
        site.page("/two", "<title>two</title>")
        site.page("/asks", "<title>asks</title><script>setInterval(()=>{fetch('/tick').catch(()=>{});new Image().src='/tick'},10)</script>")
        addTeardownBlock { @MainActor in b.closeAll() }
        return (site, local, b)
    }

    /// Held at the end, and let go of within the time; a second close in that time holds it only once.
    func testAnEndedViewIsHeldForItsTimeAndThenFreed() async throws {
        let (_, local, b) = try setup()
        _ = await b.open("a", local.url("/one"))
        let weak = WebWeak(b.view(for: "a")), window = hiddenWindow(b.view(for: "a"))
        let start = ContinuousClock.now
        b.close("a")
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true, "out of the pane at once")
        XCTAssertEqual(WebEndedViews.all.filter { $0 === weak.object }.count, 1)
        autoreleasepool {
            if let view = weak.object as? WKWebView { WebEndedViews.hold(view) }
        }
        XCTAssertEqual(WebEndedViews.all.filter { $0 === weak.object }.count, 1, "once")
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(weak.object != nil, "an answer of Screen Time may still be on its way")
        let freed = await until { weak.object == nil }
        XCTAssertTrue(freed)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(1900))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(8))
    }

    /// The pid is asked with a key of WebKit's own, in this row only; signal 0 only asks whether the process is there.
    func testTenBlocksOpenedAndEndedQuicklyLeaveNothingBehind() async throws {
        let (_, local, b) = try setup()
        var views: [WebWeak] = [], processes: Set<pid_t> = []
        for i in 0..<10 {
            let state = await b.open("b\(i)", local.url("/one"))
            XCTAssertEqual(state, .loaded)
            autoreleasepool {
                let view = b.view(for: "b\(i)")
                views.append(WebWeak(view))
                if let pid = view?.value(forKey: "_webProcessIdentifier") as? pid_t, pid > 0 { processes.insert(pid) }
            }
            b.close("b\(i)")
        }
        XCTAssertEqual(processes.count, 10, "every block had a page process")
        let freed = await until { views.allSatisfy { $0.object == nil } }
        XCTAssertTrue(freed, "\(views.filter { $0.object != nil }.count) views are left")
        let ended = await until(.seconds(30)) { processes.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } }
        XCTAssertTrue(ended, "\(processes.filter { kill($0, 0) == 0 }.count) page processes are left")
    }

    func testAnEndedPageThatWaitsSendsNothingAndTakesNoInput() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        _ = await b.open("a", local.url("/asks"))
        let asks = await until { local.saw("/tick") > 5 }
        XCTAssertTrue(asks, "the control: the page asks all the time")
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(view), input = view.input
        b.close("a")
        let empty = await until { view.url?.absoluteString == "about:blank" && !view.isLoading }
        XCTAssertTrue(empty)
        try await Task.sleep(for: .milliseconds(200))   // what was on its way at the end
        let before = local.connections
        await settle()
        XCTAssertEqual(local.connections, before, "an ended page asks for nothing")
        XCTAssertTrue(WebEndedViews.has(view), "it still waits")
        XCTAssertTrue(view.window == nil && view.superview == nil && window.contentView?.subviews.isEmpty == true)
        for result in [await input.click(at: NSPoint(x: 20, y: 20)), await input.insert("no"), await input.press(.enter)] {
            XCTAssertEqual(result, .gone)
        }
        let read = await WebReader(view).snapshot()
        XCTAssertEqual(read, .failure(.stale), "not the empty page")
    }

    func testABlockOpenedAgainUnderTheSameIdWorksWhileTheOldViewWaits() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        _ = await b.open("a", local.url("/one"))
        let old = try XCTUnwrap(b.view(for: "a") as? WebBlockView)
        b.close("a")
        let again = await b.open("a", local.url("/two"))
        XCTAssertEqual(again, .loaded)
        XCTAssertTrue(WebEndedViews.has(old), "the old one still waits")
        let new = try XCTUnwrap(b.view(for: "a") as? WebBlockView)
        XCTAssertFalse(new === old || WebEndedViews.has(new))
        let title = await titled(b, "a", "two"), text = await js(new, "document.title")
        XCTAssertTrue(title)
        XCTAssertEqual(text, "two")
        let empty = await until { old.url?.absoluteString == "about:blank" }
        XCTAssertTrue(empty)
        XCTAssertEqual(b.state(of: "a")?.address, local.url(""), "the old view's empty page is not the block's")
    }

    /// Its address is https, so its view gets the observers as well, and it ends milliseconds after its page came.
    func testTheViewOfTheStrictCheckWaitsToo() async throws {
        let check = WebStrictCheck(), seen = WebWeak(nil), box = WebBox(seen), real = check.ask
        check.ask = { view, answer in
            box.value = WebWeak(view)
            real(view, answer)
        }
        let passed = await check.passes()
        XCTAssertTrue(passed)
        XCTAssertTrue(check.view == nil)
        XCTAssertTrue(WebEndedViews.all.contains { $0 === box.value.object })
        let freed = await until { box.value.object == nil }
        XCTAssertTrue(freed)
    }

    /// WebBlocks goes while its view waits: the view goes in its own time.
    func testAViewWaitsAlsoWhenItsWebBlocksIsDropped() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        var b: WebBlocks? = blocks(proxy.proxy)
        _ = await b?.open("a", local.url("/one"))
        let weak = WebWeak(b?.view(for: "a"))
        b = nil
        let held = await until(.seconds(1)) { WebEndedViews.all.contains { $0 === weak.object } }
        XCTAssertTrue(held)
        let freed = await until { weak.object == nil }
        XCTAssertTrue(freed)
    }
}
