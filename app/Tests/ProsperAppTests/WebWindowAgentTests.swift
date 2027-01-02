import AppKit
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class WindowHost: WebBlockHost {
    private(set) var placed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append(id); return .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class WindowRig {
    let blocks: WebBlocks, host = WindowHost(), commands: WebBlockCommands, registry: ControlRegistry, server: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    var id = "w-none"

    init(blocks: WebBlocks, server: WebTestServer) {
        (self.blocks, self.server) = (blocks, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    /// Puts a view in a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func shows(_ view: WebBlockView) {
        window.contentView?.addSubview(view, positioned: .below, relativeTo: nil)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func block() throws -> WebBlock { try XCTUnwrap(blocks.blocks[id]) }

    /// On the page's block unless `block` names another.
    func send(_ command: String, _ args: [String: Any] = [:], block: String? = nil, from: String = "api") async throws -> ControlReply {
        let args = command == "web.list" ? args : args.merging(["block": block ?? id]) { $1 }
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": from] as [String: Any]))
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    var rows: [[String: ControlJSON]] {
        guard case .array(let all)? = self["blocks"] else { return [] }
        return all.map { if case .object(let row) = $0 { row } else { [:] } }
    }
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .array(let all)? = self["nodes"] else { XCTFail("no nodes in \(self)", line: line); return "none" }
        for case .object(let node) in all where node["label"] == .string(name) {
            if case .string(let ref)? = node["ref"] { return ref }
        }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #3263: what an agent is told of a window and may do while one is open. Every name is made up and leads to the row's own server. Events are made
/// and handed to a view.
@MainActor final class WebWindowAgentTests: WebBlockTestCase {
    private nonisolated static let there = "http://www.login.test"

    override func setUp() async throws {
        try await super.setUp()
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        WebWindow.isOn = true
        addTeardownBlock { @MainActor in
            WebWindow.isOn = false
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
    }

    // MARK: the rig

    private nonisolated static func page(_ path: String, at site: String) -> String {
        """
        <!doctype html><title>links</title><style>button,input,select{display:block;width:300px;height:40px}</style>
        <button id=l aria-label=Sign onclick="sign()">x</button><button id=b aria-label=Plain onclick="CLICKS++">x</button><input id=i aria-label=Name>
        <select id=s aria-label=List><option>one<option>two</select><p id=p></p>
        <script>var W=null,CLICKS=0;function sign(){W=window.open('\(site)\(path)','w','width=500,height=600')}</script>
        """
    }
    private nonisolated static func answer(_ q: WebTestServer.Request) -> WebTestServer.Reply? {
        if q.path == "/form" { return .init(type: "text/html", body: form) }
        guard ["/login", "/close"].contains(q.path) else { return nil }
        return .init(type: "text/html", body: """
            <!doctype html><title>code 1234</title><button aria-label=Allow onclick="PRESSED++">x</button>
            <script>var PRESSED=0;\(q.path == "/close" ? "window.close()" : "")</script>
            """)
    }

    /// The session's block shows the page, whose button opens `path` of the other site. `persons`: the person opened it and has not shared it.
    private func opened(_ path: String = "/login?code=77#part", at there: String = there, from: String = internet, persons: Bool = false, line: UInt = #line) async throws -> WindowRig {
        let site = WebTestSite(), proxy = try server { q, done in if let own = Self.answer(q) { done(own) } else { site.answer(q, done) } }
        let r = WindowRig(blocks: blocks(proxy.proxy), server: proxy)
        site.page("/page", Self.page(path, at: there))
        site.page("/two", "<!doctype html><title>two</title>")
        addTeardownBlock { @MainActor in r.blocks.closeAll() }
        if persons {
            guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: from + "/page") else { XCTFail("not loaded", line: line); return r }
            r.id = id
        } else {
            let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": from + "/page"], "from": "api"] as [String: Any]))
            guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { XCTFail("\(reply)", line: line); return r }
            r.id = id
        }
        r.commands.pictures.root = tempDir("web-window-pictures")
        r.shows(try r.view())
        return r
    }

    /// An agent's click opens the window. `reply`: that of the click.
    private func pair(_ r: WindowRig, line: UInt = #line) async throws -> (window: WebBlock, id: String, seen: ControlReply, reply: ControlReply) {
        let seen = try await r.send("web.snapshot"), reply = try await r.send("web.click", ["ref": seen.ref("Sign", line: line)])
        let window = try XCTUnwrap(try r.block().window, "\(reply)", line: line)
        r.shows(window.view)
        let isThere = await until { window.view.title == "code 1234" && !window.view.isLoading }
        XCTAssertTrue(isThere, line: line)
        return (window, try XCTUnwrap(window.name?.id, line: line), seen, reply)
    }

    private func assertRefused(_ reply: ControlReply, _ code: String, _ words: String, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply.code, code, "\(note) \(reply)", line: line)
        XCTAssertEqual(reply.error, words, note, line: line)
    }
    private func assertOver(_ r: WindowRig, _ id: String, _ note: String = "", line: UInt = #line) async throws {
        for command in ["web.snapshot", "web.close"] {
            assertRefused(try await r.send(command, block: id), "gone", "the window closed; go on with block \(r.id)", "\(note) \(command)", line: line)
        }
    }
    private func assertUnknown(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        assertRefused(reply, "gone", "your session has no such web block: web.list names those it has, web.open makes one", note, line: line)
    }
    private static func conflict(_ id: String) -> String { "a window of this page is open, block \(id): use it or web.close it" }
    /// A button of the person that the page itself never gets.
    private func presses(_ r: WindowRig, _ view: WebBlockView, _ type: NSEvent.EventType = .otherMouseDown) throws {
        view.input.noted(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 5, y: 5), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }

    // MARK: the ways a life goes wrong

    func testACommandOnThePageRunsOnWhileItsWindowEnds() async throws {
        let r = try await opened(), (_, id, _, _) = try await pair(r)
        let wait = Task { try await r.send("web.wait", ["text": "later", "timeout": 30]) }
        let runs = await until { r.commands.owners[r.id]?.running != nil }
        XCTAssertTrue(runs)
        let closed = try await r.send("web.close", block: id)
        XCTAssertEqual(closed.result, .object(["closed": .bool(true)]), "\(closed)")
        _ = await js(try r.view(), "(p.textContent='later',1)")
        let met = try await wait.value
        XCTAssertEqual(met["met"], .bool(true), "\(met)")
        try await assertOver(r, id)
    }

    func testAWindowThatClosesAtOnce() async throws {
        let r = try await opened("/close"), seen = try await r.send("web.snapshot"), reply = try await r.send("web.click", ["ref": seen.ref("Sign")])
        XCTAssertEqual(reply["done"], .bool(true), "\(reply)")
        let isOver = await until { await self.js(try? r.view(), "W?.closed") == "true" && (try? r.block().window) == nil }
        XCTAssertTrue(isOver)
        let list = try await r.send("web.list")
        XCTAssertEqual(list.rows.count, 1)
        XCTAssertTrue(list.rows.last?["window"] == nil)
        for id in r.commands.windows.keys { try await assertOver(r, id) }
        XCTAssertEqual(r.commands.windows.count, 1)
        let plain = try await r.send("web.click", ["ref": seen.ref("Plain")])
        XCTAssertEqual(plain["done"], .bool(true), "\(plain)")
    }

    /// It is one process with its page, so that hangs too, and goes its own way out.
    func testAWindowThatHangsIsClosedByItsId() async throws {
        let r = try await opened(), (window, id, _, _) = try await pair(r)
        _ = await js(window.view, "(setTimeout(()=>{for(;;);},0),1)")
        r.blocks.answerLimit = .milliseconds(300)
        let closed = try await r.send("web.close", block: id)
        XCTAssertEqual(closed["closed"], .bool(true), "\(closed)")
        try await assertOver(r, id)
        let again = try await r.send("web.open", ["url": Self.internet + "/two"])
        XCTAssertEqual(again["state"], .string("loaded"), "\(again)")
    }

    func testItsPageGoes() async throws {
        let r = try await opened(), (_, first, _, _) = try await pair(r)
        XCTAssertTrue(WebEndedViews.endProcess(of: try r.view()))
        let crashed = await until { r.blocks.state(of: r.id)?.isCrashed == true }
        XCTAssertTrue(crashed)
        try await assertOver(r, first, "the page crashed")
        let again = try await r.send("web.open", ["url": Self.internet + "/page"])
        XCTAssertEqual(again["state"], .string("loaded"), "\(again)")
        r.shows(try r.view())
        let (window, second, _, _) = try await pair(r)
        XCTAssertNotEqual(first, second)
        let closed = try await r.send("web.close")
        XCTAssertEqual(closed["closed"], .bool(true), "\(closed)")
        XCTAssertTrue(window.view.guardian.block == nil, "web.close of the page closes both")
        // Nothing to go on with.
        for id in [first, second] { assertUnknown(try await r.send("web.snapshot", block: id)) }
        XCTAssertEqual(r.commands.windows, [:])
    }

    func testAnotherSessionLearnsOfNoWindow() async throws {
        let r = try await opened(), (window, id, _, _) = try await pair(r)
        for command in ["web.snapshot", "web.close", "web.reload"] { assertUnknown(try await r.send(command, block: id, from: "api-qa"), command) }
        let list = try await r.send("web.list", from: "api-qa")
        XCTAssertEqual(list.rows.count, 0)
        XCTAssertTrue(try r.block().window === window)
    }

    // MARK: S4a: an id of its own

    func testTheClickTellsOfItAndTheListHasBoth() async throws {
        let r = try await opened(), before = try await r.send("web.list")
        XCTAssertEqual(before.rows.count, 1)
        XCTAssertTrue(before.rows.last?["window"] == nil)
        let (_, id, _, reply) = try await pair(r)
        XCTAssertEqual(reply["opened"], .object(["block": .string(id), "address": .string(Self.there)]), "\(reply)")
        XCTAssertEqual(reply["address"], .string(Self.internet))
        XCTAssertTrue(reply["window"] == nil, "nothing was refused")
        let list = try await r.send("web.list")
        XCTAssertEqual(list.rows.first, before.rows.first?.merging(["window": .string(id)]) { $1 })
        XCTAssertEqual(list.rows.dropFirst().map { $0 }, [["block": .string(id), "window_of": .string(r.id), "address": .string(Self.there), "state": .string("open")]])
        // While nobody may see where its page is, nor that of the window.
        let owner = try XCTUnwrap(r.commands.owners[r.id]), isShut = owner.isShut
        owner.isShut = { true }
        let shut = try await r.send("web.list")
        XCTAssertEqual(shut.rows.last?["window_of"], .string(r.id))
        XCTAssertEqual(shut.rows.last?["address"], .string(""))
        owner.isShut = isShut
        // Told once.
        let wait = try await r.send("web.wait", ["loaded": true, "timeout": 1])
        XCTAssertTrue(wait.result != nil && wait["opened"] == nil, "\(wait)")
    }

    func testARefIsOfItsPageAlone() async throws {
        let r = try await opened(), (window, id, seen, _) = try await pair(r)
        let other = await WebReader(window.view).snapshot(max: 50)
        let theirs = try XCTUnwrap(try other.get().nodes.first { $0.label == "Allow" }?.ref)
        for ref in [seen.ref("Plain"), theirs] {   // no agent was told of theirs
            let reply = try await r.send("web.click", ["ref": ref], block: id)
            XCTAssertEqual(reply.code, "conflict", "\(reply)")
        }
        let pressed = await js(window.view, "PRESSED")
        XCTAssertEqual(pressed, "0")
        _ = try await r.send("web.close", block: id)
        let old = try await r.send("web.click", ["ref": theirs])
        assertRefused(old, "conflict", "this ref is not from one of the last two snapshots of this page; nothing was sent, take a new snapshot")
        let clicks = await js(try r.view(), "CLICKS")
        XCTAssertEqual(clicks, "0")
    }

    func testASecondWindowIsRefusedWithTheIdOfTheFirst() async throws {
        let r = try await opened(), (window, id, _, _) = try await pair(r)
        let text = await js(try r.view(), "(r=>(r.left+r.width/2)+' '+(r.top+r.height/2))(l.getBoundingClientRect())")
        let n = text.split(separator: " ").compactMap { Double($0) }
        // Under the name of the first it would only be given another address.
        _ = await js(try r.view(), "(sign=()=>{window.open('\(Self.there)/login','other')},1)")
        let clicked = await try r.view().input.click(at: NSPoint(x: n.first ?? -1, y: n.last ?? -1))
        XCTAssertEqual(clicked, .done)
        let isTold = await until { (try? r.block().refusedWindow) == "the page wanted a new window, and nothing was opened: one is open already, block \(id)" }
        let told = try r.block().refusedWindow
        XCTAssertTrue(isTold, told ?? "nothing")
        XCTAssertTrue(try r.block().window === window)
    }

    // MARK: S4b: the page while its window is open

    func testThePageIsReadAndNotPressed() async throws {
        let r = try await opened(), (window, id, seen, _) = try await pair(r), plain = seen.ref("Plain"), name = seen.ref("Name"), list = seen.ref("List")
        for (command, args) in [("web.click", ["ref": plain]), ("web.type", ["ref": name, "text": "a"]), ("web.type", ["key": "enter"]), ("web.choose", ["ref": list, "options": ["two"]]),
                                ("web.choose", ["ref": list]), ("web.steps", ["steps": [["click": plain]]]), ("web.point", ["ref": plain, "note": "here"])] as [(String, [String: Any])] {
            assertRefused(try await r.send(command, args), "conflict", Self.conflict(id), command)
        }
        let state = await js(try r.view(), "CLICKS+i.value+s.value")
        XCTAssertEqual(state, "0one")
        // What reads it goes on, and means the page below.
        let snapshot = try await r.send("web.snapshot")
        XCTAssertEqual(snapshot["title"], .string("links"), "\(snapshot)")
        let console = try await r.send("web.console")
        XCTAssertEqual(console["address"], .string(Self.internet), "\(console)")
        let wait = try await r.send("web.wait", ["text": "Plain", "timeout": 5])
        XCTAssertEqual(wait["met"], .bool(true), "\(wait)")
        let shot = WebBox<[WebBlockView]>([])
        r.commands.shoots = { view, _ in shot.value.append(view); return .failure(.unresponsive) }
        let picture = try await r.send("web.screenshot")
        XCTAssertEqual(picture.code, "unresponsive", "\(picture)")
        let below = try r.view()
        XCTAssertTrue(!shot.value.isEmpty && shot.value.allSatisfy { $0 === below })
        XCTAssertTrue(try r.block().window === window)
    }

    func testTheStepsAfterTheOneThatOpenedItAreNotSent() async throws {
        let r = try await opened(), seen = try await r.send("web.snapshot")
        let reply = try await r.send("web.steps", ["steps": [["click": seen.ref("Sign")], ["click": seen.ref("Plain")]]])
        let id = try XCTUnwrap(try r.block().window?.name?.id)
        XCTAssertEqual(reply["steps"], .number(1), "\(reply)")
        XCTAssertEqual(reply["stopped"], .object(["step": .number(2), "code": .string("conflict"), "message": .string(Self.conflict(id))]))
        XCTAssertEqual(reply["opened"], .object(["block": .string(id), "address": .string(Self.there)]))
        let clicks = await js(try r.view(), "CLICKS")
        XCTAssertEqual(clicks, "0")
    }

    /// The press of the click before is still there, so the page opens the window while the next command looks for its element.
    func testAWindowThatComesWhileTheElementIsLookedFor() async throws {
        for (command, name, args, hasFocus) in [("web.click", "Plain", [:], false), ("web.type", "Name", ["text": "a"], false), ("web.type", "Name", ["text": "a"], true),
                                                ("web.choose", "List", ["options": ["two"]], false)] as [(String, String, [String: Any], Bool)] {
            let r = try await opened(), seen = try await r.send("web.snapshot"), view = try r.view(), reader = try XCTUnwrap(r.commands.owners[r.id]).reader(of: view)
            let plain = try await r.send("web.click", ["ref": seen.ref("Plain")])
            XCTAssertEqual(plain["done"], .bool(true), "\(plain)")
            if hasFocus { _ = await js(view, "(i.focus(),1)") }
            reader.pause = { [weak view] in _ = await self.js(view, "(W||sign(),1)") }
            let reply = try await r.send(command, args.merging(["ref": seen.ref(name)]) { $1 })
            let id = try XCTUnwrap(try r.block().window?.name?.id, "\(command): no window came, so this shows nothing")
            assertRefused(reply, "conflict", Self.conflict(id), command)
            let state = await js(view, "CLICKS+i.value+s.value")
            XCTAssertEqual(state, "1one", command)
        }
    }

    // MARK: S4c: open, reload and close

    /// Both stay on the host of the page, where the page's own move would leave the window open.
    func testAnOpenAndAReloadOfThePageCloseItsWindowFirst() async throws {
        for (command, args) in [("web.open", ["url": Self.internet + "/two"]), ("web.reload", [:])] {
            let r = try await opened(), (window, id, _, _) = try await pair(r)
            let reply = try await r.send(command, args)
            XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)")
            XCTAssertTrue(try r.block().window == nil && window.view.guardian.block == nil, command)
            try await assertOver(r, id, command)
        }
        // A refused one closes nothing.
        let r = try await opened(), (window, _, _, _) = try await pair(r), no = try await r.send("web.open", ["url": "ftp://page.example.test"])
        XCTAssertEqual(no.code, "invalid", "\(no)")
        XCTAssertTrue(try r.block().window === window)
    }

    func testTheWindowIsNotOpenedOrLoadedByItsId() async throws {
        let r = try await opened(), (window, id, _, _) = try await pair(r)
        for (command, args) in [("web.open", ["url": Self.internet + "/two"]), ("web.reload", [:])] {
            assertRefused(try await r.send(command, args, block: id), "invalid", "a window goes where its page takes it: use the block that opened it", command)
        }
        XCTAssertTrue(try r.block().window === window)
        XCTAssertEqual(r.server.saw("/two"), 0)
    }

    func testCloseOnItsIdClosesTheWindowAlone() async throws {
        let r = try await opened(), (_, id, seen, _) = try await pair(r)
        let closed = try await r.send("web.close", block: id)
        XCTAssertEqual(closed.result, .object(["closed": .bool(true)]), "\(closed)")
        let isRead = await until { await self.js(try? r.view(), "W.closed") == "true" }
        XCTAssertTrue(isRead, "the page does not read that it closed")
        try await assertOver(r, id)
        let list = try await r.send("web.list")
        XCTAssertEqual(list.rows.map { $0["block"] }, [.string(r.id)])
        XCTAssertTrue(list.rows.last?["window"] == nil)
        let isCleared = await until { (try? r.block().visits?.clearing) == nil }
        XCTAssertTrue(isCleared)
        let plain = try await r.send("web.click", ["ref": seen.ref("Plain")])
        XCTAssertEqual(plain["done"], .bool(true), "\(plain)")
    }

    // MARK: S4d: one hold, one sharing

    func testThePersonHasBothOrNone() async throws {
        for isKey in [false, true] { for inWindow in [true, false] {
            let note = "key \(isKey), window \(inWindow)", r = try await opened(), (window, id, seen, _) = try await pair(r), view = try inWindow ? window.view : r.view()
            if isKey {
                view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: r.window.windowNumber,
                                                                  context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)))
            } else { try presses(r, view) }
            XCTAssertTrue(r.commands.taking(of: r.id) != nil, note)
            XCTAssertTrue(window.view.input.isBusy, note)
            for (command, block) in [("web.snapshot", r.id), ("web.close", r.id), ("web.close", id)] {
                let reply = try await r.send(command, block: block)
                XCTAssertEqual(reply.code, "busy", "\(note) \(command) \(reply)")
                XCTAssertTrue(reply.error?.hasPrefix(WebBlockCommands.takenWords) == true, "\(note) \(command)")
            }
            let list = try await r.send("web.list")
            XCTAssertEqual(list.rows.map { $0["taken"] }, [.bool(true), .bool(true)], note)
            XCTAssertTrue(r.commands.giveBack(r.id), note)
            XCTAssertFalse(window.view.input.isBusy, note)
            XCTAssertFalse(try r.view().input.isBusy, note)
            let closed = try await r.send("web.close", block: id)
            XCTAssertEqual(closed["closed"], .bool(true), "\(note) \(closed)")
            let isCleared = await until { (try? r.block().visits?.clearing) == nil }
            XCTAssertTrue(isCleared, note)
            let old = try await r.send("web.click", ["ref": seen.ref("Plain")])
            XCTAssertEqual(old.code, "conflict", "\(note): an old ref is good: \(old)")
            let new = try await r.send("web.snapshot")
            XCTAssertEqual(new["title"], .string("links"), "\(note) \(new)")
        } }
    }

    /// Nobody needs to read of a press that may still become a selection, in the window neither.
    func testAPressInTheWindowThatIsStillDown() async throws {
        let r = try await opened(), (window, _, _, _) = try await pair(r), buttons = WebBox(1)
        window.view.input.buttons = { buttons.value }
        try presses(r, window.view, .leftMouseDown)
        XCTAssertTrue(r.commands.owners[r.id]?.taking.isOn == true)
        XCTAssertTrue(r.commands.taking(of: r.id) == nil)
        buttons.value = 0
        XCTAssertTrue(r.commands.taking(of: r.id) != nil)
    }

    func testTheWindowOfAPageThatIsNotSharedIsNotThere() async throws {
        let r = try await opened(persons: true), view = try r.view()
        let text = await js(view, "(r=>(r.left+r.width/2)+' '+(r.top+r.height/2))(l.getBoundingClientRect())")
        let n = text.split(separator: " ").compactMap { Double($0) }, point = NSPoint(x: n.first ?? -1, y: n.last ?? -1)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        let isMade = await until { (try? r.block().window) != nil }
        XCTAssertTrue(isMade)
        let window = try XCTUnwrap(try r.block().window), id = try XCTUnwrap(window.name?.id)
        func assertHidden(_ note: String, line: UInt = #line) async throws {
            let list = try await r.send("web.list")
            XCTAssertEqual(list.rows.count, 0, "\(note) \(list)", line: line)
            for command in ["web.snapshot", "web.close"] { assertUnknown(try await r.send(command, block: id), "\(note) \(command)", line: line) }
            XCTAssertTrue(try r.block().window === window, note, line: line)
        }
        try await assertHidden("before")
        r.commands.setShared(true, for: r.id)
        let list = try await r.send("web.list")
        XCTAssertEqual(list.rows.map { $0["block"] }, [.string(r.id), .string(id)])
        r.commands.setShared(false, for: r.id)
        try await assertHidden("after")
    }

    func testItTakesNoPlaceAndHasNoTab() async throws {
        let r = try await opened(), (_, id, _, _) = try await pair(r)
        for _ in 0..<(WebBlockCommands.most - 2) { r.commands.seat(WebOwner(id: r.commands.freshID(), session: "api")) }
        XCTAssertFalse(r.commands.isFull, "the window counts as a block")
        r.commands.seat(WebOwner(id: r.commands.freshID(), session: "api"))
        XCTAssertTrue(r.commands.isFull)
        XCTAssertEqual(r.host.placed, [r.id])
        XCTAssertFalse(r.blocks.ids.contains(id))
    }

    // MARK: #3691: the window itself

    /// Of the site of the page, `internet`.
    private nonisolated static let own = "http://login.example.test"
    private nonisolated static let form = """
        <!doctype html><title>code 1234</title><style>button,input,select,div{display:block;width:300px;height:24px;margin:0}</style>
        <button aria-label=Allow onclick="PRESSED++">x</button><input id=u aria-label=User><input id=p type=password aria-label=Code><div id=e contenteditable aria-label=Editor></div>
        <input id=g type=range min=0 max=10 value=5 aria-label=Slider><input id=f aria-label=Free value="free words"><select id=s aria-label=List><option>one<option>two</select><div id=more></div>
        <script>var PRESSED=0;console.log('line from before')</script>
        """
    private static func persons(_ site: String) -> String {
        "the person presses in this window while it is on \(site), which is not the site of its page; you can read it: say what to press and they do it"
    }

    private func reader(_ r: WindowRig, _ id: String, _ window: WebBlock) throws -> WebReader { try XCTUnwrap(r.commands.windowOwners[id]).reader(of: window.view) }

    /// All that presses, types or chooses, with good refs.
    private func acts(_ seen: ControlReply, line: UInt = #line) -> [(String, [String: Any])] {
        [("web.click", ["ref": seen.ref("Allow", line: line)]), ("web.type", ["ref": seen.ref("Free", line: line), "text": "a"]), ("web.type", ["key": "tab"]),
         ("web.choose", ["ref": seen.ref("List", line: line), "options": ["two"]]), ("web.steps", ["steps": [["click": seen.ref("Allow", line: line)]]])]
    }
    private func state(_ window: WebBlock) async -> String { await js(window.view, "PRESSED+f.value+s.value") }

    /// The person's text, as AutoFill and the emoji panel bring it.
    private func types(_ r: WindowRig, _ window: WebBlock, _ field: String, _ text: String, line: UInt = #line) async throws {
        try await focuses(r, window, field, line: line)
        try XCTUnwrap(window.view as? any NSTextInputClient, line: line).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        let isIn = await until { await self.js(window.view, "\(field).value??\(field).textContent") == text }
        XCTAssertTrue(isIn, "the text did not come into \(field)", line: line)
        r.window.makeFirstResponder(nil)
        r.window.personAsks = false
    }
    private func focuses(_ r: WindowRig, _ window: WebBlock, _ field: String, line: UInt = #line) async throws {
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(window.view), line: line)
        _ = await js(window.view, "(\(field).focus(),1)")
    }
    private func node(_ reply: ControlReply, _ name: String, line: UInt = #line) -> [String: ControlJSON] {
        guard case .array(let all)? = reply["nodes"] else { XCTFail("no nodes in \(reply)", line: line); return [:] }
        for case .object(let node) in all where node["label"] == .string(name) { return node }
        XCTFail("no node \(name) in \(reply)", line: line)
        return [:]
    }

    // Its life: a command runs in it meanwhile.

    func testTheWindowGoesWhileACommandRunsInIt() async throws {
        for ofPage in [false, true] {
            let r = try await opened("/form"), (_, id, _, _) = try await pair(r)
            let wait = Task { try await r.send("web.wait", ["text": "later", "timeout": 30], block: id) }
            let runs = await until { r.commands.windowOwners[id]?.running != nil }
            XCTAssertTrue(runs)
            if ofPage {
                let closed = try await r.send("web.close")
                XCTAssertEqual(closed["closed"], .bool(true), "\(closed)")
                let over = try await wait.value
                XCTAssertEqual(over.code, "gone", "\(over)")
                XCTAssertTrue(r.commands.windowOwners.isEmpty)
            } else {
                try r.block().closesWindow()
                assertRefused(try await wait.value, "gone", "the window closed; go on with block \(r.id)")
            }
        }
    }

    /// As many sign-ins end: the button that was pressed closes the window.
    func testAClickThatClosesTheWindow() async throws {
        let r = try await opened("/form"), (window, id, _, _) = try await pair(r)
        _ = await js(window.view, "(document.querySelector('button').onclick=()=>window.close(),1)")
        let seen = try await r.send("web.snapshot", block: id), reply = try await r.send("web.click", ["ref": seen.ref("Allow")], block: id)
        assertRefused(reply, "gone", "the window closed; go on with block \(r.id)")
        XCTAssertTrue(try r.block().window == nil)
    }

    func testAWindowThatHangsAnswersInTime() async throws {
        let r = try await opened("/form"), (window, id, _, _) = try await pair(r)
        try reader(r, id, window).limit = .milliseconds(300)
        _ = await js(window.view, "(setTimeout(()=>{for(;;);},0),1)")
        let reply = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(reply.code, "unresponsive", "\(reply)")
        let closed = try await r.send("web.close", block: id)
        XCTAssertEqual(closed["closed"], .bool(true), "\(closed)")
    }

    func testThePersonComesWhileACommandRunsInTheWindow() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r), seen = try await r.send("web.snapshot", block: id)
        let wait = Task { try await r.send("web.wait", ["text": "later", "timeout": 30], block: id) }
        let runs = await until { r.commands.windowOwners[id]?.running != nil }
        XCTAssertTrue(runs)
        try presses(r, window.view)
        let taken = try await wait.value
        XCTAssertEqual(taken["taken"], .bool(true), "\(taken)")
        XCTAssertTrue(taken["address"] == nil && taken["changes"] == nil, "\(taken)")
        XCTAssertTrue(r.commands.giveBack(r.id))
        // Between the look for the element and the press.
        let again = try await r.send("web.snapshot", block: id)
        try reader(r, id, window).pause = { [weak self] in try? self?.presses(r, window.view) }
        let click = try await r.send("web.click", ["ref": again.ref("Allow")], block: id)
        XCTAssertEqual(click.code, "busy", "\(click) \(seen)")
        let now = await state(window)
        XCTAssertEqual(now, "0free wordsone")
    }

    // Rule 1: nobody was there.

    func testAWindowNobodyTouchedIsUsedAsAPage() async throws {
        let r = try await opened("/form"), (window, id, below, _) = try await pair(r), seen = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(seen["address"], .string(Self.there), "the path is told: \(seen)")
        XCTAssertEqual(seen["title"], .string("code 1234"))
        XCTAssertEqual(node(seen, "Free")["value"], .string("free words"))
        for (command, args) in acts(seen) {
            let reply = try await r.send(command, args, block: id)
            XCTAssertEqual(reply["done"], .bool(true), "\(command) \(reply)")
        }
        let now = await state(window)
        XCTAssertEqual(now.replacingOccurrences(of: "a", with: ""), "2free wordstwo")
        let text = try await r.send("web.type", ["ref": seen.ref("User"), "text": "agents own"], block: id)
        XCTAssertEqual(text["done"], .bool(true), "\(text)")
        let after = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(after, "User")["value"], .string("agents own"))
        let console = try await r.send("web.console", block: id)
        XCTAssertTrue("\(console)".contains("line from before"), "\(console)")
        XCTAssertEqual(console["address"], .string(Self.there))
        let met = try await r.send("web.wait", ["text": "agents own", "timeout": 5], block: id)
        XCTAssertEqual(met["met"], .bool(true), "\(met)")
        let picture = try await r.send("web.screenshot", block: id)
        XCTAssertEqual(picture["covered"], .number(0), "\(picture)")
        XCTAssertEqual(picture["address"], .string(Self.there))
        let point = try await r.send("web.point", ["ref": after.ref("Allow"), "note": "here"], block: id)
        XCTAssertEqual(point["done"], .bool(true), "\(point)")
        for (command, args) in [("web.open", ["url": Self.internet]), ("web.reload", [:])] as [(String, [String: Any])] {
            assertRefused(try await r.send(command, args, block: id), "invalid", "a window goes where its page takes it: use the block that opened it", command)
        }
        // No ref is good in the other of the two.
        for (ref, block) in [(below.ref("Plain"), id), (after.ref("Allow"), r.id)] {
            let reply = try await r.send("web.click", ["ref": ref], block: block)
            XCTAssertEqual(reply.code, "conflict", "\(reply)")
        }
    }

    // Rule 2: the person was there.

    func testNothingUntilGiveBack() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r), seen = try await r.send("web.snapshot", block: id)
        try presses(r, window.view)
        let all = acts(seen) + [("web.snapshot", [:]), ("web.screenshot", [:]), ("web.console", [:]), ("web.wait", ["text": "Allow", "timeout": 1]),
                                ("web.choose", ["ref": seen.ref("List")]), ("web.point", ["ref": seen.ref("Allow"), "note": "here"])]
        // Each command that is for a page is one of these.
        XCTAssertEqual(WebBlockCommands.gates.filter { $0.value.needsPage && $0.key != "web.reload" }.count, 9)
        XCTAssertEqual(Set(all.map(\.0)).count, 9)
        for (command, args) in all {
            let reply = try await r.send(command, args, block: id)
            XCTAssertEqual(reply.code, "busy", "\(command) \(reply)")
            XCTAssertTrue(reply.error?.hasPrefix(WebBlockCommands.takenWords) == true, command)
        }
        let given = Task { try await r.send("web.wait", ["given": true, "timeout": 30], block: id) }
        let runs = await until { r.commands.windowOwners[id]?.running != nil }
        XCTAssertTrue(runs)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let met = try await given.value
        XCTAssertEqual(met["met"], .bool(true), "\(met)")
        let now = await state(window)
        XCTAssertEqual(now, "0free wordsone")
    }

    func testAfterGiveBackItIsPressedOnTheSiteOfItsPageAlone() async throws {
        for site in [Self.own, Self.there] {
            let r = try await opened("/form", at: site), (window, id, _, _) = try await pair(r), old = try await r.send("web.snapshot", block: id)
            let before = try await r.send("web.console", block: id)
            XCTAssertTrue("\(before)".contains("line from before"), "\(before)")
            try presses(r, window.view)
            _ = await js(window.view, "(console.log('line of the person'),1)")
            XCTAssertTrue(r.commands.giveBack(r.id))
            // Lines of the old turn are dropped by the page only once it heard of the new one.
            let isNew = await until {
                _ = await self.js(window.view, "(console.log('line from after'),1)")
                return "\(String(describing: try? await r.send("web.console", block: id)))".contains("line from after")
            }
            XCTAssertTrue(isNew, site)
            let lines = "\(try await r.send("web.console", block: id))"
            XCTAssertFalse(lines.contains("line from before") || lines.contains("line of the person"), "\(site) \(lines)")
            let stale = try await r.send("web.click", ["ref": old.ref("Allow")], block: id)
            XCTAssertEqual(stale.code, site == Self.own ? "conflict" : "invalid", "\(stale)")
            let seen = try await r.send("web.snapshot", block: id)
            XCTAssertEqual(node(seen, "Free")["value"], .string("free words"), site)
            let picture = try await r.send("web.screenshot", block: id)
            XCTAssertTrue(picture["path"] != nil, "\(picture)")
            let choices = try await r.send("web.choose", ["ref": seen.ref("List")], block: id)
            XCTAssertTrue(choices["options"] != nil, "\(choices)")
            for (command, args) in acts(seen) {
                let reply = try await r.send(command, args, block: id)
                if site == Self.own { XCTAssertEqual(reply["done"], .bool(true), "\(command) \(reply)") } else { assertRefused(reply, "invalid", Self.persons(site), command) }
            }
            let now = await state(window)
            XCTAssertEqual(now.replacingOccurrences(of: "a", with: ""), site == Self.own ? "2free wordstwo" : "0free wordsone")
            // The page says what is true of its window.
            let page = try await r.send("web.snapshot"), plain = try await r.send("web.click", ["ref": page.ref("Plain")])
            assertRefused(plain, "conflict", site == Self.own ? Self.conflict(id) : "a window of this page is open, block \(id): web.close it, or wait until the person is done in it")
        }
    }

    /// The window is on its way to another site, and the old page still there: nobody knows which of them gets the press.
    func testTheSiteIsAskedRightBeforeThePress() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r)
        try presses(r, window.view)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let seen = try await r.send("web.snapshot", block: id)
        try reader(r, id, window).pause = { [weak view = window.view] in
            _ = await self.js(view, "(location.href='\(Self.there)/never',1)")
            _ = await self.until { view?.url?.host() == "www.login.test" }
        }
        let reply = try await r.send("web.click", ["ref": seen.ref("Allow")], block: id)
        XCTAssertEqual(reply.code, "invalid", "\(reply)")
        XCTAssertTrue(reply.error?.hasPrefix("the person presses in this window") == true, "\(reply)")
        let now = await js(window.view, "PRESSED")
        XCTAssertEqual(now, "0")
    }

    /// The page below is on its way to another site, and its old page still there.
    func testTheSiteThePageGoesToCountsToo() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r), page = try r.view()
        try presses(r, window.view)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let seen = try await r.send("web.snapshot", block: id)
        _ = await js(page, "(location.href='\(Self.there)/never',1)")
        let isOnItsWay = await until { page.url?.host() == "www.login.test" }
        XCTAssertTrue(isOnItsWay)
        let reply = try await r.send("web.click", ["ref": seen.ref("Allow")], block: id)
        XCTAssertEqual(reply.code, "invalid", "\(reply)")
        let now = await js(window.view, "PRESSED")
        XCTAssertEqual(now, "0")
    }

    /// #3708: two customers of one hosting service are two sites, and so are two names below a country's end.
    func testTwoCustomersOfOneHostAreTwoSites() async throws {
        for (one, other, isOne) in [("bank.vercel.app", "evil.vercel.app", false), ("bank.vercel.app", "bank.vercel.app", true), ("a.github.io", "b.github.io", false),
                                    ("bank.web.app", "web.app", false), ("one.auth0.com", "two.auth0.com", false), ("one.go.jp", "two.go.jp", false), ("one.go.jp", "one.go.jp", true),
                                    ("app.example.com", "login.example.com", true), ("example.com", "login.example.com", true), ("app.example.co.uk", "login.example.co.uk", true),
                                    ("app.example.co.uk", "login.sample.co.uk", false), ("app.example.de", "login.example.de", true), ("localhost", "localhost", true),
                                    ("127.0.0.1", "127.0.0.2", false), ("app.example.com", "app.sample.com", false)] {
            XCTAssertEqual(WebWindowSite.isOne(one, other), isOne, "\(one) \(other)")
            XCTAssertEqual(WebWindowSite.isOne(other, one), isOne, "\(other) \(one)")
        }
        for (site, isDone) in [("http://two.go.jp", false), ("http://one.go.jp", true)] {
            let r = try await opened("/form", at: site, from: "http://one.go.jp"), (window, id, _, _) = try await pair(r)
            try presses(r, window.view)
            XCTAssertTrue(r.commands.giveBack(r.id))
            let seen = try await r.send("web.snapshot", block: id), reply = try await r.send("web.click", ["ref": seen.ref("Allow")], block: id)
            if isDone { XCTAssertEqual(reply["done"], .bool(true), "\(reply)") } else { assertRefused(reply, "invalid", Self.persons(site)) }
            let now = await js(window.view, "PRESSED")
            XCTAssertEqual(now, isDone ? "1" : "0", site)
        }
    }

    /// #3708: Back in the window's line is the person's step there, as Back on a page is.
    func testBackInTheWindowIsThePersonsStep() async throws {
        let r = try await opened(), (window, _, _, _) = try await pair(r), view = window.view
        XCTAssertFalse(r.commands.windowBack(r.id), "there is nothing to go back to")
        XCTAssertFalse(r.commands.windowBack("w-none"))
        XCTAssertTrue(view.title == "code 1234" && !view.isLoading && !view.input.isUsedHere)
        func goesOn(_ what: String) async {
            _ = await js(view, "(location.href='\(Self.there)/two',1)")
            let isThere = await until { view.title == "two" && !view.isLoading }
            XCTAssertTrue(isThere, what)
        }
        func isBack(_ what: String) async {
            let came = await until { view.title == "code 1234" && !view.isLoading }
            XCTAssertTrue(came, what)
        }
        await goesOn("step")
        let held = WebHeldAnswers(window)
        addTeardownBlock { @MainActor in held.lets() }
        XCTAssertTrue(r.commands.windowBack(r.id))
        XCTAssertTrue(view.input.isUsedHere, "the person did it")
        XCTAssertFalse(try r.view().input.isUsedHere, "not on the page below")
        let isAsked = await until { !held.held.isEmpty }
        XCTAssertTrue(isAsked && window.isStepping, "the block knows the step")
        held.lets()
        await isBack("step")
        // A stop that still waits for the start of a load ends nothing of the step.
        await goesOn("stop")
        held.holds = true
        let going = Task { _ = await window.reload(within: .seconds(20)) }
        let isReloading = await until { !held.held.isEmpty }
        window.stop()
        XCTAssertTrue(isReloading && window.isStopping)
        held.holds = false
        XCTAssertTrue(r.commands.windowBack(r.id))
        XCTAssertFalse(window.isStopping)
        held.lets()
        await isBack("stop")
        await going.value
        // A page that loads gives way.
        await goesOn("load")
        _ = await js(view, "(location.href='\(Self.there)/never',1)")
        let isLoading = await until { view.isLoading }
        XCTAssertTrue(isLoading && r.commands.windowBack(r.id))
        await isBack("load")
    }

    // Rule 3: the person signed in earlier in this block.

    func testSignedInEarlierItIsReadAndNotPressedElsewhere() async throws {
        for site in [Self.own, Self.there] {
            let r = try await opened("/form", at: site)
            try r.block().personSignsIn()
            let (window, id, _, _) = try await pair(r), seen = try await r.send("web.snapshot", block: id)
            XCTAssertFalse(window.view.input.personWasHere)
            XCTAssertEqual(node(seen, "Free")["value"], .string("free words"), site)
            for (command, args) in acts(seen) {
                let reply = try await r.send(command, args, block: id)
                if site == Self.own { XCTAssertEqual(reply["done"], .bool(true), "\(command) \(reply)") } else { assertRefused(reply, "invalid", Self.persons(site), command) }
            }
        }
    }

    /// Rule 6: a host the person said no to, on the page or in the window.
    func testTheWindowAsksWhatAPageAsks() async throws {
        let r = try await opened("/form"), found = try r.block().found
        found.adds("www.login.test")
        found.answers(false, on: "www.login.test")
        let (window, id, _, _) = try await pair(r), seen = try await r.send("web.snapshot", block: id)
        assertRefused(try await r.send("web.click", ["ref": seen.ref("Allow")], block: id), "refused", "the person does not let you press or type on www.login.test: ask them to do it")
        found.answers(true, on: "www.login.test")
        let reply = try await r.send("web.click", ["ref": seen.ref("Allow")], block: id)
        XCTAssertEqual(reply["done"], .bool(true), "\(reply)")
        let now = await js(window.view, "PRESSED")
        XCTAssertEqual(now, "1")
    }

    // Rule 4: what the person typed.

    func testWhatThePersonTypedIsNeverReadAgain() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r), view = window.view, secrets = ["ann-typed", "hunter-typed", "edit-typed"]
        for (field, text) in zip(["u", "p", "e"], secrets) { try await types(r, window, field, text) }
        try await focuses(r, window, "g")
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: r.window.windowNumber,
                                                          context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124)))
        let isMoved = await until { await self.js(view, "g.value") == "6" }
        XCTAssertTrue(isMoved)
        r.window.makeFirstResponder(nil)
        r.window.personAsks = false
        XCTAssertTrue(try r.block().personSignedIn, "a password typed in the window is a sign-in")
        // Shown in clear, and copied in two ways.
        _ = await js(view, "(p.type='text',(c=>(c.id='c1',c.setAttribute('aria-label','Copy1'),more.before(c)))(u.cloneNode()),more.insertAdjacentHTML('beforebegin','<input id=c2 aria-label=Copy2>'),c2.value=p.value,1)")
        let copied = await js(view, "p.type+c1.value+c2.value")
        XCTAssertEqual(copied, "textann-typedhunter-typed", "there is nothing to hide")
        XCTAssertTrue(r.commands.giveBack(r.id))
        func assertSecret(_ note: String, line: UInt = #line) async throws -> ControlReply {
            let seen = try await r.send("web.snapshot", block: id), all = "\(seen)"
            for secret in secrets { XCTAssertFalse(all.contains(secret), "\(note): \(secret) in \(all)", line: line) }
            for name in ["User", "Code", "Editor", "Slider", "Copy1", "Copy2"] {
                let node = node(seen, name, line: line)
                XCTAssertEqual(node["filled"], .bool(true), "\(note) \(name)", line: line)
                XCTAssertTrue(node["value"] == nil, "\(note) \(name)", line: line)
            }
            XCTAssertEqual(self.node(seen, "Free", line: line)["value"], .string("free words"), note, line: line)
            return seen
        }
        _ = try await assertSecret("after Give Back")
        _ = await js(view, "(history.pushState(0,'','/form2'),1)")
        let seen = try await assertSecret("after a move in the page")
        let picture = try await r.send("web.screenshot", ["marks": false], block: id)
        XCTAssertEqual(picture["covered"], .number(6), "\(picture)")
        let slider = try await r.send("web.choose", ["ref": seen.ref("Slider")], block: id)
        XCTAssertEqual(slider.result, .object(["filled": .bool(true)]), "\(slider)")
        for secret in secrets {
            let wait = try await r.send("web.wait", ["text": secret, "timeout": 1], block: id)
            XCTAssertEqual(wait["met"], .bool(false), "\(secret) \(wait)")
        }
        _ = await js(view, "(u.focus(),u.select(),1)")
        let selection = await (try reader(r, id, window)).selection()
        XCTAssertEqual(try selection.get(), .secret)
        // What an agent types is not the person's, in this window too.
        let typed = try await r.send("web.type", ["ref": seen.ref("Free"), "text": "agents own", "replace": true], block: id)
        XCTAssertEqual(typed["done"], .bool(true), "\(typed)")
        let after = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(after, "Free")["value"], .string("agents own"), "\(after)")
        XCTAssertEqual(node(after, "User")["filled"], .bool(true))
    }

    /// Into the field that has the focus, which keeps it.
    private func inserts(_ window: WebBlock, _ text: String, line: UInt = #line) async throws {
        try XCTUnwrap(window.view as? any NSTextInputClient, line: line).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        let isIn = await until { await self.js(window.view, "u.value.includes('\(text)')") == "true" }
        XCTAssertTrue(isIn, "the text did not come", line: line)
    }
    /// Plain fields with these values, as a page copies them.
    private func copies(_ window: WebBlock, _ first: String, _ second: String) async {
        _ = await js(window.view, "(more.insertAdjacentHTML('beforebegin','<input id=c1 aria-label=Copy1><input id=c2 aria-label=Copy2>'),c1.value=\(first),c2.value=\(second),1)")
    }

    /// #3708: one field for two steps keeps both values, by each way in which the first is finished.
    func testBothStepsOfOneFieldAreHidden() async throws {
        let was = WebHandover.now
        addTeardownBlock { @MainActor in WebHandover.now = was }
        for way in ["enter", "tab", "focus", "mouse", "emptied"] {
            WebHandover.now = was
            let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r), view = window.view
            WebHandover.now = { ProcessInfo.processInfo.systemUptime + 5 }   // past the time in which a new window takes no press
            _ = await js(view, "(window.HEARD=0,['keydown','mousedown','focusout'].forEach(t=>addEventListener(t,e=>{HEARD++;if(t==='keydown')e.preventDefault()})),1)")
            try await focuses(r, window, "u")
            try await inserts(window, "first")
            switch way {
            case "enter", "tab":
                let key = way == "tab" ? ("\t", UInt16(48)) : ("\r", 36)
                view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime + 4,
                                                                  windowNumber: r.window.windowNumber, context: nil, characters: key.0, charactersIgnoringModifiers: key.0, isARepeat: false, keyCode: key.1)))
            case "focus": _ = await js(view, "(f.focus(),1)")
            case "mouse":   // in the field itself, so it keeps the focus
                let y = await js(view, "Math.round(u.getBoundingClientRect().top+12)"), top = try XCTUnwrap(Double(y))
                let at = view.convert(NSPoint(x: 60, y: view.isFlipped ? top : view.bounds.height - top), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime + 4, windowNumber: r.window.windowNumber,
                                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                    if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                }
            default: break
            }
            if way != "emptied" {
                let isHeard = await until { await self.js(view, "HEARD>0") == "true" }
                XCTAssertTrue(isHeard, way)
            }
            _ = await js(view, "(u.value='\(way == "emptied" ? "" : "next")',u.focus(),1)")
            try await inserts(window, "second")
            await copies(window, "'first'", "u.value")
            XCTAssertTrue(r.commands.giveBack(r.id))
            let seen = try await r.send("web.snapshot", block: id)
            for name in ["User", "Copy1", "Copy2"] {
                XCTAssertEqual(node(seen, name)["filled"], .bool(true), "\(way) \(name)")
                XCTAssertTrue(node(seen, name)["value"] == nil, "\(way) \(name)")
            }
            XCTAssertEqual(node(seen, "Free")["value"], .string("free words"), way)
        }
    }

    /// #3708: what was only on the way to a value hides no other field.
    func testAStageOfATextHidesNothingElse() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r)
        try await focuses(r, window, "u")
        for (text, all) in [("1", "1"), ("2", "12"), ("0", "120"), ("0", "1200")] {
            try await inserts(window, text)
            let isIn = await until { await self.js(window.view, "u.value.length") == "\(all.count)" }
            XCTAssertTrue(isIn)
        }
        await copies(window, "'1'", "'1200'")
        XCTAssertTrue(r.commands.giveBack(r.id))
        let seen = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(seen, "Copy1")["value"], .string("1"))
        for name in ["User", "Copy2"] {
            XCTAssertEqual(node(seen, name)["filled"], .bool(true), name)
            XCTAssertTrue(node(seen, name)["value"] == nil, name)
        }
    }

    /// Where our script never ran nobody knows what was typed.
    func testADocumentNobodyListenedInTellsNoField() async throws {
        let r = try await opened("/form", at: Self.own), (window, id, _, _) = try await pair(r)
        _ = try await window.view.evaluateJavaScript("delete globalThis[Symbol.for('typed')]", in: nil, contentWorld: WebReader.world.world)
        let before = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(before, "Free")["value"], .string("free words"), "nobody was there")
        try presses(r, window.view)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let after = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(after, "Free")["filled"], .bool(true), "\(after)")
    }

    /// Rule 5: a password field as in a page, and a page that has a window reads its own fields as ever.
    func testAPasswordFieldAndThePageBelowAreAsInAPage() async throws {
        let r = try await opened("/form"), (_, id, _, _) = try await pair(r), seen = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(seen, "Code")["filled"], .bool(false))
        let typed = try await r.send("web.type", ["ref": seen.ref("Code"), "text": "made-up"], block: id)
        XCTAssertEqual(typed["done"], .bool(true), "\(typed)")
        let after = try await r.send("web.snapshot", block: id)
        XCTAssertEqual(node(after, "Code")["filled"], .bool(true))
        XCTAssertFalse("\(after)".contains("made-up"))
        let view = try r.view()
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view))
        _ = await js(view, "(i.focus(),1)")
        try XCTUnwrap(view as? any NSTextInputClient).insertText("below", replacementRange: NSRange(location: NSNotFound, length: 0))
        let isIn = await until { await self.js(view, "i.value") == "below" }
        XCTAssertTrue(isIn)
        r.window.makeFirstResponder(nil)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let page = try await r.send("web.snapshot")
        XCTAssertEqual(node(page, "Name")["value"], .string("below"), "\(page)")
    }
}
