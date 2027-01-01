import AppKit
import ProsperControl
import WebKit
import XCTest
import ProsperBlockCore
@testable import ProsperWebBlock

/// Stands for the panel. No row makes a real one, which would come up on the screen of whoever runs the tests.
@MainActor private final class FakePanels {
    struct Shown { let question: WebFileQuestion, window: NSWindow, done: WebFilePanel.Answer }
    var shown: [Shown] = [], away = 0
    func show(_ question: WebFileQuestion, _ window: NSWindow, _ done: @escaping WebFilePanel.Answer) -> @MainActor () -> Void {
        shown.append(Shown(question: question, window: window, done: done))
        return { self.away += 1; done(nil) }   // a sheet that is taken away answers, as its Cancel button does
    }
}

@MainActor private final class FakePanel: WebOpenPanel {
    var canChooseFiles = false, canChooseDirectories = false, allowsMultipleSelection = false, message: String! = ""
}

/// Between WebKit and the guard: it counts the answers. Only the first goes on to WebKit.
@MainActor private final class QuestionSpy: NSObject, WKUIDelegate {
    let real: WebBlockGuard
    var questions: [(WKOpenPanelParameters, WKFrameInfo)] = [], answers: [[URL]?] = []
    init(_ real: WebBlockGuard) { self.real = real }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        questions.append((parameters, frame))
        let isFirst = WebBox(true)
        real.webView(webView, runOpenPanelWith: parameters, initiatedByFrame: frame) {
            self.answers.append($0)
            if isFirst.value { completionHandler($0) }
            isFirst.value = false
        }
    }
}

@MainActor private final class FileHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
    func hasEnded(session: String) -> Bool { false }
}

/// #3223: the file panel of an upload field opens for a press of the person and for nothing else, and its question is answered once.
@MainActor final class WebFilePanelTests: WebInputTestCase {
    private var panels = FakePanels()
    private var restore: @MainActor () -> Void = {}

    override func setUp() async throws {
        let was = (WebFilePanel.show, WebFilePanel.isOnScreen)
        restore = { (WebFilePanel.show, WebFilePanel.isOnScreen) = was }
        panels = FakePanels()
        WebFilePanel.show = { [panels] in panels.show($0, $1, $2) }
        WebFilePanel.isOnScreen = { _ in true }   // the rows' windows never are
    }

    override func tearDown() async throws { restore() }

    private static let field = "<input type=file id=l aria-label=Upload style='display:block;width:300px;height:40px' onchange='N++' oncancel='C++'><script>var N=0,C=0</script>"

    private func fileRig(_ body: String = WebFilePanelTests.field, extra: @escaping @Sendable (WebTestServer.Request) -> WebTestServer.Reply? = { _ in nil }) async throws -> (InputRig, QuestionSpy) {
        let (r, _) = try await linkRig(body, extra: extra), view = try XCTUnwrap(r.view), spy = QuestionSpy(view.guardian)
        view.uiDelegate = spy
        addTeardownBlock { @MainActor in _ = spy }
        return (r, spy)
    }

    /// The person's button goes down and up at that place of the page.
    private func press(_ view: WebBlockView, at point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.realWindow?.windowNumber ?? 0, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
    }

    private func press(_ r: InputRig, _ id: String = "l") async throws { try press(try XCTUnwrap(r.view), at: await center(r, id)) }

    private func file() throws -> URL {
        let file = tempDir("web-file").appendingPathComponent("secret-plan.txt")
        try Data("x".utf8).write(to: file)
        return file
    }

    private func opens(_ r: InputRig, _ note: String = "", line: UInt = #line) async throws {
        let before = panels.shown.count
        try await press(r)
        let there = await until(.seconds(5)) { self.panels.shown.count > before }
        XCTAssertTrue(there, "\(note): no panel", line: line)
    }

    /// #3352: the person pressed, then the page went out of sight, and only then it asks. The holder says that it is visible.
    func testALateQuestionOfAPageNobodySeesGetsNo() async throws {
        let (r, spy) = try await fileRig("<button id=l onclick=\"setTimeout(()=>f.click(),400)\">Upload</button><input type=file id=f style='display:none'>")
        let view = try XCTUnwrap(r.view), holder = WebHolderWindow()
        try await opens(r, "the control: in the window")
        holder.take(view, size: view.frame.size, from: r.window)
        XCTAssertEqual(panels.away, 1, "an open panel ends when the page goes")
        XCTAssertEqual(spy.answers, [nil])
        r.box.addSubview(view)
        try await press(r)
        holder.take(view, size: view.frame.size, from: r.window)
        let asked = await until(.seconds(5)) { spy.answers.count == 2 }
        XCTAssertTrue(asked, "it asked")
        XCTAssertEqual(spy.answers, [nil, nil])
        XCTAssertEqual(panels.shown.count, 1, "no second panel")
        r.box.addSubview(view)
        try await opens(r, "seen again")
        XCTAssertEqual(panels.shown.count, 2)
    }

    // MARK: it opens

    func testAPressOfThePersonOpensItAndThePageGetsTheFile() async throws {
        let (r, spy) = try await fileRig(), file = try file()
        try await opens(r)
        let shown = try XCTUnwrap(panels.shown.last)
        XCTAssertEqual(shown.question, WebFileQuestion(host: "page.example.test", several: false, folders: false))
        XCTAssertEqual(shown.question.message, "Choose a file for page.example.test")
        XCTAssertTrue(shown.window === r.window)
        XCTAssertEqual(spy.answers.count, 0, "the page waits")
        shown.done([file])
        await has(r, "l.files.length+' '+(l.files[0]||{}).name+' '+N", "1 secret-plan.txt 1")
        XCTAssertEqual(spy.answers, [[file]])
        XCTAssertEqual(panels.away, 0, "it went by itself")
        try await opens(r, "the next press")
        XCTAssertEqual(panels.shown.count, 2)
    }

    func testAKeyOfThePersonAndTheirPressOnAButtonOfThePageOpenItToo() async throws {
        let (r, spy) = try await fileRig("<button id=l onclick='f.click()'>Upload</button><input type=file id=f style='display:none'>")
        try await opens(r, "button")
        panels.shown.last?.done(nil)
        XCTAssertEqual(spy.answers, [nil])
        r.personTakesTheWebView()
        _ = await js(r.view, "(l.focus(),1)")
        r.person("\r", code: 36)
        let there = await until(.seconds(5)) { self.panels.shown.count == 2 }
        XCTAssertTrue(there, "Return")
        panels.shown.last?.done(nil)
        // A button that is held down for long: the page hears of a click when it goes up.
        let view = try XCTUnwrap(r.view), place = view.convert(await center(r, "l"), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }
        view.mouseDown(with: try event(.leftMouseDown))
        r.later += WebInput.quiet
        view.mouseUp(with: try event(.leftMouseUp))
        let held = await until(.seconds(5)) { self.panels.shown.count == 3 }
        XCTAssertTrue(held, "held down")
    }

    /// Several files and folders only where the page allows them.
    func testItTakesWhatThePageAllows() async throws {
        for (attributes, several, folders) in [("", false, false), ("multiple", true, false), ("webkitdirectory", false, true), ("multiple webkitdirectory", true, true)] {
            let (r, _) = try await fileRig("<input type=file id=l \(attributes) style='display:block;width:300px;height:40px'>")
            try await opens(r, attributes)
            let question = panels.shown.last?.question, panel = FakePanel()
            question?.sets(panel)
            XCTAssertEqual([panel.canChooseFiles, panel.allowsMultipleSelection, panel.canChooseDirectories], [true, several, folders], attributes)
            XCTAssertEqual(panel.message, "Choose a file for page.example.test", attributes)
        }
    }

    /// A frame of another site gets the file itself, so its host is the one to know.
    func testItNamesTheHostOfTheFrameThatAsks() async throws {
        for sandbox in ["", "sandbox='allow-scripts'"] {
            let (r, _) = try await fileRig("<iframe id=l \(sandbox) style='width:400px;height:200px' src='http://other.example.test/frame'></iframe>") { q in
                q.path != "/frame" ? nil : .init(type: "text/html", body: "<!doctype html><input type=file style='position:fixed;inset:0;width:100%;height:100%'><script>fetch('/there')</script>")
            }
            let there = await until { r.server.saw("/there") == 1 }
            XCTAssertTrue(there, sandbox)
            await settle()
            try await opens(r, sandbox)
            XCTAssertEqual(panels.shown.last?.question.message, "Choose a file for other.example.test", sandbox)
        }
        let long = String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 60) + "." + String(repeating: "c", count: 60) + ".example.test"
        XCTAssertEqual(WebFileQuestion(host: long, several: false, folders: false).host, long, "never cut")
    }

    /// QA q2490: a frame that another site's frame wrote itself has no host at all. The page's name alone would be a lie.
    func testAFrameWithoutAHostInAFrameOfAnotherSiteIsNotCalledThePage() async throws {
        let field = "<input type=file style='position:fixed;inset:0;width:100%;height:100%'><script>fetch('http://other.example.test/there')</script>"
        for (kind, source) in [("srcdoc", "srcdoc=\"\(field)\""), ("data", "src=\"data:text/html,\(field)\"")] {
            let (r, _) = try await fileRig("<iframe id=l style='width:400px;height:200px' src='http://other.example.test/frame'></iframe>") { q in
                q.path != "/frame" ? nil : .init(type: "text/html", body: "<!doctype html><iframe sandbox='allow-scripts' style='position:fixed;inset:0;width:100%;height:100%;border:0' \(source)></iframe>")
            }
            let there = await until { r.server.saw("/there") == 1 }
            XCTAssertTrue(there, kind)
            await settle()
            try await opens(r, kind)
            XCTAssertEqual(panels.shown.last?.question.message, "Choose a file for an unnamed frame in page.example.test", kind)
        }
    }

    // MARK: it does not

    func testNobodyElseOpensIt() async throws {
        let button = "<button id=l onclick='f.click()'>Upload</button><input type=file id=f style='display:none'><p id=p style='height:40px'>Text</p>"
        for who in ["an agent's click", "the app's script", "an old press of the person", "a press before an agent's action", "a press before Give Back", "a page that is not on screen", "a page behind"] {
            let (r, spy) = try await fileRig(button), view = try XCTUnwrap(r.view)
            switch who {
            case "an agent's click": assertDone(await r.input.click(at: await center(r, "l")), who)
            case "the app's script": _ = await js(view, "(l.click(),1)")   // WebKit takes it for a press
            case "an old press of the person":
                try await press(r, "p")
                r.later += WebInput.quiet
                _ = await js(view, "(l.click(),1)")
            case "a press before an agent's action":
                try await press(r, "p")
                r.later += WebInput.quiet
                let changed = await r.input.change { _ in _ = await self.js(view, "(l.click(),1)") }
                XCTAssertEqual(changed, .done, who)
            case "a press before Give Back":
                try await press(r, "p")
                r.input.handedBack()
                _ = await js(view, "(l.click(),1)")
            case "a page that is not on screen":
                WebFilePanel.isOnScreen = { _ in false }
                try await press(r)
            default:
                let point = await center(r, "l")
                try press(view, at: point)
                view.isHidden = true
            }
            let asked = await until(.seconds(5)) { spy.answers.count == 1 }
            XCTAssertTrue(asked, "\(who): \(spy.questions.count) questions")
            XCTAssertEqual(spy.answers, [nil], who)
            XCTAssertEqual(panels.shown.count, 0, who)
            WebFilePanel.isOnScreen = { _ in true }
        }
    }

    /// #3686: no time passes for the guard, so each press is within `quiet`.
    func testAPressGoesWithItsPageAndStaysWhileThatDoes() async throws {
        let body = "<p id=p style='height:40px'>Text</p><input type=file id=l style='display:block;width:300px;height:40px'>"
        for (move, isNew) in [("location.href='\(Self.internet)/next'", true), ("location.href='http://other.example.test/next'", true), ("location.hash='part'", false), ("history.pushState(0,'','/next')", false)] {
            let (r, spy) = try await fileRig(body) { $0.path != "/next" ? nil : .init(type: "text/html", body: "<!doctype html><title>next</title>" + body) }
            let view = try XCTUnwrap(r.view), time = ContinuousClock.now, before = panels.shown.count
            r.input.now = { time }
            try await press(r, "p")
            _ = await js(view, "(\(move),1)")
            let hasMoved = await until { view.url?.absoluteString != Self.internet + "/page" && view.title == (isNew ? "next" : "links") && !view.isLoading }
            XCTAssertTrue(hasMoved, move)
            _ = await js(view, "(l.click(),1)")   // WebKit takes it for a press
            let asked = await until { spy.questions.count == 1 }
            XCTAssertTrue(asked, move)
            XCTAssertEqual(panels.shown.count, before + (isNew ? 0 : 1), move)
            XCTAssertEqual(spy.answers, isNew ? [nil] : [], move)
            if isNew {
                try await press(r, "p")
                _ = await js(view, "(l.click(),1)")
                let opened = await until { self.panels.shown.count == before + 1 }
                XCTAssertTrue(opened, "\(move): a press on this page")
            }
            panels.shown.last?.done(nil)
        }
    }

    func testOnePressOpensOnePanel() async throws {
        let (r, spy) = try await fileRig(), view = try XCTUnwrap(r.view)
        try await opens(r)
        panels.shown.last?.done(nil)
        XCTAssertEqual(spy.answers, [nil])
        let first = try XCTUnwrap(spy.questions.last)
        spy.webView(view, runOpenPanelWith: first.0, initiatedByFrame: first.1) { _ in }
        XCTAssertEqual(spy.answers, [nil, nil], "the press is used up")
        XCTAssertEqual(panels.shown.count, 1)
    }

    // MARK: one answer

    /// Each end while the panel is open, and then a late word of the panel.
    func testEveryEndAnswersOnceAndTakesThePanelAway() async throws {
        let ends = ["chosen", "cancelled", "another page", "the page crashed", "closed", "all closed", "the proxy ended", "the process of a page that hangs ended",
                    "the window closed", "in no window", "in another window", "another page in front", "a second question", "a second question with a press"]
        for end in ends {
            panels.shown = []
            panels.away = 0
            let (r, spy) = try await fileRig(), view = try XCTUnwrap(r.view), block = try XCTUnwrap(view.guardian.block), file = try file()
            let other = InputWindow(contentRect: r.window.frame, styleMask: .borderless, backing: .buffered, defer: true)
            other.isReleasedWhenClosed = false
            try await opens(r, end)
            XCTAssertTrue(block.files.isOpen, end)
            let question = try XCTUnwrap(spy.questions.last)
            let others = WebBox(0)
            func asks() { spy.real.webView(view, runOpenPanelWith: question.0, initiatedByFrame: question.1) { XCTAssertNil($0, end); others.value += 1 } }
            switch end {
            case "chosen": panels.shown.last?.done([file])
            case "cancelled": panels.shown.last?.done(nil)
            case "another page":
                let two = await r.blocks.open("a", Self.internet + "/two")
                XCTAssertEqual(two, .loaded)
            case "the page crashed": view.guardian.webViewWebContentProcessDidTerminate(view)
            case "closed": r.blocks.close("a")
            case "all closed": r.blocks.closeAll()
            case "the proxy ended": block.proxyDied()
            case "the process of a page that hangs ended": _ = await block.renews()
            case "the window closed": r.window.close()
            case "in no window": view.removeFromSuperview()
            case "in another window": other.contentView?.addSubview(view)
            case "another page in front": view.isHidden = true
            case "a second question": asks()
            default:
                try await press(r)
                asks()
            }
            XCTAssertEqual(spy.answers, end == "chosen" ? [[file]] : [nil], end)
            XCTAssertEqual(panels.away, ["chosen", "cancelled"].contains(end) ? 0 : 1, end)
            XCTAssertFalse(block.files.isOpen, end)
            panels.shown.last?.done([file])
            XCTAssertEqual(spy.answers.count, 1, "\(end): the panel's late word")
            XCTAssertEqual(others.value, end.hasPrefix("a second") ? 1 : 0, end)
            XCTAssertEqual(panels.shown.count, 1, end)
            view.removeFromSuperview()
        }
    }

    /// The panel of the question before says something while the next one is open.
    func testAnOldPanelDoesNotAnswerTheNextQuestion() async throws {
        let (r, spy) = try await fileRig(), file = try file()
        try await opens(r)
        panels.shown.first?.done(nil)
        try await opens(r)
        panels.shown.first?.done([file])
        XCTAssertEqual(spy.answers, [nil])
        panels.shown.last?.done([file])
        XCTAssertEqual(spy.answers, [nil, [file]])
    }

    func testAQuestionOfABlockThatIsGone() async throws {
        let (r, spy) = try await fileRig(), view = try XCTUnwrap(r.view)
        try await opens(r)
        panels.shown.last?.done(nil)
        let first = try XCTUnwrap(spy.questions.last)
        let point = await center(r, "l")
        try press(view, at: point)
        r.blocks.close("a")
        let answers = WebBox(0)
        spy.real.webView(view, runOpenPanelWith: first.0, initiatedByFrame: first.1) { XCTAssertNil($0); answers.value += 1 }
        XCTAssertEqual(answers.value, 1)
        XCTAssertEqual(panels.shown.count, 1)
    }

    /// A panel that answers before it is even shown.
    func testAnAnswerAtOnce() async throws {
        let (r, spy) = try await fileRig()
        let away = WebBox(0)
        WebFilePanel.show = { _, _, done in done(nil); return { away.value += 1 } }
        try await press(r)
        let answered = await until(.seconds(5)) { spy.answers.count == 1 }
        XCTAssertTrue(answered)
        r.blocks.close("a")
        XCTAssertEqual(spy.answers, [nil])
        XCTAssertEqual(away.value, 0)
    }

    // MARK: the agent

    /// Every command answers the same with the panel open as without it: the press took the page over, and that is all there is to know.
    func testNothingOfItReachesAnAgent() async throws {
        let site = WebTestSite(), local = try server(site), b = blocks(local.proxy), commands = WebBlockCommands(blocks: b, host: fileHost)
        site.page("/page", "<!doctype html><title>form</title><body>\(Self.field)<p id=p style='height:40px'>Text</p>")
        let lines = WebBox<[String]>([])
        b.note = { line, page in lines.value.append("\(line) \(page ?? "")") }
        var made = ControlRegistry()
        commands.register(into: &made)
        let registry = made, window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in b.closeAll() }
        func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
            let line = try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any])
            return await registry.reply(to: line)
        }
        _ = try await send("web.open", ["url": local.url("/page")])
        let id = try XCTUnwrap(b.ids.first), view = try XCTUnwrap(b.view(for: id) as? WebBlockView)
        window.contentView?.addSubview(view)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
        func all() async throws -> [ControlReply] {
            var out = [try await send("web.list")]
            for (command, args) in [("web.snapshot", [:]), ("web.screenshot", [:]), ("web.click", ["ref": "e1"]), ("web.type", ["ref": "e1", "text": "x"]),
                                    ("web.choose", ["ref": "e1", "value": "x"]), ("web.steps", ["steps": [["click": "e1"]]]), ("web.wait", ["text": "x", "timeout": 1]),
                                    ("web.console", [:]), ("web.point", ["ref": "e1", "note": "x"]), ("web.picked", ["pick": "x"]), ("web.reload", [:]),
                                    ("web.open", ["url": local.url("/page")]), ("web.close", [:])] as [(String, [String: Any])] {
                out.append(try await send(command, args.merging(["block": id]) { given, _ in given }))
            }
            return out
        }
        func place(_ id: String) async -> NSPoint {
            let text = await js(view, "(r=>(r.left+50)+' '+(r.top+r.height/2))(\(id).getBoundingClientRect())"), n = text.split(separator: " ").compactMap { Double($0) }
            return NSPoint(x: n.first ?? -1, y: n.last ?? -1)
        }
        try press(view, at: await place("p"))
        XCTAssertEqual(commands.owners[id]?.taking.isOn, true)
        let before = try await all(), told = lines.value
        try press(view, at: await place("l"))
        let there = await until(.seconds(5)) { self.panels.shown.count == 1 }
        XCTAssertTrue(there)
        let during = try await all()
        XCTAssertEqual(during, before)
        XCTAssertEqual(lines.value, told, "nor the log")
        // Given back while it is open: the page can be read again, and says nothing of it.
        XCTAssertTrue(commands.giveBack(id))
        let snapshot = try await send("web.snapshot", ["block": id]), list = try await send("web.list"), console = try await send("web.console", ["block": id])
        XCTAssertTrue("\(snapshot)".contains("Upload"), "\(snapshot)")
        let words = (during + [snapshot, list, console]).map { "\($0)" }.joined(separator: "\n").lowercased()
        for word in ["panel is", "choose a file for", "secret-plan", "file window", "web-file"] { XCTAssertFalse(words.contains(word), word) }
        XCTAssertEqual(panels.shown.count, 1)
        XCTAssertEqual(panels.away, 0, "reading ends nothing")
        panels.shown.last?.done(nil)
    }

    private let fileHost = FileHost()

    // MARK: the real one

    /// As text: a row that ran it would open a panel on a real screen the day the guard breaks.
    func testTheRealPanelIsNeverMadeInATest() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperWebBlock")
        var made: [String] = []
        for f in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil) where f.pathExtension == "swift" {
            let text = try String(contentsOf: f, encoding: .utf8)
            made += Array(repeating: f.lastPathComponent, count: text.ranges(of: "NSOpenPanel()").count)
            if f.lastPathComponent == "WebFilePanel.swift" {
                XCTAssertTrue(text.contains("        guard NSClassFromString(\"XCTestCase\") == nil else {\n            done(nil)\n            return {}\n        }\n        let panel = NSOpenPanel()\n"))
            }
        }
        XCTAssertEqual(made, ["WebFilePanel.swift"])
    }
}
