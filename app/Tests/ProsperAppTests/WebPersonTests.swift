import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class PersonHost: WebBlockHost {
    var live: Set<String> = ["api", "api-qa"], ended: Set<String> = [], placement = WebPlacement.shown
    var placed: [String] = [], removed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append(id); return placement }
    func remove(_ id: String) { removed.append(id) }
    func isLive(session: String) -> Bool { live.contains(session) }
    func hasEnded(session: String) -> Bool { ended.contains(session) }
}

@MainActor private final class PersonLog: ControlChangeLog {
    var changes: [ControlChange] = []
    func sender(for session: String) -> String? { nil }
    func record(command: String, change: ControlChange, sender: String?) { changes.append(change) }
}

@MainActor private final class PersonRig {
    let blocks: WebBlocks, log = PersonLog(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer
    var host: PersonHost?, notes: [String] = [], windows: [NSWindow] = []
    /// Runs at every wait of an action on the page, before the wait.
    var during: (@MainActor () async -> Void)?

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer) {
        (self.blocks, self.site, self.server) = (blocks, site, server)
        let host = PersonHost()
        self.host = host
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        r.changeLog = log
        commands.register(into: &r)
        registry = r
        blocks.note = { [weak self] in self?.notes.append($0) }
    }

    func view(_ id: String) -> WebBlockView? { blocks.view(for: id) as? WebBlockView }
    /// The person's block that was placed last.
    var last: String { host?.placed.last ?? "w-none" }

    /// Puts the view in a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show(_ id: String) throws {
        let view = try XCTUnwrap(view(id)), input = view.input
        let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        windows.append(window)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: wait)
        }
    }

    func send(_ command: String, _ args: [String: Any] = [:], from: String = "api") async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": from] as [String: Any]))
    }

    /// The person opens `address`; the id of the block.
    func opens(_ address: String, in session: String = "api", strict: Bool = false, line: UInt = #line) async -> String {
        let answer = await commands.openForPerson(beside: session, address: address, strict: strict)
        XCTAssertEqual(answer, .loaded(last), line: line)
        return last
    }

    func agentOpens(_ url: String, from: String = "api", line: UInt = #line) async throws -> String {
        let reply = try await send("web.open", ["url": url], from: from)
        XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)", line: line)
        guard case .string(let id)? = reply["block"] else { return "w-none" }
        return id
    }

    func listed(from: String = "api") async throws -> [String] {
        guard case .array(let all)? = try await send("web.list", from: from)["blocks"] else { XCTFail("no list"); return [] }
        return all.compactMap { if case .object(let o) = $0, case .string(let id)? = o["block"] { id } else { nil } }
    }

    func back(_ id: String) -> [String] { view(id)?.backForwardList.backList.map(\.url.absoluteString) ?? [] }
    func forward(_ id: String) -> [String] { view(id)?.backForwardList.forwardList.map(\.url.absoluteString) ?? [] }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .array(let all)? = self["nodes"] else { XCTFail("no nodes in \(self)", line: line); return "none" }
        for case .object(let node) in all where node["label"] == .string(name) {
            if case .string(let ref)? = node["ref"] { return ref }
        }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #2836: blocks the person opens and moves around in, and that no agent knows of them until they are shared.
@MainActor final class WebPersonTests: WebBlockTestCase {
    private static let one = WebBlockTestCase.internet + "/one", two = "http://other.example.test/two"

    private func rig(_ make: (@MainActor (WebTestServer) -> WebBlocks)? = nil) throws -> PersonRig {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = make?(proxy) ?? blocks(proxy.proxy)
        site.page("/one", "<!doctype html><title>one</title><a id=l href='\(Self.two)'>x</a>")
        site.page("/two", "<!doctype html><title>two</title>")
        site.page("/form", "<!doctype html><title>form</title><textarea id=ta aria-label=Notes style='width:300px;height:60px'></textarea>")
        let r = PersonRig(blocks: b, site: site, server: local)
        addTeardownBlock { @MainActor in
            r.during = nil
            if !r.windows.isEmpty { try? await Task.sleep(for: .seconds(1)) }   // WebKit's Screen Time answer
            b.closeAll()
            EngineHost.current.defaults.removeObject(forKey: key)
        }
        return r
    }

    /// Every command that names a block, on `id` and on one that never was: the same answers.
    private func assertUnknown(_ r: PersonRig, _ id: String, from: String = "api", line: UInt = #line) async throws {
        for (command, args) in [("web.open", ["url": r.server.url("/two")]), ("web.snapshot", [:]), ("web.click", ["ref": "s1:e1"]),
                                ("web.type", ["key": "enter"]), ("web.close", [:])] as [(String, [String: Any])] {
            let reply = try await r.send(command, args.merging(["block": id]) { $1 }, from: from)
            let never = try await r.send(command, args.merging(["block": "w-000000"]) { $1 }, from: from)
            XCTAssertEqual(never.code, "gone", command, line: line)
            XCTAssertEqual(reply, never, command, line: line)
        }
        let list = try await r.listed(from: from)
        XCTAssertFalse(list.contains(id), line: line)
    }

    // MARK: the typed address

    func testWhatThePersonTypesBecomesAnAddress() {
        let long = String(repeating: "a", count: 2048) + ".example.com"
        for (text, want) in [
            ("  example.com \n", "https://example.com"), ("example.com/a?b=c#d", "https://example.com/a?b=c#d"), ("Example.com:8443/x", "https://Example.com:8443/x"),
            ("example.com/@name?m=a:b@c", "https://example.com/@name?m=a:b@c"), ("example.com?q=1", "https://example.com?q=1"),
            ("localhost:3000", "http://localhost:3000"), ("LOCALHOST", "http://LOCALHOST"), ("127.0.0.1:8080/x", "http://127.0.0.1:8080/x"), ("[::1]:3000", "http://[::1]:3000"),
            ("http://example.com/x", "http://example.com/x"), ("HTTPS://example.com", "HTTPS://example.com"), ("https://localhost", "https://localhost"),
        ] { XCTAssertEqual(WebTyped(text), .address(want), text) }
        for (text, why) in [
            ("", "type an address"), (" \n", "type an address"), ("two words", "no web search"), ("https://example.com/a b", "no web search"),
            ("word", "a whole address"), ("word:3000", "a whole address"), ("word/x.y", "a whole address"), ("http://word", "host names with a dot"),
            ("file:///etc/hosts", "only http and https"), ("javascript:alert(1)", "only http and https"), ("javascript:1", "a whole address"),
            ("data:text/html,x", "only http and https"), ("about:blank", "only http and https"), ("ftp://example.com", "only http and https"),
            ("example.com:", "only http and https"), ("example.com:99999", "port"), ("me:secret@example.com", "password"), ("me@example.com", "password"),
            ("https://me:secret@example.com", "password"), ("10.0.0.1", "no other IP"), ("192.168.1.1:80/x", "no other IP"), ("[::2]", "no other IP"),
            ("printer.local", "host names with a dot"), (long, "2 KB"),
        ] {
            guard case .refused(let reason) = WebTyped(text) else { XCTFail("\(text) opens"); continue }
            XCTAssertTrue(reason.contains(why), "\(text): \(reason)")
            XCTAssertFalse(reason.contains("secret"), reason)
        }
    }

    func testARefusedAddressLoadsNothingAndLeavesThePage() async throws {
        let r = try rig(), host = try XCTUnwrap(r.host)
        for text in ["two words", "file:///etc/hosts", "10.0.0.1"] {
            let answer = await r.commands.openForPerson(beside: "api", address: text)
            guard case .refused = answer else { XCTFail("\(text): \(answer)"); continue }
        }
        let stranger = await r.commands.openForPerson(beside: "nobody", address: r.server.url("/two"))
        guard case .refused = stranger else { return XCTFail("\(stranger)") }
        XCTAssertEqual(host.placed, [])
        host.placement = .notShown(reason: "no-room")
        let hidden = await r.commands.openForPerson(beside: "api", address: r.server.url("/two"))
        XCTAssertEqual(hidden, .notShown(reason: "no-room"))
        XCTAssertTrue(r.commands.owners.isEmpty && r.blocks.ids.isEmpty)
        XCTAssertEqual(r.server.connections, 0)

        host.placement = .shown
        let id = await r.opens(r.server.url("/two")), view = r.view(id), asked = r.server.requests.count
        for text in ["two words", "javascript:alert(1)", "http://me:secret@localhost:\(r.server.port)/one"] {
            let answer = await r.commands.go(id, to: text)
            guard case .refused = answer else { XCTFail("\(text): \(answer)"); continue }
        }
        XCTAssertEqual(r.server.requests.count, asked)
        XCTAssertTrue(view != nil && r.view(id) === view)
        XCTAssertEqual(r.commands.fullAddress(of: id), r.server.url("/two"))
        let none = await r.commands.go("w-none", to: "example.com")
        XCTAssertEqual(none, .refused("the page is closed"))
    }

    // MARK: not there for an agent

    func testAnUnsharedBlockIsNotThereForAnyAgent() async throws {
        let r = try rig(), empty = try await r.send("web.list"), id = await r.opens(Self.one)
        for session in ["api", "api-qa"] { try await assertUnknown(r, id, from: session) }
        let list = try await r.send("web.list")
        XCTAssertEqual(list, empty)
        // While it loads, after a crash, and after a load that failed.
        r.blocks.loadLimit = .seconds(3)
        let loads = Task { await r.commands.go(id, to: Self.internet + "/never") }
        let began = await until { r.commands.moves(of: id)?.isLoading == true }
        XCTAssertTrue(began)
        try await assertUnknown(r, id)
        let failed = await loads.value
        guard case .failed(id, _) = failed else { return XCTFail("\(failed)") }
        XCTAssertTrue(r.blocks.state(of: id) == nil)
        try await assertUnknown(r, id)
        let again = await r.commands.go(id, to: Self.one), view = try XCTUnwrap(r.view(id))
        XCTAssertEqual(again, .loaded(id))
        view.guardian.webViewWebContentProcessDidTerminate(view)
        try await assertUnknown(r, id)
        XCTAssertTrue(r.log.changes.isEmpty)
        XCTAssertEqual(r.host?.removed, [])
        XCTAssertFalse(r.notes.isEmpty)
        XCTAssertFalse(r.notes.contains { $0.contains("example") }, "\(r.notes)")
        XCTAssertEqual(r.commands.sharing(of: id), .unshared)
    }

    func testTwelveBlocksWithSomeOfThePersons() async throws {
        let r = try rig(), host = try XCTUnwrap(r.host), url = r.server.url("/two")
        host.live = ["s1", "s2", "gone"]
        let first = await r.opens(url, in: "gone"), agents = try await r.agentOpens(url, from: "gone")
        let mine = await r.opens(url, in: "s2")
        var theirs: [String] = []
        for _ in 0..<9 { theirs.append(try await r.agentOpens(url, from: "s2")) }
        host.live = ["s1", "s2"]
        let full = try await r.send("web.open", ["url": url], from: "s1"), own = try await r.send("web.open", ["url": url], from: "s2")
        for reply in [full, own] {
            XCTAssertEqual(reply.code, "busy", "\(reply)")
            XCTAssertFalse([first, mine].contains { reply.error?.contains($0) == true }, "\(reply)")
        }
        XCTAssertTrue(full.error?.contains("all belong to other sessions") == true, "\(full)")
        XCTAssertTrue(own.error?.contains("your session has \(theirs.joined(separator: ", ")):") == true, "\(own)")
        let person = await r.commands.openForPerson(beside: "s1", address: url)
        guard case .refused(let why) = person else { return XCTFail("\(person)") }
        XCTAssertTrue(why.contains("12"), why)

        host.ended = ["gone"]
        _ = try await r.agentOpens(url, from: "s1")
        XCTAssertEqual(host.removed, [agents], "the person's is older, and stays")
        let busy = try await r.send("web.open", ["url": url], from: "s1")
        XCTAssertEqual(busy.code, "busy", "\(busy)")
        XCTAssertTrue(r.view(first) != nil)
        r.commands.setShared(true, for: first)
        _ = await r.opens(url, in: "s1")
        XCTAssertEqual(host.removed, [agents, first], "a shared one is an ordinary block, and the person's open takes places too")
        XCTAssertEqual(r.blocks.ids.count, 12)
    }

    func testThePersonsStrictOnAnUnsharedBlockIsNotNoticed() async throws {
        let r = try rig(), id = await r.opens(Self.one), view = r.view(id)
        r.commands.setStrict(true, for: id)
        let agents = try await r.send("web.open", ["url": r.server.url("/two"), "strict": false])
        XCTAssertEqual(agents["strict"], .bool(false), "\(agents)")
        // The next open is an address or a page that has to be opened again, not a reload.
        let reloaded = await r.commands.reload(id)
        XCTAssertEqual(reloaded, .over)
        XCTAssertTrue(r.view(id) === view && r.blocks.state(of: id)?.isStrict == false)
        let went = await r.commands.go(id, to: Self.one)
        XCTAssertEqual(went, .loaded(id))
        XCTAssertEqual(r.blocks.state(of: id)?.isStrict, true)
    }

    // MARK: sharing

    func testShareUseAndUnshareWhileACommandWaits() async throws {
        let r = try rig(), id = await r.opens(r.server.url("/form?token=1"))
        try r.show(id)
        r.commands.setShared(true, for: id)
        XCTAssertEqual(r.commands.sharing(of: id), .shared)
        let list = try await r.send("web.list"), others = try await r.listed(from: "api-qa")
        XCTAssertTrue("\(list)".contains(id) && !"\(list)".contains("token"), "\(list)")
        XCTAssertEqual(others, [], "still only its own session's")
        // The person has just used the page in the eyes of nobody: the open is no click.
        let seen = try await r.send("web.snapshot", ["block": id]), ref = seen.ref("Notes")
        r.during = {
            let there = await self.js(r.view(id), "ta.value.length")
            if there != "0" { r.commands.setShared(false, for: id) }
        }
        let stopped = try await r.send("web.type", ["block": id, "ref": ref, "text": String(repeating: "c", count: 2000)])
        XCTAssertEqual(stopped.code, "gone", "\(stopped)")
        r.during = nil
        let length = Int(await js(r.view(id), "ta.value.length")) ?? 0
        XCTAssertTrue((1..<2000).contains(length), "\(length)")
        try await assertUnknown(r, id)

        r.commands.setShared(true, for: id)
        for use in [("web.click", ["ref": ref]), ("web.type", ["ref": ref, "text": "x"])] as [(String, [String: Any])] {
            let old = try await r.send(use.0, use.1.merging(["block": id]) { $1 })
            XCTAssertEqual(old.code, "conflict", "\(old)")
        }
        let new = try await r.send("web.snapshot", ["block": id])
        XCTAssertNotEqual(new.ref("Notes"), ref)
        // An agent's own block cannot be taken back.
        let agents = try await r.agentOpens(r.server.url("/two"))
        r.commands.setShared(false, for: agents)
        let all = try await r.listed()
        XCTAssertEqual(all, [id, agents])
        XCTAssertEqual(r.commands.sharing(of: agents), .agents)
    }

    func testUnshareEndsAnAgentsOpenAndItsUndo() async throws {
        let r = try rig(), id = await r.opens(r.server.url("/one")), view = r.view(id)
        r.commands.setShared(true, for: id)
        r.blocks.loadLimit = .seconds(1)
        let failed = try await r.send("web.open", ["url": r.server.url("/never"), "block": id])
        XCTAssertEqual(failed["state"], .string("failed"), "\(failed)")
        r.blocks.loadLimit = .seconds(20)
        let made = try await r.send("web.open", ["url": r.server.url("/one"), "block": id])
        XCTAssertEqual(made["state"], .string("loaded"), "\(made)")
        let undo = r.log.changes.last?.undo, count = r.log.changes.count, now = r.view(id)
        XCTAssertTrue(undo != nil && now != nil && now !== view, "the agent's open made it again")

        let opens = Task { try await r.send("web.open", ["url": r.server.url("/never"), "block": id]) }
        let asked = await until { r.server.saw("/never") == 2 }
        XCTAssertTrue(asked)
        r.commands.setShared(false, for: id)
        let reply = try await opens.value
        XCTAssertEqual(reply.code, "gone", "\(reply)")
        XCTAssertEqual(r.log.changes.count, count)
        XCTAssertTrue(r.view(id) === now, "the person's page stays")
        let idle = await until(.seconds(5)) { r.commands.moves(of: id)?.isLoading == false }
        XCTAssertTrue(idle)
        undo?()
        XCTAssertTrue(r.view(id) === now, "an old Undo closes no block of the person")
        try await assertUnknown(r, id)
    }

    // MARK: moving around

    func testBackAndForwardOverTwoHostsStayInTheHistory() async throws {
        let r = try rig(), id = await r.opens(Self.one)
        let idle = await until(.seconds(5)) { r.commands.moves(of: id) == WebMoves(canGoBack: false, canGoForward: false, isLoading: false) }
        XCTAssertTrue(idle)
        XCTAssertFalse(r.commands.back(id))
        _ = await js(r.view(id), "(l.click(),1)")
        _ = await titled(r.blocks, id, "two")
        XCTAssertEqual(r.back(id), [Self.one])
        for round in 0..<2 {
            XCTAssertTrue(r.commands.back(id))
            var there = await titled(r.blocks, id, "one")
            XCTAssertTrue(there, "round \(round)")
            XCTAssertEqual(r.back(id), [])
            XCTAssertEqual(r.forward(id), [Self.two])
            XCTAssertEqual(r.blocks.state(of: id)?.address, Self.internet)
            XCTAssertEqual(r.commands.fullAddress(of: id), Self.one)
            XCTAssertTrue(r.commands.forward(id))
            there = await titled(r.blocks, id, "two")
            XCTAssertTrue(there, "round \(round)")
            XCTAssertEqual(r.back(id), [Self.one])
            XCTAssertEqual(r.forward(id), [])
        }
        XCTAssertFalse(r.commands.forward(id))
        let view = r.view(id), went = await r.commands.go(id, to: Self.internet + "/form")
        XCTAssertEqual(went, .loaded(id))
        XCTAssertTrue(r.view(id) === view, "its sign-ins stay")
        XCTAssertEqual(r.back(id), [Self.one, Self.two])
        let kept = await js(view, "(ta.value='gone after a reload',1)"), reloaded = await r.commands.reload(id)
        XCTAssertEqual(kept, "1")
        XCTAssertEqual(reloaded, .over)
        let empty = await until { await self.js(view, "document.readyState+ta.value") == "complete" }
        XCTAssertTrue(empty)
        XCTAssertEqual(r.back(id), [Self.one, Self.two])
        // The other kind gets a view of its own, as for an agent.
        let local = await r.commands.go(id, to: "127.0.0.1:\(r.server.port)/two")
        XCTAssertEqual(local, .loaded(id))
        XCTAssertTrue(r.view(id) !== view)
    }

    /// #2846: an address on a page that hangs waits for the page first. A newer address, a stop and a step back end that wait.
    func testWhatThePersonDoesOnAPageThatHangsEndsTheWaitForIt() async throws {
        let r = try rig(), hangs = r.server.url("/hangs"), two = r.server.url("/two")
        r.site.page("/hangs", "<title>hangs</title>x<script>setTimeout(()=>{fetch('/now');setTimeout(()=>{while(true);},100)},500)</script>")
        let id = await r.opens(r.server.url("/one")), view = try XCTUnwrap(r.view(id))
        for act in ["address", "stop", "back"] {
            r.blocks.answerLimit = .seconds(3)   // the round before may have left it hanging
            let before = r.server.saw("/now"), there = await r.commands.go(id, to: hangs), said = await until { r.server.saw("/now") > before }
            XCTAssertEqual(there, .loaded(id), act)
            XCTAssertTrue(said, act)
            try await Task.sleep(for: .milliseconds(300))
            r.blocks.answerLimit = .seconds(600)
            let first = WebBox<WebPersonAnswer?>(nil), asked = r.server.saw("/two")
            Task { first.value = await r.commands.go(id, to: two) }
            let waits = await until { view.guardian.block?.question != nil }
            XCTAssertTrue(waits, "the page hangs: \(act)")
            r.blocks.answerLimit = .milliseconds(200)
            switch act {
            case "address":
                let next = await r.commands.go(id, to: r.server.url("/one"))
                XCTAssertEqual(next, .loaded(id))
            case "stop": r.commands.stop(id)
            default: XCTAssertTrue(r.commands.back(id))
            }
            let ended = await until(.seconds(3)) { first.value != nil }
            XCTAssertTrue(ended, act)
            XCTAssertEqual(first.value, .over, act)
            await settle()
            XCTAssertEqual(r.server.saw("/two"), asked, act)
            XCTAssertTrue(r.view(id) === view, act)
            XCTAssertEqual(r.blocks.state(of: id)?.isCrashed, false, act)
        }
        let last = await r.commands.go(id, to: two)
        XCTAssertEqual(last, .loaded(id))
        XCTAssertTrue(r.view(id) === view)
    }

    func testStopAndTheNextAddressKeepThePage() async throws {
        let r = try rig(), id = await r.opens(Self.one), view = r.view(id), never = Self.internet + "/never"
        let first = Task { await r.commands.go(id, to: never) }
        var loads = await until { view?.isLoading == true }
        XCTAssertTrue(loads)
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.one, "the page on screen")
        let second = await r.commands.go(id, to: Self.two), older = await first.value
        XCTAssertEqual(older, .over)
        XCTAssertEqual(second, .loaded(id))
        XCTAssertTrue(r.view(id) === view)
        XCTAssertEqual(r.back(id), [Self.one])

        let third = Task { await r.commands.go(id, to: never) }
        loads = await until { view?.isLoading == true }
        XCTAssertTrue(loads)
        r.commands.stop(id)
        let stopped = await third.value
        XCTAssertEqual(stopped, .over)
        XCTAssertTrue(r.view(id) === view)
        let still = await until(.seconds(5)) { r.commands.moves(of: id) == WebMoves(canGoBack: true, canGoForward: false, isLoading: false) }
        XCTAssertTrue(still)
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.two)

        let fourth = Task { await r.commands.go(id, to: never) }
        loads = await until { view?.isLoading == true }
        XCTAssertTrue(loads)
        XCTAssertTrue(r.commands.back(id))
        let left = await fourth.value, there = await titled(r.blocks, id, "one")
        XCTAssertEqual(left, .over)
        XCTAssertTrue(there)
        XCTAssertTrue(r.view(id) === view)
    }

    /// #2856: starts `go` and comes back in the turn in which the view begins to load.
    private func begins(_ r: PersonRig, _ id: String, _ address: String, line: UInt = #line) async -> Task<WebPersonAnswer, Never> {
        let view = r.view(id), idle = await until { view?.isLoading == false }
        XCTAssertTrue(idle, line: line)
        let going = Task { await r.commands.go(id, to: address) }
        let end = ContinuousClock.now + .seconds(15)
        while view?.isLoading == false, ContinuousClock.now < end { await Task.yield() }
        XCTAssertEqual(view?.isLoading, true, line: line)
        return going
    }

    /// #2856: WebKit loses a stopLoading just before an internet load starts, and the view said it loads for good.
    func testAStopRightAfterTheAddressEndsTheLoad() async throws {
        let r = try rig()
        for (page, rounds) in [(Self.one, 10), (r.server.url("/one"), 3)] {
            let id = await r.opens(page), view = r.view(id), never = page.replacingOccurrences(of: "/one", with: "/never")
            for round in 0..<rounds {
                let going = await begins(r, id, never)
                if round % 2 == 1 { try await Task.sleep(for: .milliseconds(2)) }   // after the guard's yes
                r.commands.stop(id)
                XCTAssertEqual(r.commands.fullAddress(of: id), page, "\(round)")
                let answer = await going.value
                XCTAssertEqual(answer, .over, "\(round)")
                let idle = await until { r.commands.moves(of: id)?.isLoading == false }
                guard idle else { return XCTFail("\(page) \(round)") }
                XCTAssertEqual(r.commands.fullAddress(of: id), page, "\(round)")
                XCTAssertEqual(r.blocks.state(of: id)?.title, "one", "\(round)")
                XCTAssertTrue(r.view(id) === view, "\(round)")
            }
        }
    }

    /// #2856: the stop that waits for the start of its load ends no later one, and that load does not come after all.
    func testWhatComesRightAfterAStopIsNotStopped() async throws {
        let r = try rig(), never = Self.internet + "/never", form = Self.internet + "/form"
        for answered in [false, true] {
            for act in ["back", "address", "reload", "load"] {
                let id = await r.opens(Self.one), what = "\(act) \(answered)", there = await r.commands.go(id, to: form)
                XCTAssertEqual(there, .loaded(id), what)
                let mark = await js(r.view(id), "(window.mark=1)"), block = try XCTUnwrap(r.view(id)?.guardian.block)
                XCTAssertEqual(mark, "1", what)
                let going = await begins(r, id, never)
                r.commands.stop(id)
                if answered { _ = await going.value }
                var want = Self.one
                switch act {
                case "back": XCTAssertTrue(r.commands.back(id), what)
                case "address":
                    want = Self.two
                    let next = await r.commands.go(id, to: want)
                    XCTAssertEqual(next, .loaded(id), what)
                case "reload":
                    want = form
                    let next = await r.commands.reload(id)
                    XCTAssertEqual(next, .over, what)
                default:   // as an agent's open, which no makeWay comes before
                    want = Self.two
                    let next = await block.load(try XCTUnwrap(URL(string: want)), within: .seconds(15))
                    XCTAssertEqual(next, .loaded, what)
                }
                let title = want == form ? "form" : want == Self.two ? "two" : "one"
                let came = await until {
                    guard r.commands.moves(of: id)?.isLoading == false, r.blocks.state(of: id)?.title == title else { return false }
                    return await self.js(r.view(id), "window.mark") == "undefined"
                }
                guard came else { return XCTFail(what) }
                await settle()
                XCTAssertEqual(r.commands.moves(of: id)?.isLoading, false, what)
                XCTAssertEqual(r.commands.fullAddress(of: id), want, what)
                let first = await going.value
                XCTAssertEqual(first, .over, what)
                r.blocks.close(id)
            }
        }
    }

    /// #2856: the guard refuses the load after the stop, so it never starts; nothing waits for it any more.
    func testAStoppedLoadThatIsRefusedLeavesNoStopBehind() async throws {
        let r = try rig(), id = await r.opens(Self.one), block = try XCTUnwrap(r.view(id)?.guardian.block)
        let bad = try XCTUnwrap(URL(string: r.server.url("/two")))   // of the other kind
        let two = try XCTUnwrap(URL(string: Self.two)), never = try XCTUnwrap(URL(string: Self.internet + "/never"))
        let refused = Task { await block.load(bad, within: .seconds(15)) }
        while !block.isAsking { await Task.yield() }
        block.stop()
        XCTAssertTrue(block.isStopping)
        let answer = await refused.value
        XCTAssertEqual(answer, WebBlock.stopped)
        let over = await until { !block.isAsking && !block.isStopping && !block.view.isLoading }
        XCTAssertTrue(over, "asking \(block.isAsking), stopping \(block.isStopping), loading \(block.view.isLoading)")
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.one)
        let good = await block.load(two, within: .seconds(15))
        XCTAssertEqual(good, .loaded)
        let last = Task { await block.load(never, within: .seconds(15)) }
        while !block.isAsking { await Task.yield() }
        block.stop()
        let stopped = await last.value, ended = await until { !block.view.isLoading }
        XCTAssertEqual(stopped, WebBlock.stopped)
        XCTAssertTrue(ended)
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.two)
    }

    /// #2856: the old page moves on while the stopped load has not started. A commit is told by hand: no page can time it.
    func testTheAddressAfterAStopIsThatOfThePageOnScreen() async throws {
        let r = try rig(), never = "http://other.example.test/never"
        var told = 0
        for (move, want) in [("history.pushState(0,'','/one?moved')", "/one?moved"), ("location.hash='part'", "/one#part"), ("commit", "/one")] {
            let id = await r.opens(r.server.url("/one")), local = r.server.url("/never")
            let far = await r.opens(Self.one)
            for (id, base, never) in [(id, r.server.url(""), local), (far, Self.internet, never)] {
                // A script's fragment on an internet page loads the page once more (WebInputLifecycleTests).
                if move.contains("hash"), id == far { continue }
                let block = try XCTUnwrap(r.view(id)?.guardian.block), going = await begins(r, id, never)
                if move != "commit" { block.view.evaluateJavaScript(move + ";1") { _, _ in } }
                let asks = block.isAsking   // before the stop, or a stop that ends the asking would skip its own proof
                r.commands.stop(id)
                if move == "commit", asks {
                    told += 1
                    block.didCommit()
                }
                let answer = await going.value
                XCTAssertEqual(answer, .over, move)
                let right = await until { r.commands.moves(of: id)?.isLoading == false && r.commands.fullAddress(of: id) == base + want }
                XCTAssertTrue(right, "\(move): \(r.commands.fullAddress(of: id) ?? "none"), loading \(block.view.isLoading)")
                XCTAssertEqual(r.blocks.state(of: id)?.address, base, move)
                XCTAssertTrue(r.view(id) === block.view, move)
                r.blocks.close(id)
            }
            r.blocks.close(far)
        }
        XCTAssertGreaterThan(told, 0, "no commit came while the load was asked for")
    }

    /// #2856: the page hangs before the load can start; the stop answers at once and the load ends with the hang.
    func testAStopWhileThePageHangsAnswersAtOnce() async throws {
        let r = try rig()
        for page in [Self.one, r.server.url("/one")] {
            let id = await r.opens(page), block = try XCTUnwrap(r.view(id)?.guardian.block)
            let never = try XCTUnwrap(URL(string: page.replacingOccurrences(of: "/one", with: "/never")))
            block.view.evaluateJavaScript("setTimeout(()=>{const e=Date.now()+2500;while(Date.now()<e);},0);1") { _, _ in }
            try await Task.sleep(for: .milliseconds(300))
            let load = Task { await block.load(never, within: .seconds(20)) }
            while !block.isAsking { await Task.yield() }
            try await Task.sleep(for: .milliseconds(5))
            let began = ContinuousClock.now
            block.stop()
            let answer = await load.value
            XCTAssertEqual(answer, WebBlock.stopped, page)
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(1), page)
            try await Task.sleep(for: .milliseconds(700))
            let idle = await until { !block.view.isLoading }
            XCTAssertTrue(idle, page)
            XCTAssertEqual(block.address, page.replacingOccurrences(of: "/one", with: ""), page)
        }
    }

    func testAMoveOfThePersonEndsACommandAsAClickDoes() async throws {
        let r = try rig(), id = try await r.agentOpens(r.server.url("/form"))
        try r.show(id)
        let seen = try await r.send("web.snapshot", ["block": id]), ref = seen.ref("Notes")
        _ = await js(r.view(id), "(location.href='/never',1)")
        let loads = await until { r.commands.moves(of: id)?.isLoading == true && r.server.saw("/never") == 1 }
        XCTAssertTrue(loads)
        r.during = {
            let there = await self.js(r.view(id), "ta.value.length")
            if there != "0" { r.commands.stop(id) }
        }
        let typed = try await r.send("web.type", ["block": id, "ref": ref, "text": String(repeating: "c", count: 2000)])
        XCTAssertEqual(typed["interrupted"], .bool(true), "\(typed)")
        r.during = nil
        let next = try await r.send("web.click", ["block": id, "ref": ref])
        XCTAssertEqual(next.code, "busy", "\(next)")

        // An open that runs is over, and the page of the person comes.
        let opens = Task { try await r.send("web.open", ["url": r.server.url("/never"), "block": id]) }
        let asked = await until { r.server.saw("/never") == 2 }
        XCTAssertTrue(asked)
        let went = await r.commands.go(id, to: r.server.url("/two")), reply = try await opens.value
        XCTAssertEqual(went, .loaded(id))
        XCTAssertEqual(reply.code, "gone", "\(reply)")
        let list = try await r.listed()
        XCTAssertEqual(list, [id])
    }

    func testTheFullAddressIsForThePersonOnly() async throws {
        let r = try rig(), id = await r.opens(r.server.url("/one?token=1#part"))
        XCTAssertEqual(r.commands.fullAddress(of: id), r.server.url("/one?token=1#part"))
        _ = await js(r.view(id), "(history.pushState(0,'','/one?token=2'),1)")
        let moved = await until { r.commands.fullAddress(of: id) == r.server.url("/one?token=2") }
        XCTAssertTrue(moved)
        r.commands.setShared(true, for: id)
        for (command, args) in [("web.list", [:]), ("web.snapshot", ["block": id]), ("web.open", ["block": id, "url": r.server.url("/one?token=3")])] as [(String, [String: Any])] {
            let reply = try await r.send(command, args)
            XCTAssertTrue(reply.ok && !"\(reply)".contains("token"), "\(reply)")
        }
        XCTAssertFalse(r.notes.contains { $0.contains("token") })
        XCTAssertTrue(r.commands.fullAddress(of: "w-none") == nil)
        for (text, want) in [("https://me:secret@example.com/a?b=%20#c", "https://example.com/a?b=%20#c"), ("https://me@example.com", "https://example.com")] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertEqual(WebBlockCommands.forField(url), want)
        }
    }

    // MARK: lifecycle

    func testClosedDuringItsOpenLeavesNothing() async throws {
        let r = try rig(), never = Self.internet + "/never"
        let opens = Task { await r.commands.openForPerson(beside: "api", address: never) }
        let there = await until { r.host?.placed.count == 1 && r.view(r.last) != nil }
        XCTAssertTrue(there)
        let id = r.last
        XCTAssertEqual(r.commands.moves(of: id)?.isLoading, true)
        // Shared already, an agent still does not take the person's open away.
        r.commands.setShared(true, for: id)
        for (command, args) in [("web.open", ["url": never]), ("web.close", [:])] as [(String, [String: Any])] {
            let reply = try await r.send(command, args.merging(["block": id]) { $1 })
            XCTAssertEqual(reply.code, "busy", "\(reply)")
        }
        r.commands.setShared(false, for: id)
        r.blocks.close(id)
        let answer = await opens.value
        XCTAssertEqual(answer, .over)
        XCTAssertTrue(r.commands.owners.isEmpty && r.blocks.ids.isEmpty)
        XCTAssertFalse(r.notes.contains { $0.contains("example") }, "\(r.notes)")
        XCTAssertTrue(r.commands.moves(of: id) == nil && r.commands.sharing(of: id) == nil)
        XCTAssertFalse(r.commands.back(id))
    }

    func testAnOpenThatFailsEarlyKeepsItsTabAndReloadOpensIt() async throws {
        let proxies = WebBox<WebTestProxies?>(nil)
        let r = try rig { proxy in
            let p = WebTestProxies(to: proxy)
            p.fails = true
            proxies.value = p
            return self.blocks(p.parts)
        }
        let answer = await r.commands.openForPerson(beside: "api", address: Self.one + "?q=1"), id = r.last
        guard case .failed(id, _) = answer else { return XCTFail("\(answer)") }
        XCTAssertTrue(r.blocks.state(of: id) == nil)
        XCTAssertEqual(r.commands.moves(of: id), WebMoves(canGoBack: false, canGoForward: false, isLoading: false))
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.one + "?q=1")
        proxies.value?.fails = false
        let again = await r.commands.reload(id)
        XCTAssertEqual(again, .loaded(id))
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.one + "?q=1")
    }

    func testAPageThatDiesInTheMiddleOfABackOpensAgain() async throws {
        let r = try rig(), id = await r.opens(Self.one), went = await r.commands.go(id, to: Self.two), view = try XCTUnwrap(r.view(id))
        XCTAssertEqual(went, .loaded(id))
        XCTAssertTrue(r.commands.back(id))
        view.guardian.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(r.blocks.state(of: id)?.isCrashed, true)
        XCTAssertEqual(r.commands.moves(of: id), WebMoves(canGoBack: false, canGoForward: false, isLoading: false))
        XCTAssertFalse(r.commands.back(id))
        XCTAssertEqual(r.commands.fullAddress(of: id), Self.two, "the page that was on screen")
        r.commands.setStrict(true, for: id)
        let again = await r.commands.reload(id), there = await titled(r.blocks, id, "two")
        XCTAssertEqual(again, .loaded(id))
        XCTAssertTrue(there)
        XCTAssertTrue(r.view(id) !== view)
        XCTAssertEqual(r.blocks.state(of: id)?.isCrashed, false)
        XCTAssertEqual(r.blocks.state(of: id)?.isStrict, true, "it had to be opened again")
    }

    func testTheHostGoesWhileAnOpenRuns() async throws {
        let r = try rig(), url = r.server.url("/hold?k=1&u=/two")
        let opens = Task { await r.commands.openForPerson(beside: "api", address: url) }
        let asked = await until { r.server.saw("/hold") == 1 }
        XCTAssertTrue(asked)
        let id = r.last, host = WebWeak(r.host)
        r.host = nil
        XCTAssertTrue(host.object == nil)
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: r.server.url("/release?k=1&u=/two"))))
        let answer = await opens.value, next = await r.commands.openForPerson(beside: "api", address: url)
        XCTAssertEqual(answer, .loaded(id))
        guard case .refused = next else { return XCTFail("\(next)") }
        let list = try await r.send("web.list")
        XCTAssertFalse(list.ok, "no session is live without a host")
        r.blocks.close(id)
        XCTAssertTrue(r.commands.owners.isEmpty)
    }

    func testASessionOfTheSameNameDoesNotGetThePersonsBlock() async throws {
        let r = try rig(), id = await r.opens(Self.one), host = try XCTUnwrap(r.host)
        (host.live, host.ended) = ([], ["api"])
        let gone = try await r.send("web.snapshot", ["block": id])
        XCTAssertEqual(gone.code, "invalid", "\(gone)")
        (host.live, host.ended) = (["api"], [])
        try await assertUnknown(r, id)
        XCTAssertTrue(r.view(id) != nil)
    }
}
