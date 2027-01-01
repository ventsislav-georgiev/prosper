import WebKit
import XCTest
@testable import ProsperWebBlock

/// #3260: the scripts and the message handlers belong to the controller of a block, and a message goes to the view it came from.
/// The pages are made up and have an https address with no server (`loadSimulatedRequest`).
@MainActor final class WebPageNewsTests: WebBlockTestCase {
    /// A handler of the row in our world. WebKit hands over the messages of one page in their order, so once this has a word,
    /// everything the page told before was handed over too.
    private final class Probe: NSObject, WKScriptMessageHandler {
        private(set) var words = 0
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { words += 1 }
    }

    /// A block, and another view on its controller, in one window that is never ordered in.
    @MainActor private final class Rig {
        let block: WebBlock, other: WebBlockView, window: NSWindow, console = WebConsole(), probe = Probe(), quiet = WebQuietGuard()
        /// The scripts of the controller before the other view was made.
        let before: [String]
        var page: WebBlockView { block.view }
        var scripts: [String] { page.configuration.userContentController.userScripts.map(\.source) }

        init(_ block: WebBlock, in window: NSWindow) {
            (self.block, self.window) = (block, window)
            let configuration = block.view.configuration, controller = configuration.userContentController
            before = controller.userScripts.map(\.source)
            other = WebBlockView(guardian: block.view.guardian, configuration: configuration)
            other.navigationDelegate = quiet
            window.contentView?.addSubview(other)
            controller.add(probe, contentWorld: WebPageNews.world, name: "probe")
            block.console = { [console] in console }
            console.isFree = { true }
            console.view = { [weak block] in block?.view }
        }

        func close() {
            block.close()
            other.removeFromSuperview()
            if other.awaitsScreenTime { WebEndedViews.hold(other) }
        }
    }

    private func block(_ signIn: WebSignIn? = nil) async throws -> WebBlock {
        let list = await WebRules(storageRoot: tempDir("rules")).list(for: .internet)
        return WebBlock(kind: .internet, rules: try XCTUnwrap(list), proxy: try server().proxy, signIn: signIn)
    }

    private func rig() async throws -> Rig {
        let block = try await block(), rig = Rig(block, in: hiddenWindow(block.view))
        addTeardownBlock { @MainActor in rig.close() }
        return rig
    }

    private func load(_ view: WKWebView, _ title: String, _ probe: Probe, line: UInt = #line) async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://page.example.test/\(title)")))
        request.timeoutInterval = WebBlockGuard.appsTimeout   // the guard takes it for a load of the app
        view.loadSimulatedRequest(request, responseHTML: "<!doctype html><title>\(title)</title><body>")
        let there = await until { view.title == title && !view.isLoading }
        XCTAssertTrue(there, "\(title) did not load", line: line)
        try await told(view, probe, line: line)
    }

    /// Runs `script` in our world, and waits until everything the page told up to its end was handed over.
    private func told(_ view: WKWebView, _ probe: Probe, _ script: String = "", line: UInt = #line) async throws {
        let before = probe.words
        _ = try await view.evaluateJavaScript("\(script); webkit.messageHandlers.probe.postMessage(0); 0", in: nil, contentWorld: WebPageNews.world)
        let came = await until { probe.words > before }
        XCTAssertTrue(came, "the page told nothing", line: line)
    }

    /// A line in the console of the page, handed over.
    private func logs(_ view: WKWebView, _ text: String, _ probe: Probe, line: UInt = #line) async throws {
        _ = try await view.evaluateJavaScript("console.log('\(text)'); 0")
        try await told(view, probe, "consoleLines.all()", line: line)
    }

    func testEachOfTwoViewsHearsItsOwnPage() async throws {
        let r = try await rig()
        try await load(r.page, "page", r.probe)
        XCTAssertEqual([r.page.input.documents, r.other.input.documents], [1, 0])
        let turn = r.console.turn
        try await load(r.other, "other", r.probe)
        XCTAssertEqual([r.page.input.documents, r.other.input.documents], [1, 1])
        XCTAssertEqual(r.console.turn, turn, "the console of the page heard of no new document")

        // The other page gives its lines with the very number the console takes.
        try await told(r.other, r.probe, "consoleLines.set(\(turn), false)")
        let came = r.console.came
        try await logs(r.other, "other", r.probe)
        XCTAssertEqual(r.console.came, came, "a bundle of the other page")
        try await logs(r.page, "page", r.probe)
        XCTAssertEqual(r.console.came, came + 1)
        XCTAssertEqual(r.console.lines.map(\.text), ["page"])
        XCTAssertEqual(r.console.lines.map(\.count), [1], "the script of the console runs once")

        try await load(r.page, "next", r.probe)
        XCTAssertEqual([r.page.input.documents, r.other.input.documents], [2, 1])
    }

    func testAnotherViewAddsNoScript() async throws {
        let r = try await rig(), ours = [WebPageScript.source, WebPageNews.script.source] + WebConsoleScript.scripts.map(\.source) + [WebNoPasskeyScript.source, WebSecretNews.script.source]
        XCTAssertEqual(r.before, ours, "each once, in this order")
        XCTAssertEqual(r.scripts, r.before)
    }

    /// WebMissingNews uses what the script of WebPageNews has.
    func testTheScriptsOfASignInKeepTheirOrder() async throws {
        let raw = WebSignInTarget.Raw(name: "t", start: "https://shop.example/", sites: ["shop.example"], signin: ["other.test"], parts: [], strict: false)
        let target = try WebSignInTarget(raw, for: "t")
        let signIn = WebSignIn(hosts: target.asking, ends: .now + .seconds(300), asks: { _ in }, ended: { _, _ in })
        let hosts = WebHostLists(WebSignInStart(session: "api", target: target, signIn: signIn))
        let list = await WebRules(storageRoot: tempDir("rules")).list(for: .internet)
        let block = WebBlock(hosts: hosts, rules: try XCTUnwrap(list), proxy: try server().proxy, port: nil), rig = Rig(block, in: hiddenWindow(block.view))
        addTeardownBlock { @MainActor in rig.close() }
        XCTAssertEqual(rig.before, [WebPageScript.source, WebPageNews.script.source] + WebConsoleScript.scripts.map(\.source) + [WebPasskeyScript.source, WebMissingNews.script.source, WebSecretNews.script.source])
        XCTAssertEqual(rig.scripts, rig.before)
    }

    func testAViewThatIsNotOursIsNotHeard() async throws {
        let r = try await rig(), plain = WKWebView(frame: .zero, configuration: r.page.configuration)
        plain.navigationDelegate = r.quiet
        try await load(r.page, "page", r.probe)
        let turn = r.console.turn, came = r.console.came
        try await load(plain, "plain", r.probe)   // its script tells of the document, as in every page of the controller
        try await told(plain, r.probe, "webkit.messageHandlers.news.postMessage('document'); webkit.messageHandlers.console.postMessage([\(turn), 0, ''])")
        XCTAssertEqual([r.page.input.documents, r.other.input.documents], [1, 0])
        XCTAssertEqual([r.console.turn, r.console.came], [turn, came])
    }

    func testAViewOfAnotherBlockIsNotHeard() async throws {
        let r = try await rig(), second = try await block()
        addTeardownBlock { @MainActor in second.close() }
        let foreign = WebBlockView(guardian: second.view.guardian, configuration: r.page.configuration)
        foreign.navigationDelegate = r.quiet
        try await load(r.page, "page", r.probe)
        try await load(foreign, "foreign", r.probe)
        XCTAssertEqual([r.page, r.other, foreign, second.view].map(\.input.documents), [1, 0, 0, 0])
    }

    func testABlockWithTwoViewsIsFreed() async throws {
        let signIn = WebSignIn(hosts: ["page.example.test"], ends: .now + .seconds(300), asks: { _ in }, ended: { _, _ in })
        let made = WebBox<WebBlock?>(try await block(signIn)), window = hiddenWindow(made.value?.view)
        var rig: Rig? = Rig(try XCTUnwrap(made.value), in: window)
        made.value = nil
        if let r = rig {
            try await load(r.page, "page", r.probe)
            try await load(r.other, "other", r.probe)
        }
        let views = [("block", WebWeak(rig?.block)), ("page", WebWeak(rig?.page)), ("other", WebWeak(rig?.other))]
        let controller = WebWeak(rig?.page.configuration.userContentController)
        let held = [("controller", controller), ("passkeys", WebWeak(rig?.block.passkeys)), ("probe", WebWeak(rig?.probe))]
        XCTAssertTrue((views + held).allSatisfy { $0.1.object != nil })
        rig?.close()
        rig = nil
        let freed = await until { views.allSatisfy { $0.1.object == nil } }   // a view may be held for 2 s (WebEndedViews)
        XCTAssertTrue(freed, "left: \(views.filter { $0.1.object != nil }.map(\.0))")
        // WebKit keeps a controller for as long as it has a handler, with one view too. Without them it goes, so nothing of ours holds it.
        (controller.object as? WKUserContentController)?.removeAllScriptMessageHandlers()
        let over = await until { held.allSatisfy { $0.1.object == nil } }
        XCTAssertTrue(over, "left: \(held.filter { $0.1.object != nil }.map(\.0))")
    }
}
