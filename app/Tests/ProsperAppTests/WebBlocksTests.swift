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

    // MARK: the proxy

    func testAProxyThatIsDownStopsTheInternetAndNotALocalPage() async throws {
        let (_, local, _, _) = try setup(), gone = try server()
        gone.stop()
        let b = blocks(gone.proxy)
        b.loadLimit = .seconds(3)   // a refused proxy port gives no error (#2800)
        let here = await b.open("a", local.url("/one")), there = await b.open("b", Self.internet + "/one")
        XCTAssertEqual(here, .loaded)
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
