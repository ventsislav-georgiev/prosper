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
        blocks.note = { [weak self] line, page in self?.notes.append([line, page].compactMap(\.self).joined(separator: ": ")) }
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
    func opens(_ address: String, in session: String = "api", strict: Bool? = nil, line: UInt = #line) async -> String {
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
        for (command, args) in [("web.open", ["url": r.server.url("/two")]), ("web.reload", [:]), ("web.snapshot", [:]), ("web.screenshot", [:]), ("web.click", ["ref": "s1:e1"]),
                                ("web.type", ["key": "enter"]), ("web.wait", ["given": true]), ("web.wait", ["loaded": true]), ("web.console", [:]), ("web.point", ["ref": "s1:e1", "note": "here"]), ("web.picked", ["pick": "p-000000"]), ("web.close", [:])] as [(String, [String: Any])] {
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
        XCTAssertEqual(r.notes, [], "the log has no line of it")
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
        XCTAssertEqual(full.error, Self.full)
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

    // MARK: what the log and a refusal tell (#2865)

    private static let full = "12 web blocks are open, the most at once; try again later"

    /// Whoever has the twelve, a session that knows of none of its own reads the same.
    func testTheWordsForTooManyAreTheSameWhoeverHasThem() async throws {
        for (persons, others) in [(12, 0), (0, 12), (6, 6)] {
            let r = try rig(), url = r.server.url("/two")
            for _ in 0..<persons { _ = await r.opens(url) }
            for _ in 0..<others { _ = try await r.agentOpens(url, from: "api-qa") }
            let reply = try await r.send("web.open", ["url": url])
            XCTAssertEqual(reply.code, "busy", "\(persons) \(reply)")
            XCTAssertEqual(reply.error, Self.full, "\(persons)")
        }
        let r = try rig(), url = r.server.url("/two")
        for _ in 0..<11 { _ = await r.opens(url) }
        let own = try await r.agentOpens(url), reply = try await r.send("web.open", ["url": url])
        XCTAssertEqual(reply.error, "12 web blocks are open, the most at once; your session has \(own): web.close one that none of its workers needs")
    }

    /// Each way a load can end, once on a hidden block and once on a shared one.
    func testTheLogHasNoLineOfAHiddenPageHoweverItsLoadEnds() async throws {
        // A redirect without end: WebKit's error holds the whole address.
        let r = try rig(), away = r.server.url("/two"), loop = r.server.url("/loop")
        r.site.redirect("/loop", to: loop)
        for shared in [false, true] {
            let id = await r.opens(r.server.url("/two"))
            r.commands.setShared(shared, for: id)
            r.notes = []
            let error = await r.commands.go(id, to: loop)
            guard case .failed = error else { return XCTFail("\(error)") }
            r.blocks.loadLimit = .seconds(1)
            let late = await r.commands.go(id, to: Self.internet + "/never")
            guard case .failed = late else { return XCTFail("\(late)") }
            r.blocks.loadLimit = .seconds(20)
            // The guard refuses the way from the internet to this Mac.
            let over = await r.commands.go(id, to: Self.internet + "/r?u=\(away)")
            guard case .failed = over else { return XCTFail("\(over)") }
            let other = await r.commands.go(id, to: Self.internet + "/r?u=\(Self.two)")
            XCTAssertEqual(other, .loaded(id))
            let page = Self.internet, start = "web block: a page "
            XCTAssertEqual(r.notes.count, shared ? 4 : 0, "\(r.notes)")
            guard shared else { continue }
            XCTAssertTrue(r.notes.first?.hasPrefix(start + "failed: the page could not be loaded (") == true, "\(r.notes)")
            XCTAssertTrue(r.notes.first?.hasSuffix("): " + r.server.url("")) == true, "\(r.notes)")
            XCTAssertEqual(Array(r.notes.dropFirst()), [start + "failed: the page did not load in time: " + page, start + "failed: blocked: " + page, start + "loaded: " + page])
        }
    }

    /// The load began while the page was shared. Its line comes after the block is closed, when its owner is gone.
    func testTheLogOfAPageThatIsHiddenAgainAndClosedWhileItLoads() async throws {
        for hides in [false, true] {
            for all in [false, true] {
                let r = try rig(), id = await r.opens(r.server.url("/two"))
                r.commands.setShared(true, for: id)
                r.notes = []
                let goes = Task { await r.commands.go(id, to: Self.internet + "/never") }
                let asked = await until { r.blocks.blocks[id]?.isAsking == false && r.commands.moves(of: id)?.isLoading == true && r.view(id)?.url?.path == "/never" }
                XCTAssertTrue(asked)
                if hides { r.commands.setShared(false, for: id) }
                if all { r.blocks.closeAll() } else { r.blocks.close(id) }
                let answer = await goes.value
                XCTAssertEqual(answer, .over)
                XCTAssertEqual(r.notes, hides ? [] : ["web block: a page failed: the block was closed, or opened again: " + Self.internet], "\(all)")
            }
        }
    }

    /// The end of a port or of the proxy: an agent with no block of its own would learn that there was one.
    func testTheLogOfAPortAndOfAProxyThatEnds() async throws {
        for shared in [false, true] {
            for whole in [false, true] {
                let box = WebBox<WebTestProxies?>(nil)
                let r = try rig { proxy in
                    let p = WebTestProxies(to: proxy)
                    box.value = p
                    return self.blocks(p.parts)
                }
                let id = await r.opens(Self.one)
                r.commands.setShared(shared, for: id)
                r.notes = []
                box.value?.listener(whole ? 0 : 1)?.cancel()
                let ended = await until { r.blocks.state(of: id)?.isCrashed == true }
                XCTAssertTrue(ended)
                XCTAssertEqual(r.notes, !shared ? [] : [whole ? "web block: the proxy ended, and every open block with it"
                                                               : "web block: the port of a block ended, and the block with it"])
            }
        }
    }

    /// The commands can go before the blocks; then nobody can say whose a block is.
    func testBlocksWhoseCommandsAreGoneCountAsHidden() throws {
        let b = blocks(try server().proxy)
        XCTAssertFalse(b.isHidden("a"))
        autoreleasepool { _ = WebBlockCommands(blocks: b, host: PersonHost()) }
        XCTAssertTrue(b.isHidden("a"))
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

    /// #2858: without a word on strict the person's new block is as the session's are.
    func testThePersonsNewBlockIsStrictAsTheSessionIs() async throws {
        let r = try rig(), agents = try await r.agentOpens(r.server.url("/two"))
        let before = await r.opens(r.server.url("/two"))
        XCTAssertEqual(r.blocks.state(of: before)?.isStrict, false)
        r.commands.setStrict(true, for: agents)
        let own = await r.opens(r.server.url("/two")), said = await r.opens(r.server.url("/two"), strict: false)
        let other = await r.opens(r.server.url("/two"), in: "api-qa")
        XCTAssertEqual(r.blocks.state(of: own)?.isStrict, true)
        XCTAssertEqual(r.blocks.state(of: said)?.isStrict, false)
        XCTAssertEqual(r.blocks.state(of: other)?.isStrict, false)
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
        let refused = await loading(block, bad)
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
        let last = await loading(block, never)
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
            let load = await loading(block, never, within: .seconds(20))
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

    // MARK: a sent form, a page that hangs, a stop right after a move (#2858)

    /// A rig, its two servers, and the base address of each kind.
    private func twoKinds() throws -> (PersonRig, [(String, WebTestServer)]) {
        let far = WebBox<WebTestServer?>(nil)
        let r = try rig { far.value = $0; return self.blocks($0.proxy) }
        r.site.page("/post", "<!doctype html><title>post</title><form id=f method=post action=/sent><input name=a value=1></form>")
        r.site.page("/sent", "<!doctype html><title>sent</title><form id=f method=post action=/sent><input name=a value=2></form>")
        return (r, [(Self.internet, try XCTUnwrap(far.value)), (r.server.url(""), r.server)])
    }
    private func posts(_ s: WebTestServer) -> Int { s.requests.filter { $0.method == "POST" }.count }

    /// Opens /post and sends its form; the answer is on screen, all still.
    private func sends(_ r: PersonRig, _ base: String, line: UInt = #line) async -> String {
        let id = await r.opens(base + "/post", line: line)
        _ = await js(r.view(id), "(f.submit(),1)")
        let there = await until { r.blocks.state(of: id)?.title == "sent" && r.commands.moves(of: id)?.isLoading == false }
        XCTAssertTrue(there, line: line)
        return id
    }

    func testAReloadSendsNoFormAgain() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds {
            let id = await sends(r, base), view = try XCTUnwrap(r.view(id)), mark = await js(view, "(window.mark=1)")
            XCTAssertEqual(mark, "1")
            let answer = await r.commands.reload(id)
            XCTAssertEqual(answer, .refused(WebBlock.resends), base)
            await settle()
            XCTAssertEqual(posts(server), 1, base)
            let still = await js(view, "window.mark")
            XCTAssertEqual(still, "1", "the page stays")
            XCTAssertEqual(r.commands.moves(of: id), WebMoves(canGoBack: true, canGoForward: false, isLoading: false), base)
            XCTAssertEqual(r.commands.fullAddress(of: id), base + "/sent")
            // The page sends its own form again as it likes.
            _ = await js(view, "(f.submit(),1)")
            let again = await until { await self.js(view, "document.title+window.mark") == "sentundefined" && !view.isLoading }
            XCTAssertTrue(again, base)
            XCTAssertEqual(posts(server), 2, base)
            // After a crash the address is asked for, without the form.
            view.guardian.webViewWebContentProcessDidTerminate(view)
            let opened = await r.commands.reload(id)
            XCTAssertEqual(opened, .loaded(id), base)
            XCTAssertEqual(posts(server), 2, base)
            r.blocks.close(id)
        }
    }

    /// The end of the process takes the pages WebKit kept in memory.
    func testAStepOntoASentFormIsNotMade() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds { for act in ["back", "forward"] {
            let id = await sends(r, base), view = try XCTUnwrap(r.view(id)), what = "\(base) \(act)", sent = posts(server)
            if act == "back" {
                let went = await r.commands.go(id, to: base + "/two")
                XCTAssertEqual(went, .loaded(id), what)
            } else {
                XCTAssertTrue(r.commands.back(id), what)
                let there = await until { r.blocks.state(of: id)?.title == "post" && !view.isLoading }
                XCTAssertTrue(there, what)
            }
            let ended = await view.guardian.block?.renews()
            XCTAssertEqual(ended, true, what)
            XCTAssertTrue(act == "back" ? r.commands.back(id) : r.commands.forward(id), what)
            let refused = await until { r.commands.moves(of: id)?.wouldResend == true }
            XCTAssertTrue(refused, what)
            await settle()
            XCTAssertEqual(posts(server), sent, what)
            XCTAssertEqual(r.commands.moves(of: id)?.isLoading, false, what)
            let next = await r.commands.go(id, to: base + "/one")
            XCTAssertEqual(next, .loaded(id), what)
            XCTAssertEqual(r.commands.moves(of: id)?.wouldResend, false, what)
            r.blocks.close(id)
        } }
    }

    /// Opens a page that hangs for `seconds` soon after its load; back when it does.
    private func hangs(_ r: PersonRig, _ base: String, _ server: WebTestServer, line: UInt = #line) async throws -> String {
        r.site.page("/hangs", "<title>hangs</title>x<script>setTimeout(()=>{fetch('/now');setTimeout(()=>{const e=Date.now()+60000;while(Date.now()<e);},100)},500)</script>")
        let id = await r.opens(base + "/one", line: line), before = server.saw("/now"), there = await r.commands.go(id, to: base + "/hangs")
        XCTAssertEqual(there, .loaded(id), line: line)
        let said = await until { server.saw("/now") > before }
        XCTAssertTrue(said, line: line)
        try await Task.sleep(for: .milliseconds(500))
        return id
    }

    func testAReloadOfAPageThatHangsOpensItAgain() async throws {
        let (r, kinds) = try twoKinds(), call = WebEndedViews.endCall
        defer { WebEndedViews.endCall = call }
        for (base, server) in kinds { for way in ["same view", "strict", "no call"] {
            let id = try await hangs(r, base, server), view = r.view(id), what = "\(base) \(way)"
            r.site.page("/hangs", "<!doctype html><title>calm</title>")
            r.blocks.answerLimit = .milliseconds(500)
            if way == "strict" { r.commands.setStrict(true, for: id) }
            if way == "no call" { WebEndedViews.endCall = "_noSuchCall" }
            let answer = await r.commands.reload(id)
            WebEndedViews.endCall = call
            r.blocks.answerLimit = .seconds(5)
            XCTAssertEqual(answer, .loaded(id), what)
            let calm = await until { r.blocks.state(of: id)?.title == "calm" }
            XCTAssertTrue(calm, what)
            XCTAssertEqual(r.view(id) === view, way == "same view", what)
            XCTAssertEqual(r.blocks.state(of: id)?.isStrict, way == "strict", what)
            XCTAssertEqual(r.commands.fullAddress(of: id), base + "/hangs", what)
            if way == "same view" { XCTAssertEqual(r.back(id).first, base + "/one", what) }
            if way == "no call", let view { _ = WebEndedViews.endProcess(of: view) }
            r.blocks.close(id)
        } }
    }

    func testAStopEndsTheReloadOfAPageThatHangs() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds {
            let id = try await hangs(r, base, server), view = try XCTUnwrap(r.view(id)), asked = server.saw("/hangs")
            r.blocks.answerLimit = .seconds(600)
            let reload = Task { await r.commands.reload(id) }
            let waits = await until { view.guardian.block?.question != nil }
            XCTAssertTrue(waits, base)
            XCTAssertEqual(r.commands.moves(of: id)?.isLoading, true, base)
            r.commands.stop(id)
            XCTAssertEqual(r.commands.moves(of: id)?.isLoading, false, base)
            let answer = await reload.value
            XCTAssertEqual(answer, .over, base)
            await settle()
            XCTAssertEqual(server.saw("/hangs"), asked, base)
            XCTAssertTrue(r.view(id) === view, base)
            r.blocks.close(id)
        }
    }

    /// The stop comes before the reload starts; WebKit alone would lose it.
    func testAStopRightAfterAReloadEndsIt() async throws {
        let (r, kinds) = try twoKinds()
        for (base, _) in kinds {
            let id = await r.opens(base + "/one"), view = try XCTUnwrap(r.view(id))
            for round in 0..<5 {
                let still = await until { !view.isLoading }
                XCTAssertTrue(still, "\(base) \(round)")
                let reload = Task { await r.commands.reload(id) }, end = ContinuousClock.now + .seconds(15)
                while !view.isLoading, ContinuousClock.now < end { await Task.yield() }
                XCTAssertTrue(view.isLoading, "\(base) \(round)")
                r.commands.stop(id)
                let answer = await reload.value
                XCTAssertEqual(answer, .over, "\(base) \(round)")
                let idle = await until { r.commands.moves(of: id)?.isLoading == false }
                guard idle else { return XCTFail("\(base) \(round) loads for good") }
                XCTAssertEqual(r.commands.fullAddress(of: id), base + "/one", "\(base) \(round)")
            }
            let after = await r.commands.reload(id), came = await until { r.blocks.state(of: id)?.title == "one" && !view.isLoading }
            XCTAssertEqual(after, .over, base)
            XCTAssertTrue(came, base)
        }
    }

    /// In the moment between the guard's yes and the start of a page that WebKit has to load again.
    func testAStopRightAfterABackEndsIt() async throws {
        let (r, kinds) = try twoKinds()
        for (base, _) in kinds {
            let id = await r.opens(base + "/one"), view = try XCTUnwrap(r.view(id)), block = try XCTUnwrap(view.guardian.block)
            for round in 0..<5 {
                let ended = await block.renews(), there = await r.commands.go(id, to: base + "/two")
                XCTAssertTrue(ended, "\(base) \(round)")
                XCTAssertEqual(there, .loaded(id), "\(base) \(round)")
                let still = await until { !view.isLoading }
                XCTAssertTrue(still, "\(base) \(round)")
                XCTAssertTrue(r.commands.back(id), "\(base) \(round)")
                let end = ContinuousClock.now + .seconds(15)
                while !block.isStepping, ContinuousClock.now < end { await Task.yield() }
                XCTAssertTrue(block.isStepping, "\(base) \(round)")
                r.commands.stop(id)
                let idle = await until { r.commands.moves(of: id)?.isLoading == false }
                guard idle else { return XCTFail("\(base) \(round) loads for good") }
            }
            // A step within the page starts nothing and leaves nothing that waits.
            let one = await r.commands.go(id, to: base + "/one")
            XCTAssertEqual(one, .loaded(id), base)
            _ = await js(view, "(history.pushState(0,'','/one?moved'),1)")
            let moved = await until { r.commands.fullAddress(of: id) == base + "/one?moved" }
            XCTAssertTrue(moved && r.commands.back(id), base)
            let back = await until { r.commands.fullAddress(of: id) == base + "/one" }
            XCTAssertTrue(back, base)
            XCTAssertFalse(block.isStepping, base)
        }
    }

    /// Opens /one and then /two, without the page WebKit kept of /one, so that a step back has to ask the server.
    private func onTwo(_ r: PersonRig, _ base: String, line: UInt = #line) async throws -> (String, WebBlock) {
        let id = await r.opens(base + "/one", line: line), block = try XCTUnwrap(r.view(id)?.guardian.block, line: line)
        let ended = await block.renews(), there = await r.commands.go(id, to: base + "/two")
        XCTAssertTrue(ended, line: line)
        XCTAssertEqual(there, .loaded(id), line: line)
        let still = await until { !block.view.isLoading && r.blocks.state(of: id)?.title == "two" }
        XCTAssertTrue(still, line: line)
        return (id, block)
    }

    /// WebKit asks the guard for the redirect too, after the start: nothing may wait for another one.
    func testABackThatIsRedirectedWaitsForNoSecondStart() async throws {
        let (r, kinds) = try twoKinds()
        r.site.page("/three", "<!doctype html><title>three</title>")
        for (base, server) in kinds { for stops in [true, false] {
            let (id, block) = try await onTwo(r, base), what = "\(base) stops \(stops)", never = server.saw("/never"), three = server.saw("/three")
            r.site.redirect("/one", to: stops ? "/never" : "/three")
            defer { r.site.redirect("/one", to: nil) }
            XCTAssertTrue(r.commands.back(id), what)
            if stops {
                let asked = await until { server.saw("/never") > never }
                guard asked else { return XCTFail("\(what): no redirect") }
                r.commands.stop(id)
            }
            let idle = await until { r.commands.moves(of: id)?.isLoading == false && (stops || r.blocks.state(of: id)?.title == "three") }
            guard idle else { return XCTFail("\(what): loads for good, stepping \(block.isStepping), stopping \(block.isStopping)") }
            guard !block.isStepping, !block.isStopping else { return XCTFail("\(what): stepping \(block.isStepping), stopping \(block.isStopping)") }
            XCTAssertEqual(r.commands.fullAddress(of: id), base + (stops ? "/two" : "/three"), what)
            if stops {   // the page's own next load
                _ = await js(block.view, "(location.href='/three',1)")
                let came = await until { r.blocks.state(of: id)?.title == "three" && !block.view.isLoading }
                guard came else { return XCTFail("\(what): the page's own load did not come") }
            }
            XCTAssertEqual(server.saw("/three"), three + 1, what)
            r.blocks.close(id)
        } }
    }

    /// A step within the page has no start. The page's own step after it, also a redirected one, leaves nothing that waits.
    func testAStepWithinThePageLeavesNothingThatWaits() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds {
            let (id, block) = try await onTwo(r, base), never = server.saw("/never")
            _ = await js(block.view, "(history.pushState(0,'','/two?moved'),1)")
            let moved = await until { r.commands.fullAddress(of: id) == base + "/two?moved" }
            guard moved, r.commands.back(id) else { return XCTFail(base) }
            let within = await until { r.commands.fullAddress(of: id) == base + "/two" && !block.view.isLoading }
            guard within, !block.isStepping else { return XCTFail("\(base): stepping \(block.isStepping)") }
            r.site.redirect("/one", to: "/never")
            defer { r.site.redirect("/one", to: nil) }
            _ = await js(block.view, "(history.back(),1)")
            let asked = await until { server.saw("/never") > never }
            guard asked else { return XCTFail("\(base): the page did not step") }
            XCTAssertFalse(block.isStepping, base)
            r.commands.stop(id)
            let idle = await until { !block.view.isLoading }
            guard idle, !block.isStopping else { return XCTFail("\(base): loading \(block.view.isLoading), stopping \(block.isStopping)") }
            r.blocks.close(id)
        }
    }

    /// What ends a step drops it at once, before any start. A step within the page leaves one behind; the guard's yes is told by hand.
    func testAStepIsDroppedByWhatEndsIt() async throws {
        let r = try rig(), base = r.server.url("")
        for act in ["nothing", "load", "reload", "refused", "process", "close"] {
            let (id, block) = try await onTwo(r, base)
            _ = await js(block.view, "(history.pushState(0,'','/two?moved'),1)")
            let moved = await until { r.commands.fullAddress(of: id) == base + "/two?moved" }
            guard moved, r.commands.back(id) else { return XCTFail(act) }
            let within = await until { r.commands.fullAddress(of: id) == base + "/two" && !block.view.isLoading }
            guard within else { return XCTFail(act) }
            block.steps()
            XCTAssertTrue(block.isStepping, act)
            var running: Task<Void, Never>?
            switch act {
            case "load":
                let one = try XCTUnwrap(URL(string: base + "/one"))
                let load = await loading(block, one)
                running = Task { _ = await load.value }
            case "reload":
                running = Task { _ = await block.reload() }
                let end = ContinuousClock.now + .seconds(15)
                while !block.view.isLoading, ContinuousClock.now < end { await Task.yield() }
            case "refused": block.wouldResend()
            case "process":
                let ended = await block.renews()
                XCTAssertTrue(ended, act)
            case "close": r.blocks.close(id)
            default: break
            }
            XCTAssertEqual(block.isStepping, act == "nothing", act)
            block.steps()
            XCTAssertEqual(block.isStepping, act == "nothing", act)
            await running?.value
            r.blocks.close(id)
        }
    }

    func testTheRefusedStepIsForgottenAtThePagesOwnLoad() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds {
            let id = await sends(r, base), view = try XCTUnwrap(r.view(id)), sent = posts(server), went = await r.commands.go(id, to: base + "/two")
            XCTAssertEqual(went, .loaded(id), base)
            // The page is needed for its own load, so it is opened again after the end of the process.
            let ended = await view.guardian.block?.renews(), again = await r.commands.go(id, to: base + "/one")
            XCTAssertEqual(ended, true, base)
            XCTAssertEqual(again, .loaded(id), base)
            view.go(to: try XCTUnwrap(view.backForwardList.backList.first { $0.url.path == "/sent" }, base))
            let refused = await until { r.commands.moves(of: id)?.wouldResend == true }
            guard refused else { return XCTFail("\(base): the step was not refused") }
            _ = await js(view, "(location.href='/two',1)")
            let came = await until { r.blocks.state(of: id)?.title == "two" && !view.isLoading }
            guard came else { return XCTFail("\(base): the page's own load did not come") }
            XCTAssertEqual(r.commands.moves(of: id)?.wouldResend, false, base)
            XCTAssertEqual(posts(server), sent, base)
            r.blocks.close(id)
        }
    }

    /// A rule stops the load before it starts, after the person's stop: nothing may wait for that start.
    func testAStoppedLoadThatARuleBlocksLeavesNoStopBehind() async throws {
        let (r, _) = try twoKinds()
        let store = try XCTUnwrap(WKContentRuleListStore(url: tempDir("web-rules")))
        let made = try await store.compileContentRuleList(
            forIdentifier: "row", encodedContentRuleList: #"[{"trigger":{"url-filter":"/blocked"},"action":{"type":"block"}}]"#)
        let block = WebBlock(kind: .local, rules: try XCTUnwrap(made), proxy: r.server.proxy), view = block.view
        defer { block.close() }
        for path in ["/one", "/two"] {
            let there = await block.load(try XCTUnwrap(URL(string: r.server.url(path))), within: .seconds(15))
            XCTAssertEqual(there, .loaded)
        }
        let bad = try XCTUnwrap(URL(string: r.server.url("/blocked"))), load = await loading(block, bad)
        block.stop()
        let answer = await load.value
        XCTAssertEqual(answer, WebBlock.stopped)
        let over = await until { !block.isAsking && !block.isStopping && !view.isLoading }
        XCTAssertTrue(over, "asking \(block.isAsking), stopping \(block.isStopping)")
        XCTAssertEqual(r.server.saw("/blocked"), 0)
        // The page's own step is not stopped.
        _ = await js(view, "(history.back(),1)")
        let back = await until { await self.js(view, "document.title") == "one" }
        XCTAssertTrue(back)
    }

    // MARK: #3653: a download while nobody pressed Stop

    private static let downloads: [(way: String, script: String)] = [
        ("link", "a=document.createElement('a');a.href='/attached';document.body.append(a);a.click()"),
        ("download link", "a=document.createElement('a');a.href='/file';a.download='x';document.body.append(a);a.click()"),
        ("script", "location='/file'"),
        ("form", "f=document.createElement('form');f.action='/attached';document.body.append(f);f.submit()"),
        ("posted form", "f=document.createElement('form');f.action='/file';f.method='post';document.body.append(f);f.submit()"),
        ("address", "")]

    func testADownloadEndsTheLoadingAndThePageStays() async throws {
        let (r, kinds) = try twoKinds()
        for (base, _) in kinds { for (way, script) in Self.downloads {
            let id = await r.opens(base + "/one"), block = try XCTUnwrap(r.view(id)?.guardian.block), what = "\(base) \(way)"
            _ = await js(block.view, "(window.mark=1)")
            if way == "address" {
                let answer = await r.commands.go(id, to: base + "/file")
                XCTAssertEqual(answer, .loaded(id), what)   // #3665
            } else { _ = await js(block.view, "(()=>{\(script)})()") }
            let told = await until { r.commands.notice(of: id) == .download }
            XCTAssertTrue(told, "\(what): no download, so this shows nothing")
            let over = await until { r.commands.moves(of: id)?.isLoading == false && !block.isAsking && !block.isMoving }
            XCTAssertTrue(over, "\(what): asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", "\(what): another page is there")
            XCTAssertEqual(r.commands.fullAddress(of: id), base + "/one", what)
            XCTAssertEqual(r.blocks.state(of: id)?.title, "one", what)
            let next = await r.commands.go(id, to: base + "/two"), two = await titled(r.blocks, id, "two")
            XCTAssertEqual(next, .loaded(id), what)
            XCTAssertTrue(two, what)
            r.blocks.close(id)
        } }
    }

    // MARK: #3665: a typed address that is a file, and what the page ends before it starts

    /// Opens /three, /two and /one, each from the one before.
    private func onThree(_ r: PersonRig, _ base: String, line: UInt = #line) async throws -> (String, WebBlock) {
        r.site.page("/three", "<!doctype html><title>three</title>")
        let id = await r.opens(base + "/three", line: line)
        for path in ["/two", "/one"] {
            let there = await r.commands.go(id, to: base + path)
            XCTAssertEqual(there, .loaded(id), line: line)
        }
        let block = try XCTUnwrap(r.view(id)?.guardian.block, line: line)
        _ = await js(block.view, "(window.mark=1)")
        return (id, block)
    }

    func testATypedFileLeavesThePageItsAddressAndItsList() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds { for file in ["/file", "/attached", "/r?u=/file"] {
            let (id, block) = try await onThree(r, base), what = "\(base) \(file)", view = r.view(id)
            XCTAssertTrue(r.commands.back(id), what)
            let isBack = await titled(r.blocks, id, "two")
            XCTAssertTrue(isBack, what)
            _ = await js(view, "(window.mark=2)")
            let asked = server.saw("/two"), answer = await r.commands.go(id, to: base + file)
            XCTAssertEqual(answer, .loaded(id), what)
            XCTAssertEqual(r.commands.notice(of: id), .download, what)
            let rests = await until { r.commands.moves(of: id) == WebMoves(canGoBack: true, canGoForward: true, isLoading: false) && !block.isMoving }
            XCTAssertTrue(rests, "\(what): \(String(describing: r.commands.moves(of: id))), moving \(block.isMoving)")
            await settle()
            let mark = await js(view, "window.mark")
            XCTAssertEqual(mark, "2", what)
            XCTAssertTrue(r.view(id) === view, what)
            XCTAssertEqual(r.commands.fullAddress(of: id), base + "/two", what)
            XCTAssertEqual([r.back(id), r.forward(id)], [[base + "/three"], [base + "/one"]], what)
            XCTAssertEqual(server.saw("/two"), asked, "\(what): the page was loaded again")
            XCTAssertTrue(r.commands.back(id), what)
            let next = await titled(r.blocks, id, "three")
            XCTAssertTrue(next, what)
            r.blocks.close(id)
        } }
    }

    /// The other side: no page was there, the address fails in another way, or an agent asks.
    func testNothingElseThanATypedFileKeepsThePage() async throws {
        let (r, kinds) = try twoKinds()
        for (base, _) in kinds {
            let empty = await r.commands.openForPerson(beside: "api", address: base + "/file"), new = r.last
            XCTAssertEqual(empty, .failed(new, reason: WebFailure.forPerson("blocked a download")), base)
            XCTAssertTrue(r.blocks.state(of: new) == nil, base)
            XCTAssertEqual(r.commands.fullAddress(of: new), base + "/file", base)
            XCTAssertEqual(r.commands.notice(of: new), .download, base)
            r.blocks.close(new)

            // A file before, so that nothing of it is taken for this one.
            let id = await r.opens(base + "/one"), far = base == Self.internet ? r.server.url("/two") : Self.two, file = await r.commands.go(id, to: base + "/file")
            XCTAssertEqual(file, .loaded(id), base)
            let other = await r.commands.go(id, to: base + "/r?u=" + far)
            guard case .failed(id, let why) = other else { return XCTFail("\(base): \(other)") }
            XCTAssertNotEqual(why, WebFailure.forPerson("blocked a download"), base)
            XCTAssertTrue(r.blocks.state(of: id) == nil, base)
            r.blocks.close(id)

            for command in ["web.open", "web.reload"] {
                let agents = try await r.agentOpens(base + "/one")
                if command == "web.reload" { r.site.redirect("/one", to: "/file") }
                let reply = try await r.send(command, command == "web.open" ? ["url": base + "/file", "block": agents] : ["block": agents])
                r.site.redirect("/one", to: nil)
                XCTAssertEqual(reply["state"], .string("failed"), "\(base) \(command): \(reply)")
                XCTAssertEqual(reply["reason"], .string("blocked a download"), "\(base) \(command)")
                XCTAssertTrue(r.blocks.state(of: agents) == nil, "\(base) \(command)")
                r.blocks.close(agents)
            }
        }
    }

    /// A typed page that leads to a file at once: that page is on screen by then, and it stays.
    func testATypedPageThatLeadsToAFileStays() async throws {
        let (r, kinds) = try twoKinds()
        r.site.page("/lands", "<!doctype html><title>lands</title><script>location='/file'</script>")
        for (base, _) in kinds { for isFirst in [true, false] {
            let id = await r.opens(base + (isFirst ? "/lands" : "/one")), what = "\(base) \(isFirst)"
            if !isFirst {
                let answer = await r.commands.go(id, to: base + "/lands")
                XCTAssertEqual(answer, .loaded(id), what)
            }
            let told = await until { r.commands.notice(of: id) == .download && r.commands.moves(of: id)?.isLoading == false }
            XCTAssertTrue(told, what)
            await settle()
            XCTAssertEqual(r.blocks.state(of: id)?.title, "lands", what)
            XCTAssertEqual(r.commands.fullAddress(of: id), base + "/lands", what)
            r.blocks.close(id)
        } }
    }

    /// WebKit forgets a step twice and its list stands on the page of it. Nobody asked for a load, so none may come.
    func testTheListIsThatOfThePageAfterAStepTheDownloadsEnded() async throws {
        let (r, kinds) = try twoKinds()
        for (base, server) in kinds { for (isBack, isPages) in [(true, false), (true, true), (false, false)] {
            let (id, block) = try await onThree(r, base), what = "\(base) back \(isBack) page's \(isPages)"
            if !isBack {
                for title in ["two", "three"] {
                    XCTAssertTrue(r.commands.back(id), what)
                    let there = await titled(r.blocks, id, title)
                    XCTAssertTrue(there, what)
                }
                _ = await js(block.view, "(window.mark=1)")
            }
            let held = WebHeldAnswers(block), address = base + (isBack ? "/one" : "/three")
            addTeardownBlock { @MainActor in held.lets() }
            let lists = isBack ? [[base + "/three", base + "/two"], []] : [[], [base + "/two", base + "/one"]]
            XCTAssertEqual([r.back(id), r.forward(id)], lists, what)
            XCTAssertTrue(isBack ? r.commands.back(id) : r.commands.forward(id), what)
            for time in 1...2 {
                let asked = await until(.seconds(5)) { held.asked == time }
                XCTAssertTrue(asked, "\(what): the guard was asked \(held.asked) times, not \(time)")
                held.holds = time < 2
                if time == 2 { print("#3665 \(what): before, back \(r.back(id)), forward \(r.forward(id))") }
                _ = await js(block.view, "(()=>{\(Self.downloads[1].script)})()")
            }
            let over = await until(.seconds(5)) { [r.back(id), r.forward(id)] == lists && r.commands.moves(of: id)?.isLoading == false && !block.isMoving }
            print("#3665 \(what): after, asked \(held.asked), back \(r.back(id)), forward \(r.forward(id)), loading \(block.view.isLoading), moving \(block.isMoving)")
            XCTAssertTrue(over, what)
            held.lets()
            let seen = server.requests.count
            await settle()
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", what)
            XCTAssertEqual(server.requests.count, seen, "\(what): something was loaded")
            XCTAssertEqual([r.back(id), r.forward(id)], lists, what)
            XCTAssertEqual(r.commands.fullAddress(of: id), address, what)
            // The next step goes to the next page, also one of the page itself.
            if isPages { _ = await js(block.view, "(history.back(),1)") } else { XCTAssertTrue(isBack ? r.commands.back(id) : r.commands.forward(id), what) }
            let next = await titled(r.blocks, id, "two")
            XCTAssertTrue(next, what)
            XCTAssertEqual([r.back(id), r.forward(id)], [[base + "/three"], [base + "/one"]], what)
            r.blocks.close(id)
        } }
    }

    /// The page asks for an address that is refused, between the guard's yes to what the person asked for and its start. WebKit forgets that one, but
    /// it does not go on saying that it loads, as it does for a download. A load and a reload are answered at their limit.
    func testARefusedAddressLeavesNothingLoading() async throws {
        let (r, kinds) = try twoKinds()
        for (base, _) in kinds { for bad in ["mailto:a@example.test", base == Self.internet ? r.server.url("/two") : Self.two] { for isLink in [false, true] { for way in ["load", "reload", "step"] {
            let (id, block) = try await onThree(r, base), what = "\(base) \(way) \(bad.prefix(6)) link \(isLink)", held = WebHeldAnswers(block), isLimit = WebBox(false)
            addTeardownBlock { @MainActor in isLimit.value = true; held.lets() }
            block.sleeps = { _ in while !isLimit.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) } }
            var going: Task<WebPersonAnswer, Never>?
            switch way {
            case "load": going = Task { await r.commands.go(id, to: base + "/two") }
            case "reload": going = Task { await r.commands.reload(id) }
            default: XCTAssertTrue(r.commands.back(id), what)
            }
            let asked = await until(.seconds(5)) { held.asked == 1 }
            XCTAssertTrue(asked, "\(what): the guard was not asked, so this shows nothing")
            _ = await js(block.view, isLink ? "(()=>{const a=document.createElement('a');a.href='\(bad)';document.body.append(a);a.click()})()" : "(location.href='\(bad)',1)")
            let told = await until { block.blockedHost != nil }
            XCTAssertTrue(told, "\(what): nothing was refused, so this shows nothing")
            await settle()
            print("#3665 \(what): asked \(held.asked), asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading), back \(r.back(id))")
            isLimit.value = true
            let answer = await going?.value
            let over = await until(.seconds(5)) { r.commands.moves(of: id)?.isLoading == false }
            XCTAssertTrue(over, "\(what): loading \(block.view.isLoading)")
            if way == "load" {
                let host = bad.hasPrefix("mailto") ? "mailto" : base == Self.internet ? "127.0.0.1" : "other.example.test"
                XCTAssertEqual(answer, .failed(id, reason: "blocked \(host)"), what)
            } else {
                let mark = await js(block.view, "window.mark")
                XCTAssertEqual(mark, "1", what)
                XCTAssertEqual(r.commands.fullAddress(of: id), base + "/one", what)
            }
            held.lets()
            block.sleeps = { try? await Task.sleep(for: $0) }
            let next = await r.commands.go(id, to: base + "/three")
            XCTAssertEqual(next, .loaded(id), what)
            r.blocks.close(id)
        } } } }
    }

    /// The download comes between the guard's yes to what the person asked for and its start: WebKit forgets that one and tells nothing.
    func testADownloadEndsNoMoveOfThePerson() async throws {
        let (r, kinds) = try twoKinds()
        r.site.page("/three", "<!doctype html><title>three</title>")
        for (base, _) in kinds { for way in ["load", "reload", "step", "part"] { for times in [1, 2] {
            if way == "part", base != Self.internet { continue }   // WebKit ends this one itself there, as a move within the page
            let id = await r.opens(base + "/three"), what = "\(base) \(way) \(times)"
            for path in ["/two", "/one"] {
                let there = await r.commands.go(id, to: base + path)
                XCTAssertEqual(there, .loaded(id), what)
            }
            let block = try XCTUnwrap(r.view(id)?.guardian.block), held = WebHeldAnswers(block)
            _ = await js(block.view, "(window.mark=1)")
            addTeardownBlock { @MainActor in held.lets() }
            var going: Task<WebPersonAnswer, Never>?
            switch way {
            case "load": going = Task { await r.commands.go(id, to: base + "/two") }
            case "reload": going = Task { await r.commands.reload(id) }
            case "part": going = Task { await r.commands.go(id, to: base + "/one#part") }
            default: XCTAssertTrue(r.commands.back(id), what)
            }
            for time in 1...times {
                let asked = await until(.seconds(5)) { held.asked == time }
                XCTAssertTrue(asked, "\(what): the guard was asked \(held.asked) times, not \(time)")
                held.holds = time < times
                _ = await js(block.view, "(()=>{\(Self.downloads[1].script)})()")
                let told = await until { r.commands.notice(of: id) == .download }
                XCTAssertTrue(told, "\(what): no download, so this shows nothing")
            }
            // A typed address is given up after the second download, and a typed address that fails leaves no page.
            if times == 2, way == "load" || way == "part" {
                let over = await until(.seconds(5)) { r.commands.moves(of: id)?.isLoading == false }
                XCTAssertTrue(over, "\(what): asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
                held.lets()
                if !over { r.commands.stop(id) }
                let answer = await going?.value
                XCTAssertEqual(answer, .failed(id, reason: "the page kept moving within itself, so the address was not loaded"), what)
                let next = await r.commands.go(id, to: base + "/three")
                XCTAssertEqual(next, .loaded(id), what)
                r.blocks.close(id)
                continue
            }
            let title = times == 2 || way == "reload" || way == "part" ? "one" : "two"
            let address = base + "/" + title + (way == "part" && times == 1 ? "#part" : "")
            let over = await until(.seconds(5)) {
                guard r.commands.moves(of: id)?.isLoading == false, !block.isAsking, !block.isMoving, r.blocks.state(of: id)?.title == title,
                      r.commands.fullAddress(of: id) == address else { return false }
                if way == "part", times == 1 { return true }   // within the page here, and a page loaded anew there (`loadsPartsAnew`)
                return await self.js(block.view, "window.mark") == (times == 2 ? "1" : "undefined")
            }
            print("#3653 \(what): \(r.blocks.state(of: id)?.title ?? "none"), asked \(held.asked), asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading), back \(r.back(id)), forward \(r.forward(id))")
            if way == "step", times == 1 { XCTAssertEqual([r.back(id), r.forward(id)], [[base + "/three"], [base + "/one"]], what) }
            XCTAssertTrue(over, "\(what): \(r.blocks.state(of: id)?.title ?? "none"), asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
            held.lets()
            if !over { r.commands.stop(id) }
            _ = await going?.value
            await settle()
            XCTAssertEqual(r.blocks.state(of: id)?.title, title, what)
            let next = await r.commands.go(id, to: base + "/three")
            XCTAssertEqual(next, .loaded(id), what)
            r.blocks.close(id)
        } } }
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
