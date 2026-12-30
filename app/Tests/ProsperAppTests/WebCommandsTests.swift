import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperApp
@testable import ProsperWebBlock

@MainActor private final class CommandHost: WebBlockHost {
    var live: Set<String> = ["api", "api-qa"], placement = WebPlacement.shown
    var placed: [String] = [], removed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append("\(id) \(session)"); return placement }
    func remove(_ id: String) { removed.append(id) }
    func isLive(session: String) -> Bool { live.contains(session) }
    var ended: Set<String> = []
    func hasEnded(session: String) -> Bool { ended.contains(session) }
}

@MainActor private final class CommandLog: ControlChangeLog {
    var lines: [String] = [], undos: [(@MainActor () -> Void)?] = []
    func sender(for session: String) -> String? { "title of \(session)" }
    func record(command: String, change: ControlChange, sender: String?) {
        lines.append("\(command) \(change.verb): \(change.summary) by \(sender ?? "nobody")")
        undos.append(change.undo)
    }
}

/// Says that it is on screen. It never is.
@MainActor private final class SeenWindow: NSWindow {
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

@MainActor private final class CommandRig {
    let blocks: WebBlocks, host = CommandHost(), log = CommandLog(), commands: WebBlockCommands
    var registry: ControlRegistry
    let site: WebTestSite, server: WebTestServer, window: InputWindow, recorder = InputRecorder(frame: NSRect(x: 800, y: 0, width: 100, height: 600))
    /// Added to the real clock of every page.
    var later: Duration = .seconds(60)
    /// Runs at every wait of an action on the page, before the wait.
    var during: (@MainActor () async -> Void)?

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer) {
        (self.blocks, self.site, self.server) = (blocks, site, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        r.changeLog = log
        commands.register(into: &r)
        registry = r
        window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(recorder)
        _ = window.makeFirstResponder(recorder)
    }

    /// The block of the session's last open.
    private var last: [String: String] = [:]
    func id(_ session: String = "api") -> String { last[session] ?? "w-none" }
    func view(_ session: String = "api", block: String? = nil) -> WebBlockView? { blocks.view(for: block ?? id(session)) as? WebBlockView }

    /// What the pane of the app does after an open. No event monitor is installed and the person's mouse is not read.
    @discardableResult func show(_ session: String = "api", block: String? = nil) throws -> WebBlockView {
        let view = try XCTUnwrap(view(session, block: block)), input = view.input
        if view.superview == nil { window.contentView?.addSubview(view) }
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { [weak self] in ContinuousClock.now + (self?.later ?? .zero) }
        input.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: wait)
        }
        return view
    }

    /// One line, as the control socket gets it. The commands on a page name the session's last block unless `args` has one.
    func send(_ command: String, _ args: [String: Any] = [:], from: String? = "api") async throws -> ControlReply {
        let session = (from ?? "").trimmingCharacters(in: .whitespaces)
        var args = args
        if args["block"] == nil, command != "web.open", command != "web.list" { args["block"] = id(session) }
        let reply = try await sendAsIs(command, args, from: from)
        if command == "web.open", case .string(let id)? = reply["block"] { last[session] = id }
        return reply
    }

    func sendAsIs(_ command: String, _ args: [String: Any], from: String? = "api") async throws -> ControlReply {
        var line: [String: Any] = ["cmd": command, "args": args]
        line["from"] = from
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: line))
    }

    /// #2953: the steps of one web.steps.
    func steps(_ steps: [[String: Any]]) async throws -> ControlReply { try await send("web.steps", ["steps": steps]) }
    func typing(_ args: [String: Any]) -> [String: Any] { ["type": args] }

    /// A block that shows `path`; its id.
    func open(_ path: String = "/page", from: String = "api", _ more: [String: Any] = [:], line: UInt = #line) async throws -> String {
        let reply = try await send("web.open", more.merging(["url": server.url(path)]) { a, _ in a }, from: from)
        XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)", line: line)
        guard case .string(let id)? = reply["block"] else { XCTFail("no block in \(reply)", line: line); return "w-none" }
        return id
    }

    /// web.list as {block: the rest}.
    func list(from: String = "api") async throws -> [String: [String: ControlJSON]] {
        let reply = try await send("web.list", from: from)
        guard case .array(let all)? = reply["blocks"] else { XCTFail("no list in \(reply)"); return [:] }
        var out: [String: [String: ControlJSON]] = [:]
        for case .object(var o) in all {
            guard case .string(let id)? = o.removeValue(forKey: "block") else { XCTFail("no id in \(o)"); continue }
            out[id] = o
        }
        return out
    }

    /// The person lets go of the mouse over the page.
    func personActs(_ session: String = "api") {
        guard let view = view(session), let e = NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: 700, y: 20), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0) else { return XCTFail("no event") }
        view.mouseUp(with: e)
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    var nodes: [[String: ControlJSON]] {
        guard case .array(let all)? = self["nodes"] else { return [] }
        return all.compactMap { if case .object(let o) = $0 { o } else { nil } }
    }
    /// The ref of the node with that label or text.
    func ref(_ name: String, line: UInt = #line) throws -> String {
        let node = nodes.first { $0["label"] == .string(name) || $0["text"] == .string(name) }
        guard case .string(let ref)? = node?["ref"] else { XCTFail("no node \(name) in \(self)", line: line); return "none" }
        return ref
    }
    /// #2839.
    var news: [String: ControlJSON]? { if case .object(let o)? = self["changes"] { o } else { nil } }
    func told(_ list: String) -> [[String: ControlJSON]] {
        guard case .array(let all)? = news?[list] else { return [] }
        return all.compactMap { if case .object(let o) = $0 { o } else { nil } }
    }
    var gone: [String] {
        guard case .array(let all)? = news?["gone"] else { return [] }
        return all.compactMap { if case .string(let s) = $0 { s } else { nil } }
    }
    /// The ref of an added or changed node.
    func newRef(_ name: String, line: UInt = #line) throws -> String {
        let node = (told("added") + told("changed")).first { $0["label"] == .string(name) || $0["text"] == .string(name) }
        guard case .string(let ref)? = node?["ref"] else { XCTFail("no new node \(name) in \(self)", line: line); return "none" }
        return ref
    }
}

/// #2821: the web.* commands over real blocks, from the line of the control socket to the page and back.
@MainActor final class WebCommandsTests: WebBlockTestCase {
    /// The list and the date refuse every event themselves, so that not even a broken guard opens a menu on a real screen.
    private static let page = """
    <!doctype html><meta charset=utf-8><title>form</title>
    <style>body{margin:8px}input,textarea,button,select,#ce{display:block;margin:4px 0;width:300px;height:26px}</style>
    <p id=p>Some text</p><input id=i aria-label=Name><button id=b onclick="CLICKS++;out.textContent='Hello '+i.value">Greet</button><p id=out></p>
    <textarea id=ta aria-label=Notes></textarea><div id=ce contenteditable aria-label=Rich></div><input id=pw type=password aria-label=Secret>
    <select id=s aria-label=Color><option>red<option>blue</select><input id=d type=date aria-label=Day><input id=u type=file aria-label=File>
    <input id=c type=checkbox aria-label=Tick><input id=no aria-label=Shy onfocus="this.blur()">
    <button id=far style="margin-top:2000px" onclick="CLICKS++">Far</button>
    <script>
    var LOG=[],CLICKS=0;
    for(const t of ['keydown','mousedown','click','input'])window.addEventListener(t,e=>{LOG.push(t+'@'+e.target.id);if([s,d].includes(e.target))e.preventDefault()},true);
    </script>
    """

    private func rig(_ html: String = WebCommandsTests.page) throws -> CommandRig {
        let key = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: key)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/page", html)
        site.page("/two", "<!doctype html><title>two</title><p>Second</p>")
        let r = CommandRig(blocks: b, site: site, server: local)
        addTeardownBlock { @MainActor in
            r.during = nil
            b.closeAll()
            EngineHost.current.defaults.removeObject(forKey: key)
        }
        return r
    }

    /// The session's block shows the page, and a snapshot was taken.
    private func opened(_ html: String = WebCommandsTests.page, line: UInt = #line) async throws -> (rig: CommandRig, view: WebBlockView, seen: ControlReply) {
        let r = try rig(html), reply = try await r.send("web.open", ["url": r.server.url("/page")])
        XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)", line: line)
        let view = try r.show(), seen = try await r.send("web.snapshot")
        XCTAssertTrue(seen.ok, "\(seen)", line: line)
        return (r, view, seen)
    }

    private func has(_ view: NSView?, _ expression: String, _ value: String, line: UInt = #line) async {
        let met = await until(.seconds(5)) { await self.js(view, expression) == value }
        let now = met ? "" : await js(view, expression)
        XCTAssertTrue(met, "\(expression) is \(now)", line: line)
    }

    private func assertDone(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply["done"], .bool(true), "\(note) \(reply)", line: line)
    }

    private func assertRefused(_ reply: ControlReply, _ code: String, _ words: String = "", line: UInt = #line) {
        XCTAssertFalse(reply.ok, "\(reply)", line: line)
        XCTAssertEqual(reply.code, code, "\(reply)", line: line)
        XCTAssertTrue(words.isEmpty || reply.error?.contains(words) == true, "\(reply)", line: line)
    }

    // MARK: the way through

    func testOpenReadTypeClickAndClose() async throws {
        let r = try rig(), none = try await r.send("web.snapshot"), noneToClose = try await r.send("web.close")
        assertRefused(none, "gone", "web.open")
        assertRefused(noneToClose, "gone", "web.open")
        let open = try await r.send("web.open", ["url": r.server.url("/page?token=1")])
        XCTAssertEqual(open["shown"], .bool(true), "\(open)")
        XCTAssertEqual(open["state"], .string("loaded"))
        XCTAssertEqual(open["address"], .string("http://127.0.0.1:\(r.server.port)"))
        XCTAssertEqual(open["strict"], .bool(false))
        XCTAssertTrue(open["reason"] == nil && open["title"] != nil)
        XCTAssertEqual(open["block"], .string(r.id()))
        XCTAssertTrue(r.id().wholeMatch(of: /w-[a-z0-9]{6}/) != nil, r.id())
        XCTAssertEqual(r.host.placed, ["\(r.id()) api"])
        try r.show()
        var seen = try await r.send("web.snapshot")
        XCTAssertEqual(seen["title"], .string("form"))
        XCTAssertEqual(seen["hidden"], .bool(true))
        let typed = try await r.send("web.type", ["ref": seen.ref("Name"), "text": "Ada"])
        assertDone(typed)
        XCTAssertEqual(typed["loading"], .bool(false))
        XCTAssertEqual(typed["address"], open["address"])
        assertDone(try await r.send("web.click", ["ref": seen.ref("Greet")]))
        await has(r.view(), "CLICKS", "1")
        seen = try await r.send("web.snapshot")
        _ = try seen.ref("Hello Ada")
        let few = try await r.send("web.snapshot", ["max": 2])
        XCTAssertEqual(few.nodes.count, 2)
        XCTAssertEqual(few["truncated"], .bool(true))
        XCTAssertEqual(r.recorder.saw, [])
        XCTAssertEqual(r.recorder.lost, 0)
        XCTAssertEqual(r.log.lines.count, 1, "only the open is a change for the person: \(r.log.lines)")
        let id = r.id(), closed = try await r.send("web.close"), again = try await r.send("web.close"), after = try await r.send("web.snapshot")
        XCTAssertEqual(closed["closed"], .bool(true))
        assertRefused(again, "gone")
        XCTAssertEqual(r.host.removed, [id])
        XCTAssertTrue(r.blocks.ids.isEmpty)
        assertRefused(after, "gone")
    }

    func testReplaceStaysInTheField() async throws {
        let (r, view, seen) = try await opened()
        for (name, get, set) in [("Name", "i.value", "i.value="), ("Notes", "ta.value", "ta.value="), ("Rich", "ce.innerText.trim()", "ce.innerText=")] {
            for keys in [false, true] {
                _ = await js(view, "(\(set)'old words',1)")
                assertDone(try await r.send("web.type", ["ref": seen.ref(name), "text": "new", "replace": true, "keys": keys]), name)
                await has(view, get, "new")
            }
            assertDone(try await r.send("web.type", ["ref": seen.ref(name), "text": "", "replace": true]), name)
            await has(view, get, "")
            await has(view, "getSelection().toString().includes('Some')", "false")
        }
        await has(view, "p.textContent", "Some text")
    }

    func testTextKeysAndAKey() async throws {
        let (r, view, seen) = try await opened()
        assertDone(try await r.send("web.type", ["ref": seen.ref("Notes"), "text": "ab", "keys": true, "key": "enter"]))
        await has(view, "ta.value==='ab\\n' && LOG.filter(e=>e==='keydown@ta').length", "3")
        assertDone(try await r.send("web.type", ["key": "backspace"]))
        await has(view, "ta.value", "ab")
        assertDone(try await r.send("web.type", ["ref": seen.ref("Secret"), "text": "x"]))
        await has(view, "pw.value", "x")
    }

    func testHiddenIsFalseOnScreen() async throws {
        let (r, view, _) = try await opened()
        let window = SeenWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        let shown = try await r.send("web.snapshot")
        XCTAssertEqual(shown["hidden"], .bool(false), "\(shown["hidden"] as Any)")
        view.isHidden = true
        let hidden = try await r.send("web.snapshot")
        XCTAssertEqual(hidden["hidden"], .bool(true))
        view.removeFromSuperview()
    }

    // MARK: who, how many, whether

    func testTwoSessionsNeverReachEachOthersBlock() async throws {
        let (r, view, seen) = try await opened()
        assertRefused(try await r.send("web.snapshot", from: "api-qa"), "gone")
        let other = try await r.send("web.open", ["url": r.server.url("/page")], from: " api-qa ")
        XCTAssertEqual(other["state"], .string("loaded"), "\(other)")
        let theirs = try r.show("api-qa")
        XCTAssertTrue(theirs !== view)
        XCTAssertNotEqual(r.id(), r.id("api-qa"))
        assertRefused(try await r.send("web.click", ["ref": seen.ref("Greet")], from: "api-qa"), "conflict")
        let own = try await r.send("web.snapshot", from: "api-qa")
        assertDone(try await r.send("web.type", ["ref": own.ref("Name"), "text": "qa"], from: "api-qa"))
        await has(theirs, "i.value", "qa")
        await has(view, "i.value+CLICKS", "0")
        let closed = try await r.send("web.close", from: "api-qa")
        XCTAssertEqual(closed["closed"], .bool(true))
        XCTAssertTrue(r.view() === view)
        for from in [nil, "", "API", "ap", "gone"] as [String?] {
            for (command, args) in [("web.open", ["url": r.server.url("/page")]), ("web.snapshot", [:]), ("web.click", ["ref": "s1:e1"]), ("web.close", [:]), ("web.list", [:])] {
                assertRefused(try await r.send(command, args, from: from), "invalid", "live")
            }
        }
    }

    func testNoCommandReachesAnotherSessionsBlockAndTheErrorsAreEqual() async throws {
        let r = try rig()
        var ids: [String: [String]] = [:]
        for s in ["api", "api-qa"] { for _ in 0..<2 { ids[s, default: []].append(try await r.open(from: s)) } }
        let closed = try await r.open()
        _ = try await r.send("web.close", ["block": closed])
        for (s, theirs) in [("api", ids["api-qa"] ?? []), ("api-qa", ids["api"] ?? [])] {
            for (command, args) in [("web.open", ["url": r.server.url("/two")]), ("web.snapshot", [:]), ("web.click", ["ref": "s1:e1"]),
                                    ("web.type", ["key": "enter"]), ("web.close", [:])] as [(String, [String: Any])] {
                let unknown = try await r.sendAsIs(command, args.merging(["block": "w-000000"]) { a, _ in a }, from: s)
                assertRefused(unknown, "gone", "web.list")
                for id in theirs + [closed, "", s] {
                    let reply = try await r.sendAsIs(command, args.merging(["block": id]) { a, _ in a }, from: s)
                    XCTAssertEqual(reply, unknown, "\(command) on \(id)")
                }
                if command != "web.open" {
                    let missing = try await r.sendAsIs(command, args, from: s)
                    XCTAssertTrue(!missing.ok && missing.error?.contains("block") == true, "\(command) needs the block: \(missing)")
                }
            }
            let own = try await r.list(from: s)
            XCTAssertEqual(Set(own.keys), Set(ids[s] ?? []))
        }
        XCTAssertEqual(r.blocks.ids, Set(ids.values.joined()))
        for id in r.blocks.ids { await has(r.view(block: id), "document.title+LOG.length", "form0") }
    }

    /// The ids in use and those of blocks that closed are passed over.
    func testAnIdIsNeverGivenTwice() async throws {
        let r = try rig()
        var next = ["w-a", "w-a", "w-b", "w-a", "w-b", "w-c"]
        r.commands.newID = { next.isEmpty ? UUID().uuidString : next.removeFirst() }
        let a = try await r.open("/two"), b = try await r.open("/two")
        _ = try await r.send("web.close", ["block": a])
        let c = try await r.open("/two")
        XCTAssertEqual([a, b, c], ["w-a", "w-b", "w-c"])
    }

    func testTheThirteenthIsBusyAlsoWhileTheTwelfthLoads() async throws {
        let r = try rig()
        r.host.live = ["s1", "s2", "s3"]
        r.blocks.loadLimit = .seconds(6)
        var mine: [String] = [], others: [String] = []
        for _ in 0..<2 { mine.append(try await r.open("/two", from: "s1")) }
        for _ in 0..<9 { others.append(try await r.open("/two", from: "s2")) }
        let never = r.server.url("/never"), twelfth = Task { try await r.send("web.open", ["url": never], from: "s2") }
        let runs = await until { r.blocks.ids.count == 12 }
        XCTAssertTrue(runs)
        let full = try await r.send("web.open", ["url": r.server.url("/two")], from: "s1")
        assertRefused(full, "busy", "12")
        XCTAssertEqual(mine.map { full.error?.contains($0) }, [true, true], "\(full)")
        XCTAssertFalse(others.contains { full.error?.contains($0) == true }, "no id of another session: \(full)")
        assertRefused(try await r.send("web.open", ["url": r.server.url("/two")], from: "s3"), "busy", "at once; try again later")
        XCTAssertEqual(r.host.placed.count, 12, "no place is asked for the thirteenth")
        _ = try await r.open(from: "s1", ["block": mine.first ?? ""])
        let failed = try await twelfth.value
        XCTAssertEqual(failed["state"], .string("failed"), "\(failed)")
        assertRefused(try await r.send("web.open", ["url": r.server.url("/two")], from: "s3"), "busy", "at once; try again later")
        _ = try await r.send("web.close", ["block": mine.last ?? ""], from: "s1")
        _ = try await r.open("/two", from: "s3")
        assertRefused(try await r.send("web.open", ["url": r.server.url("/two")], from: "s1"), "busy")
    }

    // MARK: places of ended sessions (#2850)

    /// Twelve blocks, three of them of a session that is gone.
    func testNoPlaceIsFreedForAnOpenThatIsRefused() async throws {
        let r = try rig(), url = r.server.url("/two")
        r.host.live = ["s1", "s2", "gone"]
        let mine = try await r.open("/two", from: "s1")
        for _ in 0..<3 { _ = try await r.open("/two", from: "gone") }
        for _ in 0..<8 { _ = try await r.open("/two", from: "s2") }
        r.host.live = ["s1", "s2"]
        assertRefused(try await r.send("web.open", ["url": url], from: "s1"), "busy", "12")
        XCTAssertEqual(r.host.removed, [], "not live is not enough: the host may not know")

        r.host.ended = ["gone"]
        assertRefused(try await r.send("web.open", ["url": "http://10.0.0.1/"], from: "s1"), "invalid")
        r.commands.setStrict(true, for: mine)
        assertRefused(try await r.send("web.open", ["url": url, "strict": false], from: "s1"), "invalid", "only the person")
        r.commands.setStrict(false, for: mine)
        r.host.placement = .notShown(reason: "no-room")
        let hidden = try await r.send("web.open", ["url": url], from: "s1")
        XCTAssertEqual(hidden["shown"], .bool(false), "\(hidden)")
        r.host.placement = .shown
        _ = try await r.open("/two", from: "s1", ["block": mine])
        XCTAssertEqual(r.host.removed, [], "an open in a block that is there needs no place")
    }

    func testAnEndedSessionGivesOnePlaceAnOpenTheOldestFirstAndNoBusyOne() async throws {
        let r = try rig(), url = r.server.url("/two")
        r.host.live = ["s1", "gone"]
        var old: [String] = []
        for _ in 0..<3 { old.append(try await r.open("/two", from: "gone")) }
        for _ in 0..<9 { _ = try await r.open("/two", from: "s1") }
        (r.host.live, r.host.ended) = (["s1"], ["gone"])
        let first = try XCTUnwrap(old.first)
        r.commands.owners[first]?.running = WebRun()
        _ = try await r.open("/two", from: "s1")
        XCTAssertEqual(r.host.removed, Array(old.dropFirst().prefix(1)), "a command runs on the first")
        XCTAssertEqual(r.blocks.ids.count, 12)
        r.commands.owners[first]?.running = nil
        _ = try await r.open("/two", from: "s1")
        XCTAssertEqual(r.host.removed.last, first)
        _ = try await r.open("/two", from: "s1")
        XCTAssertEqual(Set(r.host.removed), Set(old))
        assertRefused(try await r.send("web.open", ["url": url], from: "s1"), "busy", "12")
        XCTAssertEqual(r.host.removed.count, 3, "none of a live session")
    }

    func testTheListSaysWhatEachBlockIs() async throws {
        let r = try rig(), none = try await r.send("web.list"), local = ControlJSON.string("http://127.0.0.1:\(r.server.port)")
        XCTAssertEqual(none.result, .object(["blocks": .array([])]))
        func row(_ title: String, _ state: String, loading: Bool = false, strict: Bool = false) -> [String: ControlJSON] {
            ["address": local, "title": .string(title), "loading": .bool(loading), "strict": .bool(strict), "state": .string(state)]
        }
        r.blocks.loadLimit = .seconds(3)
        let open = try await r.open("/two"), strict = try await r.open("/two", ["strict": true]), crashed = try await r.open("/two")
        for id in [open, strict, crashed] { _ = await titled(r.blocks, id, "two") }
        let view = try XCTUnwrap(r.view(block: crashed))
        view.guardian.webViewWebContentProcessDidTerminate(view)
        let never = r.server.url("/never"), last = Task { try await r.send("web.open", ["url": never]) }
        let runs = await until { r.blocks.ids.count == 4 && r.blocks.state(of: r.host.placed.last?.components(separatedBy: " ").first ?? "") != nil }
        XCTAssertTrue(runs)
        var list = try await r.list()
        XCTAssertEqual(list[open], row("two", "open"))
        XCTAssertEqual(list[strict], row("two", "open", strict: true))
        XCTAssertEqual(list[crashed]?["state"], .string("crashed"))
        XCTAssertEqual(list[crashed]?["address"], local)
        XCTAssertEqual(list.count, 4)
        XCTAssertEqual(list.filter { ![open, strict, crashed].contains($0.key) }.map(\.value), [row("", "open", loading: true)])
        _ = try await last.value
        list = try await r.list()
        XCTAssertEqual(list[r.id()], row("", "failed"))
        for id in [crashed, r.id()] {
            let again = try await r.open("/two", ["block": id])
            XCTAssertEqual(again, id)
            _ = await titled(r.blocks, id, "two")
            list = try await r.list()
            XCTAssertEqual(list[id], row("two", "open"))
        }
        let empty = try await r.send("web.list", from: "api-qa")
        XCTAssertEqual(empty, none)
    }

    func testTheSwitchOffRefusesTheReadsToo() async throws {
        let (r, view, seen) = try await opened(), ref = try seen.ref("Greet")
        EngineHost.current.defaults.set(false, forKey: EngineSettings.Key.agentControlEnabled)
        for (command, args) in [("web.open", ["url": r.server.url("/two")]), ("web.snapshot", [:]), ("web.click", ["ref": ref]),
                                ("web.type", ["key": "tab"]), ("web.close", [:]), ("web.list", [:])] {
            let reply = try await r.send(command, args)
            XCTAssertEqual(reply.error, "agent control is off", command)
        }
        await has(view, "CLICKS+LOG.join()+document.title", "0form")
    }

    // MARK: the person

    func testNothingMovesWhileThePersonUsesThePage() async throws {
        let (r, view, seen) = try await opened(), far = try seen.ref("Far")
        r.personActs()
        assertRefused(try await r.send("web.click", ["ref": far]), "busy", "nothing was sent")
        assertRefused(try await r.send("web.type", ["ref": seen.ref("Name"), "text": "x"]), "busy")
        await has(view, "scrollY+LOG.join()", "0")
        let read = try await r.send("web.snapshot")
        XCTAssertTrue(read.ok, "reading changes nothing: \(read)")
        // Read, so theirs no more (#2950: nothing on it changed). They still used it a moment ago: a click may not scroll it.
        let soon = try await r.send("web.click", ["ref": far])
        assertRefused(soon, "busy", "the person uses the page")
        await has(view, "scrollY+LOG.join()", "0")
        r.later += .seconds(60)
        assertDone(try await r.send("web.click", ["ref": far]))
        await has(view, "scrollY>0 && CLICKS", "1")
    }

    func testThePersonStopsATextAndTheKeyAfterIt() async throws {
        for (text, sent) in [(String(repeating: "b", count: 450), 200), ("abc", 3)] {
            let (r, view, seen) = try await opened()
            var acted = false
            r.during = {
                if acted { return }
                let there = await self.js(view, "ta.value.length")
                if there != "0", !acted { acted = true; r.personActs() }
            }
            let reply = try await r.send("web.type", ["ref": seen.ref("Notes"), "text": text, "key": "enter"])
            XCTAssertEqual(reply.result, .object(["done": .bool(false), "interrupted": .bool(true), "sent": .number(Double(sent))]), "\(reply)")
            await has(view, "ta.value.length", "\(sent)")
        }
    }

    func testAFieldThatTakesNoFocusGetsNoText() async throws {
        let (r, view, seen) = try await opened(), shy = try seen.ref("Shy")
        assertRefused(try await r.send("web.type", ["ref": shy, "text": "x"]), "conflict", "focus")
        r.commands.pause = { _ in r.personActs() }
        let stopped = try await r.send("web.type", ["ref": shy, "text": "x"])
        XCTAssertEqual(stopped["interrupted"], .bool(true), "\(stopped)")
        await has(view, "no.value+LOG.includes('input@no')", "false")
    }

    func testThePaneClosesDuringAnAction() async throws {
        let (r, _, seen) = try await opened(), id = r.id()
        r.during = { r.blocks.close(id) }
        assertRefused(try await r.send("web.type", ["ref": seen.ref("Notes"), "text": "abc"]), "gone")
        assertRefused(try await r.send("web.click", ["ref": seen.ref("Greet")]), "gone")
    }

    func testAPaneThePersonClosedLeavesNothingBehind() async throws {
        let r = try rig(), other = try await r.open("/two"), never = r.server.url("/never")
        // Between two commands; after a failed load, when WebBlocks has no block any more; and while it loads.
        let shown = try await r.open("/two")
        r.blocks.close(shown)
        r.blocks.loadLimit = .milliseconds(500)
        let failed = try await r.send("web.open", ["url": never]), empty = r.id()
        XCTAssertEqual(failed["state"], .string("failed"), "\(failed)")
        var list = try await r.list()
        XCTAssertEqual(Set(list.keys), [other, empty])
        r.blocks.close(empty)
        r.blocks.loadLimit = .seconds(20)
        let loading = Task { try await r.send("web.open", ["url": never]) }
        let runs = await until { r.blocks.ids.count == 2 }
        XCTAssertTrue(runs)
        for id in r.blocks.ids where id != other { r.blocks.close(id) }
        assertRefused(try await loading.value, "gone")
        for id in [shown, empty] { assertRefused(try await r.send("web.open", ["url": never, "block": id]), "gone", "web.list") }
        list = try await r.list()
        XCTAssertEqual(Array(list.keys), [other])
        XCTAssertEqual(Array(r.commands.owners.keys), [other], "its place is free")
        XCTAssertEqual(r.host.removed, [], "the app took the panes away itself")
        r.blocks.closeAll()
        XCTAssertTrue(r.commands.owners.isEmpty)
    }

    // MARK: several blocks at the same time

    func testFourBlocksAreUsedAtTheSameTimeAndNothingLandsInAnother() async throws {
        let r = try rig(), elsewhere = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        let person = InputRecorder(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        elsewhere.isReleasedWhenClosed = false
        elsewhere.contentView?.addSubview(person)
        XCTAssertTrue(elsewhere.makeFirstResponder(person))
        // The first two get keys, the others pieces of text.
        let texts = [String(repeating: "abc ", count: 20), String(repeating: "xyz ", count: 20), String(repeating: "1", count: 900), String(repeating: "2", count: 900)]
        var ids: [String] = [], refs: [(field: String, button: String)] = []
        for _ in texts {
            let id = try await r.open()
            try r.show(block: id)
            let seen = try await r.send("web.snapshot", ["block": id])
            ids.append(id)
            refs.append((try seen.ref("Notes"), try seen.ref("Greet")))
        }
        var most = 0
        r.during = { most = max(most, r.commands.owners.values.filter { $0.running != nil }.count) }
        let work = zip(zip(ids, refs), texts.enumerated()).map { block, text in
            Task { () -> [ControlReply] in
                var replies = [try await r.send("web.type", ["block": block.0, "ref": block.1.field, "text": text.element, "keys": text.offset < 2])]
                for _ in 0...text.offset { replies.append(try await r.send("web.click", ["block": block.0, "ref": block.1.button])) }
                return replies
            }
        }
        for one in work { for reply in try await one.value { assertDone(reply) } }
        XCTAssertEqual(most, 4, "all four ran at the same time")
        for (n, (id, text)) in zip(ids, texts).enumerated() {
            await has(r.view(block: id), "ta.value", text)
            await has(r.view(block: id), "[CLICKS,i.value,ce.innerText,pw.value].join('|')", "\(n + 1)|||")
        }
        for recorder in [r.recorder, person] {
            XCTAssertEqual(recorder.saw, [])
            XCTAssertEqual(recorder.lost, 0)
        }
        XCTAssertTrue(elsewhere.firstResponder === person)
    }

    func testOnlyTheSameBlockIsBusyAndOnlyItsOwnOpenEndsACommand() async throws {
        let r = try rig(), other = try await r.open()
        try r.show(block: other)
        let there = try await r.send("web.snapshot", ["block": other]), name = try there.ref("Name")
        let one = try await r.open(), view = try r.show(block: one), seen = try await r.send("web.snapshot", ["block": one]), ref = try seen.ref("Notes")
        var replies: [ControlReply] = [], began = false
        r.during = {
            if began { return }
            began = true
            for (command, args) in [("web.snapshot", ["block": one]), ("web.type", ["block": other, "ref": name, "text": "there"]),
                                    ("web.open", ["url": r.server.url("/two")])] as [(String, [String: Any])] {
                if let reply = try? await r.send(command, args) { replies.append(reply) }
            }
        }
        assertDone(try await r.send("web.type", ["block": one, "ref": ref, "text": "here", "keys": true]))
        XCTAssertEqual(replies.map(\.code), ["busy", nil, nil], "\(replies)")
        XCTAssertEqual(replies.dropFirst().first?["done"], .bool(true))
        XCTAssertEqual(replies.last?["state"], .string("loaded"))
        await has(view, "ta.value+i.value", "here")
        await has(r.view(block: other), "ta.value+i.value", "there")
    }

    // MARK: one command at a time

    func testASecondCommandIsBusyAndAnOpenEndsTheFirst() async throws {
        let (r, view, seen) = try await opened(), ref = try seen.ref("Notes"), two = r.server.url("/two")
        var second: [ControlReply] = []
        r.during = {
            guard second.isEmpty else { return }
            for (command, args) in [("web.snapshot", [:]), ("web.click", ["ref": ref]), ("web.type", ["key": "tab"]), ("web.close", [:])] {
                if let reply = try? await r.send(command, args) { second.append(reply) }
            }
        }
        assertDone(try await r.send("web.type", ["ref": ref, "text": "one"]))
        XCTAssertEqual(second.map(\.code), ["busy", "busy", "busy", "busy"])
        await has(view, "ta.value", "one")

        var opens: Task<ControlReply, any Error>?
        r.during = { if opens == nil { opens = Task { try await r.send("web.open", ["url": two, "block": r.id()]) } } }
        assertRefused(try await r.send("web.type", ["ref": ref, "text": String(repeating: "c", count: 2000)]), "gone", "opened again")
        let opened = try await opens?.value
        XCTAssertEqual(opened?["state"], .string("loaded"), "\(String(describing: opened))")
        let after = try await r.send("web.snapshot")
        _ = try after.ref("Second")
        assertRefused(try await r.send("web.click", ["ref": ref]), "conflict", "snapshot")
    }

    func testACallerThatGoesAwayStopsTheText() async throws {
        let (r, view, seen) = try await opened(), ref = try seen.ref("Notes")
        let caller = Task { try await r.send("web.type", ["ref": ref, "text": String(repeating: "c", count: 450), "key": "enter"]) }
        r.during = {
            let there = await self.js(view, "ta.value.length")
            if there != "0" { caller.cancel() }
        }
        assertRefused(try await caller.value, "gone", "caller")
        await has(view, "ta.value.length", "200")
        r.during = nil
        assertDone(try await r.send("web.type", ["key": "tab"]), "the block is free again")
    }

    // MARK: elements that cannot be used

    func testACoveredHiddenReplacedOrOldElementIsAConflict() async throws {
        let (r, view, seen) = try await opened(), greet = try seen.ref("Greet")
        _ = await js(view, "(document.body.insertAdjacentHTML('beforeend','<div id=k role=dialog aria-label=Cookies style=\"position:fixed;inset:0;background:red\"></div>'),1)")
        assertRefused(try await r.send("web.click", ["ref": greet]), "conflict", "Cookies")
        _ = await js(view, "(k.remove(),b.style.display='none',1)")
        assertRefused(try await r.send("web.click", ["ref": greet]), "conflict", "visible")
        _ = await js(view, "(b.style.display='',b.replaceWith(b.cloneNode(true)),1)")
        assertRefused(try await r.send("web.click", ["ref": greet]), "conflict", "replaced")
        for ref in ["s0:e1", "nonsense", ""] { assertRefused(try await r.send("web.click", ["ref": ref]), "conflict", "snapshot") }
        await has(view, "CLICKS", "0")
    }

    func testNothingOpensAMenuOnThePersonsScreen() async throws {
        let (r, view, seen) = try await opened()
        for (name, how) in [("Color", "web.choose"), ("Day", "web.choose"), ("File", "ask the person to choose")] {
            for (command, args) in [("web.click", [:]), ("web.type", ["text": "x"])] as [(String, [String: Any])] {
                assertRefused(try await r.send(command, args.merging(["ref": seen.ref(name)]) { a, _ in a }), "invalid", how)
            }
        }
        for name in ["Color", "Day", "File", "Tick", "Greet"] {
            assertRefused(try await r.send("web.type", ["ref": seen.ref(name), "text": "x"]), "invalid", "field")
        }
        for id in ["s", "d"] {
            _ = await js(view, "(\(id).focus(),1)")
            assertRefused(try await r.send("web.type", ["key": "backspace"]), "invalid", "menu")
        }
        await has(view, "LOG.length+CLICKS", "0")
        assertDone(try await r.send("web.type", ["key": "tab"]))
        assertDone(try await r.send("web.click", ["ref": seen.ref("Tick")]))
        await has(view, "c.checked", "true")
    }

    /// Where the focus is counts, not where the caller thinks it is.
    func testAKeyIsNotSentToAListThatGotTheFocus() async throws {
        let (r, view, seen) = try await opened(), other = try server(r.site), list = "<select id=x><option>a</select>"
        r.site.page("/inner", "<!doctype html>\(list)")
        _ = await js(view, "(i.addEventListener('input',()=>s.focus()),1)")
        assertRefused(try await r.send("web.type", ["ref": seen.ref("Name"), "text": "a", "key": "backspace"]), "conflict", "was not sent")
        await has(view, "i.value+document.activeElement.id", "as")
        _ = await js(view, """
        (document.body.insertAdjacentHTML('afterbegin','<div id=h></div><iframe id=near src=/inner></iframe><iframe id=away src="\(other.url("/inner"))"></iframe>'),
        h.attachShadow({mode:'open'}).innerHTML='\(list)<input id=t>',1)
        """)
        await has(view, "near.contentDocument.getElementById('x')!==null && away.contentDocument===null", "true")
        for focus in ["near.contentDocument.getElementById('x')", "away", "h.shadowRoot.getElementById('x')"] {
            _ = await js(view, "(\(focus).focus(),1)")
            assertRefused(try await r.send("web.type", ["key": "backspace"]), "invalid", "was not sent")
        }
        _ = await js(view, "(h.shadowRoot.getElementById('t').focus(),1)")
        assertDone(try await r.send("web.type", ["key": "backspace"]), "the control: a plain field there takes it")
    }

    // MARK: keys of a text

    /// Two safeties against a broken guard: a list of two lines has no menu, and it refuses every event itself.
    private static let moves = """
    <!doctype html><meta charset=utf-8><title>moves</title>
    <style>body{margin:8px}input,select,iframe{display:block;margin:4px 0;width:300px;height:26px}select{height:40px}</style>
    <input id=i aria-label=Name><select id=s size=2><option>red<option>blue</select>
    <input id=m aria-label=Moves oninput="if(value.length===2)s.focus()">
    <input id=c1 aria-label=Code maxlength=1 oninput="c2.focus()"><input id=c2 maxlength=1 oninput="c3.focus()">
    <input id=c3 maxlength=1 oninput="c4.focus()"><input id=c4 maxlength=1>
    <input id=x aria-label=First><input id=y aria-label=Second>
    <input id=f aria-label=Framed oninput="if(value.length===2)away.focus()"><iframe id=away></iframe>
    <script>
    var LOG=[];
    for(const t of ['keydown','keypress','mousedown','click'])window.addEventListener(t,e=>{LOG.push(t+'@'+e.target.id);if(e.target===s)e.preventDefault()},true);
    </script>
    """

    func testNoKeyOfATextReachesAListThatGotTheFocus() async throws {
        let (r, view, seen) = try await opened(Self.moves), lists = "LOG.filter(e=>e.endsWith('@s')).length"
        let tab = try await r.send("web.type", ["ref": seen.ref("Name"), "text": "Ada\t ", "keys": true])
        assertRefused(tab, "conflict", "the focus is on a list, a picker or a frame that cannot be read")
        assertRefused(tab, "conflict", "4 letters and keys were sent before")
        await has(view, "[i.value,document.activeElement.id,\(lists)].join()", "Ada,s,0")

        assertRefused(try await r.send("web.type", ["ref": seen.ref("Moves"), "text": "abcd", "keys": true, "key": "enter"]), "conflict", "2 letters and keys")
        await has(view, "[m.value,document.activeElement.id,\(lists)].join()", "ab,s,0")

        _ = await js(view, "(m.value='',1)")
        assertRefused(try await r.send("web.type", ["ref": seen.ref("Moves"), "text": "ab", "key": "enter"]), "conflict", "2 letters and keys")
        await has(view, "[m.value,document.activeElement.id,\(lists)].join()", "ab,s,0")
    }

    /// The page of the frame does nothing with a key, so here the keys may go where no question stops them.
    func testNoKeyOfATextReachesAFrameThatCannotBeRead() async throws {
        let (r, view, seen) = try await opened(Self.moves), other = try server(r.site)
        r.site.page("/inner", "<!doctype html><p>nothing here</p>")
        _ = await js(view, "(away.src='\(other.url("/inner"))',1)")
        await has(view, "away.contentDocument===null", "true")
        assertRefused(try await r.send("web.type", ["ref": seen.ref("Framed"), "text": "abcd", "keys": true]), "conflict", "2 letters and keys")
        await has(view, "f.value+document.activeElement.id", "abaway")

        _ = await js(view, "(f.value='',f.focus(),1)")
        let result = await view.input.type("abcd", asKeys: true)
        XCTAssertEqual(result, .done, "the control: without the question all four go out")
        await has(view, "f.value+document.activeElement.id", "abaway")
    }

    func testKeysFollowTheFocusToAnotherTextField() async throws {
        let (r, view, seen) = try await opened(Self.moves)
        assertDone(try await r.send("web.type", ["ref": seen.ref("Code"), "text": "1234", "keys": true]))
        await has(view, "[c1.value,c2.value,c3.value,c4.value].join()", "1,2,3,4")
        assertDone(try await r.send("web.type", ["ref": seen.ref("First"), "text": "a\tb", "keys": true]))
        await has(view, "[x.value,y.value].join()", "a,b")
    }

    func testAKeyThatWasNotSentSaysWhyAndHowManyWere() {
        let rows: [(WebReadFailure?, Bool, String, String)] = [
            (nil, true, "conflict", "the focus is on a list"), (nil, false, "invalid", "the focus is on a list"),
            (.stale, true, "gone", "another page came"), (.unresponsive, true, "unresponsive", "hangs"), (.failed, true, "unavailable", "could not be read"),
        ]
        for (failure, hasRef, code, words) in rows {
            for sent in [0, 3] {
                let error = WebBlockCommands.withheld(failure, sent: sent, hasRef: hasRef)
                XCTAssertEqual(error.code, code)
                XCTAssertTrue(error.message.contains(words), error.message)
                XCTAssertEqual(error.message.hasSuffix("; 3 letters and keys were sent before"), sent == 3, error.message)
            }
        }
    }

    // MARK: strict, place, undo

    func testOnlyThePersonTurnsStrictOff() async throws {
        let r = try rig(), url = r.server.url("/page")
        func open(_ strict: Bool?) async throws -> ControlReply {
            var args: [String: Any] = ["url": url]
            args["strict"] = strict
            if r.commands.owners[r.id()] != nil { args["block"] = r.id() }
            return try await r.send("web.open", args)
        }
        for strict in [true, nil] as [Bool?] {
            let reply = try await open(strict)
            XCTAssertEqual(reply["state"], .string("loaded"), "\(reply)")
            XCTAssertEqual(reply["strict"], .bool(true))
        }
        let view = r.view()
        assertRefused(try await open(false), "invalid", "only the person")
        XCTAssertTrue(view != nil && r.view() === view, "the page stays")
        r.commands.setStrict(false, for: "another")
        assertRefused(try await open(false), "invalid")
        XCTAssertEqual(r.commands.opensStrict(r.id()), true)
        r.commands.setStrict(false, for: r.id())
        XCTAssertEqual(r.commands.opensStrict(r.id()), false)
        XCTAssertEqual(r.blocks.state(of: r.id())?.isStrict, true, "the page on screen stays")
        let next = try await open(nil), normal = try await open(false)
        XCTAssertEqual(next["strict"], .bool(false), "what the switch shows")
        XCTAssertEqual(normal["strict"], .bool(false), "\(normal)")
        XCTAssertEqual(r.blocks.state(of: r.id())?.isStrict, false)
        _ = try await open(true)
        assertRefused(try await open(false), "invalid", "only the person")
        let another = try await r.open("/two")
        XCTAssertEqual(r.blocks.state(of: another)?.isStrict, false, "what Claude asked for holds for its block only")
    }

    func testThePersonsStrictHoldsForTheNewBlocksOfTheSession() async throws {
        let r = try rig(), url = r.server.url("/two")
        func strict(_ id: String) -> Bool? { r.blocks.state(of: id)?.isStrict }
        func refused(_ block: String?, line: UInt = #line) async throws {
            var args: [String: Any] = ["url": url, "strict": false]
            args["block"] = block
            assertRefused(try await r.send("web.open", args), "invalid", "only the person", line: line)
        }
        let a = try await r.open("/two"), b = try await r.open("/two"), theirs = try await r.open("/two", from: "api-qa")
        r.commands.setStrict(true, for: a)
        XCTAssertEqual(strict(a), false, "the page on screen stays")
        XCTAssertEqual([a, b, theirs, "w-none"].map { r.commands.opensStrict($0) }, [true, false, false, nil])
        try await refused(a)
        _ = try await r.open("/two", ["block": a])
        XCTAssertEqual(strict(a), true)
        _ = try await r.open("/two", ["block": b, "strict": false])
        XCTAssertEqual(strict(b), false, "another open block stays as it is")
        _ = try await r.open("/two", from: "api-qa", ["block": theirs, "strict": false])
        let new = try await r.open("/two", from: "api-qa", ["strict": false])
        XCTAssertEqual([strict(theirs), strict(new)], [false, false], "another session does not notice")

        try await refused(nil)
        let c = try await r.open("/two")
        XCTAssertEqual(strict(c), true)
        for id in [a, b, c] { _ = try await r.send("web.close", ["block": id]) }
        try await refused(nil)
        let d = try await r.open("/two"), e = try await r.open("/two")
        XCTAssertEqual([strict(d), strict(e)], [true, true], "no close gets around it")

        r.commands.setStrict(false, for: d)
        try await refused(e)
        _ = try await r.open("/two", ["block": d, "strict": false])
        let f = try await r.open("/two")
        XCTAssertEqual([strict(d), strict(e), strict(f)], [false, true, false], "off: this block and the new ones")
    }

    func testNotShownOrRefusedBuildsNothing() async throws {
        let r = try rig(), long = r.server.url("/" + String(repeating: "a", count: 2048))
        for (url, code) in [("", "invalid"), ("ftp://localhost/x", "invalid"), ("http://10.0.0.1/", "invalid"), (long, "too_large")] {
            assertRefused(try await r.send("web.open", ["url": url]), code)
        }
        XCTAssertEqual(r.host.placed, [])
        r.host.placement = .notShown(reason: "no-room")
        let reply = try await r.send("web.open", ["url": r.server.url("/page"), "strict": true])
        XCTAssertEqual(reply.result, .object(["shown": .bool(false), "reason": .string("no-room")]))
        XCTAssertTrue(r.blocks.ids.isEmpty && r.commands.owners.isEmpty, "nothing is kept")
        await settle()
        XCTAssertEqual(r.server.connections, 0)
        XCTAssertEqual(r.log.lines, [])
    }

    func testUndoClosesTheBlockItsOpenMadeAndNoOther() async throws {
        let r = try rig(), one = try await r.open(), two = try await r.open()
        _ = try await r.open("/two", ["block": one])
        XCTAssertEqual(r.log.lines.first, "web.open opened: web page http://127.0.0.1:\(r.server.port) by title of api")
        XCTAssertEqual(r.log.undos.map { $0 != nil }, [true, true, false], "the third made no block")
        var refused = 0
        @MainActor func undo(_ u: (@MainActor () -> Void)??) { ControlChange.runUndo { u??() } refused: { refused += 1 } }
        undo(r.log.undos.first)
        XCTAssertEqual(r.blocks.ids, [two])
        XCTAssertEqual(refused, 0)
        undo(r.log.undos.first)
        XCTAssertEqual(r.host.removed, [one], "once")
        XCTAssertEqual(refused, 1, "#2876: nothing was undone")

        // A failed load, then the same block again: the old Undo is not for the new page.
        r.blocks.loadLimit = .milliseconds(500)
        _ = try await r.send("web.open", ["url": r.server.url("/never")])
        let three = r.id(), old = r.log.undos.last
        r.blocks.loadLimit = .seconds(20)
        _ = try await r.open("/two", ["block": three])
        undo(old)
        XCTAssertEqual(r.blocks.ids, [two, three])
        XCTAssertEqual(refused, 2)
        r.log.undos.last??()
        XCTAssertEqual(r.blocks.ids, [two])
        XCTAssertEqual(r.host.removed, [one, three])
    }

    /// #3353: with the cards on, no page of a session shows one; each is a line in Prosper's log, with its Undo.
    func testNoPageOfASessionShowsACard() async throws {
        let r = try rig(), changes = ControlChanges(), cards = EngineSettings.Key.agentChangeCards
        EngineHost.current.defaults.set(true, forKey: cards)
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: cards) }
        var shown: [String] = []
        changes.present = { c, _, _ in shown.append(c.title) }
        r.registry.changeLog = changes
        let first = try await r.open()
        _ = try await r.open("/two", ["block": first])
        let again = try await r.send("web.reload", ["block": first])
        XCTAssertTrue(again.ok, "\(again)")
        let second = try await r.open("/two")
        r.blocks.close(second)   // the person closes the pane, and the session opens it again
        let third = try await r.open("/two")
        let other = try await r.open(from: "api-qa")
        r.blocks.loadLimit = .milliseconds(500)
        let failed = try await r.send("web.open", ["url": r.server.url("/never"), "block": third])
        XCTAssertEqual(failed["state"], .string("failed"), "\(failed)")
        XCTAssertEqual(shown, [])
        XCTAssertEqual(changes.entries.map(\.command), ["web.open", "web.open", "web.reload"] + Array(repeating: "web.open", count: 4))
        XCTAssertEqual(changes.entries.map(\.undoable), [true, false, false, true, true, true, false])
        XCTAssertTrue(changes.entries.first.map { changes.undo($0.id) } == true)
        XCTAssertFalse(r.blocks.ids.contains(first), "undone without a card")
        XCTAssertTrue(r.blocks.ids.contains(other))
        changes.record(command: "settings.set", summary: "x", object: "Theme")
        XCTAssertEqual(shown, ["Theme changed"], "the cards are on")
    }

    func testAFailedOpenLeavesThePaneForTheNext() async throws {
        let r = try rig(), dead = try server(), url = dead.url("/x")
        dead.stop()
        let failed = try await r.send("web.open", ["url": url])
        XCTAssertEqual(failed["shown"], .bool(true), "\(failed)")
        XCTAssertEqual(failed["state"], .string("failed"))
        XCTAssertEqual(failed["address"], .string("http://127.0.0.1:\(dead.port)"))
        XCTAssertTrue(failed["reason"] != nil)
        XCTAssertEqual(r.host.removed, [])
        assertRefused(try await r.send("web.snapshot"), "gone", "did not load")
        let id = r.id(), again = try await r.open("/two", ["block": id])
        XCTAssertEqual(again, id)
        XCTAssertEqual(r.host.placed, ["\(id) api", "\(id) api"])
        _ = try await r.send("web.open", ["url": url, "block": id])
        let closed = try await r.send("web.close")
        XCTAssertEqual(closed["closed"], .bool(true), "the empty pane goes")
        XCTAssertEqual(r.host.removed, [id])
    }

    // MARK: the rest of the codes

    func testArgumentsThatMakeNoSense() async throws {
        let (r, view, seen) = try await opened(), ref = try seen.ref("Notes")
        for args in [[:], ["ref": ref], ["ref": ref, "text": ""], ["text": "x"], ["ref": ref, "replace": true, "key": "tab"]] as [[String: Any]] {
            assertRefused(try await r.send("web.type", args), "invalid")
        }
        for max in [0, 2001, 1.5, -1, 1e300] { assertRefused(try await r.send("web.snapshot", ["max": max]), "invalid", "2000") }
        assertRefused(try await r.send("web.type", ["ref": ref, "text": String(repeating: "é", count: 8193)]), "too_large")
        assertRefused(try await r.send("web.type", ["ref": ref, "text": String(repeating: "é", count: 2049), "keys": true]), "too_large", "4 KB")
        await has(view, "LOG.length", "0")
        assertDone(try await r.send("web.type", ["ref": ref, "text": String(repeating: "é", count: 2049)]), "the control: without keys it goes")
    }

    func testAPageThatHangsCrashedOrIsInNoWindow() async throws {
        let (r, view, seen) = try await opened(), ref = try seen.ref("Greet")
        r.commands.owners[r.id()]?.reader(of: view).limit = .seconds(1)
        _ = await js(view, "(setTimeout(()=>{const e=Date.now()+3000;while(Date.now()<e);},50),1)")
        try await Task.sleep(for: .milliseconds(300))
        assertRefused(try await r.send("web.click", ["ref": ref]), "unresponsive")
        _ = await js(view, "(window.addEventListener('keydown',()=>{const e=Date.now()+4000;while(Date.now()<e);}),1)")
        assertRefused(try await r.send("web.type", ["key": "escape"]), "unresponsive", "1 letters and keys")
        _ = await js(view, "1")
        view.removeFromSuperview()
        assertRefused(try await r.send("web.click", ["ref": ref]), "unavailable", "window")
        view.guardian.webViewWebContentProcessDidTerminate(view)
        assertRefused(try await r.send("web.snapshot"), "gone", "crashed")
    }

    /// #2846: the block goes on as a crashed one, so the answer says how to go on.
    func testACommandThatRunsWhenTheProxyDiesSaysThatThePageCrashed() async throws {
        let (r, view, _) = try await opened()
        _ = await js(view, "(setTimeout(()=>{const e=Date.now()+2000;while(Date.now()<e);},50),1)")
        try await Task.sleep(for: .milliseconds(300))
        let runs = Task { try await r.send("web.snapshot") }
        let waits = await until { r.commands.owners[r.id()]?.running != nil }
        XCTAssertTrue(waits)
        view.guardian.block?.proxyDied()
        assertRefused(try await runs.value, "gone", "crashed")
        assertRefused(try await r.send("web.snapshot"), "gone", "crashed")
    }

    // MARK: what is other after a click or a text (#2839)

    /// `go` is what the button does.
    private static func live(_ go: String, _ more: String = "") -> String {
        """
        <!doctype html><meta charset=utf-8><title>live</title><style>body{margin:8px}input,button,a{display:block;margin:4px 0;width:300px;height:26px}</style>
        <p id=p>Some text</p><button id=b onclick="CLICKS++;go()">Go</button><button id=n>Idle</button><input id=i aria-label=Name>
        <input id=pw type=password aria-label=Secret><input id=code autocomplete=one-time-code aria-label=Code><input id=card autocomplete=cc-number aria-label=Card>
        <p id=q>Quiet</p><div id=box></div>\(more)
        <script>
        var CLICKS=0,N=0;
        const put=(text,tag='p')=>{const e=document.createElement(tag);e.textContent=text;box.append(e);return e};
        const go=()=>{\(go)};
        </script>
        """
    }

    private func assertNothing(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        assertDone(reply, note, line: line)
        XCTAssertEqual([reply.told("added").count, reply.told("changed").count, reply.gone.count], [0, 0, 0], "\(note) \(reply)", line: line)
        XCTAssertEqual(reply.news?["truncated"], .bool(false), note, line: line)
    }

    /// Nothing was told, so no look at the page after the click can hide that it came too early.
    func testAClickIsAnsweredWhenThePageHasHadIt() async throws {
        let (r, view, seen) = try await opened(Self.live("p.textContent='After'", "<script>b.onmousedown=()=>{const e=Date.now()+300;while(Date.now()<e);}</script>"))
        r.commands.owners[r.id()]?.reader(of: view).tellsNew()
        let reply = try await r.send("web.click", ["ref": seen.ref("Go")]), after = try await r.send("web.snapshot")
        assertDone(reply)
        XCTAssertTrue(reply.news == nil, "\(reply)")
        _ = try after.ref("After")
    }

    /// The page swallows the event before its own code, or wrote its document anew (ours listens again, #2976); or the button
    /// is in a frame without scripts, where no script of ours hears it. The click worked each time.
    func testAClickNoScriptOfOursHearsIsNoError() async throws {
        let button = "<button aria-label=Written onclick=\"parent.CLICKS++\">x</button>"
        let ways: [(String, String, String, Bool?)] = [("swallowed", "addEventListener('mouseup',e=>e.stopImmediatePropagation(),true)", "Go", false),
                    ("written", "document.open();document.write(`\(button)`);document.close()", "Written", false),
                    ("frame", "const f=document.createElement('iframe');f.sandbox='allow-same-origin';f.srcdoc='<button aria-label=Framed>x</button>';box.append(f)", "Framed", nil)]
        for (way, script, name, waits) in ways {
            let (r, view, _) = try await opened(Self.live(""))
            _ = await js(view, "(()=>{\(script);return 1})()")
            try await Task.sleep(for: .milliseconds(300))
            let seen = try await r.send("web.snapshot"), start = ContinuousClock.now, reply = try await r.send("web.click", ["ref": seen.ref(name)])
            let time = ContinuousClock.now - start
            assertDone(reply, way)
            XCTAssertLessThan(time, .seconds(4), way)
            if let waits { XCTAssertEqual(time >= .milliseconds(1900), waits, "\(way) \(time)") }
            if name != "Framed" { await has(view, "CLICKS", "1") }
        }
    }

    func testAPageThatHangsInAClickSaysSo() async throws {
        let (r, _, seen) = try await opened(Self.live("", "<script>b.onmousedown=()=>{const e=Date.now()+3500;while(Date.now()<e);}</script>"))
        assertRefused(try await r.send("web.click", ["ref": seen.ref("Go")]), "unresponsive", "it got a click")
    }

    func testChangesSayWhatIsOther() async throws {
        let (r, view, seen) = try await opened(Self.live("p.textContent='Other';put('Fresh','button');q.remove();const e=put('Unseen');e.style.display='none'"))
        let quiet = try seen.ref("Quiet"), idle = try seen.ref("Idle"), go = try seen.ref("Go")
        assertNothing(try await r.send("web.click", ["ref": idle]))
        let first = try await r.send("web.click", ["ref": go])
        XCTAssertEqual(first.told("added").compactMap { $0["label"] }, [.string("Fresh")], "\(first)")
        XCTAssertEqual(first.told("changed").compactMap { $0["text"] }, [.string("Other")], "\(first)")
        XCTAssertEqual(first.gone, [quiet], "\(first)")
        XCTAssertEqual(first.news?["settled"], .bool(true))
        XCTAssertEqual(first.news?["truncated"], .bool(false))
        let again = try await r.send("web.type", ["ref": seen.ref("Name"), "text": "Ada"])
        XCTAssertEqual(again.news?["base"], first.news?["snapshot"], "compared with what was told last")
        XCTAssertEqual(again.told("changed").map { [$0["label"], $0["value"], $0["focused"]] }, [[.string("Name"), .string("Ada"), .bool(true)]], "\(again)")
        XCTAssertEqual(again.told("added").count + again.gone.count, 0, "\(again)")
        // The focus leaves the field; the new ref and the one that was not listed are good.
        let fresh = try await r.send("web.click", ["ref": first.newRef("Fresh")])
        XCTAssertEqual(fresh.told("changed").map { [$0["label"], $0["focused"]] }, [[.string("Name"), nil]], "\(fresh)")
        assertDone(try await r.send("web.click", ["ref": go]))
        await has(view, "CLICKS", "2")
    }

    /// One that looks the same is another one.
    func testAnElementIsFoundByItselfNotByItsLabel() async throws {
        let (r, _, seen) = try await opened(Self.live("const c=n.cloneNode(true);n.replaceWith(c)")), idle = try seen.ref("Idle")
        let reply = try await r.send("web.click", ["ref": seen.ref("Go")])
        XCTAssertEqual(reply.gone, [idle], "\(reply)")
        XCTAssertEqual(reply.told("added").compactMap { $0["label"] }, [.string("Idle")], "\(reply)")
        assertRefused(try await r.send("web.click", ["ref": idle]), "conflict", "replaced")
        assertNothing(try await r.send("web.click", ["ref": reply.newRef("Idle")]))
    }

    func testASecretOnlySaysFilled() async throws {
        let (r, _, seen) = try await opened(Self.live("i.type='password'"))
        for name in ["Secret", "Code", "Card"] {
            let reply = try await r.send("web.type", ["ref": seen.ref(name), "text": "4929123"]), node = reply.told("changed").first { $0["label"] == .string(name) }
            XCTAssertEqual(node?["filled"], .bool(true), "\(name) \(reply)")
            XCTAssertTrue(node?["value"] == nil, name)
            XCTAssertFalse("\(reply)".contains("4929"), "\(name) \(reply)")
        }
        let shown = try await r.send("web.type", ["ref": seen.ref("Name"), "text": "opensesame"])
        XCTAssertTrue("\(shown)".contains("opensesame"))
        let turned = try await r.send("web.click", ["ref": seen.ref("Go")]), node = turned.told("changed").first { $0["label"] == .string("Name") }
        XCTAssertEqual(node?["filled"], .bool(true), "\(turned)")
        XCTAssertFalse("\(turned)".contains("opensesame"), "\(turned)")
    }

    /// What did not fit was not told, so it comes with the next changes.
    func testTheListIsCut() async throws {
        let (r, _, seen) = try await opened(Self.live("if(++N==1)for(let k=0;k<100;k++)put('Line '+k)")), go = try seen.ref("Go")
        let many = try await r.send("web.click", ["ref": go]), rest = try await r.send("web.click", ["ref": go])
        XCTAssertEqual(many.told("added").count, 60)
        XCTAssertEqual(many.news?["truncated"], .bool(true))
        XCTAssertEqual(rest.told("added").compactMap { $0["text"] }, (60..<100).map { .string("Line \($0)") })
        XCTAssertEqual(rest.news?["truncated"], .bool(false))
        assertNothing(try await r.send("web.click", ["ref": go]))

        let (s, _, before) = try await opened(Self.live("for(let k=0;k<50;k++)put('\u{e9}'.repeat(400))"))
        let wide = try await s.send("web.click", ["ref": before.ref("Go")]), size = try JSONEncoder().encode(XCTUnwrap(wide["changes"])).count
        XCTAssertEqual(wide.news?["truncated"], .bool(true))
        XCTAssertLessThanOrEqual(size, 16 * 1024)
        XCTAssertGreaterThan(size, 12 * 1024)
    }

    /// No timer: a page that is not on screen has slow ones.
    func testAPageThatNeverSettlesStillAnswers() async throws {
        let (r, _, seen) = try await opened(Self.live("const c=new MessageChannel;c.port1.onmessage=()=>{p.textContent=++N;c.port2.postMessage(0)};c.port2.postMessage(0)"))
        let start = ContinuousClock.now, reply = try await r.send("web.click", ["ref": seen.ref("Go")])
        assertDone(reply)
        XCTAssertEqual(reply.news?["settled"], .bool(false), "\(reply)")
        XCTAssertEqual(reply.told("changed").count, 1, "\(reply)")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
    }

    /// #2966. The next command tells nothing of an older window.
    func testAClickSaysWhatCameOfANewWindow() async throws {
        let blank = "<form id=f target=_blank action=/two></form>", post = "<form id=f target=_blank method=post action=/two></form>"
        for (go, more, why) in [("window.open('/two')", "", nil), ("f.requestSubmit()", blank, nil), ("f.requestSubmit()", post, "it would send a form (POST)"),
                                ("window.open('about:blank')", "", "it has no address of its own"), ("window.open('http://other.example.test/two')", "", "blocked other.example.test")] {
            let (r, _, seen) = try await opened(Self.live(go, more)), reply = try await r.send("web.click", ["ref": seen.ref("Go")])
            assertDone(reply, go)
            guard let why else {
                XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(go) \(reply)")
                XCTAssertTrue(reply["window"] == nil, "\(go) \(reply)")
                continue
            }
            XCTAssertEqual(reply["window"], .string("the page wanted a new window, and nothing was opened: \(why)"), "\(go) \(reply)")
            XCTAssertTrue(reply.news != nil, "the page is still there: \(reply)")
            XCTAssertEqual(r.server.saw("/two"), 0, go)
            let next = try await r.send("web.click", ["ref": seen.ref("Idle")])
            assertDone(next, go)
            XCTAssertTrue(next["window"] == nil, "\(go) \(next)")
        }
    }

    func testAnotherPageHasNoList() async throws {
        for path in ["/two", "/never"] {
            let (r, _, seen) = try await opened(Self.live("", "<a id=a href=\(path)>Away</a>"))
            let reply = try await r.send("web.click", ["ref": seen.ref("Away")])
            assertDone(reply, path)
            XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(path) \(reply)")
            if path == "/never" { continue }
            let key = try await r.send("web.type", ["key": "tab"])
            assertDone(key)
            XCTAssertTrue(key.news == nil, "nothing was told of this page yet: \(key)")
            _ = try await r.send("web.snapshot")
            assertNothing(try await r.send("web.type", ["key": "escape"]))
        }
    }

    /// The click was sent, so an error would make the agent click twice.
    func testNoTroubleAfterTheClickIsAnError() async throws {
        let (r, view, seen) = try await opened(Self.live("const e=Date.now()+2500;while(Date.now()<e);")), hung = try await r.send("web.click", ["ref": seen.ref("Go")])
        assertDone(hung)
        XCTAssertEqual(hung["changes"], .null, "\(hung)")
        XCTAssertEqual(hung["reason"], .string("the page did not answer in time"))
        await has(view, "CLICKS", "1")

        let (s, page, told) = try await opened(Self.live("p.textContent='Other'")), idle = try told.ref("Idle")
        var second: [ControlReply] = []
        s.commands.pause = { _ in
            for (command, args) in [("web.snapshot", [:]), ("web.click", ["ref": idle])] {
                if let reply = try? await s.send(command, args) { second.append(reply) }
            }
            page.guardian.webViewWebContentProcessDidTerminate(page)
        }
        let crashed = try await s.send("web.click", ["ref": told.ref("Go")])
        assertDone(crashed)
        XCTAssertEqual(crashed["changes"], .null, "\(crashed)")
        XCTAssertEqual(crashed["reason"], .string("the page crashed: use web.open with this block"))
        XCTAssertEqual(second.map(\.code), ["busy", "busy"], "one command at a time, also during the looks")

        let (t, _, last) = try await opened(Self.live("p.textContent='Other'")), id = t.id()
        t.commands.pause = { _ in t.blocks.close(id) }
        let closed = try await t.send("web.click", ["ref": last.ref("Go")])
        assertRefused(closed, "gone", "closed")
        XCTAssertFalse("\(closed)".contains("Other"))
    }

    func testHowLongARefOfChangesIsGood() async throws {
        let (r, _, seen) = try await opened(Self.live("put('B'+(++N),'button')")), go = try seen.ref("Go")
        var refs: [String] = []
        for n in 1...21 {
            let reply = try await r.send("web.click", ["ref": go])
            refs.append(try reply.newRef("B\(n)"))
        }
        let oldest = try XCTUnwrap(refs.first), newest = try XCTUnwrap(refs.last), next = try XCTUnwrap(refs.dropFirst().first)
        assertRefused(try await r.send("web.click", ["ref": oldest]), "conflict", "snapshot")
        assertNothing(try await r.send("web.click", ["ref": next]))
        _ = try await r.send("web.snapshot")
        assertNothing(try await r.send("web.click", ["ref": newest]), "told after the older of the two snapshots")
        _ = try await r.send("web.snapshot")
        assertRefused(try await r.send("web.click", ["ref": newest]), "conflict", "snapshot")
    }

    /// The numbers go to the log; a limit on them would only measure the machine.
    func testChangesOnALargePage() async throws {
        let (r, view, seen) = try await opened(Self.live("p.textContent='Other '+(++N)", (0..<1900).map { "<p>Line \($0)</p>" }.joined()))
        XCTAssertTrue(seen.ok)
        for _ in 0..<5 {
            let start = ContinuousClock.now, few = try await r.send("web.snapshot"), long = ContinuousClock.now - start
            XCTAssertEqual(few.nodes.count, 500)
            print("#2953 cost: a snapshot with the default max \(long)")
        }
        for _ in 0..<3 {
            let all = try await r.send("web.snapshot", ["max": 2000]), go = try all.ref("Go")
            XCTAssertGreaterThan(all.nodes.count, 1900)
            var start = ContinuousClock.now
            let with = try await r.send("web.click", ["ref": go]), long = ContinuousClock.now - start
            XCTAssertEqual(with.told("changed").count, 1, "\(with)")
            XCTAssertEqual(with.news?["truncated"], .bool(false))
            r.commands.owners[r.id()]?.reader(of: view).tellsNew()
            start = .now
            assertDone(try await r.send("web.click", ["ref": go]))
            print("#2839 cost: a click with changes \(long), without \(ContinuousClock.now - start)")
        }
    }

    /// #2956.
    func testAClickTellsTheNewStateOfADrawnBox() async throws {
        let html = Self.live("", "<style>.r input{width:100%;height:100%;margin:0}</style><div class=r><table><tr><td>\(Drawn.mui("aria-label=Row"))</td></tr></table>\(Drawn.muiSwitch("role=switch aria-label=Wifi").replacingOccurrences(of: "width:300%", with: "width:300%!important"))</div>")
        let (r, _, seen) = try await opened(html)
        for (name, role) in [("Row", "checkbox"), ("Wifi", "switch")] {
            let done = try await r.send("web.click", ["ref": seen.ref(name)])
            assertDone(done, name)
            let changed = done.told("changed").filter { $0["label"] == .string(name) }
            XCTAssertEqual(changed.map { $0["role"] }, [.string(role)], "\(done)")
            XCTAssertEqual(changed.map { $0["checked"] }, [.bool(true)], "\(done)")
        }
    }

    /// #2962: the name of the file beside the button is the only news.
    func testAFileNameBesideAnUploadLabelIsNews() async throws {
        let (r, _, seen) = try await opened(Self.live("fn.textContent='a.txt'", "<label>Upload<input type=file onclick='return false' style='display:none'></label><span id=fn></span>"))
        XCTAssertFalse(try seen.ref("Upload").isEmpty)
        let done = try await r.send("web.click", ["ref": seen.ref("Go")])
        assertDone(done)
        XCTAssertEqual(done.told("added").map { $0["text"] }, [.string("a.txt")], "\(done)")
        XCTAssertEqual([done.told("changed").count, done.gone.count], [0, 0], "\(done)")
    }

    // MARK: a page whose snapshot was cut (#2953)

    func testChangesOnAPageWhoseSnapshotWasCut() async throws {
        let go = """
        if(++N==1){put('Fresh','button');p.textContent='Other';l550.textContent='Untold';l560.remove();document.body.append(Object.assign(document.createElement('p'),{id:'end',textContent:'Last'}))}
        if(N==2){l551.remove();l552.textContent='Untold too'}
        if(N==3)document.getElementById('end').textContent='Later';
        """
        let (r, _, seen) = try await opened(Self.live(go, (0..<600).map { "<p id=l\($0)>Line \($0)</p>" }.joined())), ref = try seen.ref("Go")
        XCTAssertEqual(seen.nodes.count, 500)
        XCTAssertEqual(seen["truncated"], .bool(true))
        guard case .number(let number)? = seen["snapshot"] else { return XCTFail("\(seen)") }
        assertRefused(try await r.send("web.click", ["ref": "s\(Int(number)):e501"]), "conflict")
        let first = try await r.send("web.click", ["ref": ref])
        XCTAssertEqual(first.told("added").map { $0["label"] ?? $0["text"] }, [.string("Fresh"), .string("Last")], "\(first)")
        XCTAssertEqual(first.told("changed").compactMap { $0["text"] }, [.string("Other")], "\(first)")
        XCTAssertEqual(first.gone, [])
        XCTAssertEqual(first.news?["truncated"], .bool(false))
        assertNothing(try await r.send("web.click", ["ref": ref]), "what the agent never got changes and goes")
        // The next snapshot does not reach what `changes` told of.
        let again = try await r.send("web.snapshot"), later = try await r.send("web.click", ["ref": again.ref("Go")])
        XCTAssertFalse(again.nodes.contains { $0["text"] == .string("Last") })
        XCTAssertEqual(later.told("changed").compactMap { $0["text"] }, [.string("Later")], "\(later)")
        XCTAssertEqual(later.told("added").count + later.gone.count, 0, "\(later)")
        XCTAssertEqual(later.news?["truncated"], .bool(false))
    }

    /// What moves up from below the 2000th node is old, and nobody can tell.
    func testAPageThatIsNotReadToItsEndSaysSo() async throws {
        let (r, _, seen) = try await opened(Self.live("q.remove();n.remove()", (0..<2100).map { "<p>Line \($0)</p>" }.joined()))
        let quiet = try seen.ref("Quiet"), idle = try seen.ref("Idle"), reply = try await r.send("web.click", ["ref": seen.ref("Go")])
        XCTAssertEqual(Set(reply.gone), [quiet, idle], "\(reply)")
        XCTAssertEqual(reply.told("added").count + reply.told("changed").count, 0, "\(reply)")
        XCTAssertEqual(reply.news?["truncated"], .bool(true))
    }

    // MARK: several steps (#2953)

    private func assertStopped(_ reply: ControlReply, after steps: Int, _ code: String, _ words: String = "", sent: Int? = nil, line: UInt = #line) {
        XCTAssertEqual(reply["done"], .bool(false), "\(reply)", line: line)
        XCTAssertEqual(reply["steps"], .number(Double(steps)), "\(reply)", line: line)
        guard case .object(let stop)? = reply["stopped"], case .string(let message)? = stop["message"] else { return XCTFail("\(reply)", line: line) }
        XCTAssertEqual(stop["step"], .number(Double(steps + 1)), "\(reply)", line: line)
        XCTAssertEqual(stop["code"], .string(code), "\(reply)", line: line)
        XCTAssertEqual(stop["sent"], sent.map { .number(Double($0)) }, "\(reply)", line: line)
        XCTAssertTrue(words.isEmpty || message.contains(words), "\(reply)", line: line)
    }

    func testSeveralStepsGiveOneAnswer() async throws {
        let (r, view, seen) = try await opened()
        let reply = try await r.steps([["type": ["ref": seen.ref("Name"), "text": "Ada"]], r.typing(["ref": seen.ref("Notes"), "text": "xy", "keys": true, "key": "tab"]),
                                                            ["click": seen.ref("Greet")]])
        assertDone(reply)
        XCTAssertEqual(reply["steps"], .number(3))
        XCTAssertTrue(reply["stopped"] == nil)
        XCTAssertEqual(reply["loading"], .bool(false))
        XCTAssertEqual(reply.news?["base"], seen["snapshot"], "compared with what was told before the call")
        XCTAssertEqual(reply.told("added").compactMap { $0["text"] }, [.string("Hello Ada")], "\(reply)")
        let values = reply.told("changed").compactMap { $0["value"] }
        XCTAssertTrue(values.contains(.string("Ada")) && values.contains(.string("xy")), "\(reply)")
        await has(view, "CLICKS", "1")
        assertNothing(try await r.send("web.type", ["key": "escape"]), "it was told")
    }

    func testABadStepMeansThatNothingIsSent() async throws {
        let (r, view, seen) = try await opened(), ref = try seen.ref("Notes"), greet = try seen.ref("Greet"), good: [String: Any] = ["click": greet]
        let bad: [[String: Any]] = [[:], ["click": 5], ["press": greet], ["click": greet, "type": ["key": "tab"]], ["type": ["ref": ref]], ["type": ["ref": ref, "text": "a", "color": "red"]],
                                    r.typing(["ref": ref, "text": 5]), ["type": ["key": "f1"]], ["type": ["text": "a"]], r.typing(["ref": ref, "text": String(repeating: "a", count: 4097), "keys": true])]
        for step in bad { assertRefused(try await r.steps([good, good, step]), "invalid", "step 3") }
        for count in [0, 21] { assertRefused(try await r.steps(Array(repeating: good, count: count)), "invalid", "1 to 20") }
        await has(view, "LOG.length", "0")
    }

    func testAStepOnAReplacedElementStopsTheRest() async throws {
        let (r, view, seen) = try await opened(Self.live("const c=n.cloneNode(true);n.replaceWith(c)")), go: [String: Any] = try ["click": seen.ref("Go")], idle = try seen.ref("Idle")
        let reply = try await r.steps([go, ["click": idle], go])
        assertStopped(reply, after: 1, "conflict", "replaced")
        XCTAssertEqual(reply.gone, [idle], "\(reply)")
        await has(view, "CLICKS", "1")
        let first = try await r.steps([["click": idle], go]), single = try await r.send("web.click", ["ref": idle])
        assertRefused(first, "conflict", "replaced")
        XCTAssertEqual(first.error, single.error)
        await has(view, "CLICKS", "1")
    }

    /// Also when nothing was told of the page, so that there is nothing to compare.
    func testAStepThatOpensAnotherPageStopsTheRest() async throws {
        for (path, isTold) in [("/two", true), ("/two", false), ("/never", true), ("/never", false)] {
            let (r, view, seen) = try await opened(Self.live("", "<a id=a href=\(path)>Away</a>")), away: [String: Any] = try ["click": seen.ref("Away")]
            if !isTold { r.commands.owners[r.id()]?.reader(of: view).tellsNew() }
            let reply = try await r.steps([away, ["type": ["key": "tab"]]])
            assertStopped(reply, after: 1, "gone", "another page")
            XCTAssertEqual(reply["changes"], isTold ? .object(["newPage": .bool(true)]) : nil, "\(path) \(reply)")
        }
        let (r, _, seen) = try await opened(Self.live("", "<a id=a href=/two>Away</a>")), last = try await r.steps([["click": seen.ref("Away")]])
        assertDone(last, "no step is left")
        XCTAssertEqual(last["changes"], .object(["newPage": .bool(true)]), "\(last)")
    }

    /// #3084: the page asks for `/held` and does nothing at all until the site is told to let it go on, so no row rests on how long
    /// this Mac takes. `T`: when it did, for a row that is red.
    private static let hold = "const x=new XMLHttpRequest;x.open('GET','/held?k=x',false);T.push('hangs '+Date.now());x.send();T.push('goes on '+Date.now());"

    /// What web.steps [click, click] did and when.
    @MainActor private final class StepsWatch {
        let rig: CommandRig
        private(set) var times: [String] = [], begun = 0, looks = 0
        private let reader: WebReader?
        private var located: Int?, clicks = 0, watch: Task<Void, Never>?

        /// `asked`: gets the number of each question to the page after click 1, once it is out.
        init(_ rig: CommandRig, _ view: WebBlockView, asked: @escaping @MainActor (Int) -> Void = { _ in }) {
            self.rig = rig
            reader = rig.commands.owners[rig.id()]?.reader(of: view)
            // The first wait of a click: its element was found, so the next question to the page is a look.
            rig.during = { [weak self] in
                guard let self, clicks <= begun else { return }
                if clicks == 0 { located = reader?.calls }
                clicks += 1
                note("click \(clicks)")
            }
            // The clock is read right before a step is begun, and during one. After a look it is the second step.
            rig.commands.clock = { [weak self] in
                if let self, begun == 0, looksNow > 0 {
                    begun = 1
                    note("step 2 is begun")
                    letGo()
                }
                return ContinuousClock.now
            }
            watch = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    while begun == 0, looks < looksNow {
                        looks += 1
                        note("look \(looks)")
                        asked(looks)
                    }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
        }

        private var looksNow: Int { located.map { (reader?.calls ?? 0) - $0 } ?? 0 }
        private func note(_ what: String) { times.append("\(what) \(Int(Date().timeIntervalSince1970 * 1000))") }
        /// The page goes on from `hold`, and does not stop there again.
        func letGo() { rig.site.answer(.init(target: "/hold?k=x")) { _ in } }
        func end() {
            watch?.cancel()
            letGo()
        }
    }

    /// The page answers the first look after click 1 and hangs before the second one is asked. `asked`: 2 is that look, 3 the last question.
    private func hungAfterALook(limit: Duration = .seconds(1), _ asked: @escaping @MainActor (StepsWatch, CommandRig, WebBlockView, Int) -> Void = { _, _, _, _ in }, line: UInt = #line) async throws
        -> (reply: ControlReply, watch: StepsWatch, view: WebBlockView) {
        for _ in 0..<3 {
            let (r, view, seen) = try await opened(Self.live("p.textContent='Other'", "<script>var T=[]</script>")), go: [String: Any] = try ["click": seen.ref("Go")]
            var hangs = false
            weak var its: StepsWatch?
            r.commands.answerLimit = limit
            let watch = StepsWatch(r, view) { number in if let its { asked(its, r, view, number) } }
            its = watch
            r.commands.pause = { wait in
                if !hangs {
                    hangs = true
                    _ = await self.js(view, "(setTimeout(()=>{\(Self.hold)}),1)")
                    let came = await self.until { r.server.saw("/held") > 0 }
                    XCTAssertTrue(came, "the page does not hang", line: line)
                }
                try? await Task.sleep(for: wait)
            }
            let reply = try await r.steps([go, go])
            watch.end()
            if hangs { return (reply, watch, view) }
            // On a very slow Mac the first look can take the whole second. Then there is no second one, and this row has nothing to see.
        }
        throw ControlError("the first look took the whole second three times")
    }

    func testAPageInMotionDoesNotStopTheSteps() async throws {
        let (r, _, seen) = try await opened(Self.live("const c=new MessageChannel;c.port1.onmessage=()=>{p.textContent=++N;c.port2.postMessage(0)};c.port2.postMessage(0)"))
        let reply = try await r.steps([["click": seen.ref("Go")], ["click": seen.ref("Idle")]])
        assertDone(reply)
        XCTAssertEqual(reply["steps"], .number(2))
        XCTAssertEqual(reply.news?["settled"], .bool(false), "\(reply)")
    }

    /// #3084: it hangs until the answer is there or step 2 is begun. That the first look gets no answer rests on this: the page
    /// tells of the mouse-up before its own code runs, and the look is asked after that.
    func testAPageThatHangsInItsClickStopsTheSteps() async throws {
        let (r, view, seen) = try await opened(Self.live("if(CLICKS==1){\(Self.hold)}", "<script>var T=[]</script>")), go: [String: Any] = try ["click": seen.ref("Go")]
        let watch = StepsWatch(r, view), reply = try await r.steps([go, go])
        watch.end()
        await has(view, "CLICKS", "1")
        let page = await js(view, "T"), note = "\(watch.times), the page: \(page)"
        XCTAssertEqual(watch.begun, 0, note)
        XCTAssertTrue(page.contains("hangs"), note)
        XCTAssertEqual(reply["reason"], .string("the page did not answer in time"), "\(note) \(reply)")
        assertStopped(reply, after: 1, "unresponsive", "did not answer in time")
    }

    /// #3084.
    func testAPageThatHangsAfterItAnsweredALookStopsTheSteps() async throws {
        let (reply, watch, view) = try await hungAfterALook()
        await has(view, "CLICKS", "1")
        let page = await js(view, "T"), note = "\(watch.times), the page: \(page)"
        XCTAssertEqual(watch.begun, 0, note)
        assertStopped(reply, after: 1, "unresponsive", "did not answer in time")
    }

    /// #3084: the second is over during its second look, but it does answer. A long limit, so that a stall of this Mac before the
    /// page is let go does not count as the page's.
    func testASlowPageDoesNotStopTheSteps() async throws {
        let (reply, watch, view) = try await hungAfterALook(limit: .seconds(20)) { watch, _, _, number in if number == 3 { watch.letGo() } }
        assertDone(reply, "\(watch.times)")
        XCTAssertEqual(reply["steps"], .number(2), "\(watch.times) \(reply)")
        XCTAssertTrue(watch.looks >= 3, "it was asked once more: \(watch.times)")
        await has(view, "CLICKS", "2")
    }

    /// #3084.
    func testWhatEndsTheStepsDuringTheLastQuestion() async throws {
        for way in ["closed", "crashed", "taken"] {
            let (reply, watch, view) = try await hungAfterALook { watch, r, view, number in
                guard number == 3 else { return }
                switch way {
                case "closed": r.blocks.close(r.id())
                case "crashed": view.guardian.webViewWebContentProcessDidTerminate(view)
                default:
                    XCTAssertTrue(r.commands.owners[r.id()]?.taking.take() == true)
                    watch.letGo()   // it answers, and that does not count any more
                }
            }
            XCTAssertEqual(watch.begun, 0, "\(way) \(watch.times)")
            XCTAssertTrue(watch.looks >= 3, "\(way) \(watch.times)")
            switch way {
            case "closed": assertRefused(reply, "gone", "closed")
            case "crashed": assertStopped(reply, after: 1, "gone", "crashed")
            default:
                assertStopped(reply, after: 1, "busy", "the person has the page")
                XCTAssertEqual(reply["taken"], .bool(true), "\(reply)")
                await has(view, "CLICKS", "1")
            }
        }
    }

    func testWhatEndsTheStepsBetweenTwoOfThem() async throws {
        for way in ["closed", "crashed", "caller"] {
            let (r, view, seen) = try await opened(Self.live("p.textContent='Other'")), id = r.id(), go: [String: Any] = try ["click": seen.ref("Go")]
            let call = Task { try await r.send("web.steps", ["steps": [go, go]]) }
            r.commands.pause = { _ in
                switch way {
                case "closed": r.blocks.close(id)
                case "crashed": view.guardian.webViewWebContentProcessDidTerminate(view)
                default: call.cancel()
                }
            }
            let reply = try await call.value
            if way == "crashed" {
                assertStopped(reply, after: 1, "gone", "crashed")
                XCTAssertEqual(reply["changes"], .null, "\(reply)")
            } else {
                assertRefused(reply, "gone", way)
                XCTAssertFalse("\(reply)".contains("Other"), way)
            }
            if way == "caller" { await has(view, "CLICKS", "1") }
        }
    }

    func testTheTimeLimitStopsTheSteps() async throws {
        // Over before the second step, and too short for its 200 keys.
        for (passed, second) in [(60, ["key": "tab"]), (59, ["text": String(repeating: "k", count: 200), "keys": true])] as [(Int, [String: Any])] {
            let (r, view, seen) = try await opened(), notes = try seen.ref("Notes")
            var later = Duration.zero
            r.commands.clock = { ContinuousClock.now + later }
            r.commands.pause = { _ in later = .seconds(passed) }
            let reply = try await r.steps([["click": seen.ref("Greet")], r.typing(second.merging(["ref": notes]) { a, _ in a })])
            assertStopped(reply, after: 1, "deadline", "not begun")
            await has(view, "LOG.filter(e=>e.endsWith('@ta')).length+ta.value.length", "0")
        }
        // Over in the middle of a text.
        let (r, view, seen) = try await opened()
        var later = Duration.zero
        r.commands.clock = { ContinuousClock.now + later }
        r.during = {
            if later == .zero, await self.js(view, "ta.value.length") != "0" {
                later = .seconds(60)
                try? await Task.sleep(for: .seconds(1))   // ends with the step
            }
        }
        let reply = try await r.steps([["click": seen.ref("Greet")], ["type": ["ref": seen.ref("Notes"), "text": String(repeating: "b", count: 450)]]])
        assertStopped(reply, after: 1, "deadline", "ended", sent: 200)
        XCTAssertTrue(reply.news != nil, "\(reply)")
        await has(view, "ta.value.length", "200")
    }
}
