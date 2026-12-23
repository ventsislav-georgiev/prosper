import AppKit
import Network
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2793: opening and closing. Every page comes from the row's own servers.
@MainActor final class WebBlocksTests: WebBlockTestCase {
    /// Holds a rule compile until the row lets it go.
    @MainActor private final class Gate {
        var waiting: CheckedContinuation<Void, Never>?
        var entered = 0
        func pass() async { entered += 1; await withCheckedContinuation { waiting = $0 } }
        func open() { waiting?.resume(); waiting = nil }
    }

    private func setup() throws -> (site: WebTestSite, local: WebTestServer, proxy: WebTestServer, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        site.page("/one", "<title>one</title>")
        site.page("/two", "<title>two</title>")
        return (site, local, proxy, blocks(proxy.proxy))
    }

    func testAnOpenBlockHasAViewAndAStateWithoutThePath() async throws {
        let (_, local, proxy, b) = try setup()
        var lines: [String] = []
        b.note = { lines.append($0) }
        XCTAssertTrue(b.state(of: "a") == nil && b.view(for: "a") == nil)
        let here = await b.open("a", local.url("/one?secret=1#secret")), there = await b.open("b", Self.internet + "/two?secret=2")
        XCTAssertEqual([here, there], [.loaded, .loaded])
        let named = await titled(b, "a", "one")
        XCTAssertTrue(named)
        XCTAssertEqual(b.state(of: "a"), WebBlockState(address: local.url(""), title: "one", blockedHost: nil, isLoading: false, isCrashed: false))
        XCTAssertEqual(b.state(of: "b")?.address, Self.internet)
        XCTAssertEqual(proxy.requests.filter { $0.path == "/two" }.map(\.host), ["page.example.test:80"], "the internet page came through the proxy")
        XCTAssertEqual(proxy.saw("/one"), 0, "the local one did not")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.last?.contains("http://page.example.test loaded") == true, "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("secret") || $0.contains("one") || $0.contains("two") }, "\(lines)")
        b.closeAll()
        XCTAssertTrue(b.view(for: "a") == nil && b.view(for: "b") == nil)
    }

    func testARefusedAddressChangesNothing() async throws {
        let (_, local, _, b) = try setup()
        _ = await b.open("a", local.url("/one"))
        let view = b.view(for: "a")
        for text in ["http://192.168.1.1/", "file:///etc/hosts", "http://user@localhost/", ""] {
            guard case .refused = await b.open("a", text) else { XCTFail("\(text) opened"); continue }
        }
        XCTAssertTrue(view != nil && b.view(for: "a") === view)
        b.closeAll()
    }

    func testTheSameKindGoesOnInItsViewAndTheOtherKindGetsANewOne() async throws {
        let (_, local, _, b) = try setup()
        _ = await b.open("a", local.url("/one"))
        let first = try XCTUnwrap(b.view(for: "a") as? WKWebView)
        let same = await b.open("a", local.url("/two"))
        XCTAssertEqual(same, .loaded)
        XCTAssertTrue(b.view(for: "a") === first)
        let two = await titled(b, "a", "two")
        XCTAssertTrue(two)
        let part = await b.open("a", local.url("/two#part"))
        XCTAssertEqual(part, .loaded, "a part of the page shown is not a load WebKit reports")
        XCTAssertTrue(b.view(for: "a") === first)
        let other = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(other, .loaded)
        let second = try XCTUnwrap(b.view(for: "a") as? WKWebView)
        XCTAssertFalse(second === first)
        XCTAssertFalse(second.configuration.websiteDataStore === first.configuration.websiteDataStore)
        b.closeAll()
    }

    // MARK: the rules

    func testNoRulesNoPage() async throws {
        let (_, local, _, b) = try setup(), real = b.rules.compile
        b.rules.compile = { folder, name, _ in try await real(folder, name, #"[{"trigger":{},"action":{}}]"#) }
        let bad = await b.open("a", local.url("/one"))
        XCTAssertEqual(bad, .unavailable)
        b.rules.compile = { _, _, _ in nil }
        let none = await b.open("a", local.url("/one"))
        XCTAssertEqual(none, .unavailable)
        XCTAssertTrue(b.view(for: "a") == nil && b.state(of: "a") == nil)
        XCTAssertEqual(local.connections, 0)
        b.rules.compile = real
        let good = await b.open("a", local.url("/one"))
        XCTAssertEqual(good, .loaded, "a failure is not kept")
        b.closeAll()
    }

    func testEachKindsRulesCompileOnce() async throws {
        let (_, local, _, b) = try setup(), real = b.rules.compile
        let names = WebBox<[String]>([])
        b.rules.compile = { names.value.append($1); return try await real($0, $1, $2) }
        async let x = b.open("a", local.url("/one")), y = b.open("b", local.url("/two"))
        let both = await [x, y]
        XCTAssertEqual(both, [.loaded, .loaded])
        _ = await b.open("c", local.url("/one"))
        _ = await b.open("d", Self.internet + "/one")
        XCTAssertEqual(names.value, ["web-block-local", "web-block-internet"])
        b.closeAll()
    }

    // MARK: the five lifecycle rows

    func testCloseDuringTheCompileOpensNothing() async throws {
        let (_, local, _, b) = try setup(), gate = Gate(), real = b.rules.compile
        b.rules.compile = { await gate.pass(); return try await real($0, $1, $2) }
        let open = Task { await b.open("a", local.url("/one")) }
        let entered = await until { gate.waiting != nil }
        XCTAssertTrue(entered)
        b.close("a")
        gate.open()
        guard case .failed = await open.value else { return XCTFail("a closed open must fail") }
        XCTAssertTrue(b.view(for: "a") == nil)
        XCTAssertEqual(local.connections, 0)
    }

    func testCloseDuringTheFirstLoadEndsItAndFreesTheView() async throws {
        let (_, local, _, b) = try setup()
        let open = Task { await b.open("a", local.url("/never")) }
        let asked = await until { local.saw("/never") == 1 }
        XCTAssertTrue(asked)
        let view = WebWeak(b.view(for: "a"))
        XCTAssertTrue(view.object != nil)
        b.close("a")
        guard case .failed = await open.value else { return XCTFail("a closed open must fail") }
        XCTAssertTrue(b.view(for: "a") == nil && b.state(of: "a") == nil)
        let freed = await until { view.object == nil }
        XCTAssertTrue(freed)
    }

    func testAPageThatNeverAnswersFailsAndLeavesNothing() async throws {
        let (_, local, _, b) = try setup()
        b.loadLimit = .milliseconds(400)
        let open = Task { await b.open("a", local.url("/never")) }
        let built = await until { b.view(for: "a") != nil }
        XCTAssertTrue(built)
        let view = WebWeak(b.view(for: "a"))
        let store = WebWeak((b.view(for: "a") as? WKWebView)?.configuration.websiteDataStore)
        guard case .failed = await open.value else { return XCTFail("no answer must fail") }
        XCTAssertTrue(b.view(for: "a") == nil && b.state(of: "a") == nil)
        let freed = await until { view.object == nil && store.object == nil }
        XCTAssertTrue(freed, "view \(view.object == nil), store \(store.object == nil)")
    }

    /// The page process's end is told by the delegate call WebKit makes; no process is ended here.
    func testAPageProcessThatDies() async throws {
        let (_, local, _, b) = try setup()
        func die() throws {
            let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView)
            view.guardian.webViewWebContentProcessDidTerminate(view)
        }
        let early = Task { await b.open("a", local.url("/never")) }
        let asked = await until { local.saw("/never") == 1 }
        XCTAssertTrue(asked)
        try die()
        let state = await early.value
        XCTAssertEqual(state, .failed("the page crashed"))
        XCTAssertTrue(b.view(for: "a") == nil)

        _ = await b.open("a", local.url("/one"))
        let view = b.view(for: "a")
        XCTAssertEqual(b.state(of: "a")?.isCrashed, false)
        try die()
        XCTAssertEqual(b.state(of: "a")?.isCrashed, true)
        let again = await b.open("a", local.url("/one"))
        XCTAssertEqual(again, .loaded)
        XCTAssertFalse(b.view(for: "a") === view)
        XCTAssertEqual(b.state(of: "a")?.isCrashed, false)
        b.closeAll()
    }

    func testDroppingWebBlocksFreesItsViews() async throws {
        let (_, local, proxy, _) = try setup()
        var b: WebBlocks? = blocks(proxy.proxy)
        _ = await b?.open("a", local.url("/one"))
        let view = WebWeak(b?.view(for: "a"))
        let dropped = WebWeak(b)
        XCTAssertTrue(view.object != nil)
        b = nil
        let freed = await until { view.object == nil && dropped.object == nil }
        XCTAssertTrue(freed, "view \(view.object == nil), blocks \(dropped.object == nil)")
    }

    func testANewerOpenReplacesTheOneThatRuns() async throws {
        let (_, local, _, b) = try setup()
        let older = Task { await b.open("a", local.url("/never")) }
        let asked = await until { local.saw("/never") == 1 }
        XCTAssertTrue(asked)
        let old = b.view(for: "a")
        let newer = await b.open("a", local.url("/two"))
        guard case .failed = await older.value else { return XCTFail("the older open must fail") }
        XCTAssertEqual(newer, .loaded)
        let two = await titled(b, "a", "two")
        XCTAssertTrue(two, "the older one's end does not close the newer block")
        XCTAssertFalse(b.view(for: "a") === old)
        b.closeAll()
    }

    /// A view that lost its delegate had macOS open the page's address in another app. Every way a view ends, with a page
    /// that keeps asking for an address no app claims, or for one of its own server. The view is held, as a pane may.
    /// macOS is not asked here: WebKit does that only for a view whose delegate has no policy method (NavigationState.mm),
    /// and the delegate is checked at once after each end; the scheme is a new random one all the same.
    func testAnEndedViewAnswersForItselfAndLeavesNothingToAnotherApp() async throws {
        let (_, local, proxy, _) = try setup()
        let outside = "prosper-test-\(UUID().uuidString.lowercased())"
        typealias End = @MainActor (inout WebBlocks?, WebBlockView) async -> Void
        let ends: [(name: String, run: End)] = [
            ("close", { b, _ in b?.close("a") }),
            ("a failed open", { b, _ in
                b?.loadLimit = .milliseconds(300)
                let state = await b?.open("a", local.url("/never"))
                guard case .failed? = state else { return XCTFail("\(String(describing: state))") }
            }),
            ("a crash and an open", { b, view in
                view.guardian.webViewWebContentProcessDidTerminate(view)
                let state = await b?.open("a", local.url("/two"))
                XCTAssertEqual(state, .loaded)
            }),
            ("a dropped WebBlocks", { b, _ in b = nil }),
        ]
        for end in ends {
            // The page itself keeps going to the outside address; a frame of it keeps asking for the page of its own server.
            for (target, ask) in [("\(outside)://x", "location.href=T"),
                                  (local.url("/never"), "const f=document.createElement('iframe');f.src=T;document.body.append(f);setTimeout(()=>f.remove(),50)")] {
                let name = "\(end.name), \(target.prefix(4))"
                let isTarget: (URL?) -> Bool = { $0?.absoluteString.hasPrefix(target) == true }
                var asked = false
                // How many requests are on their way at the end is chance (QA saw 3 of 10), so again until one was. After a failed
                // open there may be none in 40 rounds: one round there, for the delegate, the answers and the empty page.
                let mayBeNone = end.name == "a failed open"
                for _ in 0..<(mayBeNone ? 1 : 40) where !asked {
                    var b: WebBlocks? = blocks(proxy.proxy)
                    let opened = await b?.open("a", local.url("/one"))
                    XCTAssertEqual(opened, .loaded, name)
                    let view = try XCTUnwrap(b?.view(for: "a") as? WebBlockView), before = local.saw("/never")
                    let answers = WebBox<[(url: URL?, allowed: Bool)]>([])
                    view.guardian.onClosedAnswer = { answers.value.append(($0, $1)) }
                    _ = await js(view, "setInterval(()=>{const T='\(target)';\(ask)},5)")
                    let runs = await until { target.hasPrefix("http") ? local.saw("/never") > before : b?.state(of: "a")?.blockedHost == "x" }
                    guard runs else { return XCTFail("\(name): the page does not ask") }
                    await end.run(&b, view)
                    XCTAssertTrue(view.navigationDelegate === view.guardian && view.uiDelegate === view.guardian, name)
                    asked = await until(.milliseconds(300)) { answers.value.contains { isTarget($0.url) } }
                    if b != nil || !target.hasPrefix("http") {   // a dropped one ends with the page's first own move
                        let empty = await until { view.url?.absoluteString == "about:blank" && !view.isLoading }
                        XCTAssertTrue(empty, "\(name): the page runs on")
                    }
                    XCTAssertEqual(Set(answers.value.filter { $0.allowed }.map { $0.url?.absoluteString ?? "none" }).subtracting(["about:blank"]), [], name)
                    view.stopLoading()
                    b?.closeAll()
                }
                XCTAssertTrue(asked || mayBeNone, "\(name): nothing was asked after the end, the row proves nothing")
            }
        }
    }

    // MARK: the address

    func testTheAddressIsTheOneOfThePageOnScreen() async throws {
        let (site, local, _, b) = try setup(), other = try server(site)
        let first = Task { await b.open("a", local.url("/never")) }
        let asked = await until { local.saw("/never") == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(b.state(of: "a")?.address, "", "nothing is on screen yet")
        b.close("a")
        _ = await first.value

        _ = await b.open("a", local.url("/one"))
        let view = b.view(for: "a") as? WKWebView
        _ = await js(view, "location.href='\(other.url("/two"))'")
        let moved = await until { b.state(of: "a")?.address == other.url("") }
        XCTAssertTrue(moved, "a page that came counts")
        _ = await js(view, "location.href='\(local.url("/never"))'")
        let waits = await until { local.saw("/never") == 2 }
        XCTAssertTrue(waits)
        XCTAssertEqual(view?.url?.absoluteString, local.url("/never"), "WebKit names the page that never comes")
        XCTAssertEqual(b.state(of: "a")?.address, other.url(""))
        b.loadLimit = .milliseconds(400)
        guard case .failed = await b.open("a", local.url("/never#part")) else { return XCTFail("a page that never came is not loaded") }

        b.loadLimit = .seconds(20)
        _ = await b.open("a", local.url("/one"))
        let last = try XCTUnwrap(b.view(for: "a") as? WebBlockView)
        XCTAssertEqual(b.state(of: "a")?.address, local.url(""))
        last.guardian.webViewWebContentProcessDidTerminate(last)
        XCTAssertEqual(b.state(of: "a")?.address, "", "a crashed page is not on screen")
        b.closeAll()
    }

    /// pushState and a fragment commit nothing: the page stays, under another address of the same origin.
    func testAMoveInsideThePageKeepsTheAddressRight() async throws {
        let (_, local, _, b) = try setup()
        b.loadLimit = .seconds(5)
        _ = await b.open("a", local.url("/one"))
        let view = b.view(for: "a") as? WKWebView
        _ = await js(view, "history.pushState(null,'','/pushed')")
        let pushed = await until { view?.url?.path == "/pushed" && view?.isLoading == false }
        XCTAssertTrue(pushed)
        XCTAssertEqual(b.state(of: "a")?.address, local.url(""))
        let part = await b.open("a", local.url("/pushed#part"))
        XCTAssertEqual(part, .loaded)
        let there = await until { view?.url?.fragment == "part" && view?.isLoading == false }
        XCTAssertTrue(there)
        XCTAssertEqual(b.state(of: "a")?.address, local.url(""))
        XCTAssertEqual(local.saw("/pushed"), 0, "the page stayed")
        let back = await b.open("a", local.url("/one#part"))
        XCTAssertEqual(back, .loaded)
        XCTAssertEqual(local.saw("/one"), 2, "the page's first address is another page by now")
        XCTAssertTrue(b.view(for: "a") === view)
        b.closeAll()
    }

    /// Another page's commit between `load` and that load's start: view.url already names the asked page. Told by hand,
    /// because the pages here cannot time it.
    func testAnotherPagesCommitIsNotTakenForTheAskedOne() async throws {
        let (_, local, proxy, b) = try setup(), list = await b.rules.list(for: .local)
        let block = WebBlock(kind: .local, rules: try XCTUnwrap(list), proxy: proxy.proxy), url = local.url("/never")
        let open = Task { await block.load(URL(string: url)!, within: .seconds(15)) }
        let early = Task { block.didCommit(); return [block.view.url?.absoluteString, block.address] }
        let seen = await early.value
        XCTAssertEqual(seen, [url, ""])
        block.close()
        guard case .failed = await open.value else { return XCTFail("a closed load must fail") }
    }

    // MARK: the proxy

    func testAProxyThatIsDownStopsTheInternetAndNotALocalPage() async throws {
        let (_, local, _, _) = try setup(), gone = try server()
        gone.stop()
        let b = blocks(gone.proxy)
        let here = await b.open("a", local.url("/one"))
        XCTAssertEqual(here, .loaded)
        b.loadLimit = .seconds(3)   // a refused proxy port gives no error (#2800)
        let there = await b.open("b", Self.internet + "/one")
        guard case .failed = there else { return XCTFail("no proxy, no internet page: \(there)") }
        b.closeAll()
    }

    func testTheProxyGetsItsUserNameAndPasswordAndAsksNobody() async throws {
        let site = WebTestSite(), proxy = try server(login: "prosper:word") { site.answer($0, $1) }
        site.page("/one", "<title>one</title>")
        let known = blocks(proxy.proxy(user: "prosper", password: "word"))
        let opened = await known.open("a", Self.internet + "/one")
        XCTAssertEqual(opened, .loaded)
        let one = await titled(known, "a", "one")
        XCTAssertTrue(one)
        known.closeAll()
        let count = proxy.saw("/one"), unknown = blocks(proxy.proxy)
        unknown.loadLimit = .seconds(3)
        _ = await unknown.open("a", Self.internet + "/one")
        XCTAssertEqual(proxy.saw("/one"), count, "without them the page is not served")
        unknown.closeAll()
    }
}
