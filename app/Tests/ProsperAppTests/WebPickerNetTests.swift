import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// Stands for WebKit's color well, which is the delegate of its popover.
@MainActor private final class StandInWell: NSView, NSPopoverDelegate {
    var closed = 0
    func popoverDidClose(_ notification: Notification) { closed += 1 }
}

/// #2844: no picker of a page gets on the screen for what an agent did, and the person's own always do.
///
/// No page here has a field that opens something. The rows do to `view.window` what WebKit does there (measured on macOS
/// 27.2 with every such call of AppKit replaced): it adds the picker's window as a child, or a well to the content view.
/// The real window takes no child in these rows and is never shown, so a broken net shows nothing either.
@MainActor final class WebPickerNetTests: WebInputTestCase {
    /// Lets the net's time end when the row says so.
    @MainActor private final class Clock {
        var over = false
        func hold(_ input: WebInput) {
            input.netWait = { [self] in   // strong: a row may drop its own
                while !over, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            }
        }
    }

    private func held() async throws -> (r: InputRig, view: WebBlockView, clock: Clock) {
        let r = try await rig(), clock = Clock()
        clock.hold(r.input)
        return (r, try XCTUnwrap(r.view), clock)
    }

    /// Both of WebKit's ways; true: neither reached the real window.
    private func stops(_ view: WebBlockView, _ window: InputWindow) async -> Bool {
        let picker = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true), well = StandInWell(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        picker.isReleasedWhenClosed = false
        let before = window.children
        view.window?.addChildWindow(picker, ordered: .above)
        view.window?.contentView?.addSubview(well)
        // A popover shows only at a view that is drawn in a window that is visible.
        let shown = well.window === window || well.window?.isVisible == true || !well.visibleRect.isEmpty
        let told = await until(.milliseconds(500)) { well.closed == 1 }
        let isFree = window.children == before + 1 && well.window === window && !told
        well.removeFromSuperview()
        view.window?.removeChildWindow(picker)
        let isStopped = window.children == before && picker.parent == nil && !shown && told
        XCTAssertNotEqual(isFree, isStopped, "both ways alike")
        return isStopped
    }

    func testAClickAndAKeyOpenNothingAlsoLater() async throws {
        let (r, view, clock) = try await held()
        r.window.saysVisible = true
        var closed = 0
        r.input.endPicker = { _ in closed += 1 }
        let free = await stops(view, r.window)
        XCTAssertFalse(free, "nothing is stopped before an agent acts")
        func check(_ name: String, _ act: @MainActor () async -> WebInputResult) async throws {
            clock.over = false
            await focus(r, "b")   // a click takes the focus from a button
            let taken = r.input.caught.count
            assertDone(await act(), name)
            let now = await stops(view, r.window)
            XCTAssertTrue(now, name)
            try await Task.sleep(for: .milliseconds(600))
            let later = await stops(view, r.window)
            XCTAssertTrue(later, "\(name), a late timer")
            XCTAssertEqual(Array(r.input.caught.dropFirst(taken)), ["window", "color", "window", "color"], name)
            clock.over = true
            let ended = await until { !view.hasNet }
            XCTAssertTrue(ended, name)
            let after = await stops(view, r.window)
            XCTAssertFalse(after, "\(name), after its time")
        }
        try await check("click") { await r.input.click(at: await self.center(r, "b")) }
        try await check("Enter") { await r.input.press(.enter) }
        try await check("Space") { await r.input.type(" ", asKeys: true) }
        XCTAssertEqual(closed, 6, "WebKit ended each window it could not show")
        await has(r, "CLICKS", "3")
        r.assertClean()
    }

    /// The net is there before the page gets the first event, and also while WebKit is told about the focus.
    func testTheNetIsUpDuringTheWholeAction() async throws {
        let (r, view, _) = try await held()
        var open = 0, waits = 0
        r.during = {
            waits += 1
            if await !self.stops(view, r.window) { open += 1 }
        }
        assertDone(await r.input.click(at: await center(r, "b")))
        XCTAssertEqual(open, 0)
        XCTAssertGreaterThan(waits, 2)
        r.during = nil
        r.input.dropNet()
        assertDone(await r.input.insert("x"))
        XCTAssertTrue(view.hasNet, "text too")
    }

    func testThePersonsFirstEventEndsTheNet() async throws {
        let (r, view, _) = try await held(), point = await center(r, "b")
        func check(_ name: String, _ send: @MainActor () -> Void) async {
            r.later += .seconds(60)   // the person before is long gone
            assertDone(await r.input.click(at: point), name)
            XCTAssertTrue(view.hasNet, name)
            send()
            XCTAssertTrue(view.window === r.window, name)
            await settle()
            XCTAssertFalse(view.hasNet, "\(name): what the page answers puts no net up")
        }
        await check("mouse down") { view.mouseDown(with: r.mouse(.leftMouseDown)); view.mouseUp(with: r.mouse(.leftMouseUp)) }
        await check("key") { r.person("x", code: 7) }
        await check("drop") { r.input.personDid() }
    }

    /// The agent's button goes up beside the page when the person comes: that event must leave no net behind.
    func testThePersonComesWhileTheAgentsButtonIsDown() async throws {
        let (r, view, _) = try await held()
        var came = false
        r.during = {
            guard r.input.pressed, !came else { return }
            came = true
            r.person("x", code: 7)
            XCTAssertFalse(view.hasNet)
        }
        let result = await r.input.click(at: await center(r, "b"))
        XCTAssertEqual(result, .interrupted(sent: 0))
        XCTAssertTrue(came)
        XCTAssertFalse(view.hasNet)
    }

    func testThePersonTakesTheKeyboardWhileTheNetIsUp() async throws {
        let (r, view, _) = try await held()
        assertDone(await r.input.click(at: await center(r, "b")))
        XCTAssertTrue(view.hasNet)
        r.personTakesTheWebView()
        XCTAssertFalse(view.hasNet)
        XCTAssertTrue(view.hasKeyboard)
    }

    /// Close, a dead proxy and a crash end it at once.
    func testTheEndOfThePageEndsTheNet() async throws {
        func check(_ name: String, _ end: @MainActor (InputRig, WebBlockView) -> Void) async throws {
            let (r, view, _) = try await held()
            assertDone(await r.input.click(at: await center(r, "b")), name)
            XCTAssertTrue(view.hasNet, name)
            end(r, view)
            XCTAssertFalse(view.hasNet, name)
        }
        try await check("close") { r, _ in r.blocks.close("a") }
        try await check("dead proxy") { _, v in v.guardian.block?.proxyDied() }
        try await check("crash") { _, v in v.guardian.webViewWebContentProcessDidTerminate(v) }
    }

    /// The caller leaves with the button down: the page has the press, so the net stays for its time and then goes.
    func testAnInterruptedActionsNetEndsWithItsTime() async throws {
        let (r, view, clock) = try await held(), point = await center(r, "b")
        let task = Task { await r.input.click(at: point) }
        r.during = { if r.input.pressed { task.cancel() } }
        let result = await task.value
        XCTAssertEqual(result, .interrupted(sent: 0))
        let stopped = await stops(view, r.window)
        XCTAssertTrue(stopped)
        clock.over = true
        let ended = await until { !view.hasNet }
        XCTAssertTrue(ended)
    }

    /// Hangs in the handler of each event until `goOn` with that key.
    private static let hanging = """
    <!doctype html><title>input</title><body><button id=b>B</button><script>
    function hang(k){const x=new XMLHttpRequest();x.open('GET','/held?k='+k,false);x.send()}
    </script>
    """
    private func hangs(_ server: WebTestServer, _ key: String) async -> Bool {
        await until { server.requests.contains { $0.target == "/held?k=\(key)" } }
    }
    private func goOn(_ site: WebTestSite, _ key: String) {
        site.answer(.init(host: "", method: "GET", target: "/hold?k=\(key)", head: "", body: "")) { _ in }
    }

    /// Counts the questions; each one still goes to the page.
    @MainActor private final class Questions {
        var asked = 0
        func count(_ input: WebInput) {
            let ask = input.netAsk
            input.netAsk = { [self] view, answered in
                asked += 1
                ask(view, answered)
            }
        }
    }

    /// A page that hangs gets the click when it goes on, and only then its time starts.
    func testTheTimeStartsWhenTheHangingPageGetsTheEvent() async throws {
        let r = try await rig(Self.hanging + "<script>onmousedown=()=>hang('down');onkeydown=()=>hang('key')</script>")
        let view = try XCTUnwrap(r.view), clock = Clock(), questions = Questions()
        clock.hold(r.input)
        questions.count(r.input)
        let click = await r.input.click(at: await center(r, "b"))
        XCTAssertEqual(click, .unanswered(sent: 0))
        let down = await hangs(r.server, "down")
        XCTAssertTrue(down)
        clock.over = true
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(questions.asked, 0, "its time is over, but the page has not had the click")
        XCTAssertTrue(view.hasNet)
        goOn(r.site, "down")
        let ended = await until { !view.hasNet }
        XCTAssertTrue(ended)
        XCTAssertEqual(questions.asked, 1)

        clock.over = false
        await focus(r, "b")
        let key = await r.input.press(.enter)
        XCTAssertEqual(key, .unanswered(sent: 1))
        clock.over = true
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(questions.asked, 1, "the page has not had the key")
        XCTAssertTrue(view.hasNet)
        goOn(r.site, "key")
        let over = await until { !view.hasNet }
        XCTAssertTrue(over)
        XCTAssertEqual(questions.asked, 2)
    }

    /// The page has the click and its handler is busy for longer than the time: it may open a picker at its end.
    func testABusyClickHandlerKeepsTheNetUntilItEnds() async throws {
        let r = try await rig(Self.hanging + "<script>b.onclick=()=>hang('click')</script>")
        let view = try XCTUnwrap(r.view), clock = Clock(), questions = Questions()
        clock.hold(r.input)
        questions.count(r.input)
        assertDone(await r.input.click(at: await center(r, "b")))
        let busy = await hangs(r.server, "click")
        XCTAssertTrue(busy)
        clock.over = true
        let asked = await until { questions.asked == 1 || !view.hasNet }
        XCTAssertTrue(asked)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(view.hasNet, "the time is over, but the handler is not")
        let stopped = await stops(view, r.window)
        XCTAssertTrue(stopped)
        goOn(r.site, "click")
        let ended = await until { !view.hasNet }
        XCTAssertTrue(ended)
        XCTAssertEqual(questions.asked, 1)
    }

    func testAnOldAnswerDropsNothing() async throws {
        let (r, view, clock) = try await held(), point = await center(r, "b")
        var answers: [@MainActor () -> Void] = []
        r.input.netAsk = { _, answered in answers.append(answered) }
        assertDone(await r.input.click(at: point))
        clock.over = true
        let first = await until { answers.count == 1 }
        XCTAssertTrue(first)
        XCTAssertTrue(view.hasNet, "no answer yet")
        clock.over = false
        assertDone(await r.input.click(at: point), "a new action while the question is out")
        answers.first?()
        XCTAssertTrue(view.hasNet, "during the new wait")
        clock.over = true
        let second = await until { answers.count == 2 }
        XCTAssertTrue(second)
        answers.first?()
        XCTAssertTrue(view.hasNet, "during the new question")
        answers.last?()
        XCTAssertFalse(view.hasNet)
    }

    /// A scroll opens no picker, and the page may still answer the agent's click.
    func testThePersonsScrollLeavesTheNetAndTheirClickDropsIt() async throws {
        let (r, view, clock) = try await held(), point = await center(r, "b")
        let made = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0)   // never posted
        let wheel = try XCTUnwrap(made.flatMap { NSEvent(cgEvent: $0) })
        assertDone(await r.input.click(at: point))
        view.scrollWheel(with: wheel)
        XCTAssertTrue(view.hasNet)
        XCTAssertTrue(r.input.isBusy, "it still counts as the person's use")
        view.mouseDown(with: r.mouse(.leftMouseDown))
        XCTAssertFalse(view.hasNet)
        view.mouseUp(with: r.mouse(.leftMouseUp))

        r.later += .seconds(60)
        var came = false
        r.during = {
            guard r.input.pressed, !came else { return }
            came = true
            view.scrollWheel(with: wheel)
        }
        let result = await r.input.click(at: point)
        XCTAssertEqual(result, .interrupted(sent: 0))
        XCTAssertTrue(came)
        XCTAssertTrue(view.hasNet, "the page has the press")
        clock.over = true
        let ended = await until { !view.hasNet }
        XCTAssertTrue(ended, "it goes with its time")
        await has(r, "CLICKS", "1")
    }

    func testTwoBlocksDoNotShareANet() async throws {
        let (r, view, _) = try await held()
        let opened = await r.blocks.open("b", r.server.url("/page"))
        XCTAssertEqual(opened, .loaded)
        let other = try XCTUnwrap(r.blocks.view(for: "b") as? WebBlockView)
        r.box.addSubview(other)
        assertDone(await r.input.click(at: await center(r, "b")))
        XCTAssertTrue(view.hasNet)
        XCTAssertTrue(other.window === r.window)
        other.keyDown(with: r.letter())
        other.keyUp(with: r.letter(.keyUp))
        XCTAssertTrue(view.hasNet, "the person used the other block")
    }

    /// Clicks, text, keys, hover, size and the news about the key window reach the page as before.
    func testThePageWorksWhileTheNetIsUp() async throws {
        let (r, view, _) = try await held(), point = await center(r, "b")
        let ratio = await js(view, "devicePixelRatio+' '+document.visibilityState")
        assertDone(await r.input.click(at: point))
        XCTAssertTrue(view.hasNet)
        let stopped = await stops(view, r.window)   // with the real call that makes WebKit end it
        XCTAssertTrue(stopped)
        assertDone(await r.input.click(at: point), "the next click")
        await has(r, "CLICKS", "2")
        await has(r, "b.matches(':hover')", "true")
        assertDone(await r.input.click(at: await center(r, "ta")))
        assertDone(await r.input.type("ab", asKeys: true))
        assertDone(await r.input.insert("cd"))
        await has(r, "ta.value", "abcd")
        await has(r, "devicePixelRatio+' '+document.visibilityState", ratio)
        view.setFrameSize(NSSize(width: 640, height: 480))
        await has(r, "innerWidth+' '+innerHeight", "640 480")
        XCTAssertTrue(view.hasNet)
        for isKey in [true, false] {
            r.window.saysKey = isKey
            NotificationCenter.default.post(name: isKey ? NSWindow.didBecomeKeyNotification : NSWindow.didResignKeyNotification, object: r.window)
            await has(r, "document.hasFocus()", "\(isKey)")
        }
        XCTAssertTrue(view.hasNet)
        r.assertClean()
    }

    func testTheNetFollowsTheViewToAnotherWindow() async throws {
        let (r, view, _) = try await held()
        assertDone(await r.input.click(at: await center(r, "b")))
        let next = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
        next.isReleasedWhenClosed = false
        next.contentView?.addSubview(view)
        let stopped = await stops(view, next)
        XCTAssertTrue(stopped)
        XCTAssertEqual(view.window?.frame, next.frame)
        XCTAssertEqual(r.window.children, 0)
        view.removeFromSuperview()
        XCTAssertTrue(view.window == nil)
    }

    // MARK: the keyboard leaves the page while the net is up (#2981)

    /// The person had clicked into the page, then the agent clicked: the web view is the first responder and the net is up.
    private func clickedWithTheKeyboard(line: UInt = #line) async throws -> (r: InputRig, view: WebBlockView, clock: Clock) {
        let (r, view, clock) = try await held()
        try await clicksWithTheKeyboard(r, view, line: line)
        return (r, view, clock)
    }

    private func clicksWithTheKeyboard(_ r: InputRig, _ view: WebBlockView, line: UInt = #line) async throws {
        let point = await center(r, "b")
        r.personTakesTheWebView()
        assertDone(await r.input.click(at: point), line: line)
        XCTAssertTrue(view.hasNet, line: line)
        XCTAssertTrue(r.window.firstResponder === view, line: line)
    }

    /// Inside its expression XCTest turns an exception of AppKit into a failure of the row, with its text.
    private func raisesNothing(_ name: String = "", line: UInt = #line, _ act: @MainActor () -> Void) {
        func did() -> Bool { act(); return true }
        XCTAssertTrue(did(), name, line: line)
    }

    func testThePersonLeavesThePageWhileTheNetIsUp() async throws {
        let (r, view, clock) = try await clickedWithTheKeyboard()
        defer { r.input.dropNet() }
        XCTAssertTrue(r.window.makeFirstResponder(r.recorder))
        XCTAssertTrue(r.window.firstResponder === r.recorder)
        XCTAssertTrue(view.hasNet, "the page may still answer the agent's click")
        let stopped = await stops(view, r.window)
        XCTAssertTrue(stopped)
        clock.over = true
        let ended = await until { !view.hasNet }
        XCTAssertTrue(ended, "it goes with its time")
        r.personTakesTheWebView()
        XCTAssertTrue(r.window.makeFirstResponder(r.recorder), "and once more without a net")
    }

    func testThePageIsTakenOutWhileItHasTheKeyboardAndTheNetIsUp() async throws {
        let (r, view, _) = try await clickedWithTheKeyboard()
        defer { r.input.dropNet() }
        raisesNothing("the view") { view.removeFromSuperview() }
        XCTAssertFalse(r.window.firstResponder === view)
        XCTAssertTrue(view.window == nil)
        r.box.addSubview(view)
        let stopped = await stops(view, r.window)
        XCTAssertTrue(stopped, "back in the window")
        try await clicksWithTheKeyboard(r, view)
        raisesNothing("all of the window's content") { r.window.contentView = nil }
        XCTAssertFalse(r.window.firstResponder === view)
    }

    func testThePageIsHiddenWhileItHasTheKeyboardAndTheNetIsUp() async throws {
        let (r, view, _) = try await clickedWithTheKeyboard()
        defer { r.input.dropNet() }
        raisesNothing("the view") { view.isHidden = true }
        XCTAssertFalse(view.hasKeyboard)
        XCTAssertTrue(view.hasNet)
        view.isHidden = false
        try await clicksWithTheKeyboard(r, view)
        raisesNothing("what it is in") { r.box.isHidden = true }
        XCTAssertFalse(view.hasKeyboard)
        XCTAssertTrue(view.hasNet)
    }

    func testTheWindowClosesWhileThePageHasTheKeyboardAndTheNetIsUp() async throws {
        let (r, view, _) = try await clickedWithTheKeyboard()
        defer { r.input.dropNet() }
        raisesNothing { r.window.close() }
        raisesNothing("then the keyboard goes") { _ = r.window.makeFirstResponder(nil) }
        XCTAssertFalse(view.hasKeyboard)
    }

    func testThePageMovesToAnotherWindowWithTheKeyboardWhileTheNetIsUp() async throws {
        let (r, view, _) = try await clickedWithTheKeyboard()
        defer { r.input.dropNet() }
        let next = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
        next.isReleasedWhenClosed = false
        raisesNothing { next.contentView?.addSubview(view) }
        XCTAssertFalse(r.window.firstResponder === view)
        let stopped = await stops(view, next)
        XCTAssertTrue(stopped)
        view.removeFromSuperview()
    }

    /// The way WebKit goes for a Tab past the page's last or first field: it asks the view's window.
    func testTabLeavesThePageWhileTheNetIsUp() async throws {
        let (r, view, _) = try await clickedWithTheKeyboard()
        defer { r.input.dropNet() }
        raisesNothing("Tab") { view.window?.selectKeyView(following: view) }
        XCTAssertTrue(r.window.firstResponder === r.after)
        try await clicksWithTheKeyboard(r, view)
        raisesNothing("Shift-Tab") { view.window?.selectKeyView(preceding: view) }
        XCTAssertTrue(r.window.firstResponder === r.before)
        XCTAssertTrue(view.hasNet)
    }

    /// A window that does not drop the net first, as `mayTakeKeyboard` does.
    func testAPlainWindowGivesThePageTheKeyboardWhileTheNetIsUp() async throws {
        let (r, view, _) = try await held()
        defer { r.input.dropNet() }
        let plain = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        plain.isReleasedWhenClosed = false
        plain.contentView?.addSubview(view)
        assertDone(await r.input.click(at: await center(r, "b")))
        XCTAssertTrue(view.hasNet)
        raisesNothing("to the page") { _ = plain.makeFirstResponder(view) }
        raisesNothing("and away") { _ = plain.makeFirstResponder(nil) }
        XCTAssertFalse(view.hasKeyboard)
        view.removeFromSuperview()
    }

    /// The other window the view names: while WebKit is told of a focus, before the agent's first event.
    func testTheKeyboardAndThePageMoveWhileTheStandInIsUp() async throws {
        func check(_ name: String, _ act: @escaping @MainActor (InputRig, WebBlockView) -> Void) async throws {
            let (r, view, _) = try await held(), point = await center(r, "b")
            var came = false
            r.during = {
                guard !came else { return }
                came = true
                XCTAssertTrue(view.window is WebStandInWindow, name)
                self.raisesNothing(name) { act(r, view) }
                XCTAssertFalse(view.hasKeyboard, name)
            }
            _ = await r.input.click(at: point)
            XCTAssertTrue(came, name)
            r.during = nil
            r.input.dropNet()
        }
        try await check("in and out") { r, _ in
            r.personTakesTheWebView()
            XCTAssertTrue(r.window.makeFirstResponder(r.recorder))
        }
        try await check("taken out") { $1.removeFromSuperview() }
        try await check("hidden") { $1.isHidden = true }
        try await check("closed") { r, _ in r.window.close() }
        try await check("Tab") { r, _ in _ = r.window.makeFirstResponder(r.before); r.window.selectNextKeyView(nil) }
    }

    func testADroppedViewIsFreedWithItsNet() async throws { try await checkFreed(asks: false) }
    func testADroppedViewIsFreedWhileTheQuestionIsOut() async throws { try await checkFreed(asks: true) }

    private func checkFreed(asks: Bool) async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), clock = Clock(), questions = Questions()
        site.page("/page", asks ? Self.hanging + "<script>onclick=()=>hang('click')</script>" : Self.page)
        var b: WebBlocks? = blocks(proxy.proxy)
        _ = await b?.open("a", local.url("/page"))
        let view = WebWeak(b?.view(for: "a")), window = hiddenWindow(b?.view(for: "a"))
        do {
            let input = try XCTUnwrap(b?.input(for: "a"))
            input.guards.add = { _ in NSObject() }
            input.guards.remove = { _ in }
            clock.hold(input)
            questions.count(input)
            assertDone(await input.click(at: NSPoint(x: 20, y: 20)))
        }
        if asks {
            let busy = await hangs(local, "click")
            XCTAssertTrue(busy)
            clock.over = true
            let asked = await until { questions.asked == 1 }
            XCTAssertTrue(asked)
        }
        XCTAssertEqual((view.object as? WebBlockView)?.hasNet, true)
        b = nil
        window.contentView = nil
        let freed = await until { view.object == nil }
        XCTAssertTrue(freed)
        XCTAssertEqual(clock.over, asks)
    }
}
