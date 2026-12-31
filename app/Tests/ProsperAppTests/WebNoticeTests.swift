import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class NoticeHost: WebBlockHost {
    private(set) var placed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append(id); return .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

private struct Line: Equatable {
    var level = "", text = "", count = 0
}

@MainActor private final class NoticeRig {
    let blocks: WebBlocks, host = NoticeHost(), commands: WebBlockCommands, registry: ControlRegistry, site: WebTestSite, server: WebTestServer, other: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    var id = "w-none"

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer, other: WebTestServer) {
        (self.blocks, self.site, self.server, self.other) = (blocks, site, server, other)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func console() throws -> WebConsole { try XCTUnwrap(commands.owners[id]).console }
    var notice: WebNotice? { commands.notice(of: id) }
    var act: WebAct? { commands.acting(of: id) }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": id]) { given, _ in given }, "from": "api"] as [String: Any]))
    }

    func lines(_ args: [String: Any] = [:], line: UInt = #line) async throws -> [Line] {
        let reply = try await send("web.console", args)
        guard case .array(let all)? = reply["entries"] else { XCTFail("\(reply)", line: line); return [] }
        return all.map {
            guard case .object(let o) = $0, case .string(let level)? = o["level"], case .string(let text)? = o["text"], case .number(let count)? = o["count"] else { return Line() }
            return Line(level: level, text: text, count: Int(count))
        }
    }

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

    /// The ref of the element with this id: its place among the listed ones of a new snapshot.
    func ref(_ label: String, line: UInt = #line) async throws -> String {
        let reply = try await send("web.snapshot")
        guard case .array(let nodes)? = reply["nodes"] else { XCTFail("\(reply)", line: line); return "" }
        for case .object(let o) in nodes {
            guard case .string(let ref)? = o["ref"] else { continue }
            if case .string(let l)? = o["label"], l.contains(label) { return ref }
            if o["label"] == nil, label.isEmpty, o["role"] == .string("button") { return ref }
        }
        XCTFail("no \(label) in \(nodes)", line: line)
        return ""
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
}

/// #3224: what a page asked for and did not get, and what an agent did last.
@MainActor final class WebNoticeTests: WebBlockTestCase {
    private static func page(_ body: String) -> String { "<!doctype html><meta charset=utf-8><title>one</title><p>Words</p>\(body)" }

    private func rig(_ body: String = "", opens: Bool = true, line: UInt = #line) async throws -> NoticeRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), other = try server(site), proxy = try server(site)
        let r = NoticeRig(blocks: blocks(proxy.proxy), site: site, server: local, other: other)
        site.page("/one", Self.page(body))
        site.page("/two", Self.page("<title>two</title>"))
        site.page("/asks", Self.page("<script>alert('from the start')</script>"))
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

    // MARK: alert, confirm, prompt

    func testEachQuestionIsAnsweredAsBeforeAndToldAsALine() async throws {
        let r = try await rig(), view = try r.view()
        XCTAssertTrue(r.notice == nil)
        let first = await js(view, "alert('Saved <b>it</b>')")
        XCTAssertEqual(first, "undefined")
        XCTAssertEqual(r.notice, .message)
        let rest = await js(view, "[confirm('Sure?'), prompt('Name?', 'Ann')].join() + (prompt('Name?', 'Ann') === null)")
        XCTAssertEqual(rest, "false,true")
        XCTAssertEqual(r.notice, .question)
        let lines = try await r.lines()
        XCTAssertEqual(lines, [Line(level: "alert", text: "Saved <b>it</b>", count: 1), Line(level: "confirm", text: "Sure?", count: 1), Line(level: "prompt", text: "Name?", count: 2)])
        let errors = try await r.lines(["errors": true])
        XCTAssertEqual(errors, [])
    }

    /// The page cannot write such a line itself.
    func testThePagesScriptCannotWriteOne() {
        for level in ["alert", "confirm", "prompt", "download"] { XCTAssertTrue(WebConsole.parsed("0:\(level) 1 1 2:no") == nil, level) }
        XCTAssertEqual(WebConsole.parsed("0:log 1 1 2:no")?.lines.count, 1)
    }

    func testWhatIsAskedInThePersonsTimeIsNeverTold() async throws {
        let r = try await rig(), view = try r.view(), console = try r.console()
        _ = await js(view, "alert('before')")
        try r.takes()
        let answer = await js(view, "confirm('typed 1234')")
        XCTAssertEqual(answer, "false")
        XCTAssertEqual(r.notice, .question, "the person is told")
        XCTAssertEqual(console.lines.map(\.text), ["before"])
        try r.begins("alert('typed 5678')")   // on its way when they give it back
        XCTAssertTrue(r.commands.giveBack(r.id))
        let back = try await r.lines()
        XCTAssertEqual(back.map(\.text), ["before"])
        _ = await js(view, "alert('after')")
        let after = try await r.lines()
        XCTAssertEqual(after.map(\.text), ["before", "after"])
    }

    func testANewDocumentCountsFromItsStartOnlyInTheAgentsTime() async throws {
        let r = try await rig(), view = try r.view()
        _ = await js(view, "alert('old')")
        let open = try await r.send("web.open", ["url": r.server.url("/asks")])
        XCTAssertEqual(open["state"], .string("loaded"))
        let agents = try await r.lines()
        XCTAssertEqual(agents, [Line(level: "alert", text: "from the start", count: 1)])
        try r.takes()
        _ = await js(view, "location.href = '/asks?2'")
        let came = await until { view.url?.query() == "2" && !view.isLoading }
        XCTAssertTrue(came)
        XCTAssertTrue(r.commands.giveBack(r.id))
        let theirs = try await r.lines()
        XCTAssertEqual(theirs, [])
    }

    func testAPageOfThePersonTellsOnlyThePerson() async throws {
        let r = try await rig(opens: false)
        let answer = await r.commands.openForPerson(beside: "api", address: r.server.url("/asks"))
        r.id = r.host.placed.last ?? "w-none"
        XCTAssertEqual(answer, .loaded(r.id))
        let view = try r.view(), console = try r.console()
        XCTAssertEqual(r.notice, .message)
        XCTAssertEqual(console.lines, [])
        let hidden = try await r.send("web.console")
        XCTAssertFalse(hidden.ok)
        XCTAssertFalse("\(hidden)".contains("from the start"))
        r.commands.setShared(true, for: r.id)
        let none = try await r.lines()
        XCTAssertEqual(none, [])
        _ = await js(view, "alert('shared')")
        let shared = try await r.lines()
        XCTAssertEqual(shared.map(\.text), ["shared"])
        r.commands.setShared(false, for: r.id)
        _ = await js(view, "alert('own again')")
        XCTAssertEqual(console.lines, [])
    }

    func testALoopOfQuestionsIsOneLineAndOneNotice() async throws {
        let r = try await rig(), view = try r.view(), console = try r.console()
        _ = await js(view, "(() => { for (let i = 0; i < 1000; i++) alert('again') })()")
        let same = try await r.lines()
        XCTAssertEqual(same, [Line(level: "alert", text: "again", count: 1000)])
        XCTAssertEqual(r.notice, .message)
        _ = await js(view, "(() => { for (let i = 0; i < 1000; i++) alert('n' + i) })()")
        XCTAssertEqual(console.lines.count, WebConsole.most)
        XCTAssertEqual(console.lines.last?.text, "n999")
    }

    func testALongTextIsCutAndCleaned() async throws {
        let r = try await rig(), view = try r.view(), console = try r.console()
        _ = await js(view, "alert('a\\u202Eb\\u0007c<script>'), confirm('x'.repeat(1 << 20))")
        XCTAssertLessThanOrEqual(console.lines.map(\.text.utf16.count).max() ?? .max, WebConsole.textMost + 1)
        let lines = try await r.lines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertFalse(lines.first?.text.unicodeScalars.contains { $0.value == 0x202E || $0.value == 7 } ?? true)
        XCTAssertTrue(lines.first?.text.hasSuffix("c<script>") == true, "\(lines)")
        XCTAssertTrue(lines.last?.text.hasSuffix("…") == true)
        XCTAssertLessThanOrEqual(lines.last?.text.utf8.count ?? .max, WebConsole.textMost + 3)
    }

    func testAFrameOfThePagesSiteIsToldAndOneOfAnotherIsNot() async throws {
        let r = try await rig()
        r.site.page("/near", Self.page("<script>alert('near')</script>"))
        r.site.page("/far", Self.page("<script>alert('far'); parent.postMessage('done', '*')</script>"))
        r.site.page("/frames", Self.page("<script>onmessage = e => { if (e.data === 'done') document.title = 'done' }</script><iframe src=/near></iframe><iframe src='\(r.other.url("/far"))'></iframe>"))
        _ = try await r.send("web.open", ["url": r.server.url("/frames")])
        let view = try r.view()
        let done = await until { view.title == "done" && !view.isLoading }
        XCTAssertTrue(done)
        let lines = try await r.lines()
        XCTAssertEqual(lines, [Line(level: "alert", text: "near", count: 1)])
        r.commands.owners[r.id]?.noticed.goes()
        r.site.page("/only", Self.page("<script>onmessage = () => { document.title = 'only' }</script><iframe src='\(r.other.url("/far"))'></iframe>"))
        _ = try await r.send("web.open", ["url": r.server.url("/only")])
        let isOnly = await until { view.title == "only" }
        XCTAssertTrue(isOnly)
        print("#3224 a question of another site's frame reaches the app: \(r.notice != nil)")
        let none = try await r.lines()
        XCTAssertEqual(none, [])
    }

    // MARK: a download

    func testEachKindOfDownloadIsToldWithItsAddressAlone() async throws {
        let r = try await rig("<a id=a download href='/file?token=abc#part'>File</a>"), view = try r.view()
        let kinds = ["a.click()": "/file", "location.href = '/attached?token=abc#part'": "/attached", "location.href = '/file?token=abc'": "/file",
                     "document.body.append(Object.assign(document.createElement('iframe'), {src: '/attached?token=abc'}))": "/attached"]
        var before = 0
        for (script, path) in kinds.sorted(by: { $0.key < $1.key }) {
            _ = await js(view, "(() => { \(script) })()")
            var lines: [Line] = []
            let isTold = await until(.seconds(8)) { lines = (try? await r.lines()) ?? []; return lines.map(\.count).reduce(0, +) > before }
            before += 1
            XCTAssertTrue(isTold, script)
            XCTAssertEqual(lines.last.map { [$0.level, $0.text] }, ["download", r.server.url(path)], script)
            XCTAssertEqual(r.notice, .download, script)
            XCTAssertEqual(view.url?.path, "/one", script)
        }
        let all = try await r.lines()
        XCTAssertFalse("\(all)".contains("token"))
    }

    /// A frame of another site could write to the agent by the path of a file: only where it is from is told.
    func testAFileOfAnotherSitesFrameHasNoPath() async throws {
        let r = try await rig(), view = try r.view()
        let far = r.other.url("")
        let scripts = [("document.body.append(Object.assign(document.createElement('iframe'), {src: '\(far)/attached?far'}))", far),
                       ("document.body.append(Object.assign(document.createElement('iframe'), {src: '/attached'}))", r.server.url("/attached"))]
        for (script, told) in scripts {
            let before = try await r.lines().count
            _ = await js(view, "(() => { \(script) })()")
            var lines: [Line] = []
            let isTold = await until(.seconds(8)) { lines = (try? await r.lines()) ?? []; return lines.count > before }
            XCTAssertTrue(isTold, script)
            XCTAssertEqual(lines.last.map { [$0.level, $0.text] }, ["download", told], script)
        }
    }

    func testADownloadOfThePersonsTimeIsToldOnlyToThem() async throws {
        let r = try await rig("<a id=a download href='/file?token=abc'>File</a>"), view = try r.view(), console = try r.console()
        for script in ["a.click()", "location.href = '/attached'", "document.body.append(Object.assign(document.createElement('iframe'), {src: '/attached'}))"] {
            r.commands.owners[r.id]?.noticed.goes()
            try r.takes()
            _ = await js(view, "(() => { \(script) })()")
            let isTold = await until { r.notice == .download }
            XCTAssertTrue(isTold, script)
            XCTAssertTrue(r.commands.giveBack(r.id))
            let lines = try await r.lines()
            XCTAssertEqual(lines, [], script)
        }
        // It begins in their time, and its answer comes in the agent's.
        try r.takes()
        let key = "k", hold = "/hold?k=\(key)"
        _ = await js(view, "(() => { location.href = '\(hold)' })()")
        let isAsked = await until { r.server.saw("/hold") == 1 }
        XCTAssertTrue(isAsked)
        XCTAssertTrue(r.commands.giveBack(r.id))
        _ = try await r.lines()
        r.commands.owners[r.id]?.noticed.goes()
        r.site.answer(.init(target: "/release?k=\(key)&u=/attached")) { _ in }
        let ended = await until { r.notice == .download }
        XCTAssertTrue(ended)
        XCTAssertEqual(console.lines, [])
    }

    func testAnOpenThatIsAFileSaysSo() async throws {
        let r = try await rig()
        for path in ["/file?token=abc", "/attached?token=abc"] {
            let open = try await r.send("web.open", ["url": r.server.url(path)])
            XCTAssertEqual(open["state"], .string("failed"))
            XCTAssertEqual(open["reason"], .string("blocked a download"))
            XCTAssertEqual(r.notice, .download)
            XCTAssertFalse("\(open)".contains("token"))
        }
    }

    // MARK: a load that failed

    func testEachErrorInWords() {
        let secret = "https://page.example.test/a?token=abc"
        func error(_ code: Int, _ domain: String = NSURLErrorDomain) -> NSError {
            NSError(domain: domain, code: code, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: secret) as Any, NSURLErrorFailingURLStringErrorKey: secret, NSLocalizedDescriptionKey: secret])
        }
        let codes: [(Int, String)] = [
            (-1003, "there is no such site"), (-1006, "there is no such site"), (-1009, "this Mac has no connection to the internet"), (-1001, "the site took too long to answer"),
            (-1004, "the site refused the connection"), (-1007, "the site sends the page round in a circle of redirects"),
            (-1201, "the site's certificate is not valid: it has expired"), (-1204, "the site's certificate is not valid yet"),
            (-1202, "the site's certificate is not valid: this Mac does not trust it, or it is for another site"),
            (-1203, "the site's certificate is not valid: it comes from nobody this Mac trusts"), (-1200, "the page could not be loaded"), (-1005, "the page could not be loaded"),
        ]
        for (code, words) in codes {
            let told = WebFailure.words(error(code))
            XCTAssertEqual(told, "\(words) (NSURLErrorDomain \(code))")
            XCTAssertEqual(WebFailure.forLog(told), "the page could not be loaded (NSURLErrorDomain \(code))")
            XCTAssertEqual(WebFailure.forPerson(told), words == WebFailure.plain ? told : words)
        }
        XCTAssertEqual(WebFailure.words(error(-1009, "Other")), "the page could not be loaded (Other -1009)")
        let troubles: [(WebTrouble, String)] = [(.noSite, "there is no such site, or this Mac has no connection to the internet"), (.unreached, "the site refused the connection or did not answer"),
                                                (.late, "the site took too long to answer"), (.other, "the page could not be loaded")]
        for (trouble, words) in troubles {
            XCTAssertEqual(WebFailure.words(error(-1005), trouble), "\(words) (NSURLErrorDomain -1005)")
            XCTAssertTrue(WebFailure.words(error(-1202), trouble).hasPrefix("the site's certificate"), "the site was reached")
        }
        for reason in ["blocked page.example.test", "the page crashed"] {
            XCTAssertEqual([WebFailure.forPerson(reason), WebFailure.forLog(reason)], [reason, reason])
        }
    }

    /// Through our own proxy, which knows why; WebKit's error is printed.
    func testWhatTheProxyKnowsIsSaid() async throws {
        let site = WebTestSite(), net = try server(site), gone = try server()
        gone.stop()
        let rows: [(String, String?, WebTestServer, String)] = [
            ("nowhere", nil, net, "there is no such site, or this Mac has no connection to the internet ("), ("refused", "198.51.100.1", gone, "the site refused the connection or did not answer ("),
            ("forbidden", "10.0.0.1", net, "the page could not be loaded ("),
        ]
        for (name, address, to, words) in rows {
            for scheme in ["http", "https"] {
                var parts = WebTestProxies(to: to).parts
                parts.resolve = { _, done in done([address.flatMap { WebProxyAddress($0) }].compactMap { $0 }) }
                let b = blocks(parts), log = WebBox<[String]>([])
                b.note = { line, _ in log.value.append(line) }
                let state = await b.open("a", "\(scheme)://page.example.test/one?token=abc")
                print("#3224 \(name) \(scheme): \(state)")
                guard case .failed(let why) = state else { XCTFail("\(name) \(scheme): \(state)"); continue }
                XCTAssertTrue(why.hasPrefix(words), "\(name) \(scheme): \(why)")
                XCTAssertFalse(why.contains("example") || "\(log.value)".contains("token") || "\(log.value)".contains("no such site"), "\(why) \(log.value)")
                b.closeAll()
            }
        }
    }

    func testACircleOfRedirects() async throws {
        let r = try await rig()
        r.site.redirect("/round", to: "/round")
        let open = try await r.send("web.open", ["url": r.server.url("/round")])
        XCTAssertEqual(open["reason"], .string("the site sends the page round in a circle of redirects (NSURLErrorDomain -1007)"))
    }

    // MARK: how long a notice stays

    func testANoticeEndsByItselfAndTheWeightierStays() {
        let clock = WebBox(ContinuousClock.now), was = WebNoticed.now
        WebNoticed.now = { clock.value }
        defer { WebNoticed.now = was }
        var n = WebNoticed()
        XCTAssertTrue(n.shown == nil)
        n.came(.download)
        clock.value += .seconds(5)
        n.came(.message)
        XCTAssertEqual(n.shown, .download)
        clock.value += .seconds(4)
        XCTAssertTrue(n.shown == nil, "the lesser one did not make it longer")
        n.came(.message)
        for _ in 0..<10 { clock.value += .seconds(5); n.came(.message); XCTAssertEqual(n.shown, .message) }
        n.came(.question)
        XCTAssertEqual(n.shown, .question)
        n.goes()
        XCTAssertTrue(n.shown == nil)
    }

    func testAPageOfAnotherSiteTakesTheNoticeAway() async throws {
        let r = try await rig(), view = try r.view()
        _ = await js(view, "alert(1)")
        _ = try await r.send("web.open", ["url": r.server.url("/two")])
        XCTAssertEqual(r.notice, .message, "the same site")
        _ = try await r.send("web.open", ["url": r.other.url("/two")])
        XCTAssertTrue(r.notice == nil)
    }

    // MARK: what the agent did last

    func testTheNameInTheLine() {
        let rows = [("Save", "Save"), ("  Save\n\tall  ", "Save all"), ("", ""), ("a\u{202E}b\u{7}", "ab"), ("Go to https://a.example.test/x?token=abc", ""), ("a.example.test/x?token=abc", ""), ("Sure?", "Sure?")]
        for (label, name) in rows { XCTAssertEqual(WebAct.shown(label), name, label) }
        let long = WebAct.shown(String(repeating: "word ", count: 2000))
        XCTAssertTrue(long.hasPrefix("word word") && long.count <= WebAct.nameMost + 1, long)
        XCTAssertEqual(WebAct(.clicked, on: nil).name, "")
    }

    private static let fields = """
    <button id=save onclick="this.textContent='pressed'">Save<br>all</button><button id=none style="width:50px;height:20px"></button>
    <label>Pass phrase <input id=pw type=password value=hunter2></label><label>City <input id=city></label>
    <label>Size <select id=size><option>Small<option>Large</select></label><button id=go onclick="location.href='/two'">Go on</button>
    """

    /// The acts the line had while the command ran, each once.
    private func acts(_ r: NoticeRig, _ command: String, _ args: [String: Any], _ each: (WebAct) throws -> Void = { _ in }, line: UInt = #line) async throws -> [WebAct] {
        let over = WebBox<ControlReply?>(nil)
        let run = Task { over.value = try await r.send(command, args) }
        var all: [WebAct] = []
        let ended = await until {
            if let act = r.act, all.last != act {
                all.append(act)
                do { try each(act) } catch { XCTFail("\(error)", line: line) }
            }
            return over.value != nil
        }
        if !ended { run.cancel() }
        XCTAssertTrue(over.value?.ok == true, "\(String(describing: over.value))", line: line)
        XCTAssertTrue(r.act == nil, "the command is over", line: line)
        return all
    }

    func testTheLineSaysWhatWasDoneAndNeverWhatWasTyped() async throws {
        let r = try await rig(Self.fields)
        let save = try await r.ref("Save"), none = try await r.ref("")
        let clicked = try await acts(r, "web.click", ["ref": none])
        XCTAssertEqual(clicked, [WebAct(.clicked, on: nil)])
        let named = try await acts(r, "web.click", ["ref": save])
        XCTAssertEqual(named.map(\.verb), [.clicked])
        XCTAssertEqual(named.map(\.name), ["Save all"], "as it was told, not as it is after")
        let city = try await r.ref("City"), typed = try await acts(r, "web.type", ["ref": city, "text": "Springfield"])
        XCTAssertEqual(typed, [WebAct(.typed, on: "City")])
        let key = try await acts(r, "web.type", ["ref": city, "key": "tab"])
        XCTAssertEqual(key, [WebAct(.pressed, on: nil)])
        let password = try await r.ref("Pass phrase")
        for (command, args, verb) in [("web.click", ["ref": password], WebAct.Verb.clicked), ("web.type", ["ref": password, "text": "hunter3"], .typed)] as [(String, [String: Any], WebAct.Verb)] {
            let secret = try await acts(r, command, args)
            XCTAssertEqual(secret, [WebAct(verb, on: nil)], command)
        }
        let size = try await r.ref("Size"), chosen = try await acts(r, "web.choose", ["ref": size, "options": ["Large"]])
        XCTAssertEqual(chosen, [WebAct(.set, on: "Size")])
    }

    /// It became a password field after the snapshot.
    func testAFieldThatIsAPasswordFieldNowHasNoName() async throws {
        let r = try await rig(Self.fields), city = try await r.ref("City")
        _ = await js(try r.view(), "city.type = 'password'")
        let typed = try await acts(r, "web.type", ["ref": city, "text": "Springfield"])
        XCTAssertTrue(typed.allSatisfy { $0.name.isEmpty }, "\(typed)")
    }

    func testTheActEndsWhenThePersonTakesThePage() async throws {
        let r = try await rig(Self.fields), save = try await r.ref("Save")
        let seen = WebBox(0), wait = Task { try await r.send("web.click", ["ref": save]) }
        let isThere = await until(.seconds(10)) { r.act != nil }
        XCTAssertTrue(isThere)
        if isThere { seen.value += 1 }
        try r.takes()
        XCTAssertTrue(r.act == nil, "taken")
        XCTAssertTrue(r.commands.giveBack(r.id))
        XCTAssertTrue(r.act == nil, "given back")
        _ = try await wait.value
        XCTAssertEqual(seen.value, 1)
    }

    func testTheActEndsWithItsDocument() async throws {
        let r = try await rig(Self.fields), view = try r.view(), go = try await r.ref("Go on"), documents = view.input.documents
        let over = WebBox(false), wait = Task { _ = try await r.send("web.click", ["ref": go]); over.value = true }
        var late = 0
        let ended = await until {
            if view.input.documents != documents, r.act != nil { late += 1 }
            // The click is answered when the next page begins to load, on a slow Mac before it is there.
            return over.value && view.input.documents != documents
        }
        if !ended { wait.cancel() }
        XCTAssertTrue(ended)
        XCTAssertEqual(late, 0)
        XCTAssertGreaterThan(view.input.documents, documents)
    }

    // MARK: ends

    func testAPageThatEndsWhileItAsks() async throws {
        let r = try await rig(), console = try r.console(), view = WebWeak(try r.view())
        try r.begins("setInterval(() => { alert('again'); confirm('and again') }, 1)")
        let isAsking = await until { !console.lines.isEmpty }
        XCTAssertTrue(isAsking)
        let close = try await r.send("web.close")
        XCTAssertTrue(close.ok)
        XCTAssertTrue(r.notice == nil && r.act == nil && r.commands.owners[r.id] == nil)
        await settle()
        XCTAssertTrue(r.notice == nil)
        XCTAssertTrue(view.object == nil || console.lines.isEmpty || !console.isFree())
    }

    func testAProcessThatEndedLeavesNoLine() async throws {
        let r = try await rig(), console = try r.console(), view = try r.view()
        _ = await js(view, "alert('old')")
        XCTAssertEqual(console.lines.count, 1)
        r.blocks.blocks[r.id]?.processEnded()
        XCTAssertEqual(console.lines, [])
        XCTAssertTrue(r.act == nil)
    }
}
