import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class ReloadHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class ReloadLog: ControlChangeLog {
    var lines: [String] = [], undos: [(@MainActor () -> Void)?] = []
    func sender(for session: String) -> String? { nil }
    func record(command: String, change: ControlChange, sender: String?) {
        lines.append("\(command) \(change.verb): \(change.summary)")
        undos.append(change.undo)
    }
}

/// Holds the answers to `path` until it is nil again.
private final class ReloadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _path: String?, held: [@Sendable () -> Void] = []
    var path: String? {
        get { lock.withLock { _path } }
        set {
            let go = lock.withLock { () -> [@Sendable () -> Void] in
                _path = newValue
                defer { held = [] }
                return held
            }
            go.forEach { $0() }
        }
    }
    func pass(_ path: String, _ answer: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in
            if _path == path { held.append(answer); return false }
            return true
        }
        if now { answer() }
    }
}

@MainActor private final class ReloadRig {
    let blocks: WebBlocks, host = ReloadHost(), log = ReloadLog(), commands: WebBlockCommands, registry: ControlRegistry
    /// `far` answers for the internet, `near` is on this Mac.
    let site: WebTestSite, gate: ReloadGate, far: WebTestServer, near: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    /// Added to the real clock of the page.
    var later: Duration = .seconds(60)

    init(blocks: WebBlocks, site: WebTestSite, gate: ReloadGate, far: WebTestServer, near: WebTestServer) {
        (self.blocks, self.site, self.gate, self.far, self.near) = (blocks, site, gate, far, near)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        r.changeLog = log
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    var kinds: [(base: String, server: WebTestServer)] { [(WebBlockTestCase.internet, far), (near.url(""), near)] }
    func view(_ id: String) throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func whole(_ id: String) -> String { blocks.blocks[id]?.shown?.absoluteString ?? "none" }
    func backs(_ id: String) -> [String] { (try? view(id))?.backForwardList.backList.map(\.url.absoluteString) ?? [] }

    /// Puts the view in a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show(_ id: String) throws {
        let view = try view(id), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { [weak self] in ContinuousClock.now + (self?.later ?? .zero) }
    }

    func send(_ command: String, _ args: [String: Any], from: String = "api") async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": from] as [String: Any]))
    }
    func reload(_ id: String, _ more: [String: Any] = [:]) async throws -> ControlReply { try await send("web.reload", more.merging(["block": id]) { $1 }) }

    /// In a new block, or in `block`.
    func open(_ url: String, in block: String? = nil, _ more: [String: Any] = [:], line: UInt = #line) async throws -> String {
        var args = more.merging(["url": url]) { $1 }
        args["block"] = block
        let reply = try await send("web.open", args)
        guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { XCTFail("\(reply)", line: line); return "w-none" }
        return id
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func text(_ key: String) -> String { if case .string(let s)? = self[key] { s } else { "none" } }
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .array(let all)? = self["nodes"] else { XCTFail("no nodes in \(self)", line: line); return "none" }
        for case .object(let node) in all where node["label"] == .string(name) {
            if case .string(let ref)? = node["ref"] { return ref }
        }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #2958: web.reload.
@MainActor final class WebReloadTests: WebBlockTestCase {
    private func rig() throws -> ReloadRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), gate = ReloadGate()
        let answer: WebTestServer.Handler = { r, done in gate.pass(r.path) { site.answer(r, done) } }
        let far = try server(answer), near = try server(answer), r = ReloadRig(blocks: blocks(far.proxy), site: site, gate: gate, far: far, near: near)
        site.page("/one", "<!doctype html><title>one</title><button aria-label=Greet style='position:fixed;left:0;top:0;width:200px;height:100px'>x</button>")
        site.page("/two", "<!doctype html><title>two</title><p id=part>x</p>")
        site.page("/post", "<!doctype html><title>post</title><form id=f method=post action=/sent><input name=a value=1></form>")
        site.page("/sent", "<!doctype html><title>sent</title>")
        addTeardownBlock { @MainActor in
            gate.path = nil
            if r.window.contentView?.subviews.isEmpty == false { try? await Task.sleep(for: .seconds(1)) }   // WebKit's Screen Time answer
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        return r
    }

    private func mark(_ r: ReloadRig, _ id: String) async throws { _ = await js(try r.view(id), "(window.mark=1)") }
    /// "1": the page is the one that was marked.
    private func marked(_ r: ReloadRig, _ id: String) async throws -> String { await js(try r.view(id), "window.mark") }

    /// Sends a command that waits for the server's answer to /two, which is held; back when the server was asked.
    private func holds(_ r: ReloadRig, _ note: String = "", line: UInt = #line,
                       _ send: @escaping @MainActor () async throws -> ControlReply) async -> Task<ControlReply, any Error> {
        let before = r.near.saw("/two")
        r.gate.path = "/two"
        let task = Task { @MainActor in try await send() }, asked = await until { r.near.saw("/two") > before }
        XCTAssertTrue(asked, "the server was not asked: \(note)", line: line)
        return task
    }

    // MARK: what it loads

    func testThePageIsLoadedAgainAndTheWayBackStays() async throws {
        let r = try rig()
        for (base, server) in r.kinds { for part in ["", "#part"] {
            let address = base + "/two?token=1" + part, seen = server.saw("/two"), what = address
            let id = try await r.open(base + "/one")
            _ = try await r.open(address, in: id)
            let view = try r.view(id), length = await js(view, "history.length")
            try await mark(r, id)
            let reply = try await r.reload(id)
            XCTAssertEqual([reply["block"], reply["state"], reply["address"], reply["strict"], reply["loading"]],
                           [.string(id), .string("loaded"), .string(base), .bool(false), .bool(false)], "\(what) \(reply)")
            XCTAssertTrue(reply["reason"] == nil && reply["title"] != nil, "\(what) \(reply)")
            XCTAssertFalse("\(reply)".contains("token"), "the whole address stays inside")
            XCTAssertEqual(server.saw("/two"), seen + 2, what)
            let now = try await marked(r, id), after = await js(view, "history.length")
            XCTAssertEqual(now, "undefined", what)
            XCTAssertEqual(after, length, what)
            XCTAssertEqual(r.whole(id), address)
            XCTAssertEqual(r.backs(id), [base + "/one"], what)
            XCTAssertTrue(try r.view(id) === view, what)
            XCTAssertTrue(r.commands.owners[id]?.running == nil, what)
            XCTAssertEqual(r.log.lines.last, "web.reload reloaded: web page \(base)", what)
            XCTAssertTrue(r.log.undos.last.map { $0 == nil } == true, "no Undo")
            XCTAssertTrue(r.commands.back(id), what)
            let back = await titled(r.blocks, id, "one")
            XCTAssertTrue(back, what)
            r.blocks.close(id)
        } }
    }

    func testTheAnswerToAFormIsNotSentAgain() async throws {
        let r = try rig()
        for (base, server) in r.kinds {
            let id = try await r.open(base + "/post"), view = try r.view(id)
            _ = await js(view, "(f.submit(),1)")
            let there = await until { r.blocks.state(of: id)?.title == "sent" && !view.isLoading }
            XCTAssertTrue(there, base)
            try await mark(r, id)
            let lines = r.log.lines, reply = try await r.reload(id)
            XCTAssertEqual(reply.code, "refused", "\(base) \(reply)")
            XCTAssertTrue(reply.error?.hasPrefix(WebBlock.resends) == true && reply.error?.contains("web.open") == true, "\(reply)")
            await settle()
            XCTAssertEqual(server.requests.filter { $0.method == "POST" }.count, 1, base)
            let still = try await marked(r, id)
            XCTAssertEqual(still, "1", "the page stays")
            XCTAssertTrue(try r.view(id) === view, base)
            XCTAssertEqual(r.log.lines, lines, "nothing was loaded")
            XCTAssertTrue(r.commands.owners[id]?.running == nil, base)
            _ = try await r.open(base + "/two", in: id)
            r.blocks.close(id)
        }
    }

    func testAPageThatDidNotLoadIsOpenedAgainAsStrictAsItWas() async throws {
        let r = try rig(), url = r.near.url("/late?token=1")
        r.site.page("/late", "<!doctype html><title>up</title>")
        for strict in [false, true] {
            r.gate.path = "/late"   // the server does not answer
            r.blocks.loadLimit = .milliseconds(500)
            let failed = try await r.send("web.open", ["url": url, "strict": strict]), id = failed.text("block")
            XCTAssertEqual(failed["state"], .string("failed"), "\(failed)")
            let undo = r.log.undos.last, again = try await r.reload(id)
            XCTAssertEqual([again["state"], again["reason"], again["address"]],
                           [.string("failed"), .string("the page did not load in time"), .string(r.near.url(""))], "\(again)")
            XCTAssertTrue(r.log.lines.last?.hasSuffix("did not load") == true)
            r.blocks.loadLimit = .seconds(20)
            r.gate.path = nil
            let reply = try await r.reload(id)
            XCTAssertEqual([reply["state"], reply["strict"], reply["address"]], [.string("loaded"), .bool(strict), .string(r.near.url(""))], "\(reply)")
            XCTAssertEqual(r.blocks.state(of: id)?.isStrict, strict)
            XCTAssertEqual(r.whole(id), url)
            var refused = false
            ControlChange.runUndo { undo??() } refused: { refused = true }
            XCTAssertTrue(refused && r.blocks.ids.contains(id), "the first open's Undo is not for this page")
            XCTAssertTrue(r.log.undos.last.map { $0 == nil } == true, "no Undo")

            let old = try r.view(id)
            old.guardian.webViewWebContentProcessDidTerminate(old)
            let crashed = try await r.reload(id)
            XCTAssertEqual([crashed["state"], crashed["strict"]], [.string("loaded"), .bool(strict)], "\(crashed)")
            XCTAssertTrue(try r.view(id) !== old, "after a crash")
            XCTAssertEqual(r.whole(id), url)
            r.blocks.close(id)
        }
    }

    func testAPageThatHangsIsOpenedAgainInItsView() async throws {
        let r = try rig()
        for (base, server) in r.kinds {
            r.site.page("/hangs", "<title>hangs</title>x<script>setTimeout(()=>{fetch('/now');setTimeout(()=>{const e=Date.now()+60000;while(Date.now()<e);},100)},500)</script>")
            let id = try await r.open(base + "/one"), view = try r.view(id), before = server.saw("/now")
            _ = try await r.open(base + "/hangs", in: id)
            let said = await until { server.saw("/now") > before }
            XCTAssertTrue(said, base)
            try await Task.sleep(for: .milliseconds(500))
            r.site.page("/hangs", "<!doctype html><title>calm</title>")
            r.blocks.answerLimit = .milliseconds(500)
            let reply = try await r.reload(id)
            r.blocks.answerLimit = .seconds(5)
            XCTAssertEqual(reply["state"], .string("loaded"), "\(base) \(reply)")
            let calm = await titled(r.blocks, id, "calm")
            XCTAssertTrue(calm, base)
            XCTAssertTrue(try r.view(id) === view, base)
            XCTAssertEqual(r.backs(id).first, base + "/one")
            r.blocks.close(id)
        }
    }

    func testAReloadThatIsSentToAnotherHost() async throws {
        let r = try rig(), id = try await r.open(Self.internet + "/one")
        r.site.redirect("/one", to: "http://other.example.test/two")
        let reply = try await r.reload(id)
        XCTAssertEqual([reply["state"], reply["address"]], [.string("loaded"), .string("http://other.example.test")], "\(reply)")
        let there = await titled(r.blocks, id, "two")
        XCTAssertTrue(there)
        // To this Mac no page of the internet gets.
        let next = try await r.open(Self.internet + "/post")
        r.site.redirect("/post", to: r.near.url("/two"))
        let blocked = try await r.reload(next)
        XCTAssertEqual(blocked["state"], .string("failed"), "\(blocked)")
        XCTAssertTrue(blocked.text("reason").hasPrefix("blocked"), "\(blocked)")
        XCTAssertEqual(r.near.saw("/two"), 0)
    }

    // MARK: what is over with the old page

    /// The same as after a web.open in the block.
    func testRefsPicksAndTheRingEndWithTheOldPage() async throws {
        let r = try rig(), one = r.near.url("/one"), id = try await r.open(one)
        try r.show(id)
        var after: [[String]] = []
        for way in ["web.open", "web.reload"] {
            let ref = try await r.send("web.snapshot", ["block": id]).ref("Greet")
            guard case .picked(let pick) = await r.commands.pick(at: CGPoint(x: 50, y: 50), of: id) else { return XCTFail("no pick") }
            r.commands.offer(pick)
            let picked = try await r.send("web.picked", ["block": id, "pick": pick.id]).text("ref")
            let shown = try await r.send("web.point", ["block": id, "ref": ref, "note": "here"])
            XCTAssertEqual(shown["done"], .bool(true), "\(shown)")
            XCTAssertTrue(r.commands.pointing(of: id) != nil, way)
            let loaded = try await r.send(way, way == "web.open" ? ["block": id, "url": one] : ["block": id])
            XCTAssertEqual(loaded["state"], .string("loaded"), "\(loaded)")
            XCTAssertTrue(r.commands.pointing(of: id) == nil, way)
            var said: [String] = []
            for old in [ref, picked] {
                let click = try await r.send("web.click", ["block": id, "ref": old])
                XCTAssertFalse(click.ok, "\(way) \(old) \(click)")
                said.append("\(click.code ?? "none") \(click.error ?? "none")")
            }
            let key = try await r.send("web.type", ["block": id, "key": "tab"])
            XCTAssertEqual(key["done"], .bool(true), "\(key)")
            said.append("\(String(describing: key["changes"]))")
            after.append(said)
        }
        XCTAssertEqual(after.first, after.last)
        XCTAssertTrue(after.last?.last?.contains("newPage") == true, "changes says that another page came: \(after)")
    }

    // MARK: who may

    func testItIsRefusedAsAClickIs() async throws {
        let r = try rig(), id = try await r.open(r.near.url("/two")), seen = r.near.saw("/two")
        try r.show(id)
        for (block, from) in [(id, "api-qa"), ("w-000000", "api")] {
            let reload = try await r.send("web.reload", ["block": block], from: from), click = try await r.send("web.click", ["block": block, "ref": "s1:e1"], from: from)
            XCTAssertEqual(reload.code, "gone")
            XCTAssertEqual(reload, click)
        }
        for timeout in [0, 0.5, 21, -1, 1e300] {
            let reply = try await r.reload(id, ["timeout": timeout])
            XCTAssertEqual(reply.code, "invalid", "\(timeout) \(reply)")
        }
        try r.view(id).input.personDid()
        let uses = try await r.reload(id)
        XCTAssertEqual(uses.code, "busy", "\(uses)")
        r.later += .seconds(60)
        XCTAssertTrue(r.commands.owners[id]?.taking.take() == true)
        let has = try await r.reload(id)
        XCTAssertEqual(has.code, "busy")
        XCTAssertTrue(has.error?.contains("the person has the page") == true, "\(has)")
        XCTAssertEqual(r.near.saw("/two"), seen, "nothing was loaded")
        XCTAssertTrue(r.commands.giveBack(id))
        let free = try await r.reload(id)
        XCTAssertEqual(free["state"], .string("loaded"), "\(free)")
    }

    func testItWaitsForNoOtherCommandAndNoneForIt() async throws {
        let r = try rig(), id = try await r.open(r.near.url("/one")), one = r.near.saw("/one")
        let opens = await holds(r, "open") { try await r.send("web.open", ["block": id, "url": r.near.url("/two")]) }
        let during = try await r.reload(id)
        XCTAssertEqual(during.code, "busy", "\(during)")
        r.gate.path = nil
        let opened = try await opens.value
        XCTAssertEqual(opened["state"], .string("loaded"), "\(opened)")
        let reloads = await holds(r, "reload") { try await r.reload(id) }
        for (command, args) in [("web.snapshot", [:]), ("web.click", ["ref": "s1:e1"]), ("web.close", [:])] as [(String, [String: Any])] {
            let reply = try await r.send(command, args.merging(["block": id]) { $1 })
            XCTAssertEqual(reply.code, "busy", "\(command) \(reply)")
        }
        r.gate.path = nil
        let reloaded = try await reloads.value
        XCTAssertEqual(reloaded["state"], .string("loaded"), "\(reloaded)")

        // An address of the person loads.
        guard case .loaded(let own) = await r.commands.openForPerson(beside: "api", address: r.near.url("/one")) else { return XCTFail("not loaded") }
        r.commands.setShared(true, for: own)
        let goes = await holds(r, "go") { _ = await r.commands.go(own, to: r.near.url("/two")); return ControlReply(ok: true, result: nil, error: nil) }
        let refused = try await r.reload(own)
        XCTAssertEqual(refused.code, "busy", "\(refused)")
        XCTAssertTrue(refused.error?.contains("the person opens a page") == true, "\(refused)")
        r.gate.path = nil
        _ = try await goes.value
        XCTAssertEqual(r.whole(own), r.near.url("/two"))
        XCTAssertEqual(r.near.saw("/one"), one + 1, "nothing loaded the old page again")
    }

    // MARK: what comes while it runs

    func testWhatComesWhileItRunsTakesItsPlace() async throws {
        let r = try rig()
        for way in ["web.reload", "web.open", "person"] {
            let id = try await r.open(r.near.url("/one"))
            _ = try await r.open(r.near.url("/two"), in: id)
            let first = await holds(r, way) { try await r.reload(id) }, view = try r.view(id), lines = r.log.lines.count
            let second = await holds(r, way) {
                switch way {
                case "person":
                    let answer = await r.commands.reload(id)
                    XCTAssertEqual(answer, .over)
                    return ControlReply(ok: true, result: nil, error: nil)
                case "web.open": return try await r.send(way, ["block": id, "url": r.near.url("/two")])
                default: return try await r.reload(id)
                }
            }
            let early = try await first.value   // while the second still waits for the server
            if way == "person" {
                XCTAssertEqual([early["state"], early["reason"]], [.string("failed"), .string("the person stopped it")], "\(early)")
            } else {
                XCTAssertEqual(early.code, "gone", "\(way) \(early)")
            }
            r.gate.path = nil
            let late = try await second.value
            if way != "person" { XCTAssertEqual(late["state"], .string("loaded"), "\(way) \(late)") }
            let there = await until { r.blocks.state(of: id)?.title == "two" && r.blocks.state(of: id)?.isLoading == false }
            XCTAssertTrue(there, way)
            XCTAssertEqual(try r.view(id) === view, way != "web.open", way)
            XCTAssertEqual(r.log.lines.count, lines + 1, "one line for each answer: \(way)")
            XCTAssertTrue(r.commands.owners[id]?.running == nil && r.commands.owners[id]?.moving == nil, way)
            r.blocks.close(id)
        }
    }

    func testThePersonTakesThePageWhileItRuns() async throws {
        let r = try rig(), id = try await r.open(r.near.url("/two"))
        try await mark(r, id)
        let runs = await holds(r) { try await r.reload(id) }
        XCTAssertTrue(r.commands.owners[id]?.taking.take() == true)
        let reply = try await runs.value
        XCTAssertEqual([reply["state"], reply["title"]], [.string("failed"), .string("")], "\(reply)")
        XCTAssertTrue(reply.text("reason").contains("the person has the page"), "\(reply)")
        r.gate.path = nil
        await settle()
        let still = try await marked(r, id)
        XCTAssertEqual(still, "1", "their page stays")
    }

    func testTheBlockGoesWhileItRuns() async throws {
        let r = try rig()
        for way in ["closed", "not shared", "crash", "proxy"] {
            guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: r.near.url("/two")) else { return XCTFail("not loaded") }
            r.commands.setShared(true, for: id)
            let runs = await holds(r, way) { try await r.reload(id) }, view = try r.view(id)
            switch way {
            case "closed": r.blocks.close(id)
            case "not shared": r.commands.setShared(false, for: id)
            case "crash": view.guardian.webViewWebContentProcessDidTerminate(view)
            default: view.guardian.block?.proxyDied()
            }
            let reply = try await runs.value
            if way == "closed" || way == "not shared" {
                XCTAssertEqual(reply.code, "gone", "\(way) \(reply)")
            } else {
                XCTAssertEqual(reply["state"], .string("failed"), "\(way) \(reply)")
            }
            r.gate.path = nil
            r.blocks.close(id)
        }
    }

    func testTheTimeLimitIsTheCallers() async throws {
        let r = try rig(), id = try await r.open(r.near.url("/two")), begin = ContinuousClock.now
        let runs = await holds(r) { try await r.reload(id, ["timeout": 1]) }, reply = try await runs.value
        XCTAssertEqual([reply["state"], reply["reason"]], [.string("failed"), .string("the page did not load in time")], "\(reply)")
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(15))
        XCTAssertTrue(r.blocks.state(of: id) == nil, "as after a web.open that failed")
        r.gate.path = nil
        let again = try await r.reload(id, ["timeout": 20])
        XCTAssertEqual(again["state"], .string("loaded"), "\(again)")
    }
}
