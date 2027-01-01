import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// A window as #2791's pane will have it: it asks the engine before the web view may take the keyboard. Never shown.
@MainActor final class InputWindow: NSWindow {
    var personAsks = false, refused = 0
    /// Child windows it was asked to show. It shows none: #2844.
    var children = 0
    /// What it says about itself, for a row.
    var saysVisible = false, saysKey = false
    /// WebKit draws its page as one that is seen, as in the app's holder (#3692). Before the page is put in.
    var saysSeen = false
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isVisible: Bool { saysVisible || saysSeen || super.isVisible }
    override var occlusionState: NSWindow.OcclusionState { saysSeen ? .visible : super.occlusionState }
    override var isKeyWindow: Bool { saysKey || super.isKeyWindow }
    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) { children += 1 }
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        guard WebInput.mayTakeKeyboard(responder, personAsked: personAsks) else { refused += 1; return false }
        return super.makeFirstResponder(responder)
    }
}

/// Stands for the person's terminal: the first responder, which writes down everything that reaches it.
@MainActor final class InputRecorder: NSView {
    var saw: [String] = [], lost = 0
    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool { lost += 1; return super.resignFirstResponder() }
    override func keyDown(with event: NSEvent) { saw.append("down \(event.keyCode)") }
    override func keyUp(with event: NSEvent) { saw.append("up \(event.keyCode)") }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { saw.append("equivalent \(event.keyCode)"); return false }
    override func doCommand(by selector: Selector) { saw.append("command \(selector)") }
    override func cancelOperation(_ sender: Any?) { saw.append("cancel") }
    override func insertText(_ insertString: Any) { saw.append("text \(insertString)") }
}

/// The web view's superview, so its next responder by default: the way a command takes to the window and the person's view.
@MainActor final class InputBox: NSView {
    var commands: [String] = []
    override func doCommand(by selector: Selector) {
        commands.append("\(selector)")
        super.doCommand(by: selector)
    }
}

/// The keys WebKit sent through the app again.
@MainActor final class InputKeysBack {
    var dropped: [UInt16] = [], seen: [UInt16] = []
    /// Seen, but not dropped.
    var leaked: [UInt16] {
        var left = dropped
        return seen.filter { code in
            guard let i = left.firstIndex(of: code) else { return true }
            left.remove(at: i)
            return false
        }
    }
}

@MainActor final class InputRig {
    let box = InputBox(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    /// Key views before and after the web view: where a Tab that leaves the page would go.
    let before = InputRecorder(frame: NSRect(x: 800, y: 0, width: 10, height: 10)), after = InputRecorder(frame: NSRect(x: 820, y: 0, width: 10, height: 10))
    let blocks: WebBlocks, window: InputWindow, recorder: InputRecorder, input: WebInput, site: WebTestSite, server: WebTestServer
    weak var view: WebBlockView?
    var added = 0, removed = 0, handler: WebInputGuards.Handler?
    /// Added to the real clock.
    var later: Duration = .seconds(60)
    var buttons = 0
    /// Runs at every wait of an action, before the wait.
    var during: (@MainActor () async -> Void)?

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer) throws {
        (self.blocks, self.site, self.server) = (blocks, site, server)
        let view = try XCTUnwrap(blocks.view(for: "a") as? WebBlockView)
        self.view = view
        input = view.input
        window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        recorder = InputRecorder(frame: NSRect(x: 800, y: 0, width: 100, height: 600))
        window.contentView = box
        box.addSubview(view)
        for other in [recorder, before, after] { box.addSubview(other) }
        (before.nextKeyView, view.nextKeyView, after.nextKeyView, recorder.nextKeyView) = (view, after, recorder, before)
        XCTAssertTrue(window.makeFirstResponder(recorder))
        input.guards.add = { [weak self] h in self?.added += 1; self?.handler = h; return NSObject() }
        input.guards.remove = { [weak self] _ in self?.removed += 1; self?.handler = nil }
        input.now = { [weak self] in ContinuousClock.now + (self?.later ?? .zero) }
        input.buttons = { [weak self] in self?.buttons ?? 0 }
        input.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: wait)
        }
    }

    /// The person clicks into the page.
    func personTakesTheWebView() {
        window.personAsks = true
        XCTAssertTrue(window.makeFirstResponder(view))
        window.personAsks = false
    }

    /// The real local monitor under the guards, and a second one that watches. Which runs first is not fixed.
    func useTheRealMonitor(_ test: XCTestCase) -> InputKeysBack {
        let keys = InputKeysBack()
        _ = NSApplication.shared
        let watch = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { e in keys.seen.append(e.keyCode); return e }
        test.addTeardownBlock { @MainActor in if let watch { NSEvent.removeMonitor(watch) } }
        input.guards.add = { [weak self] h in
            self?.added += 1
            return NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { e in
                let out = h(e)
                if out == nil { keys.dropped.append(e.keyCode) }
                return out
            }
        }
        input.guards.remove = { [weak self] in self?.removed += 1; NSEvent.removeMonitor($0) }
        return keys
    }

    /// No monitor is left, the view's own chain is back and the keyboard never moved.
    func assertClean(webViewIsFirst: Bool = false, line: UInt = #line) {
        XCTAssertEqual(added, removed, "a monitor is left", line: line)
        if let view { XCTAssertTrue(view.nextResponder === view.superview, "the chain is not the normal one", line: line) }
        XCTAssertTrue(window.firstResponder === (webViewIsFirst ? view : recorder), "\(String(describing: window.firstResponder))", line: line)
        XCTAssertEqual(recorder.lost, webViewIsFirst ? 1 : 0, line: line)
        XCTAssertEqual(recorder.saw + before.saw + after.saw, [], line: line)
    }

    func mouse(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: 700, y: 20), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    }
    func letter(_ type: NSEvent.EventType = .keyDown, _ text: String = "x", code: UInt16 = 7) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }
    /// A key of the person.
    func person(_ text: String, code: UInt16) {
        view?.keyDown(with: letter(.keyDown, text, code: code))
        view?.keyUp(with: letter(.keyUp, text, code: code))
    }
}

@MainActor class WebInputTestCase: WebBlockTestCase {
    static let page = """
    <!doctype html><meta charset=utf-8><title>input</title><style>body{margin:8px}input,textarea,button,#ce{display:block;margin:6px 0;width:300px;height:30px}</style>
    <form id=f><input id=i><button id=sub>Send</button></form><button id=b type=button>Go</button><textarea id=ta></textarea><div id=ce contenteditable></div>
    <script>
    var LOG=[],SUB=0,CLICKS=0;
    for(const t of ['keydown','keyup','beforeinput','input','focus','blur','mousedown','mouseup','click'])
      window.addEventListener(t,e=>{LOG.push((e.isTrusted?'':'!')+t+'@'+(e.target.id||e.target.nodeName||'window')+(e.key?'='+e.key:''));if(t==='click'&&e.target.id==='b')CLICKS++},true);
    f.addEventListener('submit',e=>{SUB++;e.preventDefault()});
    function val(e){return 'value' in e?e.value:e.innerText}
    </script>
    """

    /// Block "a" shows `Self.page` in a window whose first responder is the recorder.
    func rig(_ html: String = WebInputTestCase.page) async throws -> InputRig {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/page", html)
        site.page("/two", "<title>two</title>")
        let opened = await b.open("a", local.url("/page"))
        XCTAssertEqual(opened, .loaded)
        let rig = try InputRig(blocks: b, site: site, server: local)
        addTeardownBlock { @MainActor in b.closeAll(); rig.during = nil }
        return rig
    }

    func center(_ rig: InputRig, _ id: String) async -> NSPoint {
        let text = await js(rig.view, "(r=>(r.left+r.width/2)+' '+(r.top+r.height/2))(document.getElementById('\(id)').getBoundingClientRect())")
        let n = text.split(separator: " ").compactMap { Double($0) }
        return NSPoint(x: n.first ?? -1, y: n.last ?? -1)
    }

    func has(_ rig: InputRig, _ expression: String, _ value: String, _ note: String = "", line: UInt = #line) async {
        let met = await until(.seconds(5)) { await self.js(rig.view, expression) == value }
        let now = met ? "" : await js(rig.view, "\(expression)+'   '+LOG.join(' ')")
        XCTAssertTrue(met, "\(note) \(expression) is \(now)", line: line)
    }

    func focus(_ rig: InputRig, _ id: String) async {
        _ = await js(rig.view, "(document.activeElement.blur(),\(id == "body" ? "0" : "\(id).focus()"),LOG=[],1)")
    }

    func assertDone(_ result: WebInputResult, _ note: String = "", line: UInt = #line) { XCTAssertEqual(result, .done, note, line: line) }
}

/// #2820: what an action does to the page, and that the person's keyboard never notices. #2793a's measurements as rows.
@MainActor final class WebInputTests: WebInputTestCase {
    func testAClickFocusesThePageAndTheKeyboardStays() async throws {
        let r = try await rig()
        for id in ["i", "ta", "ce"] {
            assertDone(await r.input.click(at: await center(r, id)), id)
            await has(r, "document.activeElement.id", id)
            await has(r, "LOG.includes('focus@\(id)')", "true", "the page hears of it")
        }
        await has(r, "LOG.includes('blur@i') && LOG.includes('blur@ta')", "true")
        assertDone(await r.input.click(at: await center(r, "b")))
        await has(r, "CLICKS", "1")
        await has(r, "LOG.some(e=>e.startsWith('!'))", "false", "every event is trusted")
        XCTAssertGreaterThan(r.window.refused, 0, "WebKit asked for the keyboard")
        r.assertClean()
        for point in [NSPoint(x: -1, y: 5), NSPoint(x: 5, y: 5000), NSPoint(x: CGFloat.nan, y: 5)] {
            let outside = await r.input.click(at: point)
            XCTAssertEqual(outside, .refused("outside the page"))
        }
    }

    func testTextReachesEveryKindOfField() async throws {
        let r = try await rig()
        for (id, text) in [("i", "é 日本 👍 x\ty"), ("ta", "é 日本 👍 x\ty\nz"), ("ce", "é 日本 👍 x\nz")] {
            assertDone(await r.input.click(at: await center(r, id)), id)
            await has(r, "document.activeElement.id", id)
            assertDone(await r.input.insert(text), id)
            await has(r, "val(\(id))==='\(text.replacing("\n", with: "\\n").replacing("\t", with: "\\t"))'", "true", id)
        }
        await has(r, "LOG.some(e=>e.startsWith('!')||e.startsWith('key'))", "false")

        let family = "👨‍👩‍👧‍👦", long = String(repeating: "a", count: 199) + family + String(repeating: "b", count: 201)
        await focus(r, "i")
        _ = await js(r.view, "(i.value='',1)")
        assertDone(await r.input.insert(long))
        await has(r, "i.value==='\(long)'", "true")
        await has(r, "LOG.filter(e=>e.startsWith('input@')).length", "3", "pieces of 200 characters")
        let big = await r.input.insert(String(repeating: "é", count: 8193)), none = await r.input.insert("")
        XCTAssertEqual(big, .refused("more than 16 KB"))
        XCTAssertEqual(none, .done)
        r.assertClean()
    }

    func testEveryKeyReachesThePageAndNeverTheRecorder() async throws {
        let r = try await rig()
        let names: [WebKey: String] = [.enter: "Enter", .tab: "Tab", .escape: "Escape", .backspace: "Backspace", .left: "ArrowLeft",
                                       .right: "ArrowRight", .up: "ArrowUp", .down: "ArrowDown"]
        XCTAssertEqual(names.count, WebKey.allCases.count)
        for place in ["body", "i", "b", "ta"] {   // used in some, unused in others
            for key in WebKey.allCases {
                await focus(r, place)
                assertDone(await r.input.press(key), "\(place) \(key)")
                await has(r, "LOG.some(e=>e.startsWith('keydown@')&&e.endsWith('=\(names[key]!)'))", "true", "\(place) \(key)")
                await has(r, "LOG.some(e=>e.startsWith('!'))", "false", "\(place) \(key)")
            }
        }
        await has(r, "SUB+' '+CLICKS", "1 1", "Enter sent the form and pressed the button")
        await focus(r, "i")
        _ = await js(r.view, "(i.value='abc',i.setSelectionRange(3,3),1)")
        assertDone(await r.input.press(.left))
        assertDone(await r.input.press(.backspace))
        await has(r, "i.value", "ac")
        r.assertClean()
        XCTAssertEqual(r.box.commands, [], "no command went up to the window")
    }

    func testEscapeAsACommandEndsInTheGuard() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        await focus(r, "body")
        assertDone(await r.input.press(.escape))
        await has(r, "LOG.includes('keyup@BODY=Escape')", "true")
        r.assertClean()
        XCTAssertEqual(r.box.commands, [])
        // The control: the same key without the guards goes up the responder chain.
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let e = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: r.window.windowNumber, context: nil, characters: "\u{1b}",
                                                   charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            if type == .keyDown { view.keyDown(with: e) } else { view.keyUp(with: e) }
        }
        let leaked = await until(.seconds(5)) { r.box.commands.contains("cancelOperation:") }
        XCTAssertTrue(leaked, "the control did not arrive, so this row proves nothing")
    }

    func testTypeSendsAKeyPerLetter() async throws {
        let r = try await rig()
        await focus(r, "ta")
        assertDone(await r.input.type("aZ1 !~é\n/", asKeys: true))
        await has(r, "ta.value==='aZ1 !~é\\n/'", "true")
        await has(r, "LOG.filter(e=>e.startsWith('keydown')).map(e=>e.split('=')[1]).join('|')", "a|Z|1| |!|~|Enter|/", "é has no key of its own")
        await focus(r, "i")
        assertDone(await r.input.type("no keys", asKeys: false))
        await has(r, "i.value+LOG.some(e=>e.startsWith('key'))", "no keysfalse")
        r.assertClean()
    }

    // MARK: the question before a key

    func testEveryKeyButTabAndEscapeIsAskedFor() async throws {
        let r = try await rig()
        var asked = 0
        let question: WebInput.Question = { asked += 1; return .success(false) }
        await focus(r, "ta")
        assertDone(await r.input.type("a é\n\t", asKeys: true, opensPanel: question))
        XCTAssertEqual(asked, 4)
        await focus(r, "ta")
        assertDone(await r.input.type("ab", asKeys: false, opensPanel: question))
        for key in [WebKey.tab, .escape] { assertDone(await r.input.press(key, opensPanel: question)) }
        XCTAssertEqual(asked, 4, "text is no key, and these two open nothing")
        await focus(r, "ta")
        for key in [WebKey.enter, .backspace, .left, .right, .up, .down] { assertDone(await r.input.press(key, opensPanel: question)) }
        XCTAssertEqual(asked, 10)
        r.assertClean()
    }

    func testWhatHappensWhileTheQuestionRuns() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        /// Types four letters; `then` runs in the question before letter `at`.
        func type(at: Int, replacing: Bool = false, _ then: @escaping WebInput.Question) async -> WebInputResult {
            r.later += .seconds(60)
            _ = await js(view, "(ta.value='old',1)")
            await focus(r, "ta")
            var asked = 0
            return await r.input.type("abcd", asKeys: true, replacing: replacing) {
                asked += 1
                return asked == at ? await then() : .success(false)
            }
        }
        let person: WebInput.Question = { view.mouseUp(with: r.mouse(.leftMouseUp)); return .success(true) }
        let acted = await type(at: 3, person)
        XCTAssertEqual(acted, .interrupted(sent: 2), "the person comes before the answer")
        await has(r, "LOG.filter(e=>e.startsWith('keydown')).length", "2")
        let replaced = await type(at: 3, replacing: true, person)
        XCTAssertEqual(replaced, .interrupted(sent: 2))
        await has(r, "ta.value", "ab")
        let first = await type(at: 1, replacing: true, person)
        XCTAssertEqual(first, .interrupted(sent: 0))
        await has(r, "ta.value+(ta.selectionEnd-ta.selectionStart)", "old0", "a letter of the person would replace a selection")

        let yes = await type(at: 3) { .success(true) }, none = await type(at: 1) { .success(true) }, failed = await type(at: 3) { .failure(.unresponsive) }
        XCTAssertEqual([yes, none, failed], [.withheld(nil, sent: 2), .withheld(nil, sent: 0), .withheld(.unresponsive, sent: 2)])
        await has(r, "LOG.filter(e=>e.startsWith('keydown')).length", "2")
        r.assertClean()
        let gone = await type(at: 3) {
            _ = await r.blocks.open("a", r.server.url("/two"))
            return .success(false)
        }
        XCTAssertEqual(gone, .gone)
        r.assertClean()
    }

    // MARK: the guards

    /// The app is not active here, so an unused key only passes NSApp.sendEvent, where a local monitor sees it.
    func testTheRealMonitorDropsAKeyThatComesBack() async throws {
        let r = try await rig(), keys = r.useTheRealMonitor(self)
        await focus(r, "body")
        assertDone(await r.input.type("x", asKeys: true))
        XCTAssertEqual(keys.dropped, [7], "dropped before the action answered")
        await focus(r, "i")
        assertDone(await r.input.type("x", asKeys: true))
        XCTAssertEqual(keys.dropped, [7], "the page used this one")
        XCTAssertEqual(keys.leaked, [])
        r.assertClean()
    }

    /// With an input method the up can be done before the down.
    func testTheGuardsWaitForTheDownAndTheUp() async throws {
        let r = try await rig(), guards = r.input.guards
        var down: NSEvent? = autoreleasepool { r.letter() }
        guards.sent = [.init(down: down, up: nil)]
        XCTAssertFalse(guards.answered)
        XCTAssertTrue(guards.keyIsOut)
        down = nil
        XCTAssertTrue(guards.answered && !guards.keyIsOut)
        let up = autoreleasepool { r.letter(.keyUp) }
        guards.sent = [.init(down: nil, up: up)]
        XCTAssertTrue(!guards.answered && !guards.keyIsOut, "a command is the person's now")
        guards.sent = []
        _ = up
    }

    /// The app's own changes are free but for the time an agent's Tab is out in that window.
    func testOnlyATabThatIsOutHoldsTheKeyboard() async throws {
        let r = try await rig(), elsewhere = NSView(), window = hiddenWindow(elsewhere)
        for (key, free) in [(WebKey.right, true), (.tab, false)] {
            await focus(r, "ta")
            var out = 0
            r.during = {
                guard r.input.guards.keyIsOut else { return }
                out += 1
                XCTAssertEqual(WebInput.mayTakeKeyboard(r.after, personAsked: false), free, "\(key)")
                XCTAssertTrue(WebInput.mayTakeKeyboard(r.after, personAsked: true))
                XCTAssertTrue(WebInput.mayTakeKeyboard(elsewhere, personAsked: false), "another window")
            }
            assertDone(await r.input.press(key))
            XCTAssertGreaterThan(out, 0)
            XCTAssertTrue(WebInput.mayTakeKeyboard(r.after, personAsked: false))
        }
        XCTAssertTrue(elsewhere.window === window)
        r.assertClean()
    }

    /// WebKit asks the window for the next key view when Tab leaves the page's last field.
    func testTheAgentsTabAtTheLastFieldMovesNoKeyboard() async throws {
        for webViewIsFirst in [false, true] {
            for recalculated in [false, true] {
                let r = try await rig(), view = try XCTUnwrap(r.view)
                if recalculated { r.window.recalculateKeyViewLoop() }
                if webViewIsFirst { r.personTakesTheWebView() }
                for turn in 1...3 {
                    await focus(r, "ce")
                    assertDone(await r.input.press(.tab))
                    await has(r, "document.activeElement.id", "", "the page's field is left, turn \(turn)")
                    XCTAssertTrue(r.window.firstResponder === (webViewIsFirst ? view : r.recorder), "first \(webViewIsFirst), recalculated \(recalculated), turn \(turn), after \(r.window.firstResponder === r.after)")
                    r.assertClean(webViewIsFirst: webViewIsFirst)
                }
                XCTAssertEqual(r.box.commands, [])
                if recalculated { continue }
                // The control: the person's own Tab moves on.
                await focus(r, "ce")
                r.person("\t", code: 48)
                let moved = await until(.seconds(5)) { r.window.firstResponder === r.after }
                XCTAssertTrue(moved, "the control did not move, so this row proves nothing")
            }
        }
    }

    func testTheMonitorDropsTheAgentsObjectsAndNothingElse() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        var checked = 0
        await focus(r, "ta")
        r.during = {
            guard let sent = r.input.guards.sent.last, let down = sent.down, let h = r.handler else { return }
            checked += 1
            XCTAssertTrue(h(down) == nil)
            let person = r.letter()   // the same key in every field, but another object
            XCTAssertTrue(h(person) === person)
            XCTAssertFalse(view.nextResponder === view.superview, "both guards together")
        }
        assertDone(await r.input.type("x", asKeys: true))
        r.during = nil
        XCTAssertGreaterThan(checked, 0)
        r.assertClean()
    }

    /// The window of a clicked page need not be the key window: the person may type elsewhere. So the agent's keys stay
    /// guarded, and the person's own go their normal way, also in the middle of an action.
    func testWithTheWebViewAsFirstResponderOnlyTheAgentsKeysAreDropped() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view), keys = r.useTheRealMonitor(self)
        r.personTakesTheWebView()
        for key in [WebKey.enter, .down, .escape, .tab] {
            await focus(r, "body")
            assertDone(await r.input.press(key), "\(key)")
        }
        XCTAssertTrue(keys.dropped.contains(36) && keys.dropped.contains(125), "\(keys.dropped)")
        XCTAssertEqual(keys.leaked, [])
        XCTAssertEqual(r.box.commands, [])
        r.assertClean(webViewIsFirst: true)

        await focus(r, "body")
        var typed = false
        r.during = {
            guard !typed, r.input.guards.keyIsOut else { return }
            typed = true
            r.person("\u{1b}", code: 53)
            r.person("x", code: 7)
            // The action waits here, so all of this passes the guards.
            let through = await self.until(.seconds(5)) { r.box.commands == ["cancelOperation:"] && keys.leaked.contains(7) }
            XCTAssertTrue(through, "\(r.box.commands) \(keys.leaked)")
            XCTAssertFalse(view.nextResponder === view.superview, "the guards are on")
        }
        let escape = await r.input.type("zz", asKeys: true)
        XCTAssertEqual(escape, .interrupted(sent: 1))
        XCTAssertTrue(typed)
        XCTAssertFalse(keys.leaked.contains(6), "the agent's z")
        r.assertClean(webViewIsFirst: true)
    }

    /// The person clicks into the web view in the middle of an action: the agent's key that is out stays the agent's.
    func testTheGuardsStayWhenThePersonTakesTheWebView() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        await focus(r, "body")
        var taken = false
        r.during = {
            guard !taken, r.input.guards.keyIsOut else { return }
            taken = true
            r.personTakesTheWebView()
            XCTAssertFalse(view.nextResponder === view.superview)
        }
        assertDone(await r.input.press(.escape))
        XCTAssertTrue(taken)
        XCTAssertEqual(r.box.commands, [])
        r.assertClean(webViewIsFirst: true)
    }

    func testAMoveToAnotherSuperviewKeepsTheGuards() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view), other = InputBox(frame: r.box.frame)
        r.box.addSubview(other)
        await focus(r, "body")
        var moved = false
        r.during = {
            guard !moved else { return }
            moved = true
            other.addSubview(view)
            XCTAssertTrue(view.superview === other)
            XCTAssertFalse(view.nextResponder === other, "guarded at once")
        }
        assertDone(await r.input.press(.escape))
        XCTAssertTrue(moved)
        XCTAssertEqual(r.box.commands + other.commands, [])
        r.assertClean()   // the chain leads to the new superview
    }

    /// Only the web view answers WebKit's question; the window that routes the person's keys never names it.
    func testTellingWebKitAboutFocusDoesNotMoveTheKeyboard() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        var told = 0
        r.during = {
            XCTAssertTrue(r.window.firstResponder === r.recorder)
            if view.window?.firstResponder === view { told += 1 }
        }
        let point = await center(r, "i")
        assertDone(await r.input.click(at: point))
        assertDone(await r.input.click(at: point))
        XCTAssertEqual(told, 1, "once")
        XCTAssertTrue(view.window?.firstResponder === r.recorder)
        XCTAssertTrue(view.realWindow === r.window)
        r.assertClean()
    }

    func testWhoMayTakeTheKeyboard() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view), inner = NSView()
        view.addSubview(inner)
        for responder in [view, inner] {
            XCTAssertFalse(WebInput.mayTakeKeyboard(responder, personAsked: false))
            XCTAssertTrue(WebInput.mayTakeKeyboard(responder, personAsked: true))
        }
        for responder in [r.recorder, r.window, nil] as [NSResponder?] {
            XCTAssertTrue(WebInput.mayTakeKeyboard(responder, personAsked: false))
        }
        inner.removeFromSuperview()
    }
}
