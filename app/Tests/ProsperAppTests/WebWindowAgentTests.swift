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

    private nonisolated static func page(_ path: String) -> String {
        """
        <!doctype html><title>links</title><style>button,input,select{display:block;width:300px;height:40px}</style>
        <button id=l aria-label=Sign onclick="sign()">x</button><button id=b aria-label=Plain onclick="CLICKS++">x</button><input id=i aria-label=Name>
        <select id=s aria-label=List><option>one<option>two</select><p id=p></p>
        <script>var W=null,CLICKS=0;function sign(){W=window.open('\(there)\(path)','w','width=500,height=600')}</script>
        """
    }
    private nonisolated static func answer(_ q: WebTestServer.Request) -> WebTestServer.Reply? {
        guard ["/login", "/close"].contains(q.path) else { return nil }
        return .init(type: "text/html", body: """
            <!doctype html><title>code 1234</title><button aria-label=Allow onclick="PRESSED++">x</button>
            <script>var PRESSED=0;\(q.path == "/close" ? "window.close()" : "")</script>
            """)
    }

    /// The session's block shows the page, whose button opens `path` of the other site. `persons`: the person opened it and has not shared it.
    private func opened(_ path: String = "/login?code=77#part", persons: Bool = false, line: UInt = #line) async throws -> WindowRig {
        let site = WebTestSite(), proxy = try server { q, done in if let own = Self.answer(q) { done(own) } else { site.answer(q, done) } }
        let r = WindowRig(blocks: blocks(proxy.proxy), server: proxy)
        site.page("/page", Self.page(path))
        site.page("/two", "<!doctype html><title>two</title>")
        addTeardownBlock { @MainActor in r.blocks.closeAll() }
        if persons {
            guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: Self.internet + "/page") else { XCTFail("not loaded", line: line); return r }
            r.id = id
        } else {
            let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": Self.internet + "/page"], "from": "api"] as [String: Any]))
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
    private static func conflict(_ id: String) -> String { "a window of this page is open, block \(id): web.close it, or wait until the person is done in it" }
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
        for ref in [seen.ref("Plain"), theirs] {
            let reply = try await r.send("web.click", ["ref": ref], block: id)
            XCTAssertEqual(reply.code, "unavailable", "\(reply)")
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

    // MARK: until #3691

    func testNothingReadsTheWindowOrActsInIt() async throws {
        let r = try await opened(), (window, id, _, _) = try await pair(r)
        let words = "\(id) is a window of block \(r.id), and no agent reads or uses one yet: the person goes on in it, or web.close it"
        for (command, args) in [("web.snapshot", [:]), ("web.screenshot", [:]), ("web.console", [:]), ("web.wait", ["text": "Allow", "timeout": 1]), ("web.click", ["ref": "s1:e1"]),
                                ("web.type", ["key": "enter"]), ("web.choose", ["ref": "s1:e1", "value": "1"]), ("web.steps", ["steps": [["click": "s1:e1"]]]),
                                ("web.point", ["ref": "s1:e1", "note": "here"])] as [(String, [String: Any])] {
            assertRefused(try await r.send(command, args, block: id), "unavailable", words, command)
        }
        // Each command that is for a page is one of these.
        XCTAssertEqual(WebBlockCommands.gates.filter { $0.value.needsPage && $0.key != "web.reload" }.count, 9)
        let pressed = await js(window.view, "PRESSED")
        XCTAssertEqual(pressed, "0")
    }
}
