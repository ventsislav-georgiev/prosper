import AppKit
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class AskHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class AskRig {
    let blocks: WebBlocks, host = AskHost(), commands: WebBlockCommands, registry: ControlRegistry
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    var id = "w-none"
    /// Goes on top of the clock of the commands.
    var later: Duration = .zero
    /// Runs at every wait of a command, before the wait.
    var during: (@MainActor () async -> Void)?

    init(_ blocks: WebBlocks, _ pictures: URL) {
        self.blocks = blocks
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
        commands.pictures.root = pictures
        commands.clock = { [unowned self] in .now + later }
        commands.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: min(wait, .milliseconds(10)))
        }
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func block() throws -> WebBlock { try XCTUnwrap(blocks.blocks[id]) }
    func found() throws -> WebFoundSignIns { try block().found }
    func hosts() throws -> [String] { try found().hosts.map(\.host) }
    var question: WebQuestion? { commands.question(of: id) }

    /// In a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { ContinuousClock.now + .seconds(60) }
    }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": id]) { given, _ in given }, "from": "api"] as [String: Any]))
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

/// #3622: the sign-in hosts on no list, and the one question before an agent acts there. Every name leads to the row's own server.
@MainActor final class WebAgentAskTests: WebBlockTestCase {
    private static let login = "http://login.example.test", code = "http://code.example.test", app = "http://app.example.test", listed = "http://acme.okta-emea.com"
    private static let refused = ControlReply.failure("the person does not let you press or type on login.example.test: ask them to do it", code: "refused")
    private static let moved = "another page came, so nothing was sent"

    private static let page = """
    <!doctype html><meta charset=utf-8><title>Page</title>
    <style>body{margin:8px}input,button{display:block;margin:6px 0;width:400px;height:30px;font:20px Helvetica}</style>
    <form id=s onsubmit="return false"><input type=search id=q aria-label=Search></form>
    <form id=f onsubmit="return false"><input id=n aria-label=Name><input type=password id=p aria-label=Password><button type=button id=b aria-label=Enter>Enter</button></form>
    <input id=o autocomplete="section-a one-time-code" aria-label=Code>
    <button aria-label=Greet onclick="CLICKS++">Greet</button><script>var CLICKS=0,KEYS=0;addEventListener('keydown',()=>KEYS++)</script>
    """

    private func rig() throws -> AskRig { try rigAndSite().0 }
    private func rigAndSite() throws -> (AskRig, WebTestSite) {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), proxy = try server(site), r = AskRig(blocks(proxy.proxy), tempDir("ask"))
        site.page("/page", Self.page)
        site.redirect("/go", to: Self.app + "/page")
        addTeardownBlock { @MainActor in
            r.during = nil
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        return (r, site)
    }

    private func opens(_ r: AskRig, _ address: String, isNew: Bool = false, line: UInt = #line) async throws {
        var args: [String: Any] = ["url": address]
        args["block"] = isNew || r.id == "w-none" ? nil : r.id
        let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": args, "from": "api"] as [String: Any]))
        guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { return XCTFail("\(reply)", line: line) }
        r.id = id
        try r.show()
    }

    /// As a script of the page does it. `to` may redirect.
    private func moves(_ r: AskRig, _ address: String, at host: String, line: UInt = #line) async throws {
        let block = try r.block()
        _ = await js(block.view, "location.href='\(address)',1")
        // #3629: a command while a sign-in is being removed is told "busy".
        let isThere = await until { block.shownHost == host && !block.view.isLoading && block.visits?.clearing == nil }
        XCTAssertTrue(isThere, "\(address) did not come: \(block.address)", line: line)
    }

    /// The person's text, by the way the emoji panel and AutoFill of macOS take: no key event.
    private func types(_ r: AskRig, _ field: String, line: UInt = #line) async throws {
        let view = try r.view()
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view), line: line)
        _ = await js(view, "(document.getElementById('\(field)').focus(),1)")
        try XCTUnwrap(view as? any NSTextInputClient, line: line).insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        let isIn = await until { await self.js(view, "document.getElementById('\(field)').value") == "abc" }
        XCTAssertTrue(isIn, "the text did not come", line: line)
        r.window.makeFirstResponder(nil)
        r.window.personAsks = false
    }

    private func givesBack(_ r: AskRig, line: UInt = #line) { XCTAssertTrue(r.commands.giveBack(r.id), line: line) }

    /// Typed on the sign-in page, went on by a redirect, given back, and the agent is on the sign-in page again.
    private func signedIn(_ r: AskRig, isNew: Bool = false, line: UInt = #line) async throws {
        try await opens(r, Self.login + "/page", isNew: isNew, line: line)
        try await types(r, "p", line: line)
        try await moves(r, "/go", at: "app.example.test", line: line)
        givesBack(r, line: line)
        XCTAssertEqual(try r.hosts(), ["login.example.test"], line: line)
        try await opens(r, Self.login + "/page", line: line)
    }

    private func asked(_ r: AskRig, line: UInt = #line) async throws -> WebQuestion {
        let isAsked = await until { r.question != nil }
        XCTAssertTrue(isAsked, "no question", line: line)
        return try XCTUnwrap(r.question, line: line)
    }

    private func click(_ r: AskRig, _ name: String = "Greet", line: UInt = #line) async throws -> Task<ControlReply, any Error> {
        let ref = try await r.send("web.snapshot").ref(name, line: line)
        return Task { @MainActor in try await r.send("web.click", ["ref": ref]) }
    }

    private func clicks(_ r: AskRig) async throws -> String { await js(try r.view(), "CLICKS") }

    // MARK: the question

    func testAskedOnceThenFreeAndReadingNeverAsks() async throws {
        let r = try rig(), told = WebBox(0)
        r.commands.questioned = { told.value += 1 }
        try await signedIn(r)
        for (name, args) in [("web.snapshot", [:]), ("web.screenshot", [:]), ("web.console", [:]), ("web.wait", ["text": "Greet", "timeout": 1])] as [(String, [String: Any])] {
            let reply = try await r.send(name, args)
            XCTAssertEqual(reply.ok, true, "\(name): \(reply)")
        }
        XCTAssertNil(r.question)
        XCTAssertEqual(told.value, 0)

        let first = try await click(r), question = try await asked(r)
        XCTAssertEqual(question.host, "login.example.test")
        let other = try await r.send("web.click", ["ref": "s1:e1"])
        XCTAssertEqual(other.code, "busy", "two at once: \(other)")
        XCTAssertEqual(r.question, question, "one question")
        let before = try await clicks(r)
        XCTAssertEqual(before, "0")
        XCTAssertFalse(r.commands.answer(question.number + 1, true, of: r.id), "another one's answer")
        XCTAssertTrue(r.commands.answer(question.number, true, of: r.id))
        let done = try await first.value, after = try await clicks(r)
        XCTAssertEqual(done["done"], .bool(true), "\(done)")
        XCTAssertEqual(after, "1")
        XCTAssertEqual(told.value, 2, "it came and went")
        let second = try await click(r).value
        XCTAssertEqual(second["done"], .bool(true), "\(second)")
        XCTAssertEqual(told.value, 2, "not asked again")

        // The answer is that of one block.
        try await signedIn(r, isNew: true)
        let there = try await click(r), again = try await asked(r)
        XCTAssertNotEqual(again.number, question.number)
        r.commands.answer(again.number, false, of: r.id)
        let no = try await there.value
        XCTAssertEqual(no, Self.refused)
    }

    func testDontAllowHoldsUntilThePersonTakesItBack() async throws {
        let r = try rig()
        try await signedIn(r)
        let first = try await click(r), question = try await asked(r)
        r.commands.answer(question.number, false, of: r.id)
        let no = try await first.value, told = WebBox(0)
        XCTAssertEqual(no, Self.refused)
        r.commands.questioned = { told.value += 1 }
        let again = try await click(r).value, steps = try await r.send("web.steps", ["steps": [["type": ["key": "enter"]]]])
        XCTAssertEqual([again, steps], [Self.refused, Self.refused])
        XCTAssertEqual(told.value, 0, "no new question")
        let none = try await clicks(r)
        XCTAssertEqual(none, "0")
        XCTAssertEqual(r.commands.refusedHost(of: r.id), "login.example.test")
        try await opens(r, Self.app + "/page")
        XCTAssertNil(r.commands.refusedHost(of: r.id))
        let free = try await click(r).value
        XCTAssertEqual(free["done"], .bool(true), "\(free)")
        try await opens(r, Self.login + "/page")
        r.commands.allow("login.example.test", in: r.id)
        XCTAssertNil(r.commands.refusedHost(of: r.id))
        let goes = try await click(r).value
        XCTAssertEqual(goes["done"], .bool(true), "\(goes)")
    }

    func testThePageMovesWhileItWaits() async throws {
        let r = try rig()
        try await signedIn(r)
        let first = try await click(r)
        _ = try await asked(r)
        try await moves(r, "/go", at: "app.example.test")
        let gone = try await first.value
        XCTAssertTrue("\(gone)".contains(Self.moved), "\(gone)")
        XCTAssertNil(r.question)

        // After the Allow and before the command goes on: a key names no element, so nothing but this stops it.
        try await opens(r, Self.login + "/page")
        let view = try r.view(), input = view.input
        r.during = { [weak r] in
            guard let r, let question = r.question else { return }
            let documents = input.documents
            r.commands.answer(question.number, true, of: r.id)
            try? await self.moves(r, "/go", at: "app.example.test")
            _ = await self.until { input.documents > documents }
        }
        let late = try await r.send("web.type", ["key": "enter"]), keys = await js(view, "KEYS")
        r.during = nil
        XCTAssertTrue("\(late)".contains(Self.moved), "\(late)")
        XCTAssertEqual(keys, "0")
    }

    /// The page leaves for such a host after the command was let through and before the button goes down.
    func testThePageLeavesForSuchAHostBeforeTheClick() async throws {
        let r = try rig()
        try await opens(r, Self.app + "/page")
        try r.block().startsSignedIn(on: ["login.example.test"])
        let view = try r.view(), away = URLRequest(url: try XCTUnwrap(URL(string: Self.login + "/never")))
        view.input.pause = { wait in
            view.load(away)
            try? await Task.sleep(for: wait)
        }
        let no = try await click(r).value, none = try await clicks(r)
        XCTAssertEqual(no.ok, false, "\(no)")
        XCTAssertEqual(none, "0")
        XCTAssertNil(r.question)
        view.stopLoading()
    }

    func testNoAnswerInTimeAndTheQuestionStays() async throws {
        let r = try rig()
        try await signedIn(r)
        let first = try await click(r), question = try await asked(r)
        r.later = .seconds(61)
        let late = try await first.value
        XCTAssertEqual(late.code, "deadline", "\(late)")
        XCTAssertTrue("\(late)".contains("has not answered yet"), "\(late)")
        XCTAssertEqual(r.question, question)

        let ref = try await r.send("web.snapshot").ref("Greet"), steps = Task { @MainActor in try await r.send("web.steps", ["steps": [["click": ref], ["click": ref]]]) }
        let runs = await until { r.commands.owners[r.id]?.running != nil }
        XCTAssertTrue(runs)
        r.later += .seconds(61)
        let stopped = try await steps.value, none = try await clicks(r)
        XCTAssertEqual(stopped.code, "deadline", "\(stopped)")
        XCTAssertTrue("\(stopped)".contains("has not answered yet"), "\(stopped)")
        XCTAssertEqual(none, "0")
        XCTAssertEqual(r.question, question, "the same one")
        r.commands.answer(question.number, true, of: r.id)
        let both = try await r.send("web.steps", ["steps": [["click": ref], ["click": ref]]])
        XCTAssertEqual(both["steps"], .number(2), "\(both)")
    }

    func testThePersonTakesThePageOrTheBlockCloses() async throws {
        let r = try rig()
        try await signedIn(r)
        let first = try await click(r)
        _ = try await asked(r)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: try r.view().convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        try r.view().input.noted(event)
        XCTAssertNil(r.question)
        let taken = try await first.value
        XCTAssertEqual(taken.code, "busy", "\(taken)")
        givesBack(r)
        let second = try await click(r)
        _ = try await asked(r)
        r.blocks.close(r.id)
        let closed = try await second.value
        XCTAssertEqual(closed.ok, false, "\(closed)")
        XCTAssertNil(r.question)

        // A page of the person that they do not share any more.
        guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: Self.login + "/page") else { return XCTFail("not loaded") }
        r.id = id
        try r.show()
        r.commands.setShared(true, for: id)
        try r.block().startsSignedIn(on: ["login.example.test"])
        let third = try await click(r)
        _ = try await asked(r)
        r.commands.setShared(false, for: id)
        r.commands.setShared(true, for: id)
        let ended = try await third.value
        XCTAssertEqual(ended.ok, false, "\(ended)")
        XCTAssertNil(r.question)
    }

    // MARK: what is noted

    func testWhatIsNoSignIn() async throws {
        let r = try rig()
        try await opens(r, Self.login + "/page")
        try await moves(r, "/go", at: "app.example.test")
        XCTAssertEqual(try r.hosts(), [], "nothing typed")

        try await opens(r, Self.login + "/page")
        try await types(r, "q")
        XCTAssertNil(try r.found().typedOn, "a search field")
        givesBack(r)

        try await types(r, "p")
        XCTAssertEqual(try r.found().typedOn, "login.example.test", "the control")
        givesBack(r)
        let acts = try await click(r).value
        XCTAssertEqual(acts["done"], .bool(true), "\(acts)")
        try await moves(r, "/go", at: "app.example.test")
        XCTAssertEqual(try r.hosts(), [], "the agent acted in between")

        try await opens(r, Self.login + "/page")
        try await types(r, "p")
        let went = await r.commands.go(r.id, to: Self.app + "/page")
        XCTAssertEqual(went, .loaded(r.id))
        XCTAssertEqual(try r.hosts(), [], "the person gave a new address")
    }

    func testTheAgentsOwnTextIsNotThePersons() async throws {
        let r = try rig()
        try await opens(r, Self.login + "/page")
        for isKeys in [false, true] {
            let ref = try await r.send("web.snapshot").ref("Password"), typed = try await r.send("web.type", ["ref": ref, "text": "abc", "keys": isKeys])
            XCTAssertEqual(typed["done"], .bool(true), "\(typed)")
        }
        let text = await js(try r.view(), "document.getElementById('p').value.length")
        XCTAssertEqual(text, "6")
        XCTAssertNil(try r.found().typedOn)
        try await moves(r, "/go", at: "app.example.test")
        XCTAssertEqual(try r.hosts(), [])
    }

    /// A code on the second host, and the button of a form that holds a password.
    func testASecondHostInARowAndTheUseOfAForm() async throws {
        let r = try rig()
        try await opens(r, Self.login + "/page")
        let view = try r.view(), place = await js(view, "(r=>r.x+r.width/2+','+(r.y+r.height/2))(document.getElementById('b').getBoundingClientRect())").split(separator: ",").compactMap { Double($0) }
        let x = try XCTUnwrap(place.first), y = try XCTUnwrap(place.last)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        let isNoted = await until { (try? r.found().typedOn) == "login.example.test" }
        XCTAssertTrue(isNoted, "the form was used")
        try await moves(r, Self.code + "/page", at: "code.example.test")
        try await types(r, "o")
        try await moves(r, "/go", at: "app.example.test")
        XCTAssertEqual(try r.hosts(), ["login.example.test", "code.example.test"])
    }

    func testAListedHostKeepsItsOwnRule() async throws {
        let r = try rig()
        try await opens(r, Self.listed + "/page")
        try await types(r, "p")
        try await moves(r, "/go", at: "app.example.test")
        givesBack(r)
        XCTAssertEqual(try r.hosts(), [])
        try await opens(r, Self.listed + "/page")
        let no = try await click(r).value
        XCTAssertEqual(no, .failure("the person signs in here: say what to press and they do it", code: "invalid"))
        XCTAssertNil(r.question)
    }

    // MARK: where a sign-in led (#3704)

    private static let x = "http://www.x.test", besideX = "http://app.x.test"

    /// The person signed in at the listed service, whose address they typed, and shares the page.
    private func standing(_ r: AskRig, line: UInt = #line) async throws {
        guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: Self.listed + "/page") else { return XCTFail("not loaded", line: line) }
        r.id = id
        try r.show()
        r.commands.setShared(true, for: id)
        try presses(r)
        givesBack(r, line: line)
    }

    private func presses(_ r: AskRig) throws {
        let view = try r.view()
        view.input.noted(try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: view.convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }

    private func heldRig() throws -> (AskRig, WebTestSite) {
        let (r, site) = try rigAndSite()
        site.redirect("/sso", to: Self.x + "/page")
        site.page("/way", "<!doctype html><title>Way</title><button aria-label=Go onclick=\"location.href='\(Self.listed)/sso'\">Go</button>")
        return (r, site)
    }

    private func opening(_ r: AskRig, _ address: String) async throws -> ControlReply { try await r.send("web.open", ["url": address]) }

    /// Each way of an agent to it asks, all of them the one question. Each host has its own.
    func testAHeldSiteIsAskedOnceForEachHost() async throws {
        let (r, _) = try heldRig()
        try await standing(r)
        let came = try await opening(r, Self.listed + "/sso"), question = try await asked(r)
        XCTAssertEqual(came["state"], .string("loaded"), "\(came)")
        XCTAssertEqual(came["title"], .string(""))
        XCTAssertEqual(came["reason"], .string(WebBlockCommands.unansweredHeld("www.x.test").message))
        XCTAssertEqual([question.host, "\(question.isHeld)"], ["www.x.test", "true"])
        let shut = ControlReply.failure(WebBlockCommands.unansweredHeld("www.x.test").message, code: "deadline"), visits = try r.block().visits
        func rests() async { _ = await until { visits?.clearing == nil } }   // a command is told "busy" in that time
        await rests()
        for (name, args) in [("web.snapshot", [:]), ("web.screenshot", [:]), ("web.console", [:]), ("web.wait", ["text": "Greet", "timeout": 1]), ("web.reload", [:]), ("web.click", ["ref": "s1:e1"]),
                             ("web.type", ["key": "enter"]), ("web.choose", ["ref": "s1:e1", "options": ["a"]]), ("web.steps", ["steps": [["type": ["key": "enter"]]]]),
                             ("web.open", ["url": Self.x + "/other"])] as [(String, [String: Any])] {
            let reply = try await r.send(name, args)
            XCTAssertEqual(reply, shut, name)
            await rests()
            XCTAssertEqual(r.question, question, "\(name): one question")
        }
        let listed = try await r.send("web.list")
        XCTAssertFalse("\(listed)".contains("Page"), "\(listed)")

        // A step back to it.
        let went = await r.commands.go(r.id, to: Self.app + "/page")
        XCTAssertEqual(went, .loaded(r.id))
        XCTAssertNil(r.question, "another page is there")
        let free = try await r.send("web.snapshot")
        XCTAssertEqual(free.ok, true, "\(free)")
        XCTAssertTrue(r.commands.back(r.id))
        let block = try r.block(), isBack = await until { block.shownHost == "www.x.test" && !block.view.isLoading }
        XCTAssertTrue(isBack)
        await rests()
        let again = try await r.send("web.snapshot"), second = try await asked(r)
        XCTAssertEqual(again, shut)

        XCTAssertTrue(r.commands.answer(second.number, true, of: r.id))
        try r.view().input.now = { ContinuousClock.now + .seconds(120) }   // long after their step back
        let read = try await r.send("web.snapshot"), acts = try await click(r).value
        XCTAssertEqual(read.ok, true, "\(read)")
        XCTAssertEqual(acts["done"], .bool(true), "\(acts)")
        _ = await js(block.view, "console.log('from here on'),1")
        let hears = await until { (try? await r.send("web.console")).map { "\($0)".contains("from here on") } == true }
        XCTAssertTrue(hears, "the console is open too")
        XCTAssertNil(r.question, "not asked again")
        try await moves(r, "http://www.y.test/page", at: "www.y.test")
        let next = try await r.send("web.snapshot")
        XCTAssertEqual(next.ok, true, "what an allowed page leads to is not held: \(next)")

        // The cookies of the site are at its other hosts too.
        let other = try await opening(r, Self.besideX + "/page"), third = try await asked(r)
        XCTAssertEqual(other.code, "deadline", "\(other)")
        XCTAssertEqual(third.host, "app.x.test")
        r.commands.answer(third.number, false, of: r.id)
        let no = try await opening(r, Self.besideX + "/page")
        XCTAssertEqual(no, .failure(WebBlockCommands.refusesHeld("app.x.test").message, code: "refused"))
        XCTAssertNil(r.question)
        let typed = await r.commands.go(r.id, to: Self.besideX + "/page")
        XCTAssertEqual(typed, .loaded(r.id))
        XCTAssertEqual(r.commands.refusedHost(of: r.id), "app.x.test")
        r.commands.allow("app.x.test", in: r.id)
        XCTAssertNil(r.commands.refusedHost(of: r.id))
        let open = try await r.send("web.snapshot")
        XCTAssertEqual(open.ok, true, "\(open)")
    }

    /// Nobody is asked about a page they have themselves. The person pressed on the site before, and then the agent did, which leads over the service
    /// back to it: that is answered without a word of the page.
    func testAHeldPageThePersonHasAsksNothing() async throws {
        let (r, _) = try heldRig()
        try await standing(r)
        let way = try await opening(r, Self.x + "/way")
        XCTAssertEqual(way["state"], .string("loaded"), "\(way)")
        try presses(r)
        givesBack(r)
        try r.view().input.now = { ContinuousClock.now + .seconds(120) }
        let sent = try await click(r, "Go").value, block = try r.block()
        XCTAssertEqual(sent["done"], .bool(true), "\(sent)")
        XCTAssertFalse("\(sent)".contains("Greet"), "\(sent)")
        let isThere = await until { block.shown?.path() == "/page" && !block.view.isLoading }
        XCTAssertTrue(isThere, "it is not stopped")
        _ = await until { block.visits?.clearing == nil }
        try presses(r)
        XCTAssertNil(r.question)
        let busy = try await r.send("web.snapshot")
        XCTAssertEqual(busy.code, "busy", "\(busy)")
        XCTAssertNil(r.question)
        givesBack(r)
        let shut = try await r.send("web.snapshot"), question = try await asked(r)
        XCTAssertEqual(shut.code, "deadline", "\(shut)")
        XCTAssertEqual(question.host, "www.x.test")
    }

    // MARK: alone

    func testTheHostsOfOneBlock() {
        let f = WebFoundSignIns()
        for i in 0...32 {
            f.typed(on: "h\(i).example.test", now: "h\(i).example.test")
            f.moved(to: "app.example.test")
        }
        XCTAssertEqual(f.hosts.count, 32)
        XCTAssertEqual([f.hosts.first?.host, f.hosts.last?.host], ["h1.example.test", "h32.example.test"])
        f.typed(on: "late.example.test", now: "app.example.test")
        XCTAssertEqual(f.hosts.last?.host, "late.example.test", "the word of it came after the next page")
        f.answers(false, on: "late.example.test")
        f.adds("late.example.test")
        XCTAssertEqual(f.answer(for: "late.example.test"), .no, "typed there again")
        f.typed(on: "a.example.test", now: "a.example.test")
        f.moved(to: nil)
        XCTAssertEqual(f.typedOn, "a.example.test", "not known yet where it goes")
        for host in ["github.com", "gitlab.com", "accounts.google.com", "acme.okta.com"] { XCTAssertTrue(WebAgentHosts.isListed(host), host) }
        for host in ["login.example.com", "okta.com", "agithub.com"] { XCTAssertFalse(WebAgentHosts.isListed(host), host) }
    }

    func testAKeptSignInStartsWithTheMark() async throws {
        let r = try rig()
        try await opens(r, Self.app + "/page")
        let block = try r.block()
        block.startsSignedIn(on: ["login.example.test"])
        XCTAssertTrue(block.personSignedIn)
        XCTAssertEqual(block.found.answer(for: "login.example.test"), WebFoundSignIns.Answer.none)
        block.startsSignedIn(on: ["acme.okta-emea.com"])
        XCTAssertTrue(block.personSignedIn)
        XCTAssertEqual(block.found.hosts.count, 1)
    }

    /// The login and the site are one host: no question, but a page there that gives rights to another program is the person's.
    func testAPasswordOnAnyHostKeepsItsRightsPagesForThePerson() async throws {
        let r = try rig(), no = ControlReply.failure("the person signs in here: say what to press and they do it", code: "invalid")
        try await opens(r, Self.login + "/page")
        try await types(r, "p")
        let isMarked = await until { (try? r.block().personSignedIn) == true }
        XCTAssertTrue(isMarked)
        givesBack(r)
        let acts = try await click(r).value
        XCTAssertEqual(acts["done"], .bool(true), "\(acts)")
        try await opens(r, Self.login + "/page?client_id=1&redirect_uri=x")
        let asks = try await click(r).value
        XCTAssertEqual(asks, no)
        try await opens(r, Self.login + "/page")
        let free = try await click(r).value
        XCTAssertEqual(free["done"], .bool(true), "\(free)")
        XCTAssertNil(r.question)
    }

    func testAHostIsOneWithItsDotAtTheEnd() throws {
        for (host, kept) in [("Login.Example.test.", "login.example.test"), ("xn--bcher-kva.example", "xn--bcher-kva.example")] {
            XCTAssertEqual(WebAgentHosts.plain(host), kept)
            XCTAssertEqual(try WebAgentHosts.host(of: XCTUnwrap(URL(string: "http://\(host)/page"))), kept)
        }
        XCTAssertNil(WebAgentHosts.plain("."))
    }
}
