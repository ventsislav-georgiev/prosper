import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
import ProsperBlockCore
@testable import ProsperWebBlock

@MainActor private final class TakingHost: WebBlockHost {
    var ended: Set<String> = []
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
    func hasEnded(session: String) -> Bool { ended.contains(session) }
}

@MainActor private final class TakingRig {
    let blocks: WebBlocks, host = TakingHost(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    /// Added to the real clock of the page.
    var later: Duration = .seconds(60)
    var buttons = 0
    /// Runs at every wait of an action on the page, before the wait.
    var during: (@MainActor () async -> Void)?
    var id = "w-none"

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer) {
        (self.blocks, self.site, self.server) = (blocks, site, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    /// Puts the page in a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { [weak self] in self?.buttons ?? 0 }
        input.now = { [weak self] in ContinuousClock.now + (self?.later ?? .zero) }
        input.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: wait)
        }
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    var taking: BlockTaking? { commands.owners[id]?.taking }
    /// What the pane reads.
    var number: Int? { commands.taking(of: id) }

    /// On this block unless `args` names another.
    func send(_ command: String, _ args: [String: Any] = [:], from: String = "api") async throws -> ControlReply {
        let args = command == "web.list" ? args : args.merging(["block": id]) { given, _ in given }
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": from] as [String: Any]))
    }

    /// #2953: the steps of one web.steps.
    func steps(_ steps: [[String: Any]]) async throws -> ControlReply { try await send("web.steps", ["steps": steps]) }
    func typing(_ args: [String: Any]) -> [String: Any] { ["type": args] }

    func mouse(_ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: try view().convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1))
    }

    func click(_ point: NSPoint, clicks: Int = 1) throws {
        try view().mouseDown(with: mouse(.leftMouseDown, point, clicks: clicks))
        try view().mouseUp(with: mouse(.leftMouseUp, point, clicks: clicks))
    }

    /// `ends`: the button goes up.
    func drag(from: NSPoint, to: NSPoint, ends: Bool = true) throws {
        try view().mouseDown(with: mouse(.leftMouseDown, from))
        for part in [0.3, 0.6, 1] {
            try view().mouseDragged(with: mouse(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)))
        }
        if ends { try view().mouseUp(with: mouse(.leftMouseUp, to)) }
    }

    func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    /// A button of the person that the page itself never gets: a real one could open a menu.
    func takes() throws { try view().input.noted(mouse(.otherMouseDown, NSPoint(x: 5, y: 5))) }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    /// The ref of the node with that label.
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .array(let all)? = self["nodes"] else { XCTFail("no nodes in \(self)", line: line); return "none" }
        for case .object(let node) in all where node["label"] == .string(name) {
            if case .string(let ref)? = node["ref"] { return ref }
        }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #2950: the person takes a page over, and only they give it back.
@MainActor final class WebTakingTests: WebBlockTestCase {
    private static let page = """
    <!doctype html><meta charset=utf-8><title>code 1234</title>
    <style>body{margin:8px}p,input,textarea,button{display:block;margin:6px 0;width:400px;height:30px;font:20px Helvetica}</style>
    <p id=p>Some words that can be selected</p><input id=i aria-label=Name value=word><button id=b aria-label=Greet onclick="CLICKS++">Greet</button>
    <textarea id=ta aria-label=Notes></textarea><div style="height:3000px"></div>
    <script>
    var LOG=[],CLICKS=0;
    for(const t of ['keydown','mousedown','mouseup','input'])window.addEventListener(t,e=>LOG.push(t),true);
    window.addEventListener('keydown',e=>{if(e.metaKey&&e.key==='k')e.preventDefault()});
    </script>
    """

    /// The session's block shows the page; `persons`: the person opened it and has not shared it.
    private func opened(persons: Bool = false, line: UInt = #line) async throws -> TakingRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), r = TakingRig(blocks: blocks(proxy.proxy), site: site, server: local)
        site.page("/page", Self.page)
        site.page("/two", "<!doctype html><title>two</title><button aria-label=Second>x</button>")
        addTeardownBlock { @MainActor in
            r.during = nil
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        let url = local.url("/page?token=1#part")
        if persons {
            guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: url) else { XCTFail("not loaded", line: line); return r }
            r.id = id
        } else {
            let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": url], "from": "api"] as [String: Any]))
            guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { XCTFail("\(reply)", line: line); return r }
            r.id = id
        }
        try r.show()
        return r
    }

    /// `x`: how far into the element, from 0 to 1.
    private func at(_ r: TakingRig, _ element: String, _ x: Double = 0.5) async throws -> NSPoint {
        let text = await js(try r.view(), "(b=>(b.left+b.width*\(x))+' '+(b.top+b.height/2))(document.getElementById('\(element)').getBoundingClientRect())")
        let n = text.split(separator: " ").compactMap { Double($0) }
        guard n.count == 2, let left = n.first, let top = n.last else { XCTFail("no place of \(element): \(text)"); return .zero }
        return NSPoint(x: left, y: top)
    }

    /// The page got so many events of a kind since `forgets`, and what our script told of them has arrived.
    private func arrived(_ r: TakingRig, _ event: String, _ count: Int = 1, line: UInt = #line) async throws {
        let view = try r.view(), met = await until(.seconds(5)) { await self.js(view, "LOG.filter(e=>e==='\(event)').length>=\(count)") == "true" }
        let log = await js(view, "LOG.join(' ')")
        XCTAssertTrue(met, "\(event): \(log)", line: line)
        try? await Task.sleep(for: .milliseconds(100))   // the script tells of a used Command key a turn later
        _ = await js(view, "1")
    }

    private func forgets(_ r: TakingRig) async throws { _ = await js(try r.view(), "LOG=[]") }

    private func assertBusy(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply.code, "busy", "\(note) \(reply)", line: line)
        XCTAssertTrue(reply.error?.contains("the person has the page") == true, "\(note) \(reply)", line: line)
    }

    private func assertDone(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply["done"], .bool(true), "\(note) \(reply)", line: line)
    }

    /// Keeps the page's one thread busy, so that a command waits for its first answer.
    private func hold(_ r: TakingRig) async throws {
        _ = await js(try r.view(), "setTimeout(()=>{const end=Date.now()+500;while(Date.now()<end);},0)")
    }

    /// Starts a command and returns once it runs on the page.
    private func starts(_ r: TakingRig, _ command: String, _ args: [String: Any] = [:]) async throws -> Task<ControlReply, any Error> {
        let task = Task { @MainActor in try await r.send(command, args) }
        let runs = await until(.seconds(5)) { r.commands.owners[r.id]?.running != nil }
        XCTAssertTrue(runs, command)
        return task
    }

    // MARK: what takes a page

    func testEachWayToTakeThePage() async throws {
        let r = try await opened(), view = try r.view()
        let button = try await at(r, "b"), field = try await at(r, "i"), words = try await at(r, "p", 0.1), notes = try await at(r, "ta")
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.webtaking.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("dropped", forType: .string)
        let ways: [(String, @MainActor () async throws -> Void)] = [
            ("a click", { try r.click(button) }),
            ("a click in a text field", { try r.click(field) }),
            ("a double click", { try r.click(words); try r.click(words, clicks: 2) }),
            ("a key", { view.keyDown(with: try r.key("x", 7)) }),
            ("another button", { try r.takes() }),
            ("a Command key the page uses", { view.keyDown(with: try r.key("k", 40, .command)) }),
            ("a drop", {
                let drag = WebDrag(board, at: view.convert(notes, to: nil))
                _ = view.draggingEntered(drag)
                let ready = await self.until(.seconds(5)) { view.draggingUpdated(drag) != [] }
                XCTAssertTrue(ready)
                XCTAssertTrue(view.prepareForDragOperation(drag) && view.performDragOperation(drag))
            }),
        ]
        for (name, act) in ways {
            XCTAssertTrue(r.number == nil, name)
            try await forgets(r)
            try await act()
            let taken = await until(.seconds(5)) { r.number != nil }
            XCTAssertTrue(taken, name)
            if name.contains("click") { try await arrived(r, "mouseup", name == "a double click" ? 2 : 1) }
            r.later += .seconds(3600)
            assertBusy(try await r.send("web.snapshot"), name)
            XCTAssertTrue(view.input.isBusy, name)
            XCTAssertTrue(r.commands.giveBack(r.id), name)
            XCTAssertFalse(r.commands.giveBack(r.id), name)
        }
    }

    /// An edit by a Command key is one of the page, though the page's own script uses no key.
    func testCommandDeleteInAFieldTakesThePage() async throws {
        let r = try await opened(), view = try r.view()
        _ = await js(view, "ta.value='some text',ta.focus(),ta.setSelectionRange(9,9)")
        view.keyDown(with: try r.key("\u{7f}", 51, .command))
        let gone = await until(.seconds(5)) { await self.js(view, "ta.value") == "" }
        XCTAssertTrue(gone)
        let taken = await until(.seconds(5)) { r.number != nil }
        XCTAssertTrue(taken)
    }

    func testWhatTakesNothing() async throws {
        let r = try await opened(), view = try r.view(), point = try await at(r, "b")
        let made = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0))   // never posted
        let wheel = try XCTUnwrap(NSEvent(cgEvent: made))
        view.scrollWheel(with: wheel)
        XCTAssertTrue(view.input.isBusy, "as before, for 3 s")
        view.mouseMoved(with: try r.mouse(.mouseMoved, point))
        view.mouseUp(with: try r.mouse(.leftMouseUp, point))
        try await arrived(r, "mouseup")
        XCTAssertEqual(r.taking?.count, 0)

        // The address row and Reload.
        let two = await r.commands.go(r.id, to: r.server.url("/two"))
        XCTAssertEqual(two, .loaded(r.id))
        XCTAssertTrue(r.commands.back(r.id))
        let back = await until { r.blocks.state(of: r.id)?.title == "code 1234" && r.commands.moves(of: r.id)?.isLoading == false }
        XCTAssertTrue(back)
        XCTAssertEqual(r.taking?.count, 0)
        r.later += .seconds(4)
        let seen = try await r.send("web.snapshot")
        assertDone(try await r.send("web.click", ["ref": seen.ref("Greet")]))
    }

    /// Zoom, find and copy, as AppKit sends them: to the views first, and on to keyDown when nobody used them.
    func testACommandKeyThePageDoesNotUseTakesNothing() async throws {
        let app = NSApplication.shared, menu = app.mainMenu
        app.mainMenu = nil   // WebKit sends an unused key through the app again
        defer { app.mainMenu = menu }
        let r = try await opened(), view = try r.view()
        r.window.contentView?.addSubview(view)
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view))
        r.window.personAsks = false
        for (text, code) in [("f", 3), ("c", 8), ("+", 24)] as [(String, UInt16)] {
            try await forgets(r)
            _ = view.performKeyEquivalent(with: try r.key(text, code, .command))
            view.keyDown(with: try r.key(text, code, .command))
            try await arrived(r, "keydown")
            XCTAssertEqual(r.taking?.count, 0, text)
            XCTAssertTrue(view.input.isBusy, "\(text): as before, for 3 s")
        }
        XCTAssertTrue(r.window.makeFirstResponder(nil))
    }

    func testASelectionLeavesThePageFreeAndThePressAfterItTakesIt() async throws {
        let r = try await opened(), view = try r.view(), from = try await at(r, "p", 0.02), to = try await at(r, "p", 0.4)
        r.buttons = 1
        try r.drag(from: from, to: to, ends: false)
        XCTAssertTrue(r.taking?.isOn == true, "from the press on")
        XCTAssertTrue(r.number == nil, "nothing to say yet")
        assertBusy(try await r.send("web.snapshot"))
        r.buttons = 0
        view.mouseUp(with: try r.mouse(.leftMouseUp, to))
        let free = await until(.seconds(5)) { r.taking?.isOn == false }
        XCTAssertTrue(free)
        let chosen = await js(view, "getSelection().toString().length>3")
        XCTAssertEqual(chosen, "true")
        let read = try await r.send("web.snapshot")
        XCTAssertTrue(read.ok, "\(read)")
        let soon = try await r.send("web.click", ["ref": read.ref("Greet")])
        XCTAssertTrue(soon.code == "busy" && soon.error?.contains("the person uses the page") == true, "\(soon)")
        r.later += .seconds(4)
        assertDone(try await r.send("web.click", ["ref": read.ref("Greet")]), "refs from before a selection stay good")

        // The agent's click was a press too: the script's count has to fit.
        r.later += .seconds(4)
        // Never a press on what is selected: that would begin a real drag.
        _ = await js(view, "getSelection().removeAllRanges()")
        try r.drag(from: to, to: from)
        let again = await until(.seconds(5)) { r.taking?.isOn == false }
        XCTAssertTrue(again)
        try await forgets(r)
        try r.click(try await at(r, "b"))
        try await arrived(r, "mouseup")
        XCTAssertTrue(r.number != nil)

        // On a page they have, a selection gives nothing back.
        _ = await js(view, "getSelection().removeAllRanges()")
        try await forgets(r)
        try r.drag(from: from, to: to)
        try await arrived(r, "mouseup")
        XCTAssertTrue(r.number != nil)
    }

    /// A press, a key and the end of the press as a selection.
    func testAKeyDuringASelectionTakesThePage() async throws {
        let r = try await opened(), view = try r.view(), to = try await at(r, "p", 0.4)
        r.buttons = 1
        try r.drag(from: try await at(r, "p", 0.02), to: to, ends: false)
        view.keyDown(with: try r.key("x", 7))
        XCTAssertTrue(r.number != nil)
        view.mouseUp(with: try r.mouse(.leftMouseUp, to))
        try await arrived(r, "mouseup")
        XCTAssertTrue(r.number != nil)
    }

    /// Most of all: what the script tells must never come from the agent's input.
    func testTheAgentsOwnInputTakesNothing() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
        for ref in ["Greet", "Name", "Greet"] { assertDone(try await r.send("web.click", ["ref": seen.ref(ref)]), ref) }
        for more in [["text": "a b\nc"], ["text": "new", "replace": true], ["text": "k f", "keys": true], ["text": "", "replace": true], ["text": "é", "key": "backspace"],
                     ["key": "left"], ["key": "enter"], ["key": "escape"], ["key": "tab"]] as [[String: Any]] {
            assertDone(try await r.send("web.type", more.merging(["ref": seen.ref("Notes")]) { a, _ in a }), "\(more)")
        }
        // Over a selection, where a click changes what is selected.
        _ = await js(view, "getSelection().selectAllChildren(p)")
        let words = await view.input.click(at: try await at(r, "p"))
        XCTAssertEqual(words, .done)
        try await arrived(r, "mouseup", 4)
        XCTAssertEqual(r.taking?.count, 0)
        XCTAssertTrue(r.taking?.isOn == false)
        let clicks = await js(view, "CLICKS")
        XCTAssertEqual(clicks, "2")
    }

    func testOnAPageThatIsNotSharedNothingIsTaken() async throws {
        let r = try await opened(persons: true), point = try await at(r, "b")
        try r.click(point)
        try await arrived(r, "mouseup")
        XCTAssertEqual(r.taking?.count, 0)
        XCTAssertFalse(r.commands.giveBack(r.id))
        r.commands.setShared(true, for: r.id)
        let read = try await r.send("web.snapshot")
        XCTAssertTrue(read.ok, "what they did before the share is not taking: \(read)")
        try r.click(point)
        XCTAssertTrue(r.taking?.isOn == true)
        r.commands.setShared(false, for: r.id)
        XCTAssertTrue(r.number == nil)
        r.commands.setShared(true, for: r.id)
        let again = try await r.send("web.snapshot")
        XCTAssertTrue(again.ok, "\(again)")
    }

    // MARK: an edit without a key (#2975)

    /// The page writes down every edit it is about to get; `personAsks` only while the row gives the view the keyboard.
    private func listens(_ r: TakingRig) async throws -> any NSTextInputClient {
        let view = try r.view()
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view))
        r.window.personAsks = false
        addTeardownBlock { @MainActor in
            view.input.dropNet()   // while it is up WebKit takes it for the window that is losing its first responder, and AppKit raises
            _ = r.window.makeFirstResponder(nil)
        }
        let listening = await js(view, "['beforeinput','compositionstart'].forEach(t=>window.addEventListener(t,e=>console.log('heard '+t),true))")
        XCTAssertEqual(listening, "undefined")
        return try XCTUnwrap(view as? any NSTextInputClient)
    }

    private let nowhere = NSRange(location: NSNotFound, length: 0)

    /// The calls that the emoji panel, dictation, an input method, a correction and the Edit menu make.
    func testAnEditWithoutAKeyTakesThePageBeforeThePageHasIt() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        let ways: [(String, String, String, @MainActor () -> Void)] = [
            ("a text", "10,10", "some wrodshi", { client.insertText("hi", replacementRange: self.nowhere) }),
            ("a composition", "10,10", "some wrodska", { client.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0), replacementRange: self.nowhere) }),
            ("a text for a range", "10,10", "SOME wrods", { client.insertText("SOME", replacementRange: NSRange(location: 0, length: 4)) }),
            ("a correction", "5,10", "some words", { _ = view.perform(#selector(NSChangeSpelling.changeSpelling(_:)), with: NSTextField(string: "words")) }),
            ("Delete", "4,10", "some", { _ = view.perform(#selector(NSText.delete(_:)), with: nil) }),
            ("delete back", "10,10", "some wrod", { view.deleteBackward(nil) }),
            ("Make Upper Case", "7,7", "some WRODS", { view.uppercaseWord(nil) }),
        ]
        for (name, place, text, act) in ways {
            _ = await js(view, "ta.value='some wrods',ta.focus(),ta.setSelectionRange(\(place)),LOG=[]")
            XCTAssertTrue(r.number == nil, name)
            let count = r.taking?.count ?? -1
            act()
            XCTAssertTrue(r.number != nil, "\(name): before the page can have it")
            XCTAssertEqual(r.taking?.count, count + 1, "\(name): once")
            assertBusy(try await r.send("web.snapshot"), name)
            let came = await until(.seconds(5)) { await self.js(view, "ta.value") == text }
            let now = await js(view, "ta.value")
            XCTAssertTrue(came, "\(name): \(now)")
            if name == "a composition" { client.unmarkText() }
            try await arrived(r, "input")
            XCTAssertTrue(r.commands.giveBack(r.id), name)
            XCTAssertFalse(r.commands.giveBack(r.id), name)
        }
        let told = try await r.send("web.console")
        XCTAssertTrue(told.ok && !"\(told)".contains("heard"), "\(told)")
        // The page does tell of what is its own.
        _ = await js(view, "ta.focus(),setTimeout(()=>document.execCommand('insertText',false,'own'),0)")
        let own = await until(.seconds(5)) { ((try? await r.send("web.console")).map { "\($0)".contains("heard beforeinput") }) == true }
        XCTAssertTrue(own)
        XCTAssertTrue(r.number == nil)
    }

    func testAnEditWithoutAKeyInAFrame() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        r.site.page("/inner", "<!doctype html><textarea id=t></textarea>")
        _ = await js(view, "(()=>{const f=document.createElement('iframe');f.id='f';f.src='/inner';document.body.prepend(f)})()")
        let isThere = await until(.seconds(5)) { await self.js(view, "!!f.contentDocument?.getElementById('t')") == "true" }
        XCTAssertTrue(isThere)
        _ = await js(view, "f.contentWindow.focus(),f.contentDocument.getElementById('t').focus()")
        client.insertText("hi", replacementRange: nowhere)
        XCTAssertTrue(r.number != nil)
        let came = await until(.seconds(5)) { await self.js(view, "f.contentDocument.getElementById('t').value") == "hi" }
        XCTAssertTrue(came)
    }

    func testAnEditWithoutAKeyOnAPageNotSharedOrTakenBefore() async throws {
        let r = try await opened(persons: true), view = try r.view(), client = try await listens(r)
        _ = await js(view, "ta.focus()")
        client.insertText("a", replacementRange: nowhere)
        try await arrived(r, "input")
        XCTAssertEqual(r.taking?.count, 0)
        r.commands.setShared(true, for: r.id)
        XCTAssertTrue(r.number == nil)
        try r.takes()
        let given = r.taking?.given
        client.insertText("b", replacementRange: nowhere)
        try await arrived(r, "input", 2)
        XCTAssertTrue(r.number != nil)
        XCTAssertEqual(r.taking?.given, given)
        XCTAssertTrue(r.commands.giveBack(r.id))
        XCTAssertFalse(r.commands.giveBack(r.id), "one turn")
    }

    /// AppKit makes the text of a key through the same call.
    func testAKeyTakesThePageOnce() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        _ = client
        _ = await js(view, "ta.focus()")
        view.keyDown(with: try r.key("x", 7))
        try await arrived(r, "input")
        XCTAssertEqual(r.taking?.count, 1)
        XCTAssertTrue(r.number != nil)
    }

    /// With the view as first responder, as when the person looks on: AppKit's calls go the same way as the person's.
    func testTheAgentsTextsAndChoicesTakeNothingWhileNobodyDoesAnything() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        _ = client
        _ = await js(view, "ta.insertAdjacentHTML('beforebegin','<select id=s aria-label=Size><option>Small<option>Large</select>')")
        let seen = try await r.send("web.snapshot")
        for more in [["text": "a b\nc"], ["text": "new", "replace": true], ["text": "k f", "keys": true], ["text": "", "replace": true], ["text": "é", "key": "backspace"]] as [[String: Any]] {
            r.later += .seconds(60)
            assertDone(try await r.send("web.type", more.merging(["ref": seen.ref("Notes")]) { a, _ in a }), "\(more)")
            XCTAssertEqual(r.taking?.count, 0, "\(more)")
        }
        r.later += .seconds(60)
        assertDone(try await r.send("web.choose", ["ref": seen.ref("Size"), "options": ["Large"]]))
        let size = await js(view, "s.value")
        XCTAssertEqual(size, "Large")
        XCTAssertEqual(r.taking?.count, 0)
        XCTAssertFalse(view.input.isBusy)
    }

    /// An input method answers a key later, so while a key of the agent is out a text can be the answer to it.
    func testATextWhileAKeyOfTheAgentIsOut() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        _ = await js(view, "ta.focus()")
        _ = await js(view, "setTimeout(()=>{const end=Date.now()+1000;while(Date.now()<end);},0)")
        let key = Task { @MainActor in await view.input.press(.left) }
        let isOut = await until(.seconds(5)) { view.input.guards.keyIsOut }
        XCTAssertTrue(isOut)
        client.insertText("x", replacementRange: nowhere)
        XCTAssertEqual(r.taking?.count, 0)
        _ = await key.value
        let isIn = await until(.seconds(5)) { !view.input.guards.keyIsOut }
        XCTAssertTrue(isIn)
        client.insertText("y", replacementRange: nowhere)
        XCTAssertEqual(r.taking?.count, 1)
    }

    /// As AppKit calls the view for the Services menu. WebKit has the methods; its Swift interface does not show them.
    private func services(_ view: WebBlockView) -> any NSServicesMenuRequestor { unsafeBitCast(view as AnyObject, to: (any NSServicesMenuRequestor).self) }

    /// #2983: nobody clicked or typed; the page chose the field itself.
    func testAServicesTextTakesThePageAndAServiceThatOnlyReadsDoesNot() async throws {
        let r = try await opened(), view = try r.view(), service = services(view)
        _ = try await listens(r)
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.webservice.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        _ = await js(view, "ta.value='some words',ta.focus(),ta.setSelectionRange(0,4),LOG=[]")
        let text = NSPasteboard.PasteboardType("NSStringPboardType")   // the one name of a text WebKit knows here
        // WebKit's app side learns of a selection a little after the page made it.
        let isRead = await until(.seconds(5)) { service.writeSelection?(to: board, types: [text]) == true && board.string(forType: .string) == "some" }
        XCTAssertTrue(isRead)
        try? await Task.sleep(for: .milliseconds(150))   // what the script tells
        _ = await js(view, "1")
        XCTAssertEqual(r.taking?.count, 0)
        XCTAssertFalse(view.input.isBusy)
        let seen = try await r.send("web.snapshot")
        XCTAssertTrue(seen.ok, "\(seen)")

        board.clearContents()
        board.setString("MANY", forType: .string)
        XCTAssertTrue(service.readSelection?(from: board) == true)
        XCTAssertTrue(r.number != nil, "before the page can have it")
        assertBusy(try await r.send("web.snapshot"))
        let came = await until(.seconds(5)) { await self.js(view, "ta.value") == "MANY words" }
        let now = await js(view, "ta.value")
        XCTAssertTrue(came, now)
        try await arrived(r, "input")
        XCTAssertEqual(r.taking?.count, 1)
    }

    /// Unlike a text of an input method it is no answer to that key.
    func testAServicesTextWhileAKeyOfTheAgentIsOut() async throws {
        let r = try await opened(), view = try r.view(), service = services(view)
        _ = try await listens(r)
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.webservice.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("MANY", forType: .string)
        _ = await js(view, "ta.focus()")
        _ = await js(view, "setTimeout(()=>{const end=Date.now()+1000;while(Date.now()<end);},0)")
        let key = Task { @MainActor in await view.input.press(.left) }
        let isOut = await until(.seconds(5)) { view.input.guards.keyIsOut }
        XCTAssertTrue(isOut)
        _ = service.readSelection?(from: board)
        XCTAssertEqual(r.taking?.count, 1)
        _ = await key.value
    }

    /// Or a page could stop the agent at will. The person's Undo of the same edit does take it.
    func testThePagesOwnEditsTakeNothing() async throws {
        let r = try await opened(), view = try r.view()
        _ = try await listens(r)
        _ = await js(view, "document.body.insertAdjacentHTML('beforeend','<form id=fo><input id=fi value=old></form><div id=ce contenteditable>rich</div>')")
        let edits = [("ta.value='set'", "ta.value", "set"), ("ta.focus(),ta.setSelectionRange(3,3),document.execCommand('insertText',false,'X')", "ta.value", "setX"),
                     ("document.execCommand('undo')", "ta.value", "set"), ("ta.select(),document.execCommand('delete')", "ta.value", ""),
                     ("ta.setRangeText('R')", "ta.value", "R"), ("fi.value='new',fo.reset()", "fi.value", "old"),
                     ("ce.focus(),getSelection().selectAllChildren(ce),document.execCommand('underline')", "ce.innerHTML", "<u>rich</u>")]
        for (script, place, text) in edits {
            _ = await js(view, "setTimeout(()=>{\(script)},0)")
            let came = await until(.seconds(5)) { await self.js(view, place) == text }
            let now = await js(view, place)
            XCTAssertTrue(came, "\(script): \(now)")
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(r.taking?.count, 0, script)
        }
        XCTAssertFalse(view.input.isBusy)
        try XCTUnwrap(view.undoManager).undo()
        let taken = await until(.seconds(5)) { r.number != nil }
        XCTAssertTrue(taken)
    }

    // MARK: a page that wrote itself anew (#2976)

    /// document.open() takes every listener of the window away, also ours. `hides`: the page then keeps the keys from ours, which
    /// come back when the document gets something to hold.
    private func rewrites(_ r: TakingRig, _ document: String = "document", times: Int = 1, hides: Bool = false, then: String = "") async throws {
        let first = hides ? "d.defaultView.addEventListener('keydown',e=>e.stopImmediatePropagation(),true);" : ""
        let view = try r.view(), text = String(decoding: try JSONEncoder().encode(Self.page), as: UTF8.self)
        _ = await js(view, "window.isAnew=false")
        _ = await js(view, "setTimeout(()=>{const d=\(document);for(let i=0;i<\(times);i++){d.open();\(first)d.write(\(text));d.close()}\(then);window.isAnew=true},0)")
        let isAnew = await until(.seconds(10)) { await self.js(view, "window.isAnew") == "true" }
        XCTAssertTrue(isAnew, document)
    }

    /// WebKit sends an unused Command key through the app again.
    private func withoutMenu() {
        let app = NSApplication.shared, menu = app.mainMenu
        app.mainMenu = nil
        addTeardownBlock { @MainActor in app.mainMenu = menu }
    }

    private let undoes = Selector(("undo:")), redoes = Selector(("redo:"))

    func testEachWayToTakeAPageThatWroteItselfAnew() async throws {
        withoutMenu()
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        var clipboard: [Selector] = []
        view.input.usesClipboard = { clipboard.append($0); return false }   // never the Mac's own
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.webtaking.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("dropped", forType: .string)
        let service = services(view)
        let edits: [Selector] = [#selector(NSText.paste(_:)), #selector(NSTextView.pasteAsPlainText(_:)), #selector(NSText.cut(_:))]
        for times in [1, 3] {
            try await rewrites(r, times: times)
            let notes = try await at(r, "ta"), button = try await at(r, "b")
            var ways: [(String, Bool, @MainActor () async throws -> Void)] = [
                ("a click", true, { try r.click(button) }),
                ("a key", true, { view.keyDown(with: try r.key("x", 7)) }),
                ("dictation", true, { client.insertText("hi", replacementRange: self.nowhere) }),
                ("Undo", true, { XCTAssertTrue(r.window.firstResponder?.tryToPerform(self.undoes, with: nil) == true) }),
                ("Redo", true, { XCTAssertTrue(r.window.firstResponder?.tryToPerform(self.redoes, with: nil) == true) }),
                ("a Command key the page uses", false, { view.keyDown(with: try r.key("k", 40, .command)) }),
                ("a drop", true, {
                    let drag = WebDrag(board, at: view.convert(notes, to: nil))
                    _ = view.draggingEntered(drag)
                    let ready = await self.until(.seconds(5)) { view.draggingUpdated(drag) != [] }
                    XCTAssertTrue(ready)
                    XCTAssertTrue(r.number == nil, "over the page is not in it")
                    XCTAssertTrue(view.prepareForDragOperation(drag) && view.performDragOperation(drag))
                }),
            ]
            ways.append(("a Service", true, { XCTAssertTrue(service.readSelection?(from: board) == true) }))
            for edit in edits { ways.append(("\(edit)", true, { _ = view.perform(edit, with: nil) })) }
            for (name, isAtOnce, act) in ways {
                let note = "\(name), written \(times) times"
                if name == "dictation" || name == "a Service" { _ = await js(view, "ta.value='',ta.focus()") }
                XCTAssertTrue(r.number == nil, note)
                try await act()
                if isAtOnce { XCTAssertTrue(r.number != nil, "\(note): before the page can have it") }
                let taken = await until(.seconds(5)) { r.number != nil }
                XCTAssertTrue(taken, note)
                let text = name == "dictation" || name == "Redo" ? "hi" : name == "Undo" ? "" : name == "a Service" ? "dropped" : nil
                if let text {
                    let isDone = await until(.seconds(5)) { await self.js(view, "ta.value") == text }
                    XCTAssertTrue(isDone, note)
                }
                try? await Task.sleep(for: .milliseconds(150))   // what the script tells of it too
                _ = await js(view, "1")
                XCTAssertTrue(r.commands.giveBack(r.id), note)
            }
        }
        XCTAssertEqual(clipboard, edits + edits)
    }

    func testUndoIsOfferedOnlyWhenThereIsSomethingToUndo() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        func isOffered(_ action: Selector) -> Bool { view.validateUserInterfaceItem(NSMenuItem(title: "", action: action, keyEquivalent: "")) }
        XCTAssertFalse(isOffered(undoes) || isOffered(redoes))
        _ = await js(view, "ta.focus()")
        client.insertText("hi", replacementRange: nowhere)
        let isIn = await until(.seconds(5)) { isOffered(self.undoes) }
        XCTAssertTrue(isIn)
        XCTAssertFalse(isOffered(redoes))
        _ = r.window.firstResponder?.tryToPerform(undoes, with: nil)
        let isOut = await until(.seconds(5)) { isOffered(self.redoes) }
        XCTAssertTrue(isOut)
    }

    func testACommandKeyNobodyUsesOnAPageThatWroteItselfAnew() async throws {
        withoutMenu()
        let r = try await opened(), view = try r.view()
        _ = try await listens(r)
        try await rewrites(r, times: 2)
        for (text, code) in [("c", 8), ("f", 3), ("+", 24)] as [(String, UInt16)] {
            let key = try r.key(text, code, .command)
            _ = view.performKeyEquivalent(with: key)
            try await arrived(r, "keydown")
            // As the app sends it on after the page did not use it.
            view.input.noted(key)
            view.input.noted(try r.key("+", 24, .command))   // AppKit tries this one for Command-=
            try await Task.sleep(for: .milliseconds(1600))   // the second after which no word counts as a used key, and the page's answer
            XCTAssertEqual(r.taking?.count, 0, text)
            try await forgets(r)
        }
    }

    /// Ours hears of no key there either, and WebKit gives up on a question with a timer after some 5.5 s.
    func testACommandKeyOnAPageWithoutScriptsTakesNothing() async throws {
        withoutMenu()
        let r = try await opened()
        _ = await r.commands.go(r.id, to: r.server.url("/raw"))
        let isThere = await until { (try? r.view())?.title == "raw" && (try? r.view())?.isLoading == false }
        XCTAssertTrue(isThere)
        let view = try r.view(), console = try XCTUnwrap(r.commands.owners[r.id]).console
        console.commandWait = { try? await Task.sleep(for: .milliseconds(100)) }
        view.keyDown(with: try r.key("c", 8, .command))
        try await Task.sleep(for: .seconds(8))
        XCTAssertEqual(r.taking?.count, 0)
        view.keyDown(with: try r.key("x", 7))
        XCTAssertTrue(r.number != nil, "their other keys take it as everywhere")
    }

    /// Two keys at once: WebKit gives the page the second one only after its answer to the first.
    func testACommandKeyOnAPageThatIsBusyTakesNothing() async throws {
        withoutMenu()
        let r = try await opened(), view = try r.view(), console = try XCTUnwrap(r.commands.owners[r.id]).console
        console.commandWait = { try? await Task.sleep(for: .milliseconds(100)) }
        _ = await js(view, "ta.focus()")
        try await hold(r)
        let agents = Task { @MainActor in await view.input.press(.left) }
        let isOut = await until(.seconds(5)) { view.input.guards.keyIsOut }
        XCTAssertTrue(isOut)
        for _ in 0..<2 { view.keyDown(with: try r.key("f", 3, .command)) }
        _ = await agents.value
        try await arrived(r, "keydown", 3)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(r.taking?.count, 0)
    }

    /// The page's own listeners come first after document.open(), and one can keep the key from ours: nobody knows what it did with it.
    func testAPageThatHidesTheirCommandKey() async throws {
        withoutMenu()
        let r = try await opened(), view = try r.view()
        for text in ["k", "f"] {
            try await rewrites(r, hides: true)
            let count = r.taking?.count ?? -1
            view.keyDown(with: try r.key(text, text == "k" ? 40 : 3, .command))
            let taken = await until(.seconds(5)) { r.number != nil }
            XCTAssertTrue(taken, text)
            XCTAssertEqual(r.taking?.count, count + 1, text)
            XCTAssertTrue(r.commands.giveBack(r.id))
        }
    }

    func testASelectionOnAPageThatWroteItselfAnew() async throws {
        let r = try await opened(), view = try r.view()
        try await rewrites(r)
        try r.drag(from: try await at(r, "p", 0.02), to: try await at(r, "p", 0.4))
        XCTAssertTrue(r.taking?.isOn == true)
        let free = await until(.seconds(5)) { r.taking?.isOn == false }
        XCTAssertTrue(free)
        let chosen = await js(view, "getSelection().toString().length>3")
        XCTAssertEqual(chosen, "true")
    }

    /// The field of the composition is gone with the old document, and its end is told by nothing else.
    func testACompositionInAPageThatWritesItselfAnew() async throws {
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        _ = await js(view, "ta.focus()")
        client.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0), replacementRange: nowhere)
        try await arrived(r, "input")
        XCTAssertTrue(r.commands.giveBack(r.id))
        r.later += .seconds(60)
        XCTAssertTrue(view.input.isBusy, "they still compose")
        try await rewrites(r)
        try? await Task.sleep(for: .milliseconds(150))
        r.later += .seconds(60)
        XCTAssertFalse(view.input.isBusy)
    }

    func testTheAgentsInputOnAPageThatWroteItselfAnewTakesNothing() async throws {
        let r = try await opened(), view = try r.view()
        _ = try await listens(r)
        try await rewrites(r, times: 2, then: ";ta.insertAdjacentHTML('beforebegin','<select id=s aria-label=Size><option>Small<option>Large</select>')")
        let seen = try await r.send("web.snapshot")
        let start = ContinuousClock.now
        assertDone(try await r.send("web.click", ["ref": seen.ref("Greet")]))
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(1400), "the end of the click was heard")
        for more in [["text": "a b"], ["text": "k f", "keys": true], ["text": "", "replace": true], ["key": "enter"]] as [[String: Any]] {
            assertDone(try await r.send("web.type", more.merging(["ref": seen.ref("Notes")]) { a, _ in a }), "\(more)")
        }
        assertDone(try await r.send("web.choose", ["ref": seen.ref("Size"), "options": ["Large"]]))
        let made = await js(view, "CLICKS+s.value")
        XCTAssertEqual(made, "1Large")
        XCTAssertEqual(r.taking?.count, 0)
    }

    /// Or a page could stop the agent at will.
    func testAPageThatWritesItselfAnewAgainAndAgainTakesNothing() async throws {
        let r = try await opened(), view = try r.view()
        _ = try await listens(r)
        try await rewrites(r, times: 50)
        _ = await js(view, "ta.focus(),document.execCommand('insertText',false,'own'),document.execCommand('undo')")
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(r.taking?.count, 0)
        XCTAssertFalse(view.input.isBusy)
        let seen = try await r.send("web.snapshot")
        assertDone(try await r.send("web.click", ["ref": seen.ref("Greet")]))
        view.keyDown(with: try r.key("k", 40, .command))
        let taken = await until(.seconds(5)) { r.number != nil }
        XCTAssertTrue(taken)
    }

    func testAFrameThatWasWrittenAnew() async throws {
        withoutMenu()
        let r = try await opened(), view = try r.view(), client = try await listens(r)
        r.site.page("/inner", "<!doctype html><p>inner</p>")
        _ = await js(view, "(()=>{const f=document.createElement('iframe');f.id='f';f.src='/inner';document.body.prepend(f)})()")
        let isThere = await until(.seconds(5)) { await self.js(view, "f.contentDocument?.body?.textContent") == "inner" }
        XCTAssertTrue(isThere)
        for (hides, text, takes) in [(false, "k", true), (false, "f", false), (true, "f", true)] {
            try await rewrites(r, "f.contentDocument", times: 2, hides: hides)
            _ = await js(view, "f.contentWindow.focus(),f.contentDocument.getElementById('ta').focus()")
            view.keyDown(with: try r.key(text, text == "k" ? 40 : 3, .command))
            let taken = await until(.milliseconds(takes ? 5000 : 1800)) { r.number != nil }
            XCTAssertEqual(taken, takes, "\(text) \(hides)")
            if taken { XCTAssertTrue(r.commands.giveBack(r.id)) }
        }
        client.insertText("hi", replacementRange: nowhere)
        XCTAssertTrue(r.number != nil)
    }

    // MARK: while it is taken

    func testEveryCommandOnATakenPageIsBusyAndSendsNothing() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot"), greet = seen.ref("Greet"), notes = seen.ref("Notes")
        guard case .picked(let pick) = await r.commands.pick(at: try await at(r, "b"), of: r.id) else { return XCTFail("no pick") }
        r.commands.offer(pick)
        try r.takes()
        r.later += .seconds(3600)
        try await forgets(r)
        for (command, args) in [("web.open", ["url": r.server.url("/two")]), ("web.reload", [:]), ("web.snapshot", [:]), ("web.screenshot", [:]), ("web.click", ["ref": greet]),
                                ("web.type", ["ref": notes, "text": "x"]), ("web.type", ["key": "tab"]), ("web.choose", ["ref": notes]), ("web.choose", ["ref": notes, "value": "x"]), ("web.wait", ["text": "words"]), ("web.wait", [:]), ("web.console", [:]), ("web.point", ["ref": greet, "note": "here"]), ("web.close", [:])] as [(String, [String: Any])] {
            assertBusy(try await r.send(command, args), command)
        }
        let log = await js(view, "LOG.length+' '+CLICKS+document.title")
        XCTAssertEqual(log, "0 0code 1234")
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertTrue(try r.view() === view)
        let picked = try await r.send("web.picked", ["pick": pick.id])
        XCTAssertTrue(picked.ok, "the person chose to give it: \(picked)")
        let other = try await r.send("web.snapshot", from: "api-qa")
        XCTAssertEqual(other.code, "gone", "another session learns nothing: \(other)")
    }

    func testTheListSaysThatAPageIsTakenAndNotWhatItShows() async throws {
        let r = try await opened(), site = "http://127.0.0.1:\(r.server.port)"
        func row() async throws -> [String: ControlJSON] {
            guard case .array(let all)? = try await r.send("web.list")["blocks"], case .object(let one)? = all.first, all.count == 1 else { XCTFail("no list"); return [:] }
            return one
        }
        let titled = await titled(r.blocks, r.id, "code 1234")
        XCTAssertTrue(titled)
        let free = try await row()
        XCTAssertEqual([free["address"], free["title"], free["taken"]], [.string(site), .string("code 1234"), nil])
        try r.takes()
        let taken = try await row()
        XCTAssertEqual([taken["address"], taken["title"], taken["taken"], taken["state"]], [.string(site), .string(""), .bool(true), .string("open")])
        r.commands.giveBack(r.id)
        let back = try await row()
        XCTAssertEqual(back, free)
    }

    // MARK: giving it back

    func testAfterGivingBackOnlyANewSnapshotWorksAndAtOnce() async throws {
        let r = try await opened(), seen = try await r.send("web.snapshot"), point = try await at(r, "b")
        guard case .picked(let before) = await r.commands.pick(at: point, of: r.id) else { return XCTFail("no pick") }
        r.commands.offer(before)
        try r.takes()
        guard case .picked(let meanwhile) = await r.commands.pick(at: point, of: r.id) else { return XCTFail("no pick") }
        r.commands.offer(meanwhile)
        XCTAssertTrue(r.commands.giveBack(r.id))
        XCTAssertTrue(r.number == nil)
        // The clock stands where the person's press was: the 3 s are not waited for.
        for ref in [seen.ref("Greet"), before.ref ?? "none"] {
            let old = try await r.send("web.click", ["ref": ref])
            XCTAssertEqual(old.code, "conflict", "\(old)")
            XCTAssertTrue(old.error?.contains("take a new snapshot") == true, "\(old)")
        }
        assertDone(try await r.send("web.click", ["ref": meanwhile.ref ?? "none"]), "what they picked while they had it")
        let new = try await r.send("web.snapshot")
        XCTAssertTrue(new.ok, "\(new)")
        assertDone(try await r.send("web.click", ["ref": new.ref("Greet")]))
    }

    func testGivingBackRacesWithANewPress() async throws {
        let r = try await opened()
        XCTAssertFalse(r.commands.giveBack(r.id), "nobody has it")
        XCTAssertFalse(r.commands.giveBack("w-000000"))
        try r.takes()
        let old = try XCTUnwrap(r.number)
        try r.takes()
        XCTAssertFalse(r.commands.giveBack(r.id, as: old), "the person went on")
        assertBusy(try await r.send("web.snapshot"))
        let now = try XCTUnwrap(r.number)
        XCTAssertGreaterThan(now, old)
        XCTAssertTrue(r.commands.giveBack(r.id, as: now))
        XCTAssertFalse(r.commands.giveBack(r.id, as: now), "twice")
        try r.takes()
        XCTAssertFalse(r.commands.giveBack(r.id, as: now), "late, after they took it again")
        XCTAssertTrue(r.number != nil)
    }

    // MARK: what runs meanwhile

    /// Also when they gave it back before the command came to it.
    func testTakenWhileACommandBegins() async throws {
        let r = try await opened(), view = try r.view()
        for back in [false, true] {
            for name in ["web.snapshot", "web.click", "web.type"] {
                let seen = try await r.send("web.snapshot")
                let args = name == "web.click" ? ["ref": seen.ref("Greet")] : name == "web.type" ? ["ref": seen.ref("Notes"), "text": "no"] : [:]
                try await hold(r)
                let runs = try await starts(r, name, args)
                try r.takes()
                if back { r.commands.giveBack(r.id) }
                let reply = try await runs.value
                if back { XCTAssertEqual(reply.code, "conflict", "\(name) \(reply)") } else { assertBusy(reply, name) }
                r.commands.giveBack(r.id)
            }
        }
        let clean = await js(view, "CLICKS+ta.value")
        XCTAssertEqual(clean, "0")
    }

    /// The command clicked a field and waits for its focus.
    func testTakenWhileAFieldIsAwaited() async throws {
        for back in [false, true] {
            let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
            _ = await js(view, "ta.onfocus=()=>ta.blur()")
            var waits = 0
            r.commands.pause = { _ in
                waits += 1
                try? r.takes()
                if back { r.commands.giveBack(r.id) }
            }
            let reply = try await r.send("web.type", ["ref": seen.ref("Notes"), "text": "no"])
            XCTAssertEqual(waits, 1)
            XCTAssertEqual(reply.result, .object(["done": .bool(false), "interrupted": .bool(true), "sent": .number(0)]), "\(back) \(reply)")
            let text = await js(view, "ta.value")
            XCTAssertEqual(text, "")
        }
    }

    func testTakenInTheMiddleOfAText() async throws {
        for back in [false, true] {
            let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
            var acted = false
            r.during = {
                if acted { return }
                let there = await self.js(view, "ta.value.length")
                if there != "0", !acted {
                    acted = true
                    try? r.takes()
                    if back { r.commands.giveBack(r.id) }
                }
            }
            let reply = try await r.send("web.type", ["ref": seen.ref("Notes"), "text": "abc", "key": "enter"])
            XCTAssertTrue(acted)
            XCTAssertEqual(reply.result, .object(["done": .bool(false), "interrupted": .bool(true), "sent": .number(3)]), "\(back) \(reply)")
            let text = await js(view, "ta.value")
            XCTAssertEqual(text, "abc", "the key was not sent")
            XCTAssertEqual(r.number == nil, back)
        }
    }

    func testAnOpenThatWouldTakeThePageAwayEnds() async throws {
        let r = try await opened(), view = try r.view()
        let opens = try await starts(r, "web.open", ["url": r.server.url("/never")])
        let asked = await until { r.server.saw("/never") > 0 }
        XCTAssertTrue(asked)
        try r.takes()
        let reply = try await opens.value
        XCTAssertEqual([reply["state"], reply["title"]], [.string("failed"), .string("")], "\(reply)")
        guard case .string(let why)? = reply["reason"] else { return XCTFail("\(reply)") }
        XCTAssertTrue(why.contains("the person has the page"), why)
        let title = await js(view, "document.title")
        XCTAssertEqual(title, "code 1234")
        XCTAssertTrue(try r.view() === view && r.number != nil)
    }

    // MARK: how long it lasts

    func testThePageClosesWhileItIsTaken() async throws {
        let r = try await opened()
        try r.takes()
        r.blocks.close(r.id)
        XCTAssertTrue(r.number == nil)
        XCTAssertFalse(r.commands.giveBack(r.id))
        let gone = try await r.send("web.snapshot")
        XCTAssertEqual(gone.code, "gone", "\(gone)")
        XCTAssertTrue(r.commands.owners[r.id] == nil)
    }

    /// #2796: only a page of an agent that nothing runs on and the person never had may be closed to save memory.
    func testAPageThePersonEverHadIsNeverSpare() async throws {
        let r = try await opened(), owner = try XCTUnwrap(r.commands.owners[r.id])
        XCTAssertTrue(r.commands.isSpare(r.id))
        XCTAssertFalse(r.commands.isSpare("w-none"))
        owner.running = WebRun()
        XCTAssertFalse(r.commands.isSpare(r.id), "a command runs")
        (owner.running, owner.moving) = (nil, WebRun())
        XCTAssertFalse(r.commands.isSpare(r.id), "it is being moved")
        owner.moving = nil
        try r.takes()
        XCTAssertFalse(r.commands.isSpare(r.id), "they have it")
        r.commands.giveBack(r.id)
        XCTAssertFalse(r.commands.isSpare(r.id), "they may have signed in")
    }

    func testTheSessionEndsWhileItIsTaken() async throws {
        let r = try await opened()
        r.host.ended = ["api"]
        XCTAssertEqual(r.commands.firstOfEnded()?.id, r.id)
        try r.takes()
        XCTAssertTrue(r.commands.firstOfEnded() == nil, "no other session gets its place")
        r.host.ended = []   // a new session of that name
        assertBusy(try await r.send("web.snapshot"))
        assertBusy(try await r.send("web.close"))
        r.host.ended = ["api"]
        r.commands.giveBack(r.id)
        XCTAssertEqual(r.commands.firstOfEnded()?.id, r.id)
    }

    func testItOutlivesAnotherPageAHiddenPaneAndACrash() async throws {
        let r = try await opened(), view = try r.view()
        try r.takes()
        view.removeFromSuperview()
        assertBusy(try await r.send("web.snapshot"), "hidden")
        r.window.contentView?.addSubview(view)
        let two = await r.commands.go(r.id, to: r.server.url("/two"))
        XCTAssertEqual(two, .loaded(r.id))
        assertBusy(try await r.send("web.snapshot"), "another page")
        try r.view().guardian.webViewWebContentProcessDidTerminate(try r.view())
        assertBusy(try await r.send("web.open", ["url": r.server.url("/two")]), "after a crash")
        XCTAssertTrue(r.number != nil)
        XCTAssertTrue(r.commands.giveBack(r.id), "a page that crashed can be given back too")
        let new = try await r.send("web.open", ["url": r.server.url("/two")])
        XCTAssertEqual(new["state"], .string("loaded"), "\(new)")
    }

    // MARK: while a command looks for what is other after it (#2839)

    /// The click was sent, so it is no error, and nothing of the page is read out. Also when they gave it back meanwhile.
    func testTakenWhileTheChangesAreRead() async throws {
        for back in [false, true] {
            let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot"), greet = try seen.ref("Greet")
            _ = await js(view, "b.onclick=()=>{CLICKS++;p.textContent='private words'}")
            r.commands.pause = { _ in
                try? r.takes()
                if back { r.commands.giveBack(r.id) }
            }
            let reply = try await r.send("web.click", ["ref": greet])
            assertDone(reply, "\(back)")
            XCTAssertEqual(reply["taken"], .bool(true), "\(back) \(reply)")
            XCTAssertTrue(reply["changes"] == nil, "\(back) \(reply)")
            XCTAssertFalse("\(reply)".contains("private"), "\(back) \(reply)")
            let clicks = await js(view, "CLICKS")
            XCTAssertEqual(clicks, "1")
            r.commands.pause = { try? await Task.sleep(for: $0) }
            r.commands.giveBack(r.id)
            let key = try await r.send("web.type", ["key": "tab"])
            assertDone(key, "\(back)")
            XCTAssertTrue(key["changes"] == nil, "what was told before is over: \(key)")
        }
    }

    func testSharingStopsWhileTheChangesAreRead() async throws {
        let r = try await opened(persons: true)
        r.commands.setShared(true, for: r.id)
        let view = try r.view(), seen = try await r.send("web.snapshot"), greet = try seen.ref("Greet")
        _ = await js(view, "b.onclick=()=>{p.textContent='private words'}")
        r.commands.pause = { _ in r.commands.setShared(false, for: r.id) }
        let reply = try await r.send("web.click", ["ref": greet])
        XCTAssertEqual(reply.code, "gone", "\(reply)")
        XCTAssertFalse("\(reply)".contains("private"), "\(reply)")
    }

    // MARK: between and during the steps of one call (#2953)

    func testTakenBetweenTwoSteps() async throws {
        for back in [false, true] {
            let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
            _ = await js(view, "b.onclick=()=>{CLICKS++;p.textContent='private words'}")
            r.commands.pause = { _ in
                try? r.takes()
                if back { r.commands.giveBack(r.id) }
            }
            let reply = try await r.steps([["click": seen.ref("Greet")], ["type": ["ref": seen.ref("Notes"), "text": "no"]]])
            XCTAssertEqual([reply["done"], reply["steps"], reply["taken"]], [.bool(false), .number(1), .bool(true)], "\(back) \(reply)")
            guard case .object(let stop)? = reply["stopped"] else { XCTFail("\(reply)"); continue }
            XCTAssertEqual([stop["step"], stop["code"], stop["sent"]], [.number(2), .string(back ? "conflict" : "busy"), nil], "\(reply)")
            XCTAssertTrue(reply["changes"] == nil && !"\(reply)".contains("private"), "\(back) \(reply)")
            let page = await js(view, "CLICKS+ta.value")
            XCTAssertEqual(page, "1", "nothing after the click")
        }
    }

    func testTakenInTheMiddleOfAStep() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
        r.during = {
            let there = await self.js(view, "ta.value.length")
            if there != "0", r.number == nil { try? r.takes() }
        }
        let reply = try await r.steps([["type": ["ref": seen.ref("Notes"), "text": "abc", "key": "enter"]], ["click": seen.ref("Greet")]])
        XCTAssertEqual([reply["done"], reply["steps"], reply["taken"]], [.bool(false), .number(0), .bool(true)], "\(reply)")
        guard case .object(let stop)? = reply["stopped"] else { return XCTFail("\(reply)") }
        XCTAssertEqual([stop["step"], stop["code"], stop["sent"]], [.number(1), .string("interrupted"), .number(3)], "\(reply)")
        XCTAssertTrue(reply["changes"] == nil, "\(reply)")
        let page = await js(view, "CLICKS+ta.value")
        XCTAssertEqual(page, "0abc")
    }

    func testSharingStopsBetweenTwoSteps() async throws {
        let r = try await opened(persons: true)
        r.commands.setShared(true, for: r.id)
        let view = try r.view(), seen = try await r.send("web.snapshot"), greet: [String: Any] = ["click": seen.ref("Greet")]
        r.commands.pause = { _ in r.commands.setShared(false, for: r.id) }
        let reply = try await r.steps([greet, greet])
        XCTAssertEqual(reply.code, "gone", "\(reply)")
        let clicks = await js(view, "CLICKS")
        XCTAssertEqual(clicks, "1")
    }
}
