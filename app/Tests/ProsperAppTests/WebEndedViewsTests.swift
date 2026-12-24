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

    /// The pid is asked with a key of WebKit's own; signal 0 only asks whether the process is there. 0: there is none.
    private func process(_ view: NSView?) -> pid_t { autoreleasepool { view?.value(forKey: "_webProcessIdentifier") as? pid_t ?? 0 } }
    private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }

    /// As on a macOS that lacks the call, or, with a call that does nothing, where it stopped working.
    private func endCall(_ name: String) {
        WebEndedViews.endCall = name
        addTeardownBlock { @MainActor in WebEndedViews.endCall = "_killWebContentProcessAndResetState" }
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
                let pid = process(view)
                if pid > 0 { processes.insert(pid) }
            }
            b.close("b\(i)")
            XCTAssertTrue(views.last.map(isHeld) == true)
        }
        XCTAssertEqual(processes.count, 10, "every block had a page process")
        let freed = await until { views.allSatisfy { $0.object == nil } }
        XCTAssertTrue(freed, "\(views.filter { $0.object != nil }.count) views are left")
        let ended = await until(.seconds(30)) { processes.allSatisfy(isGone) }
        XCTAssertTrue(ended, "\(processes.filter { kill($0, 0) == 0 }.count) page processes are left")
    }

    func testAnEndedPageThatWaitsSendsNothingAndTakesNoInput() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        _ = await b.open("a", local.url("/asks"))
        let asks = await until { local.saw("/tick") > 5 }
        XCTAssertTrue(asks, "the control: the page asks all the time")
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(view), input = view.input, pid = process(view)
        XCTAssertGreaterThan(pid, 0)
        b.close("a")
        let ended = await until { isGone(pid) }
        XCTAssertTrue(ended, "the view waits, its process does not")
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
        XCTAssertEqual(read, .failure(.stale))
        XCTAssertTrue(process(view) == 0 && !view.isLoading, "nothing was loaded, which would start a new process")
    }

    func testABlockOpenedAgainUnderTheSameIdWorksWhileTheOldViewWaits() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        _ = await b.open("a", local.url("/one"))
        let old = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(old), pid = process(old)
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
        let ended = await until { isGone(pid) }
        XCTAssertTrue(pid > 0 && ended)
        try await Task.sleep(for: .milliseconds(300))   // WebKit tells the old view of the end
        XCTAssertEqual(b.state(of: "a")?.address, local.url(""))
        XCTAssertEqual(b.state(of: "a")?.isCrashed, false, "the old view's end is not the new block's")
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

    /// WebKit sends a page's requests to this Mac past every proxy, so only the end of its process stops a page that hangs.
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
                try await Task.sleep(for: .milliseconds(200))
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

    /// On a Mac in the light look WebKit reports no color for this one, so only the load's end tells.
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

    /// The same page: the end of its load counts too. Told by hand, because whether WebKit reports a color as well depends on
    /// the look of the Mac.
    func testTheEndOfTheLoadStartsTheTime() async throws {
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
            shown.guardian.webView(shown, didFinish: nil)
            XCTAssertTrue(shown.awaitsScreenTime)
        }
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

    /// The page ended before the block did, by a crash or with the proxy. Its view stays in the pane and follows the same rule
    /// at the close, and when an open replaces it.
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

    // MARK: a page that hangs for good (#2846)

    /// With a proxy of its own, which can die.
    private func ownSetup() throws -> (local: WebTestServer, proxies: WebTestProxies, blocks: WebBlocks) {
        let (site, local, _) = try setup(), proxies = WebTestProxies(to: local), b = blocks(proxies.parts)
        site.page("/loops-later", "<title>loops</title>x<script>setTimeout(()=>{while(true){const x=new XMLHttpRequest;x.open('GET','/loop',false);x.send()}},500)</script>")
        addTeardownBlock { @MainActor in b.closeAll() }
        return (local, proxies, b)
    }

    private func assertSilent(_ local: WebTestServer, _ note: String = "", line: UInt = #line) async {
        let silent = await until {   // what was under way at the end
            let count = local.connections
            await settle()
            return local.connections == count
        }
        XCTAssertTrue(silent, note, line: line)
    }

    /// The crashed block keeps its view, and nobody has to close it to stop the page.
    func testADeadProxyEndsAPageThatHangs() async throws {
        waitLonger()
        let (local, proxies, b) = try ownSetup()
        let (view, window, open) = await openInWindow(b, "a", local.url("/loops-later"))
        let state = await open.value, loops = await until { local.saw("/loop") > 50 }
        XCTAssertEqual(state, .loaded)
        XCTAssertTrue(loops, "the control")
        let pid = process(b.view(for: "a"))
        proxies.listener(0)?.cancel()
        let crashed = await until { b.state(of: "a")?.isCrashed == true }
        XCTAssertTrue(crashed)
        let sent = local.saw("/loop"), ended = await until { isGone(pid) }
        XCTAssertTrue(pid > 0 && ended)
        await assertSilent(local)
        XCTAssertLessThanOrEqual(local.saw("/loop"), sent + 5, "only what was under way")
        XCTAssertTrue(view.object != nil && b.view(for: "a") === view.object && window.contentView?.subviews.count == 1)
        XCTAssertEqual(process(b.view(for: "a")), 0, "nothing was loaded")
        let click = await b.input(for: "a")?.click(at: NSPoint(x: 5, y: 5))
        XCTAssertEqual(click, .gone)

        // Another block starts a new proxy; its death does not touch the one that is over.
        let other = await b.open("b", local.url("/one"))
        XCTAssertEqual(other, .loaded)
        XCTAssertEqual(proxies.listeners.count, 4, "the first proxy, a, the second proxy, b")
        proxies.listener(2)?.cancel()
        let second = await until { b.state(of: "b")?.isCrashed == true }
        XCTAssertTrue(second)
        XCTAssertTrue(b.view(for: "a") === view.object)

        await reallyOlder()
        let again = await b.open("a", local.url("/two"))
        XCTAssertEqual(again, .loaded)
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
        await assertGoesAtOnce(view)
        XCTAssertEqual(b.state(of: "a")?.isCrashed, false)
        let text = await js(b.view(for: "a"), "document.title")
        XCTAssertEqual(text, "two")
    }

    /// The open that runs fails, and no block is left.
    func testADeadProxyEndsAPageThatHangsDuringItsLoad() async throws {
        waitLonger()
        let (local, proxies, b) = try ownSetup()
        let (view, window, open) = await openInWindow(b, "a", local.url("/loops-at-once"))
        let loops = await until { local.saw("/loop") > 50 }
        XCTAssertTrue(loops, "the control")
        await reallyOlder()
        let drawn = await until { (b.view(for: "a") as? WebBlockView)?.awaitsScreenTime == false }
        XCTAssertTrue(drawn)
        proxies.listener(0)?.cancel()
        let state = await open.value
        XCTAssertEqual(state, .failed("the proxy ended"))
        XCTAssertTrue(b.state(of: "a") == nil && window.contentView?.subviews.isEmpty == true)
        await assertGoesAtOnce(view)
        await assertSilent(local)
    }

    /// #2855: nothing of ours ends the page that was left; this is WebKit's own limit, which docs/browser-pane.md names.
    func testAPageThatHangsWhileItIsLeftIsEndedByWebKit() async throws {
        let (site, local, b) = try setup()
        site.page("/leaves", "<title>leaves</title>x<script>addEventListener('pagehide',()=>{while(true);})</script>")
        let (view, window, open) = await openInWindow(b, "a", Self.internet + "/leaves")
        let state = await open.value, old = process(b.view(for: "a"))
        XCTAssertEqual(state, .loaded)
        let next = await b.open("a", "http://other.example.test/one"), new = process(b.view(for: "a"))
        XCTAssertEqual(next, .loaded)
        XCTAssertTrue(old > 0 && new > 0 && old != new, "\(old) \(new)")
        XCTAssertFalse(isGone(old), "the control: it hangs")
        let ended = await until(.seconds(30)) { isGone(old) }
        XCTAssertTrue(ended)
        XCTAssertTrue(b.view(for: "a") === view.object && window.contentView?.subviews.count == 1)
        let title = await js(b.view(for: "a"), "document.title")
        XCTAssertEqual(title, "one", "the page on screen goes on")
        XCTAssertEqual(process(b.view(for: "a")), new)
        XCTAssertEqual(local.connections, 0)
    }

    private nonisolated static let hangs = "<title>hangs</title>x<script>setTimeout(()=>{fetch('/now');setTimeout(()=>{while(true);},100)},500)</script>"

    /// The other block's page goes on, and the block opens again.
    func testTheProcessOfAPageThatHangsEndsWithItsBlock() async throws {
        let (site, local, b) = try setup()
        waitLonger()
        site.page("/hangs", Self.hangs)
        let other = await b.open("b", local.url("/asks"))
        XCTAssertEqual(other, .loaded)
        let (view, window, open) = await openInWindow(b, "a", local.url("/hangs"))
        let state = await open.value, hangs = await until { local.saw("/now") == 1 }
        XCTAssertEqual(state, .loaded)
        XCTAssertTrue(hangs)
        try await Task.sleep(for: .milliseconds(300))
        let pid = process(b.view(for: "a"))
        XCTAssertTrue(pid > 0 && !isGone(pid))
        await reallyOlder()
        b.close("a")
        await assertGoesAtOnce(view)
        let ended = await until(.seconds(10)) { isGone(pid) }
        XCTAssertTrue(ended)
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
        let ticks = local.saw("/tick"), goesOn = await until { local.saw("/tick") > ticks + 5 }
        XCTAssertTrue(goesOn, "the other block's page")
        let again = await b.open("a", local.url("/one"))
        XCTAssertEqual(again, .loaded)
    }

    func testTheProcessOfACalmPageEndsWithItsBlock() async throws {
        let (_, local, b) = try setup()
        waitLonger()
        _ = await b.open("a", local.url("/one"))
        let view = try XCTUnwrap(b.view(for: "a")), window = hiddenWindow(view), pid = process(view)
        XCTAssertTrue(pid > 0 && !isGone(pid))
        b.close("a")
        let ended = await until(.seconds(3)) { isGone(pid) }
        XCTAssertTrue(ended)
        XCTAssertTrue(WebEndedViews.all.contains { $0 === view }, "the view waits all the same")
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
    }

    func testTwoBlocksOfTheSameAddressEndAlone() async throws {
        let (_, local, b) = try setup()
        for id in ["a", "b"] {
            let state = await b.open(id, local.url("/asks"))
            XCTAssertEqual(state, .loaded)
        }
        let a = process(b.view(for: "a")), other = process(b.view(for: "b"))
        XCTAssertTrue(a > 0 && other > 0 && a != other)
        b.close("a")
        let ended = await until { isGone(a) }
        XCTAssertTrue(ended)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(isGone(other))
        XCTAssertEqual(b.state(of: "b")?.isCrashed, false)
        let ticks = local.saw("/tick"), goesOn = await until { local.saw("/tick") > ticks + 5 }
        XCTAssertTrue(goesOn)
    }

    /// Somebody still holds the view, so its end is not what answers.
    func testASnapshotThatWaitsGetsItsAnswerWithTheEnd() async throws {
        let (_, local, b) = try setup()
        _ = await b.open("a", local.url("/loops"))
        let before = local.saw("/loop"), loops = await until { local.saw("/loop") > before + 50 }
        XCTAssertTrue(loops, "the control")
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), reader = WebReader(view)
        reader.limit = .seconds(60)
        let read = WebBox<String?>(nil)
        Task { read.value = String(describing: await reader.snapshot()) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(read.value == nil)
        b.close("a")
        let answered = await until(.seconds(3)) { read.value != nil }
        XCTAssertTrue(answered)
        XCTAssertTrue(read.value?.contains("stale") == true, read.value ?? "")
    }

    /// The old way stays on a macOS without the call. The page moves all the time, which ends the empty load again and again.
    func testWithoutTheCallTheEmptyPageEndsThePage() async throws {
        let (_, local, b) = try setup(), refused = WebBox(0)
        endCall("_noSuchCallOfWebKit")
        waitLonger()
        for _ in 0..<40 where refused.value == 0 {   // whether a move is on its way at the end is chance
            _ = await b.open("a", local.url("/one"))
            let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(view), before = local.saw("/never")
            view.guardian.onClosedAnswer = { _, allowed in if !allowed { refused.value += 1 } }
            _ = await js(view, "setInterval(()=>{location.href='\(local.url("/never"))'},5)")
            let moves = await until { local.saw("/never") > before }
            XCTAssertTrue(moves, "the control")
            b.close("a")
            let empty = await until { view.url?.absoluteString == "about:blank" && !view.isLoading }
            guard empty else { return XCTFail("the page runs on") }
            XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
        }
        XCTAssertGreaterThan(refused.value, 0, "no page moved after its end, the row proves nothing")
        await assertSilent(local)
    }

    /// The same without the chance: a move after the end is refused, and the empty page is loaded once more.
    func testWithoutTheCallAMoveAfterTheEndLoadsTheEmptyPageAgain() async throws {
        let (_, local, b) = try setup(), answers = WebBox<[Bool]>([])
        endCall("_noSuchCallOfWebKit")
        waitLonger()
        _ = await b.open("a", local.url("/one"))
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(view)
        view.guardian.onClosedAnswer = { _, allowed in answers.value.append(allowed) }
        b.close("a")
        let empty = await until { view.url?.absoluteString == "about:blank" && !view.isLoading }
        XCTAssertTrue(empty)
        answers.value = []
        view.load(URLRequest(url: try XCTUnwrap(URL(string: local.url("/two")))))
        let again = await until { answers.value.contains(false) && answers.value.last == true && !view.isLoading }
        XCTAssertTrue(again, "\(answers.value)")
        XCTAssertEqual(view.url?.absoluteString, "about:blank")
        XCTAssertEqual(local.saw("/two"), 0)
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
    }

    /// Its empty page would answer.
    func testWithoutTheCallAnEndedPageIsNotRead() async throws {
        let (_, local, b) = try setup()
        endCall("_noSuchCallOfWebKit")
        waitLonger()
        _ = await b.open("a", local.url("/one"))
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(view)
        b.close("a")
        let empty = await until { view.url?.absoluteString == "about:blank" && !view.isLoading }
        XCTAssertTrue(empty)
        XCTAssertTrue(WebEndedViews.has(view), "it still waits")
        let read = await WebReader(view).snapshot()
        XCTAssertEqual(read, .failure(.stale))
        XCTAssertTrue(window.contentView?.subviews.isEmpty == true)
    }

    /// The call is missing, or it ends nothing.
    func testAnOpenOnAPageThatHangsWithoutTheCallBuildsANewView() async throws {
        let (_, local, b) = try setup()
        for call in ["_noSuchCallOfWebKit", "description"] {
            b.answerLimit = .seconds(20)
            _ = await b.open("a", local.url("/loops"))
            let old = b.view(for: "a"), before = local.saw("/loop"), loops = await until { local.saw("/loop") > before + 50 }
            XCTAssertTrue(old != nil && loops, "the control: \(call)")
            endCall(call)
            b.answerLimit = .milliseconds(200)
            let again = await b.open("a", local.url("/two"))
            XCTAssertEqual(again, .loaded, call)
            XCTAssertTrue(b.view(for: "a") != nil && b.view(for: "a") !== old, call)
            WebEndedViews.endCall = "_killWebContentProcessAndResetState"
            if let old = old as? WKWebView { _ = WebEndedViews.endProcess(of: old) }   // leaves no process behind
            b.close("a")
        }
    }

    /// Its process is ended and the view takes the load, also one for a fragment of the page itself.
    func testAnOpenOnAPageThatHangsGoesOnInItsView() async throws {
        let (_, local, b) = try setup()
        for next in ["/two", "/loops#part"] {
            b.answerLimit = .seconds(20)
            _ = await b.open("a", local.url("/one"))
            let (view, window, open) = await openInWindow(b, "a", local.url("/loops"))
            let state = await open.value, before = local.saw("/loop"), loops = await until { local.saw("/loop") > before + 50 }
            XCTAssertEqual(state, .loaded, next)
            XCTAssertTrue(loops, "the control: \(next)")
            let pid = process(b.view(for: "a"))
            b.answerLimit = .milliseconds(200)
            let again = await b.open("a", local.url(next))
            XCTAssertEqual(again, .loaded, next)
            XCTAssertTrue(pid > 0 && isGone(pid), next)
            XCTAssertTrue(view.object != nil && b.view(for: "a") === view.object && window.contentView?.subviews.count == 1, next)
            XCTAssertEqual(b.state(of: "a")?.isCrashed, false, next)
            XCTAssertEqual(b.state(of: "a")?.address, local.url(""), next)
            XCTAssertEqual((b.view(for: "a") as? WKWebView)?.backForwardList.backList.first?.url.path, "/one", "its history stays: \(next)")
            b.close("a")
        }
    }

    /// Stopped or crashed, the block is still there, so the answer does not say it was closed.
    func testAnOpenThatWaitsForAPageThatHangsSaysWhyItEnded() async throws {
        let (local, proxies, b) = try ownSetup()
        for (act, why) in [("stop", "the person stopped it"), ("gives way", "the person stopped it"),
                           ("port", "the page's port at the proxy ended"), ("proxy", "the proxy ended")] {
            b.answerLimit = .seconds(3)
            let state = await b.open("a", local.url("/loops-later")), before = local.saw("/loop")
            XCTAssertEqual(state, .loaded, act)
            let loops = await until { local.saw("/loop") > before + 50 }
            XCTAssertTrue(loops, "the control: \(act)")
            b.answerLimit = .seconds(600)
            let answer = WebBox<WebOpenState?>(nil), view = b.view(for: "a") as? WebBlockView
            Task { answer.value = await b.open("a", local.url("/two")) }
            let waits = await until { view?.guardian.block?.question != nil }
            XCTAssertTrue(waits, act)
            switch act {
            case "stop": b.stop("a")
            case "port": proxies.listeners.last?.cancel()
            case "proxy": proxies.listener(0)?.cancel()
            default: b.makeWay("a")
            }
            let ended = await until(.seconds(5)) { answer.value != nil }
            XCTAssertTrue(ended, act)
            XCTAssertEqual(answer.value, .failed(why), act)
            XCTAssertTrue(b.view(for: "a") === view, act)
            XCTAssertEqual(local.saw("/two"), 0, act)
        }
    }

    /// The sign-in is a cookie of the session. A strict block is still strict in its new process, and takes input again.
    func testAPageThatHungIsStillSignedIn() async throws {
        let site = WebTestSite(), proxy = try server(site)
        let local = try server { r, done in
            switch r.path {
            case "/sign": done(.init(type: "text/html", body: Self.hangs, headers: ["Set-Cookie: who=me; Path=/; HttpOnly"]))
            case "/who":
                let isIn = r.head.lowercased().contains("cookie: who=me")
                done(.init(type: "text/html", body: "<title>\(isIn ? "in" : "out")</title>x"))
            default: site.answer(r, done)
            }
        }
        for strict in [false, true] {
            let b = blocks(proxy.proxy), note = strict ? "strict" : "normal"
            addTeardownBlock { @MainActor in b.closeAll() }
            _ = await b.open("a", local.url("/who"), strict: strict)
            let out = await titled(b, "a", "out")
            XCTAssertTrue(out, "the control: \(note)")
            let before = local.saw("/now"), state = await b.open("a", local.url("/sign"), strict: strict)
            XCTAssertEqual(state, .loaded, note)
            let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), window = hiddenWindow(view)
            let hangs = await until { local.saw("/now") > before }
            XCTAssertTrue(hangs, note)
            try await Task.sleep(for: .milliseconds(300))
            let pid = process(view)
            b.answerLimit = .milliseconds(300)
            let again = await b.open("a", local.url("/who"), strict: strict)
            XCTAssertEqual(again, .loaded, note)
            XCTAssertTrue(pid > 0 && isGone(pid), "the page hung: \(note)")
            XCTAssertTrue(b.view(for: "a") === view && window.contentView?.subviews.count == 1, note)
            let isIn = await titled(b, "a", "in"), wasm = await js(view, "typeof WebAssembly")
            XCTAssertTrue(isIn, note)
            XCTAssertEqual(wasm, strict ? "undefined" : "object", note)
            let click = await b.input(for: "a")?.click(at: NSPoint(x: 5, y: 5))
            XCTAssertEqual(click, .done, note)
        }
    }

    /// It answers the question and then takes no load, so the open fails; the block's process goes with it and the next open works.
    func testAPageThatHangsAsItIsLeftFailsOneOpen() async throws {
        let (site, local, b) = try setup()
        site.page("/leaves", "<title>leaves</title>x<script>addEventListener('pagehide',()=>{while(true);})</script>")
        _ = await b.open("a", local.url("/leaves"))
        let pid = process(b.view(for: "a"))
        b.loadLimit = .seconds(2)
        let state = await b.open("a", local.url("/two"))
        XCTAssertEqual(state, .failed("the page did not load in time"))
        let ended = await until(.seconds(3)) { isGone(pid) }
        XCTAssertTrue(pid > 0 && ended)
        b.loadLimit = .seconds(20)
        let again = await b.open("a", local.url("/two"))
        XCTAssertEqual(again, .loaded)
    }

    /// A page that is only busy keeps its process.
    func testAnOpenWaitsForABusyPage() async throws {
        let (site, local, b) = try setup()
        b.answerLimit = .seconds(60)
        site.page("/busy", "<title>busy</title><script>setTimeout(()=>{const x=new XMLHttpRequest;x.open('GET','/hold?k=busy',false);x.send()},100)</script>")
        _ = await b.open("a", local.url("/busy"))
        let busy = await until { local.saw("/hold") == 1 }, view = b.view(for: "a"), pid = process(view)
        XCTAssertTrue(busy)
        let open = Task { await b.open("a", local.url("/two")) }
        let asked = await until { (view as? WebBlockView)?.guardian.block?.question != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(local.saw("/two"), 0, "no load before the answer")
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: local.url("/release?k=busy&u=/one"))))
        let state = await open.value
        XCTAssertEqual(state, .loaded)
        XCTAssertTrue(view != nil && b.view(for: "a") === view)
        XCTAssertTrue(pid > 0 && process(view) == pid)
    }

    /// The open that asks, or that waits for the end of the process, ends with the block and does not wait for the page. The
    /// call is missing or ends nothing here, so WebKit gives neither wait an end of its own.
    func testACloseEndsAnOpenThatWaitsForAPageThatHangs() async throws {
        let (_, local, b) = try setup()
        for call in ["_noSuchCallOfWebKit", "description"] {
            let asks = call != "description"
            WebEndedViews.endCall = "_killWebContentProcessAndResetState"
            b.answerLimit = .seconds(20)
            _ = await b.open("a", local.url("/loops"))
            let before = local.saw("/loop"), loops = await until { local.saw("/loop") > before + 50 }
            XCTAssertTrue(loops, "the control: \(call)")
            endCall(call)
            b.answerLimit = asks ? .seconds(600) : .milliseconds(200)
            let answer = WebBox<WebOpenState?>(nil), held = try XCTUnwrap(b.view(for: "a") as? WebBlockView)
            Task { answer.value = await b.open("a", local.url("/two")) }
            let waits = await until { asks ? held.guardian.block?.question != nil : held.guardian.block?.renewal != nil }
            XCTAssertTrue(waits, call)
            b.close("a")
            let ended = await until(.seconds(2)) { answer.value != nil }
            XCTAssertTrue(ended, call)
            XCTAssertEqual(answer.value, .failed("the block was closed, or opened again"), call)
            XCTAssertTrue(b.view(for: "a") == nil, call)
            XCTAssertEqual(local.saw("/two"), 0, call)
            WebEndedViews.endCall = "_killWebContentProcessAndResetState"
            _ = WebEndedViews.endProcess(of: held)   // leaves no process behind
        }
    }
}
