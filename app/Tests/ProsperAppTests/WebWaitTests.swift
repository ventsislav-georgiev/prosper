import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class WaitHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class WaitRig {
    let blocks: WebBlocks, host = WaitHost(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    /// The first block.
    var id = "w-none"
    /// How far the clock of the commands is ahead. `isFast`: every wait of a command passes at once and only moves that clock.
    var ahead: Duration = .zero, isFast = false
    /// Runs at every wait of a command, before it.
    var during: (@MainActor () async -> Void)?

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer) {
        (self.blocks, self.site, self.server) = (blocks, site, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
        commands.clock = { [weak self] in ContinuousClock.now + (self?.ahead ?? .zero) }
        commands.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            if self?.isFast == true {
                self?.ahead += wait
                try? await Task.sleep(for: .milliseconds(1))
            } else {
                try? await Task.sleep(for: wait)
            }
        }
    }

    /// Puts the page in a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show(_ id: String) throws {
        let view = try view(id), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { ContinuousClock.now + .seconds(60) }
    }

    func view(_ id: String? = nil) throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id ?? self.id) as? WebBlockView) }
    func reader(_ id: String? = nil) throws -> WebReader { try XCTUnwrap(commands.owners[id ?? self.id]).reader(of: view(id)) }

    /// On the first block unless `args` names another.
    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        let args = args.merging(["block": id]) { given, _ in given }
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any]))
    }

    /// As one the clock runs away for.
    func fast(_ args: [String: Any]) async throws -> ControlReply {
        isFast = true
        defer { isFast = false }
        return try await send("web.wait", args)
    }

    /// A button of the person that the page itself never gets.
    func takes() throws {
        try view().input.noted(XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: try view().convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }
}

private extension ControlReply {
    var keys: [String] { if case .object(let o)? = result { o.keys.sorted() } else { [] } }
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    var news: [String: ControlJSON]? { if case .object(let o)? = self["changes"] { o } else { nil } }
    var waited: Double { if case .number(let n)? = self["waited"] { n } else { -1 } }
    func told(_ list: String) -> [[String: ControlJSON]] {
        guard case .array(let all)? = news?[list] else { return [] }
        return all.compactMap { if case .object(let o) = $0 { o } else { nil } }
    }
    /// The ref of the node with that label, or that text, in a snapshot or under `added`.
    func ref(_ name: String, line: UInt = #line) -> String {
        var nodes = told("added")
        if case .array(let all)? = self["nodes"] { nodes += all.compactMap { if case .object(let o) = $0 { o } else { nil } } }
        for node in nodes where node["label"] == .string(name) || node["text"] == .string(name) {
            if case .string(let ref)? = node["ref"] { return ref }
        }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #2795: web.wait.
@MainActor final class WebWaitTests: WebBlockTestCase {
    private static let page = """
    <!doctype html><meta charset=utf-8><title>one</title><style>body{margin:8px}button{display:block;width:200px;height:30px}</style>
    <button id=b aria-label=Greet onclick="N++;p.textContent='Greeted '+N">x</button><p id=p>First words</p><p id=q>Second words</p><a id=a href=/two>Next</a>
    <p>Your <b>wo</b>rk is<br>sa<i>v</i>ed
       now</p><input aria-label=Name value="Ada L"><input id=pw type=password aria-label=Secret value=hunter7>
    <div style="display:none">Behind words</div><p data-note="Noted words">x</p>
    <iframe src=/inner></iframe><div id=h></div><script>var N=0;h.attachShadow({mode:'open'}).innerHTML='<p>Shadow words</p>'</script>
    """

    private func rig(line: UInt = #line) async throws -> WaitRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), r = WaitRig(blocks: blocks(proxy.proxy), site: site, server: local)
        site.page("/one", Self.page)
        site.page("/two", "<!doctype html><title>two</title><p>Other page</p>")
        site.page("/inner", "<!doctype html><p>Inner words</p>")
        addTeardownBlock { @MainActor in
            r.during = nil
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        r.id = try await open(r, line: line)
        try r.show(r.id)
        return r
    }

    private func open(_ r: WaitRig, line: UInt = #line) async throws -> String {
        let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": r.server.url("/one")], "from": "api"] as [String: Any]))
        guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { XCTFail("\(reply)", line: line); return "w-none" }
        return id
    }

    /// A wait that has looked at the page and found nothing yet.
    private func starts(_ r: WaitRig, _ args: [String: Any], line: UInt = #line) async throws -> Task<ControlReply, any Error> {
        let id = args["block"] as? String, reader = try r.reader(id), before = reader.calls
        let task = Task { @MainActor in try await r.send("web.wait", args) }
        let looked = await until(.seconds(5)) { reader.calls > before }
        XCTAssertTrue(looked, "\(args)", line: line)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(r.commands.owners[id ?? r.id]?.running != nil, "over too early: \(args)", line: line)
        return task
    }

    private func assertMet(_ reply: ControlReply, _ met: Bool = true, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply["met"], .bool(met), "\(note) \(reply)", line: line)
        XCTAssertTrue(reply["taken"] == nil, "\(note) \(reply)", line: line)
    }

    // MARK: a text

    func testATextThatIsThere() async throws {
        let r = try await rig()
        for text in ["First words", "fIRST   wORDS", " first\nwords ", "your work is saved now", "Greet", "ada l", "Inner words", "Shadow words"] {
            let reply = try await r.fast(["text": text])
            assertMet(reply, true, text)
            XCTAssertLessThan(reply.waited, 1, text)
            XCTAssertEqual(reply.keys, ["address", "loading", "met", "waited"], "nothing was told yet, so there are no changes: \(reply)")
        }
    }

    func testATextThatNoSnapshotTellsIsNeverMet() async throws {
        let r = try await rig()
        _ = try await r.send("web.snapshot")
        for text in ["hunter7", "Behind words", "Noted words", "data-note", "First words Second words"] {
            let reply = try await r.fast(["text": text, "timeout": 2])
            assertMet(reply, false, text)
            XCTAssertFalse("\(reply)".contains(text), "\(reply)")
        }
        // A letter that only the password has.
        assertMet(try await r.fast(["text": "7", "timeout": 2]), false)
        _ = await js(try r.view(), "pw.type='text'")
        assertMet(try await r.fast(["text": "hunter7", "timeout": 2]), false, "shown by the page later")
    }

    func testATextThatComes() async throws {
        let r = try await rig(), seen = try await r.send("web.snapshot"), greet = seen.ref("Greet"), view = try r.view()
        let waits = try await starts(r, ["text": "all saved"])
        _ = await js(view, "document.body.append(Object.assign(document.createElement('button'),{textContent:'All saved',onclick(){N=40}}))")
        let reply = try await waits.value
        assertMet(reply)
        XCTAssertGreaterThan(reply.waited, 0.1)
        XCTAssertLessThan(reply.waited, 10)
        XCTAssertEqual((reply.waited * 10).rounded() / 10, reply.waited)
        XCTAssertEqual(reply.told("added").map { $0["label"] ?? $0["text"] }, [.string("All saved")], "\(reply)")
        XCTAssertEqual(reply.news?["settled"], .bool(true), "\(reply)")
        // The new ref is good, and what was told is not told again.
        let next = try await r.send("web.click", ["ref": reply.ref("All saved")])
        XCTAssertEqual(next["done"], .bool(true), "\(next)")
        XCTAssertEqual(next.told("added").count, 0, "\(next)")
        let clicked = await js(view, "N")
        XCTAssertEqual(clicked, "40")
        let old = try await r.send("web.click", ["ref": greet])
        XCTAssertEqual(old.told("changed").compactMap { $0["text"] }, [.string("Greeted 41")], "\(old)")
    }

    func testATextOnThePageThatComesNext() async throws {
        let r = try await rig()
        _ = try await r.send("web.snapshot")
        let waits = try await starts(r, ["text": "other page"])
        _ = await js(try r.view(), "a.click()")
        let reply = try await waits.value
        assertMet(reply)
        XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(reply)")
    }

    /// The window is never on screen, so this holds for the other rows too; here there is none.
    func testAPageInNoWindow() async throws {
        let r = try await rig(), view = try r.view()
        view.removeFromSuperview()
        let waits = try await starts(r, ["text": "changed"])
        _ = await js(view, "p.textContent='Changed'")
        assertMet(try await waits.value)
    }

    // MARK: anything, and the end of the time

    func testAnythingOther() async throws {
        let r = try await rig(), none = try await r.send("web.wait")
        XCTAssertEqual(none.code, "invalid", "\(none)")
        XCTAssertTrue(none.error?.contains("take a snapshot first") == true, "\(none)")
        _ = try await r.send("web.snapshot")
        assertMet(try await r.fast(["timeout": 2]), false, "nothing is other")
        let waits = try await starts(r, [:])
        _ = await js(try r.view(), "p.textContent='Changed'")
        let reply = try await waits.value
        assertMet(reply)
        XCTAssertEqual(reply.told("changed").compactMap { $0["text"] }, [.string("Changed")], "\(reply)")
        assertMet(try await r.fast(["timeout": 2]), false, "that was told")
        _ = await js(try r.view(), "q.remove()")
        let gone = try await r.fast([:])
        assertMet(gone)
        XCTAssertLessThan(gone.waited, 1)
    }

    func testTheTimeOverIsNoErrorAndTellsTheChanges() async throws {
        let r = try await rig(), reader = try r.reader()
        _ = try await r.send("web.snapshot")
        _ = await js(try r.view(), "p.textContent='Changed'")
        let before = reader.calls, reply = try await r.fast(["text": "never there", "timeout": 60])
        assertMet(reply, false)
        XCTAssertEqual(reply.told("changed").compactMap { $0["text"] }, [.string("Changed")], "\(reply)")
        XCTAssertGreaterThanOrEqual(reply.waited, 60)
        XCTAssertLessThan(reply.waited, 63, "the command line gives up after 70 s")
        // One each half second, and those of the end.
        XCTAssertLessThanOrEqual(reader.calls - before, 131)
        XCTAssertGreaterThanOrEqual(reader.calls - before, 25)
        let short = try await r.fast(["text": "never there"])
        XCTAssertGreaterThanOrEqual(short.waited, 20)
        XCTAssertLessThan(short.waited, 23)
    }

    func testHowOftenThePageIsLookedAt() {
        XCTAssertEqual(WebBlockCommands.waitGap(after: .milliseconds(3)), .milliseconds(500))
        XCTAssertEqual(WebBlockCommands.waitGap(after: .milliseconds(50)), .seconds(1))
        XCTAssertEqual(WebBlockCommands.waitGap(after: .milliseconds(400)), .seconds(2))
    }

    // MARK: an element that goes

    func testAnElementIsGone() async throws {
        for (way, change) in [("removed", "p.remove()"), ("not shown", "p.style.display='none'"), ("another page", "a.click()")] {
            let r = try await rig(), seen = try await r.send("web.snapshot"), ref = seen.ref("First words")
            _ = await js(try r.view(), "p.textContent='Now others'")
            assertMet(try await r.fast(["gone": ref, "timeout": 2]), false, "it only says something else")
            let waits = try await starts(r, ["gone": ref])
            _ = await js(try r.view(), change)
            let reply = try await waits.value
            assertMet(reply, true, way)
            XCTAssertLessThan(reply.waited, 15, way)
            if way == "another page" { XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(reply)") } else { XCTAssertEqual(reply["changes"].map { "\($0)".contains("gone") }, true, "\(reply)") }
            r.blocks.closeAll()
        }
    }

    func testARefThatIsNotGood() async throws {
        let r = try await rig(), seen = try await r.send("web.snapshot"), ref = seen.ref("First words")
        for wrong in ["s1:e999999", "s999999999:e1", "p", ""] {
            let reply = try await r.send("web.wait", ["gone": wrong])
            XCTAssertEqual(reply.code, "conflict", "\(wrong) \(reply)")
        }
        _ = await js(try r.view(), "p.remove()")
        assertMet(try await r.fast(["gone": ref]))
        _ = try await r.send("web.open", ["url": r.server.url("/two")])
        let old = try await r.send("web.wait", ["gone": ref])
        XCTAssertEqual(old.code, "conflict", "\(old)")
    }

    // MARK: another page

    func testAnotherPageHasLoaded() async throws {
        let r = try await rig()
        assertMet(try await r.fast(["loaded": true]), true, "no page was told of yet")
        _ = try await r.send("web.snapshot")
        _ = await js(try r.view(), "history.pushState(1,'','/one?step=2')")
        assertMet(try await r.fast(["loaded": true, "timeout": 2]), false, "the same page")
        let waits = try await starts(r, ["loaded": true])
        _ = await js(try r.view(), "a.click()")
        let reply = try await waits.value
        assertMet(reply)
        XCTAssertEqual(reply["loading"], .bool(false), "\(reply)")
        XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(reply)")
        let again = try await r.fast(["loaded": true])
        assertMet(again, true, "it is so already")
        XCTAssertLessThan(again.waited, 1)
        _ = try await r.send("web.snapshot")
        assertMet(try await r.fast(["loaded": true, "timeout": 2]), false, "told of by the snapshot")
    }

    func testAPageThatStillLoadsIsNotThere() async throws {
        let r = try await rig()
        r.site.page("/slow", "<!doctype html><title>slow</title><p>Slow words</p><img src=/never>")
        _ = try await r.send("web.snapshot")
        _ = await js(try r.view(), "a.href='/slow',a.click()")
        let there = await until(.seconds(5)) { r.blocks.state(of: r.id)?.title == "slow" }
        XCTAssertTrue(there)
        let reply = try await r.fast(["loaded": true, "timeout": 2])
        assertMet(reply, false)
        XCTAssertEqual(reply["loading"], .bool(true), "\(reply)")
        assertMet(try await r.fast(["text": "slow words"]), true, "a text does not wait for the pictures")
    }

    // MARK: the person

    func testThePersonGivesThePageBack() async throws {
        let r = try await rig(), reader = try r.reader(), free = try await r.send("web.wait", ["given": true])
        XCTAssertEqual(free.keys, ["met", "waited"], "\(free)")
        assertMet(free)
        XCTAssertEqual(free.waited, 0)
        try r.takes()
        let before = reader.calls, waits = Task { @MainActor in try await r.send("web.wait", ["given": true]) }
        let runs = await until(.seconds(5)) { r.commands.owners[r.id]?.running != nil }
        XCTAssertTrue(runs)
        let moved = await r.commands.go(r.id, to: r.server.url("/two"))
        XCTAssertEqual(moved, .loaded(r.id), "the person goes on with their page")
        let other = try await r.send("web.snapshot")
        XCTAssertEqual(other.code, "busy", "\(other)")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(r.commands.owners[r.id]?.running != nil)
        r.commands.giveBack(r.id)
        let reply = try await waits.value
        XCTAssertEqual(reply.keys, ["met", "waited"], "\(reply)")
        assertMet(reply)
        XCTAssertGreaterThan(reply.waited, 0.2)
        XCTAssertEqual(reader.calls, before, "nothing of the page was read")
        let seen = try await r.send("web.snapshot")
        XCTAssertTrue(seen.ok, "\(seen)")
        try r.takes()
        let late = try await r.fast(["given": true, "timeout": 2])
        assertMet(late, false)
        XCTAssertEqual(late.keys, ["met", "waited"], "\(late)")
    }

    func testThePersonTakesThePage() async throws {
        let r = try await rig(), view = try r.view(), reader = try r.reader()
        for back in [false, true] {
            _ = try await r.send("web.snapshot")
            for args in [["text": "private"], [:], ["loaded": true]] as [[String: Any]] {
                let waits = try await starts(r, args), before = reader.calls
                try r.takes()
                if back { r.commands.giveBack(r.id) }
                _ = await js(view, "p.textContent='private words'")
                let reply = try await waits.value
                XCTAssertEqual(reply.keys, ["met", "taken", "waited"], "\(args) \(reply)")
                XCTAssertEqual([reply["met"], reply["taken"]], [.bool(false), .bool(true)], "\(args) \(reply)")
                XCTAssertEqual(reader.calls, before, "no look after it: \(args)")
                r.commands.giveBack(r.id)
                _ = await js(view, "p.textContent='First words'")
                _ = try await r.send("web.snapshot")
            }
        }
        // Between two looks it ends at the first small wait, not at the next look.
        let pauses = WebBox(0)
        r.during = {
            pauses.value += 1
            if pauses.value == 1 { try? r.takes() }
        }
        let early = try await r.send("web.wait", ["text": "never there"])
        r.during = nil
        XCTAssertEqual(early["taken"], .bool(true), "\(early)")
        XCTAssertEqual(pauses.value, 1)
        let busy = try await r.send("web.wait", ["text": "words"])
        XCTAssertEqual(busy.code, "busy", "\(busy)")
        XCTAssertTrue(busy.error?.contains("the person has the page") == true, "\(busy)")
    }

    /// The look was asked for before they took the page and is answered after it, with the text on the page.
    func testTakenDuringALook() async throws {
        let r = try await rig(), view = try r.view(), reader = try r.reader()
        _ = await js(view, "setTimeout(()=>{const end=Date.now()+700;while(Date.now()<end);p.textContent='private words'},0)")
        let before = reader.calls, waits = Task { @MainActor in try await r.send("web.wait", ["text": "private words"]) }
        let asked = await until(.seconds(5)) { reader.calls > before }
        XCTAssertTrue(asked)
        try r.takes()
        let reply = try await waits.value
        XCTAssertEqual(reply.keys, ["met", "taken", "waited"], "\(reply)")
        XCTAssertEqual(reply["met"], .bool(false), "\(reply)")
        XCTAssertEqual(reader.calls, before + 1)
    }

    // MARK: beside other commands, and what ends it

    func testTwoBlocksWaitAtTheSameTimeAndEachIsBusy() async throws {
        let r = try await rig(), two = try await open(r)
        try r.show(two)
        let first = try await starts(r, ["text": "changed one"]), second = try await starts(r, ["block": two, "text": "changed two"])
        for (command, args) in [("web.click", ["ref": "s1:e1"]), ("web.snapshot", [:]), ("web.wait", ["text": "x"]), ("web.wait", ["given": true])] as [(String, [String: Any])] {
            let reply = try await r.send(command, args)
            XCTAssertEqual(reply.code, "busy", "\(command) \(reply)")
        }
        _ = await js(try r.view(two), "p.textContent='Changed two'")
        assertMet(try await second.value)
        XCTAssertTrue(r.commands.owners[r.id]?.running != nil, "the other goes on")
        _ = await js(try r.view(), "p.textContent='Changed one'")
        assertMet(try await first.value)
    }

    func testWhatEndsAWait() async throws {
        for way in ["web.close", "web.open", "web.reload", "closed", "crash", "caller"] {
            let r = try await rig(), reader = try r.reader(), view = try r.view()
            _ = try await r.send("web.snapshot")
            let waits = try await starts(r, ["text": "never there", "timeout": 60]), begin = ContinuousClock.now
            switch way {
            case "web.open": let new = try await r.send(way, ["url": r.server.url("/two")]); XCTAssertEqual(new["state"], .string("loaded"), "\(new)")
            case "web.reload": let new = try await r.send(way); XCTAssertEqual(new["state"], .string("loaded"), "\(new)")
            case "web.close": let new = try await r.send(way); XCTAssertEqual(new["closed"], .bool(true), "\(new)")
            case "closed": r.blocks.close(r.id)   // as at the end of the session
            case "crash": view.guardian.webViewWebContentProcessDidTerminate(view)
            default: waits.cancel()
            }
            let reply = try await waits.value
            XCTAssertEqual(reply.code, "gone", "\(way) \(reply)")
            if way == "crash" { XCTAssertTrue(reply.error?.contains("crashed") == true, "\(reply)") }
            XCTAssertLessThan(ContinuousClock.now - begin, .seconds(20), way)
            let calls = reader.calls
            XCTAssertTrue(r.commands.owners[r.id]?.running == nil, way)
            try await Task.sleep(for: .milliseconds(1200))
            XCTAssertEqual(reader.calls, calls, "no look after it: \(way)")
            if way == "caller" {
                let next = try await r.send("web.snapshot")
                XCTAssertTrue(next.ok, "the block takes the next command: \(next)")
            }
            r.blocks.closeAll()
        }
    }

    func testAWaitForThePersonEndsWithTheBlockAndTheCaller() async throws {
        for way in ["closed", "caller"] {
            let r = try await rig()
            try r.takes()
            let waits = Task { @MainActor in try await r.send("web.wait", ["given": true, "timeout": 60]) }
            let runs = await until(.seconds(5)) { r.commands.owners[r.id]?.running != nil }
            XCTAssertTrue(runs, way)
            if way == "closed" { r.blocks.close(r.id) } else { waits.cancel() }
            let reply = try await waits.value
            XCTAssertEqual(reply.code, "gone", "\(way) \(reply)")
            XCTAssertTrue(r.commands.owners[r.id]?.running == nil, way)
            r.blocks.closeAll()
        }
    }

    // MARK: what makes no sense

    func testArguments() async throws {
        let r = try await rig(), before = try r.reader().calls
        for (args, code) in [(["timeout": 0.5], "invalid"), (["timeout": 61], "invalid"), (["timeout": 0], "invalid"), (["given": true, "timeout": 61], "invalid"),
                             (["text": "a", "loaded": true], "invalid"), (["given": true, "gone": "s1:e1"], "invalid"), (["loaded": false], "invalid"), (["given": false], "invalid"),
                             (["text": ""], "invalid"), (["text": " \n"], "invalid"), (["text": String(repeating: "a", count: 201)], "too_large")] as [([String: Any], String)] {
            let reply = try await r.send("web.wait", args)
            XCTAssertEqual(reply.code, code, "\(args) \(reply)")
        }
        for args in [["text": 1], ["gone": true], ["loaded": "yes"], ["given": 1], ["timeout": "5"]] as [[String: Any]] {
            let reply = try await r.send("web.wait", args)
            XCTAssertFalse(reply.ok, "\(args)")
        }
        XCTAssertEqual(try r.reader().calls, before)
        assertMet(try await r.fast(["text": String(repeating: "a", count: 200), "timeout": 1]), false)
    }

    // MARK: the cost

    /// The numbers go to the log; a limit on them would only measure the machine.
    func testWhatALookCosts() async throws {
        let r = try await rig()
        func used() -> Double {
            var u = rusage()
            getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000 + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1000
        }
        for lines in [50, 200, 1900] {
            r.site.page("/lines", "<!doctype html><title>lines</title>" + (0..<lines).map { "<p>Line \($0) <a href=/two>more</a></p>" }.joined())
            _ = try await r.send("web.open", ["url": r.server.url("/lines")])
            _ = try await r.send("web.snapshot", ["max": 2000])
            let reader = try r.reader()
            for kind in ["text", "anything"] {
                let start = ContinuousClock.now, cpu = used()
                for _ in 0..<40 {
                    if kind == "text" {
                        let shows = try await reader.shows("never there", until: .now + .seconds(5)).get()
                        XCTAssertFalse(shows)
                    } else {
                        let now = try await reader.changes(before: nil, until: .now + .seconds(5)).get()
                        XCTAssertEqual(now.isNew, false)
                    }
                }
                print("#2795 cost: \(kind), \(lines) lines: a look \((ContinuousClock.now - start) / 40), of it in Prosper \((used() - cpu) / 40) ms")
            }
        }
    }
}
