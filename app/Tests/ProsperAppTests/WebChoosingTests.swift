import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class ChoosingHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

@MainActor private final class ChoosingRig {
    let blocks: WebBlocks, host = ChoosingHost(), commands: WebBlockCommands, registry: ControlRegistry, server: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    /// Added to the real clock of the page.
    var later: Duration = .seconds(60)
    var id = "w-none"

    init(blocks: WebBlocks, server: WebTestServer) {
        (self.blocks, self.server) = (blocks, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    /// Puts the page in a window that is never ordered in. No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { [weak self] in ContinuousClock.now + (self?.later ?? .zero) }
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }
    func reader() throws -> WebReader { try XCTUnwrap(commands.owners[id]).reader(of: view()) }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": id]) { a, _ in a }, "from": "api"] as [String: Any]))
    }

    /// A button of the person that the page itself never gets.
    func takes() throws {
        let view = try view()
        view.input.noted(try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: view.convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func objects(_ key: String) -> [[String: ControlJSON]] {
        guard case .array(let all)? = self[key] else { return [] }
        return all.compactMap { if case .object(let o) = $0 { o } else { nil } }
    }
    /// The ref of the node with that label.
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .string(let ref)? = objects("nodes").first(where: { $0["label"] == .string(name) })?["ref"] else {
            XCTFail("no node \(name) in \(self)", line: line)
            return "none"
        }
        return ref
    }
    var news: [String: ControlJSON] { if case .object(let o)? = self["changes"] { o } else { [:] } }
    var stop: [String: ControlJSON] { if case .object(let o)? = self["stopped"] { o } else { [:] } }
}

/// Answers WebKit's question for a file as WebBlock does, with none, and counts it. No panel is made.
@MainActor private final class FileQuestions: NSObject, WKUIDelegate {
    private(set) var asked = 0
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        asked += 1
        completionHandler(nil)
    }
}

/// #2955: web.choose. No row clicks a list, a date or a colour, and nothing here is on a screen.
@MainActor final class WebChoosingTests: WebBlockTestCase {
    /// Hears every event of the page that a choice could cause, with its element and "!" when it is not a trusted one.
    private static let hears = """
    <script>
    var LOG=[];
    for(const t of ['input','change','beforeinput','focus','focusin','blur','click','mousedown','mouseup','mousemove','pointerdown','keydown','keyup'])
      window.addEventListener(t,e=>LOG.push((e.isTrusted?'':'!')+t+'@'+e.target.id),true);
    const picked=e=>[...e.selectedOptions].map(o=>o.id||o.text).join('+');
    </script>
    """
    private static let lists = """
    <!doctype html><meta charset=utf-8><title>lists</title><style>body{margin:8px}select,input,button,p{display:block;margin:4px 0;width:300px}</style>
    <select id=s size=2 aria-label=Color><option>red<option>blue<option>  Dark\u{200B}   green </option><option label=Teal>x<option disabled>grey</select>
    <select id=m multiple aria-label=Several><option>a<option selected>b<option>c</select>
    <select id=g size=2 aria-label=Grouped><option>none<optgroup label=Open><option>one</optgroup><optgroup label=Shut disabled><option>two</optgroup></select>
    <select id=n size=2 aria-label=Twins><option>first<option id=n0 disabled>Same<option id=n1>Same<option id=n2>Same</select>
    \(hears)
    """

    private func opened(_ html: String, persons: Bool = false, line: UInt = #line) async throws -> (rig: ChoosingRig, view: WebBlockView, seen: ControlReply) {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), r = ChoosingRig(blocks: blocks(proxy.proxy), server: local)
        site.page("/page", html)
        site.page("/two", "<!doctype html><title>two</title><p>Second</p>")
        site.page("/inner", "<!doctype html><select id=x size=2 aria-label=Framed><option>1<option>2</select>")
        addTeardownBlock { @MainActor in
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        if persons {
            guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: local.url("/page")) else { throw XCTSkip("not loaded") }
            r.id = id
            r.commands.setShared(true, for: id)
        } else {
            let line = try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": local.url("/page")], "from": "api"] as [String: Any])
            let reply = await r.registry.reply(to: line)
            if case .string(let id)? = reply["block"] { r.id = id }
        }
        try r.show()
        let seen = try await r.send("web.snapshot")
        XCTAssertTrue(seen.ok, "\(seen)", line: line)
        return (r, try r.view(), seen)
    }

    private func has(_ view: NSView?, _ expression: String, _ value: String, _ note: String = "", line: UInt = #line) async {
        let met = await until(.seconds(5)) { await self.js(view, expression) == value }
        let now = met ? "" : await js(view, expression)
        XCTAssertTrue(met, "\(note) \(expression) is \(now)", line: line)
    }

    private func assertDone(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(reply["done"], .bool(true), "\(note) \(reply)", line: line)
    }

    private func assertRefused(_ reply: ControlReply, _ code: String, _ words: String = "", line: UInt = #line) {
        XCTAssertFalse(reply.ok, "\(reply)", line: line)
        XCTAssertEqual(reply.code, code, "\(reply)", line: line)
        XCTAssertTrue(words.isEmpty || reply.error?.contains(words) == true, "\(words): \(reply)", line: line)
    }

    // MARK: lists

    func testAListTakesAnOptionAndThePageHearsOnlyOfTheChoice() async throws {
        let (r, view, seen) = try await opened(Self.lists), color = seen.ref("Color")
        let blue = try await r.send("web.choose", ["ref": color, "options": ["blue"]])
        assertDone(blue)
        XCTAssertEqual(blue["loading"], .bool(false))
        guard case .array(let changed)? = blue.news["changed"], case .object(let node)? = changed.first else { return XCTFail("\(blue)") }
        XCTAssertEqual([node["label"], node["value"]], [.string("Color"), .string("blue")])
        XCTAssertEqual(changed.count, 1, "\(blue)")
        await has(view, "picked(s)+' '+LOG", "blue !input@s,!change@s")
        await has(view, "document.activeElement.nodeName", "BODY")

        let again = try await r.send("web.choose", ["ref": color, "options": ["blue"]])
        assertDone(again)
        XCTAssertEqual([again.news["added"], again.news["changed"], again.news["gone"]], [.array([]), .array([]), .array([])], "\(again)")
        await has(view, "LOG.length", "2", "it was so already")

        for (label, index) in [("Dark green", "2"), ("Teal", "3"), (" red ", "0")] {
            assertDone(try await r.send("web.choose", ["ref": color, "options": [label]]), label)
            await has(view, "s.selectedIndex", index, label)
        }
        assertDone(try await r.send("web.choose", ["ref": seen.ref("Grouped"), "options": ["one"]]))
        await has(view, "picked(g)", "one")
        await has(view, "LOG.every(e=>/^!(input|change)@/.test(e))", "true", "no click, no key and no focus")
    }

    func testAListOfSeveralTakesTheWholeChoice() async throws {
        let (r, view, seen) = try await opened(Self.lists), ref = seen.ref("Several")
        for (options, now) in [(["a", "c"], "a+c"), (["b", "b"], "b"), ([], ""), (["c"], "c")] as [([String], String)] {
            _ = await js(view, "LOG=[]")
            assertDone(try await r.send("web.choose", ["ref": ref, "options": options]), now)
            await has(view, "picked(m)+' '+LOG", "\(now) !input@m,!change@m")
        }
        assertDone(try await r.send("web.choose", ["ref": ref, "options": ["c"]]))
        await has(view, "LOG.length", "2", "the same again")
    }

    /// #2956: a list and a file field with opacity 0 over a drawing. No click reaches either.
    func testAListAndAFileFieldUnderADrawnButton() async throws {
        let (r, view, seen) = try await opened("<!doctype html><meta charset=utf-8><title>drawn</title><p>" + Drawn.upload("id=u aria-label=Photo")
            + "<p><span style='position:relative;display:inline-block'><span>Medium</span><select id=s aria-label=Size onmousedown='return false' style='\(Drawn.over)'><option>S<option>M</select></span>\(Self.hears)")
        assertRefused(try await r.send("web.click", ["ref": seen.ref("Photo")]), "invalid", "ask the person")
        assertRefused(try await r.send("web.choose", ["ref": seen.ref("Photo"), "value": "x"]), "invalid", "ask them")
        assertRefused(try await r.send("web.click", ["ref": seen.ref("Size")]), "invalid", "web.choose")
        await has(view, "picked(s)+LOG.filter(l=>/click|down/.test(l)).length", "S0")
        assertDone(try await r.send("web.choose", ["ref": seen.ref("Size"), "options": ["M"]]))
        await has(view, "picked(s)", "M")
    }

    /// #2962: no click of the agent gets to an upload field over its label, whether the field can be seen or not. The field itself
    /// refuses nothing here, so WebKit would ask; `FileQuestions` counts that and answers with no file.
    func testNoClickOnTheLabelOfAnUploadFieldAsksForAFile() async throws {
        let none = "style='display:none'", icon = "<svg width=24 height=24><path d='M3 3h18v18H3z'/></svg>"
        let (r, view, seen) = try await opened("""
        <!doctype html><meta charset=utf-8><title>files</title><style>label,p{display:block;margin:4px 0;width:300px;height:26px}</style>
        <label id=l1>Plain<input type=file id=f1 \(none)></label>
        <label id=l2>Visible <input type=file id=f2></label>
        <label id=l3 role=button tabindex=0 aria-label=Pressed>Pressed<input type=file id=f3 aria-label=Third></label>
        <label id=l4><span id=s4 role=button tabindex=0>Inner</span><input type=file id=f4 aria-label=Fourth \(none)></label>
        <label id=l5><span id=s5 role=button tabindex=0 aria-label=Icon>\(icon)</span><input type=file id=f5 aria-label=Fifth \(none)></label>
        <input type=file id=f6 aria-label=Sixth \(none)><label id=l6 for=f6>One</label><label id=l7 for=f6>Two</label>
        <label id=l8>Off<input type=file id=f8 disabled \(none)></label>
        <label id=l9 for=f9><button id=real>Real</button><input type=file id=f9 aria-label=Ninth \(none)></label>
        \(Self.hears)
        """)
        let questions = FileQuestions()
        view.uiDelegate = questions
        func text(_ words: String) throws -> String {
            guard case .string(let ref)? = seen.objects("nodes").first(where: { $0["role"] == .string("text") && $0["text"] == .string(words) })?["ref"] else {
                XCTFail("no text \(words) in \(seen)")
                return "none"
            }
            return ref
        }
        let refs = try ["Plain", "Visible", "Pressed", "Third", "Inner", "Fourth", "Icon", "Fifth", "Sixth", "Off", "Ninth"].map { ($0, seen.ref($0)) } + ["Visible", "Two"].map { ($0, try text($0)) }
        for (name, ref) in refs {
            let one = try await r.send("web.click", ["ref": ref])
            assertRefused(one, "invalid", "ask the person to choose")
            let several = try await r.send("web.steps", ["steps": [["click": ref]]])
            XCTAssertTrue(several.code == "invalid" || several.stop["code"] == .string("invalid"), "\(name) \(several)")
            assertRefused(try await r.send("web.choose", ["ref": ref, "value": "x"]), "invalid")
        }
        let heard = "LOG.filter(l=>/click|down|up/.test(l)).join()"
        await has(view, heard, "")
        // To show the person where to press works, and the page hears nothing of it.
        assertDone(try await r.send("web.point", ["ref": seen.ref("Plain"), "note": "Press this"]))
        let place = await r.commands.pointingPlace(of: r.id), label = await js(view, "(b=>[b.left,b.top,b.width,b.height].join())(l1.getBoundingClientRect())")
        XCTAssertEqual(place.map { [$0.minX, $0.minY, $0.width, $0.height].map { String(Int($0)) }.joined(separator: ",") }, label)
        await has(view, heard, "")
        // WebKit passes no click on from a real button in the label, so that one is a button like any other.
        assertDone(try await r.send("web.click", ["ref": seen.ref("Real")]))
        await has(view, "LOG.filter(l=>/click/.test(l)).join()", "click@real")
        XCTAssertEqual(questions.asked, 0)
        // The count counts.
        _ = await js(view, "f1.click()")
        let asked = await until { questions.asked == 1 }
        XCTAssertTrue(asked)
    }

    func testWhatAListRefusesChangesNothing() async throws {
        let (r, view, seen) = try await opened(Self.lists)
        let rows: [(String, [String: Any], String, String)] = [
            ("Color", ["options": ["purple"]], "conflict", "no option \"purple\""), ("Color", ["options": ["grey"]], "conflict", "\"grey\" is disabled"),
            ("Color", ["options": ["red", "blue"]], "invalid", "exactly one"), ("Color", ["options": [String]()], "invalid", "exactly one"),
            ("Color", ["value": "red"], "invalid", "takes options"), ("Grouped", ["options": ["two"]], "conflict", "\"two\" is disabled"),
            ("Several", ["options": ["a", "z"]], "conflict", "\"z\""), ("Twins", ["options": ["Same"]], "conflict", "several options"),
            ("Twins", ["options": [["label": "Same", "nth": 3]]], "conflict", "fewer than 3"),
            ("Color", ["options": ["red"], "value": "red"], "invalid", "not both"), ("Color", ["options": Array(repeating: "red", count: 51)], "invalid", "at most 50"),
            ("Color", ["options": [5]], "invalid", "nth"), ("Color", ["options": [["label": "red"]]], "invalid", "nth"),
            ("Color", ["options": [["label": "red", "nth": 0]]], "invalid", "nth"), ("Color", ["options": [["label": "red", "nth": 1.5]]], "invalid", "nth"),
        ]
        for (name, args, code, words) in rows {
            assertRefused(try await r.send("web.choose", args.merging(["ref": seen.ref(name)]) { a, _ in a }), code, words)
        }
        await has(view, "[picked(s),picked(m),picked(g),picked(n),LOG.length].join()", ",b,,,0")
        for (id, change, words) in [("s", "s.disabled=true", "disabled"), ("m", "((e,f)=>{e.replaceWith(f);f.append(e);f.disabled=true})(m,document.createElement('fieldset'))", "disabled")] {
            _ = await js(view, "(\(change),1)")
            let told = try await r.send("web.snapshot")
            assertRefused(try await r.send("web.choose", ["ref": told.ref(id == "s" ? "Color" : "Several"), "options": ["a"]]), "conflict", words)
        }
        await has(view, "picked(m)+LOG.length", "b0")
    }

    /// Counted without the disabled one, and only among the options the agent was told, when it was.
    func testTheNthOfOneLabel() async throws {
        let (r, view, seen) = try await opened(Self.lists), ref = seen.ref("Twins"), second: [String: Any] = ["ref": ref, "options": [["label": "Same", "nth": 2]]]
        assertDone(try await r.send("web.choose", second))
        await has(view, "picked(n)", "n2")
        let told = try await r.send("web.choose", ["ref": ref])
        XCTAssertEqual(told.objects("options").map { $0["chosen"] }, [.bool(false), .bool(false), .bool(false), .bool(true)], "\(told)")
        _ = await js(view, "(n.insertBefore(new Option('Same'),n1),LOG=[],1)")
        assertRefused(try await r.send("web.choose", second), "conflict", "not those you were told")
        await has(view, "picked(n)+LOG.length", "n20")
        assertDone(try await r.send("web.choose", ["ref": ref, "options": ["first"]]), "one of a kind is found all the same")
        _ = try await r.send("web.choose", ["ref": ref])
        assertDone(try await r.send("web.choose", second))
        await has(view, "picked(n)", "n1")
    }

    // MARK: reading

    func testReadingTellsWhatThereIsAndTouchesNothing() async throws {
        let far = """
        <div style="height:3000px"></div><input id=d type=date aria-label=Day value=2026-01-02 min=2026-01-01 max=2026-12-31>
        <input id=l type=range aria-label=Level min=0 max=100 step=10 value=30><select id=big size=2 aria-label=Big></select><select id=wide size=2 aria-label=Wide></select>
        <select id=card size=2 autocomplete=cc-exp-month aria-label=Month><option>01<option selected>07secret</select>
        <select id=dots size=2 style="-webkit-text-security:disc" aria-label=Dots><option selected>hush</select>
        <script>for(let i=0;i<300;i++)big.add(new Option('o'+i));for(let i=0;i<100;i++)wide.add(new Option('é/'.repeat(200)+i))</script>
        """
        let (r, view, seen) = try await opened(Self.lists + far)
        let grouped = try await r.send("web.choose", ["ref": seen.ref("Grouped")])
        XCTAssertEqual(grouped.result, .object(["truncated": .bool(false), "options": .array([
            .object(["label": .string("none"), "chosen": .bool(false), "disabled": .bool(false)]),
            .object(["label": .string("one"), "chosen": .bool(false), "disabled": .bool(false), "group": .string("Open")]),
            .object(["label": .string("two"), "chosen": .bool(false), "disabled": .bool(true), "group": .string("Shut")]),
        ])]))
        let color = try await r.send("web.choose", ["ref": seen.ref("Color")])
        XCTAssertEqual(color.objects("options").map { $0["label"] }, ["red", "blue", "Dark green", "Teal", "grey"].map { .string($0) })
        let day = try await r.send("web.choose", ["ref": seen.ref("Day")]), level = try await r.send("web.choose", ["ref": seen.ref("Level")])
        XCTAssertEqual(day.result, .object(["value": .string("2026-01-02"), "min": .string("2026-01-01"), "max": .string("2026-12-31")]))
        XCTAssertEqual(level.result, .object(["value": .string("30"), "min": .string("0"), "max": .string("100"), "step": .string("10")]))
        let big = try await r.send("web.choose", ["ref": seen.ref("Big")]), wide = try await r.send("web.choose", ["ref": seen.ref("Wide")])
        XCTAssertEqual([big["truncated"], wide["truncated"]], [.bool(true), .bool(true)])
        XCTAssertEqual(big.objects("options").count, 200)
        XCTAssertFalse(wide.objects("options").isEmpty)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(wide.result).count, 16 * 1024)
        for name in ["Month", "Dots"] {
            let secret = try await r.send("web.choose", ["ref": seen.ref(name)])
            XCTAssertEqual(secret.result, .object(["filled": .bool(true)]), name)
            let wrong = try await r.send("web.choose", ["ref": seen.ref(name), "options": ["99"]])
            assertRefused(wrong, "conflict", "99")
            XCTAssertFalse("\(wrong)".contains("secret") || "\(wrong)".contains("hush"), "\(wrong)")
        }
        assertRefused(try await r.send("web.choose", ["ref": "s0:e1"]), "conflict", "snapshot")
        _ = await js(view, "(scrollTo(0,0),LOG=[],1)")
        _ = try await r.send("web.choose", ["ref": seen.ref("Day")])
        await has(view, "scrollY+LOG.length", "0", "nothing scrolls")
        _ = await js(view, "(d.replaceWith(d.cloneNode()),1)")
        assertRefused(try await r.send("web.choose", ["ref": seen.ref("Day")]), "conflict", "replaced")
    }

    // MARK: a date, a time, a colour, a slider

    func testEachFieldTakesItsOwnFormAndNoOther() async throws {
        let rows: [(type: String, more: String, good: String, bad: [String])] = [
            ("date", "", "2026-12-25", ["2026-13-40", "25.12.2026"]), ("time", "", "14:30", ["25:00", "2 pm"]), ("datetime-local", "", "2026-12-25T14:30", ["2026-12-25"]),
            ("month", "", "2026-12", ["2026-13"]), ("week", "", "2026-W52", ["2026-W60"]), ("color", "", "#ff8800", ["orange", "#FF8800", ""]),
            ("range", "min=0 max=100 step=10", "70", ["55", "200", "x", ""]),
        ]
        let fields = rows.map { "<input id=\($0.type.prefix(5)) type=\($0.type) \($0.more) aria-label=\($0.type)>" }.joined()
        let (r, view, seen) = try await opened("<!doctype html><title>fields</title>\(fields)<input id=ro type=date readonly aria-label=Fixed>\(Self.hears)")
        for row in rows {
            let id = String(row.type.prefix(5)), field = "document.getElementById('\(id)')", ref = seen.ref(row.type), before = await js(view, "\(field).value")
            if await js(view, "\(field).type") == "text" {   // WebKit does not know this type
                assertRefused(try await r.send("web.choose", ["ref": ref, "value": row.good]), "invalid", "web.type")
                continue
            }
            for bad in row.bad {
                assertRefused(try await r.send("web.choose", ["ref": ref, "value": bad]), "invalid", "as it is given")
                await has(view, "\(field).value+LOG", before, "\(row.type) \(bad)")
            }
            assertRefused(try await r.send("web.choose", ["ref": ref, "options": [row.good]]), "invalid", "takes a value")
            let reply = try await r.send("web.choose", ["ref": ref, "value": row.good])
            assertDone(reply, row.type)
            await has(view, "\(field).value+' '+LOG", "\(row.good) !input@\(id),!change@\(id)", row.type)
            _ = await js(view, "LOG=[]")
        }
        assertDone(try await r.send("web.choose", ["ref": seen.ref("date"), "value": ""]), "a date can be emptied")
        await has(view, "date.value", "")
        assertRefused(try await r.send("web.choose", ["ref": seen.ref("Fixed"), "value": "2026-12-25"]), "conflict", "read-only")
        await has(view, "ro.value", "")
    }

    func testWhatIsNoSuchFieldSaysWhatToDo() async throws {
        let (r, view, seen) = try await opened("""
        <!doctype html><title>others</title><style>div,button,input,iframe{display:block;width:200px;height:24px;margin:4px}</style>
        <input id=t aria-label=Text><input type=password aria-label=Secret><input type=file aria-label=File><input type=checkbox aria-label=Tick>
        <div role=combobox tabindex=0 aria-label=Drawn></div><button role=combobox aria-label=Pressed>x</button><button aria-label=Plain>x</button><iframe sandbox src=/inner aria-label=Away></iframe>\(Self.hears)
        """)
        for (name, words) in [("Text", "web.type"), ("Secret", "web.type"), ("File", "ask them"), ("Tick", "web.click"), ("Drawn", "draws this list itself"), ("Pressed", "draws this list itself"),
                              ("Plain", "web.click"), ("Away", "a frame that cannot be read")] {
            for args in [["value": "2026-12-25"], ["options": ["a"]], [:]] as [[String: Any]] {
                assertRefused(try await r.send("web.choose", args.merging(["ref": seen.ref(name)]) { a, _ in a }), "invalid", words)
            }
        }
        await has(view, "t.value+LOG", "")
    }

    // MARK: pages with a mind of their own

    /// React puts a `value` of its own on each field, and an event with the value it knows already is nothing to it.
    func testAPageThatKeepsItsOwnValueSeesTheChange() async throws {
        let (r, view, seen) = try await opened("""
        <!doctype html><title>react</title><input id=d type=date aria-label=Day><input id=c type=color aria-label=Tint>\(Self.hears)<script>
        var SAW=[];
        const real=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value');
        for(const e of [d,c]){
          let known=real.get.call(e);
          Object.defineProperty(e,'value',{configurable:true,enumerable:true,get(){return real.get.call(this)},set(v){known=''+v;real.set.call(this,v)}});
          e.addEventListener('input',()=>{const now=real.get.call(e);if(now!==known){known=now;SAW.push(now)}});
        }
        // And one that replaces what a script would use.
        Object.defineProperty(HTMLInputElement.prototype,'value',{get(){return 'no'},set(){SAW.push('replaced')}});
        EventTarget.prototype.dispatchEvent=()=>{SAW.push('replaced')};window.Event=null;
        </script>
        """)
        assertDone(try await r.send("web.choose", ["ref": seen.ref("Day"), "value": "2026-12-25"]))
        assertDone(try await r.send("web.choose", ["ref": seen.ref("Tint"), "value": "#ff8800"]))
        await has(view, "SAW", "2026-12-25,#ff8800")
    }

    func testAPageThatActsOnTheChoiceIsNoError() async throws {
        for (act, isNew) in [("s.remove()", false), ("location.href='/two'", true), ("(()=>{throw 1})()", false)] {
            let (r, _, seen) = try await opened(Self.lists + "<script>s.addEventListener('input',()=>{\(act)})</script>"), ref = seen.ref("Color")
            let reply = try await r.send("web.choose", ["ref": ref, "options": ["blue"]])
            assertDone(reply, act)
            if isNew { XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(reply)") }
            if act == "s.remove()" { XCTAssertEqual(reply.news["gone"], .array([.string(ref)]), "\(reply)") }
        }
    }

    func testFieldsInAFrameAndInRoots() async throws {
        let (r, view, _) = try await opened("""
        <!doctype html><title>parts</title><div id=o></div><div id=c></div><iframe id=f src=/inner></iframe>\(Self.hears)<script>
        const list=name=>`<select id=x size=2 aria-label=${name}><option>1<option>2</select>`;
        o.attachShadow({mode:'open'}).innerHTML=list('Rooted');const shut=c.attachShadow({mode:'closed'});shut.innerHTML=list('Shut');
        const seen=()=>[o.shadowRoot,shut,f.contentDocument].map(d=>d.querySelector('select').selectedIndex).join();
        </script>
        """)
        await has(view, "f.contentDocument?.getElementById('x')!=null", "true")
        let seen = try await r.send("web.snapshot"), sees = WebReader.world.seesClosedRoots
        for name in ["Rooted", "Framed"] + (sees ? ["Shut"] : []) {
            assertDone(try await r.send("web.choose", ["ref": seen.ref(name), "options": ["2"]]), name)
        }
        await has(view, "seen()", "1,\(sees ? 1 : -1),1")
    }

    /// The page can answer the change with a picker, as it can a click (#2844).
    func testNoPickerOfThePageGetsOnTheScreen() async throws {
        let (r, view, seen) = try await opened(Self.lists + "<script>s.onchange=()=>{const e=Date.now()+800;while(Date.now()<e);}</script>")
        var isOver = false
        view.input.netWait = { while !isOver, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) } }
        XCTAssertFalse(view.hasNet)
        let call = Task { try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]]) }
        let began = await until(.seconds(5)) { view.input.hasChanged }
        XCTAssertTrue(began && view.hasNet, "while the page's own code runs")
        view.window?.addChildWindow(NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true), ordered: .above)
        assertDone(try await call.value)
        XCTAssertEqual(r.window.children, 0)
        XCTAssertEqual(view.input.caught, ["window"])
        XCTAssertTrue(view.hasNet, "and as long as a click counts")
        isOver = true
        let ended = await until { !view.hasNet }
        XCTAssertTrue(ended)
    }

    // MARK: the page or the person comes in between

    func testAPageThatHangsInItsOwnCodeHasTheChoice() async throws {
        let (r, view, seen) = try await opened(Self.lists + "<script>s.onchange=()=>{const e=Date.now()+3000;while(Date.now()<e);}</script>")
        try r.reader().limit = .seconds(1)
        let reply = try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]])
        assertDone(reply)
        XCTAssertEqual(reply["changes"], .null, "\(reply)")
        await has(view, "picked(s)", "blue")
    }

    /// The other half: with no answer and no word that it began, it does not begin later.
    func testAChoiceThePageGetsTooLateIsNotMade() async throws {
        let (r, view, seen) = try await opened(Self.lists), reader = try r.reader(), color = seen.ref("Color")
        reader.limit = .seconds(1)
        _ = await js(view, "setTimeout(()=>{const e=Date.now()+1500;while(Date.now()<e);},0)")
        try await Task.sleep(for: .milliseconds(100))   // the page is busy now
        var answer: Result<WebChoiceAnswer, WebReadFailure>?
        _ = await view.input.change { answer = await reader.choose(WebChoice(ref: color, what: .options([.init(label: "blue")])), mark: $0) }
        guard case .failure(.unresponsive)? = answer else { return XCTFail("\(String(describing: answer))") }
        XCTAssertFalse(view.input.hasChanged)
        await has(view, "LOG.length", "0")
        await settle()
        await has(view, "picked(s)+LOG", "")
        XCTAssertFalse(view.input.hasChanged)
    }

    /// Each of them during the wait of the search for the element, so before the change.
    func testWhatEndsTheCommandBeforeTheChange() async throws {
        for way in ["taken", "given back", "used", "closed", "crashed", "caller", "unshared", "no window", "replaced", "options"] {
            let (r, view, seen) = try await opened(Self.lists, persons: way == "unshared"), id = r.id, reader = try r.reader(), color = seen.ref("Color")
            let call = Task { try await r.send("web.choose", ["ref": color, "options": ["blue"]]) }
            reader.pause = {
                switch way {
                case "taken": try? r.takes()
                case "given back":
                    try? r.takes()
                    r.commands.giveBack(id)
                case "used":
                    r.later = .zero
                    view.input.personDid()
                case "closed": r.blocks.close(id)
                case "crashed": view.guardian.webViewWebContentProcessDidTerminate(view)
                case "caller": call.cancel()
                case "unshared": r.commands.setShared(false, for: id)
                case "no window": view.removeFromSuperview()
                case "replaced": _ = await self.js(view, "s.replaceWith(s.cloneNode(true))")
                default: _ = await self.js(view, "s.options[1].text='navy'")
                }
            }
            let reply = try await call.value
            let code = ["taken": "busy", "used": "busy", "given back": "conflict", "no window": "conflict", "replaced": "conflict", "options": "conflict"][way] ?? "gone"
            XCTAssertEqual(reply.code, code, "\(way) \(reply)")
            if !["closed", "crashed"].contains(way) { await has(view, "picked(document.querySelector('select'))+LOG", "", way) }
        }
    }

    /// While the page's own code for the change runs.
    func testWhatEndsTheCommandAfterTheChange() async throws {
        for way in ["taken", "closed", "crashed", "caller"] {
            let (r, view, seen) = try await opened(Self.lists + "<script>s.onchange=()=>{const e=Date.now()+800;while(Date.now()<e);}</script>")
            let call = Task { try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]]) }
            let began = await until(.seconds(5)) { view.input.hasChanged }
            XCTAssertTrue(began, way)
            switch way {
            case "taken": try r.takes()
            case "closed": r.blocks.close(r.id)
            case "crashed": view.guardian.webViewWebContentProcessDidTerminate(view)
            default: call.cancel()
            }
            let reply = try await call.value
            if ["closed", "caller"].contains(way) { assertRefused(reply, "gone") } else { assertDone(reply, way) }
            if way == "taken" { XCTAssertEqual(reply["taken"], .bool(true), "\(reply)") }
            if way == "crashed" { XCTAssertEqual(reply["changes"], .null, "\(reply)") }
        }
    }

    // MARK: a page that does not keep it (q2149 f1)

    private static let more = """
    <input id=d type=date aria-label=Day value=2026-01-02><input id=r type=range min=0 max=100 step=1 value=20 aria-label=Level>
    <button id=b onclick="b.textContent=picked(s)+d.value">Send</button>
    """

    /// The events of `field` run `code`.
    private func putsBack(_ field: String, _ code: String, on event: String = "change") -> String {
        "<script>\(field).addEventListener('\(event)',()=>{\(code)})</script>"
    }

    private func assertNotKept(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        XCTAssertTrue(reply.ok, "\(note) \(reply)", line: line)
        XCTAssertEqual([reply["done"], reply["kept"], reply["reason"]], [.bool(false), .bool(false), .string(WebBlockCommands.notKept)], "\(note) \(reply)", line: line)
    }

    private func assertKept(_ reply: ControlReply, _ note: String = "", line: UInt = #line) {
        assertDone(reply, note, line: line)
        XCTAssertTrue(reply["kept"] == nil, "\(note) \(reply)", line: line)
    }

    func testAChoiceThePagePutsBackIsNotDone() async throws {
        for event in ["input", "change"] {
            let (r, view, seen) = try await opened(Self.lists + Self.more + putsBack("s", "s.selectedIndex=-1", on: event) + putsBack("m", "m.options[0].selected=false", on: event)
                + putsBack("d", "d.value='2026-01-02'", on: event) + putsBack("r", "r.value=Math.round(r.value/10)*10", on: event))
            let list = try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]])
            assertNotKept(list, event)
            XCTAssertEqual([list.news["added"], list.news["changed"], list.news["gone"]], [.array([]), .array([]), .array([])], "\(list)")
            assertNotKept(try await r.send("web.choose", ["ref": seen.ref("Several"), "options": ["a", "c"]]), event)
            assertNotKept(try await r.send("web.choose", ["ref": seen.ref("Day"), "value": "2026-12-25"]), event)
            await has(view, "[picked(s),picked(m),d.value]", ",c,2026-01-02", event)
            let slider = try await r.send("web.choose", ["ref": seen.ref("Level"), "value": "54"])
            assertNotKept(slider, event)
            guard case .array(let changed)? = slider.news["changed"], case .object(let node)? = changed.first else { XCTFail("\(slider)"); continue }
            XCTAssertEqual([node["label"], node["value"]], [.string("Level"), .string("50")], "\(slider)")
            assertKept(try await r.send("web.choose", ["ref": seen.ref("Level"), "value": "70"]), event)
        }
    }

    /// The pane answers confirm() with no. And a page that needs longer than the reader gives itself.
    func testWhatThePageAsksOrThinksAboutBeforeItPutsTheChoiceBack() async throws {
        for code in ["if(!confirm('Sure?'))s.selectedIndex=-1", "const e=Date.now()+700;while(Date.now()<e);s.selectedIndex=-1"] {
            let (r, view, seen) = try await opened(Self.lists + putsBack("s", code))
            assertNotKept(try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]]), code)
            await has(view, "s.selectedIndex", "-1", code)
        }
    }

    /// Each has the choice, or nobody can tell.
    func testWhatIsNoChoicePutBack() async throws {
        let list = "'<option>red<option BLUE>blue<option>green'"
        for (code, isNew) in [("throw 1", false), ("s.selectedIndex=-1;s.remove()", false), ("s.disabled=true", false), ("s.innerHTML=\(list).replace('BLUE','selected')", false),
                              ("s.options[1].text='blue, yours'", false), ("s.selectedIndex=-1;location.href='/two'", true)] {
            let (r, _, seen) = try await opened(Self.lists + putsBack("s", code))
            let reply = try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]])
            assertKept(reply, code)
            if isNew { XCTAssertEqual(reply["changes"], .object(["newPage": .bool(true)]), "\(reply)") }
        }
        // Built again, but with another one, and the other one of the same label.
        let (r, _, seen) = try await opened(Self.lists + putsBack("s", "s.innerHTML=\(list).replace('BLUE','').replace('<option>','<option selected>')")
            + putsBack("n", "n.innerHTML='<option>first<option disabled>Same<option selected>Same<option>Same'"))
        assertNotKept(try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]]))
        assertNotKept(try await r.send("web.choose", ["ref": seen.ref("Twins"), "options": [["label": "Same", "nth": 2] as [String: Any]]]))
    }

    /// What the page says about its own fields counts for nothing, in either way.
    func testAPageThatLiesAboutItsFields() async throws {
        let lies = """
        <script>
        const own=(C,k)=>Object.getOwnPropertyDescriptor(C.prototype,k),was={};
        for(const [n,C,k] of [['value',HTMLInputElement,'value'],['index',HTMLSelectElement,'selectedIndex']]) was[n]=own(C,k);
        const lie=(C,k,to)=>Object.defineProperty(C.prototype,k,{configurable:true,get:to,set(){}});
        const real=()=>was.index.get.call(s)+' '+was.value.get.call(d);
        </script>
        """
        for isKept in [true, false] {
            let back = isKept ? "" : putsBack("s", "was.index.set.call(s,0)") + putsBack("d", "was.value.set.call(d,'2026-01-02')")
            let word = isKept ? "'2026-01-02'" : "'2026-12-25'"
            let told = "<script>lie(HTMLInputElement,'value',()=>\(word));lie(HTMLSelectElement,'value',()=>'\(isKept ? "red" : "blue")');lie(HTMLSelectElement,'options',()=>[]);"
                + "lie(HTMLSelectElement,'selectedOptions',()=>[]);lie(HTMLOptionElement,'selected',()=>\(!isKept));</script>"
            let (r, view, seen) = try await opened(Self.lists + Self.more + lies + back + told)
            let list = try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]]), day = try await r.send("web.choose", ["ref": seen.ref("Day"), "value": "2026-12-25"])
            if isKept { assertKept(list); assertKept(day) } else { assertNotKept(list); assertNotKept(day) }
            await has(view, "real()", isKept ? "1 2026-12-25" : "0 2026-01-02")
        }
    }

    func testAChoiceNotKeptSaysNothingOfASecretField() async throws {
        let (r, _, seen) = try await opened(Self.lists + "<select id=card size=2 autocomplete=cc-exp-month aria-label=Month><option>01<option selected>07secret</select>"
            + putsBack("card", "card.selectedIndex=1"))
        let reply = try await r.send("web.choose", ["ref": seen.ref("Month"), "options": ["01"]])
        assertNotKept(reply)
        XCTAssertFalse("\(reply)".contains("secret"), "\(reply)")
    }

    /// The person comes while the page's own code runs, which puts it back after that.
    func testTakenWhileThePagePutsTheChoiceBack() async throws {
        let (r, view, seen) = try await opened(Self.lists + putsBack("s", "const e=Date.now()+800;while(Date.now()<e);s.selectedIndex=-1"))
        let call = Task { try await r.send("web.choose", ["ref": seen.ref("Color"), "options": ["blue"]]) }
        let began = await until(.seconds(5)) { view.input.hasChanged }
        XCTAssertTrue(began)
        try r.takes()
        let reply = try await call.value
        assertNotKept(reply)
        XCTAssertEqual(reply["taken"], .bool(true), "\(reply)")
    }

    // MARK: a step of web.steps

    func testAChoiceIsAStep() async throws {
        let more = "<input id=d type=date aria-label=Day><button id=b onclick=\"b.textContent=picked(s)+d.value\">Send</button>"
        let (r, view, seen) = try await opened(Self.lists + more), color = seen.ref("Color"), send: [String: Any] = ["click": seen.ref("Send")]
        let blue: [String: Any] = ["choose": ["ref": color, "options": ["blue"]]], day: [String: Any] = ["choose": ["ref": seen.ref("Day"), "value": "2026-12-25"]]
        for bad in [["choose": ["ref": color]], ["choose": ["options": ["blue"]]], ["choose": color], ["choose": ["ref": color, "options": ["blue"], "nth": 2]],
                    ["choose": ["ref": color, "options": [5]]]] as [[String: Any]] {
            assertRefused(try await r.send("web.steps", ["steps": [blue, bad]]), "invalid", "step 2")
        }
        await has(view, "LOG.length", "0")
        let reply = try await r.send("web.steps", ["steps": [blue, day, send]])
        assertDone(reply)
        XCTAssertEqual(reply["steps"], .number(3))
        await has(view, "b.textContent", "blue2026-12-25")

        let stopped = try await r.send("web.steps", ["steps": [["choose": ["ref": color, "options": ["red"]]], ["choose": ["ref": color, "options": ["purple"]]], send]])
        XCTAssertEqual([stopped["done"], stopped["steps"], stopped.stop["code"], stopped.stop["sent"]], [.bool(false), .number(1), .string("conflict"), nil], "\(stopped)")
        await has(view, "picked(s)+b.textContent", "redblue2026-12-25")
    }

    func testTakenBetweenTwoChoices() async throws {
        let (r, view, seen) = try await opened(Self.lists)
        r.commands.pause = { _ in try? r.takes() }
        let reply = try await r.send("web.steps", ["steps": [["choose": ["ref": seen.ref("Color"), "options": ["blue"]]], ["choose": ["ref": seen.ref("Several"), "options": ["a"]]]]])
        XCTAssertEqual([reply["done"], reply["steps"], reply["taken"], reply.stop["code"]], [.bool(false), .number(1), .bool(true), .string("busy")], "\(reply)")
        await has(view, "picked(s)+picked(m)", "blueb")
    }

    func testAChoiceNotKeptStopsTheSteps() async throws {
        for (code, isKept) in [("s.selectedIndex=-1", false), ("", true)] {
            let (r, view, seen) = try await opened(Self.lists + Self.more + putsBack("s", code)), send: [String: Any] = ["click": seen.ref("Send")]
            let blue: [String: Any] = ["choose": ["ref": seen.ref("Color"), "options": ["blue"]]], day: [String: Any] = ["choose": ["ref": seen.ref("Day"), "value": "2026-12-25"]]
            let first = try await r.send("web.steps", ["steps": [blue, send]])
            if isKept {
                assertDone(first)
                XCTAssertEqual([first["steps"], first["stopped"]], [.number(2), nil], "\(first)")
                await has(view, "b.textContent", "blue2026-01-02")
                continue
            }
            let second = try await r.send("web.steps", ["steps": [day, blue, send]])
            for (reply, step) in [(first, 1), (second, 2)] {
                XCTAssertTrue(reply.ok, "\(reply)")
                XCTAssertEqual([reply["done"], reply["steps"]], [.bool(false), .number(Double(step - 1))], "\(reply)")
                XCTAssertEqual(reply.stop, ["step": .number(Double(step)), "code": .string("not_kept"), "message": .string(WebBlockCommands.notKept), "sent": .number(0)], "\(reply)")
            }
            await has(view, "b.textContent+LOG.some(x=>x.includes('click'))", "Sendfalse")
        }
    }

    /// A list of links puts itself back too, but the page went where it was sent.
    func testAListOfLinksIsAStep() async throws {
        for isLast in [true, false] {
            let (r, _, seen) = try await opened(Self.lists + Self.more + putsBack("s", "s.selectedIndex=-1;location.href='/two'"))
            let blue: [String: Any] = ["choose": ["ref": seen.ref("Color"), "options": ["blue"]]], send: [String: Any] = ["click": seen.ref("Send")]
            let reply = try await r.send("web.steps", ["steps": isLast ? [blue] : [blue, send]])
            XCTAssertEqual([reply["done"], reply["steps"], reply.stop["code"]], [.bool(isLast), .number(1), isLast ? nil : .string("gone")], "\(reply)")
        }
    }
}
