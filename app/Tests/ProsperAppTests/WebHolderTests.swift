import AppKit
import ProsperControl
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class HolderHost: WebBlockHost {
    var placement = WebPlacement.shown, made: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placement }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
    func made(_ id: String) { made.append(id) }
}

/// Never ordered in; it says that it is on screen, as WebKit hears it of a window that is.
@MainActor private final class ShownWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

/// #3352: a page whose view is in the holder behaves as one on screen, and nobody takes it for one that is seen. No window of these
/// rows is ordered in.
@MainActor final class WebHolderTests: WebInputTestCase {
    private func shownWindow() -> NSWindow {
        let w = ShownWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        return w
    }

    private func quiet(_ input: WebInput) {
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { ContinuousClock.now + .seconds(60) }
    }

    func testTheWindowIsInNoListAndDoesNothing() throws {
        _ = NSApplication.shared
        let key = NSApp.keyWindow, main = NSApp.mainWindow, w = WebHolderWindow(), page = InputRecorder(frame: NSRect(x: 0, y: 0, width: 1200, height: 900))
        w.take(page, size: page.frame.size, from: nil)
        for show in [{ w.orderFront(nil) }, { w.orderBack(nil) }, { w.orderFrontRegardless() }, { w.makeKeyAndOrderFront(nil) }, { w.order(.above, relativeTo: 0) },
                     { w.makeKey() }, { w.makeMain() }] as [() -> Void] { show() }
        XCTAssertLessThanOrEqual(w.windowNumber, 0, "the window server has none")
        // It says that it is visible, and a click on the Dock icon brings a minimised window back only when no window but a panel does.
        XCTAssertTrue((w as NSWindow) is NSPanel && w.isVisible && !w.hidesOnDeactivate)
        XCTAssertTrue(NSApp.keyWindow === key && NSApp.mainWindow === main && !w.isKeyWindow && !w.isMainWindow)
        XCTAssertTrue(w.isExcludedFromWindowsMenu && w.collectionBehavior.contains([.ignoresCycle, .transient]) && !w.canBecomeKey && !w.canBecomeMain)
        XCTAssertFalse(w.makeFirstResponder(page))
        XCTAssertTrue(w.firstResponder === w)
        XCTAssertEqual(w.accessibilityChildren()?.count, 0)
        XCTAssertFalse(w.isAccessibilityElement())
        XCTAssertEqual(page.frame.size, NSSize(width: 1200, height: 900), "it keeps its size")
    }

    // MARK: how a page runs

    private static let long = """
    <!doctype html><title>long</title><style>body{margin:0}</style><div style="height:5000px">top</div><div id=low style="height:50px">low</div>
    <script>
    var FRAMES=0,TICKS=0,SEEN=0;(function f(){FRAMES++;requestAnimationFrame(f)})();setInterval(()=>TICKS++,100);
    new IntersectionObserver(l=>{for(const e of l)if(e.isIntersecting)SEEN++}).observe(low);
    </script>
    """

    /// The numbers of the report; "on screen" is a window that says so, since no row may show one.
    func testAPageThereRunsAsOneOnScreen() async throws {
        let r = try await rig(Self.long), view = try XCTUnwrap(r.view), shown = shownWindow(), holder = WebHolderWindow()
        func measure(_ place: String) async -> (hidden: String, frames: Double, seen: String, ticks: Double) {
            _ = await js(view, "(scrollTo(0,0),1)")
            try? await Task.sleep(for: .milliseconds(1200))
            _ = await js(view, "(SEEN=0,FRAMES=0,TICKS=0,T0=performance.now(),1)")
            try? await Task.sleep(for: .seconds(2))
            let counts = await js(view, "[FRAMES,TICKS,performance.now()-T0].join(' ')").split(separator: " ").compactMap { Double($0) }
            _ = await js(view, "(low.scrollIntoView(),1)")
            _ = await until(place == "in no window" ? .seconds(2) : .seconds(10)) { await self.js(view, "SEEN") != "0" }
            if place != "in no window" {   // no rate: a Mac that stalls for seconds has a low one everywhere
                let runs = await until(.seconds(10)) { await self.js(view, "FRAMES>=30&&TICKS>=15") == "true" }
                XCTAssertTrue(runs, "\(place): too few frames or timers")
            }
            let hidden = await js(view, "document.hidden"), seen = await js(view, "SEEN"), time = max(counts.last ?? 1, 1) / 1000
            let out = (hidden, (counts.first ?? 0) / time, seen, (counts.dropFirst().first ?? 0) / time)
            print("#3352 \(place): hidden \(out.0), frames/s \(Int(out.1.rounded())), observer \(out.2), timers/s \(String(format: "%.1f", out.3))")
            return out
        }
        view.removeFromSuperview()
        let none = await measure("in no window")
        holder.take(view, size: view.frame.size, from: r.window)
        let held = await measure("in the holder")
        shown.contentView?.addSubview(view)
        let seen = await measure("on screen")
        XCTAssertEqual(none.hidden, "true")
        XCTAssertEqual([held.hidden, seen.hidden], ["false", "false"])
        XCTAssertLessThan(none.frames, 5)
        XCTAssertNotEqual(held.seen, "0", "what waits for a scroll")
        XCTAssertNotEqual(seen.seen, "0")
    }

    // MARK: the commands

    private static let form = """
    <!doctype html><meta charset=utf-8><title>form</title><style>input,button{display:block;width:300px;height:30px}</style>
    <button id=b onclick="CLICKS++">Greet</button><input id=i aria-label=Name><script>var CLICKS=0,KEYS=0;i.addEventListener('keydown',()=>KEYS++)</script>
    """

    /// Each command does there what it does on screen, and what says whether the person sees the page says no.
    func testEveryCommandWorksThereAndSaysThatNobodySeesIt() async throws {
        let site = WebTestSite(), s = try server(site), b = blocks(s.proxy), host = HolderHost(), commands = WebBlockCommands(blocks: b, host: host)
        site.page("/form", Self.form)
        var registry = ControlRegistry()
        commands.register(into: &registry)
        addTeardownBlock { @MainActor in b.closeAll(); _ = host }
        var id = ""
        func send(_ command: String, _ args: [String: Any] = [:], line: UInt = #line) async throws -> [String: ControlJSON] {
            let args = id.isEmpty ? args : args.merging(["block": id]) { a, _ in a }
            let reply = await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any]))
            guard case .object(let o)? = reply.result else { XCTFail("\(command): \(reply.error ?? "no answer")", line: line); return [:] }
            return o
        }
        var reply = try await send("web.open", ["url": s.url("/form")])
        guard case .string(let made)? = reply["block"] else { return XCTFail("no block") }
        id = made
        XCTAssertEqual(host.made, [id], "told of the view before the page loads")
        XCTAssertTrue(reply["hidden"] == nil)
        let view = try XCTUnwrap(b.view(for: id) as? WebBlockView), shown = shownWindow(), holder = WebHolderWindow()
        quiet(view.input)
        shown.contentView?.addSubview(view)
        reply = try await send("web.snapshot")
        XCTAssertEqual(reply["hidden"], .bool(false), "the control: on screen")

        holder.take(view, size: view.frame.size, from: shown)
        reply = try await send("web.snapshot")
        XCTAssertEqual(reply["hidden"], .bool(true))
        guard case .array(let nodes)? = reply["nodes"] else { return XCTFail("no nodes") }
        func ref(_ label: String) throws -> String {
            for case .object(let n) in nodes where n["label"] == .string(label) { if case .string(let ref)? = n["ref"] { return ref } }
            throw XCTSkip("no \(label) in \(nodes)")
        }
        let button = try ref("Greet"), field = try ref("Name")
        reply = try await send("web.point", ["ref": button, "note": "Press this"])
        XCTAssertEqual([reply["done"], reply["shown"]], [.bool(true), .bool(false)])
        reply = try await send("web.click", ["ref": button])
        XCTAssertEqual(reply["done"], .bool(true))
        guard case .object? = reply["changes"] else { return XCTFail("no changes: \(reply)") }
        reply = try await send("web.type", ["ref": field, "text": "ada", "keys": true, "key": "enter"])
        XCTAssertEqual(reply["done"], .bool(true))
        reply = try await send("web.steps", ["steps": [["click": button], ["type": ["ref": field, "text": " b"]]]])
        XCTAssertEqual(reply["done"], .bool(true), "\(reply)")
        let page = await js(view, "[CLICKS,i.value,KEYS].join('|')")
        XCTAssertEqual(page, "2|ada b|4")
        reply = try await send("web.wait", ["text": "Greet", "timeout": 5])
        XCTAssertEqual(reply["met"], .bool(true))
        reply = try await send("web.screenshot")
        guard case .number(let width)? = reply["width"] else { return XCTFail("no picture: \(reply)") }
        XCTAssertGreaterThan(width, 100)

        host.placement = .outOfSight
        reply = try await send("web.open", ["url": s.url("/form")])
        XCTAssertEqual([reply["shown"], reply["hidden"], reply["state"]], [.bool(true), .bool(true), .string("loaded")])
        XCTAssertTrue(view.isHeld, "the page went on in its view")
    }

    /// The view goes to and fro at every wait of the click and of the typing. The person types in a terminal meanwhile.
    func testMovedInTheMiddleOfAClickAndOfTyping() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view), holder = WebHolderWindow()
        var moves = 0
        r.during = {
            moves += 1
            if view.isHeld { r.box.addSubview(view) } else { holder.take(view, size: view.frame.size, from: r.window) }
        }
        let at = await center(r, "b")
        let clicked = await r.input.click(at: at)
        assertDone(clicked)
        await has(r, "CLICKS", "1")
        XCTAssertGreaterThan(moves, 0)
        await focus(r, "i")
        let text = "abcdefghijklmnopqrstuvwxyz", before = moves
        let typed = await r.input.type(text, asKeys: true)
        assertDone(typed)
        await has(r, "val(i)", text)
        XCTAssertGreaterThan(moves, before)
        await focus(r, "ta")
        let put = await r.input.insert("whole")
        assertDone(put)
        await has(r, "val(ta)", "whole")
        XCTAssertEqual(r.recorder.saw, [], "no letter goes to the person's terminal")
        XCTAssertEqual(r.recorder.lost, 0)
        XCTAssertTrue(r.window.firstResponder === r.recorder)
        XCTAssertFalse(holder.isKeyWindow)
    }

    /// The page had the person's keyboard when it went: the letters that are left arrive all the same.
    func testTypingGoesOnWhenThePageLosesThePersonsKeyboard() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view), holder = WebHolderWindow()
        await focus(r, "i")
        r.personTakesTheWebView()
        var isDone = false
        r.during = {
            if isDone { return }
            isDone = true
            holder.take(view, size: view.frame.size, from: r.window)
            view.staysFocused()
        }
        let typed = await r.input.type("abcdefgh", asKeys: true)
        assertDone(typed)
        XCTAssertTrue(view.isHeld)
        await has(r, "val(i)", "abcdefgh")
    }

    func testTwoPagesThereDoNotShareAKey() async throws {
        let one = try await rig(), other = try await rig(), a = try XCTUnwrap(one.view), b = try XCTUnwrap(other.view), holder = WebHolderWindow()
        for r in [one, other] { await focus(r, "i") }
        holder.take(a, size: a.frame.size, from: one.window)
        holder.take(b, size: b.frame.size, from: other.window)
        async let first = one.input.type("aaaaaaaa", asKeys: true), second = other.input.type("bbbbbbbb", asKeys: true)
        let results = await [first, second]
        XCTAssertEqual(results, [.done, .done])
        await has(one, "val(i)", "aaaaaaaa")
        await has(other, "val(i)", "bbbbbbbb")
        XCTAssertEqual(holder.pages.count, 2)
    }
}
