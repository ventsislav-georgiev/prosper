import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// A window as #2791's pane will have it: it asks the engine before the web view may take the keyboard. Never shown.
@MainActor final class InputWindow: NSWindow {
    var personAsks = false, refused = 0
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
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

@MainActor final class InputRig {
    let box = InputBox(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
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
        box.addSubview(recorder)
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

    /// No monitor is left, the view's own chain is back and the keyboard never moved.
    func assertClean(line: UInt = #line) {
        XCTAssertEqual(added, removed, "a monitor is left", line: line)
        if let view { XCTAssertTrue(view.nextResponder === view.superview, "the chain is not the normal one", line: line) }
        XCTAssertTrue(window.firstResponder === recorder, line: line)
        XCTAssertEqual(recorder.lost, 0, line: line)
        XCTAssertEqual(recorder.saw, [], line: line)
    }

    func mouse(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: 700, y: 20), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    }
    func letter(_ type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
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

    // MARK: the guards

    /// The app is not active here, so an unused key only passes NSApp.sendEvent, where a local monitor sees it.
    func testTheRealMonitorDropsAKeyThatComesBack() async throws {
        let r = try await rig(), dropped = WebBox(0)
        _ = NSApplication.shared
        r.input.guards.add = { h in
            NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { e in
                let out = h(e)
                if out == nil { dropped.value += 1 }
                return out
            }
        }
        r.input.guards.remove = { NSEvent.removeMonitor($0) }
        await focus(r, "body")
        assertDone(await r.input.type("x", asKeys: true))
        XCTAssertEqual(dropped.value, 1, "dropped before the action answered")
        await focus(r, "i")
        assertDone(await r.input.type("x", asKeys: true))
        XCTAssertEqual(dropped.value, 1, "the page used this one")
        r.assertClean()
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

    func testNothingIsGuardedWhileThePersonHasTheWebView() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view))
        await focus(r, "ta")
        var normal = true
        r.during = { normal = normal && view.nextResponder === view.superview && view.window === r.window }
        assertDone(await r.input.type("x", asKeys: true))
        assertDone(await r.input.insert("y"))
        await has(r, "ta.value", "xy")
        XCTAssertTrue(normal, "the person's own unused keys go their normal way")
        XCTAssertEqual(r.added, 0)
        XCTAssertTrue(r.window.firstResponder === view)
    }

    /// The person clicks into the web view in the middle of an action: from then on the chain is theirs.
    func testTheChainIsBackAsSoonAsThePersonTakesTheWebView() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        await focus(r, "ta")
        var taken = false
        r.during = {
            guard !taken, r.input.guards.sent.last != nil else { return }
            taken = true
            r.window.personAsks = true
            XCTAssertFalse(view.nextResponder === view.superview)
            XCTAssertTrue(r.window.makeFirstResponder(view))
            XCTAssertTrue(view.nextResponder === view.superview)
        }
        assertDone(await r.input.type("xy", asKeys: true))
        XCTAssertTrue(taken)
        XCTAssertTrue(view.nextResponder === view.superview)
        XCTAssertEqual(r.added, r.removed)
    }

    /// Only the web view answers WebKit's question; the window that routes the person's keys never names it.
    func testTellingWebKitAboutFocusDoesNotMoveTheKeyboard() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        var told = 0
        r.during = {
            XCTAssertTrue(r.window.firstResponder === r.recorder)
            if view.window !== r.window { told += 1 }
        }
        let point = await center(r, "i")
        assertDone(await r.input.click(at: point))
        assertDone(await r.input.click(at: point))
        XCTAssertEqual(told, 1, "once")
        XCTAssertTrue(view.window === r.window)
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
