import AppKit
import Network
import WebKit
import XCTest
import os
@testable import ProsperWebBlock

/// #2793: opening and closing. Every page comes from the row's own servers.
@MainActor final class WebBlocksTests: WebBlockTestCase {
    /// Holds rule compiles and proxy starts until the row lets them go; open from then on, so nothing waits for ever.
    @MainActor private final class Gate {
        private var held: [CheckedContinuation<Void, Never>] = [], isOpen = false
        private(set) var entered = 0
        var holds: Bool { !held.isEmpty }
        func pass() async {
            entered += 1
            if !isOpen { await withCheckedContinuation { held.append($0) } }
        }
        func open() {
            isOpen = true
            let all = held
            held = []
            all.forEach { $0.resume() }
        }
    }

    private func setup() throws -> (site: WebTestSite, local: WebTestServer, proxy: WebTestServer, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        site.page("/one", "<title>one</title>")
        site.page("/two", "<title>two</title>")
        return (site, local, proxy, blocks(proxy.proxy))
    }

    func testAnOpenBlockHasAViewAndAStateWithoutThePath() async throws {
        let (_, local, proxy, b) = try setup()
        var lines: [String] = [], pages: [String?] = []
        b.note = { lines.append($0); pages.append($1) }
        XCTAssertTrue(b.state(of: "a") == nil && b.view(for: "a") == nil)
        let here = await b.open("a", local.url("/one?secret=1#secret")), there = await b.open("b", Self.internet + "/two?secret=2")
        XCTAssertEqual([here, there], [.loaded, .loaded])
        let named = await titled(b, "a", "one")
        XCTAssertTrue(named)
        XCTAssertEqual(b.state(of: "a"), WebBlockState(address: local.url(""), title: "one", blockedHost: nil, isLoading: false, isCrashed: false, isStrict: false))
        XCTAssertEqual(b.state(of: "b")?.address, Self.internet)
        XCTAssertEqual(proxy.requests.filter { $0.path == "/two" }.map(\.host), ["page.example.test:80"], "the internet page came through the proxy")
        XCTAssertEqual(proxy.saw("/one"), 0, "the local one did not")
        XCTAssertEqual(lines, ["web block: a page loaded", "web block: a page loaded"], "the public part names no page")
        XCTAssertEqual(pages, [local.url(""), Self.internet])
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
        let entered = await until { gate.holds }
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
    /// #2846: without WebKit's call to end the process, or no page would ask after its end.
    func testAnEndedViewAnswersForItselfAndLeavesNothingToAnotherApp() async throws {
        WebEndedViews.endCall = "_noSuchCallOfWebKit"
        addTeardownBlock { @MainActor in WebEndedViews.endCall = "_killWebContentProcessAndResetState" }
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
                                  (local.url("/never"), "document.querySelector('iframe')?.remove();const f=document.createElement('iframe');f.src=T;document.body.append(f)")] {
                let name = "\(end.name), \(target.prefix(4))"
                let isTarget: (URL?) -> Bool = { $0?.absoluteString.hasPrefix(target) == true }
                // After a failed open there may be none, as the page can be on its way out: no stop of the main thread there.
                // It is there for the delegate, the answers and the empty page.
                let mayBeNone = end.name == "a failed open"
                var b: WebBlocks? = blocks(proxy.proxy)
                let opened = await b?.open("a", local.url("/one"))
                XCTAssertEqual(opened, .loaded, name)
                let view = try XCTUnwrap(b?.view(for: "a") as? WebBlockView), before = local.saw("/never")
                let answers = WebBox<[(url: URL?, allowed: Bool)]>([])
                view.guardian.onClosedAnswer = { answers.value.append(($0, $1)) }
                // One ask first, which stays until it is seen: a frame taken away again may be gone before its request is out.
                _ = await js(view, "(()=>{const T='\(target)';\(ask)})()")
                let runs = await until { target.hasPrefix("http") ? local.saw("/never") > before : b?.state(of: "a")?.blockedHost == "x" }
                guard runs else { return XCTFail("\(name): the page does not ask") }
                // Then again and again: each round asks and tells the server, and the next one waits for its answer.
                _ = await js(view, "setInterval(()=>{if(window.W)return;window.W=1;const T='\(target)';\(ask);fetch('/tick').catch(()=>0).finally(()=>window.W=0)},5)")
                // The block calls this in its end, once its guard is closed and before the page is ended. Until the server had three
                // more words the main thread stands still, so what the page asked in between is on its way and answered after the end.
                let block = try XCTUnwrap(b?.blocks["a"]), console = block.console, told = WebBox(mayBeNone)
                block.console = { [weak view] in
                    if view?.guardian.block == nil, !told.value {
                        let ticks = local.saw("/tick"), limit = Date().addingTimeInterval(15)
                        while local.saw("/tick") < ticks + 3, Date() < limit { Thread.sleep(forTimeInterval: 0.002) }
                        told.value = local.saw("/tick") >= ticks + 3
                    }
                    return console()
                }
                await end.run(&b, view)
                XCTAssertTrue(view.navigationDelegate === view.guardian && view.uiDelegate === view.guardian, name)
                let asked = await until(mayBeNone ? .milliseconds(300) : .seconds(15)) { answers.value.contains { isTarget($0.url) } }
                XCTAssertTrue(told.value, "\(name): the page did not go on during the end")
                let empty = await until { view.url?.absoluteString == "about:blank" && !view.isLoading }
                XCTAssertTrue(empty, "\(name): the page runs on")
                XCTAssertEqual(Set(answers.value.filter { $0.allowed }.map { $0.url?.absoluteString ?? "none" }).subtracting(["about:blank"]), [], name)
                view.stopLoading()
                b?.closeAll()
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

    // MARK: its own proxy (#2832)

    private func ownSetup() throws -> (site: WebTestSite, local: WebTestServer, net: WebTestServer, proxies: WebTestProxies, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), net = try server(site), proxies = WebTestProxies(to: net)
        site.page("/one", "<title>one</title>")
        site.page("/asks", "<title>asks</title><script>setInterval(()=>fetch('/tick').catch(()=>{}),50)</script>")
        return (site, local, net, proxies, blocks(proxies.parts))
    }

    func testTheFirstOpensShareOneStartAndLaterOnesUseIt() async throws {
        let (_, local, net, proxies, b) = try ownSetup(), gate = Gate(), steps = WebBox<[String]>([])
        let looks = OSAllocatedUnfairLock(initialState: 0)
        b.openFiles = WebOpenFiles(read: { looks.withLock { $0 += 1 }; return nil }, write: { _ in })
        b.startProxy = { steps.value.append("start"); await gate.pass(); return try await $0.start() }
        XCTAssertEqual(proxies.listeners.count, 0, "nothing starts before an open")
        let x = Task { await b.open("a", Self.internet + "/one") }, y = Task { await b.open("b", local.url("/one")) }
        let entered = await until { gate.holds }
        XCTAssertTrue(entered)
        XCTAssertEqual(looks.withLock { $0 }, 1, "the file limit comes before the start")
        await settle()
        XCTAssertEqual(gate.entered, 1)
        XCTAssertTrue(b.view(for: "a") == nil && b.view(for: "b") == nil, "both wait")
        XCTAssertEqual(net.connections + local.connections, 0)
        gate.open()
        let states = [await x.value, await y.value]
        XCTAssertEqual(states, [.loaded, .loaded])
        let again = await b.open("a", Self.internet + "/one"), third = await b.open("c", Self.internet + "/one")
        XCTAssertEqual([again, third], [.loaded, .loaded])
        XCTAssertEqual(net.saw("/one"), 3, "the internet pages came through it")
        XCTAssertEqual(steps.value, ["start"])
        XCTAssertEqual(proxies.listeners.count, 4, "the proxy, a, b and c")
        b.closeAll()
        let stopped = await until { proxies.areOver }
        XCTAssertTrue(stopped)
        let after = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(after, .loaded)
        XCTAssertEqual(proxies.listeners.count, 6, "a new one after closeAll, and its block")
        b.closeAll()
    }

    func testAStartThatFailsOpensNothingAndTheNextOneWorks() async throws {
        let (_, local, net, proxies, b) = try ownSetup()
        proxies.fails = true
        let far = await b.open("a", Self.internet + "/one"), near = await b.open("b", local.url("/one"))
        XCTAssertEqual([far, near], [.unavailable, .unavailable])
        XCTAssertTrue(b.view(for: "a") == nil && b.view(for: "b") == nil)
        XCTAssertEqual(net.connections + local.connections, 0)
        proxies.fails = false
        let good = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(good, .loaded)
        b.closeAll()
    }

    func testACloseOrANewerOpenDuringTheStart() async throws {
        let (_, local, net, proxies, b) = try ownSetup(), gate = Gate()
        b.startProxy = { await gate.pass(); return try await $0.start() }
        let closed = Task { await b.open("a", Self.internet + "/one") }, older = Task { await b.open("b", local.url("/never")) }
        let entered = await until { gate.holds }
        XCTAssertTrue(entered)
        await settle()   // both wait for the start by now
        b.close("a")
        let newer = Task { await b.open("b", local.url("/one")) }
        await Task.yield()
        gate.open()
        guard case .failed = await closed.value, case .failed = await older.value else { return XCTFail("the older opens must fail") }
        let state = await newer.value
        XCTAssertEqual(state, .loaded)
        XCTAssertTrue(b.view(for: "a") == nil)
        XCTAssertEqual(net.connections + local.saw("/never"), 0)
        XCTAssertEqual(gate.entered, 1)
        b.closeAll()

        // closeAll: that proxy never listens, and the next open has another one.
        let second = Gate(), before = proxies.listeners.count
        b.startProxy = { await second.pass(); return try await $0.start() }
        let running = Task { await b.open("a", Self.internet + "/one") }
        let waits = await until { second.holds }
        XCTAssertTrue(waits)
        b.closeAll()
        second.open()
        guard case .failed = await running.value else { return XCTFail("a closed open must fail") }
        XCTAssertEqual(proxies.listeners.count, before)
        b.startProxy = { try await $0.start() }
        let next = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(next, .loaded)
        b.closeAll()
    }

    func testAProxyThatDiesBeforeTheFirstBlockIsBuilt() async throws {
        let (_, local, net, proxies, b) = try ownSetup(), gate = Gate()
        var lines: [String] = []
        b.note = { lines.append([$0, $1].compactMap(\.self).joined(separator: ": ")) }
        b.startProxy = { let at = try await $0.start(); await gate.pass(); return at }
        let open = Task { await b.open("a", Self.internet + "/one") }
        let started = await until { gate.holds }
        XCTAssertTrue(started)
        proxies.listeners.last?.cancel()
        let told = await until { !lines.isEmpty }
        XCTAssertTrue(told)
        gate.open()
        guard case .failed = await open.value else { return XCTFail("its proxy is gone") }
        XCTAssertTrue(b.view(for: "a") == nil && b.state(of: "a") == nil)
        XCTAssertEqual(net.connections + local.connections, 0)
        b.startProxy = { try await $0.start() }
        let next = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(next, .loaded)
        XCTAssertEqual(proxies.listeners.count, 3)
        b.closeAll()
    }

    /// The stranger never answers: one that answered 407 would bring up a dialog on this screen.
    func testADeadProxyEndsEveryBlockAndNothingComesToItsPortAgain() async throws {
        let (_, local, net, proxies, b) = try ownSetup(), stranger = WebTestStranger()
        addTeardownBlock { stranger.stop() }
        let still = await b.open("still", Self.internet + "/one"), asks = await b.open("asks", Self.internet + "/asks")
        let near = await b.open("near", local.url("/asks"))
        XCTAssertEqual([still, asks, near], [.loaded, .loaded, .loaded])
        let ticks = await until { net.saw("/tick") > 5 && local.saw("/tick") > 5 }
        XCTAssertTrue(ticks)
        let ids = ["still", "asks", "near"], views = ids.map { b.view(for: $0) as? WebBlockView }
        let running = Task { await b.open("runs", Self.internet + "/never") }
        let asked = await until { net.saw("/never") == 1 }
        XCTAssertTrue(asked)
        let port = try XCTUnwrap(proxies.listener(3)?.port?.rawValue)   // that of "near"
        proxies.listener(0)?.cancel()
        let ended = await until { ids.allSatisfy { b.state(of: $0)?.isCrashed == true } }
        XCTAssertTrue(ended)
        let took = await until { await stranger.take(port) }
        XCTAssertTrue(took)
        let failed = await running.value
        XCTAssertEqual(failed, .failed("the proxy ended"))
        XCTAssertTrue(b.view(for: "runs") == nil)
        XCTAssertEqual(ids.map { b.state(of: $0)?.address }, ["", "", ""])
        let over = await until { views.allSatisfy { $0 != nil && $0?.url == nil && $0?.isLoading == false } }
        XCTAssertTrue(over, "WebKit forgets the address with the page's process")
        let before = net.requests.count + local.requests.count

        // Whatever WebKit still has of the old page asks through its store, and so does this page.
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = try XCTUnwrap(views.last??.configuration.websiteDataStore)
        let late = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: conf), end = LoadError()
        late.navigationDelegate = end
        late.load(URLRequest(url: try XCTUnwrap(URL(string: Self.internet + "/late"))))
        await settle()
        XCTAssertEqual(stranger.connections, 0)
        XCTAssertNotEqual(end.code, NSURLErrorCannotFindHost, "the name was looked up: the page went out without a proxy")
        XCTAssertEqual(net.requests.count + local.requests.count, before)
        late.stopLoading()
        let poke = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: port), using: .tcp)
        poke.start(queue: .global())
        let counts = await until { stranger.connections == 1 }
        XCTAssertTrue(counts, "the stranger does count")
        poke.cancel()

        let again = await b.open("asks", Self.internet + "/one")
        XCTAssertEqual(again, .loaded)
        XCTAssertEqual(b.state(of: "asks")?.isCrashed, false)
        XCTAssertEqual(b.state(of: "still")?.isCrashed, true, "only the one that was opened again")
        XCTAssertFalse(b.view(for: "asks") === views[1])
        XCTAssertEqual(proxies.listeners.count, 7)
        b.closeAll()
    }

    @MainActor private final class LoadError: NSObject, WKNavigationDelegate {
        var code = 0
        func webView(_ w: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: any Error) { code = (error as NSError).code }
        func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) { decisionHandler(.allow) }
    }

    /// The first proxy's death is already on its way to the main queue when closeAll and a new open come.
    func testTheDeathOfAnOlderProxyDoesNotTouchTheNewer() async throws {
        let (_, _, _, proxies, b) = try ownSetup()
        var lines: [String] = []
        let first = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(first, .loaded)
        b.note = { lines.append([$0, $1].compactMap(\.self).joined(separator: ": ")) }
        proxies.listener(0)?.cancel()
        usleep(500_000)   // on purpose: the main queue is held, the proxy's own is not
        b.closeAll()
        let next = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(next, .loaded)
        await settle()
        XCTAssertEqual(b.state(of: "a")?.isCrashed, false)
        XCTAssertEqual(proxies.listeners.count, 4)
        XCTAssertFalse(lines.contains { $0.contains("proxy ended") }, "\(lines)")
        b.closeAll()
    }

    /// The open that runs holds WebBlocks, so it goes on to its answer; then everything goes.
    func testWebBlocksDroppedWhileTheProxyStarts() async throws {
        let net = try server(), proxies = WebTestProxies(to: net), gate = Gate()
        var b: WebBlocks? = blocks(proxies.parts)
        b?.startProxy = { await gate.pass(); return try await $0.start() }
        let dropped = WebWeak(b), open = Task { [b] in await b?.open("a", Self.internet + "/one") }
        let entered = await until { gate.holds }
        XCTAssertTrue(entered)
        b = nil
        gate.open()
        let state = await open.value
        XCTAssertEqual(state, .loaded)
        let gone = await until { dropped.object == nil && proxies.areOver }
        XCTAssertTrue(gone, "blocks \(dropped.object == nil), listeners \(proxies.listeners.map(\.state))")
    }

    /// One view is let go of, the other one held, as a pane may.
    func testWebBlocksDroppedWithOpenBlocksStopsTheProxyAndEndsThePages() async throws {
        let proxies = WebTestProxies(to: try server())
        var b: WebBlocks? = blocks(proxies.parts)
        _ = await b?.open("a", Self.internet + "/one")
        _ = await b?.open("b", Self.internet + "/one")
        let dropped = WebWeak(b), view = WebWeak(b?.view(for: "a")), held = try XCTUnwrap(b?.view(for: "b") as? WebBlockView)
        XCTAssertTrue(view.object != nil)
        b = nil
        let gone = await until { dropped.object == nil && view.object == nil && proxies.areOver }
        XCTAssertTrue(gone, "blocks \(dropped.object == nil), view \(view.object == nil), listeners \(proxies.listeners.map(\.state))")
        let over = await until { held.url == nil && !held.isLoading }   // WebKit forgets the address with the page's process
        XCTAssertTrue(over, "the held page runs on")
    }

    // MARK: a proxy of the test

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

    /// Never without them: macOS then shows its own "Proxy Authentication Required" on the screen, whatever the delegate answers.
    func testTheProxyGetsItsUserNameAndPassword() async throws {
        let site = WebTestSite(), proxy = try server(login: "prosper:word") { site.answer($0, $1) }
        site.page("/one", "<title>one</title>")
        let known = blocks(proxy.proxy)
        let opened = await known.open("a", Self.internet + "/one")
        XCTAssertEqual(opened, .loaded)
        let one = await titled(known, "a", "one")
        XCTAssertTrue(one)
        known.closeAll()
    }
}
