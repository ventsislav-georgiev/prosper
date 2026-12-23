import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2843: an ended view that was in a window waits before it is let go, because its last release must not meet the Mac's
/// answer about Screen Time. The exception itself is too rare for a row; these are about who waits and what the wait may
/// not change.
@MainActor final class WebEndedViewsTests: WebBlockTestCase {
    /// Ended views wait for 5 s in this row, so a slow Mac cannot take one away under it.
    private func waitLonger() {
        let real = WebEndedViews.wait
        WebEndedViews.wait = { try? await Task.sleep(for: .seconds(5)) }
        addTeardownBlock { @MainActor in WebEndedViews.wait = real }
    }

    /// From here on every moment is `by` later, so what was noted before is that much older.
    private func older(_ by: Duration = .seconds(3)) { WebEndedViews.now = { .now + by } }

    /// Before a view that goes at once: only the clock of `older` moves, and a view let go of milliseconds after its start can
    /// meet the Mac's real answer about Screen Time, which ends the whole test run.
    private func reallyOlder() async {
        try? await Task.sleep(for: .seconds(1))   // the answers took 1 to 30 ms
        older()
    }

    private func isHeld(_ view: WebWeak) -> Bool { WebEndedViews.all.contains { $0 === view.object } }

    private func assertGoesAtOnce(_ view: WebWeak, _ note: String = "", line: UInt = #line) async {
        XCTAssertFalse(isHeld(view), note, line: line)
        let freed = await until(.seconds(2)) { view.object == nil }   // the rows hold a view for 5 s
        XCTAssertTrue(freed, note, line: line)
    }

    /// Opens `url` with the view in a window from before the page's commit. The row must keep the window.
    private func openInWindow(_ b: WebBlocks, _ id: String, _ url: String) async -> (view: WebWeak, window: NSWindow, open: Task<WebOpenState, Never>) {
        let open = Task { await b.open(id, url) }, there = await until { b.view(for: id) != nil }
        XCTAssertTrue(there)
        return (WebWeak(b.view(for: id)), hiddenWindow(b.view(for: id)), open)
    }

    private func setup() throws -> (site: WebTestSite, local: WebTestServer, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/one", "<title>one</title><input id=i>")
        site.page("/two", "<title>two</title>")
        site.page("/asks", "<title>asks</title><script>setInterval(()=>{fetch('/tick').catch(()=>{});new Image().src='/tick'},10)</script>")
        let ask = "const x=new XMLHttpRequest;x.open('GET','/loop',false);x.send()"
        site.page("/loops", "<title>loops</title>x<script>setTimeout(()=>{while(true){\(ask)}},150)</script>")
        site.page("/loops-at-once", "<title>loops</title>x<script>while(true){\(ask)}</script>")
        let slow = "<title>slow</title>\(String(repeating: "word ", count: 200))<script>const e=Date.now()+1000;while(Date.now()<e);</script>"
        site.page("/slow", slow)
        site.page("/slow-same-color", "<meta name=color-scheme content='light dark'>" + slow)
        addTeardownBlock { @MainActor in
            b.closeAll()
            WebEndedViews.now = { .now }
        }
        return (site, local, b)
    }

    /// Held at the end, and let go of within the time; a second close in that time holds it only once.
    func testAnEndedViewIsHeldForItsTimeAndThenFreed() async throws {
        let (_, local, b) = try setup()
        _ = await b.open("a", local.url("/one"))
        let weak = WebWeak(b.view(for: "a")), window = hiddenWindow(b.view(for: "a"))
        let start = ContinuousClock.now
        b.close("a")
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
        var views: [WebWeak] = [], windows: [NSWindow] = [], processes: Set<pid_t> = []
        for i in 0..<10 {
            let state = await b.open("b\(i)", local.url("/one"))
            XCTAssertEqual(state, .loaded)
            autoreleasepool {
                let view = b.view(for: "b\(i)")
                views.append(WebWeak(view))
                windows.append(hiddenWindow(view))   // so each one is held
                if let pid = view?.value(forKey: "_webProcessIdentifier") as? pid_t, pid > 0 { processes.insert(pid) }
            }
            b.close("b\(i)")
            XCTAssertTrue(views.last.map(isHeld) == true)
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
        let old = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(old)
        b.close("a")
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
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

    /// It is never in a window, so it gets no observer.
    func testTheViewOfTheStrictCheckGoesAtOnce() async throws {
        waitLonger()
        let check = WebStrictCheck(), box = WebBox(WebWeak(nil)), inWindow = WebBox(true), real = check.ask
        check.ask = { view, answer in
            box.value = WebWeak(view)
            inWindow.value = view.window != nil
            real(view, answer)
        }
        let passed = await check.passes()
        XCTAssertTrue(passed)
        XCTAssertTrue(check.view == nil)
        XCTAssertFalse(inWindow.value)
        await assertGoesAtOnce(box.value)
    }

    /// WebBlocks goes: a view that must wait goes in its own time, one that need not goes with it.
    func testTheViewsWhenTheirWebBlocksIsDropped() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        addTeardownBlock { @MainActor in WebEndedViews.now = { .now } }
        for old in [false, true] {
            var b: WebBlocks? = blocks(proxy.proxy)
            _ = await b?.open("a", local.url("/one"))
            let weak = WebWeak(b?.view(for: "a")), window = hiddenWindow(b?.view(for: "a"))
            if old { await reallyOlder() }
            b = nil
            let out = await until(.seconds(1)) { window.contentView?.subviews.isEmpty == true }
            XCTAssertTrue(out)
            if old { await assertGoesAtOnce(weak) } else { XCTAssertTrue(isHeld(weak)) }
            let freed = await until { weak.object == nil }
            XCTAssertTrue(freed)
        }
    }

    // MARK: who waits

    /// WebKit sends a page's requests to this Mac past every proxy, so only the end of the view stops a page that hangs.
    /// The second page hangs before WebKit drew it once.
    func testAHangingPageThatIsNotNewSendsNothingAfterItsEnd() async throws {
        waitLonger()
        for path in ["/loops", "/loops-at-once"] {
            for all in [false, true] {
                let note = "\(path) \(all ? "closeAll" : "close")", (_, local, b) = try setup()
                WebEndedViews.now = { .now }
                let (view, window, open) = await openInWindow(b, "a", local.url(path))
                let loops = await until { local.saw("/loop") > 50 }
                XCTAssertTrue(loops, "the control: \(note)")
                try await Task.sleep(for: .milliseconds(200))   // the first page is drawn by now
                await reallyOlder()
                if all { b.closeAll() } else { b.close("a") }
                await assertGoesAtOnce(view, note)
                try await Task.sleep(for: .milliseconds(200))   // its process ends just after the view
                let count = local.connections
                await settle()
                XCTAssertEqual(local.connections, count, note)
                XCTAssertTrue(window.contentView?.subviews.isEmpty == true, note)
                _ = await open.value
            }
        }
    }

    func testAViewThatWasNeverInAWindowGoesAtOnce() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        _ = await b.open("a", local.url("/one"))
        let loaded = WebWeak(b.view(for: "a"))
        b.close("a")
        await assertGoesAtOnce(loaded, "loaded")
        let open = Task { await b.open("a", local.url("/never")) }
        let asked = await until { local.saw("/never") == 1 }
        XCTAssertTrue(asked)
        let loads = WebWeak(b.view(for: "a"))
        b.close("a")
        _ = await open.value
        await assertGoesAtOnce(loads, "during its load")
    }

    /// In the window from before the commit: ended just after it, and during a load that has not committed, however old.
    func testAViewInAWindowIsHeldJustAfterItsCommitAndBeforeIt() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        let (new, window, open) = await openInWindow(b, "a", local.url("/one"))
        let committed = await until { b.state(of: "a")?.address.isEmpty == false }
        XCTAssertTrue(committed)
        XCTAssertEqual(window.contentView?.subviews.count, 1)
        b.close("a")
        XCTAssertTrue(isHeld(new))
        _ = await open.value
        let (loads, other, second) = await openInWindow(b, "a", local.url("/never"))
        let asked = await until { local.saw("/never") == 1 }
        XCTAssertTrue(asked)
        older()
        XCTAssertEqual(other.contentView?.subviews.count, 1)
        b.close("a")
        XCTAssertTrue(isHeld(loads), "its page may commit at any moment")
        _ = await second.value
    }

    /// The first window after the commit counts, not a later one.
    func testTheTimeStartsWithTheFirstWindowThatShowsAPage() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        for id in ["late", "again"] { _ = await b.open(id, local.url("/one")) }
        let late = WebWeak(b.view(for: "late")), again = WebWeak(b.view(for: "again")), first = hiddenWindow(b.view(for: "again"))
        await reallyOlder()
        b.view(for: "again")?.removeFromSuperview()
        let windows = [hiddenWindow(b.view(for: "late")), hiddenWindow(b.view(for: "again")), first]
        b.close("late")
        XCTAssertTrue(isHeld(late), "loaded long ago, shown just now")
        b.close("again")
        await assertGoesAtOnce(again, "shown long ago, and again just now")
        XCTAssertEqual(windows.count, 3)
    }

    /// Shown while it loads and hidden before the commit, as when the person looks at another session meanwhile.
    func testAViewThatWasOnlyInAWindowBeforeItsCommit() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        for back in [false, true] {
            WebEndedViews.now = { .now }
            let (view, window, open) = await openInWindow(b, "a", local.url("/hold?k=\(back)"))
            let asked = await until { local.requests.contains { $0.target == "/hold?k=\(back)" } }
            XCTAssertTrue(asked)
            b.view(for: "a")?.removeFromSuperview()
            _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: local.url("/release?k=\(back)&u=/one"))))
            let state = await open.value
            XCTAssertEqual(state, .loaded)
            await reallyOlder()
            if back, let view = b.view(for: "a") { window.contentView?.addSubview(view) }
            b.close("a")
            if back { XCTAssertTrue(isHeld(view), "its page came into a window just now") } else { await assertGoesAtOnce(view) }
        }
    }

    /// WebKit starts the observer when it first draws the page, and a page can hang from its commit until long after.
    func testAPageThatIsDrawnLongAfterItsCommitIsHeld() async throws { try await drawnLate("/slow") }

    /// WebKit reports no color for this one, so only the load's end tells.
    func testAPageThatIsDrawnLateWithoutANewColorIsHeld() async throws { try await drawnLate("/slow-same-color") }

    /// A page whose drawing comes late while its load goes on: only the color tells. When WebKit reports it depends on the
    /// page and the look of the Mac, so this page never answers, and the row says when it committed and when it was drawn.
    func testTheReportedColorStartsTheTimeOfAPageThatStillLoads() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        let (view, window, open) = await openInWindow(b, "a", local.url("/hold?k=1"))
        let asked = await until { local.saw("/hold") == 1 }
        XCTAssertTrue(asked)
        try autoreleasepool {
            let shown = try XCTUnwrap(view.object as? WebBlockView)
            shown.pageCommitted()
            older()
            XCTAssertFalse(shown.awaitsScreenTime, "the commit is long ago")
            shown.willChangeValue(forKey: "underPageBackgroundColor")
            shown.didChangeValue(forKey: "underPageBackgroundColor")
            XCTAssertTrue(shown.awaitsScreenTime)
        }
        XCTAssertEqual(b.state(of: "a")?.isLoading, true)
        XCTAssertEqual(window.contentView?.subviews.count, 1)
        b.close("a")
        XCTAssertTrue(isHeld(view))
        _ = await open.value
    }

    private func drawnLate(_ page: String) async throws {
        let (_, local, b) = try setup()
        waitLonger()
        let (view, window, open) = await openInWindow(b, "a", local.url("/hold?k=1"))
        let asked = await until { local.saw("/hold") == 1 }   // so it is in the window before the commit
        XCTAssertTrue(asked)
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: local.url("/release?k=1&u=\(page)"))))
        let committed = await until { b.state(of: "a")?.address.isEmpty == false }
        XCTAssertTrue(committed)
        XCTAssertTrue(b.view(for: "a").map { ($0 as? WKWebView)?.isLoading == true } == true, "it hangs")
        older()
        let state = await open.value
        XCTAssertEqual(state, .loaded)
        try await Task.sleep(for: .milliseconds(300))   // the drawing follows the load
        XCTAssertEqual(window.contentView?.subviews.count, 1)
        b.close("a")
        XCTAssertTrue(isHeld(view))
    }

    /// The page ended before the block did: its view stays in the pane and follows the same rule at the close, and when an
    /// open replaces it.
    func testAViewWhosePageEndedEarlyFollowsTheSameRule() async throws {
        waitLonger()
        for crash in [true, false] {
            for (old, opens) in [(false, false), (true, false), (false, true)] {
                let note = "\(crash ? "crash" : "proxy") old \(old) opens \(opens)", (_, local, b) = try setup()
                WebEndedViews.now = { .now }
                _ = await b.open("a", local.url("/one"))
                let view = WebWeak(b.view(for: "a")), window = hiddenWindow(b.view(for: "a"))
                if let shown = b.view(for: "a") as? WebBlockView {
                    if crash { shown.guardian.webViewWebContentProcessDidTerminate(shown) } else { shown.guardian.block?.proxyDied() }
                }
                XCTAssertEqual(b.state(of: "a")?.isCrashed, true, note)
                XCTAssertEqual(window.contentView?.subviews.count, 1, note)
                if old { await reallyOlder() }
                if opens { _ = await b.open("a", local.url("/two")) } else { b.close("a") }
                if old { await assertGoesAtOnce(view, note) } else { XCTAssertTrue(isHeld(view), note) }
            }
        }
    }

    func testCloseAllHoldsOnlyTheViewsThatMustWait() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        for id in ["old", "new"] { _ = await b.open(id, local.url("/one")) }
        let old = WebWeak(b.view(for: "old")), new = WebWeak(b.view(for: "new")), first = hiddenWindow(b.view(for: "old"))
        await reallyOlder()
        let second = hiddenWindow(b.view(for: "new"))
        b.closeAll()
        XCTAssertTrue(isHeld(new))
        await assertGoesAtOnce(old)
        XCTAssertTrue(first.contentView?.subviews.isEmpty == true && second.contentView?.subviews.isEmpty == true)
    }
}
