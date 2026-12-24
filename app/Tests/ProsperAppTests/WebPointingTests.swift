import AppKit
import ProsperControl
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class PointingHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

/// Never ordered in; `seen`: it says that it is on screen.
@MainActor private final class PointingWindow: NSWindow {
    var seen = false
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isVisible: Bool { seen }
    override var occlusionState: NSWindow.OcclusionState { seen ? .visible : [] }
}

@MainActor private final class PointingRig {
    let blocks: WebBlocks, host = PointingHost(), commands: WebBlockCommands, registry: ControlRegistry, server: WebTestServer
    let window = PointingWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    var id = "w-none", buttons = 0

    init(blocks: WebBlocks, server: WebTestServer) {
        (self.blocks, self.server) = (blocks, server)
        commands = WebBlockCommands(blocks: blocks, host: host)
        var r = ControlRegistry()
        commands.register(into: &r)
        registry = r
        window.isReleasedWhenClosed = false
    }

    func view() throws -> WebBlockView { try XCTUnwrap(blocks.view(for: id) as? WebBlockView) }

    /// No event monitor is installed and the mouse is not read.
    func show() throws {
        let view = try view(), input = view.input
        window.contentView?.addSubview(view)
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { [weak self] in self?.buttons ?? 0 }
    }

    func send(_ command: String, _ args: [String: Any] = [:], from: String = "api") async throws -> ControlReply {
        await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args.merging(["block": id]) { a, _ in a }, "from": from] as [String: Any]))
    }

    func point(_ ref: String, _ note: String = "Press this", from: String = "api") async throws -> ControlReply {
        try await send("web.point", ["ref": ref, "note": note], from: from)
    }

    var pointing: WebPointing? { commands.pointing(of: id) }
    func place() async -> CGRect? { await commands.pointingPlace(of: id) }

    /// Runs between the two looks of a command, once.
    func between(_ act: @escaping @MainActor () async -> Void) throws {
        let view = try view(), reader = try XCTUnwrap(commands.owners[id]).reader(of: view)
        reader.pause = { [weak reader] in
            reader?.pause = { try? await Task.sleep(for: .milliseconds(50)) }
            await act()
        }
    }

    func mouse(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: try view().convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    /// A button of the person that the page itself never gets.
    func takes() throws { try view().input.noted(mouse(.otherMouseDown, NSPoint(x: 5, y: 5))) }
}

private extension ControlReply {
    subscript(_ key: String) -> ControlJSON? { if case .object(let o)? = result { o[key] } else { nil } }
    func ref(_ name: String, line: UInt = #line) -> String {
        guard case .array(let all)? = self["nodes"] else { XCTFail("no nodes in \(self)", line: line); return "none" }
        for case .object(let node) in all where node["label"] == .string(name) {
            if case .string(let ref)? = node["ref"] { return ref }
        }
        XCTFail("no node \(name) in \(self)", line: line)
        return "none"
    }
}

/// #2840: web.point and what the host gets of it.
@MainActor final class WebPointingTests: WebBlockTestCase {
    private static let page = """
    <!doctype html><meta charset=utf-8><title>shop</title>
    <style>body{margin:8px}p,button,select{display:block;margin:6px 0;width:300px;height:30px;font:20px Helvetica}iframe{display:block;width:300px;height:80px}
    #cover{display:none;position:fixed;inset:0;background:#fff}</style>
    <p id=p>Some words that can be selected</p><button id=b aria-label=Approve>x</button><select id=s aria-label=Size><option>1</select>
    <iframe id=f src=/inner></iframe><div style="height:3000px"></div><button id=low aria-label=Low>x</button><div style="height:3000px"></div><div id=cover>Wait</div>
    <script>
    var LOG=[];
    new MutationObserver(all=>all.forEach(m=>LOG.push('changed '+m.type))).observe(document,{subtree:true,childList:true,attributes:true,characterData:true});
    for(const t of ['focus','blur','focusin','focusout','scroll','wheel','mouseover','mousemove','mousedown','mouseup','click','pointerover','pointermove','pointerdown','keydown','keyup','input','resize'])
      window.addEventListener(t,()=>LOG.push(t),true);
    document.addEventListener('selectionchange',()=>LOG.push('selection'),true);
    </script>
    """

    private func opened(persons: Bool = false, line: UInt = #line) async throws -> PointingRig {
        let setting = EngineSettings.Key.agentControlEnabled
        EngineHost.current.defaults.removeObject(forKey: setting)
        let site = WebTestSite(), local = try server(site), proxy = try server(site), r = PointingRig(blocks: blocks(proxy.proxy), server: local)
        site.page("/page", Self.page)
        site.page("/inner", "<!doctype html><button aria-label=Inner style='width:100px;height:30px'>x</button>")
        site.page("/two", "<!doctype html><title>two</title><button aria-label=Second>x</button>")
        addTeardownBlock { @MainActor in
            r.window.seen = false
            r.blocks.closeAll()
            EngineHost.current.defaults.removeObject(forKey: setting)
        }
        let url = local.url("/page")
        if persons {
            guard case .loaded(let id) = await r.commands.openForPerson(beside: "api", address: url) else { XCTFail("not loaded", line: line); return r }
            r.id = id
            r.commands.setShared(true, for: id)
        } else {
            let reply = await r.registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": ["url": url], "from": "api"] as [String: Any]))
            guard reply["state"] == .string("loaded"), case .string(let id)? = reply["block"] else { XCTFail("\(reply)", line: line); return r }
            r.id = id
        }
        try r.show()
        return r
    }

    private func assertDone(_ reply: ControlReply, line: UInt = #line) { XCTAssertEqual(reply["done"], .bool(true), "\(reply)", line: line) }

    /// `place` is where the page says that `element` is.
    private func assertAt(_ r: PointingRig, _ element: String, _ note: String = "", line: UInt = #line) async throws {
        let place = await r.place()
        let text = await js(try r.view(), "(b=>[b.left,b.top,b.width,b.height].join(' '))(document.getElementById('\(element)').getBoundingClientRect())")
        let want = text.split(separator: " ").compactMap { Double($0) }
        guard let place else { return XCTFail("\(note): no place, the page says \(text)", line: line) }
        let got = [place.minX, place.minY, place.width, place.height].map { Double($0) }
        XCTAssertTrue(want.count == 4 && zip(want, got).allSatisfy { abs($0 - $1) < 1 }, "\(note): \(got), the page says \(text)", line: line)
    }

    // MARK: the command

    func testItAnswersAndThePageNoticesNothing() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot"), first = r.window.firstResponder
        XCTAssertTrue(r.pointing == nil)
        let none = await r.place()
        XCTAssertTrue(none == nil)
        let active = await js(view, "document.hasFocus()+' '+document.activeElement.localName")
        _ = await js(view, "LOG=[]")
        let reply = try await r.point(seen.ref("Approve"))
        XCTAssertEqual(reply.result, .object(["done": .bool(true), "shown": .bool(false)]), "\(reply)")
        XCTAssertEqual(r.pointing?.note, "Press this")
        try await assertAt(r, "b")
        try await Task.sleep(for: .milliseconds(200))
        let log = await js(view, "LOG.join(' ')"), after = await js(view, "document.hasFocus()+' '+document.activeElement.localName")
        XCTAssertEqual(log, "")
        XCTAssertEqual(after, active)
        XCTAssertTrue(r.window.firstResponder === first)
        _ = await js(view, "b.setAttribute('x',1),scrollTo(0,20)")
        let works = await until(.seconds(5)) { await self.js(view, "LOG.includes('changed attributes')&&LOG.includes('scroll')") == "true" }
        XCTAssertTrue(works, "the page can notice something")

        r.window.seen = true
        let shown = try await r.point(seen.ref("Approve"))
        XCTAssertEqual(shown["shown"], .bool(true), "\(shown)")
        view.isHidden = true
        let hidden = try await r.point(seen.ref("Approve"))
        XCTAssertEqual([hidden["done"], hidden["shown"]], [.bool(true), .bool(false)], "\(hidden)")
        XCTAssertTrue(view.isHidden, "nothing brings the page to the front")
        r.window.seen = false
    }

    func testTheNoteIsOneCleanLineAndNeverCut() async throws {
        let r = try await opened(), seen = try await r.send("web.snapshot"), ref = seen.ref("Approve")
        let most = String(repeating: "é", count: 200)
        for (raw, code) in [("", "invalid"), (" \n\t\u{200B}\u{202E}\u{7} ", "invalid"), (most + "x", "too_large")] {
            let reply = try await r.point(ref, raw)
            XCTAssertEqual(reply.code, code, "\(reply)")
            XCTAssertTrue(r.pointing == nil)
        }
        let missing = try await r.send("web.point", ["ref": ref])
        XCTAssertFalse(missing.ok, "\(missing)")
        for (raw, want) in [("  Press\u{202E} this\r\nbutton\u{7}\tto\u{2028}approve <b>it</b> ", "Press this button to approve <b>it</b>"), (most, most), (most + "\u{200B}\n", most)] {
            assertDone(try await r.point(ref, raw))
            XCTAssertEqual(r.pointing?.note, want)
        }
    }

    /// Whatever stops a click stops this, in the same words; what a click refuses because it would open something does not.
    func testItIsRefusedAsAClickIs() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot"), approve = seen.ref("Approve")
        func same(_ ref: String, _ code: String, _ words: String, from: String = "api", line: UInt = #line) async throws {
            let click = try await r.send("web.click", ["ref": ref], from: from), point = try await r.point(ref, from: from)
            XCTAssertEqual(point, click, words, line: line)
            XCTAssertEqual(point.code, code, "\(point)", line: line)
            XCTAssertTrue(point.error?.contains(words) == true, "\(words): \(point)", line: line)
            XCTAssertTrue(r.pointing == nil, words, line: line)
        }
        try await same("s999999999:e1", "conflict", "not from one of the last two snapshots")
        try await same(approve, "gone", "no such web block", from: "api-qa")
        _ = await js(view, "cover.style.display='block'")
        try await same(approve, "conflict", "covered by")
        _ = await js(view, "(cover.style.display='',b.style.display='none')")
        try await same(approve, "conflict", "not visible")
        _ = await js(view, "(b.style.display='',f.style.transform='rotate(9deg)')")
        try await same(seen.ref("Inner"), "conflict", "turned")
        _ = await js(view, "f.style.transform=''")
        let reader = try XCTUnwrap(r.commands.owners[r.id]).reader(of: view)
        reader.pause = { _ = await self.js(view, "b.style.marginLeft=(b.offsetLeft+9)+'px'") }
        try await same(approve, "conflict", "keeps moving")
        reader.pause = {}
        _ = await js(view, "b.style.marginLeft=''")
        for name in ["Size", "Inner"] {
            assertDone(try await r.point(seen.ref(name)))
            r.commands.endPointing(r.id)
        }
        try r.takes()
        try await same(approve, "busy", "the person has the page")
        r.commands.giveBack(r.id)
        try await same(approve, "conflict", "not from one of the last two snapshots")
        let new = try await r.send("web.snapshot")
        _ = await js(view, "b.replaceWith(b.cloneNode(true))")
        try await same(new.ref("Approve"), "conflict", "replaced")
        view.removeFromSuperview()
        try await same(new.ref("Low"), "unavailable", "in no window")
    }

    /// A selection takes nothing over, but for 3 s the page is the person's.
    func testBusyWhileThePersonUsesThePage() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot"), top = NSPoint(x: 20, y: 30)
        r.buttons = 1
        view.mouseDown(with: try r.mouse(.leftMouseDown, top))
        for x in [60.0, 120, 160] { view.mouseDragged(with: try r.mouse(.leftMouseDragged, NSPoint(x: x, y: 30))) }
        r.buttons = 0
        view.mouseUp(with: try r.mouse(.leftMouseUp, NSPoint(x: 160, y: 30)))
        let free = await until(.seconds(2)) { r.commands.owners[r.id]?.taking.isOn == false }
        XCTAssertTrue(free)
        let reply = try await r.point(seen.ref("Approve"))
        XCTAssertEqual(reply.code, "busy", "\(reply)")
        XCTAssertTrue(reply.error?.contains("the person uses the page") == true, "\(reply)")
        XCTAssertTrue(r.pointing == nil)
    }

    func testTheNextTakesThePlaceAndTheNumberTellsThemApart() async throws {
        let r = try await opened(), seen = try await r.send("web.snapshot")
        assertDone(try await r.point(seen.ref("Approve"), "one"))
        let one = try XCTUnwrap(r.pointing)
        let bad = try await r.point("s999999999:e1", "no")
        XCTAssertEqual(bad.code, "conflict")
        XCTAssertEqual(r.pointing, one, "a refused one changes nothing")
        assertDone(try await r.point(seen.ref("Size"), "two"))
        let two = try XCTUnwrap(r.pointing)
        XCTAssertEqual(two.note, "two")
        XCTAssertNotEqual(two.number, one.number)
        try await assertAt(r, "s")
        r.commands.endPointing(r.id, one.number)
        XCTAssertEqual(r.pointing, two, "a late click on the first")
        r.commands.endPointing(r.id, two.number)
        XCTAssertTrue(r.pointing == nil)
        let gone = await r.place()
        XCTAssertTrue(gone == nil)
        r.commands.endPointing(r.id, two.number)
        assertDone(try await r.point(seen.ref("Size"), "two"))
        XCTAssertNotEqual(r.pointing?.number, two.number, "the same words again are a new one")
        r.commands.endPointing(r.id)
        XCTAssertTrue(r.pointing == nil)
        r.commands.endPointing("w-000000")
    }

    // MARK: where it is

    func testThePlaceFollowsTheElementAndNothingScrolls() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
        assertDone(try await r.point(seen.ref("Low")))
        let scrolled = await js(view, "scrollY>1000")
        XCTAssertEqual(scrolled, "true")
        try await assertAt(r, "low", "scrolled into view")
        _ = await js(view, "low.style.marginLeft='90px'")
        try await assertAt(r, "low", "moved")
        async let a = r.place(), b = r.place(), c = r.place()
        let all = await [a, b, c]
        XCTAssertTrue(all.allSatisfy { $0 != nil && $0 == all.first }, "\(all)")
        _ = await js(view, "scrollBy(0,low.getBoundingClientRect().top+10)")
        let part = await r.place()
        XCTAssertEqual(part?.minY ?? -1, 0, accuracy: 0.01, "cut to the view")
        XCTAssertEqual(part?.height ?? 0, 20, accuracy: 1)
        for (hides, shows) in [("scrollTo(0,0)", "low.scrollIntoView()"), ("cover.style.display='block'", "cover.style.display=''"), ("low.style.visibility='hidden'", "low.style.visibility=''")] {
            _ = await js(view, hides)
            let at = await js(view, "scrollY"), place = await r.place(), still = await js(view, "scrollY")
            XCTAssertTrue(place == nil, "\(hides): \(String(describing: place))")
            XCTAssertEqual(still, at, "nothing scrolls")
            XCTAssertTrue(r.pointing != nil, hides)
            _ = await js(view, shows)
            let back = await r.place()
            XCTAssertTrue(back != nil, shows)
        }
        _ = await js(view, "low.remove()")
        XCTAssertTrue(r.pointing != nil, "nobody has looked yet")
        let gone = await r.place()
        XCTAssertTrue(gone == nil)
        XCTAssertTrue(r.pointing == nil, "it was removed from the page")
    }

    func testAPageThatHangsGivesNoPlaceAndKeepsIt() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
        assertDone(try await r.point(seen.ref("Approve")))
        _ = await js(view, "setTimeout(()=>{const end=Date.now()+3000;while(Date.now()<end);},0)")
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now, place = await r.place(), took = ContinuousClock.now - start
        XCTAssertTrue(place == nil)
        XCTAssertLessThan(took, .seconds(2))
        XCTAssertTrue(r.pointing != nil)
        try await assertLater(r)
    }

    private func assertLater(_ r: PointingRig) async throws {
        let back = await until(.seconds(8)) { await r.place() != nil }
        XCTAssertTrue(back, "the page answers again")
    }

    // MARK: how long it stays

    /// The person is meant to press it. No ref of the agent is good after that, the number of the pointing no more than another.
    func testItStaysWhenThePersonTakesThePageAndOutlivesSnapshotsAndPicks() async throws {
        let r = try await opened(), seen = try await r.send("web.snapshot"), ref = seen.ref("Approve")
        assertDone(try await r.point(ref))
        let told = try XCTUnwrap(r.pointing)
        for _ in 0..<6 {
            _ = try await r.send("web.snapshot")
            guard case .picked(let pick) = await r.commands.pick(at: CGPoint(x: 40, y: 30), of: r.id) else { return XCTFail("no pick") }
            r.commands.offer(pick)
        }
        try await assertAt(r, "b", "after 6 snapshots and picks")
        try r.takes()
        XCTAssertEqual(r.pointing, told)
        try await assertAt(r, "b", "taken")
        r.commands.giveBack(r.id)
        XCTAssertEqual(r.pointing, told)
        try await assertAt(r, "b", "given back")
        for old in [ref, "s\(told.number):e1"] {
            for command in ["web.click", "web.point"] {
                let reply = try await r.send(command, command == "web.click" ? ["ref": old] : ["ref": old, "note": "x"])
                XCTAssertEqual(reply.code, "conflict", "\(command) \(old) \(reply)")
                XCTAssertTrue(reply.error?.contains("not from one of the last two snapshots") == true, "\(command) \(old) \(reply)")
            }
        }
        XCTAssertEqual(r.pointing, told)
    }

    func testWhatEndsIt() async throws {
        let ends: [(String, @MainActor (PointingRig) async throws -> Void)] = [
            ("another document", { r in _ = await r.commands.go(r.id, to: r.server.url("/two")) }),
            ("the same page again", { r in _ = await r.commands.go(r.id, to: r.server.url("/page?again=1")) }),
            ("the process", { r in try r.view().guardian.webViewWebContentProcessDidTerminate(try r.view()) }),
            ("the block", { r in r.blocks.close(r.id) }),
            ("the switch", { r in r.blocks.closeAll() }),
            ("the sharing", { r in r.commands.setShared(false, for: r.id) }),
        ]
        for (name, end) in ends {
            let r = try await opened(persons: true), seen = try await r.send("web.snapshot")
            assertDone(try await r.point(seen.ref("Approve")))
            _ = await js(try r.view(), "history.pushState(0,'','/page?x=1#y')")
            XCTAssertTrue(r.pointing != nil, "the same document under another address")
            try await end(r)
            XCTAssertTrue(r.pointing == nil, name)
            let place = await r.place()
            XCTAssertTrue(place == nil, name)
            r.commands.setShared(true, for: r.id)
            XCTAssertTrue(r.pointing == nil, name)
        }
    }

    // MARK: what comes in between

    func testWhatHappensWhileTheElementIsLocated() async throws {
        let cases: [(String, String, @MainActor (PointingRig) async -> Void)] = [
            ("sharing stops", "gone", { r in r.commands.setShared(false, for: r.id) }),
            ("the block closes", "gone", { r in r.blocks.close(r.id) }),
            ("the page crashes", "gone", { r in if let v = try? r.view() { v.guardian.webViewWebContentProcessDidTerminate(v) } }),
            ("the person takes it", "busy", { r in try? r.takes() }),
            ("taken and given back", "conflict", { r in try? r.takes(); r.commands.giveBack(r.id) }),
            ("the pane goes away", "unavailable", { r in try? r.view().removeFromSuperview() }),
            // WebKit tells of a commit between the answer of the page and the end of the command.
            ("another document", "gone", { r in try? r.view().input.documentChanged() }),
        ]
        for (name, code, act) in cases {
            let r = try await opened(persons: true), seen = try await r.send("web.snapshot")
            try r.between { await act(r) }
            let reply = try await r.point(seen.ref("Approve"))
            XCTAssertEqual(reply.code, code, "\(name) \(reply)")
            XCTAssertTrue(r.pointing == nil, name)
        }
    }

    func testASecondPointDuringTheFirstIsBusy() async throws {
        let r = try await opened(), seen = try await r.send("web.snapshot"), approve = seen.ref("Approve"), size = seen.ref("Size")
        var second: ControlReply?
        try r.between { second = try? await r.point(size, "two") }
        assertDone(try await r.point(approve, "one"))
        XCTAssertEqual(second?.code, "busy", "\(String(describing: second))")
        XCTAssertEqual(r.pointing?.note, "one")
        try await assertAt(r, "b")
    }

    /// The question is on its way to a page that is busy for half a second.
    func testWhatHappensWhileThePlaceIsAsked() async throws {
        let cases: [(String, Bool, @MainActor (PointingRig) async -> Void)] = [
            ("the page crashes", false, { r in if let v = try? r.view() { v.guardian.webViewWebContentProcessDidTerminate(v) } }),
            ("the block closes", false, { r in r.blocks.close(r.id) }),
            ("sharing stops", false, { r in r.commands.setShared(false, for: r.id) }),
            ("the person dismisses it", false, { r in r.commands.endPointing(r.id) }),
            ("the person takes the page", true, { r in try? r.takes() }),
        ]
        for (name, stays, act) in cases {
            let r = try await opened(persons: true), seen = try await r.send("web.snapshot")
            assertDone(try await r.point(seen.ref("Approve")))
            _ = await js(try r.view(), "setTimeout(()=>{const end=Date.now()+500;while(Date.now()<end);},0)")
            let asked = Task { @MainActor in await r.place() }
            try await Task.sleep(for: .milliseconds(50))
            await act(r)
            let place = await asked.value
            XCTAssertEqual(place != nil, stays, name)
            XCTAssertEqual(r.pointing != nil, stays, name)
        }
    }

    /// The answer of an element that is gone comes when the next one is there already: that one stays.
    func testALateAnswerDoesNotEndTheNextOne() async throws {
        let r = try await opened(), view = try r.view(), seen = try await r.send("web.snapshot")
        assertDone(try await r.point(seen.ref("Size"), "one"))
        let owner = try XCTUnwrap(r.commands.owners[r.id]), one = try XCTUnwrap(owner.pointed)
        _ = await js(view, "(s.remove(),setTimeout(()=>{const end=Date.now()+400;while(Date.now()<end);},0))")
        let asked = Task { @MainActor in await r.place() }
        try await Task.sleep(for: .milliseconds(50))
        let two = WebPointing(note: "two", number: one.told.number + 1_000_000)
        owner.pointed = WebPointed(told: two, reader: one.reader, input: one.input, documents: one.documents)
        let place = await asked.value
        XCTAssertTrue(place == nil)
        XCTAssertEqual(r.pointing, two)
    }
}
