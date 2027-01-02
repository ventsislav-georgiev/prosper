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
    func personPresses(gives: Bool = true) throws {
        let view = try block().view
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: view.convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        view.input.noted(event)
        if gives { XCTAssertTrue(commands.giveBack(id)) }
    }

    /// name=value of every cookie of the store.
    func cookies() async throws -> Set<String> {
        Set(await (try block()).view.configuration.websiteDataStore.httpCookieStore.allCookies().map { "\($0.name)=\($0.value)" })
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
            if r.path == "/never", r.method == "GET" { return }
            if r.path == "/file" { return done(.init(type: "application/octet-stream")) }
            if r.path == "/loop" { return done(.init(status: "302 Found", headers: ["Location: /loop"])) }
            if r.path == "/once", r.head.contains("been=1") { return done(.init(status: "302 Found", headers: ["Location: \(r.query("then"))"])) }   // #3693: the second time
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

    /// The visit is over and nothing runs any more. `stays`: it goes on after a stop (#3685).
    private func rests(_ r: VisitRig, stays: Bool = false, line: UInt = #line) async throws {
        let visits = try r.visits(), isOver = await until { visits.isOn == stays && visits.isBlind == stays && visits.clearing == nil }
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
        XCTAssertTrue(visits.isOn && visits.isUsed && !visits.isOutside, "a sign-in page of the visit does not end it, and is no third site")
        try await moves(r, to: Self.address(Self.home, "/back", set: ["mine=1"]))
        try await rests(r)
        XCTAssertEqual(visited.value, 1)
        try await assertCookies(r, ["product=1", "session=1", "mine=1"])
    }

    /// It can be a page in the middle too, so the visit goes on until an agent opens something.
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
        XCTAssertTrue(try r.visits().isOutside)
        try await assertCookies(r, ["mine=1", "in=1", "login=1", "third=1"])
        try await opens(r, Self.home + "/more")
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

    // MARK: a third site in the middle (#3675)

    /// `names`: what the sign-in page is asked for. Its cookie is for the whole site.
    private func atThird(_ r: VisitRig, _ names: String = "state=1", press: Bool = true, line: UInt = #line) async throws {
        r.blocks.closeAll()
        r.id = "w-none"
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]), line: line)
        try await moves(r, to: Self.address(Self.B, "/authorize?" + names, set: ["in=1; HttpOnly; Domain=okta-emea.com"]), line: line)
        if press { try r.personPresses() }
        try await moves(r, to: Self.address(Self.third, "/company", set: ["company=1"]), line: line)
        XCTAssertTrue(try r.visits().isOn, line: line)
        try await assertCookies(r, ["mine=1", "in=1", "company=1"], line: line)
    }

    /// The company's own page is on no list. The service wants its own cookie at the way back. In the second visit the person presses nothing.
    func testACompanysOwnPageInTheMiddle() async throws {
        let r = try rig()
        try await atThird(r)
        let visits = try r.visits(), block = try r.block()
        for (name, args) in [("web.snapshot", [:]), ("web.wait", ["text": "page", "timeout": 1]), ("web.console", [:]), ("web.reload", [:])] as [(String, [String: Any])] {
            let reply = try await r.send(name, args)
            XCTAssertEqual(reply.ok, true, "\(name) \(reply)")
            XCTAssertTrue(visits.isOutside && visits.clearing == nil, name)
        }
        try await assertCookies(r, ["mine=1", "in=1", "company=1"], "looking changes nothing")
        let wayBack = Self.address(Self.B, "/resume?SAMLResponse=x", set: ["in=2; Domain=okta-emea.com"])
        _ = await js(block.view, Self.form(wayBack))
        await arrives(block, wayBack)
        XCTAssertEqual(sent(r, "/resume"), "Cookie: in=1")
        XCTAssertFalse(visits.isOutside)
        try await moves(r, to: Self.address(Self.home, "/back", set: ["login=1"]))
        try await rests(r)
        try await assertCookies(r, ["mine=1", "login=1"])
        try await moves(r, to: Self.address(Self.B, "/second", set: ["in=3"]))
        try await moves(r, to: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["mine=1", "login=1"])
    }

    func testAnAgentsActAtAThirdSiteClearsFirst() async throws {
        let r = try rig()
        for command in ["web.click", "web.steps"] {
            try await atThird(r)
            let block = try r.block(), visits = try r.visits(), isHeld = holds(visits)
            _ = await js(block.view, "document.body.innerHTML='<a href=\"\(Self.ownSite)/mail\" style=\"font-size:40px\">Mail</a>',1")
            func acts() async throws -> ControlReply {
                let ref = try await r.send("web.snapshot").ref("Mail")
                return try await r.send(command, command == "web.click" ? ["ref": ref] : ["steps": [["click": ref]]])
            }
            try r.personPresses(gives: false)
            let taken = try await r.send("web.click", ["ref": "s1:e1"])
            XCTAssertEqual(taken.code, "busy", "\(taken)")
            XCTAssertTrue(visits.isOutside && visits.clearing == nil, "what is refused clears nothing")
            XCTAssertTrue(r.commands.giveBack(r.id))
            block.view.input.now = { .now + .seconds(60) }

            let act = Task { @MainActor in try await acts() }
            let clears = await until { visits.clearing != nil }
            XCTAssertTrue(clears, command)
            let other = try await r.send("web.snapshot")
            XCTAssertEqual(other.code, "busy", "\(other)")
            XCTAssertEqual(r.server.saw("/mail"), command == "web.click" ? 0 : 1)
            isHeld.value = false
            let reply = try await act.value
            XCTAssertEqual(reply.ok, true, "\(reply)")
            await arrives(block, Self.ownSite + "/mail")
            XCTAssertEqual(sent(r, "/mail"), "", command)
            try await assertCookies(r, ["mine=1", "company=1"], command)
        }
    }

    /// It can be a page of the agent's that only waited.
    func testAThirdPageThatMovesItselfToTheService() async throws {
        let r = try rig(), mail = Self.ownSite + "/mail"
        for way in ["script", "form", "redirect", "reload", "first site"] {
            try await atThird(r)
            let block = try r.block()
            switch way {
            case "script": try await moves(r, to: mail)
            case "form": _ = await js(block.view, Self.form(mail))
            case "redirect": try await moves(r, to: Self.address(Self.third, "/go", to: mail), end: mail)
            case "reload":
                _ = await js(block.view, "history.pushState(null,'','\(Self.address("", "/go", to: mail))'),1")
                _ = try await r.send("web.reload")
            default: try await moves(r, to: Self.address(Self.home, "/go", to: mail), end: mail)
            }
            await arrives(block, mail)
            XCTAssertEqual(sent(r, "/mail"), "", way)
            XCTAssertEqual(r.server.requests.last { $0.path == "/mail" }?.body, way == "form" ? "a=1" : "", way)
            try await rests(r)
            try await assertCookies(r, ["mine=1", "company=1"], way)
        }
        // A third site was only on the way, before the person signed in. Then the service's own page asks.
        r.blocks.closeAll()
        r.id = "w-none"
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
        try await moves(r, to: Self.B + "/in")
        let there = Self.address(Self.B, "/again", set: ["in=1; Domain=okta-emea.com"])
        try await moves(r, to: Self.address(Self.third, "/go", to: there), end: there)
        try r.personPresses()
        XCTAssertFalse(try r.visits().isBlind)
        try await moves(r, to: mail)
        XCTAssertEqual(sent(r, "/mail"), "", "on the way")
        try await rests(r)
        try await assertCookies(r, ["mine=1"], "on the way")
    }

    /// Before a third site came the service's own pages have the login; a step back to one from there does not.
    func testBackFromAThirdSiteToTheService() async throws {
        let r = try rig(), own = Self.ownSite + "/own"
        try await opens(r, Self.home + "/home")
        try await moves(r, to: Self.address(Self.B, "/in", set: ["in=1; Domain=okta-emea.com"]))
        try r.personPresses()
        try await moves(r, to: own)
        XCTAssertEqual(sent(r, "/own"), "Cookie: in=1")
        try await moves(r, to: Self.third + "/company")
        XCTAssertTrue(r.commands.back(r.id))
        await arrives(try r.block(), own)
        XCTAssertEqual(r.server.saw("/own"), 2, "loaded again")
        XCTAssertEqual(sent(r, "/own"), "")
        try await assertCookies(r, [])
    }

    func testAThirdPageToTheServiceForAnotherProduct() async throws {
        let r = try rig(), a = "response_type=code&client_id=a"
        for (began, asks, passes) in [(a, a + "&prompt=none", true), (a, "response_type=code&client_id=b", false), (a, a + "&client_id=b", false), (a, "code=1", true), (a, "user_code=AB-CD", false),
                                      ("SAMLRequest=x/1", "SAMLRequest=x/1&RelayState=2", true), ("SAMLRequest=x/1", "SAMLRequest=x/2", false), ("state=1", a, false)] {
            let note = "\(began), then \(asks)"
            try await atThird(r, began)
            try await moves(r, to: Self.address(Self.B, "/again?" + asks, set: ["in=2; Domain=okta-emea.com"]))
            XCTAssertEqual(sent(r, "/again"), passes ? "Cookie: in=1" : "", note)
            try await assertCookies(r, ["mine=1", "in=2", "company=1"], note)
            XCTAssertTrue(try r.visits().isUsed, note)
            try await moves(r, to: Self.address(passes ? Self.home : Self.third, "/back"))
            try await rests(r)
            try await assertCookies(r, passes ? ["mine=1"] : ["mine=1", "company=1"], "\(note): the new visit began at the third site")
        }
    }

    /// Or the other product would be open with that login, and its pages are for agents.
    func testWhatCannotBeRemovedKeepsAThirdPageAwayToo() async throws {
        let r = try rig()
        try await atThird(r, "response_type=code&client_id=a")
        let visits = try r.visits(), block = try r.block(), here = block.shown
        visits.clears = { _, _, _, _ in ["okta-emea.com"] }
        for path in ["/one", "/two"] {
            block.blocked(nil)
            _ = await js(block.view, "location.href='\(Self.B)\(path)?response_type=code&client_id=b',1")
            let isBlocked = await until { block.blockedHost == "acme.okta-emea.com" }
            XCTAssertTrue(isBlocked, path)
            XCTAssertEqual(r.server.saw(path), 0)
            XCTAssertEqual(block.shown, here)
        }
    }

    /// Of product `a`, which the service sends back to its own site.
    private static let asksA = "response_type=code&client_id=a&redirect_uri=http%3A%2F%2Fapp.product.test%2Fcb", other = "http://www.other.test"

    /// The page that is there stays, `host` was never asked, and the line says why.
    private func assertStopped(_ r: VisitRig, _ host: String, left: Set<String>, _ note: String, line: UInt = #line) async throws {
        let block = try r.block(), isBlocked = await until { block.blockedHost == host && !block.view.isLoading }
        XCTAssertTrue(isBlocked, "\(note): \(block.blockedHost ?? "nothing") blocked", line: line)
        try await rests(r, stays: true, line: line)
        XCTAssertEqual(r.server.saw("/x"), 0, note, line: line)
        XCTAssertEqual(r.commands.notice(of: r.id), .signIn, note, line: line)
        XCTAssertNotNil(block.shown, note, line: line)
        try await assertCookies(r, left, note, line: line)
    }

    /// It begins another product by a name only the service knows, and names the one the person signed in for.
    private static let names = "/o/saml2/initsso?spid=x&client_id=a&response_type=code"

    /// #3675, E1 to E3: an address that names no product can begin any, and so can one that names the right one. The way out tells, and nothing is
    /// asked for there. "its way back": the site its redirect_uri names, which is the word of whoever wrote the address.
    func testAnAddressThatNamesNoProductLeadsToNoOther() async throws {
        let r = try rig(), x = Self.other + "/x"
        for way in ["a form", "a path", "redirects", "from its page", "a form on", "another sign-in", "its way back", "the same product named"] {
            try await atThird(r, Self.asksA)
            let block = try r.block(), sso = Self.address(Self.B, "/o/saml2/initsso", to: x)
            switch way {
            case "its way back": _ = await js(block.view, "location.href='\(Self.address(Self.B, "/acs", to: "http://login.product.test/x"))',1")
            case "the same product named": _ = await js(block.view, "location.href='\(Self.address(Self.B, Self.names, to: x))',1")
            case "a form": _ = await js(block.view, Self.form(Self.address(Self.B, "/acs", to: x)))
            case "redirects": _ = await js(block.view, "location.href='\(Self.address(Self.third, "/go", to: Self.address(Self.B, "/one", to: sso)))',1")
            case "from its page", "a form on":
                try await moves(r, to: Self.B + "/o/saml2/initsso")
                XCTAssertTrue(try r.visits().isBlind, way)
                _ = await js(block.view, way == "a form on" ? Self.form(x) : "location.href='\(x)',1")
            case "another sign-in": _ = await js(block.view, "location.href='\(Self.address(Self.B, "/acs", to: Self.spared + "/x"))',1")
            default: _ = await js(block.view, "location.href='\(sso)',1")
            }
            let host = ["another sign-in": "acme.b2clogin.com", "its way back": "login.product.test"][way] ?? "www.other.test"
            try await assertStopped(r, host, left: ["from its page", "a form on"].contains(way) ? ["mine=1"] : ["mine=1", "company=1"], way)
        }
    }

    /// The product's own sign-in has no page: it sends the person to the service, and takes them back.
    func testASiteThatOnlyLeadsToTheServiceIsAWayBack() async throws {
        let r = try rig(), broker = "http://login.product.test"
        for isForm in [false, true] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
            let block = try r.block(), there = Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=1; Domain=okta-emea.com"])
            let begins = Self.address(broker, "/begin", to: there)
            try r.personPresses()   // #3704: they begin it, or the page they come back to waits for their Allow
            _ = await js(block.view, isForm ? Self.form(begins) : "location.href='\(begins)',1")
            await arrives(block, there)
            try r.personPresses()
            try await moves(r, to: Self.third + "/company")
            _ = await js(block.view, Self.form(Self.address(Self.B, "/acs", to: Self.address(broker, "/cb", to: Self.home + "/back"))))
            await arrives(block, Self.home + "/back")
            XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1", "form \(isForm)")
            XCTAssertEqual(r.commands.notice(of: r.id), nil, "form \(isForm)")
            try await opens(r, Self.home + "/more")
            try await rests(r)
            try await assertCookies(r, ["mine=1"], "form \(isForm)")
        }
    }

    /// What a move that brought no page said of the way back is nothing: the agent's page sends it to X, whose sign-in begins at the service, and
    /// then at once asks there for its own product. "the person's": they open X and then the agent's page, in a block where they signed in before.
    func testAMoveThatBroughtNoPageNamesNoWayBack() async throws {
        let r = try rig(), mine = Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=1; Domain=okta-emea.com"])
        let theirs = Self.address(Self.B, "/never?response_type=code&client_id=x", set: ["in=1; Domain=okta-emea.com"]), begins = Self.address(Self.other, "/login", to: theirs)
        for way in ["a link", "a form", "the same address", "the person's", "the person's, at the company's site"] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
            let block = try r.block(), seen = r.server.saw("/never")
            var opened: Task<Void, Never>?
            if way.hasPrefix("the person's") {
                try await moves(r, to: Self.B + "/before")
                try r.personPresses()
                try await moves(r, to: Self.home + "/home")
                try await rests(r)
                opened = Task { @MainActor in _ = await r.commands.go(r.id, to: begins) }
            } else { _ = await js(block.view, "location.href='\(begins)',1") }
            let isAsked = await until { r.server.saw("/never") > seen }
            XCTAssertTrue(isAsked && block.shown?.host() == URL(string: Self.home)?.host(), way)
            switch way {
            case "a link": try await moves(r, to: mine)
            case "a form", "the same address":
                _ = await js(block.view, Self.form(way == "a form" ? mine : theirs))
                await arrives(block, way == "a form" ? mine : theirs)
            default:
                let answer = await r.commands.go(r.id, to: (way == "the person's" ? "http://www.agents.test" : Self.third) + "/agents")
                XCTAssertEqual(answer, .loaded(r.id))
                await opened?.value
                try await moves(r, to: mine)
            }
            try r.personPresses()
            try await moves(r, to: Self.address(Self.third, "/company", set: ["company=1"]))
            if way == "the person's, at the company's site" {
                // The sign-in began at that site, so this page is its end: another product opens, and the login is gone before the service is asked.
                let y = Self.other + "/y"
                try await moves(r, to: Self.address(Self.B, "/o/saml2/initsso", to: y), end: y)
                XCTAssertEqual(sent(r, "/o/saml2/initsso"), "", way)
                try await assertCookies(r, ["mine=1", "company=1"], way)
                continue
            }
            _ = await js(block.view, "location.href='\(Self.address(Self.B, "/o/saml2/initsso", to: Self.other + "/x"))',1")
            try await assertStopped(r, "www.other.test", left: ["mine=1", "company=1"], way)
        }
    }

    /// X was there before anybody signed in, and then the agent's page asked for a sign-in of its own: X is no way back from that one. The agent's
    /// page can be at a third site, or a sign-in page at a service that many share, which the person went back to.
    func testWhatWasThereBeforeTheSignInIsNoWayBack() async throws {
        let r = try rig()
        for isShared in [false, true] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
            let block = try r.block(), theirs = Self.B + "/in?response_type=code&client_id=x"
            if isShared {
                let page = "http://evil.b2clogin.com/login", answer = await r.commands.go(r.id, to: page)
                XCTAssertEqual(answer, .loaded(r.id))
                try await moves(r, to: Self.address(Self.other, "/login", to: theirs), end: theirs)
                XCTAssertTrue(r.commands.back(r.id))
                await arrives(block, page)
            } else {
                try await moves(r, to: theirs)
                try await moves(r, to: Self.other + "/shown")
                try await moves(r, to: "http://www.agents.test/agents")   // not of the company's site, or the company's page is the end of the way
            }
            XCTAssertTrue(try r.visits().isOn && !r.visits().isUsed)
            try await moves(r, to: Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=1; Domain=okta-emea.com"]))
            try r.personPresses()
            try await moves(r, to: Self.address(Self.third, "/company", set: ["company=1"]))
            _ = await js(block.view, "location.href='\(Self.address(Self.B, "/o/saml2/initsso", to: Self.other + "/x"))',1")
            try await assertStopped(r, "www.other.test", left: ["mine=1", "company=1"], "shared \(isShared)")
        }
    }

    /// The guard is asked about a redirect as about any other move, and only the first goes on from the address before it.
    func testOnlyARedirectGoesOnFromTheAddressBefore() throws {
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        let agents = try url(Self.home + "/agents"), x = try url(Self.other + "/login"), service = try url(Self.B + "/authorize?" + Self.asksA)
        let company = try url(Self.third + "/company"), store = WKWebsiteDataStore.nonPersistent()
        for (way, starts, isPost, isThere, isWayBack) in [("a redirect", true, false, true, true), ("before its start", false, false, true, false),
                                                          ("another move", true, false, false, false), ("a form", true, true, true, false)] {
            let visits = WebVisits(store)
            visits.personSignsIn()
            visits.goes(from: agents, to: x, inHistory: false)
            if starts { visits.starts() }
            visits.goes(from: agents, to: service, inHistory: false, isPost: isPost, isThere: isThere)
            visits.comes(service)
            visits.goes(from: service, to: company, inHistory: false)
            visits.comes(company)
            visits.goes(from: company, to: service, inHistory: false)
            XCTAssertTrue(visits.isBlind, way)
            visits.starts()
            XCTAssertEqual(visits.goes(from: company, to: try url(Self.other + "/x"), inHistory: false, isThere: true), isWayBack, way)
        }
        let visits = WebVisits(store)
        visits.loads(service, from: agents)
        visits.comes(agents, isEarly: true)
        visits.goes(from: agents, to: service, inHistory: false)
        XCTAssertFalse(visits.isOn, "an older page came first, and it is still the address the app was asked for")
        visits.loads(try url(Self.B), from: agents)
        visits.goes(from: agents, to: try url(Self.B + "/"), inHistory: false, isThere: true)
        XCTAssertFalse(visits.isOn, "WebKit spells it in its own way")
    }

    /// E4: the real ways back. Then the mark is over, and the login still goes at the end.
    func testTheWaysBackFromAnAddressThatNamesNoProduct() async throws {
        let r = try rig()
        for (way, out) in [("first site", Self.home + "/back"), ("seen", Self.third + "/again")] {
            for isForm in [false, true] {
                let note = "\(way), form \(isForm)"
                try await atThird(r, Self.asksA)
                let block = try r.block(), acs = Self.address(Self.B, "/acs", to: out)
                _ = await js(block.view, isForm ? Self.form(acs) : "location.href='\(acs)',1")
                await arrives(block, out)
                XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1", note)
                XCTAssertFalse(try r.visits().isBlind, note)
                if way != "first site" {
                    XCTAssertTrue(try r.visits().isOutside, note)
                    try await moves(r, to: Self.home + "/back")
                }
                try await rests(r)
                try await assertCookies(r, ["mine=1"], note)
                XCTAssertTrue(r.commands.notice(of: r.id) == nil, note)
            }
        }
    }

    /// A second sign-in for the same product, after the first is over. It has the login, and leads home only.
    func testASecondSignInForTheSameProduct() async throws {
        let r = try rig()
        try await atThird(r, Self.asksA)
        for path in ["/one", "/two"] {
            try await moves(r, to: Self.address(Self.B, "/acs", to: Self.home + path), end: Self.home + path)
            try await rests(r)
            try await moves(r, to: Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=2; Domain=okta-emea.com"]))
            try await moves(r, to: Self.third + "/company")
        }
        try await moves(r, to: Self.B + "/authorize?" + Self.asksA + "&prompt=none")
        XCTAssertEqual(sent(r, "/authorize"), "Cookie: in=2")
        XCTAssertTrue(try r.visits().isBlind)
        try await moves(r, to: Self.home + "/three")
        try await rests(r)
        try await assertCookies(r, ["mine=1"])
    }

    func testThePersonsOwnOpenWhileItIsBlindGoesOnWithoutTheLogin() async throws {
        let r = try rig()
        for (address, path) in [(Self.other + "/x", "/x"), (Self.ownSite + "/mail", "/mail")] {
            try await atThird(r, Self.asksA)
            try await moves(r, to: Self.B + "/acs")
            XCTAssertTrue(try r.visits().isBlind, path)
            let answer = await r.commands.go(r.id, to: address)
            XCTAssertEqual(answer, .loaded(r.id))
            XCTAssertEqual(sent(r, path), "", path)
            try await rests(r)
            try await assertCookies(r, ["mine=1"], path)
        }
    }

    /// #3684: the person was at another product after the sign-in, and goes back to the agent's page, which then asks the service for that product.
    func testWhatWasThereBeforeAStepBackIsNoWayOut() async throws {
        let r = try rig()
        try await atThird(r, Self.asksA)
        let block = try r.block(), agents = try XCTUnwrap(block.shown?.absoluteString)
        try await moves(r, to: Self.other + "/public")
        XCTAssertTrue(r.commands.back(r.id))
        await arrives(block, agents)
        XCTAssertTrue(try r.visits().isOutside)
        try await assertCookies(r, ["mine=1", "in=1", "company=1"])
        _ = await js(block.view, "location.href='\(Self.address(Self.B, "/o/saml2/initsso", to: Self.other + "/x"))',1")
        try await assertStopped(r, "www.other.test", left: ["mine=1", "company=1"], "")
    }

    /// The step itself is judged by what was there before it.
    func testBackToTheCompanysPageWhileItIsBlind() async throws {
        let r = try rig()
        try await atThird(r, Self.asksA)
        let block = try r.block(), company = try XCTUnwrap(block.shown?.absoluteString)
        try await moves(r, to: Self.B + "/acs")
        XCTAssertTrue(try r.visits().isBlind)
        XCTAssertTrue(r.commands.back(r.id))
        await arrives(block, company)
        XCTAssertTrue(r.commands.notice(of: r.id) == nil)
        XCTAssertTrue(try r.visits().isOutside && !r.visits().isBlind)
        try await assertCookies(r, ["mine=1", "in=1", "company=1"])
        try await moves(r, to: Self.address(Self.B, "/acs", to: company), end: company)
        XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1", "it came again, so it is a way out again")
        try await moves(r, to: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["mine=1"])
    }

    /// A step to a page from before the visit is a way out too; one to the page it began at ends it.
    func testBackWhileItIsBlind() async throws {
        let r = try rig()
        for isFar in [true, false] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.other + "/old")
            try await moves(r, to: Self.home + "/home")
            try await moves(r, to: Self.address(Self.B, "/in", set: ["in=1"]))
            try r.personPresses()
            try await moves(r, to: Self.third + "/company")
            try await moves(r, to: Self.B + "/acs")
            XCTAssertTrue(try r.visits().isBlind)
            let block = try r.block(), list = block.view.backForwardList.backList
            let to = try XCTUnwrap(list.last { $0.url.absoluteString == (isFar ? Self.other + "/old" : Self.home + "/home") })
            block.view.go(to: to)
            if isFar {
                let isBlocked = await until { block.blockedHost == "www.other.test" && !block.view.isLoading }
                XCTAssertTrue(isBlocked)
                XCTAssertEqual(block.shown?.absoluteString, Self.B + "/acs")
            } else { await arrives(block, Self.home + "/home") }
            try await rests(r, stays: isFar)
            try await assertCookies(r, [], "far \(isFar)")
        }
    }

    /// F1: a sign-in page of the agent's own at a service that many share is no third site.
    func testAPageAtASharedServiceSignsInToNoOtherProduct() async throws {
        let r = try rig(), evil = "http://evil.b2clogin.com", b = "response_type=code&client_id=b"
        for way in ["names it", "names it later", "names none", "names the same, for another", "the same", "its own page", "its account"] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
            try await moves(r, to: Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=1; Domain=okta-emea.com"]))
            try r.personPresses()
            try await moves(r, to: evil + "/login")
            XCTAssertFalse(try r.visits().isOutside, way)
            switch way {
            case "names it", "names it later":
                if way == "names it later" {
                    try await moves(r, to: Self.B + "/acs")
                    XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1")
                }
                try await moves(r, to: Self.B + "/again?" + b)
                XCTAssertEqual(sent(r, "/again"), "", way)
                try await assertCookies(r, ["mine=1"], way)
                XCTAssertTrue(try r.visits().isUsed, "a visit of its own")
            case "names none", "names the same, for another":
                _ = await js(try r.block().view, "location.href='\(Self.address(Self.B, way == "names none" ? "/acs" : Self.names, to: Self.other + "/x"))',1")
                try await assertStopped(r, "www.other.test", left: ["mine=1"], way)
            case "its own page", "its account":   // #3684: no sign-in page, and the second is one of `never`
                let path = way == "its account" ? "/account" : "/own"
                try await moves(r, to: (way == "its account" ? "http://acme-admin.okta-emea.com" : Self.ownSite) + path)
                XCTAssertEqual(r.server.saw(path), 1, way)
                XCTAssertEqual(sent(r, path), "", way)
                try await rests(r)
                try await assertCookies(r, ["mine=1"], way)
            default:
                try await moves(r, to: Self.B + "/same?" + Self.asksA)
                XCTAssertEqual(sent(r, "/same"), "Cookie: in=1")
                XCTAssertTrue(try r.visits().isBlind)
                try await moves(r, to: Self.home + "/back")
                try await rests(r)
                try await assertCookies(r, ["mine=1"], way)
            }
        }
    }

    /// Such a page first asks for an address of the service that never answers, and then for a sign-in there. That one is still from outside. An
    /// agent opened the service's sign-in page: for any other visit the login goes with the first of the two.
    func testAMoveWhileAnotherIsOnItsWayIsFromThePageThatIsThere() async throws {
        let r = try rig()
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
        try await opens(r, Self.address(Self.login, "/oauth/x?" + Self.asksA, set: ["in=1"]))
        try r.personPresses()
        try await moves(r, to: "http://evil.b2clogin.com/login")
        let block = try r.block()
        _ = await js(block.view, "location.href='\(Self.login)/never',1")
        let isAsked = await until { r.server.saw("/never") == 1 }
        XCTAssertTrue(isAsked)
        _ = await js(block.view, "location.href='\(Self.address(Self.login, "/oauth/initsso", to: Self.other + "/x"))',1")
        try await assertStopped(r, "www.other.test", left: ["mine=1"], "")
    }

    /// Its own site has the page of another product too, and that is no way out. #3684: the address or the form can carry the login there, so
    /// nothing is asked for. `isOut`: over a third site's page; else over the agent's own at a service that many share.
    func testAnotherSiteOfTheVisitIsNotOpenWhileItIsBlind() async throws {
        let r = try rig(), x = Self.ownSite + "/x"
        for (way, isOut) in [("a link", false), ("a redirect", false), ("a form", false), ("a link", true), ("a redirect", true), ("a form", true)] {
            let note = "\(way), out \(isOut)"
            if isOut { try await atThird(r, Self.asksA) } else {
                r.blocks.closeAll()
                r.id = "w-none"
                try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
                try await moves(r, to: Self.address(Self.B, "/in", set: ["in=1; Domain=okta-emea.com"]))
                try r.personPresses()
                try await moves(r, to: "http://evil.b2clogin.com/login")
            }
            let block = try r.block()
            if way == "a redirect" { _ = await js(block.view, "location.href='\(Self.address(Self.B, "/acs", to: x))',1") } else {
                try await moves(r, to: Self.B + "/acs")
                XCTAssertTrue(try r.visits().isBlind, note)
                _ = await js(block.view, way == "a form" ? Self.form(x) : "location.href='\(x)',1")
            }
            try await assertStopped(r, "okta-emea.com", left: way == "a redirect" && isOut ? ["mine=1", "company=1"] : ["mine=1"], note)
            XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1", "\(note): it names no product")
        }
    }

    /// #3684: an agent opened the service's sign-in page, and the person went there over another one. The service's own page is the end of the way.
    func testTheSiteWhoseSignInPageAnAgentOpenedStaysOpen() async throws {
        let r = try rig()
        for isBlind in [false, true] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.address(Self.login, "/oauth/x", set: ["in=1; Path=/"]))
            try r.personPresses()
            try await moves(r, to: Self.address(Self.spared, "/login", set: ["middle=1"]))
            if isBlind {
                try await moves(r, to: Self.login + "/oauth/callback")
                XCTAssertTrue(try r.visits().isBlind)
            }
            try await moves(r, to: Self.login + "/board")
            XCTAssertEqual(sent(r, "/board"), "Cookie: in=1", "blind \(isBlind)")
            try await rests(r)
            try await assertCookies(r, ["in=1", "middle=1"], "blind \(isBlind)")
        }
    }

    /// For names that are asked for over TLS only: a store of its own, and no page. What the guard and the view tell of each step is told here.
    @MainActor private final class Steps {
        let store: WKWebsiteDataStore, visits: WebVisits
        var page: URL
        /// What was asked for last answers with a redirect, so the next address is where that leads.
        private var isRedirected = false
        init(at page: String) throws {
            store = .nonPersistent()
            visits = WebVisits(store)
            self.page = try XCTUnwrap(URL(string: page))
        }

        /// A window of its page (#3704).
        init(windowOf opener: Steps) { (store, visits, page) = (opener.store, WebVisits(windowOf: opener.visits, from: opener.page), opener.page) }

        /// A load of the app, up to where the guard is asked.
        func opens(_ url: URL, isAgents: Bool) {
            isRedirected = false
            visits.opens(url, isAgents: isAgents)
            visits.loads(url, from: page)
        }

        /// False: it was stopped. `cookie`: what its page sets. `inHistory`: a step, and each redirect of one. `redirects`: no page of it comes. `isTold`: its start is.
        func goes(_ address: String, isPost: Bool = false, cookie: String? = nil, inHistory: Bool = false, redirects: Bool = false, isTold: Bool = true) async throws -> Bool {
            let url = try XCTUnwrap(URL(string: address)), visits = visits
            guard visits.goes(from: page, to: url, inHistory: inHistory, isPost: isPost, isThere: isRedirected) else { return false }
            await withCheckedContinuation { done in visits.lets(url, refused: { done.resume() }) { done.resume() } }
            if let cookie, let host = url.host() { try await sets(cookie, host) }
            isRedirected = redirects
            if redirects {
                if isTold { visits.starts() }
                return true
            }
            visits.comes(url)
            page = url
            return true
        }

        func sets(_ name: String, _ host: String) async throws {
            await store.httpCookieStore.setCookie(try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: "1", .domain: host, .path: "/"])))
        }

        func cookies() async -> Set<String> {
            while let clearing = visits.clearing { await clearing.value }
            return Set(await store.httpCookieStore.allCookies().map(\.name))
        }
    }

    /// #3684: a provider sends a sign-in over another of its sign-in hosts. That is no way out, so the mark and the login go along.
    func testOneProvidersSignInHostsAreOneWayWhileItIsBlind() async throws {
        let google = "https://accounts.google.com", video = "https://accounts.youtube.com", microsoft = "https://login.microsoftonline.com", live = "https://login.live.com"
        for (service, beside, own, elsewhere) in [(google, video, "https://www.youtube.com/x", live + "/x"), (microsoft, live, "https://account.live.com/x", video + "/x"),
                                                  (microsoft, "https://login.microsoft.com", "https://www.microsoft.com/x", google + "/x")] {
            for way in ["home", "another site", "another provider", "a page beside it", "a page beside it, later", "a form beside it, later", "the service's own"] {
                let steps = try Steps(at: Self.home + "/home"), note = "\(service), \(beside), \(way)", visits = steps.visits
                try await steps.sets("mine", "page.example.test")
                func passes(_ address: String, isPost: Bool = false, cookie: String? = nil, line: UInt = #line) async throws {
                    let isLet = try await steps.goes(address, isPost: isPost, cookie: cookie)
                    XCTAssertTrue(isLet, "\(note): \(address)", line: line)
                }
                try await passes(service + "/authorize?" + Self.asksA, cookie: "in")
                visits.personSignsIn()
                try await passes(Self.third + "/company")
                try await passes(service + "/acs", isPost: true)
                XCTAssertTrue(visits.isBlind, note)
                if way != "another provider", way != "a page beside it" {
                    try await passes(beside + "/accounts/SetSID", cookie: "beside")
                    XCTAssertTrue(visits.isBlind, "\(note): the mark goes along")
                }
                if way == "home" {
                    try await passes(service + "/done")
                    XCTAssertTrue(visits.isBlind, note)
                    let have = await steps.cookies()
                    XCTAssertEqual(have, ["mine", "in", "beside"], note)
                    try await passes(Self.home + "/back")
                } else {
                    let to = ["another site": Self.other + "/x", "another provider": elsewhere, "the service's own": service.replacingOccurrences(of: "//accounts.", with: "//mail.").replacingOccurrences(of: "//login.", with: "//www.") + "/x"][way] ?? own
                    let isLet = try await steps.goes(to, isPost: way.hasPrefix("a form"))
                    XCTAssertFalse(isLet, "\(note): \(to)")
                }
                let left = await steps.cookies()
                XCTAssertEqual(left, ["mine"], note)
                XCTAssertEqual(visits.isOn, way != "home", note)   // #3685: a stop does not end it
            }
        }
    }

    // MARK: after a stop (#3685)

    /// At the sign-in page after the company's, and a form there to another product was stopped.
    private func atStopped(_ r: VisitRig, line: UInt = #line) async throws {
        try await atThird(r, Self.asksA, line: line)
        try await moves(r, to: Self.B + "/acs", line: line)
        _ = await js(try r.block().view, Self.form(Self.other + "/x"))
        try await assertStopped(r, "www.other.test", left: ["mine=1"], "the first", line: line)
        try r.block().blocked(nil)
    }

    /// Whatever the page asks for next is judged as before, and a login that came since goes too. The way to where it began is open.
    func testAStoppedSignInPageLeadsNowhereElse() async throws {
        let r = try rig(), x = Self.other + "/x", sso = Self.address(Self.B, "/o/saml2/initsso", to: Self.other + "/x")
        for way in ["a form", "a script", "a new window", "the service first", "a form to the service first", "the company's page"] {
            let isCompanys = way == "the company's page"
            if isCompanys {
                try await atThird(r, Self.asksA)
                _ = await js(try r.block().view, "location.href='\(sso)',1")
                try await assertStopped(r, "www.other.test", left: ["mine=1", "company=1"], "the first")
                try r.block().blocked(nil)
            } else {
                try await atStopped(r)
                _ = await js(try r.block().view, "document.cookie='late=1',1")
                try await assertCookies(r, ["mine=1", "late=1"], way)
            }
            let block = try r.block()
            switch way {
            case "a form": _ = await js(block.view, Self.form(x))
            case "a form to the service first": _ = await js(block.view, Self.form(sso))
            case "a new window": _ = await js(block.view, "(()=>{const a=document.createElement('a');a.href='\(x)';a.target='_blank';document.body.append(a);a.click()})(),1")
            default: _ = await js(block.view, "location.href='\(way == "a script" ? x : sso)',1")
            }
            try await assertStopped(r, "www.other.test", left: isCompanys ? ["mine=1", "company=1"] : ["mine=1"], way)
            try await moves(r, to: Self.home + "/back")
            try await rests(r)
            try await assertCookies(r, ["mine=1"], way)
        }
    }

    func testAPageThatAsksAgainAndAgainStartsOneRemoval() async throws {
        let r = try rig()
        try await atThird(r, Self.asksA)
        try await moves(r, to: Self.B + "/acs")
        let visits = try r.visits(), block = try r.block(), isHeld = holds(visits), held = visits.clears, count = WebBox(0)
        visits.clears = { count.value += 1; return await held($0, $1, $2, $3) }
        for n in 0..<5 {
            block.blocked(nil)
            _ = await js(block.view, "location.href='\(Self.other)/x?\(n)',1")
            let isBlocked = await until { block.blockedHost == "www.other.test" }
            XCTAssertTrue(isBlocked, "\(n)")
        }
        isHeld.value = false
        try await assertStopped(r, "www.other.test", left: ["mine=1"], "")
        XCTAssertEqual(count.value, 1)
    }

    /// The person loads it again, without the login, and it leads nowhere else still. Then they begin anew from the address field.
    func testAStoppedPageCanBeLoadedAgain() async throws {
        let r = try rig()
        try await atStopped(r)
        let seen = r.server.saw("/acs"), answer = await r.commands.reload(r.id)
        XCTAssertEqual(answer, .over)
        await arrives(try r.block(), Self.B + "/acs")
        XCTAssertEqual(r.server.saw("/acs"), seen + 1)
        XCTAssertEqual(sent(r, "/acs"), "")
        _ = await js(try r.block().view, Self.form(Self.other + "/x"))
        try await assertStopped(r, "www.other.test", left: ["mine=1"], "again")
        let typed = await r.commands.go(r.id, to: Self.home + "/home")
        XCTAssertEqual(typed, .loaded(r.id))
        try await rests(r)
        try await moves(r, to: Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=1"]))
        try await moves(r, to: Self.third + "/company")
        try await moves(r, to: Self.address(Self.B, "/acs", to: Self.home + "/back"), end: Self.home + "/back")
        XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1")
        try await rests(r)
    }

    /// The old page asks for what its own visit leaves open. "removes": the typed address waits for the removal.
    func testTheOldPageAsksForNothingWhileTheTypedOneIsOnItsWay() async throws {
        let r = try rig()
        for way in ["removes", "stopped"] {
            try await atThird(r, Self.asksA)
            try await moves(r, to: Self.B + "/acs")
            let visits = try r.visits(), block = try r.block(), isHeld = holds(visits), address = way == "removes" ? Self.other + "/typed" : Self.home + "/never"
            isHeld.value = way == "removes"
            let seen = r.server.saw("/never"), go = Task { @MainActor in await r.commands.go(r.id, to: address) }
            let isAsked = await until { visits.isAside && (way == "removes" ? visits.clearing != nil && visits.trail != nil : r.server.saw("/never") > seen && !block.isAsking) }
            XCTAssertTrue(isAsked, way)
            _ = await js(block.view, "location.href='\(Self.home)/in',1")
            let isStopped = await until { r.commands.notice(of: r.id) == .signIn }   // not `blockedHost`: the typed load is asked for once more, which empties it
            XCTAssertTrue(isStopped, way)
            XCTAssertTrue(visits.isAside, way)
            XCTAssertEqual(visits.trail?.absoluteString, address, way)
            isHeld.value = false
            if way == "removes" {
                let answer = await go.value
                XCTAssertEqual(answer, .loaded(r.id))
                XCTAssertEqual(block.shown?.absoluteString, address)
                try await rests(r)
            } else {
                r.commands.stop(r.id)
                _ = await go.value
                _ = await js(block.view, "location.href='\(Self.other)/x',1")
                try await assertStopped(r, "www.other.test", left: ["mine=1"], way)
                try await moves(r, to: Self.home + "/back")
                try await rests(r)
            }
            XCTAssertEqual(r.server.saw("/in"), 0, way)
        }
    }

    /// #3665: the old page is on screen again and its visit with it: judged as before.
    func testATypedFileBringsTheOldVisitBackWithItsPage() async throws {
        let r = try rig()
        for file in [Self.other + "/file", Self.address(Self.other, "/r", to: Self.other + "/file")] {
            try await atThird(r, Self.asksA)
            try await moves(r, to: Self.B + "/acs")
            let visits = try r.visits(), block = try r.block(), answer = await r.commands.go(r.id, to: file)
            XCTAssertEqual(answer, .loaded(r.id), file)
            XCTAssertEqual(r.commands.notice(of: r.id), .download, file)
            XCTAssertTrue(try r.block() === block, file)
            XCTAssertEqual(block.shown?.absoluteString, Self.B + "/acs", file)
            XCTAssertTrue(!visits.isAside && visits.isOn && visits.isBlind && visits.trail == nil, file)
            _ = await js(block.view, "location.href='\(Self.other)/x',1")
            try await assertStopped(r, "www.other.test", left: ["mine=1"], file)
            try await moves(r, to: Self.home + "/back")
            try await rests(r)
        }
    }

    /// WebKit spells an address its own way, and the typed load must not be taken for a move of the old page.
    func testATypedAddressComesHoweverItIsSpelled() async throws {
        let r = try rig()
        for (typed, comes) in [(Self.other, Self.other + "/"), ("http://WWW.Other.test:80/a/../b", Self.other + "/b"), (Self.other + "/\u{e9}?q=\u{fc}", Self.other + "/%C3%A9?q=%C3%BC"),
                               (Self.other + "/q#part", Self.other + "/q#part"), (Self.address(Self.other, "/r", to: Self.other + "/end"), Self.other + "/end")] {
            try await atStopped(r)
            let answer = await r.commands.go(r.id, to: typed)
            XCTAssertEqual(answer, .loaded(r.id), typed)
            XCTAssertEqual(try r.block().shown?.absoluteString, comes, typed)
            try await rests(r)
        }
    }

    /// `failed`: a download ends the same way. The older load that gives way before the typed one begins (`moveEnds`) changes nothing.
    func testTheOldVisitIsBackUnlessTheTypedPageComes() async throws {
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        for way in ["comes", "fails", "ends", "another is typed"] {
            let steps = try Steps(at: Self.home + "/home"), visits = steps.visits, typed = try url(Self.other + "/typed"), next = try url(Self.other + "/next")
            for address in ["https://accounts.google.com/authorize?" + Self.asksA, Self.third + "/company", "https://accounts.google.com/acs"] {
                let isLet = try await steps.goes(address)
                XCTAssertTrue(isLet, address)
                visits.personSignsIn()
            }
            func types(_ url: URL) {
                visits.personOpens(url)
                visits.moveEnds()
                XCTAssertTrue(visits.isOn && !visits.isAside, way)
                visits.opens(url, isAgents: false)
                visits.loads(url, from: steps.page)
                XCTAssertTrue(visits.isAside && visits.isBlind && visits.isUsed && !visits.isOn, way)
                XCTAssertTrue(visits.goes(from: steps.page, to: url, inHistory: false), way)
            }
            types(typed)
            visits.starts()
            for (to, isPost, inHistory) in [(Self.home + "/back", false, false), (typed.absoluteString, true, false), (Self.third + "/company", false, true)] {
                XCTAssertFalse(visits.goes(from: steps.page, to: try url(to), inHistory: inHistory, isPost: isPost), "\(way) \(to)")
                XCTAssertEqual(visits.trail, typed, way)
            }
            if way == "another is typed" { types(typed) }
            XCTAssertTrue(visits.goes(from: steps.page, to: next, inHistory: false, isThere: true), "\(way): its redirect")
            switch way {
            case "fails": visits.moveFails()
            case "ends": visits.moveEnds()
            default:
                visits.comes(next)
                XCTAssertTrue(!visits.isAside && !visits.isOn && !visits.isBlind, way)
                continue
            }
            XCTAssertTrue(!visits.isAside && visits.isBlind, way)
            let isLet = try await steps.goes(Self.other + "/x"), isHome = try await steps.goes(Self.home + "/back")
            XCTAssertFalse(isLet, way)
            XCTAssertTrue(isHome, way)
            XCTAssertFalse(visits.isOn, way)
        }
    }

    /// Stopped before its load began, so nothing took the typed address. The same one typed in a later visit sets none aside, as its login would stay.
    func testATypedAddressThatNeverLoadedIsForgotten() async throws {
        let steps = try Steps(at: Self.home + "/home"), visits = steps.visits, google = "https://accounts.google.com", typed = try XCTUnwrap(URL(string: Self.other + "/typed"))
        for address in [google + "/authorize?" + Self.asksA, Self.third + "/company", google + "/acs"] {
            _ = try await steps.goes(address)
            visits.personSignsIn()
        }
        XCTAssertTrue(visits.isBlind)
        visits.personOpens(typed)
        visits.moveEnds()
        _ = try await steps.goes(Self.home + "/back")
        XCTAssertFalse(visits.isOn)
        _ = try await steps.goes(google + "/authorize?" + Self.asksA, cookie: "in")
        visits.personSignsIn()
        XCTAssertTrue(visits.isOn && visits.isUsed && !visits.isBlind)
        visits.personOpens(typed)
        visits.opens(typed, isAgents: false)
        XCTAssertTrue(visits.isOn && !visits.isAside)
    }

    // MARK: who asks the service

    /// #3685: the service goes on to another product by itself, from its page or by a redirect.
    func testTheServiceGoesOnToAnotherProduct() async throws {
        let google = "https://accounts.google.com", forB = google + "/again?response_type=code&client_id=b"
        for redirects in [false, true] {
            for (to, isOpen) in [(Self.other + "/x", false), (Self.home + "/back", true), (Self.third + "/company2", redirects)] {
                let steps = try Steps(at: Self.home + "/home"), note = "redirects \(redirects), \(to)"
                _ = try await steps.goes(google + "/authorize?" + Self.asksA, cookie: "in")
                steps.visits.personSignsIn()
                for address in [Self.third + "/company", google + "/acs", forB] {
                    let isLet = try await steps.goes(address, redirects: redirects && address.hasSuffix("/acs"))
                    XCTAssertTrue(isLet, "\(note): \(address)")
                }
                let left = await steps.cookies()
                XCTAssertEqual(left, [], note)
                XCTAssertTrue(steps.visits.isBlind, note)
                let isLet = try await steps.goes(to)
                XCTAssertEqual(isLet, isOpen, note)
            }
        }
        // The company's page asks once more before a page of the other product came: the way home is still open.
        let again = try Steps(at: Self.home + "/home")
        for (address, redirects) in [(google + "/authorize?" + Self.asksA, false), (Self.third + "/company", false), (google + "/acs", true)] {
            _ = try await again.goes(address, redirects: redirects)
            again.visits.personSignsIn()
        }
        for (address, isThere) in [(forB, true), (google + "/acs", false), (Self.home + "/back", false)] {
            XCTAssertTrue(again.visits.goes(from: again.page, to: URL(string: address), inHistory: false, isThere: isThere), address)
        }
        // Nobody asked from outside: as it was.
        let steps = try Steps(at: Self.home + "/home")
        for address in [google + "/authorize?" + Self.asksA, forB, Self.other + "/x"] {
            let isLet = try await steps.goes(address)
            XCTAssertTrue(isLet, address)
            steps.visits.personSignsIn()
            XCTAssertFalse(steps.visits.isBlind, address)
        }
        // An agent opened another sign-in page: the service's own pages are no end of that way.
        let agents = "https://agents.auth0.com/login", start = [agents, google + "/authorize?" + Self.asksA, agents]
        for way in [[google + "/acs", forB], [forB]] {   // the second: the other sign-in page asks for the other product by name
            let opened = try Steps(at: Self.home + "/home")
            opened.visits.opens(try XCTUnwrap(URL(string: agents)), isAgents: true)
            for address in start + way {
                let isLet = try await opened.goes(address)
                XCTAssertTrue(isLet, address)
                opened.visits.personSignsIn()
            }
            let isLet = try await opened.goes("https://mail.google.com/x")
            XCTAssertFalse(isLet, "\(way.count)")
        }
    }

    /// #3702: the agent's callback redirects to the service for another product. Without its start that looks like a move of the service's own page.
    func testARedirectWhoseStartWasNotToldIsFromOutside() async throws {
        let google = "https://accounts.google.com", tenant = "https://agents.auth0.com", start = google + "/authorize?" + Self.asksA
        for isTold in [true, false] {
            for (way, before, to) in [("its tenant led there", [tenant + "/login", start], "/o/saml2/initsso?spid=x"), ("the first time there", [start], "/o/saml2/initsso?spid=x"),
                                      ("named", [start], "/again?response_type=code&client_id=x")] {
                let steps = try Steps(at: "http://www.agents.test/page"), note = "\(way), told \(isTold)"
                for address in before { _ = try await steps.goes(address, cookie: "in") }
                steps.visits.personSignsIn()
                let isBack = try await steps.goes(tenant + "/callback", redirects: true, isTold: isTold)
                let isAsked = try await steps.goes(google + to, redirects: true)
                XCTAssertTrue(isBack && isAsked, note)
                XCTAssertTrue(steps.visits.isBlind, note)
                let have = await steps.cookies()
                XCTAssertEqual(have, way == "named" ? [] : ["in"], note)
                let isLet = try await steps.goes(Self.other + "/x")
                XCTAssertFalse(isLet, note)
            }
            // The service's own redirect, told or not, is not from outside.
            let steps = try Steps(at: Self.home + "/home")
            _ = try await steps.goes(start, cookie: "in")
            steps.visits.personSignsIn()
            for (address, redirects) in [(google + "/one", true), (google + "/two", true), (Self.other + "/y", false)] {
                let isLet = try await steps.goes(address, redirects: redirects, isTold: isTold)
                XCTAssertTrue(isLet && !steps.visits.isBlind, "\(address), told \(isTold)")
            }
        }
    }

    // MARK: a step back to signing in (#3693)

    /// `two`: the sign-in page has two pages, so the company's page is two steps from the first. Ends at the company's page.
    private func atThirdAfterTwo(_ r: VisitRig, _ first: String, _ second: String, line: UInt = #line) async throws {
        r.blocks.closeAll()
        r.id = "w-none"
        try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]), line: line)
        try await moves(r, to: first, line: line)
        try r.personPresses()
        try await moves(r, to: second, line: line)
        try await moves(r, to: Self.address(Self.third, "/company", set: ["company=1"]), line: line)
    }

    /// The person signs in again after a step back, and comes to their company's page a second time. The service's answer there can be a redirect of
    /// the company too, which brings no page.
    func testAStepBackToSigningInLeavesTheCompanysPageOpen() async throws {
        let r = try rig()
        for way in ["a page", "a redirect"] {
            try await atThird(r, Self.asksA)
            let block = try r.block(), list = block.view.backForwardList, signIn = try XCTUnwrap(list.backItem?.url.absoluteString)
            XCTAssertTrue(r.commands.back(r.id))
            await arrives(block, signIn)
            XCTAssertTrue(try r.visits().isBlind, way)
            if way == "a redirect" {
                let again = Self.B + "/again"
                try await moves(r, to: Self.address(Self.third, "/through", to: again), end: again)
                XCTAssertEqual(sent(r, "/again"), "Cookie: in=1", way)
            }
            try await moves(r, to: Self.third + "/company2")
            XCTAssertTrue(r.commands.notice(of: r.id) == nil, way)
            XCTAssertTrue(try r.visits().isOutside && !r.visits().isBlind, way)
            try await assertCookies(r, ["mine=1", "in=1", "company=1"], way)
            try await moves(r, to: Self.address(Self.B, "/acs", to: Self.home + "/back"), end: Self.home + "/back")
            XCTAssertEqual(sent(r, "/acs"), "Cookie: in=1", way)
            try await rests(r)
            try await assertCookies(r, ["mine=1"], way)
        }
    }

    /// Two pages back at once are as one. Forward to the company's page is open too. Two steps of one page each, or one forward to another page of
    /// signing in, begin at a sign-in page: no way out is left, and the sign-in is stopped.
    func testAStepOfTwoPagesAndForward() async throws {
        let r = try rig(), first = Self.address(Self.B, "/one", set: ["in=1; Domain=okta-emea.com"]), second = Self.B + "/two", company = Self.address(Self.third, "/company", set: ["company=1"])
        for (way, steps, isOpen) in [("two at once", [-2], true), ("back and forward", [-1, 1], true), ("two at once and forward", [-2, 2], true),
                                     ("one and one", [-1, -1], false), ("two at once, forward by one", [-2, 1], false)] {
            try await atThirdAfterTwo(r, first, second)
            let block = try r.block(), pages = [first, second, company]
            var at = 2
            for step in steps {
                at += step
                let item = try XCTUnwrap(block.view.backForwardList.item(at: step), way)
                XCTAssertEqual(item.url.absoluteString, pages[at], way)
                block.view.go(to: item)
                await arrives(block, pages[at])
            }
            if isOpen {
                try await moves(r, to: Self.third + "/company2")
                XCTAssertTrue(r.commands.notice(of: r.id) == nil, way)
                try await assertCookies(r, ["mine=1", "in=1", "company=1"], way)
                try await moves(r, to: Self.home + "/back")
                try await rests(r)
                try await assertCookies(r, ["mine=1"], way)
            } else {
                _ = await js(block.view, "location.href='\(Self.third)/x',1")
                try await assertStopped(r, "www.third.test", left: ["mine=1"], way)
            }
        }
    }

    /// X is the product the person did not choose, and its page was on screen at the step. Who else can have a page where that step leads asks the
    /// service for X. All but the last address go on, and the last is stopped. That is the agent's callback itself where the step left X alone.
    func testAStepBackLeavesNoWayToAnotherProduct() async throws {
        typealias Step = (to: String, inHistory: Bool, redirects: Bool)
        let google = "https://accounts.google.com", start: Step = (google + "/authorize?" + Self.asksA, false, false), agents = "http://www.agents.test"
        let tenant = "https://agents.auth0.com/login", beside = "https://other.auth0.com/login", forX = google + "/o/saml2/initsso?spid=x"
        let seen: Step = (Self.other + "/public", false, false), x: Step = (Self.other + "/x", false, false)
        let mixed = "https://console.anthropic.com"
        let ways: [(String, [Step])] = [
            ("the agent's tenant", [start, (agents + "/page", false, false), (tenant, false, false), seen, (tenant, true, false), (forX, false, false), x]),
            ("the step itself redirects", [start, (agents + "/page", false, false), (tenant, false, false), seen, (tenant, true, true), (forX, true, true), x]),
            ("another tenant", [start, (agents + "/page", false, false), (tenant, false, false), seen, (tenant, true, false), (beside, false, false), x]),
            ("what was there before the page they stepped from", [start, (tenant, false, false), seen, (agents + "/page", false, false), (tenant, true, false), x]),
            ("the agent's callback, no step", [start, (agents + "/callback", false, true), (forX, false, true), x]),
            ("the agent's callback", [start, seen, (start.to, true, false), (agents + "/callback", false, true)]),
            ("a redirect of the tenant", [start, (agents + "/page", false, false), (tenant, false, false), seen, (tenant, true, false), (tenant + "/go", false, true), (forX, false, true), x]),
            ("by way of where it began", [start, seen, (start.to, true, false), (Self.home + "/go", false, true), (forX, false, true), x]),
            ("a sign-in page of no site of the visit", [start, seen, (tenant, true, false), (tenant + "/more", false, false), x]),
            ("no sign-in page", [start, (agents + "/page", false, false), seen, (agents + "/page", true, false), (forX, false, false), x]),
        ]
        for (way, all) in ways {
            let steps = try Steps(at: Self.home + "/home")
            for (n, step) in all.enumerated() {
                let isLet = try await steps.goes(step.to, inHistory: step.inHistory, redirects: step.redirects)
                XCTAssertEqual(isLet, n < all.count - 1, "\(way), \(n): \(step.to)")
                if n == 0 { steps.visits.personSignsIn() }
            }
            XCTAssertTrue(steps.visits.isBlind, way)   // #3685: a stop does not end it
        }
        // Before anybody signed in: a page of the service that is none of signing in, then its sign-in page.
        let steps = try Steps(at: Self.home + "/home")
        for (n, step) in [(mixed + "/oauth", false, false), seen, (mixed + "/own", true, false), (mixed + "/oauth", false, false), (mixed + "/oauth/two", false, false), x].enumerated() {
            let isLet = try await steps.goes(step.0, inHistory: step.1)
            XCTAssertEqual(isLet, n < 5, "its own page, \(n)")
            if n == 0 || n == 3 { XCTAssertTrue(steps.visits.isOn, "its own page, \(n)") }
            if n == 3 { steps.visits.personSignsIn() }
        }
    }

    /// As WebKit itself does it: the page the person steps to answers with a redirect this time, to another host of signing in.
    func testARedirectOfAStepIsNoWayOut() async throws {
        let r = try rig(), again = Self.B + "/again"
        try await opens(r, Self.home + "/home")
        try await moves(r, to: Self.address(Self.B, "/authorize?" + Self.asksA, set: ["in=1; Domain=okta-emea.com"]))
        try r.personPresses()
        try await moves(r, to: Self.address(Self.beside, "/once?then=" + again, set: ["been=1"]))
        try await moves(r, to: Self.other + "/public")
        let block = try r.block()
        // Or WebKit shows the page it kept, and asks for nothing.
        await block.view.configuration.websiteDataStore.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeDiskCache], modifiedSince: .distantPast)
        XCTAssertTrue(r.commands.back(r.id))
        await arrives(block, again)
        XCTAssertEqual(r.server.saw("/once"), 2)
        XCTAssertEqual(sent(r, "/again"), "Cookie: in=1")
        XCTAssertTrue(try r.visits().isBlind)
        _ = await js(block.view, "location.href='\(Self.other)/x',1")
        try await assertStopped(r, "www.other.test", left: [], "")
    }

    /// The page of an older move comes while the step is on its way. The step's redirect is still none of the person's.
    func testAnOlderPageThatComesDuringAStepIsNoWayOut() async throws {
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        let google = "https://accounts.google.com", tenant = "https://agents.auth0.com/login", agents = "http://www.agents.test/page"
        let steps = try Steps(at: Self.home + "/home"), visits = steps.visits
        for address in [google + "/authorize?" + Self.asksA, tenant, agents] {
            let isLet = try await steps.goes(address)
            XCTAssertTrue(isLet, address)
            visits.personSignsIn()
        }
        let seen = try url(Self.other + "/public"), forX = try url(google + "/o/saml2/initsso?spid=x")
        XCTAssertTrue(visits.goes(from: steps.page, to: seen, inHistory: false))
        XCTAssertTrue(visits.goes(from: steps.page, to: try url(tenant), inHistory: true))
        visits.comes(seen)
        XCTAssertTrue(visits.goes(from: seen, to: forX, inHistory: true, isThere: true))
        XCTAssertFalse(visits.goes(from: seen, to: try url(Self.other + "/x"), inHistory: true, isThere: true))
    }

    /// The same when the older move fails meanwhile: Back pressed twice, and the first step's connection breaks.
    func testAnOlderMoveThatFailsDuringAStepIsNoWayOut() async throws {
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        let google = "https://accounts.google.com", tenant = "https://agents.auth0.com/login", agents = "http://www.agents.test/page"
        for isStarted in [false, true] {
            let steps = try Steps(at: Self.home + "/home"), visits = steps.visits
            for address in [google + "/authorize?" + Self.asksA, tenant, agents, Self.other + "/public"] {
                let isLet = try await steps.goes(address)
                XCTAssertTrue(isLet, address)
                visits.personSignsIn()
            }
            let forX = try url(google + "/o/saml2/initsso?spid=x")
            XCTAssertTrue(visits.goes(from: steps.page, to: try url(agents), inHistory: true))
            visits.starts()
            XCTAssertTrue(visits.goes(from: steps.page, to: try url(tenant), inHistory: true))
            if isStarted { visits.starts() }
            visits.moveFails()
            if isStarted { XCTAssertNil(visits.trail, "its own failure ends it") } else {
                XCTAssertEqual(visits.trail, try url(tenant))
                visits.starts()
                XCTAssertTrue(visits.goes(from: steps.page, to: forX, inHistory: true, isThere: true))
                XCTAssertFalse(visits.goes(from: steps.page, to: try url(Self.other + "/x"), inHistory: true, isThere: true))
            }
        }
    }

    /// After a step whose page came, or whose load ended, the next is one of its own. An address without a host ends the way out like any other.
    func testEachStepIsJudgedByItself() async throws {
        let google = "https://accounts.google.com/authorize?" + Self.asksA, company = Self.third + "/company", next = Self.other + "/next"
        for way in ["came", "ended", "blank"] {
            let steps = try Steps(at: Self.home + "/home")
            for (address, inHistory) in [(google, false), (company, false), (google, true), (company, false), (next, false), (google, true)] {
                if inHistory, steps.page.absoluteString == next, way == "ended" {
                    XCTAssertTrue(steps.visits.goes(from: steps.page, to: URL(string: company), inHistory: true))
                    steps.visits.moveEnds()
                }
                let isLet = try await steps.goes(address, inHistory: inHistory)
                XCTAssertTrue(isLet, address)
                steps.visits.personSignsIn()
            }
            if way == "blank" { XCTAssertTrue(steps.visits.goes(from: steps.page, to: URL(string: "about:blank"), inHistory: false)) }
            let isLet = try await steps.goes(next)
            XCTAssertEqual(isLet, way != "blank", way)
        }
    }

    /// #3684: GitHub's way back for a company is a sign-in page, so the login is still there. The company's page can be on a list or on none.
    func testTheWayBackOfACompanyToGitHubKeepsTheLogin() async throws {
        for company in ["https://acme.okta.com/app", "https://id.company.test/saml"] {
            for path in ["/orgs/acme/saml/consume", "/enterprises/acme/saml/consume"] {
                let steps = try Steps(at: Self.home + "/home"), note = "\(company) \(path)"
                for (address, isPost) in [("https://github.com/login/oauth/authorize?" + Self.asksA, false), (company, false), ("https://github.com" + path, true)] {
                    let isLet = try await steps.goes(address, isPost: isPost, cookie: address.contains("authorize") ? "in" : nil)
                    XCTAssertTrue(isLet, "\(note): \(address)")
                    steps.visits.personSignsIn()
                }
                let have = await steps.cookies()
                XCTAssertEqual(have, ["in"], note)
                let isLet = try await steps.goes(Self.home + "/back"), left = await steps.cookies()
                XCTAssertTrue(isLet, note)
                XCTAssertEqual(left, [], note)
            }
        }
    }

    /// The services that a visit spares forget the person too, when it is stopped; what cannot be removed keeps the mark for the next visit.
    func testWhatIsStoppedIsForgottenAtASharedServiceToo() async throws {
        let r = try rig()
        for fails in [false, true] {
            r.blocks.closeAll()
            r.id = "w-none"
            try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
            try await moves(r, to: Self.address(Self.spared, "/authorize?" + Self.asksA, set: ["session=1"]))
            try r.personPresses()
            try await moves(r, to: Self.third + "/company")
            let visits = try r.visits(), block = try r.block(), way = "location.href='\(Self.address(Self.spared, "/acs", to: Self.other + "/x"))',1"
            if fails { visits.forgets = { _, _ in false } }
            _ = await js(block.view, way)
            try await assertStopped(r, "www.other.test", left: fails ? ["mine=1", "session=1"] : ["mine=1"], "fails \(fails)")
            guard fails else { continue }
            block.blocked(nil)
            _ = await js(block.view, way)
            try await assertStopped(r, "www.other.test", left: ["mine=1", "session=1"], "again")
        }
    }

    /// The service sent them on without a press, and the password is for the company's page.
    func testAPressOnTheCompanysPageCounts() async throws {
        let r = try rig()
        try await atThird(r, press: false)
        let visits = try r.visits(), act = try await r.send("web.type", ["key": "tab"])
        XCTAssertEqual(act.ok, true, "\(act)")
        XCTAssertTrue(visits.isOn && !visits.isUsed, "nobody signed in, so an agent's act ends nothing")
        try r.personPresses()
        XCTAssertTrue(visits.isOutside)
        try await moves(r, to: Self.B + "/resume")
        try await moves(r, to: Self.home + "/back")
        try await rests(r)
        try await assertCookies(r, ["mine=1"])
    }

    /// From the address field they want to be there, also from a third site.
    func testThePersonsOwnOpenAtAThirdSiteKeepsTheLogin() async throws {
        let r = try rig()
        try await atThird(r)
        let other = await r.commands.go(r.id, to: "http://news.example.org/news")
        XCTAssertEqual(other, .loaded(r.id))
        XCTAssertTrue(try r.visits().isOutside, "any other site ends nothing")
        let there = await r.commands.go(r.id, to: Self.ownSite + "/mail")
        XCTAssertEqual(there, .loaded(r.id))
        XCTAssertFalse(try r.visits().isOn)
        XCTAssertEqual(sent(r, "/mail"), "Cookie: in=1")
    }

    /// Kept: the host of the product itself that the service sends the person to. Not one where the same login opens more, and none from before the
    /// last sign-in page or that was on screen.
    func testASiteOnlyOnTheWayBackKeepsItsCookies() async throws {
        let r = try rig(), home = Self.home + "/back"
        func through(_ host: String, _ to: String) -> String { Self.address(host, "/through", set: ["through=1"], to: to) }
        for (way, kept) in [("product", true), ("family", false), ("before", false), ("shown", false), ("from a third page", false)] {
            let product = "http://login.product.test"
            if way == "shown" || way == "from a third page" { try await atThird(r) } else {
                r.blocks.closeAll()
                r.id = "w-none"
                try await opens(r, Self.address(Self.home, "/home", set: ["mine=1"]))
                try await moves(r, to: Self.address(Self.B, "/in", set: ["in=1"]))
                try r.personPresses()
            }
            switch way {
            case "product": try await moves(r, to: through(product, home), end: home)
            case "family": try await moves(r, to: through("http://acme.sharepoint.com", home), end: home)
            case "before":
                try await moves(r, to: through(product, Self.B + "/in2"), end: Self.B + "/in2")
                try await moves(r, to: home)
            case "shown":
                try await moves(r, to: Self.B + "/in2")
                try await moves(r, to: through(Self.third, home), end: home)
            default: try await moves(r, to: through(product, home), end: home)
            }
            try await rests(r)
            try await assertCookies(r, kept ? ["mine=1", "through=1"] : ["mine=1"], way)
        }
    }

    // MARK: where a sign-in led (#3704, #3705)

    /// What happens to a page, in its order. `redirects`: no page of it comes, the next address is where it leads.
    private enum Step {
        case typed(String, redirects: Bool = false), agent(String, redirects: Bool = false), to(String), via(String), post(String), back(String), press, acts
    }
    private static let google = "https://accounts.google.com", okta = "https://acme.okta.com", forA = "/authorize?" + asksA, sso = "/o/saml2/initsso?spid=1"
    private static let agents = "https://www.agents.test/page", product = "https://www.product.test", X = "https://www.x.test"

    /// Each address must be let: no real way may be stopped here.
    private func walks(_ steps: Steps, _ way: [Step], _ note: String = "", line: UInt = #line) async throws {
        for step in way {
            var isLet = true
            switch step {
            case .typed(let address, let redirects):
                let url = try XCTUnwrap(URL(string: address), line: line)
                steps.visits.personOpens(url)
                steps.opens(url, isAgents: false)
                isLet = try await steps.goes(address, redirects: redirects)
            case .agent(let address, let redirects):
                steps.visits.comes(steps.page)   // as WebBlock.agentOpens
                steps.visits.ends()
                steps.opens(try XCTUnwrap(URL(string: address), line: line), isAgents: true)
                isLet = try await steps.goes(address, redirects: redirects)
            case .to(let address): isLet = try await steps.goes(address)
            case .via(let address): isLet = try await steps.goes(address, redirects: true)
            case .post(let address): isLet = try await steps.goes(address, isPost: true, redirects: true)
            case .back(let address): isLet = try await steps.goes(address, inHistory: true)
            case .press:
                steps.visits.personActs(on: [steps.page])
                if WebAgentHosts.kind(of: steps.page) == .signIn { steps.visits.personSignsIn() } else { steps.visits.personUses() }
            case .acts: steps.visits.agentActs()
            }
            XCTAssertTrue(isLet, "\(note): \(step) was stopped", line: line)
        }
    }

    /// Of these the held ones.
    private func held(_ steps: Steps, _ hosts: [String]) -> [String] { hosts.filter { steps.visits.isHeld(URL(string: $0 + "/any")) } }

    private func assertWay(_ way: [Step], holds wanted: [String], of hosts: [String], _ note: String, line: UInt = #line) async throws {
        let steps = try Steps(at: "about:blank")
        try await walks(steps, way, note, line: line)
        XCTAssertEqual(held(steps, hosts), wanted, note, line: line)
    }

    private static let signedIn: [Step] = [.typed(google + "/in"), .press]

    /// Design row 1, attacks a to c. By an address that names nothing, and by X's own sign-in.
    func testALoginMadeWithoutAVisitHoldsWhereItLeads() async throws {
        let ways: [(String, [Step])] = [
            ("an agent opens it", [.agent(Self.google + Self.sso, redirects: true), .to(Self.X + "/x")]),
            ("an agent opens X's own", [.agent(Self.X + "/login", redirects: true), .via(Self.google + Self.forA), .to(Self.X + "/x")]),
            ("a page's link", [.agent(Self.agents), .via(Self.google + Self.sso), .to(Self.X + "/x")]),
            ("a page's form", [.agent(Self.agents), .post(Self.google + Self.sso), .to(Self.X + "/x")]),
            ("the person pressed it there", [.typed(Self.agents), .press, .via(Self.google + Self.sso), .to(Self.X + "/x")]),
            ("over a second service", [.agent(Self.agents), .via(Self.google + Self.sso), .via(Self.okta + "/second"), .to(Self.X + "/x")]),
        ]
        for (note, way) in ways {
            try await assertWay(Self.signedIn + way, holds: [Self.X], of: [Self.X, Self.agents, "https://mail.google.com"], note)
        }
    }

    /// Row 2, attack d: no visit is on at any time. A press on the page does not open X: nobody typed the service's address since.
    func testTheSameFromAPageOfTheServicesOwnSite() async throws {
        for press in [false, true] {
            let steps = try Steps(at: "about:blank")
            try await walks(steps, Self.signedIn + [.agent("https://docs.google.com/d")] + (press ? [.press] : []))
            XCTAssertFalse(steps.visits.isOn)
            try await walks(steps, [.to(Self.google + Self.sso)] + (press ? [.press] : []))
            XCTAssertFalse(steps.visits.isOn)
            try await walks(steps, [.to(Self.X + "/x")])
            XCTAssertEqual(held(steps, [Self.X, "https://docs.google.com"]), [Self.X], "pressed \(press)")
            if press { continue }
            // The service was typed, and the page of another site was there since.
            try await assertWay(Self.signedIn + [.to(Self.agents), .to("https://docs.google.com/d"), .via(Self.google + Self.sso), .to(Self.X + "/x")], holds: [Self.X], of: [Self.X], "over a page elsewhere")
        }
    }

    /// Row 3: a product that others let people in with, signed in to over another one; and a typed address in a visit that was used.
    func testALoginThatAVisitKeptCounts() async throws {
        let toHub: [Step] = [.typed("https://github.com/a"), .press, .to(Self.okta + Self.forA)], hub = "https://github.com/login/oauth/authorize"
        try await assertWay(toHub + [.press, .to("https://github.com/b"), .agent(Self.agents), .via(hub), .to(Self.X + "/x")], holds: [Self.X], of: [Self.X], "kept at its end")
        try await assertWay(toHub + [.to("https://github.com/b"), .agent(Self.agents), .via(hub), .to(Self.X + "/x")], holds: [], of: [Self.X], "nobody signed in")
        let typed: [Step] = [.typed(Self.okta + "/mine"), .agent(Self.agents), .via(Self.okta + Self.sso), .to(Self.X + "/x")]
        try await assertWay(toHub + [.press] + typed, holds: [Self.X], of: [Self.X], "the address typed")
        try await assertWay(toHub + typed, holds: [], of: [Self.X], "the address typed, nobody signed in")
    }

    /// Row 4.
    func testWhereThePersonBeganIsFreeWithAStandingLogin() async throws {
        let over: [Step] = [.to(Self.google + Self.forA), .press, .to(Self.product + "/cb")], all = [Self.product, Self.other, Self.third]
        try await assertWay(Self.signedIn + [.typed(Self.product + "/a", redirects: true)] + over, holds: [], of: all, "typed, and sent there at once")
        try await assertWay(Self.signedIn + [.agent(Self.product + "/a"), .press] + over, holds: [], of: all, "pressed")
        try await assertWay(Self.signedIn + [.agent(Self.product + "/a"), .press, .acts] + over, holds: [Self.product], of: all, "and then an agent pressed")
        let home = Self.okta + "/app/home"
        let apps: [Step] = [.typed(home), .press, .to(Self.product + "/1"), .typed(home), .press, .to(Self.other + "/2"), .typed(home), .press, .to(Self.third + "/3")]
        try await assertWay(apps, holds: [], of: all, "the company's page, typed again each time")
    }

    /// Row 5.
    func testTheSecondAppAfterBackIsHeldAndComes() async throws {
        let home = Self.okta + "/app/home"
        try await assertWay([.typed(home), .press, .to(Self.product + "/1"), .back(home), .press, .to(Self.other + "/2")], holds: [Self.other], of: [Self.product, Self.other], "")
        // Nor by the service that was typed, while a second one is on the way.
        try await assertWay([.typed(home), .press, .typed(home), .via("https://acme.auth0.com" + Self.forA), .to(Self.product + "/1")], holds: [Self.product], of: [Self.product], "a second service")
    }

    /// Row 6.
    func testOnlyLookingAtTheServiceRemembersNothing() async throws {
        try await assertWay([.typed(Self.google + "/in"), .agent(Self.agents), .via(Self.google + Self.sso), .to(Self.X + "/x")], holds: [], of: [Self.X], "")
    }

    /// Row 7.
    func testThroughLastsToTheNextPageOnly() async throws {
        let toService: [Step] = Self.signedIn + [.typed(Self.product + "/a"), .to(Self.google + Self.forA)]
        try await assertWay(toService + [.to(Self.X + "/x")], holds: [Self.X], of: [Self.X], "the service's page was there")
        try await assertWay(toService + [.to(Self.product + "/cb"), .to(Self.X + "/x")], holds: [], of: [Self.X, Self.product], "after a page of the product")
        let steps = try Steps(at: "about:blank")
        try await walks(steps, Self.signedIn + [.agent(Self.agents), .via(Self.google + Self.sso)])
        steps.visits.comes(URL(string: Self.agents), isEarly: true)
        try await walks(steps, [.to(Self.X + "/x")])
        XCTAssertEqual(held(steps, [Self.X]), [Self.X], "an older page came in between")
    }

    /// Row 8. What is held in the one is held in the other, and a press in the page counts for its window.
    func testAWindowSharesWhatStands() async throws {
        let steps = try Steps(at: "about:blank")
        try await walks(steps, Self.signedIn + [.agent(Self.product + "/a"), .press])
        try await walks(Steps(windowOf: steps), [.via(Self.google + Self.forA), .to(Self.product + "/cb")])
        XCTAssertEqual(held(steps, [Self.product]), [])
        let window = Steps(windowOf: steps)
        try await walks(window, [.via(Self.google + Self.sso), .to(Self.X + "/x")])
        XCTAssertEqual(held(steps, [Self.X]), [Self.X])
        XCTAssertEqual(held(window, [Self.X]), [Self.X])
        // The opener is of the service's own site, so the window has no visit.
        let beside = try Steps(at: "about:blank")
        try await walks(beside, Self.signedIn + [.agent("https://docs.google.com/d")])
        try await walks(Steps(windowOf: beside), [.via(Self.google + Self.sso), .to(Self.X + "/x")])
        XCTAssertEqual(held(beside, [Self.X]), [Self.X])
    }

    /// sec-1: the service was typed, and a second one in between led back to it.
    func testTheTypedServiceLeadsOnAfterASecondOne() async throws {
        let way: [Step] = [.typed(Self.okta + "/home"), .press, .to("https://acme.auth0.com" + Self.forA), .press, .to(Self.okta + "/app/home")]
        try await assertWay(way + [.press, .to(Self.product + "/1")], holds: [], of: [Self.product], "")
        try await assertWay(way + [.acts, .press, .to(Self.product + "/1")], holds: [Self.product], of: [Self.product], "an agent pressed")
    }

    /// sec-1, H1 and H2: from the ask on, and at each host of the site.
    func testWhatWasAskedForStaysHeld() async throws {
        for end in ["a stop", "a failure"] {
            let steps = try Steps(at: "about:blank"), x = try XCTUnwrap(URL(string: Self.X + "/x"))
            try await walks(steps, Self.signedIn + [.agent(Self.agents), .via(Self.google + Self.sso)])
            XCTAssertTrue(steps.visits.goes(from: steps.page, to: x, inHistory: false, isThere: true))
            steps.visits.starts()
            if end == "a stop" { steps.visits.moveEnds() } else { steps.visits.moveFails() }
            XCTAssertEqual(held(steps, [Self.X, "https://app.x.test"]), [Self.X, "https://app.x.test"], end)
            try await walks(steps, [.agent(Self.product + "/a"), .typed(Self.other + "/a"), .typed(Self.X + "/a"), .press])
            XCTAssertEqual(held(steps, [Self.X, "https://app.x.test"]), [Self.X, "https://app.x.test"], "\(end), and other pages")
        }
    }

    /// #3704: to the company's page and back to the service, which makes it blind, and out at `end`.
    private static func blind(_ end: String) -> [Step] { [.to(google + forA), .press, .to(third + "/company"), .via(google + "/acs"), .to(end)] }

    /// No login stood before. X only led to the service: by a redirect, by its page, or opened by an agent.
    func testASiteThatWasOnlyPassedThroughIsHeld() async throws {
        let out = Self.blind(Self.X + "/x")
        for (note, way) in [("a redirect", [.agent(Self.agents), .via(Self.X + "/go")]), ("its page", [.agent(Self.agents), .to(Self.X + "/go")]),
                            ("the person was on the page before", [.typed(Self.agents), .press, .via(Self.X + "/go")]),
                            ("they were at X once", [.typed(Self.X + "/a"), .press, .to(Self.agents), .via(Self.X + "/go")]),
                            ("an agent opens it", [.agent(Self.X + "/go", redirects: true)])] as [(String, [Step])] {
            try await assertWay(way + out, holds: [Self.X], of: [Self.X, Self.agents, Self.third], note)
        }
        try await assertWay([.agent(Self.agents), .via(Self.X + "/go"), .to(Self.google + Self.forA), .press, .to(Self.X + "/x")], holds: [], of: [Self.X], "not blind")
    }

    /// A1.
    func testOnlyThePersonBegins() async throws {
        let out = Self.blind(Self.product + "/back")
        for (note, way, isHeld) in [("their press", [.agent(Self.product + "/a"), .press], false), ("an agent's press", [.agent(Self.product + "/a"), .acts], true),
                                    ("theirs, then an agent's", [.agent(Self.product + "/a"), .press, .acts], true), ("typed", [.typed(Self.product + "/a")], false),
                                    ("typed, and sent there at once", [.typed(Self.product + "/a", redirects: true)], false)] as [(String, [Step], Bool)] {
            try await assertWay(way + out, holds: isHeld ? [Self.product] : [], of: [Self.product, Self.third], note)
        }
        // They look at what the service led to, and then sign in to it in a window from before. The way from that page is not that of the product they
        // pressed on, which nobody signed in for.
        let steps = try Steps(at: "about:blank")
        try await walks(steps, [.agent("https://docs.google.com/d")])
        let window = Steps(windowOf: steps)
        try await walks(window, [.to(Self.google + "/in")])
        try await walks(steps, [.agent(Self.product + "/a"), .press, .to(Self.google + Self.forA), .to(Self.agents)])
        try await walks(window, [.press])
        try await walks(steps, [.via(Self.google + Self.sso), .to(Self.product + "/x")])
        XCTAssertEqual(held(steps, [Self.product, Self.agents]), [Self.product], "begun anew")
        // The product's own sign-in is at another site, which nobody saw.
        try await assertWay([.agent(Self.product + "/a"), .press, .via(Self.other + "/begin"), .to(Self.google + Self.forA), .press, .to(Self.third + "/company"), .via(Self.google + "/acs"),
                             .via(Self.other + "/cb"), .to(Self.product + "/back")], holds: [Self.other], of: [Self.product, Self.other], "a broker")
    }

    /// An address that was typed and never came: a stop, and the old page that moves first.
    func testATypedAddressThatDidNotComeBeganNothing() async throws {
        for end in ["a stop", "the page moves"] {
            let steps = try Steps(at: "about:blank"), x = try XCTUnwrap(URL(string: Self.X + "/a"))
            try await walks(steps, [.typed(Self.agents)])
            steps.visits.personOpens(x)
            steps.opens(x, isAgents: false)
            XCTAssertTrue(steps.visits.goes(from: steps.page, to: x, inHistory: false))
            if end == "a stop" { steps.visits.moveEnds() }
            try await walks(steps, [.via(Self.X + "/go")] + Self.blind(Self.X + "/x"), end)
            XCTAssertEqual(held(steps, [Self.X]), [Self.X], end)
        }
    }

    /// A3.
    func testWhatAHeldPageLeadsToIsHeld() async throws {
        let atX: [Step] = Self.signedIn + [.agent(Self.agents), .via(Self.google + Self.sso), .to(Self.X + "/x")], all = [Self.X, Self.product, Self.other, Self.agents]
        try await assertWay(atX + [.via(Self.product + "/r"), .to(Self.other + "/y")], holds: [Self.X, Self.product, Self.other], of: all, "by itself")
        try await assertWay(atX + [.to(Self.okta + "/in"), .press, .to(Self.other + "/y")], holds: [Self.X, Self.other], of: all, "over another sign-in")
        try await assertWay(atX + [.press, .to(Self.other + "/y")], holds: [Self.X], of: all, "the person pressed")
        try await assertWay(atX + [.back(Self.agents)], holds: [Self.X], of: all, "a step back")
        try await assertWay(atX + [.agent(Self.other + "/y")], holds: [Self.X], of: all, "an agent's open")
        let steps = try Steps(at: "about:blank"), y = try XCTUnwrap(URL(string: Self.other + "/y"))
        try await walks(steps, atX)
        XCTAssertTrue(steps.visits.goes(from: steps.page, to: y, inHistory: false, isAllowed: true))
        XCTAssertEqual(held(steps, all), [Self.X], "the person allowed it")
    }

    /// sec-1 on #3704: the typed page came, so the visit that was set aside is over. Its page can have got a login after the removal.
    func testTheSitesOfAVisitThatWasSetAsideKeepALogin() async throws {
        let steps = try Steps(at: "about:blank"), visits = steps.visits, typed = try XCTUnwrap(URL(string: Self.product + "/typed"))
        try await steps.sets("typed", "www.product.test")
        try await walks(steps, [.typed(Self.agents), .to(Self.okta + Self.forA), .press, .to(Self.third + "/company"), .to(Self.okta + "/acs")])
        XCTAssertTrue(visits.isBlind)
        visits.personOpens(typed)
        steps.opens(typed, isAgents: false)
        XCTAssertTrue(visits.isAside)
        try await walks(steps, [.to(typed.absoluteString)])
        XCTAssertFalse(visits.isAside)
        let left = await steps.cookies()
        XCTAssertEqual(left, ["typed"], "the typed site keeps its own")
        try await walks(steps, [.agent(Self.agents), .via(Self.okta + Self.sso), .to(Self.X + "/x")])
        XCTAssertEqual(held(steps, [Self.X, Self.product]), [Self.X])
    }

    /// Section 4 of the design of #3705: none of them is stopped (`walks`), and so often the person is asked when Claude then uses the page.
    func testHowOftenTheRealWaysAsk() async throws {
        let claude = "https://claude.ai", mail = "https://mail.google.com", video = "https://www.youtube.com", wiki = "https://wiki.example.test", home = Self.okta + "/app/home"
        let all = [claude, mail, video, wiki, Self.product, Self.other, Self.third, "https://github.com"], over: [Step] = [.to(Self.google + Self.forA), .press]
        let ways: [(String, [Step], Int)] = [
            ("Google, then Gmail", Self.signedIn + [.to("https://myaccount.google.com/"), .typed(mail + "/mail"), .to(mail + "/mail/u/0")], 0),
            ("and another product of it", Self.signedIn + [.typed(video + "/", redirects: true), .via(Self.google + "/ServiceLogin"), .to(video + "/")], 0),
            ("Google, then claude.ai, typed", Self.signedIn + [.typed(claude + "/")] + over + [.to(claude + "/new")], 0),
            ("the same, which Claude opened and the person pressed", Self.signedIn + [.agent(claude + "/"), .press] + over + [.to(claude + "/new")], 0),
            ("the same, and Claude pressed", Self.signedIn + [.agent(claude + "/"), .acts] + over + [.to(claude + "/new")], 1),
            ("two accounts", Self.signedIn + [.to(Self.google + "/AddSession"), .press, .typed(claude + "/")] + over + [.to(claude + "/new")], 0),
            ("the company's page, three apps, typed again", [.typed(home), .press, .to(Self.product + "/1"), .typed(home), .press, .to(Self.other + "/2"), .typed(home), .to(Self.third + "/3")], 0),
            ("the same, back to it for the second", [.typed(home), .press, .to(Self.product + "/1"), .back(home), .press, .to(Self.other + "/2")], 1),
            ("a wiki's link to an app", [.typed(home), .press, .typed(wiki + "/a"), .press, .via(Self.okta + Self.sso), .to(Self.product + "/1")], 1),
            ("a tool's address at the service", Self.signedIn + [.agent(Self.google + Self.forA), .press, .to(Self.google + "/done")], 0),
            ("a tool's address at claude.ai over Google", Self.signedIn + [.agent(claude + "/oauth/authorize?" + Self.asksA)] + over + [.to(claude + "/oauth/code")], 0),
            ("the same, which ends at another page", Self.signedIn + [.agent(claude + "/oauth/authorize?" + Self.asksA)] + over + [.to(claude + "/done")], 1),
        ]
        for (note, way, asks) in ways {
            let steps = try Steps(at: "about:blank")
            try await walks(steps, way, note)
            let sites = held(steps, all)
            XCTAssertEqual(sites.count, asks, "\(note): \(sites)")
        }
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
