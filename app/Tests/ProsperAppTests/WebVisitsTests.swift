import AppKit
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class VisitHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class VisitRig {
    let blocks: WebBlocks, host = VisitHost(), commands: WebBlockCommands, registry: ControlRegistry, server: WebTestServer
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

    func block() throws -> WebBlock { try XCTUnwrap(blocks.blocks[id]) }
    func visits() throws -> WebVisits { try XCTUnwrap(block().visits) }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        let args = id == "w-none" ? args : args.merging(["block": id]) { given, _ in given }
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any]))
    }

    /// In a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try block().view
        window.contentView?.addSubview(view)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
    }

    /// A button of the person that the page itself never gets; then they give the page back, so the agent may go on.
    func personPresses() throws {
        let view = try block().view
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: view.convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        view.input.noted(event)
        XCTAssertTrue(commands.giveBack(id))
    }

    /// name=value of every cookie of the store.
    func cookies() async throws -> Set<String> {
        Set(await (try block()).view.configuration.websiteDataStore.httpCookieStore.allCookies().map { "\($0.name)=\($0.value)" })
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
}

/// #3267. Every name leads to the row's own server, and nothing is looked up. `B` and `beside` are two hosts of one site.
@MainActor final class WebVisitsTests: WebBlockTestCase {
    private static let home = internet, third = "http://www.third.test"
    private static let B = "http://acme.okta-emea.com", beside = "http://other.okta-emea.com", spared = "http://acme.b2clogin.com"
    /// Of the site of `B` and no sign-in page; and a host that is one at some of its paths only.
    private static let ownSite = "http://okta-emea.com", login = "http://console.anthropic.com"

    /// Each path is a page; `c` has the cookies it sets, apart by "|", and `to` where it redirects.
    private func rig() throws -> VisitRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let server = try server { r, done in
            if r.path == "/never" { return }
            if r.path == "/loop" { return done(.init(status: "302 Found", headers: ["Location: /loop"])) }
            let set = r.query("c").split(separator: "|").map { "Set-Cookie: \($0)" }, to = r.query("to")
            if !to.isEmpty { return done(.init(status: "302 Found", headers: set + ["Location: \(to)"])) }
            done(.init(type: "text/html", body: "<!doctype html><title>\(r.path)</title><p>page", headers: set))
        }
        let r = VisitRig(blocks: blocks(server.proxy), server: server)
        addTeardownBlock { @MainActor in
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        return r
    }

    private static func address(_ host: String, _ path: String, set: [String] = [], to: String? = nil) -> String {
        func coded(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        let parts = [set.isEmpty ? nil : "c=" + coded(set.joined(separator: "|")), to.map { "to=" + coded($0) }].compactMap(\.self)
        return host + path + (parts.isEmpty ? "" : (path.contains("?") ? "&" : "?") + parts.joined(separator: "&"))
    }

    private func opens(_ r: VisitRig, _ address: String, line: UInt = #line) async throws {
        let reply = try await r.send("web.open", ["url": address])
        guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { return XCTFail("\(reply)", line: line) }
        r.id = id
        try r.show()
    }

    /// As a script of the page does it. `end`: the page it ends at, when another than `address`.
    private func moves(_ r: VisitRig, to address: String, end: String? = nil, line: UInt = #line) async throws {
        let block = try r.block()
        _ = await js(block.view, "location.href='\(address)',1")
        await arrives(block, end ?? address, line: line)
    }

    private func arrives(_ block: WebBlock, _ address: String, line: UInt = #line) async {
        let isThere = await until { !block.view.isLoading && block.shown?.absoluteString == address }
        XCTAssertTrue(isThere, "\(address) did not come: \(block.shown?.absoluteString ?? "nothing")", line: line)
    }

    /// The visit is over and nothing runs any more.
    private func rests(_ r: VisitRig, line: UInt = #line) async throws {
        let visits = try r.visits(), isOver = await until { !visits.isOn && visits.clearing == nil }
        XCTAssertTrue(isOver, "on \(visits.isOn), clearing \(visits.clearing != nil)", line: line)
    }

    private func assertCookies(_ r: VisitRig, _ wanted: Set<String>, _ note: String = "", line: UInt = #line) async throws {
        let have = try await r.cookies()
        XCTAssertEqual(have, wanted, note, line: line)
    }

    /// The Cookie line of the newest request for `path`.
    private func sent(_ r: VisitRig, _ path: String) -> String {
        r.server.requests.last { $0.path == path }?.head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cookie:") } ?? ""
    }

    /// Home with a login of its own, then the sign-in page with a new one.
    private func atSignIn(_ r: VisitRig, press: Bool = true, line: UInt = #line) async throws {
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1; HttpOnly"]), line: line)
        _ = await js(try r.block().view, "localStorage.setItem('mine','1'),1")
        try await moves(r, to: Self.address(Self.B, "/in", set: ["in=1", "secret=1; HttpOnly"]), line: line)
        XCTAssertTrue(try r.visits().isOn, line: line)
        if press { try r.personPresses() }
    }

    // MARK: there and back

    func testTheSignInSiteForgetsAndTheFirstSiteDoesNot() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.B, "/before", set: ["old=1", "turns=1"]))
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1; HttpOnly"]))
        let view = try r.block().view
        _ = await js(view, "localStorage.setItem('mine','1'),1")
        try await moves(r, to: Self.address(Self.B, "/in", set: ["turns=2", "in=1", "secret=1; HttpOnly"]))
        _ = await js(view, "localStorage.setItem('theirs','1'),1")
        try r.personPresses()
        try await assertCookies(r, ["old=1", "turns=2", "in=1", "secret=1", "mine=1"])
        try await moves(r, to: Self.address(Self.home, "/back", set: ["login=1; HttpOnly"]))
        try await rests(r)
        try await assertCookies(r, ["old=1", "mine=1", "login=1"])

        let again = try await r.send("web.reload")
        XCTAssertEqual(again["state"], .string("loaded"), "\(again)")
        XCTAssertTrue(sent(r, "/back").contains("mine=1") && sent(r, "/back").contains("login=1"), sent(r, "/back"))
        let mine = await js(view, "localStorage.getItem('mine')")
        XCTAssertEqual(mine, "1")
        try await opens(r, Self.B + "/later")
        XCTAssertEqual(sent(r, "/later"), "Cookie: old=1")
        let theirs = await js(view, "localStorage.getItem('theirs')")
        XCTAssertEqual(theirs, "null")
    }

    /// As most sites do it: a link or a form to the site itself, which redirects.
    func testTheFirstSiteRedirectsThere() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
        let block = try r.block(), there = Self.address(Self.B, "/in", set: ["in=1"]), way = Self.address(Self.home, "/auth", to: there)
        for form in [false, true] {
            if form {
                _ = await js(block.view, "(f=>{f.method='post';f.action='\(way)';document.body.append(f);f.submit()})(document.createElement('form')),1")
                await arrives(block, there)
            } else {
                try await moves(r, to: way, end: there)
            }
            XCTAssertTrue(try r.visits().isOn, "form \(form)")
            try r.personPresses()
            try await moves(r, to: Self.home + "/back")
            try await rests(r)
            try await assertCookies(r, ["mine=1"], "form \(form)")
        }
    }

    /// An address the person opened begins nothing, whatever page was there, and a stop forgets it.
    func testAnOpenedSignInPageBeginsNothing() async throws {
        let r = try rig()
        try await opens(r, Self.home + "/home")
        for (address, isOn) in [(Self.address(Self.B, "/first", to: Self.beside + "/in"), false), (Self.home + "/home", false)] {
            let answer = await r.commands.go(r.id, to: address)
            XCTAssertEqual(answer, .loaded(r.id))
            XCTAssertEqual(try r.visits().isOn, isOn, address)
        }
        let go = Task { @MainActor in await r.commands.go(r.id, to: Self.B + "/never") }
        let asked = await until { r.server.saw("/never") > 0 }
        XCTAssertTrue(asked)
        r.commands.stop(r.id)
        _ = await go.value
        XCTAssertFalse(try r.visits().isOn)
        try await moves(r, to: Self.B + "/in")
        XCTAssertTrue(try r.visits().isOn)
    }

    func testWithoutAPressNothingGoes() async throws {
        let r = try rig()
        try await atSignIn(r, press: false)
        try await moves(r, to: Self.home + "/back")
        try r.personPresses()   // on the first site: no sign-in
        try await rests(r)
        try await assertCookies(r, ["mine=1", "in=1", "secret=1"])
    }

    /// WebKit names what both stored by their site. The first step is a link that wants a window. A new cookie of a host beside the first one stays.
    func testTwoHostsOfTheSiteAndOneBesideTheFirst() async throws {
        let r = try rig()
        try await opens(r, Self.home + "/home")
        let block = try r.block(), view = block.view
        _ = await js(view, "(a=>{a.href='\(Self.B)/in';a.target='_blank';document.body.append(a);a.click()})(document.createElement('a')),1")
        await arrives(block, Self.B + "/in")
        _ = await js(view, "localStorage.setItem('one','1'),1")
        try r.personPresses()
        try await moves(r, to: Self.address(Self.beside, "/two", set: ["two=1"]))
        _ = await js(view, "localStorage.setItem('two','1'),1")
        let auth = Self.address("http://auth.example.test", "/auth", set: ["auth=1"], to: Self.home + "/back")
        try await moves(r, to: auth, end: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["auth=1"])
        for host in [Self.B, Self.beside] {
            try await opens(r, host + "/later")
            let left = await js(view, "localStorage.length")
            XCTAssertEqual(left, "0", host)
        }
    }

    /// It begins with a redirect of an open. The product's own sign-in is on the way twice, and its site is left alone.
    func testAChainIsOneVisitAndASparedSiteStays() async throws {
        let r = try rig(), inner = Self.address(Self.spared, "/start", set: ["product=1"], to: Self.B + "/in")
        let visited = WebBox(0), first = Self.address(Self.home, "/go", to: inner)
        let reply = try await r.send("web.open", ["url": Self.home + "/home"])
        guard case .string(let id)? = reply["block"] else { return XCTFail("\(reply)") }
        r.id = id
        try r.show()
        let visits = try r.visits(), notes = visits.notes
        visits.notes = { visited.value += 1; return await notes($0) }
        try await opens(r, first)
        XCTAssertEqual(try r.block().address, Self.B)
        try await moves(r, to: Self.address(Self.B, "/done", set: ["in=1"]))
        try r.personPresses()
        try await moves(r, to: Self.address(Self.spared, "/callback", set: ["session=1"]))
        XCTAssertTrue(visits.isOn && visits.isUsed, "a sign-in page of the visit does not end it")
        try await moves(r, to: Self.address(Self.home, "/back", set: ["mine=1"]))
        try await rests(r)
        XCTAssertEqual(visited.value, 1)
        try await assertCookies(r, ["product=1", "session=1", "mine=1"])
    }

    func testAThirdSiteAtTheEnd() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1; HttpOnly"]))
        // A move that fails is no step on the way.
        let view = try r.block().view
        _ = await js(view, "location.href='\(Self.third)/loop',1")
        let failed = await until { r.server.saw("/loop") > 1 && !view.isLoading }
        XCTAssertTrue(failed)
        try await moves(r, to: Self.address(Self.B, "/in", set: ["in=1"]))
        try r.personPresses()
        let third = Self.address(Self.third, "/third", set: ["third=1"])
        try await moves(r, to: Self.address(Self.home, "/through", set: ["login=1"], to: third), end: third)
        try await rests(r)
        try await assertCookies(r, ["mine=1", "login=1", "third=1"])
    }

    /// The person's Back ends the visit too, and Forward begins another one, which notes again.
    func testBackAndForward() async throws {
        let r = try rig()
        try await atSignIn(r)
        let block = try r.block(), there = try XCTUnwrap(block.shown?.absoluteString), old = Self.address(Self.home, "/home", set: ["mine=1; HttpOnly"])
        XCTAssertTrue(r.commands.back(r.id))
        await arrives(block, old)
        try await rests(r)
        try await assertCookies(r, ["mine=1"])
        XCTAssertTrue(r.commands.forward(r.id))
        await arrives(block, there)
        XCTAssertEqual(r.server.saw("/in"), 2, "loaded again")
        XCTAssertFalse(sent(r, "/in").contains("in=1"), "signed out")
        XCTAssertTrue(try r.visits().isOn)
        try r.personPresses()
        let agents = try await r.send("web.reload")
        XCTAssertEqual(agents["state"], .string("loaded"), "\(agents)")
        let reloaded = await r.commands.reload(r.id)
        XCTAssertEqual(reloaded, .over)
        r.commands.stop(r.id)
        await arrives(block, there)
        XCTAssertTrue(try r.visits().isUsed, "the reloads and a stop leave the visit as it is")
        try await moves(r, to: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["mine=1"])
    }

    // MARK: who opens an address in the middle

    /// Each clearing waits until the box is false.
    private func holds(_ visits: WebVisits) -> WebBox<Bool> {
        let clears = visits.clears, isHeld = WebBox(true)
        visits.clears = { store, noted, keeping, sites in
            while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) }
            return await clears(store, noted, keeping, sites)
        }
        addTeardownBlock { @MainActor in isHeld.value = false }
        return isHeld
    }

    func testAnAgentsOpenWaitsForTheClearing() async throws {
        let r = try rig()
        try await atSignIn(r)
        let visits = try r.visits(), isHeld = holds(visits), open = Task { @MainActor in try await r.send("web.open", ["url": Self.beside + "/mail"]) }
        let isEarly = await until(.seconds(1)) { r.server.saw("/mail") > 0 }
        XCTAssertFalse(isEarly)
        XCTAssertNotNil(visits.clearing)
        isHeld.value = false
        let reply = try await open.value
        XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)")
        XCTAssertEqual(sent(r, "/mail"), "")
        try await assertCookies(r, ["mine=1"])
        try await opens(r, Self.B + "/mail2")
        XCTAssertEqual(sent(r, "/mail2"), "")
    }

    func testABlockClosedWhileAnAgentsOpenWaitsStaysClosed() async throws {
        let r = try rig()
        try await atSignIn(r)
        let visits = try r.visits(), isHeld = holds(visits), open = Task { @MainActor in try await r.send("web.open", ["url": Self.beside + "/mail"]) }
        let waits = await until { visits.clearing != nil }
        XCTAssertTrue(waits)
        r.blocks.close(r.id)   // as the app does when the person closes the pane
        isHeld.value = false
        let reply = try await open.value
        XCTAssertEqual(reply.code, "gone", "\(reply)")
        XCTAssertTrue(r.blocks.ids.isEmpty)
        XCTAssertEqual(r.server.saw("/mail"), 0)
    }

    func testThePersonsOwnOpenKeepsTheLogin() async throws {
        let r = try rig()
        try await atSignIn(r)
        let answer = await r.commands.go(r.id, to: Self.beside + "/mail")
        XCTAssertEqual(answer, .loaded(r.id))
        XCTAssertFalse(try r.visits().isOn)
        try await moves(r, to: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["mine=1", "in=1", "secret=1"])
    }

    // MARK: an agent opens the sign-in page itself (#3629)

    /// Also by a redirect within its own site, and when there is no block yet.
    func testASignInPageAnAgentOpenedForgetsToo() async throws {
        let r = try rig(), inside = Self.address(Self.B, "/in", set: ["in=1", "secret=1; HttpOnly"])
        for (isFirst, address) in [(true, inside), (false, inside), (true, Self.address(Self.ownSite, "/go", to: inside))] {
            let note = "first \(isFirst) \(address)"
            r.blocks.closeAll()
            r.id = "w-none"
            if !isFirst { try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"])) }
            try await opens(r, address)
            XCTAssertTrue(try r.visits().isOn, note)
            try r.personPresses()
            try await moves(r, to: Self.address(Self.third, "/back", set: ["login=1"]))
            try await rests(r)
            try await assertCookies(r, isFirst ? ["login=1"] : ["mine=1", "login=1"], note)
            try await opens(r, Self.beside + "/mail")
            XCTAssertEqual(sent(r, "/mail"), "", note)
        }
    }

    /// The person signed in and the page stayed: the agent opens another one of that site.
    func testTheAgentsNextOpenForgetsWhatTheOneBeforeLeft() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.B, "/in", set: ["in=1"]))
        try r.personPresses()
        try await opens(r, Self.beside + "/mail")
        try await assertCookies(r, [])
    }

    /// The agent goes on at the site it opened the sign-in of. What was asked on the way there goes.
    func testASignInToTheSiteItselfStays() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.B, "/in", set: ["in=1; HttpOnly"]))
        try r.personPresses()
        try await moves(r, to: Self.address(Self.login, "/oauth/x", set: ["middle=1"]))
        try await moves(r, to: Self.address(Self.ownSite, "/board", set: ["login=1"]))
        try await rests(r)
        try await assertCookies(r, ["in=1", "login=1"])
        try await opens(r, Self.ownSite + "/more")
        XCTAssertEqual(sent(r, "/more"), "Cookie: login=1")
    }

    /// Its script shows the page behind the sign-in, and nothing was loaded.
    func testASignInPageThatTurnsIntoItsSiteStays() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.login, "/oauth/x", set: ["in=1; HttpOnly; Path=/"]))
        try r.personPresses()
        _ = await js(try r.block().view, "history.pushState(null, '', '/board'),1")
        try await opens(r, Self.login + "/more")
        XCTAssertEqual(sent(r, "/more"), "Cookie: in=1")
    }

    /// An older page can come while the load of an agent has not started.
    func testAnAgentsLoadIsKnownUntilItsPageComes() throws {
        let page = try XCTUnwrap(URL(string: Self.B + "/in")), store = WKWebsiteDataStore.nonPersistent()
        for (end, isOn) in [("nothing", true), ("an older page", true), ("its page", false), ("a stop", false), ("the person", false)] {
            let visits = WebVisits(store)
            visits.opens(page, isAgents: true)
            switch end {
            case "an older page": visits.comes(page, isEarly: true)
            case "its page": visits.comes(page)
            case "a stop": visits.moveEnds()
            case "the person": visits.opens(page, isAgents: false)
            default: break
            }
            visits.goes(from: page, to: page, inHistory: false)
            XCTAssertEqual(visits.isOn, isOn, end)
        }
    }

    /// The company's own page is on no list and ends the first visit. In the second one the person presses nothing.
    func testACompanysOwnPageInTheMiddle() async throws {
        let r = try rig()
        try await atSignIn(r)
        try await moves(r, to: Self.address(Self.third, "/company", set: ["company=1"]))
        try await rests(r)
        try await moves(r, to: Self.address(Self.B, "/done", set: ["in=2"]))
        try await moves(r, to: Self.address(Self.home, "/back", set: ["login=1"]))
        try await rests(r)
        try await assertCookies(r, ["mine=1", "company=1", "login=1"])
    }

    // MARK: one sign-in service, many products (#3629)

    /// Home, the sign-in of product `a`, and back.
    private func signedIn(_ r: VisitRig, at host: String = spared, line: UInt = #line) async throws {
        r.blocks.closeAll()
        r.id = "w-none"
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]), line: line)
        try await signsIn(r, at: host, line: line)
    }

    private func signsIn(_ r: VisitRig, at host: String, _ session: String = "session=1", line: UInt = #line) async throws {
        try await moves(r, to: Self.address(host, "/authorize?client_id=a", set: [session + "; HttpOnly"]), line: line)
        try r.personPresses()
        try await moves(r, to: host + "/login/callback?code=1", line: line)
        try await moves(r, to: Self.home + "/back", line: line)
        try await rests(r, line: line)
    }

    private static func form(_ address: String) -> String {
        "(f=>{f.method='post';f.action='\(address)';f.innerHTML='<input name=a value=1>';document.body.append(f);f.submit()})(document.createElement('form')),1"
    }

    func testTheSameProductIsStillSignedIn() async throws {
        let r = try rig()
        try await signedIn(r)
        for path in ["/authorize?client_id=a&again=1", "/u/login?state=1", "/authorize?CLIENT%5Fid=%61&client_id=a"] {
            try await moves(r, to: Self.spared + path)
            XCTAssertEqual(sent(r, String(path.prefix { $0 != "?" })), "Cookie: session=1", path)
        }
        try await opens(r, Self.spared + "/opened?client_id=a")
        XCTAssertEqual(sent(r, "/opened"), "Cookie: session=1")
    }

    func testAnotherProductAsksAgainWhateverGoesThere() async throws {
        let r = try rig(), there = Self.spared + "/other?client_id=b", link = "(a=>{a.href='\(there)';document.body.append(a);a.click()})(document.createElement('a')),1"
        for way in ["open", "redirect", "script", "link", "form"] {
            try await signedIn(r)
            try await assertCookies(r, ["mine=1", "session=1"], way)
            let block = try r.block()
            switch way {
            case "open": try await opens(r, there)
            case "redirect": try await opens(r, Self.address(Self.home, "/go", to: there))
            case "script": try await moves(r, to: there)
            default: _ = await js(block.view, way == "link" ? link : Self.form(there))
            }
            await arrives(block, there)
            XCTAssertEqual(sent(r, "/other"), "", way)
            try await assertCookies(r, ["mine=1"], way)
            if way == "form" {
                let request = r.server.requests.last { $0.path == "/other" }
                XCTAssertEqual(request?.method, "POST")
                XCTAssertEqual(request?.body, "a=1", "the wait keeps what the form sends")
            }
        }
    }

    func testBackToAnotherProductAsksAgain() async throws {
        let r = try rig(), there = Self.spared + "/other?client_id=b"
        try await opens(r, there)
        try await moves(r, to: Self.address(Self.spared, "/authorize?client_id=a", set: ["session=1"]))
        try r.personPresses()
        let visits = try r.visits(), forgets = visits.forgets, block = try r.block(), here = block.shown
        visits.forgets = { _, _ in false }
        XCTAssertTrue(r.commands.back(r.id))
        let isBlocked = await until { block.blockedHost == "acme.b2clogin.com" }
        XCTAssertTrue(isBlocked)
        XCTAssertEqual(block.shown, here)
        XCTAssertEqual(r.server.saw("/other"), 1)
        visits.forgets = forgets
        XCTAssertTrue(r.commands.back(r.id))
        await arrives(block, there)
        XCTAssertEqual(r.server.saw("/other"), 2, "loaded again")
        XCTAssertEqual(sent(r, "/other"), "")
        try await assertCookies(r, [])
        XCTAssertTrue(block.view.canGoForward && !block.view.canGoBack, "a step, not a new page")
    }

    /// It always counts as another product, so the step that is made again must pass: once, and only that one.
    func testBackToAnAddressThatNamesNoProduct() async throws {
        let r = try rig(), there = Self.spared + "/samlp/one?SAMLRequest=x"
        try await opens(r, there)
        let block = try r.block(), visits = try r.visits(), forgets = visits.forgets, removed = WebBox(0)
        visits.forgets = { removed.value += 1; return await forgets($0, $1) }
        for round in 1...2 {
            try await moves(r, to: Self.address(Self.spared, "/authorize?client_id=a", set: ["session=\(round)"]))
            try r.personPresses()
            XCTAssertEqual(removed.value, 2 * round - 1)
            XCTAssertTrue(r.commands.back(r.id))
            await arrives(block, there)
            XCTAssertEqual(r.server.saw("/samlp/one"), round + 1, "one more request")
            XCTAssertEqual(removed.value, 2 * round)
            XCTAssertEqual(sent(r, "/samlp/one"), "")
            try await assertCookies(r, [])
        }
    }

    /// A sign-in that was begun for one product is gone before the person signs in to another: nobody can end it with that login.
    func testASignInBegunForAnotherProductIsForgottenToo() async throws {
        let r = try rig(), a = "/a?client_id=a", b = "/b?client_id=b", saml = "/samlp/one?SAMLRequest=x"
        for (first, second) in [(b, a), (a, b), (saml, a), (a, saml)] {
            r.blocks.closeAll()
            r.id = "w-none"
            let note = "\(first), \(second)", path = String(second.prefix { $0 != "?" })
            try await opens(r, Self.address(Self.spared, first, set: ["begun=1; HttpOnly; Path=/"]))
            try await moves(r, to: Self.address(Self.spared, second, set: ["session=1; HttpOnly; Path=/"]))
            XCTAssertEqual(sent(r, path), "", note)
            try r.personPresses()
            try await moves(r, to: Self.spared + "/u/login?state=first")
            XCTAssertEqual(sent(r, "/u/login"), "Cookie: session=1", note)
        }
    }

    func testTheFirstTimeAtAServiceNothingIsRemoved() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.spared, "/plain", set: ["kept=1"]))
        try await moves(r, to: Self.spared + "/a?client_id=a")
        XCTAssertEqual(sent(r, "/a"), "Cookie: kept=1")
    }

    /// The person opens something else while the step waits.
    func testAStepThatWaitsGivesWay() async throws {
        let r = try rig(), isHeld = WebBox(true)
        addTeardownBlock { @MainActor in isHeld.value = false }
        try await opens(r, Self.spared + "/other?client_id=b")
        try await moves(r, to: Self.spared + "/authorize?client_id=a")
        try r.personPresses()
        let visits = try r.visits(), block = try r.block(), before = block.asked
        visits.forgets = { _, _ in
            while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) }
            return true
        }
        XCTAssertTrue(r.commands.back(r.id))
        let waits = await until { visits.clearing != nil }
        XCTAssertTrue(waits)
        let go = Task { @MainActor in await r.commands.go(r.id, to: Self.home + "/next") }
        let isNext = await until { block.asked != nil && block.asked !== before }
        XCTAssertTrue(isNext)
        isHeld.value = false
        let answer = await go.value
        XCTAssertEqual(answer, .loaded(r.id))
        let came = await until(.seconds(1)) { r.server.saw("/other") > 1 }
        XCTAssertFalse(came)
        XCTAssertEqual(block.shown?.absoluteString, Self.home + "/next")
    }

    /// Through another sign-in site, and through a company's own SAML page: what the service noted of the sign-in is still there.
    func testTheWayBackGoesOn() async throws {
        let r = try rig()
        for path in ["/login/callback?code=1", "/t/p/samlp/sso/assertionconsumer"] {
            try await signedIn(r)
            try await moves(r, to: Self.address(Self.spared, "/authorize?client_id=b", set: ["state=1"]))
            try await moves(r, to: Self.B + "/in")
            try await moves(r, to: Self.spared + path)
            XCTAssertEqual(sent(r, String(path.prefix { $0 != "?" })), "Cookie: state=1", path)
        }
    }

    func testTwoServicesInOneBlock() async throws {
        let r = try rig(), second = "http://second.b2clogin.com"
        try await signedIn(r)
        try await signsIn(r, at: second, "session=2")
        try await assertCookies(r, ["mine=1", "session=1", "session=2"])
        try await moves(r, to: Self.spared + "/other?client_id=b")
        XCTAssertEqual(sent(r, "/other"), "")
        try await moves(r, to: second + "/same?client_id=a")
        XCTAssertEqual(sent(r, "/same"), "Cookie: session=2")
    }

    func testWhatCannotBeRemovedKeepsTheOtherProductAway() async throws {
        let r = try rig(), there = Self.spared + "/other?client_id=product-b"
        try await signedIn(r)
        let visits = try r.visits(), forgets = visits.forgets, block = try r.block(), tries = WebBox(0)
        visits.forgets = { _, _ in tries.value += 1; return false }
        for (n, script) in ["location.href='\(there)',1", Self.form(there)].enumerated() {
            _ = await js(block.view, script)
            let isBlocked = await until { tries.value == n + 1 && visits.clearing == nil && block.blockedHost == "acme.b2clogin.com" && !block.view.isLoading }
            XCTAssertTrue(isBlocked, script)
            XCTAssertEqual(block.shown?.absoluteString, Self.home + "/back")
        }
        XCTAssertEqual(tries.value, 2)
        let reply = try await r.send("web.open", ["url": there])
        XCTAssertEqual(reply["reason"], .string("blocked acme.b2clogin.com"), "\(reply)")
        XCTAssertFalse("\(reply)".contains("product-b"))
        XCTAssertEqual(r.server.saw("/other"), 0)

        try await signedIn(r)
        let next = try r.visits(), isDone = WebBox(false)
        next.forgets = { store, host in isDone.value ? await forgets(store, host) : false }
        _ = await js(try r.block().view, "location.href='\(there)',1")
        let isBlocked = await until { (try? r.block().blockedHost) == "acme.b2clogin.com" }
        XCTAssertTrue(isBlocked)
        isDone.value = true
        try await moves(r, to: Self.spared + "/first?client_id=a")
        XCTAssertEqual(sent(r, "/first"), "", "after a removal that failed nothing counts as the same")
    }

    /// The person opens something else while it is being removed, and then it fails: that is no answer to their load.
    func testAFailedRemovalAnswersItsOwnLoadOnly() async throws {
        let r = try rig()
        try await signedIn(r)
        let visits = try r.visits(), isHeld = WebBox(true)
        visits.forgets = { _, _ in
            while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) }
            return false
        }
        addTeardownBlock { @MainActor in isHeld.value = false }
        let open = Task { @MainActor in try await r.send("web.open", ["url": Self.spared + "/other?client_id=b"]) }
        let waits = await until { visits.clearing != nil }
        XCTAssertTrue(waits)
        let block = try r.block(), before = block.asked, isAnswered = WebBox(false)
        let go = Task { @MainActor in
            _ = await r.commands.go(r.id, to: Self.home + "/never")
            isAnswered.value = true
        }
        let isNext = await until { block.asked != nil && block.asked !== before }
        XCTAssertTrue(isNext)
        isHeld.value = false
        let asked = await until { visits.clearing == nil && r.server.saw("/never") > 0 }
        XCTAssertTrue(asked)
        _ = try await open.value
        let isEarly = await until(.seconds(1)) { isAnswered.value }
        XCTAssertFalse(isEarly)
        r.commands.stop(r.id)
        await go.value
        XCTAssertEqual(r.server.saw("/other"), 0)
    }

    func testOneRemovalAfterAnother() async throws {
        let store = WKWebsiteDataStore.nonPersistent(), visits = WebVisits(store), isHeld = WebBox(true), cleared = WebBox(0), isLet = WebBox(0)
        addTeardownBlock { @MainActor in isHeld.value = false }
        let home = URL(string: Self.home), a = URL(string: Self.spared + "/?client_id=a"), b = URL(string: Self.spared + "/?client_id=b")
        visits.personSignsIn()
        visits.goes(from: home, to: a, inHistory: false)
        visits.lets(a) { isLet.value += 1 }
        let first = await until { isLet.value == 1 && visits.clearing == nil }
        XCTAssertTrue(first)
        visits.forgets = { _, _ in
            while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) }
            return true
        }
        visits.clears = { _, _, _, _ in
            XCTAssertFalse(isHeld.value, "two at once")
            cleared.value += 1
            return []
        }
        visits.lets(b) { isLet.value += 1 }
        let waits = await until { visits.clearing != nil }
        XCTAssertTrue(waits)
        visits.ends()
        isHeld.value = false
        let isOver = await until { visits.clearing == nil && isLet.value == 2 }
        XCTAssertTrue(isOver)
        XCTAssertEqual(cleared.value, 1)
        withExtendedLifetime(store) {}
    }

    /// The oldest is dropped, and then counts as another product, also before anybody signed in.
    func testSixteenServicesAreRemembered() async throws {
        let store = WKWebsiteDataStore.nonPersistent(), visits = WebVisits(store), asked: WebBox<[String]> = WebBox([]), isLet = WebBox(0)
        visits.forgets = { asked.value.append($1); return true }
        func lets(_ n: Int) { visits.lets(URL(string: "http://h\(n).auth0.com/?client_id=a")) { isLet.value += 1 } }
        for n in 0...WebVisits.mostProducts { lets(n) }
        XCTAssertEqual(visits.rememberedProducts, 16)
        for n in [1, 16, 0] { lets(n) }
        let isFirst = await until { isLet.value == 20 }
        XCTAssertTrue(isFirst)
        XCTAssertEqual(asked.value, ["h0.auth0.com"])
        visits.personSignsIn()
        for n in [1, 0, 2] { lets(n) }
        let isOver = await until { isLet.value == 23 }
        XCTAssertTrue(isOver)
        XCTAssertEqual(asked.value, ["h0.auth0.com", "h2.auth0.com"])
        withExtendedLifetime(store) {}
    }

    // MARK: while it clears

    func testThePageGoesThereAgainWhileItClears() async throws {
        let r = try rig()
        try await atSignIn(r)
        let visits = try r.visits(), isHeld = holds(visits)
        try await moves(r, to: Self.home + "/back")
        XCTAssertNotNil(visits.clearing)
        for (name, args) in [("web.snapshot", [:]), ("web.type", ["key": "tab"]), ("web.open", ["url": Self.B + "/mail"])] as [(String, [String: Any])] {
            let reply = try await r.send(name, args)
            XCTAssertEqual(reply.code, "busy", "\(name) \(reply)")
        }
        let isLet = WebBox(false)
        visits.lets { isLet.value = true }   // any page, before there is another visit
        _ = await js(try r.block().view, "location.href='\(Self.address(Self.B, "/again", set: ["in=2"]))',1")
        let isEarly = await until(.seconds(1)) { r.server.saw("/again") > 0 || r.server.saw("/mail") > 0 }
        XCTAssertFalse(isEarly || isLet.value, "it came with the login")
        isHeld.value = false
        await arrives(try r.block(), Self.address(Self.B, "/again", set: ["in=2"]))
        XCTAssertEqual(sent(r, "/again"), "")
        XCTAssertTrue(visits.isOn, "a visit of its own")
        try r.personPresses()
        try await moves(r, to: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["mine=1"])
    }

    func testWhatCannotBeRemovedIsTriedTwiceAndThenShutToAgents() async throws {
        let r = try rig()
        for (fails, isShut) in [(1, false), (2, true)] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await atSignIn(r)
            let visits = try r.visits(), clears = visits.clears, tries = WebBox(0)
            visits.clears = { store, noted, keeping, sites in
                tries.value += 1
                return tries.value <= fails ? ["okta-emea.com"] : await clears(store, noted, keeping, sites)
            }
            try await moves(r, to: Self.home + "/back")
            try await rests(r)
            XCTAssertEqual(tries.value, 2)
            let asked = r.server.requests.count, reply = try await r.send("web.open", ["url": Self.beside + "/mail"])
            if isShut {
                XCTAssertEqual(reply, .failure("other.okta-emea.com is never for agents: ask the person to do it", code: "invalid"))
                XCTAssertEqual(r.server.requests.count, asked)
                let here = try await r.send("web.snapshot")
                XCTAssertEqual(here.ok, true, "the page that is there stays: \(here)")
                try await moves(r, to: Self.beside + "/mail")
                let there = try await r.send("web.snapshot")
                XCTAssertEqual(there.code, "invalid", "nor is it read when the page goes there: \(there)")
            } else {
                XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)")
            }
        }
    }

    // MARK: the end of the page

    func testAfterACrashTheNextOpenHasNothingOfIt() async throws {
        let r = try rig()
        try await atSignIn(r)
        let block = try r.block()
        XCTAssertTrue(WebEndedViews.endProcess(of: block.view))
        let crashed = await until { block.crashed }
        XCTAssertTrue(crashed)
        try await opens(r, Self.B + "/mail")
        XCTAssertEqual(sent(r, "/mail"), "")
        try await assertCookies(r, [])
    }

    func testABlockClosedWhileTheAnswerIsHeldAsksForNothing() async throws {
        let r = try rig()
        try await opens(r, Self.home + "/home")
        let visits = try r.visits(), view = try r.block().view, isHeld = WebBox(true), asks = WebBox(0), answers: WebBox<[Bool]> = WebBox([])
        visits.notes = { _ in
            asks.value += 1
            while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) }
            return WebCookieNote([])
        }
        _ = await js(view, "location.href='\(Self.B)/in',1")
        let holds = await until { asks.value == 1 }
        XCTAssertTrue(holds)
        visits.lets { answers.value.append(view.guardian.block == nil) }
        r.blocks.close(r.id)
        isHeld.value = false
        let isOver = await until { answers.value == [true] }
        XCTAssertTrue(isOver)
        let came = await until(.seconds(1)) { r.server.saw("/in") > 0 }
        XCTAssertFalse(came)
    }

    func testABlockOfASignInFromThePhoneHasNoVisits() async throws {
        let raw = WebSignInTarget.Raw(name: "t", start: "https://page.example.test/start", sites: ["page.example.test"], signin: ["acme.okta-emea.com"], parts: [], strict: false)
        let target = try WebSignInTarget(raw, for: "t")
        let start = WebSignInStart(session: "api", target: target, signIn: WebSignIn(hosts: target.asking, ends: .now + .seconds(600), asks: { $0.refuse() }, ended: { _, _ in }))
        let hosts = WebHostLists(start), list = await WebRules(storageRoot: tempDir("web-lists")).list(for: hosts)
        let block = WebBlock(hosts: hosts, rules: try XCTUnwrap(list), proxy: try server().proxy, port: nil)
        addTeardownBlock { @MainActor in block.close() }
        XCTAssertTrue(block.visits == nil)
    }

    // MARK: the pure part

    func testTheSiteOfAHost() {
        for (host, site) in [("accounts.google.com", "google.com"), ("google.com", "google.com"), (".Google.com", "google.com"), ("a.b.example.co.uk", "example.co.uk"), ("example.co.uk", "example.co.uk"),
                             ("shop.example.com.au", "example.com.au"), ("www.example.co.jp", "example.co.jp"), ("x.t.co", "t.co"), ("a.com.example.org", "example.org"), ("co.example.info", "example.info"),
                             ("localhost", "localhost"), ("127.0.0.1", "127.0.0.1"), ("10.0.0.1", "10.0.0.1"), ("::1", "::1"), ("www.example.com.", "example.com")] {
            XCTAssertEqual(WebSite.of(host), site, host)
        }
        XCTAssertNil(WebSite.of(URL(string: "about:blank")))
        XCTAssertEqual(WebSite.of(URL(string: "http://auth.example.test:8080/x")), "example.test")
    }

    func testACookieIsTheSameByAllFour() throws {
        func cookie(_ name: String = "n", _ value: String = "v-secret", _ domain: String = "a.test", _ path: String = "/") throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: path]))
        }
        let note = WebCookieNote([try cookie()])
        XCTAssertTrue(note.has(try cookie()))
        for other in [try cookie("m"), try cookie("n", "w"), try cookie("n", "v-secret", ".a.test"), try cookie("n", "v-secret", "a.test", "/x")] { XCTAssertFalse(note.has(other)) }
        var dumped = ""
        dump(note, to: &dumped)
        for text in ["\(note)", String(reflecting: note), dumped] { XCTAssertFalse(text.contains("secret") || text.contains("a.test"), text) }
    }

    func testWhatAnAddressAsksFor() {
        func asks(_ rest: String, _ host: String = "acme.auth0.com") -> WebAgentHosts.Asks? { WebAgentHosts.asks(URL(string: "https://\(host)\(rest)")) }
        for (rest, client) in [("/authorize?client_id=Ab", "Ab"), ("/a?x=1&CLIENT_ID=Ab", "Ab"), ("/a?client%5Fid=A%62", "Ab"), ("/a?client%255Fid=Ab", "Ab"), ("/a?client_id=a&client_id=a", "a"),
                               ("/a?client_id=a&client_id=b", nil), ("/a?client_id=a;client_id=b", nil), ("/a?client_id=", nil), ("/a?client_id", nil), ("/a?client_id=a&SAMLRequest=x", nil), ("/a?samlrequest=x", nil),
                               ("/samlp/one", nil), ("/SAMLP/one?client_id=a", nil), ("/%73amlp/one", nil), ("/samlp", nil), ("/wsfed", nil), ("/wsfed/one?client_id=a", nil), ("/t/p/samlp/sso/assertionconsumer?SAMLRequest=x", nil),
                               ("/t/p/samlp/sso/assertionconsumer/x", nil)] as [(String, String?)] {
            XCTAssertEqual(asks(rest), .init(host: "acme.auth0.com", client: client), rest)
        }
        for rest in ["/login/callback?code=1&state=2", "/u/login?state=client_id", "/authorize/resume?state=1", "/a?client=a", "/a#client_id=a", "/asamlp", "/t/p/samlp/sso/assertionconsumer", ""] { XCTAssertNil(asks(rest), rest) }
        for host in ["auth0.com", "manage.auth0.com", "acme.okta.com", "acme.auth0.com.example.test", "page.example.test"] { XCTAssertNil(asks("/?client_id=a", host), host) }
        XCTAssertEqual(asks("/?client_id=a", "Acme.EU.auth0.com.")?.host, "acme.eu.auth0.com")
        for host in ["acme.b2clogin.com", "acme.ciamlogin.com"] { XCTAssertEqual(asks("/?client_id=a", host)?.client, "a") }
        XCTAssertNil(WebAgentHosts.asks(nil))
    }

    func testTheSparedSites() {
        XCTAssertEqual(WebLeftovers.spared, ["auth0.com", "b2clogin.com", "ciamlogin.com"])
        XCTAssertFalse(WebLeftovers.spared.contains(WebSite.of("auth0.openai.com")))
    }
}
