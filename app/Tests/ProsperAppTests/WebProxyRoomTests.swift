import AppKit
import Darwin
import XCTest
@testable import ProsperWebBlock

/// #2845: real pages of several workers that open in the same instant, through the proxy WebBlocks starts itself. Every name
/// leads to one server of this test.
@MainActor final class WebProxyRoomTests: WebBlockTestCase {
    /// Both ends of every connection live in this process.
    override func setUp() {
        super.setUp()
        var files = rlimit()
        getrlimit(RLIMIT_NOFILE, &files)
        if files.rlim_cur < 4096 { files.rlim_cur = min(4096, files.rlim_max); setrlimit(RLIMIT_NOFILE, &files) }
    }

    /// A page of 40 parts from 40 servers. Its title is "all" when each part came or failed.
    private func site() throws -> WebTestServer {
        try server { r, done in
            if r.path == "/p" { return DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done(.init()) } }
            let k = r.query("k"), parts = (0..<40).map { "<img src='http://h\($0)-\(k).example.test/p?\($0)-\(k)'>" }.joined()
            done(.init(type: "text/html", body: "<title>x</title>\(parts)<script>onload=()=>document.title='all'</script>"))
        }
    }

    func testTwelvePagesOfFortyServersAtOnceGetEveryPart() async throws {
        let s = try site(), b = blocks(WebTestProxies(to: s).parts), box = WebBox<WebProxy?>(nil)
        b.startProxy = { box.value = $0; return try await $0.start() }
        b.loadLimit = .seconds(120)   // the parts count here, not the time: a CI Mac had 209 of them after the usual 20 s
        let opens = (0..<12).map { n in Task { await b.open("b\(n)", "http://page\(n).example.test/?k=\(n)") } }
        for o in opens {
            let state = await o.value
            XCTAssertEqual(state, .loaded)
        }
        let most = WebBox(0)
        let all = await until(.seconds(30)) {
            most.value = max(most.value, box.value?.places ?? 0)
            return (0..<12).allSatisfy { b.state(of: "b\($0)")?.title == "all" }
        }
        XCTAssertTrue(all)
        // Each part once or more: one that was cut on a slow Mac is asked for again.
        XCTAssertEqual(Set(s.requests.filter { $0.path == "/p" }.map(\.target)).count, 480)
        XCTAssertLessThanOrEqual(most.value, 256)
        b.closeAll()
    }

    /// The first opens share the start of the proxy and of the rule list. Once all twelve failed (#2835), for a reason nobody
    /// wrote down: this row names it.
    func testTwelveOpensAtOnceOnFreshBlocks() async throws {
        let s = try server { _, done in done(.init(type: "text/html", body: "<title>x</title>")) }
        for round in 1...5 {
            let b = blocks(WebTestProxies(to: s).parts)
            let opens = (0..<12).map { n in Task { await b.open("b\(n)", "http://page\(n).example.test/") } }
            for o in opens {
                let state = await o.value
                XCTAssertEqual(state, .loaded, "round \(round)")
            }
            b.closeAll()
        }
    }

    func testAFailedOpenLogsItsReasonWithoutAnAddress() async throws {
        let here = try server(), away = here.url("/secret"), s = try server { r, done in
            if r.path == "/away" { done(.init(status: "302 Found", headers: ["Location: \(away)"])) }
        }
        let b = blocks(WebTestProxies(to: s).parts)
        var lines: [String] = []
        b.note = { lines.append([$0, $1].compactMap(\.self).joined(separator: ": ")) }
        _ = await b.open("a", Self.internet + "/away")
        b.loadLimit = .milliseconds(300)
        _ = await b.open("a", Self.internet + "/secret")
        XCTAssertEqual(lines, ["web block: a page failed: blocked: http://page.example.test",
                               "web block: a page failed: the page did not load in time: http://page.example.test"])
        b.closeAll()
    }
}
