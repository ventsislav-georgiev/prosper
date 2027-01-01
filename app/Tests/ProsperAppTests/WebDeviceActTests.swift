import AppKit
import ProsperBlockCore
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class ActHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
    func hasEnded(session: String) -> Bool { false }
}

/// A block an agent opened, in a window that is never ordered in. No event monitor is installed and the mouse is not read.
@MainActor private final class ActRig {
    let blocks: WebBlocks, commands: WebBlockCommands, registry: ControlRegistry, view: WebBlockView, id: String, site: WebTestSite, server: WebTestServer
    let window = InputWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
    private let host: ActHost
    /// Added to the real clock of the page.
    var later: Duration = .seconds(60)
    /// Runs at every wait of an action on the page, before the wait.
    var during: (@MainActor () async -> Void)?
    var fits: @MainActor () -> Bool = { true }
    var input: WebInput { view.input }
    var taking: BlockTaking? { commands.owners[id]?.taking }

    init(blocks: WebBlocks, site: WebTestSite, server: WebTestServer, url: String, seen: Bool) async throws {
        (self.blocks, self.site, self.server, host) = (blocks, site, server, ActHost())
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        let reply = await r.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": url], "from": "api"] as [String: Any]))
        guard case .object(let o)? = reply.result, case .string(let id)? = o["block"] else { throw CocoaError(.featureUnsupported) }
        self.id = id
        view = try XCTUnwrap(blocks.view(for: id) as? WebBlockView)
        window.isReleasedWhenClosed = false
        window.saysSeen = seen
        window.contentView?.addSubview(view)
        input.drawTime = .seconds(20)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { [weak self] in ContinuousClock.now + (self?.later ?? .zero) }
        input.pause = { [weak self] wait in
            if let during = self?.during { await during() }
            try? await Task.sleep(for: wait)
        }
    }

    /// The keyboard was in the page and left it: the next act tells the page of its focus again, which takes a wait. Only by the window:
    /// AppKit raises when a view is told to resign by itself.
    func leaves() {
        window.personAsks = true
        XCTAssertTrue(window.makeFirstResponder(view))
        window.personAsks = false
        input.dropNet()   // while it is up AppKit raises here too
        XCTAssertTrue(window.makeFirstResponder(nil))
    }

    /// `saw`: nil stands for a picture of this moment.
    func act(_ what: WebDeviceAct.What, document: Int? = nil, saw: WebDeviceStood? = nil) async -> WebDeviceActed {
        var saw = saw
        if saw == nil, case .tap = what { saw = await stood() }
        return await commands.act(WebDeviceAct(number: 1, what: what), on: id, device: "n-phone", document: document ?? input.documents, saw: saw, fits: { self.fits() })
    }

    private func stood() async -> WebDeviceStood {
        let acts = input.agentsMark, scrolls = input.scrollsMark
        let at: [Double] = await withCheckedContinuation { come in
            view.evaluateJavaScript("[scrollX, scrollY]", in: nil, in: WebPageNews.world) { come.resume(returning: (try? $0.get()) as? [Double] ?? []) }
        }
        return WebDeviceStood(view: view.bounds.size, zoom: view.pageZoom, scroll: CGPoint(x: at.first ?? 0, y: at.last ?? 0), acts: acts, scrolls: scrolls)
    }

    func send(_ command: String, _ args: [String: Any] = [:]) async throws -> ControlReply {
        let args = command == "web.list" ? args : args.merging(["block": id]) { given, _ in given }
        return await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any]))
    }
}

/// #3520: what the person does on a page from their iPhone, on real WebKit.
@MainActor final class WebDeviceActTests: WebBlockTestCase {
    private static let page = """
    <!doctype html><meta charset=utf-8><title>acts</title>
    <style>body{margin:0}input,textarea,button,select,label,iframe,video{display:block;box-sizing:border-box;margin:0;border:1px solid;padding:0;width:300px;height:24px;font:14px Helvetica}</style>
    <form id=form><input id=i aria-label=Name><input id=p type=password aria-label=Code><input id=e type=email><input id=n type=number><input id=dots style="-webkit-text-security:disc"><input id=ro readonly><input type=submit></form>
    <textarea id=ta aria-label=Notes></textarea><input id=check type=checkbox><button id=b aria-label=Greet onclick="CLICKS++">Greet</button>
    <button id=w onclick="window.open('/two')">Window</button><input id=f type=file>
    <button id=w2 onclick="window.open('/two');window.open('/three')">Two</button>
    <select id=s><option>one<option>two</select><input id=d type=date><input id=c type=color><label id=l for=s>List</label><select id=box size=2><option>one<option>two</select>
    <iframe id=same srcdoc="<body style='margin:0;overflow:hidden'><select style='width:300px;height:24px'><option>one</select>"></iframe>
    <iframe id=other sandbox srcdoc="<body style='margin:0;overflow:hidden'><select style='width:300px;height:24px'><option>one</select>"></iframe>
    <video id=v controls></video><div style="height:4000px"></div>
    <script>
    var LOG=[],CLICKS=0,SUB=0,WHEELS=0;
    for(const t of ['keydown','mousedown','click','input'])window.addEventListener(t,e=>LOG.push((e.isTrusted?'':'!')+t+'@'+(e.target.id||e.target.nodeName)),true);
    form.addEventListener('submit',e=>{SUB++;e.preventDefault()});
    window.addEventListener('wheel',()=>WHEELS++,{passive:true});
    </script>
    """
    /// Three buttons of the same size in a box that shows one of them. No scroll bars: they would come and go in the pictures.
    private static let box = """
    <!doctype html><meta charset=utf-8><title>box</title>
    <style>body{margin:0}::-webkit-scrollbar{display:none}#o{width:300px;height:200px;overflow:auto}button{display:block;box-sizing:border-box;margin:0;width:300px;height:200px}</style>
    <div id=o><button onclick="GOT+='a'">A</button><button onclick="GOT+='b'">B</button><button onclick="GOT+='c'">C</button></div><script>var GOT='';</script>
    """
    private static let secret = "made-up-secret-7f3a"

    private func rig(_ path: String = "/page", seen: Bool = false) async throws -> ActRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/page", Self.page)
        site.page("/box", Self.box)
        site.page("/leaves", "<!doctype html><title>leaves</title><button id=b style='width:300px;height:100px' onmousedown=\"location.href='/two'\">Go</button>")
        site.page("/two", "<!doctype html><title>two</title><input id=i>")
        site.page("/three", "<!doctype html><title>three</title>")
        addTeardownBlock { @MainActor in
            b.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        let r = try await ActRig(blocks: b, site: site, server: local, url: local.url(path), seen: seen)
        addTeardownBlock { @MainActor in r.during = nil }
        return r
    }

    private func at(_ r: ActRig, _ element: String, line: UInt = #line) async -> CGPoint {
        let text = await js(r.view, "(b=>(b.left+b.width/2)+' '+(b.top+b.height/2))(document.getElementById('\(element)').getBoundingClientRect())")
        let n = text.split(separator: " ").compactMap { Double($0) }
        guard n.count == 2, let x = n.first, let y = n.last else { XCTFail("no place of \(element): \(text)", line: line); return .zero }
        return CGPoint(x: x, y: y)
    }
    private func tap(_ r: ActRig, _ element: String, line: UInt = #line) async -> WebDeviceActed { await r.act(.tap(await at(r, element, line: line))) }
    /// Taps a field and gives its mark.
    private func mark(_ r: ActRig, _ element: String, line: UInt = #line) async -> Int {
        let answer = await tap(r, element, line: line)
        guard case .done(let field?, true) = answer, field.mark > 0 else { XCTFail("\(element): \(answer)", line: line); return 0 }
        return field.mark
    }
    private func key(_ r: ActRig, _ key: WebKey, _ mark: Int, line: UInt = #line) async -> WebDeviceField {
        let answer = await r.act(.key(key, mark: mark))
        guard case .done(let field?, true) = answer, field.mark > 0 else { XCTFail("\(key): \(answer)", line: line); return .none }
        return field
    }
    private func has(_ r: ActRig, _ expression: String, _ value: String, _ note: String = "", line: UInt = #line) async {
        _ = await until(.seconds(20)) { await self.js(r.view, expression) == value }
        let now = await js(r.view, expression)
        XCTAssertEqual(now, value, "\(note) \(expression)", line: line)
    }

    // MARK: tap

    func testATapPressesAndAnswersWithTheKindOfTheField() async throws {
        let r = try await rig()
        var marks: [Int] = []
        for (id, kind) in [("i", WebDeviceField.Kind.text), ("p", .password), ("e", .email), ("n", .number), ("ta", .text), ("dots", .password)] {
            let answer = await tap(r, id)
            guard case .done(let field?, let isTaken) = answer else { XCTFail("\(id): \(answer)"); continue }
            XCTAssertEqual(field.kind, kind, id)
            XCTAssertTrue(isTaken, id)
            marks.append(field.mark)
        }
        XCTAssertEqual(Set(marks).count, 6, "each tap has a mark of its own")
        XCTAssertFalse(marks.contains(0))
        for id in ["b", "check", "ro", "box"] {
            let answer = await tap(r, id)
            XCTAssertEqual(answer, .done(field: WebDeviceField.none, taken: true), id)
        }
        await has(r, "CLICKS", "1")
        await has(r, "check.checked", "true")
        await has(r, "LOG.some(e=>e.startsWith('!'))", "false", "every event is trusted")
        XCTAssertGreaterThan(r.window.refused, 0, "WebKit asked for the keyboard")
        XCTAssertFalse(r.view.hasKeyboard)
        XCTAssertFalse(WebInput.mayTakeKeyboard(r.view, personAsked: false))
        for point in [CGPoint(x: -1, y: 5), CGPoint(x: 5, y: 5000), CGPoint(x: CGFloat.nan, y: 5), CGPoint(x: 5, y: CGFloat.infinity)] {
            let outside = await r.act(.tap(point))
            XCTAssertEqual(outside, .outside)
        }
    }

    /// Nothing is pressed there, and the page stays free.
    func testWhatOpensAMenuOfTheMacIsNotPressed() async throws {
        let r = try await rig()
        await has(r, "same.contentDocument?.querySelector('select')?.localName", "select")
        for id in ["s", "d", "c", "l", "same", "other", "v"] {
            let answer = await tap(r, id)
            XCTAssertEqual(answer, .later, id)
        }
        await has(r, "LOG.join(' ')", "")
        XCTAssertEqual(r.taking?.count, 0)
        // The page puts a list there after the first look, in the wait in which it is told of its focus.
        r.during = { r.during = nil; _ = await self.js(r.view, "(s.style.cssText='position:fixed;left:0;width:300px;height:24px;top:'+b.getBoundingClientRect().top+'px',1)") }
        let swapped = await tap(r, "b")
        XCTAssertTrue(r.during == nil, "there was no wait")
        XCTAssertEqual(swapped, .later)
        await has(r, "LOG.join(' ')", "")
    }

    /// Condition 20.
    func testATapOpensNoFilePanel() async throws {
        let was = (WebFilePanel.show, WebFilePanel.isOnScreen), r = try await rig(), panels = WebBox(0)
        addTeardownBlock { @MainActor in (WebFilePanel.show, WebFilePanel.isOnScreen) = was }
        WebFilePanel.show = { _, _, _ in panels.value += 1; return {} }
        WebFilePanel.isOnScreen = { _ in true }
        let file = await tap(r, "f")
        XCTAssertEqual(file, .done(field: WebDeviceField.none, taken: true))
        await has(r, "LOG.includes('click@f')", "true")
        _ = await tap(r, "b")
        XCTAssertFalse(r.input.usesPersonsPress(), "nor is the next one a press for it")
        await settle()
        XCTAssertEqual(panels.value, 0)
    }

    /// #3672: as after a press at the Mac: in the same block, one for each press.
    func testAWindowOfATapLoadsInTheBlock() async throws {
        let r = try await rig(), name = await mark(r, "i")
        // A text is no press, and the tap before it is over. WebKit itself takes a script of the app for one.
        _ = await js(r.view, "(i.addEventListener('input',()=>{LOG.push('asked');window.open('/two')}),1)")
        let typed = await r.act(.text("x", mark: name))
        XCTAssertEqual(typed, .done(field: nil, taken: true))
        await has(r, "LOG.includes('asked')", "true")
        await settle()
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertEqual(r.blocks.state(of: r.id)?.title, "acts")

        let answer = await tap(r, "w2")
        guard case .done(_, taken: true) = answer else { return XCTFail("\(answer)") }
        let two = await titled(r.blocks, r.id, "two")
        XCTAssertTrue(two)
        XCTAssertTrue(r.blocks.view(for: r.id) === r.view)
        await settle()
        XCTAssertEqual([r.server.saw("/two"), r.server.saw("/three")], [1, 0])
        XCTAssertEqual(r.blocks.state(of: r.id)?.title, "two")
    }

    // MARK: a tap on an older picture (#3672)

    /// What the picture keeps, by the way the pictures are made.
    private func picture(_ r: ActRig) async throws -> WebDeviceStood { try await WebDeviceDrawn.taken(of: r.view, until: .now + .seconds(15)).get().stood }

    func testATapIsPressedOnlyWhereThePictureStood() async throws {
        let r = try await rig(), place = await at(r, "b"), size = r.view.frame.size, saw = try await picture(r)
        _ = await js(r.view, "(document.body.style.width='3000px',1)")
        let pressed = WebDeviceActed.done(field: WebDeviceField.none, taken: true)
        for (x, y, want) in [(0, 8, pressed), (0, 9, .stale), (8, 0, pressed), (9, 0, .stale)] {
            _ = await js(r.view, "(scrollTo(\(x),\(y)),1)")
            await has(r, "scrollX+' '+scrollY", "\(x) \(y)")
            let answer = await r.act(.tap(place), saw: saw)
            XCTAssertEqual(answer, want, "\(x) \(y)")
            XCTAssertEqual(r.taking?.isOn, want == pressed, "a page that was not pressed is not taken")
            r.commands.giveBack(r.id)
        }
        await has(r, "CLICKS", "2")
        _ = await js(r.view, "(scrollTo(0,0),1)")
        await has(r, "scrollX+' '+scrollY", "0 0")
        r.view.pageZoom = 1.1
        let zoomed = await r.act(.tap(place), saw: saw)
        r.view.pageZoom = 1
        r.view.setFrameSize(NSSize(width: size.width - 1, height: size.height))
        let narrower = await r.act(.tap(place), saw: saw)
        r.view.setFrameSize(NSSize(width: size.width, height: 10))
        let beside = await r.act(.tap(place), saw: saw)
        r.view.setFrameSize(size)
        let unknown = await r.commands.act(WebDeviceAct(number: 1, what: .tap(place)), on: r.id, device: "n-phone", document: r.input.documents, saw: nil, fits: { true })
        XCTAssertEqual([zoomed, narrower, beside, unknown], Array(repeating: .stale, count: 4))
        XCTAssertEqual(r.taking?.isOn, false)
        await has(r, "CLICKS", "2")

        // The page moves after it was taken for the tap: free again, as nothing was pressed.
        r.leaves()
        r.during = { r.during = nil; _ = await self.js(r.view, "(scrollTo(0,300),1)") }
        let moved = await r.act(.tap(place), saw: saw)
        XCTAssertTrue(r.during == nil, "there was no wait")
        XCTAssertEqual(moved, .stale)
        XCTAssertEqual(r.taking?.isOn, false)
        XCTAssertEqual(r.taking?.given, 3)
        await has(r, "CLICKS", "2")
    }

    /// Each way an agent can change the page, and what only reads.
    func testATapIsNotPressedOnceAnAgentActed() async throws {
        let r = try await rig(), place = await at(r, "b"), document = r.input.documents
        let acts: [(String, String?, [String: Any])] = [
            ("web.click", "Greet", [:]), ("web.type", "Notes", ["text": "a"]), ("web.type", "Notes", ["text": "b", "keys": true]), ("web.type", nil, ["key": "escape"]),
            ("web.choose", "List", ["options": ["two"]]), ("web.steps", "Greet", [:]), ("web.point", "Greet", ["note": "Press this"]), ("web.open", nil, ["url": r.server.url("/page#there")]),
        ]
        for (command, name, more) in acts {
            let snapshot = try await r.send("web.snapshot"), ref = name.map { Self.ref($0, in: snapshot) }, saw = try await picture(r)
            var args = more
            if command == "web.steps" { args["steps"] = [["click": ref ?? ""]] } else if let ref { args["ref"] = ref }
            let reply = try await r.send(command, args)
            XCTAssertNil(reply.error, "\(command): \(reply)")
            let clicks = await js(r.view, "CLICKS"), answer = await r.act(.tap(place), saw: saw)
            XCTAssertEqual(answer, .older(taken: true), "\(command) \(more.keys.sorted())")
            XCTAssertEqual(r.input.documents, document, command)
            await has(r, "CLICKS", clicks, command)
            let given = await r.act(.give)
            XCTAssertEqual(given, .done(field: nil, taken: false), "\(command): the iPhone was told that it has the page")
        }
        let snapshot = try await r.send("web.snapshot"), saw = try await picture(r), clicks = await js(r.view, "CLICKS")
        for (command, args) in [("web.snapshot", [:]), ("web.choose", ["ref": Self.ref("List", in: snapshot)]), ("web.console", [:]), ("web.wait", ["loaded": true, "timeout": 1]), ("web.list", [:])] as [(String, [String: Any])] {
            let reply = try await r.send(command, args)
            XCTAssertNil(reply.error, "\(command): \(reply)")
        }
        let answer = await r.act(.tap(place), saw: saw)
        XCTAssertEqual(answer, .done(field: WebDeviceField.none, taken: true), "what only reads does not count")
        await has(r, "CLICKS", "\((Int(clicks) ?? 0) + 1)")
    }

    /// The picture is made between two events of an agent, and the tap comes after the last.
    func testAPictureMadeWhileAnAgentActsIsAnOlderOne() async throws {
        let r = try await rig(), place = await at(r, "b"), ref = Self.ref("Notes", in: try await r.send("web.snapshot")), saw = WebBox<WebDeviceStood?>(nil)
        r.during = {
            guard r.input.running, !r.input.phoneActs else { return }
            r.during = nil
            saw.value = try? await self.picture(r)
        }
        let click = try await r.send("web.click", ["ref": ref])
        XCTAssertNil(click.error, "\(click)")
        let made = try XCTUnwrap(saw.value)
        XCTAssertTrue(made.acts == nil)
        let answer = await r.act(.tap(place), saw: made)
        XCTAssertEqual(answer, .older(taken: true))
        await has(r, "CLICKS", "0")
    }

    /// Also where the agent scrolls each time: the first tap takes the page, and the next one goes through.
    func testAnAgentThatActsAllTheTimeDoesNotKeepThePersonOut() async throws {
        let r = try await rig(), place = await at(r, "b"), ref = Self.ref("Greet", in: try await r.send("web.snapshot")), saw = try await picture(r)
        let click = try await r.send("web.click", ["ref": ref])
        XCTAssertNil(click.error, "\(click)")
        _ = await js(r.view, "(scrollTo(0,500),1)")
        let first = await r.act(.tap(place), saw: saw)
        XCTAssertEqual(first, .older(taken: true))
        _ = await js(r.view, "(scrollTo(0,0),1)")
        await has(r, "scrollY", "0")
        let busy = try await r.send("web.click", ["ref": ref]), now = try await picture(r), again = try await r.send("web.click", ["ref": ref])
        XCTAssertEqual([busy.code, again.code], ["busy", "busy"])
        let second = await r.act(.tap(place), saw: now)
        XCTAssertEqual(second, .done(field: WebDeviceField.none, taken: true))
        await has(r, "CLICKS", "2")
    }

    // MARK: a press that leaves the page, and a box that scrolls (#3681)

    func testAPressThatLeavesThePageStaysThePersons() async throws {
        let r = try await rig("/leaves")
        // Another document before the button: nothing was pressed.
        let first = r.input.documents, place = await at(r, "b")
        r.leaves()
        r.during = { r.during = nil; _ = await self.js(r.view, "(location.reload(),1)"); _ = await self.until { r.input.documents != first } }
        let early = await r.act(.tap(place))
        XCTAssertTrue(r.during == nil, "there was no wait")
        XCTAssertNotEqual(r.input.documents, first)
        XCTAssertEqual(early, .stale)
        XCTAssertEqual(r.taking?.isOn, false)
        await has(r, "document.readyState+b.localName", "completebutton")
        XCTAssertEqual(r.server.saw("/two"), 0)

        let second = r.input.documents
        r.during = {
            guard r.input.pressed else { return }
            r.during = nil
            _ = await self.until { r.input.documents != second }
        }
        let pressed = await r.act(.tap(await at(r, "b")))
        XCTAssertTrue(r.during == nil, "the button never went down")
        XCTAssertNotEqual(r.input.documents, second)
        XCTAssertEqual(pressed, .done(field: WebDeviceField.none, taken: true))
        XCTAssertEqual(r.taking?.isOn, true)
        let two = await titled(r.blocks, r.id, "two")
        XCTAssertTrue(two)
        let busy = try await r.send("web.snapshot")
        XCTAssertEqual(busy.code, "busy")
        let given = await r.act(.give)
        XCTAssertEqual(given, .done(field: nil, taken: false), "the iPhone was told that it has the page")
        let free = try await r.send("web.snapshot")
        XCTAssertNil(free.error, "\(free)")
        _ = await mark(r, "i")   // the button that never came up is in nobody's way
    }

    /// The person's wheel at the Mac, as AppKit hands it to the view; it is never posted.
    private func wheel(_ r: ActRig, at point: CGPoint, down: Int32) throws {
        let made = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -down, wheel2: 0, wheel3: 0))
        made.location = .zero
        made.flags = []
        let corner = try XCTUnwrap(NSEvent(cgEvent: made)).locationInWindow, place = r.view.convert(point, to: nil)
        made.location = CGPoint(x: place.x - corner.x, y: corner.y - place.y)
        r.view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: made)))
    }

    // MARK: a swipe before the page was drawn (#3692)

    private static let addBox = """
    (()=>{document.getElementById('o')?.remove();const o=document.createElement('div');o.id='o';o.style.cssText='width:300px;height:200px;overflow:auto';
    o.innerHTML='<div style="height:600px">x</div>';document.body.style.margin=0;document.body.prepend(o);return 1})()
    """

    /// Without the wait nearly each of these was lost.
    func testASwipeRightAfterABoxCameArrives() async throws {
        let r = try await rig("/three", seen: true), clock = WebBox(ContinuousClock.now + .seconds(60))
        r.input.now = { clock.value }
        _ = try await picture(r)
        for n in 1...5 {
            _ = await js(r.view, Self.addBox)
            let swiped = await r.act(.scroll(CGPoint(x: 100, y: 100), right: 0, down: 300))
            XCTAssertEqual(swiped, .done(field: nil, taken: false))
            await has(r, "document.getElementById('o').scrollTop", "300", "box \(n)")
            clock.value += WebInput.scrollTime
        }
    }

    /// `fits` is asked before the wait and once more after it.
    func testOnlyTheFirstScrollOfASwipeWaits() async throws {
        let r = try await rig("/box", seen: true), clock = WebBox(ContinuousClock.now + .seconds(60)), asked = WebBox(0)
        r.input.now = { clock.value }
        r.fits = { asked.value += 1; return true }
        func asks() async -> Int {
            asked.value = 0
            let swiped = await r.act(.scroll(CGPoint(x: 100, y: 100), right: 0, down: 10))
            XCTAssertEqual(swiped, .done(field: nil, taken: false))
            return asked.value
        }
        let first = await asks()
        clock.value += WebInput.scrollTime - .milliseconds(1)
        let next = await asks()
        clock.value += WebInput.scrollTime
        let later = await asks()
        r.input.documentChanged()
        let other = await asks()
        XCTAssertEqual([first, next, later, other], [2, 1, 2, 2])
    }

    /// The wait is no hole in the checks: what changes in it is seen before the event.
    func testWhatChangesWhileASwipeWaitsIsSeen() async throws {
        let r = try await rig("/box", seen: true), place = CGPoint(x: 100, y: 100), asked = WebBox(0), other = WebBox<WebDeviceActed?>(nil)
        r.fits = { asked.value += 1; return asked.value == 1 }
        let left = await r.act(.scroll(place, right: 0, down: 300))
        XCTAssertEqual(left, .ended)
        // Runs as soon as the swipe waits.
        asked.value = 0
        r.fits = {
            asked.value += 1
            if asked.value == 1 { Task { other.value = await r.act(.scroll(place, right: 0, down: 300)); r.input.personDid() } }
            return true
        }
        let used = await r.act(.scroll(place, right: 0, down: 300))
        XCTAssertEqual(used, .inUse)
        XCTAssertEqual(other.value, .busy)
        r.input.handedBack()
        r.fits = { r.view.setFrameSize(NSSize(width: 500, height: 400)); return true }
        let sized = await r.act(.scroll(place, right: 0, down: 300))
        XCTAssertEqual(sized, .stale)
        r.fits = { true }
        XCTAssertFalse(r.input.phoneActs)
        await has(r, "o.scrollTop", "0")
        let good = await r.act(.scroll(place, right: 0, down: 300))
        XCTAssertEqual(good, .done(field: nil, taken: false))
        await has(r, "o.scrollTop", "300")
    }

    func testAPageThatDrawsNothingKeepsNoSwipe() async throws {
        let hidden = try await rig("/box"), place = CGPoint(x: 100, y: 100), start = ContinuousClock.now
        await has(hidden, "document.hidden", "true")
        let unseen = await hidden.act(.scroll(place, right: 0, down: 10))
        XCTAssertEqual(unseen, .done(field: nil, taken: false))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15), "it waited for a frame that never comes")

        let r = try await rig("/box", seen: true), isBack = WebBox(false)
        r.input.drawTime = .milliseconds(100)
        r.view.evaluateJavaScript("(t=>{while(Date.now()-t<10000);})(Date.now())") { _, _ in isBack.value = true }
        let hung = await r.act(.scroll(place, right: 0, down: 10))
        XCTAssertEqual(hung, .done(field: nil, taken: false))
        XCTAssertFalse(isBack.value, "it waited for a page that hangs")
    }

    func testAScrollInABoxMakesOlderPicturesStale() async throws {
        let r = try await rig("/box", seen: true), place = CGPoint(x: 100, y: 100), pressed = WebDeviceActed.done(field: WebDeviceField.none, taken: true)
        let clock = WebBox(ContinuousClock.now + .seconds(60))   // stands still, so a slow Mac changes nothing
        r.input.now = { clock.value }
        let first = try await picture(r), swiped = await r.act(.scroll(place, right: 0, down: 5000))
        XCTAssertEqual(swiped, .done(field: nil, taken: false))
        await has(r, "o.scrollTop+' '+scrollY", "400 0")
        let old = await r.act(.tap(place), saw: first)
        XCTAssertEqual(old, .stale)
        clock.value += WebInput.scrollTime - .milliseconds(1)
        let early = try await picture(r), tooEarly = await r.act(.tap(place), saw: early)
        XCTAssertEqual(tooEarly, .stale, "a picture begun right after the scroll can be from before it")
        XCTAssertEqual(r.taking?.count, 0, "nothing was pressed, and no agent acted")
        clock.value += .milliseconds(1)
        let next = try await picture(r), still = await r.act(.tap(place), saw: early)
        XCTAssertEqual(still, .stale)
        await has(r, "GOT", "")
        let good = await r.act(.tap(place), saw: next)
        XCTAssertEqual(good, pressed)
        await has(r, "GOT", "c")

        // The wheel at the Mac, once its quiet time is over.
        r.commands.giveBack(r.id)
        let before = try await picture(r)
        try wheel(r, at: place, down: -5000)
        await has(r, "o.scrollTop+' '+scrollY", "0 0")
        let used = await r.act(.tap(place), saw: before)
        XCTAssertEqual(used, .inUse)
        clock.value += WebInput.quiet
        let after = await r.act(.tap(place), saw: before)
        XCTAssertEqual(after, .stale)
        XCTAssertEqual(r.taking?.isOn, false)
        await has(r, "GOT", "c")
        let fresh = try await picture(r), again = await r.act(.tap(place), saw: fresh)
        XCTAssertEqual(again, pressed)
        await has(r, "GOT", "ca")

        // What an agent did goes before it.
        r.commands.giveBack(r.id)
        r.input.agentActed()
        let both = await r.act(.tap(place), saw: before)
        XCTAssertEqual(both, .older(taken: true))
        await has(r, "GOT", "ca")
    }

    /// No new picture comes, so the one on the iPhone must do.
    func testAfterAScrollThatMovedNothingThePictureCanBeTapped() async throws {
        let r = try await rig("/box", seen: true), place = CGPoint(x: 100, y: 100), looks = WebDeviceLooks()
        func look(after: UInt32) async -> WebDeviceLooks.Answer {
            await looks.look("w", device: "n-phone", after: after, draw: { await WebDeviceDrawn.taken(of: r.view, until: $0) }, fits: { true })
        }
        func stood(_ number: UInt32) -> WebDeviceStood? { looks.stood(in: number, "w", device: "n-phone", of: r.view) }
        var number: UInt32 = 0, isSharp = false
        while !isSharp {
            guard case .picture(let p) = await look(after: number) else { return XCTFail("no picture after \(number)") }
            (number, isSharp) = (p.number, p.form == .png)
        }
        let swiped = await r.act(.scroll(place, right: 0, down: -100))
        XCTAssertEqual(swiped, .done(field: nil, taken: false))
        let saw = try XCTUnwrap(stood(number)), old = await r.act(.tap(place), saw: saw)
        XCTAssertEqual(old, .stale)
        let waits = Task { await look(after: number) }
        let upToDate = await until { stood(number)?.scrolls == 1 }
        waits.cancel()
        XCTAssertTrue(upToDate)
        guard case .ended = await waits.value else { return XCTFail("another picture came") }
        let now = try XCTUnwrap(stood(number)), tapped = await r.act(.tap(place), saw: now)
        XCTAssertEqual(tapped, .done(field: WebDeviceField.none, taken: true))
        await has(r, "GOT", "a")
    }

    // MARK: text and keys

    func testTextAndKeysGoIntoTheFieldOfTheTap() async throws {
        let r = try await rig(), name = await mark(r, "i")
        let typed = await r.act(.text("é 日本 👍 x", mark: name)), more = await r.act(.text("yz", mark: name))
        XCTAssertEqual([typed, more], Array(repeating: .done(field: nil, taken: true), count: 2))
        let back = await key(r, .backspace, name)
        XCTAssertEqual(back.kind, .text)
        await has(r, "i.value", "é 日本 👍 xy")
        let old = await r.act(.text("q", mark: name))
        XCTAssertEqual(old, .stale, "a key gives a new mark")
        // Name, Tab, password: no tap between them.
        let next = await key(r, .tab, back.mark)
        XCTAssertEqual(next.kind, .password)
        _ = await r.act(.text("pw", mark: next.mark))
        await has(r, "i.value+p.value", "é 日本 👍 xypw")
        let enter = await key(r, .enter, next.mark)
        XCTAssertEqual(enter.kind, .password)
        await has(r, "SUB", "1")
        let notes = await mark(r, "ta"), long = String(repeating: "a", count: WebDeviceAct.textLimit)
        _ = await r.act(.text(long, mark: notes))
        await has(r, "ta.value.length", "\(long.count)")
        await has(r, "LOG.some(e=>e.startsWith('!'))", "false")
    }

    /// K8.
    func testNothingIsTypedWhereTheTapDidNotLead() async throws {
        let r = try await rig()
        let moves = [("another field", "e.focus()"), ("none", "p.blur()"), ("one that looks the same", "(()=>{const q=p.cloneNode();p.replaceWith(q);q.focus()})()"),
                     ("another kind", "(p.type='text',p.focus())"), ("read-only now", "(p.readOnly=true)"), ("a frame", "same.contentDocument.querySelector('select').focus()")]
        for (name, script) in moves {
            let mark = await mark(r, "p")
            _ = await js(r.view, "(LOG=[],\(script),1)")
            r.commands.giveBack(r.id)
            let count = r.taking?.count
            let text = await r.act(.text(Self.secret, mark: mark)), enter = await r.act(.key(.enter, mark: mark)), escape = await r.act(.key(.escape, mark: mark))
            XCTAssertEqual([text, enter, escape], [.stale, .stale, .stale], name)
            XCTAssertEqual(r.taking?.count, count, "\(name): the page was taken for nothing")
            await has(r, "[...document.querySelectorAll('input,textarea')].map(e=>e.type==='checkbox'||e.type==='color'||e.type==='file'?'':e.value).join('')+LOG.filter(e=>/keydown|input/.test(e)).join(' ')", "", name)
            _ = await js(r.view, "(()=>{const q=document.getElementById('p');q.type='password';q.readOnly=false;return 1})()")
        }
        let first = await mark(r, "i"), second = await mark(r, "p"), old = await r.act(.text("x", mark: first)), made = await r.act(.text("x", mark: second + 1))
        XCTAssertEqual([old, made], [.stale, .stale], "only the mark of the last tap")
        let seen = await js(r.view, "String(globalThis.prosperField)")
        XCTAssertEqual(seen, "undefined", "the page cannot see what is kept")

        // An agent clicks another field after the page was given back.
        let mine = await mark(r, "p")
        r.commands.giveBack(r.id)
        let snapshot = try await r.send("web.snapshot"), ref = Self.ref("Name", in: snapshot)
        let click = try await r.send("web.click", ["ref": ref])
        XCTAssertNil(click.error, "\(click)")
        let late = await r.act(.text(Self.secret, mark: mine))
        XCTAssertEqual(late, .stale)
        await has(r, "i.value+p.value", "")
    }

    /// The focus moves while the page is being taken: the second look, in the same go as the text, finds it.
    func testTheFocusIsAskedForAgainRightBeforeTheText() async throws {
        let r = try await rig()
        for what in [WebDeviceAct.What.text("x", mark: 0), .key(.enter, mark: 0)] {
            let mark = await mark(r, "p")
            r.leaves()
            r.during = { r.during = nil; _ = await self.js(r.view, "(e.focus(),LOG=[],1)") }
            let answer = if case .key = what { await r.act(.key(.enter, mark: mark)) } else { await r.act(.text("x", mark: mark)) }
            XCTAssertTrue(r.during == nil, "there was no wait")
            XCTAssertEqual(answer, .stale)
            await has(r, "e.value+p.value+LOG.join(' ')+SUB", "0")
        }
    }

    /// A page that hangs: what got no answer in time is not typed when it wakes up.
    func testALateTextIsNotTyped() async throws {
        let r = try await rig(), mark = await mark(r, "i")
        _ = await js(r.view, "(setTimeout(()=>{const t=Date.now();while(Date.now()-t<5000);document.title='awake'},0),1)")
        try? await Task.sleep(for: .milliseconds(300))
        let answer = await WebDeviceScript.type(Self.secret, mark: mark, in: r.view)
        XCTAssertEqual(answer, .failure(.unresponsive))
        await has(r, "document.title", "awake")
        await has(r, "i.value", "")
    }

    // MARK: what stops it

    func testAnotherDocumentIsStale() async throws {
        let r = try await rig(), mark = await mark(r, "i"), document = r.input.documents, place = await at(r, "i")
        _ = await js(r.view, "(location.href='/two',1)")
        let two = await titled(r.blocks, r.id, "two")
        XCTAssertTrue(two)
        let came = await until { r.input.documents != document }
        XCTAssertTrue(came)
        r.commands.giveBack(r.id)
        for what in [WebDeviceAct.What.tap(place), .scroll(place, right: 0, down: 10), .text("x", mark: mark), .key(.enter, mark: mark)] {
            let answer = await r.act(what, document: document)
            XCTAssertEqual(answer, .stale)
        }
        let unknown = await r.commands.act(WebDeviceAct(number: 1, what: .tap(place)), on: r.id, device: "n-phone", document: nil, saw: nil, fits: { true })
        XCTAssertEqual(unknown, .stale)
        let typed = await r.act(.text("x", mark: mark))
        XCTAssertEqual(typed, .stale, "the mark is of the page before")
        XCTAssertEqual(r.taking?.isOn, false)
        await has(r, "i.value", "")
    }

    /// The caller's check is asked again right before the press.
    func testTheCheckIsAskedAgainBeforeTheEvent() async throws {
        let r = try await rig(), mark = await mark(r, "i"), place = await at(r, "b")
        for what in [WebDeviceAct.What.tap(place), .text("x", mark: mark), .key(.enter, mark: mark)] {
            r.leaves()
            _ = await js(r.view, "(LOG=[],1)")
            r.fits = { true }
            r.during = { r.fits = { false } }   // the switch, while the page is being told of its focus
            let answer = await r.act(what)
            XCTAssertEqual(answer, .ended)
            r.during = nil
            await has(r, "LOG.join(' ')+i.value+CLICKS+SUB", "00")
        }
        r.fits = { false }
        let scroll = await r.act(.scroll(place, right: 0, down: 10)), give = await r.act(.give)
        XCTAssertEqual([scroll, give], [.ended, .ended])
    }

    func testTheMacComesFirst() async throws {
        let r = try await rig(), place = await at(r, "b"), mark = await mark(r, "i")
        r.input.personDid()
        r.later += .seconds(1)
        for what in [WebDeviceAct.What.tap(place), .scroll(place, right: 0, down: 10), .text("x", mark: mark), .key(.enter, mark: mark), .give] {
            let answer = await r.act(what)
            XCTAssertEqual(answer, .inUse)
        }
        await has(r, "CLICKS+i.value+scrollY", "00")
        r.later += .seconds(60)
        // And while a press of the iPhone is on its way.
        r.commands.giveBack(r.id)
        r.during = { if r.input.pressed { r.input.personDid() } }
        let cut = await r.act(.tap(place))
        r.during = nil
        XCTAssertEqual(cut, .inUse)
        XCTAssertFalse(r.input.pressed, "the button is up again, beside the page")
        XCTAssertEqual(r.taking?.isOn, true, "#3681: the button was down")
        await has(r, "CLICKS", "0")
        r.later += .seconds(60)
        r.commands.giveBack(r.id)
        r.during = { if r.input.pressed { r.fits = { false } } }
        let ended = await r.act(.tap(place))
        r.during = nil
        r.fits = { true }
        XCTAssertEqual(ended, .ended)
        XCTAssertFalse(r.input.pressed)
        XCTAssertEqual(r.taking?.isOn, true)
        await has(r, "CLICKS", "0")
        r.later += .seconds(60)
        let after = await r.act(.tap(place))
        XCTAssertEqual(after, .done(field: WebDeviceField.none, taken: true))
        await has(r, "CLICKS", "1")
    }

    // MARK: who has the page

    func testAnAgentIsRefusedUntilThePageIsGivenBack() async throws {
        let r = try await rig(), snapshot = try await r.send("web.snapshot"), ref = Self.ref("Greet", in: snapshot)
        _ = await mark(r, "i")
        for command in ["web.click", "web.snapshot"] {
            let busy = try await r.send(command, command == "web.click" ? ["ref": ref] : [:])
            XCTAssertEqual(busy.code, "busy", command)
        }
        let direct = await r.input.click(at: await at(r, "b"))
        XCTAssertEqual(direct, .busy, "the agent's entrance stays shut")
        let wait = Task { try await r.send("web.wait", ["given": true]) }
        let waits = await until { r.commands.owners[r.id]?.running?.isWait == true }
        XCTAssertTrue(waits)
        let given = await r.act(.give)
        XCTAssertEqual(given, .done(field: nil, taken: false))
        let told = try await wait.value
        guard case .object(let o)? = told.result else { return XCTFail("\(told)") }
        XCTAssertEqual(o["met"], .bool(true))
        let again = Self.ref("Greet", in: try await r.send("web.snapshot")), click = try await r.send("web.click", ["ref": again])
        XCTAssertNil(click.error, "\(click)")
        await has(r, "CLICKS", "1")
    }

    /// It gives back only what it was told of.
    func testWhatWasUsedAtTheMacSinceIsNotGivenBack() async throws {
        let r = try await rig()
        let nothing = await r.act(.give)
        XCTAssertEqual(nothing, .stale, "nobody has it")
        _ = await mark(r, "i")
        r.input.takesOver()
        let old = await r.act(.give)
        XCTAssertEqual(old, .stale)
        XCTAssertEqual(r.taking?.isOn, true)
        _ = await mark(r, "i")
        let other = await r.commands.act(WebDeviceAct(number: 1, what: .give), on: r.id, device: "n-other", document: nil, saw: nil, fits: { true })
        XCTAssertEqual(other, .stale, "another iPhone was told nothing")
        let now = await r.act(.give)
        XCTAssertEqual(now, .done(field: nil, taken: false))
    }

    /// A press at the Mac while a tap still runs: the page is that person's, and the iPhone does not give it away.
    func testWhatIsTakenAtTheMacDuringAnActIsNotGivenBack() async throws {
        let r = try await rig(), place = await at(r, "b")
        r.during = {
            guard r.input.running, r.input.phoneActs else { return }
            r.during = nil
            r.input.takesOver()
        }
        let tap = await r.act(.tap(place))
        XCTAssertTrue(r.during == nil, "there was no wait")
        XCTAssertEqual(tap, .done(field: WebDeviceField.none, taken: true))
        let given = await r.act(.give)
        XCTAssertEqual(given, .stale)
        XCTAssertEqual(r.taking?.isOn, true)
    }

    /// A command of an agent that runs ends at its next step. The tap was for the page before it (#3672), so the next one is pressed.
    func testATapEndsWhatAnAgentDoes() async throws {
        let r = try await rig(), ref = Self.ref("Notes", in: try await r.send("web.snapshot")), place = await at(r, "b"), answer = WebBox<WebDeviceActed?>(nil)
        r.during = {
            guard r.input.running, !r.input.phoneActs, answer.value == nil, await self.js(r.view, "ta.value.length") != "0" else { return }
            r.during = nil
            Task { answer.value = await r.act(.tap(place)) }
            _ = await self.until { r.taking?.isOn == true }
        }
        let typed = try await r.send("web.type", ["ref": ref, "text": "abcdefgh", "keys": true])
        guard case .object(let o)? = typed.result else { return XCTFail("\(typed)") }
        XCTAssertEqual(o["interrupted"], .bool(true), "\(typed)")
        let came = await until { answer.value != nil }
        XCTAssertTrue(came)
        XCTAssertEqual(answer.value, .older(taken: true))
        await has(r, "CLICKS", "0")
        let next = await r.act(.tap(place))
        XCTAssertEqual(next, .done(field: WebDeviceField.none, taken: true))
        await has(r, "CLICKS", "1")
    }

    // MARK: scroll

    /// Trial 9: in the holder, where nobody sees the page.
    func testAScrollMovesThePageInTheHolderAndTakesNothing() async throws {
        let r = try await rig(), holder = WebHolderWindow()
        holder.take(r.view, size: r.view.frame.size, from: r.window)
        let answer = await r.act(.scroll(CGPoint(x: 600, y: 300), right: 0, down: 120))
        XCTAssertEqual(answer, .done(field: nil, taken: false))
        await has(r, "WHEELS > 0", "true")
        await has(r, "scrollY > 0", "true")
        XCTAssertEqual(r.taking?.count, 0)
        XCTAssertTrue(r.input.isBusy, "for an agent as a scroll at the Mac, for 3 s")
        XCTAssertFalse(r.input.isUsedHere)
        let up = await r.act(.scroll(CGPoint(x: 600, y: 300), right: 0, down: -5000))
        XCTAssertEqual(up, .done(field: nil, taken: false))
        await has(r, "scrollY", "0")
        r.later += .seconds(4)
        XCTAssertFalse(r.input.isBusy)
        for (right, down) in [(0, 10_001), (Double.nan, 0), (0, -Double.infinity)] {
            let no = await r.act(.scroll(CGPoint(x: 5, y: 5), right: right, down: down))
            XCTAssertEqual(no, .outside)
        }
        r.view.removeFromSuperview()
    }

    // MARK: secrets

    /// Condition 21.
    func testTheTextIsInNothingThatIsWrittenOrTold() async throws {
        let r = try await rig(), lines = WebBox<[String]>([]), note = r.blocks.note
        r.blocks.note = { line, page in lines.value.append("\(line) \(page ?? "")"); note(line, page) }
        let before = try await r.send("web.snapshot"), mark = await mark(r, "p")
        XCTAssertNil(before.error)
        let typed = await r.act(.text(Self.secret, mark: mark))
        XCTAssertEqual(typed, .done(field: nil, taken: true))
        await has(r, "p.value", Self.secret)
        let gone = await r.act(.text(Self.secret, mark: mark + 1))
        let list = try await r.send("web.list"), given = await r.act(.give)
        XCTAssertEqual(given, .done(field: nil, taken: false))
        let after = try await r.send("web.snapshot"), console = try await r.send("web.console"), click = try await r.send("web.click", ["ref": Self.ref("Greet", in: after)])
        XCTAssertNil(click.error, "\(click)")
        let act = WebDeviceAct(number: 1, what: .text(Self.secret, mark: 7))
        var dumped = ""
        dump(act, to: &dumped)
        dump(act.what, to: &dumped)
        for text in ["\(typed) \(gone)", "\(list)", "\(after)", "\(console)", "\(click)", "\(act)", "\(act.what)", String(reflecting: act), String(reflecting: act.what), dumped] + lines.value {
            XCTAssertFalse(text.contains(Self.secret), text)
        }
        XCTAssertTrue("\(act)".contains("\(Self.secret.utf8.count)"))
    }

    private static func ref(_ name: String, in reply: ControlReply, line: UInt = #line) -> String {
        if case .object(let o)? = reply.result, case .array(let all)? = o["nodes"] {
            for case .object(let node) in all where node["label"] == .string(name) {
                if case .string(let ref)? = node["ref"] { return ref }
            }
        }
        XCTFail("no node \(name) in \(reply)", line: line)
        return "none"
    }
}
