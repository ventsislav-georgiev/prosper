import AppKit
import ProsperControl
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class FragmentHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
    func hasEnded(session: String) -> Bool { false }
}

/// Holds the answers to /one while `holds`.
private final class FragmentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _holds = false, held: [@Sendable () -> Void] = []
    var holds: Bool {
        get { lock.withLock { _holds } }
        set {
            let go = lock.withLock { _holds = newValue; defer { if !newValue { held = [] } }; return newValue ? [] : held }
            go.forEach { $0() }
        }
    }
    func pass(_ answer: @escaping @Sendable () -> Void) {
        let now = lock.withLock { if _holds { held.append(answer) }; return !_holds }
        if now { answer() }
    }
}

/// #2854: on an http page that is not on this Mac WebKit loads the page again for another fragment; elsewhere it is a move
/// within the page. A made-up host behind the test's proxy is that page; nothing leaves this Mac.
@MainActor final class WebFragmentTests: WebBlockTestCase {
    private struct Rig {
        let blocks: WebBlocks, gate: FragmentGate, far: WebTestServer, near: WebTestServer
        let commands: WebBlockCommands, registry: ControlRegistry, host: FragmentHost

        @MainActor func view(_ id: String) -> WebBlockView? { blocks.view(for: id) as? WebBlockView }
        @MainActor func block(_ id: String) -> WebBlock? { blocks.blocks[id] }
        /// The whole address of the page on screen.
        @MainActor func shown(_ id: String) -> String { block(id)?.shown?.absoluteString ?? "none" }

        @MainActor func opens(_ url: String, _ who: String, line: UInt = #line) async throws -> String {
            if who == "agent" { return try await agent(["url": url], line: line).block }
            let answer = await commands.openForPerson(beside: "api", address: url)
            guard case .loaded(let id) = answer else { XCTFail("\(answer)", line: line); return "w-none" }
            return id
        }
        /// In the block that is there: "loaded", "over" or what went wrong.
        @MainActor func goes(_ id: String, _ url: String, _ who: String) async throws -> String {
            if who == "agent" { return try await agent(["url": url, "block": id]).state }
            let answer = await commands.go(id, to: url)
            return answer == .loaded(id) ? "loaded" : "\(answer)"
        }
        @MainActor private func agent(_ args: [String: Any], line: UInt = #line) async throws -> (block: String, state: String) {
            let reply = await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": args, "from": "api"] as [String: Any]))
            guard case .object(let o)? = reply.result, case .string(let id)? = o["block"], case .string(let state)? = o["state"] else {
                XCTFail("\(reply)", line: line)
                return ("w-none", "no answer")
            }
            return (id, state)
        }
    }

    private func rig() throws -> Rig {
        let site = WebTestSite(), gate = FragmentGate()
        site.page("/one", "<!doctype html><title>one</title><a id=l href='#link'>x</a>")
        site.page("/two", "<!doctype html><title>two</title>")
        site.page("/slow", "<!doctype html><title>slow</title><img src=/never>")
        site.page("/", "<!doctype html><title>root</title>")
        site.page("/leaves", "<!doctype html><title>leaves</title><script>onhashchange=()=>{location.href='/two'}</script>")
        let answer: WebTestServer.Handler = { r, done in
            if r.path == "/one" { gate.pass { site.answer(r, done) } } else { site.answer(r, done) }
        }
        let far = try server(answer), near = try server(answer), b = blocks(WebTestProxies(to: far).parts), host = FragmentHost()
        b.loadLimit = .seconds(15)
        let commands = WebBlockCommands(blocks: b, host: host)
        var registry = ControlRegistry()
        commands.register(into: &registry)
        addTeardownBlock { @MainActor in b.closeAll() }
        return Rig(blocks: b, gate: gate, far: far, near: near, commands: commands, registry: registry, host: host)
    }

    /// A page of an https address with no server: WebKit takes the text for its answer.
    private func turnsSecure(_ r: Rig, _ id: String) async throws -> String {
        let base = "https://page.example.test"
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/one")))
        request.timeoutInterval = WebBlockGuard.appsTimeout   // the guard takes it for a load of the app
        r.view(id)?.loadSimulatedRequest(request, responseHTML: "<!doctype html><title>one</title><a id=l href='#link'>x</a>")
        let there = await until { r.shown(id) == base + "/one" && r.view(id)?.isLoading == false && r.view(id)?.title == "one" }
        XCTAssertTrue(there, r.shown(id))
        return base
    }

    // MARK: the app opens a fragment of the page on screen

    /// The answer comes after the load WebKit made of it, for an agent and for the person.
    func testAFragmentOfAnInternetPageAnswersAfterItsLoad() async throws {
        for who in ["agent", "person"] {
            let r = try rig(), one = Self.internet + "/one", id = try await r.opens(one, who)
            let view = r.view(id)
            for (n, part) in ["#a", "#b"].enumerated() {
                let what = who + part, mark = await js(view, "(window.mark=1)"), answer = WebBox("none")
                XCTAssertEqual(mark, "1", what)
                r.gate.holds = true
                let going = Task { answer.value = try await r.goes(id, one + part, who) }
                let asked = await until(.seconds(5)) { r.far.saw("/one") == n + 2 }
                XCTAssertTrue(asked, "\(what): WebKit made no load of it")
                await settle()
                XCTAssertEqual(answer.value, "none", "\(what): answered before the page was there")
                XCTAssertEqual(r.blocks.state(of: id)?.address, Self.internet, what)
                r.gate.holds = false
                try await going.value
                XCTAssertEqual(answer.value, "loaded", what)
                XCTAssertEqual(r.shown(id), one + part)
                let new = await js(view, "window.mark")
                XCTAssertEqual(new, "undefined", "\(what): a new page")
                XCTAssertTrue(r.view(id) === view, what)
                XCTAssertEqual(r.far.saw("/one"), n + 2, what)
            }
        }
    }

    /// On this Mac and on https it is a move within the page, which has no start and no end of a load.
    func testAFragmentWithinThePageAnswersAtOnce() async throws {
        for secure in [false, true] {
            let r = try rig(), id = try await r.opens(secure ? Self.internet + "/two" : r.near.url("/one"), "person")
            let base = secure ? try await turnsSecure(r, id) : r.near.url(""), before = r.near.saw("/one")
            let block = try XCTUnwrap(r.block(id)), mark = await js(block.view, "(window.mark=1)")
            XCTAssertEqual(mark, "1")
            for part in ["#a", "#b", "#\u{00E9} '\"", "#"] {
                let url = try XCTUnwrap(URL(string: base + "/one" + part)), began = ContinuousClock.now
                let answer = await block.load(url, within: .seconds(15))
                XCTAssertEqual(answer, .loaded, "\(base) \(part)")
                XCTAssertLessThan(ContinuousClock.now - began, .seconds(3), "\(base) \(part)")
                XCTAssertFalse(block.isAsking || block.isStopping || block.view.isLoading, "\(base) \(part)")
                XCTAssertEqual(block.address, base, part)
                if part.count == 2 { XCTAssertEqual(r.shown(id), base + "/one" + part) }
            }
            let still = await js(block.view, "window.mark")
            XCTAssertEqual(still, "1", "\(base): the page stayed")
            XCTAssertEqual(r.near.saw("/one"), before)
            if !secure {   // the very address of the page: WebKit loads it anew, here too
                for part in ["#c", "#c"] {
                    let answer = await block.load(try XCTUnwrap(URL(string: base + "/one" + part)), within: .seconds(15))
                    XCTAssertEqual(answer, .loaded, part)
                }
                XCTAssertEqual(r.near.saw("/one"), before + 1)
                let new = await js(block.view, "window.mark")
                XCTAssertEqual(new, "undefined", "answered after the load")
            }
        }
    }

    /// A page of this Mac that never ends its own load: the move within it is made, and the page is not closed.
    func testAFragmentOfAPageThatLoadsOnKeepsThePage() async throws {
        let r = try rig(), id = try await r.opens(r.near.url("/one"), "agent"), view = r.view(id)
        _ = await js(view, "(location.href='/slow',1)")
        let there = await until { r.shown(id) == r.near.url("/slow") && view?.title == "slow" }
        XCTAssertTrue(there)
        XCTAssertEqual(view?.isLoading, true)
        r.blocks.loadLimit = .seconds(2)
        let answer = try await r.goes(id, r.near.url("/slow#a"), "agent"), hash = await js(view, "location.hash")
        XCTAssertEqual(answer, "loaded")
        XCTAssertEqual(hash, "#a")
        XCTAssertTrue(r.view(id) === view)
    }

    /// The second one comes while the first still loads, or has just been asked for.
    func testAnotherFragmentWhileTheFirstOneLoads() async throws {
        for far in [true, false] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person"), view = r.view(id)
            r.gate.holds = true
            let first = Task { try await r.goes(id, one + "#a", "person") }
            if far {
                let asked = await until { r.far.saw("/one") == 2 }
                XCTAssertTrue(asked)
            } else { await Task.yield() }
            let second = Task { try await r.goes(id, one + "#b", "person") }
            let gone = try await first.value
            if far { XCTAssertEqual(gone, "over") }
            r.gate.holds = false
            let answer = try await second.value
            XCTAssertEqual(answer, "loaded", one)
            let there = await until { r.shown(id) == one + "#b" }
            XCTAssertTrue(there, r.shown(id))
            XCTAssertTrue(r.view(id) === view, one)
        }
    }

    /// The page on screen stays, and the stop does not wait for a later load.
    func testAStopWhileAFragmentLoads() async throws {
        for far in [true, false] { for late in [true, false] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person")
            let block = try XCTUnwrap(r.block(id)), what = "\(one) \(late)"
            _ = await js(block.view, "(window.mark=1)")
            r.gate.holds = true
            let going = Task { try await r.goes(id, one + "#a", "person") }
            if late, far {
                let asked = await until { r.far.saw("/one") == 2 }
                XCTAssertTrue(asked, what)
            } else { while !block.isAsking, !block.view.isLoading, r.shown(id) == one { await Task.yield() } }
            r.commands.stop(id)
            _ = try await going.value
            let over = await until { !block.isAsking && !block.isStopping && !block.view.isLoading }
            XCTAssertTrue(over, "\(what): asking \(block.isAsking), stopping \(block.isStopping), loading \(block.view.isLoading)")
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", what)
            XCTAssertTrue(r.shown(id).hasPrefix(one), what)
            r.gate.holds = false
            let next = try await r.goes(id, one + "#b", "person")
            XCTAssertEqual(next, "loaded", what)
            XCTAssertEqual(r.shown(id), one + "#b", what)
        } }
    }

    // MARK: #2854, second round: a stop, a page that leaves, a page that hangs, another spelling

    /// Until the app's load is asked for. With an end: a block that was closed never asks.
    private func asks(_ block: WebBlock, line: UInt = #line) async {
        let end = ContinuousClock.now + .seconds(5)
        while !block.isAsking, ContinuousClock.now < end { await Task.yield() }
        XCTAssertTrue(block.isAsking, "nothing was asked for", line: line)
    }

    /// The page still loads, an image that never comes, and the app opens a fragment of it: no start comes. One stop ends the load.
    func testAStopOfAFragmentEndsThePagesOwnLoad() async throws {
        for made in [true, false] {
            let r = try rig(), id = try await r.opens(r.near.url("/one"), "person"), block = try XCTUnwrap(r.block(id)), slow = r.near.url("/slow")
            _ = await js(block.view, "(location.href='/slow',1)")
            let there = await until { r.shown(id) == slow && block.view.title == "slow" }
            XCTAssertTrue(there && block.view.isLoading, r.shown(id))
            let going = Task { try await r.goes(id, slow + "#a", "person") }
            await asks(block)
            if made {
                let moved = await until { await self.js(block.view, "location.hash") == "#a" }
                XCTAssertTrue(moved)
            }
            r.commands.stop(id)
            _ = try await going.value
            let over = await until(.seconds(5)) { !block.isAsking && !block.isStopping && !block.view.isLoading }
            XCTAssertTrue(over, "\(made): asking \(block.isAsking), stopping \(block.isStopping), loading \(block.view.isLoading)")
            for _ in 0..<2 {   // the button's way, which asks whether a load runs, and the block's
                XCTAssertEqual(r.commands.moves(of: id)?.isLoading, false)
                XCTAssertEqual(r.commands.moves(of: id)?.canGoBack, true)
                XCTAssertTrue(r.shown(id).hasPrefix(slow), r.shown(id))
                XCTAssertEqual(r.blocks.state(of: id)?.address, r.near.url(""))
                r.commands.stop(id)
                block.stop()
                XCTAssertFalse(block.isAsking || block.isStopping, "\(made): a second stop waits for nothing")
            }
            let next = try await r.goes(id, r.near.url("/one"), "person")
            XCTAssertEqual(next, "loaded", "\(made)")
            XCTAssertEqual(r.shown(id), r.near.url("/one"))
        }
    }

    /// The page goes to another page when its fragment changes: that page answers the open, and the next load answers for itself.
    func testAPageThatLeavesOnTheAppsFragmentAnswersTheOpen() async throws {
        for far in [true, false] { for who in ["agent", "person"] {
            let r = try rig(), base = far ? Self.internet : r.near.url(""), what = "\(base) \(who)"
            let id = try await r.opens(base + "/leaves", who), view = r.view(id)
            r.blocks.loadLimit = .seconds(4)
            let answer = try await r.goes(id, base + "/leaves#a", who)
            XCTAssertEqual(answer, "loaded", what)
            XCTAssertTrue(view != nil && r.view(id) === view, "\(what): the block was closed")
            let there = await until(.seconds(5)) { r.shown(id) == base + "/two" && view?.title == "two" && view?.isLoading == false }
            XCTAssertTrue(there, "\(what): \(r.shown(id))")
            XCTAssertEqual(r.blocks.state(of: id)?.address, base, what)
            XCTAssertTrue(r.blocks.state(of: id)?.blockedHost == nil, what)

            r.blocks.loadLimit = .seconds(15)
            r.gate.holds = true
            let next = WebBox("none"), server = far ? r.far : r.near, going = Task { next.value = try await r.goes(id, base + "/one", who) }
            let asked = await until { server.saw("/one") == 1 }
            XCTAssertTrue(asked, what)
            await settle()
            XCTAssertEqual(next.value, "none", "\(what): answered before its page was there")
            r.gate.holds = false
            try await going.value
            XCTAssertEqual(next.value, "loaded", what)
            XCTAssertEqual(r.shown(id), base + "/one")
        } }
    }

    /// #2887: the page goes to another page of its host while the app's load, of no fragment, is asked for. Whichever wins answers.
    func testAPageThatLeavesWhileTheAppAsksAnswersTheOpen() async throws {
        for far in [true, false] {
            var won = 0
            for round in 0..<6 {
                let r = try rig(), base = far ? Self.internet : r.near.url(""), what = "\(base) \(round)"
                let id = try await r.opens(base + "/one", "person"), block = try XCTUnwrap(r.block(id)), other = try XCTUnwrap(URL(string: base + "/other"))
                let going = Task { await block.load(other, within: .seconds(3)) }
                await asks(block)
                block.view.evaluateJavaScript("location.href='/two';1") { _, _ in }
                let answer = await going.value
                XCTAssertEqual(answer, .loaded, what)
                let there = await until(.seconds(3)) { !block.view.isLoading && [base + "/two", base + "/other"].contains(r.shown(id)) }
                XCTAssertTrue(there, "\(what): \(r.shown(id))")
                XCTAssertEqual(block.address, base, what)
                if r.shown(id) == base + "/two" { won += 1 }
            }
            XCTAssertGreaterThan(won, 0, "far \(far): the page never came first, so this shows nothing")
        }
    }

    /// The page's own move is refused. After a move to a fragment the page is there and the refusal is shown with it; when it
    /// ended the app's load, the refusal is the answer.
    func testARefusedMoveOfThePageAnswersTheOpen() async throws {
        for far in [true, false] {
            let r = try rig(), base = far ? Self.internet : r.near.url(""), bad = far ? r.near.url("/two") : Self.internet + "/two"
            let host = far ? "127.0.0.1" : "page.example.test", id = try await r.opens(base + "/one", "person"), block = try XCTUnwrap(r.block(id))
            _ = await js(block.view, "(onhashchange=()=>{location.href='\(bad)'},1)")
            let answer = await block.load(try XCTUnwrap(URL(string: base + "/one#a")), within: .seconds(4))
            XCTAssertEqual(answer, .loaded, base)
            let told = await until(.seconds(3)) { block.blockedHost == host && !block.view.isLoading }
            XCTAssertTrue(told, "\(base): \(block.blockedHost ?? "none")")
            XCTAssertEqual(r.shown(id), base + "/one#a")

            var refused = 0
            for round in 0..<4 {
                let r = try rig(), base = far ? Self.internet : r.near.url(""), bad = far ? r.near.url("/two") : Self.internet + "/two"
                let id = try await r.opens(base + "/one", "person"), block = try XCTUnwrap(r.block(id)), other = try XCTUnwrap(URL(string: base + "/other"))
                let going = Task { await block.load(other, within: .seconds(2)) }
                await asks(block)
                block.view.evaluateJavaScript("location.href='\(bad)';1") { _, _ in }
                let answer = await going.value
                if answer == .failed("blocked \(host)") { refused += 1 } else { XCTAssertEqual(answer, .loaded, "\(base) \(round)") }
            }
            XCTAssertGreaterThan(refused, 0, "far \(far): the app's load always came first, so this shows nothing")
        }
    }

    /// A move the guard let go on before the next load was asked for starts after that: it is not that load.
    func testALateStartOfAnOlderMoveDoesNotAnswerTheNextLoad() async throws {
        let r = try rig(), id = try await r.opens(Self.internet + "/leaves", "person"), block = try XCTUnwrap(r.block(id))
        let first = try await r.goes(id, Self.internet + "/leaves#a", "person")
        XCTAssertEqual(first, "loaded")
        guard r.block(id) === block else { return XCTFail("the block was closed") }
        let other = WKWebView(), late = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        r.gate.holds = true
        let answer = WebBox("none"), going = Task { answer.value = try await r.goes(id, Self.internet + "/one", "person") }
        await asks(block)
        block.started(late)
        block.finished(late)
        let asked = await until { r.far.saw("/one") == 1 }
        XCTAssertTrue(asked)
        await settle()
        XCTAssertEqual(answer.value, "none", "the older move answered")
        r.gate.holds = false
        try await going.value
        XCTAssertEqual(answer.value, "loaded")
        XCTAssertEqual(r.shown(id), Self.internet + "/one")
    }

    /// A page that hangs takes no move, and the open says so. (`WebBlocks` asks the page before; it can hang just after.)
    func testAFragmentOfAPageThatHangsFails() async throws {
        for far in [true, false] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person"), block = try XCTUnwrap(r.block(id))
            _ = await js(block.view, "setTimeout(()=>{const end=Date.now()+8000;while(Date.now()<end);},0)")
            try await Task.sleep(for: .milliseconds(200))
            let answer = await block.load(try XCTUnwrap(URL(string: one + "#a")), within: .seconds(2))
            XCTAssertEqual(answer, .failed("the page did not load in time"), one)
        }
    }

    /// WebKit compares the addresses in its own spelling, and so does the block.
    func testAFragmentInAnotherSpellingIsOfTheSamePage() async throws {
        for (far, path, typed) in [(false, "/", ""), (true, "/", ""), (true, "/one", "HTTP://PAGE.Example.TEST/one"), (true, "/one", "http://page.example.test:80/one")] {
            let r = try rig(), base = far ? Self.internet : r.near.url(""), id = try await r.opens(base + path, "agent"), view = r.view(id)
            let url = (typed.isEmpty ? base : typed) + "#a"
            r.blocks.loadLimit = .seconds(4)
            let answer = try await r.goes(id, url, "agent")
            XCTAssertEqual(answer, "loaded", url)
            XCTAssertTrue(view != nil && r.view(id) === view, "\(url): the block was closed")
            XCTAssertEqual(r.shown(id), base + path + "#a", url)
        }
    }

    // MARK: the page moves to a fragment itself

    /// A link, a script, Back and Forward: the page has an address at every moment, whether it loads anew or not.
    func testThePagesOwnFragmentKeepsTheAddress() async throws {
        for far in [true, false] { for (go, part) in [("l.click()", "#link"), ("location.hash='x'", "#x")] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person")
            let block = try XCTUnwrap(r.block(id)), base = far ? Self.internet : r.near.url(""), what = "\(one) \(go)"
            func comes(_ want: String) async -> Bool {
                await until {
                    XCTAssertEqual(block.address, base, what)
                    return r.shown(id) == want && !block.view.isLoading
                }
            }
            _ = await js(block.view, "(\(go),1)")
            let there = await comes(one + part)
            XCTAssertTrue(there, "\(what) \(r.shown(id))")
            if far {   // the address is there before the load that follows the move has started
                let anew = await until { r.far.saw("/one") == 2 && !block.view.isLoading }
                XCTAssertTrue(anew, what)
            }
            XCTAssertTrue(r.commands.back(id), what)
            if far {   // the move and the load have an entry each, and a step to the move loads the page anew
                let again = await until { r.far.saw("/one") == 3 }, same = await comes(one + part)
                XCTAssertTrue(again && same, "\(what) back \(r.shown(id))")
                XCTAssertFalse(block.isAsking || block.isStopping, what)
                continue
            }
            let back = await comes(one)
            XCTAssertTrue(back, "\(what) back \(r.shown(id))")
            XCTAssertTrue(r.commands.forward(id), what)
            let forward = await comes(one + part)
            XCTAssertTrue(forward, "\(what) forward \(r.shown(id))")
            XCTAssertFalse(block.isAsking || block.isStopping, what)
        } }
    }

    /// The page asks for a fragment of itself while the app's load is asked for. On an internet page that is a load, it commits,
    /// and the page has an address then.
    func testAPageThatTakesTheAppsLoadWithAFragmentHasItsAddress() async throws {
        var won = 0
        for stops in [false, true] { for round in 0..<8 {
            let r = try rig(), id = try await r.opens(Self.internet + "/one", "person"), block = try XCTUnwrap(r.block(id)), what = "\(stops) \(round)"
            let never = try XCTUnwrap(URL(string: "http://other.example.test/never"))
            let going = Task { await block.load(never, within: .seconds(15)) }
            while !block.isAsking { await Task.yield() }
            block.view.evaluateJavaScript("location.hash='x';1") { _, _ in }
            if stops { block.stop() }
            let came = await until(.seconds(stops ? 1 : 3)) { r.far.saw("/one") > 1 && !block.view.isLoading || r.far.saw("/never") > 0 }
            await settle()
            if r.far.saw("/one") > 1 { won += 1 }
            XCTAssertTrue(came || stops, what)
            XCTAssertFalse(block.hasPage && block.address.isEmpty, "\(what): a page without its address")
            if stops {
                XCTAssertFalse(block.isAsking || block.isStopping || block.view.isLoading, "\(what): asking \(block.isAsking), stopping \(block.isStopping)")
            }
            block.stop()
            _ = await going.value
        } }
        XCTAssertGreaterThan(won, 0, "the page never came first, so this shows nothing")
    }
}
