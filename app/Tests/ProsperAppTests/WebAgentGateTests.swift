import AppKit
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class GateHost: WebBlockHost {
    var placed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append(id); return .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class GateRig {
    let blocks: WebBlocks, host = GateHost(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer, root: URL
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    /// Runs at every wait of an action on the page, before the wait.
    var during: (@MainActor () async -> Void)?
    var id = "w-none"

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer, root: URL) {
        (self.blocks, self.site, self.server, self.root) = (blocks, site, server, root)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
        commands.pictures.root = root
    }

    /// In a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { ContinuousClock.now + .seconds(60) }
        input.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: wait)
        }
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func block() throws -> WebBlock { try XCTUnwrap(blocks.blocks[id]) }
    func owner() throws -> WebOwner { try XCTUnwrap(commands.owners[id]) }
    var pictures: [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".png") } }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        let args = command == "web.list" ? args : args.merging(["block": id]) { given, _ in given }
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any]))
    }

    /// A button of the person that the page itself never gets: a real one could open a menu.
    func takes() throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: try view().convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        try view().input.noted(event)
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .array(let all)? = self["nodes"] else { XCTFail("no nodes in \(self)", line: line); return "none" }
        for case .object(let node) in all where node["label"] == .string(name) { if case .string(let ref)? = node["ref"] { return ref } }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #3621: the gate of the web commands. Every name leads to the row's own server, and nothing is looked up.
@MainActor final class WebAgentGateTests: WebBlockTestCase {
    private static let never = "http://acme-admin.okta-emea.com", signIn = "http://acme.okta-emea.com", other = internet
    private static let words = "acme-admin.okta-emea.com is never for agents: ask the person to do it"
    private static let personSigns = "the person signs in here: say what to press and they do it"

    private static let page = """
    <!doctype html><meta charset=utf-8><title>Secret title</title>
    <style>body{margin:8px}a,input,select,button{display:block;margin:6px 0;width:400px;height:30px;font:20px Helvetica}</style>
    <p>Secret words</p><input aria-label=Name><button aria-label=Greet onclick="CLICKS++">Greet</button>
    <select aria-label=Colour><option>Red<option>Blue</select><a aria-label=Away href="\(never)/page">Away</a>
    <script>var CLICKS=0;console.error('from '+location.host)</script>
    """

    private func rig() throws -> GateRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), proxy = try server(site), r = GateRig(blocks: blocks(proxy.proxy), site: site, server: proxy, root: tempDir("gate"))
        site.page("/page", Self.page)
        addTeardownBlock { @MainActor in
            r.during = nil
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        return r
    }

    private func opened(_ address: String, strict: Bool = false, line: UInt = #line) async throws -> GateRig {
        let r = try rig()
        try await opens(r, address, strict: strict, line: line)
        return r
    }

    private func opens(_ r: GateRig, _ address: String, strict: Bool = false, line: UInt = #line) async throws {
        var args: [String: Any] = ["url": address, "strict": strict]
        args["block"] = r.id == "w-none" ? nil : r.id
        let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": args, "from": "api"] as [String: Any]))
        guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { return XCTFail("\(reply)", line: line) }
        r.id = id
        try r.show()
    }

    /// As a script of the page does it.
    private func moves(_ r: GateRig, to address: String, line: UInt = #line) async throws {
        let block = try r.block(), origin = WebAddress.origin(URL(string: address))
        _ = await js(block.view, "location.href='\(address)',1")
        let isThere = await until { block.address == origin && !block.view.isLoading && block.shown?.absoluteString == address }
        XCTAssertTrue(isThere, "\(address) did not come: \(block.address)", line: line)
    }

    private func assertNever(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply, .failure(Self.words, code: "invalid"), note, line: line)
    }

    private static let args: [String: [String: Any]] = [
        "web.open": ["url": never + "/page"], "web.click": ["ref": "s1:e1"], "web.type": ["ref": "s1:e1", "text": "x"], "web.choose": ["ref": "s1:e1"], "web.steps": ["steps": [["click": "s1:e1"]]],
        "web.point": ["ref": "s1:e1", "note": "here"], "web.picked": ["pick": "p-1"], "web.sign_in": ["target": "t"], "web.wait": ["text": "Secret", "timeout": 1],
    ]

    // MARK: never

    func testAnOpenIsRefusedBeforeAnythingLoads() async throws {
        let r = try rig()
        let no = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": Self.never + "/page"], "from": "api"] as [String: Any]))
        assertNever(no)
        XCTAssertTrue(r.commands.owners.isEmpty && r.blocks.ids.isEmpty && r.host.placed.isEmpty)
        XCTAssertEqual(r.server.requests.count, 0)
        try await opens(r, Self.other + "/page")
        let asked = r.server.requests.count, again = try await r.send("web.open", ["url": Self.never + "/page"])
        assertNever(again)
        XCTAssertEqual(r.server.requests.count, asked)
        XCTAssertEqual(try r.block().address, Self.other, "its page stays")
    }

    /// Every command the registry has, later ones too; one the gate does not know gets nothing.
    func testEachCommandAgainstSuchAPage() async throws {
        let r = try await opened(Self.other + "/page")
        try await moves(r, to: Self.never + "/page")
        let names = r.registry.commands.keys.filter { $0.hasPrefix("web.") }.sorted(), free = ["web.close", "web.list", "web.picked", "web.sign_in"]
        XCTAssertGreaterThan(names.count, 12)
        XCTAssertEqual(Set(names), Set(WebBlockCommands.gates.keys))
        for name in names where !free.contains(name) { assertNever(try await r.send(name, Self.args[name] ?? [:]), name) }
        assertNever(try await r.send("web.wait", ["given": true]), "also the wait that reads nothing")
        let ran = WebBox(false)
        do {
            _ = try await r.commands.gated("web.later", r.registry, ["block": .string(r.id)]) { _, _ in ran.value = true; return .null }
            XCTFail("an unknown command ran")
        } catch let error as ControlError { XCTAssertEqual(error.code, "invalid") }
        XCTAssertFalse(ran.value)

        let list = try await r.send("web.list")
        guard case .array(let rows)? = list["blocks"], case .object(let row)? = rows.first else { return XCTFail("\(list)") }
        XCTAssertEqual([row["address"], row["title"]], [.string(Self.never), .string("")])
        let isTitled = await titled(r.blocks, r.id, "Secret title")
        XCTAssertTrue(isTitled, "the person's own tab has it")
        try await opens(r, Self.other + "/page")
        let sees = try await r.send("web.snapshot")
        XCTAssertEqual(sees.ok, true, "\(sees)")
        try await moves(r, to: Self.never + "/page")
        let closed = try await r.send("web.close")
        XCTAssertEqual(closed["closed"], .bool(true), "\(closed)")
    }

    /// A redirect: the block is there, so its id is told, and nothing of the page.
    func testAnOpenThatIsLedThere() async throws {
        let r = try rig()
        r.site.redirect("/go", to: Self.never + "/page")
        let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": Self.other + "/go"], "from": "api"] as [String: Any]))
        XCTAssertEqual([reply["state"], reply["address"], reply["title"], reply["reason"]], [.string("loaded"), .string(Self.never), .string(""), .string(Self.words)], "\(reply)")
    }

    /// The page goes there while the command waits. The address being asked for counts from the first moment.
    func testThePageGoesThereBetweenTheReadAndTheAnswer() async throws {
        let r = try await opened(Self.other + "/page"), view = try r.view(), away = URLRequest(url: try XCTUnwrap(URL(string: Self.never + "/never")))
        let hears = await until { ((try? r.owner().console.lines.count) ?? 0) > 0 }
        XCTAssertTrue(hears)

        // The console: right when its page is asked.
        let console = try r.owner().console, asks = WebBox(0)
        console.view = { [weak view] in
            asks.value += 1
            if asks.value == 1 { view?.load(away) }
            return view
        }
        assertNever(try await r.send("web.console"), "console")
        XCTAssertGreaterThan(asks.value, 0)
        console.view = { [weak view] in view }
        view.stopLoading()
        try await opens(r, Self.other + "/page")

        // A snapshot whose page is busy.
        _ = await js(view, "setTimeout(()=>{const end=Date.now()+500;while(Date.now()<end);},0)")
        let read = Task { @MainActor in try await r.send("web.snapshot") }
        let runs = await until { r.commands.owners[r.id]?.running != nil }
        XCTAssertTrue(runs)
        view.load(away)
        assertNever(try await read.value, "snapshot")
        view.stopLoading()
        try await opens(r, Self.other + "/page")

        // A picture, which must not stay on the disk either.
        r.commands.shoots = { view, end in
            let picture = await WebRawPicture.taken(of: view, until: end)
            view.load(away)
            return picture
        }
        assertNever(try await r.send("web.screenshot"), "picture")
        XCTAssertEqual(r.pictures, [])
    }

    /// Right before a click, and in the middle of a text.
    func testThePageGoesThereBeforeSomethingIsSent() async throws {
        let r = try await opened(Self.other + "/page"), view = try r.view(), away = URLRequest(url: try XCTUnwrap(URL(string: Self.never + "/never")))
        let seen = try await r.send("web.snapshot"), button = seen.ref("Greet")
        let clicked = try await r.send("web.click", ["ref": button])
        XCTAssertEqual(clicked["done"], .bool(true), "the control: \(clicked)")
        r.during = { view.load(away) }   // the first wait of the click comes before its button goes down
        assertNever(try await r.send("web.click", ["ref": button]), "click")
        r.during = nil
        let clicks = await js(view, "CLICKS")   // the page is still the one before
        XCTAssertEqual(clicks, "1", "only the first")
        view.stopLoading()
        try await opens(r, Self.other + "/page")
        let field = try await r.send("web.snapshot").ref("Name")

        r.during = { if await self.js(view, "document.querySelector('input').value.length>=3") == "true" { view.load(away) } }
        assertNever(try await r.send("web.type", ["ref": field, "text": "abcdefghij", "keys": true]), "type")
        r.during = nil
        view.stopLoading()
        let text = await js(view, "document.querySelector('input').value")
        XCTAssertTrue(text.hasPrefix("abc") && text.count < 10, text)
    }

    /// The click was sent, so it is no error; nothing of the page that came is told.
    func testAClickThatLeadsThere() async throws {
        let r = try await opened(Self.other + "/page"), seen = try await r.send("web.snapshot"), block = try r.block(), view = block.view
        let away = URLRequest(url: try XCTUnwrap(URL(string: Self.never + "/never")))
        // The page has the click, and the command still waits for the word of that.
        r.during = { if await self.js(view, "CLICKS") == "1" { view.load(away) } }
        let sent = try await r.send("web.click", ["ref": seen.ref("Greet")])
        r.during = nil
        XCTAssertEqual([sent["done"], sent["changes"], sent["reason"]], [.bool(true), .null, .string(Self.words)], "\(sent)")
        view.stopLoading()
        try await opens(r, Self.other + "/page")

        r.site.page("/page", Self.page.replacingOccurrences(of: "Secret", with: "Hidden"))
        let again = try await r.send("web.snapshot"), reply = try await r.send("web.click", ["ref": again.ref("Away")])
        XCTAssertEqual(reply["done"], .bool(true), "\(reply)")
        XCTAssertFalse("\(reply)".contains("Hidden"))
        let isThere = await until { block.address == Self.never }
        XCTAssertTrue(isThere)
        assertNever(try await r.send("web.snapshot"))
    }

    func testWhatItWritesToTheConsoleIsNotKept() async throws {
        let r = try await opened(Self.other + "/page"), owner = try r.owner()
        let hears = await until { owner.console.lines.contains { $0.text == "from page.example.test" } }
        XCTAssertTrue(hears, "the control")
        try await moves(r, to: Self.never + "/page")
        let view = try r.view(), isKnown = await until { owner.console.neverHost == "acme-admin.okta-emea.com" }
        XCTAssertTrue(isKnown)
        _ = await js(view, "(console.error('code 1234'),alert('code 1234'),1)")
        await owner.console.asks(within: .seconds(2))
        XCTAssertEqual(owner.console.lines.map(\.text), [])
        try await moves(r, to: Self.other + "/page")
        let hearsAgain = await until { owner.console.lines.contains { $0.text == "from page.example.test" } }
        XCTAssertTrue(hearsAgain)
        XCTAssertFalse(owner.console.lines.contains { $0.text.contains("1234") || $0.text.contains("okta") })
    }

    /// Both open themselves to the page around them, as names of one site can. The other frame shows that this works.
    func testAFrameOfSuchAHostIsNotReadNotShownAndGetsNoKey() async throws {
        let inner = "<!doctype html><title>in</title><script>document.domain='okta-emea.com'</script><button aria-label=Inside style='width:200px;height:40px'>Inside</button><input aria-label=Field>"
        func outer(_ host: String) -> String {
            "<!doctype html><title>out</title><script>document.domain='okta-emea.com'</script><button aria-label=Around>x</button><iframe src='http://\(host)/inner' style='width:400px;height:200px'></iframe>"
        }
        for (host, isNever) in [("plain.okta-emea.com", false), ("acme-admin.okta-emea.com", true)] {
            let r = try rig()
            r.site.page("/inner", inner)
            r.site.page("/outer", outer(host))
            try await opens(r, "http://shop.okta-emea.com/outer")
            let view = try r.view(), isOpen = await until { await self.js(view, "document.querySelector('iframe').contentDocument.title") == "in" }
            XCTAssertTrue(isOpen, "the page can read it: \(host)")
            let seen = try await r.send("web.snapshot"), picture = try await r.send("web.screenshot")
            XCTAssertEqual("\(seen)".contains("Inside"), !isNever, "\(seen)")
            XCTAssertEqual(picture["covered"], .number(isNever ? 1 : 0), "\(picture)")
            _ = await js(view, "(document.querySelector('iframe').contentDocument.querySelector('input').focus(),1)")
            for key in ["tab", "escape", "enter"] {
                let sent = try await r.send("web.type", ["key": key])
                XCTAssertEqual(sent.ok, !isNever, "\(key) \(sent)")
                if isNever { XCTAssertEqual(sent.code, "invalid", "\(sent)") }
                _ = await js(view, "(document.querySelector('iframe').contentDocument.querySelector('input').focus(),1)")
            }
            r.blocks.closeAll()
        }
    }

    // MARK: the mark

    private func giveBack(_ r: GateRig, line: UInt = #line) throws { XCTAssertTrue(r.commands.giveBack(r.id), line: line) }

    private func clicks(_ r: GateRig, line: UInt = #line) async throws -> ControlReply {
        let seen = try await r.send("web.snapshot")
        XCTAssertEqual(seen.ok, true, "reading stays free: \(seen)", line: line)
        return try await r.send("web.click", ["ref": seen.ref("Greet", line: line)])
    }

    func testAfterThePersonSignedInOnlyTheyPressOnSuchAPage() async throws {
        let r = try await opened(Self.signIn + "/page")
        let first = try await clicks(r), typed = try await r.send("web.type", ["ref": try await r.send("web.snapshot").ref("Name"), "text": "me", "key": "tab"])
        XCTAssertEqual([first["done"], typed["done"]], [.bool(true), .bool(true)], "\(first) \(typed)")
        XCTAssertFalse(try r.block().personSignedIn, "the agent's own press and keys are not the person's")

        try r.takes()
        XCTAssertTrue(try r.block().personSignedIn)
        try giveBack(r)
        let no = ControlReply.failure(Self.personSigns, code: "invalid")
        let click = try await clicks(r), seen = try await r.send("web.snapshot")
        XCTAssertEqual(click, no)
        for (name, args) in [("web.type", ["ref": seen.ref("Name"), "text": "x"]), ("web.type", ["key": "enter"]), ("web.choose", ["ref": seen.ref("Colour"), "options": ["Blue"]]),
                             ("web.steps", ["steps": [["click": seen.ref("Greet")]]])] as [(String, [String: Any])] {
            let reply = try await r.send(name, args)
            XCTAssertEqual(reply, no, name)
        }
        let picture = try await r.send("web.screenshot"), console = try await r.send("web.console"), point = try await r.send("web.point", ["ref": seen.ref("Greet"), "note": "Press this"])
        XCTAssertEqual([picture.ok, console.ok, point.ok], [true, true, true], "\(picture) \(console) \(point)")

        // Every other page goes on as before, but for one that gives rights to another program.
        try await opens(r, Self.other + "/page?client_id=1")
        XCTAssertTrue(try r.block().personSignedIn)
        let free = try await clicks(r)
        XCTAssertEqual(free["done"], .bool(true), "\(free)")
        for query in ["client_id=1&redirect_uri=x", "client_id=1&response_type=code", "SAMLRequest=x", "user_code=x"] {
            try await opens(r, Self.other + "/page?" + query)
            let asks = try await clicks(r)
            XCTAssertEqual(asks, no, query)
        }

        // Another view has another store.
        try await opens(r, Self.signIn + "/page", strict: true)
        XCTAssertFalse(try r.block().personSignedIn)
    }

    func testAPressElsewhereIsNoSignInAndOneBeforeSharingIs() async throws {
        let r = try await opened(Self.other + "/page?client_id=1&redirect_uri=x")
        try r.takes()
        XCTAssertFalse(try r.block().personSignedIn)
        try giveBack(r)
        let goesOn = try await clicks(r)
        XCTAssertEqual(goesOn["done"], .bool(true), "\(goesOn)")

        let own = try rig()
        guard case .loaded(let id) = await own.commands.openForPerson(beside: "api", address: Self.signIn + "/page") else { return XCTFail("not loaded") }
        own.id = id
        try own.show()
        try own.takes()
        XCTAssertTrue(try own.block().personSignedIn)
        own.commands.setShared(true, for: id)
        try own.view().input.now = { ContinuousClock.now + .seconds(120) }   // the seconds after a press are over
        let no = try await clicks(own)
        XCTAssertEqual(no, .failure(Self.personSigns, code: "invalid"))
    }

    /// The page turns into one that asks, without a load, while the agent types.
    func testAPageThatBecomesOneThatAsksInTheMiddleOfAText() async throws {
        let r = try await opened(Self.signIn + "/page")
        try r.takes()
        try giveBack(r)
        try await opens(r, Self.other + "/page")
        let view = try r.view(), seen = try await r.send("web.snapshot")
        r.during = { _ = await self.js(view, "(document.querySelector('input').value.length===3&&history.pushState(0,'','?user_code=1'),1)") }
        let reply = try await r.send("web.type", ["ref": seen.ref("Name"), "text": "abcdefghij", "keys": true])
        r.during = nil
        XCTAssertEqual(reply, .failure(Self.personSigns, code: "invalid"))
        let text = await js(view, "document.querySelector('input').value")
        XCTAssertTrue(text.hasPrefix("abc") && text.count < 10, text)
    }
}
