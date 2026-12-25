import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class ConsoleHost: WebBlockHost {
    private(set) var placed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append(id); return .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class FrameCatch: NSObject, WKScriptMessageHandler {
    var origin: WKSecurityOrigin?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { origin = message.frameInfo.securityOrigin }
}

private struct Entry: Equatable {
    var n = 0, level = "", text = "", at = -1.0, count = 0
}

@MainActor private final class ConsoleRig {
    let blocks: WebBlocks, host = ConsoleHost(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    var id = "w-none"

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer) {
        (self.blocks, self.site, self.server) = (blocks, site, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func console() throws -> WebConsole { try XCTUnwrap(commands.owners[id]).console }

    func send(_ command: String, _ args: [String: Any] = [:], from: String = "api") async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": id]) { given, _ in given }, "from": from] as [String: Any]))
    }

    func entries(_ args: [String: Any] = [:], line: UInt = #line) async throws -> [Entry] { try await send("web.console", args).entries(line: line) }
    func texts(_ args: [String: Any] = [:], line: UInt = #line) async throws -> [String] { try await entries(args, line: line).map(\.text) }

    /// Begins a script of the page and does not wait for it.
    func begins(_ script: String) throws { try view().evaluateJavaScript(script) { _, _ in } }

    /// In a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { ContinuousClock.now + .seconds(60) }
    }

    /// A button of the person that the page itself never gets.
    func takes() throws {
        try view().input.noted(XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: try view().convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func number(_ key: String) -> Int { if case .number(let n)? = self[key] { Int(n) } else { -1 } }
    func entries(line: UInt = #line) -> [Entry] {
        guard case .array(let all)? = self["entries"] else { XCTFail("no entries in \(self)", line: line); return [] }
        return all.map {
            guard case .object(let o) = $0, o.keys.sorted() == ["at", "count", "level", "n", "text"], case .number(let n)? = o["n"], case .string(let level)? = o["level"],
                  case .string(let text)? = o["text"], case .number(let at)? = o["at"], case .number(let count)? = o["count"] else { XCTFail("\($0)", line: line); return Entry() }
            return Entry(n: Int(n), level: level, text: text, at: at, count: Int(count))
        }
    }
}

/// #2968: web.console.
@MainActor final class WebConsoleTests: WebBlockTestCase {
    private static func page(_ script: String, _ more: String = "") -> String { "<!doctype html><meta charset=utf-8><title>one</title><p>Words</p>\(more)<script>\(script)</script>" }

    private func rig(_ script: String = "", _ more: String = "", opens: Bool = true, line: UInt = #line) async throws -> ConsoleRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), r = ConsoleRig(blocks: blocks(proxy.proxy), site: site, server: local)
        site.page("/one", Self.page(script, more))
        site.page("/two", Self.page("console.log('two')"))
        addTeardownBlock { @MainActor in
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        guard opens else { return r }
        let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": local.url("/one")], "from": "api"] as [String: Any]))
        guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { XCTFail("\(reply)", line: line); return r }
        r.id = id
        try r.show()
        return r
    }

    /// As the script sends it, or not.
    private func bundle(_ parts: Any...) -> [Any] { parts }

    private func assertRefused(_ reply: ControlReply, _ code: String, line: UInt = #line) {
        XCTAssertFalse(reply.ok, "\(reply)", line: line)
        XCTAssertEqual(reply.code, code, "\(reply)", line: line)
    }

    // MARK: what is told

    func testEachLevelAndWhatNobodyCaught() async throws {
        let r = try await rig("""
        for (const l of ['error','warn','info','log','debug']) console[l](l, 1);
        console.trace('here'); console.assert(true, 'no'); console.assert(false, 'yes', 2); console.table([1]); console.dir({a:1}); console.group('G'); console.log(); console.count('c');
        setTimeout(() => { throw new Error('late') }); setTimeout(() => { throw 'only text' }); Promise.reject(new TypeError('nobody')); Promise.reject(7);
        Promise.reject(1).catch(() => {}); try { throw new Error('caught') } catch {}
        addEventListener('error', e => e.stopImmediatePropagation(), true);
        """, "<img src='/gone.png?token=abc'>")
        r.site.redirect("/gone.png", to: "http://127.0.0.1:1/")   // the port of nobody
        var all: [Entry] = []
        let isThere = await until { all = (try? await r.entries()) ?? []; return all.filter { $0.level == "uncaught" }.count == 4 && all.contains { $0.text.hasPrefix("could not load") } }
        XCTAssertTrue(isThere, "\(all)")
        let written = all.filter { $0.level != "uncaught" && !$0.text.hasPrefix("could") }
        XCTAssertEqual(written.map(\.level), ["error", "warn", "info", "log", "debug", "log", "error", "log", "log", "log"])
        XCTAssertEqual(written.map(\.text), ["error 1", "warn 1", "info 1", "log 1", "debug 1", "Trace: here", "Assertion failed: yes 2", "[1]", "{a: 1}", "G"])
        XCTAssertEqual(all.map(\.n), Array(1...all.count))
        XCTAssertTrue(all.allSatisfy { $0.at >= 0 && $0.at < 60 && $0.count == 1 }, "\(all)")
        let errors = all.filter { $0.level == "uncaught" }.map(\.text)
        XCTAssertTrue(errors.contains { $0.hasPrefix("Error: late\n") } && errors.contains { $0.hasPrefix("only text\n") } && errors.contains { $0.hasPrefix("TypeError: nobody") } && errors.contains("7"), "\(errors)")
        XCTAssertEqual(all.first { $0.text.hasPrefix("could") }.map { [$0.level, $0.text] }, ["error", "could not load <img> \(r.server.url("/gone.png"))"])
        let only = try await r.entries(["errors": true])
        XCTAssertEqual(Set(only.map(\.level)), ["error", "uncaught"])
        XCTAssertEqual(only.count, 7)
    }

    func testWhatAValueBecomes() async throws {
        let rows: [(String, String)] = [
            ("'a', 1, true, null, undefined, 12n, Symbol('s')", "a 1 true null undefined 12 Symbol(s)"),
            ("{a: 1, b: {c: {d: 1}, l: [1, [2]]}, 'e f': 'x'}", "{a: 1, b: {c: {…}, l: […]}, e f: \"x\"}"),
            ("(() => { const o = {a: 1}; o.me = o; return o })()", "{a: 1, me: [cycle]}"),
            ("{get g() { window.RAN = 1; throw 1 }}", "{g: [getter]}"),
            ("new Proxy({}, {ownKeys() { throw 1 }}), 'on'", "[could not be read] on"),
            ("document.getElementById('d'), pw, {el: pw}, document", "<div id=\"d\"> <input id=\"pw\"> {el: <input id=\"pw\">} #document"),
            ("Array.from({length: 23}, (_, i) => i)", "[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, … 3 more]"),
            ("new Map([['k', 1]]), new Set([1]), new Date(0), /a/g, new Uint8Array(1e6), new (class Foo { x = 1 })", "Map(1) {\"k\" => 1} Set(1) {1} 1970-01-01T00:00:00.000Z /a/g Uint8Array(1000000) Foo {x: 1}"),
            ("'%s is %d%% %cred', 'x', 5, 'color:red', 'rest'", "x is 5% red rest"),
            ("2n ** 100000n", "[large bigint]"),
            ("{toString() { throw 1 }, toJSON() { throw 1 }}", "{toString: [function toString], toJSON: [function toJSON]}"),
            ("(() => { const e = new RangeError('bad'); e.stack = 'at x'; return e })()", "RangeError: bad\nat x"),
        ]
        let r = try await rig(rows.map { "console.log(\($0.0));" }.joined(separator: "\n") + "console.warn('é'.repeat(1e6)); console.log('after')", "<div id=d>secret</div><input id=pw value=hunter7>")
        let all = try await r.texts()
        XCTAssertEqual(all.count, rows.count + 2)
        for (row, text) in zip(rows, all) { XCTAssertEqual(text, row.1, row.0) }
        let long = all.dropLast().last ?? ""
        XCTAssertTrue(long.hasPrefix("éé") && long.hasSuffix("é…") && (2000...2048).contains(long.utf8.count), "\(long.utf8.count)")
        XCTAssertEqual(all.last, "after")
        let ran = await js(try r.view(), "window.RAN")
        XCTAssertEqual(ran, "undefined", "a getter of the page was called")
    }

    /// The script a second time, around a console of the row, whose node the row catches: so the row sees both sides.
    func testThePagesOwnFunctionAlwaysRuns() async throws {
        let r = try await rig("""
        const real = console, seen = [];
        window.console = {log(...a) { seen.push(this === console, a.length, a[0] === bad || a[0]); return 'back' }};
        const bad = new Proxy({}, {ownKeys() { throw 1 }, getPrototypeOf() { throw 1 }});
        let hand; addEventListener('consolehand', e => { hand = e.relatedTarget; }, true);
        \(WebConsoleScript.page)
        const off = [console.log('off', 1), hand.data];
        hand.dispatchEvent(new Event('on'));
        const on = [console.log('on'), console.log(bad, 2, 3)];
        hand.dispatchEvent(new Event('give'));
        window.OUT = [off, on, seen, hand.data.replace(/ [0-9.]+ (?=[0-9]+:)/g, ' T ')].join('|');
        window.console = real;
        const first = console.log; console.log = function (...a) { return first.apply(this, ['mine', ...a]); };
        console.log('x'); window.console = {log() {}}; console.log('unheard'); window.console = real;
        window.LOOKS = [typeof window.webkit, Object.keys(window).filter(k => /console.+/i.test(k)).length, console.warn.name].join();
        """)
        let out = await js(try r.view(), "OUT"), looks = await js(try r.view(), "LOOKS"), texts = try await r.texts()
        XCTAssertEqual(out, "back,|back,back|true,2,off,true,1,on,true,3,true|0:log 1 T 2:onlog 1 T 23:[could not be read] 2 3")
        XCTAssertEqual(looks, "undefined,0,warn", "the page finds nothing of ours")
        XCTAssertEqual(texts, ["mine x"])
    }

    // MARK: limits

    func testRepeatsAreOneEntryAndTheNewestLinesStay() async throws {
        let r = try await rig("for (let i = 0; i < 1000; i++) console.log('same')")
        let same = try await r.entries()
        XCTAssertEqual(same.map(\.text), ["same"])
        XCTAssertEqual(same.first?.count, 1000)
        _ = await js(try r.view(), "(() => { for (let i = 0; i < 1000; i++) console.log('line ' + i) })()")
        let reply = try await r.send("web.console", ["since": 2]), all = reply.entries()
        XCTAssertEqual(all.map(\.text), (500..<1000).map { "line \($0)" })
        XCTAssertEqual(reply.number("dropped"), 500)
        XCTAssertEqual(reply["truncated"], .bool(false))
        XCTAssertEqual(reply.number("next"), 1002)
        let kept = try r.console().lines.count
        XCTAssertEqual(kept, 500)
    }

    func testOneAnswerHas64KBAndTheNewestStay() async throws {
        let r = try await rig("for (let i = 0; i < 60; i++) console.log(i + ' ' + '\"/'.repeat(900))")
        let reply = try await r.send("web.console"), all = reply.entries(), bytes = try JSONEncoder().encode(reply.result).count
        XCTAssertEqual(reply["truncated"], .bool(true))
        XCTAssertTrue(all.last?.text.hasPrefix("59 ") == true)
        XCTAssertEqual(all.map(\.n), Array((61 - all.count)..<61))
        XCTAssertTrue((50_000...65_536).contains(bytes), "\(bytes)")
        XCTAssertEqual(reply.number("dropped"), 0)
    }

    func testSinceTellsNothingTwice() async throws {
        let r = try await rig("console.log('a'); console.error('b')"), view = try r.view()
        let first = try await r.send("web.console"), next = first.number("next")
        XCTAssertEqual(first.entries().map(\.text), ["a", "b"])
        XCTAssertEqual(next, 3)
        XCTAssertEqual(first["address"], .string("http://127.0.0.1:\(r.server.port)"))
        let none = try await r.entries(["since": next])
        XCTAssertEqual(none, [])
        _ = await js(view, "console.error('b')")   // the line that was told: another entry
        _ = await js(view, "console.log('c')")
        let more = try await r.entries(["since": next])
        XCTAssertEqual(more.map(\.text), ["b", "c"])
        XCTAssertEqual(more.map(\.n), [3, 4])
        let errors = try await r.texts(["since": 2, "errors": true])
        XCTAssertEqual(errors, ["b", "b"])
        for wrong in [-1, 1.5, 1e300] as [Double] { assertRefused(try await r.send("web.console", ["since": wrong]), "invalid") }
        let far = try await r.entries(["since": 1_000_000])
        XCTAssertEqual(far, [])
    }

    func testAPageThatWritesNothingSendsNothingAndALoopSendsLittle() async throws {
        let r = try await rig(), quiet = try r.console()
        _ = try await r.entries()
        await settle()
        XCTAssertEqual(quiet.came, 0)
        let took = await js(try r.view(), "(() => { const a = performance.now(); for (let i = 0; i < 100000; i++) console.log('x'); return performance.now() - a })()")
        let all = try await r.entries()
        XCTAssertEqual(all.map(\.count), [100_000])
        XCTAssertLessThanOrEqual(quiet.came, 3)
        XCTAssertLessThan(Double(took) ?? .infinity, 3000)
        print("100,000 lines in \(took) ms")
    }

    // MARK: which page

    func testAnotherDocumentStartsEmptyAndAnotherAddressDoesNot() async throws {
        let r = try await rig("console.log('one')"), view = try r.view()
        _ = await js(view, "history.pushState(0, '', '/one/more')")
        _ = await js(view, "console.log('moved')")
        let moved = try await r.texts()
        XCTAssertEqual(moved, ["one", "moved"])
        let open = try await r.send("web.open", ["url": r.server.url("/two")])
        XCTAssertEqual(open["state"], .string("loaded"))
        let two = try await r.send("web.console", ["since": 3])
        XCTAssertEqual(two.entries().map { [$0.text, "\($0.n)"] }, [["two", "3"]], "next of the older page hides nothing")
        XCTAssertEqual(two.number("dropped"), 0)
        let again = try await r.send("web.reload")
        XCTAssertEqual(again["state"], .string("loaded"))
        let reloaded = try await r.entries()
        XCTAssertEqual(reloaded.map(\.text), ["two"])
        XCTAssertEqual(reloaded.map(\.n), [4])
        let console = try r.console()
        try r.view().guardian.webViewWebContentProcessDidTerminate(r.view())
        assertRefused(try await r.send("web.console"), "gone")
        XCTAssertEqual(console.lines, [])
    }

    /// WebKit can keep the page as it was, with its script and an old number, or load it again: both start empty.
    func testAPageThatComesBackFromTheHistoryStartsEmpty() async throws {
        let r = try await rig("console.log('one')")
        _ = await js(try r.view(), "console.log('old')")
        let one = try await r.texts()
        XCTAssertEqual(one, ["one", "old"])
        _ = try await r.send("web.open", ["url": r.server.url("/two")])
        try r.begins("history.back()")
        let isBack = await until { (try? r.view().url?.path) == "/one" && r.blocks.state(of: r.id)?.isLoading == false }
        XCTAssertTrue(isBack)
        await settle()
        _ = await js(try r.view(), "console.log('back')")
        let texts = try await r.texts()
        XCTAssertTrue(texts == ["back"] || texts == ["one", "back"], "\(texts)")
    }

    func testAStrictPageToo() async throws {
        let r = try await rig()
        r.site.page("/strict", Self.page("console.warn('strict', {a: 1}); Promise.reject(new Error('nobody'))"))
        let open = try await r.send("web.open", ["url": r.server.url("/strict"), "strict": true])
        XCTAssertEqual(open["state"], .string("loaded"), "\(open)")
        let all = try await r.entries()
        XCTAssertEqual(all.map(\.level), ["warn", "uncaught"])
        XCTAssertEqual(all.first?.text, "strict {a: 1}")
    }

    func testOnlyFramesOfThePagesOwnSite() async throws {
        let r = try await rig("", "<iframe src=/inner></iframe><iframe sandbox=allow-scripts src=/boxed></iframe><iframe id=o></iframe>")
        r.site.page("/inner", Self.page("console.log('inner')", "<iframe src=/deep></iframe>"))
        r.site.page("/deep", Self.page("console.log('deep')"))
        r.site.page("/boxed", Self.page("console.log('boxed')"))
        r.site.page("/other", Self.page("console.log('other')", "<iframe src=\(r.server.url("/deeper"))></iframe>"))
        r.site.page("/deeper", Self.page("console.log('deeper')"))
        _ = await js(try r.view(), "o.src = 'http://localhost:\(r.server.port)/other'")
        _ = try await r.send("web.reload")
        _ = await js(try r.view(), "o.src = 'http://localhost:\(r.server.port)/other'")
        let isThere = await until { ((try? await r.texts()) ?? []).count >= 2 && r.server.saw("/deeper") > 0 }
        await settle()
        let texts = try await r.texts()
        XCTAssertTrue(isThere)
        XCTAssertEqual(texts.sorted(), ["deep", "inner"])
        let console = try r.console(), before = console.lines, other = bundle(console.turn, 0.0, "0:log 1 1 5:other")
        console.takes(other, isOurs: false)
        XCTAssertEqual(console.lines, before)
        console.takes(other, isOurs: true)
        XCTAssertEqual(console.lines.count, before.count + 1, "the same from a frame of the page counts")
    }

    // MARK: whose lines

    func testWhatIsWrittenWhileThePersonHasThePageIsNeverTold() async throws {
        let r = try await rig("console.log('before')"), view = try r.view(), console = try r.console()
        let before = try await r.texts(), old = console.turn
        XCTAssertEqual(before, ["before"])
        try r.takes()
        let theirs = console.turn
        _ = await js(view, "console.log('typed 1234')")
        assertRefused(try await r.send("web.console"), "busy")
        XCTAssertEqual(console.lines.map(\.text), ["before"])
        try r.begins("console.log('typed 5678')")   // on its way when they give it back
        XCTAssertTrue(r.commands.giveBack(r.id))
        for turn in [old, theirs] { console.takes(bundle(turn, 0.0, "0:log 1 1 5:typed"), isOurs: true) }
        let back = try await r.send("web.console")
        XCTAssertEqual(back.entries().map(\.text), ["before"])
        XCTAssertEqual(back.number("next"), 2)
        XCTAssertEqual(back.number("dropped"), 0)
        _ = await js(view, "console.log('after')")
        let after = try await r.texts()
        XCTAssertEqual(after, ["before", "after"])
    }

    func testAPageThatBeganInTheirTime() async throws {
        let r = try await rig(), view = try r.view(), console = try r.console(), frame = FrameCatch()
        try r.takes()
        _ = await js(view, "location.href = '/two'")
        let came = await until { r.blocks.state(of: r.id)?.isLoading == false && r.server.saw("/two") == 1 && view.url?.path == "/two" }
        XCTAssertTrue(came)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let none = try await r.texts()
        XCTAssertEqual(none, [])
        // A document that tells of itself only after they gave the page back: its first lines count only when it cannot have begun before.
        view.configuration.userContentController.add(frame, contentWorld: .page, name: "frame")
        defer { view.configuration.userContentController.removeScriptMessageHandler(forName: "frame", contentWorld: .page) }
        _ = await js(view, "webkit.messageHandlers.frame.postMessage(0)")
        let isCaught = await until { frame.origin != nil }
        XCTAssertTrue(isCaught)
        let origin = try XCTUnwrap(frame.origin)
        for isTheirs in [true, false] {
            console.replyComes()
            if isTheirs {
                try r.takes()
                XCTAssertTrue(r.commands.giveBack(r.id))
            }
            _ = try await view.evaluateJavaScript("consoleLines.starts(true), 0", in: nil, contentWorld: WebPageNews.world)
            _ = await js(view, "console.log('early')")
            console.committed()
            console.began(origin)
            let early = try await r.texts()
            XCTAssertEqual(early, isTheirs ? [] : ["early"])
        }
    }

    func testAPageOfThePerson() async throws {
        let r = try await rig("console.log('own')", opens: false)
        let answer = await r.commands.openForPerson(beside: "api", address: r.server.url("/one"))
        r.id = r.host.placed.last ?? "w-none"
        XCTAssertEqual(answer, .loaded(r.id))
        let view = try r.view(), console = try r.console()
        _ = await js(view, "console.log('own too')")
        await settle()
        XCTAssertEqual(console.came, 0, "the page is not even asked")
        assertRefused(try await r.send("web.console"), "gone")
        r.commands.setShared(true, for: r.id)
        let none = try await r.texts()
        XCTAssertEqual(none, [])
        _ = await js(view, "console.log('shared')")
        let shared = try await r.texts()
        XCTAssertEqual(shared, ["shared"])
        let open = try await r.send("web.open", ["url": r.server.url("/two")])
        XCTAssertEqual(open["state"], .string("loaded"))
        let two = try await r.texts()
        XCTAssertEqual(two, ["two"], "a page that begins while it is shared counts from its first line")
        r.commands.setShared(false, for: r.id)
        XCTAssertEqual(console.lines, [])
        _ = await js(view, "console.log('own again')")
        assertRefused(try await r.send("web.console"), "gone")
        r.commands.setShared(true, for: r.id)
        let again = try await r.texts()
        XCTAssertEqual(again, [])
    }

    // MARK: beside other commands, and a page that hangs

    func testItRunsBesideAWaitAndAnyOtherCommand() async throws {
        let r = try await rig("console.log('a')")
        let waits = Task { @MainActor in try await r.send("web.wait", ["text": "Done now"]) }
        let runs = await until { r.commands.owners[r.id]?.running != nil }
        XCTAssertTrue(runs)
        let texts = try await r.texts()
        XCTAssertEqual(texts, ["a"])
        XCTAssertNotNil(r.commands.owners[r.id]?.running, "the wait goes on")
        _ = await js(try r.view(), "document.querySelector('p').textContent = 'Done now'")
        let met = try await waits.value
        XCTAssertEqual(met["met"], .bool(true), "\(met)")
        let run = WebRun()   // as a click that runs
        r.commands.owners[r.id]?.running = run
        let beside = try await r.texts()
        XCTAssertEqual(beside, ["a"])
        XCTAssertTrue(r.commands.owners[r.id]?.running === run)
        r.commands.owners[r.id]?.running = nil
    }

    func testAPageThatHangsAnswersWithWhatIsThere() async throws {
        let r = try await rig()
        try r.begins("setTimeout(() => { console.log('last words'); const end = Date.now() + 4000; while (Date.now() < end); }, 0); 0")
        let console = try r.console(), came = await until { !console.lines.isEmpty }
        XCTAssertTrue(came)
        let start = ContinuousClock.now, texts = try await r.texts()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertEqual(texts, ["last words"])
    }

    // MARK: wrong messages, and the end

    func testAMessageOfTheWrongFormChangesNothing() async throws {
        let r = try await rig("console.log('a')"), console = try r.console()
        _ = try await r.entries()
        let turn = console.turn, before = console.lines, next = console.next, long = String(repeating: "x", count: 2050)
        let wrong: [Any] = ["text", 5, [:] as [String: Any], bundle(), bundle(turn), bundle(turn, 0.0, 5), bundle("\(turn)", 0.0, "0:"), bundle(turn, Double.nan, "0:log 1 1 1:x"), bundle(turn + 1, 0.0, "0:log 1 1 1:x"), bundle(0, 0.0, "0:log 1 1 1:x")]
            + ["", "x", "0", "-1:", "9999999999:", "0:log", "0:log 1 1 5:x", "0:log 1 1 -1:x", "0:fatal 1 1 1:x", "0:log 0 1 1:x", "0:log 1 nan 1:x", "0:log 1 -1 1:x", "0:log 1 1e300 1:x",
               "0:log 99999999999999999999 1 1:x", "0:log 1 1 1 inner:x", "0:log 1 1 2050:\(long)", "0:log 1 1 1:xlog", "0:" + String(repeating: "log 1 1 1:x", count: 501), String(repeating: "x", count: 2_000_000)].map { bundle(turn, 0.0, $0) }
        for body in wrong {
            console.takes(body, isOurs: true)
            XCTAssertEqual(console.lines, before, "\("\(body)".prefix(80))")
            XCTAssertEqual(console.next, next, "\("\(body)".prefix(80))")
        }
        console.takes([turn, 0.0, "0:log 1 1 4:a:b\u{202E}log 2 1.5 1:x"] as [Any], isOurs: true)
        XCTAssertEqual(console.lines.dropFirst(before.count).map(\.text), ["a:b", "x"], "the same call takes a right one, without what cannot be seen")
    }

    func testClosedWhileItLoadsAndWithABundleOnItsWay() async throws {
        let r = try await rig("console.log('a')"), console = try r.console(), view = try r.view()
        let open = Task { @MainActor in try await r.send("web.open", ["url": r.server.url("/never")]) }
        let asks = await until { r.server.saw("/never") == 1 }
        XCTAssertTrue(asks)
        try r.begins("console.log('on its way')")
        let asked = Task { @MainActor in try await r.send("web.console") }
        r.blocks.close(r.id)
        assertRefused(try await open.value, "gone")
        assertRefused(try await asked.value, "gone")
        XCTAssertEqual(console.lines, [])
        console.takes(bundle(console.turn, 0.0, "0:log 1 1 1:x"), isOurs: true)
        await settle()
        XCTAssertEqual(console.lines, [])
        assertRefused(try await r.send("web.console"), "gone")
    }
}
