import Network
@testable import ProsperWebBlock
import XCTest

/// #2922: a port with a list of names, and the landing that makes the list smaller. Loopback sockets and made-up names only.
extension WebProxyTests {
    private static let both: Set<String> = ["page.test", "sign.test"]

    /// `r.at` is the block's own port, so every helper asks there.
    private func listed(_ names: Set<String>?, _ change: (inout WebProxy.Limits) -> Void = { _ in }) async throws -> (Rig, WebProxyPort) {
        let r = try await rig(change)
        r.world.name("sign.test", ["198.51.100.2"])
        r.world.name("other.test", ["198.51.100.3"])
        let port = try await r.proxy.openPort(names: names) { _ in }
        return (Rig(proxy: r.proxy, at: port.at, world: r.world, server: r.server), port)
    }
    private func tunnel(to host: String, _ r: Rig) async throws -> (Wire, Wire) {
        let c = client(r.at)
        c.send(head(host + ":443", r.at))
        let status = await c.status()
        XCTAssertEqual(status, 200, host)
        return (c, try await r.server.next())
    }
    private func talks(_ t: (Wire, Wire), _ what: String, line: UInt = #line) async {
        t.0.send("ping"); t.1.send("pong")
        let far = await t.1.text(4), near = await t.0.text(4)
        XCTAssertEqual([far, near], ["ping", "pong"], what, line: line)
    }

    func testAPortWithAListTakesOnlyItsNamesOnPort443() async throws {
        let (r, port) = try await listed(["page.test", "localhost", "127.0.0.1", "dot.test."])
        for target in ["other.test:443", "page.test:80", "page.test:8443", "page.test.:443", "dot.test.:443", "a.page.test:443", "page.test.other.test:443",
                       "xpage.test:443", "page.tes:443", "test:443", "localhost:443", "127.0.0.1:443"] {
            let status = await ask(target, r)
            XCTAssertEqual(status, 403, target)
        }
        XCTAssertEqual(r.world.asked, [])
        XCTAssertEqual(r.world.dialled, [])
        XCTAssertTrue(port.trouble(with: "other.test") == nil, "a name that was refused is not kept")
        let status = await ask("PAGE.test:443", r)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(r.world.dialled, ["198.51.100.1 443"])
        for text in ["\(port)", String(reflecting: port), "\(port.names)", String(reflecting: port.names)] {
            XCTAssertFalse(text.contains("page.test"), text)
        }
    }

    func testAPortWithoutAListTakesEveryNameAndPort() async throws {
        let (r, _) = try await listed(nil)
        for target in ["page.test:80", "sign.test:443", "other.test:8443"] {
            let status = await ask(target, r)
            XCTAssertEqual(status, 200, target)
        }
        XCTAssertEqual(r.world.dialled, ["198.51.100.1 80", "198.51.100.2 443", "198.51.100.3 8443"])
    }

    func testAnEmptyListTakesNothing() async throws {
        let (r, _) = try await listed([])
        let status = await ask("page.test:443", r)
        XCTAssertEqual(status, 403)
        XCTAssertEqual(r.world.asked, [])
    }

    /// The other port is another block's, open to the same host.
    func testALandingCutsTheTunnelsToTheNamesThatGoAndNoOther() async throws {
        let (r, port) = try await listed(Self.both)
        let elsewhere = try await r.proxy.openPort(names: Self.both) { _ in }
        let other = Rig(proxy: r.proxy, at: elsewhere.at, world: r.world, server: r.server)
        let sign = try await tunnel(to: "sign.test", r), page = try await tunnel(to: "page.test", r), theirs = try await tunnel(to: "sign.test", other)
        await talks(sign, "before")
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertEqual(cut, 1)
        XCTAssertEqual(r.proxy.openConnections, 2)
        sign.0.send("late")
        let far = await sign.1.rest(), near = await sign.0.rest()
        XCTAssertEqual([far, near], ["", ""], "nothing passes after it, either way")
        await talks(page, "the page goes on")
        await talks(theirs, "another block goes on")
        let again = await ask("sign.test:443", r), more = await ask("page.test:443", r)
        XCTAssertEqual([again, more], [403, 200])
        XCTAssertEqual(r.world.asked.filter { $0 == "sign.test" }.count, 2, "no lookup after the landing")
    }

    func testADialHeldOverALandingIsCut() async throws {
        let (r, port) = try await listed(Self.both)
        r.world.road("198.51.100.2", .silent)
        let c = client(r.at)
        c.send(head("sign.test:443", r.at))
        try await until("it dials") { r.world.dialled.count == 1 }
        let far = try await r.server.next()
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertEqual(cut, 1)
        XCTAssertEqual(r.proxy.places, 0)
        let answer = await c.rest()
        XCTAssertEqual(answer, "", "not a 200, and no second question for the password")
        _ = await far.rest()   // ends, or this row runs into the patience of its read
        try await gone(r)
    }

    func testALookupHeldOverALandingDialsNothing() async throws {
        let (r, port) = try await listed(Self.both)
        r.world.holdLookups = true
        let c = client(r.at)
        c.send(head("sign.test:443", r.at))
        try await until("it looks the name up") { r.world.asked.count == 1 }
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertEqual(cut, 1)
        r.world.answerHeldLookups()
        let answer = await c.rest()
        XCTAssertEqual(answer, "")
        try await gone(r)
        XCTAssertEqual(r.world.dialled, [])
    }

    /// The list alone changes here, without the cut: what a cut that missed one would leave.
    func testTheListIsAskedAgainJustBeforeThe200() async throws {
        let (r, port) = try await listed(Self.both)
        r.world.holdLookups = true
        let c = client(r.at)
        c.send(head("sign.test:443", r.at) + "early")
        try await until("it looks the name up") { r.world.asked.count == 1 }
        port.names.narrow(to: ["page.test"])
        r.world.answerHeldLookups()
        let status = await c.status(), far = try await r.server.next()
        XCTAssertEqual(status, 403)
        let got = await far.rest()
        XCTAssertEqual(got, "", "no byte of the page passes")
        XCTAssertEqual(r.world.dialled.count, 1)
    }

    /// To cut one here could make macOS ask the person for the password.
    func testAConnectionInItsPasswordStepIsLeftAloneAndAskedAfterIt() async throws {
        let (r, port) = try await listed(Self.both)
        let sign = client(r.at), page = client(r.at), half = client(r.at)
        sign.send("CONNECT sign.test:443 HTTP/1.1\r\n\r\n")
        page.send("CONNECT page.test:443 HTTP/1.1\r\n\r\n")
        let asked = await [sign.status(), page.status()]
        XCTAssertEqual(asked, [407, 407])
        half.send("CONNECT sign.test:443 HTTP/1.1\r\n")
        try await until("all three are here") { r.proxy.openConnections == 3 }
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertEqual(cut, 0)
        XCTAssertEqual(r.proxy.openConnections, 3)
        half.send("\r\n")
        let first = await half.status()
        XCTAssertEqual(first, 407)
        for c in [sign, half] { c.send(head("sign.test:443", r.at)) }
        page.send(head("page.test:443", r.at))
        let after = await [sign.status(), half.status(), page.status()]
        XCTAssertEqual(after, [403, 403, 200])
        XCTAssertEqual(r.world.asked, ["page.test"])
    }

    /// One place: a tunnel has it, and two wait in line. The place that the cut frees must not go to a name that goes too.
    func testThoseInLineForANameThatGoesAreNeverLookedUp() async throws {
        let (r, port) = try await listed(Self.both) { $0.connections = 1; $0.silent = 60; $0.place = 60 }
        let open = try await tunnel(to: "sign.test", r)
        let sign = client(r.at), page = client(r.at)
        sign.send(head("sign.test:443", r.at))
        try await until("one in line") { r.proxy.inLine == 1 }
        page.send(head("page.test:443", r.at))
        try await until("two in line") { r.proxy.inLine == 2 }
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertEqual(cut, 2)
        let status = await page.status(), rest = await [sign.rest(), open.0.rest()]
        XCTAssertEqual(status, 200)
        XCTAssertEqual(rest, ["", ""])
        XCTAssertEqual(r.world.asked, ["sign.test", "page.test"])
    }

    func testTwoLandingsInARow() async throws {
        let (r, port) = try await listed(["page.test", "sign.test", "other.test"])
        let page = try await tunnel(to: "page.test", r)
        _ = try await tunnel(to: "sign.test", r)
        _ = try await tunnel(to: "other.test", r)
        var cut = await [port.narrow(to: Self.both)]
        XCTAssertEqual(r.proxy.openConnections, 2)
        async let one = port.narrow(to: ["page.test"])
        async let two = port.narrow(to: ["page.test"])
        cut += await [one + two]
        cut += await [port.narrow(to: ["page.test"])]
        XCTAssertEqual(cut, [1, 1, 0], "each connection is cut once")
        await port.narrow(to: ["page.test", "sign.test", "new.test"])
        for target in ["sign.test:443", "new.test:443"] {
            let status = await ask(target, r)
            XCTAssertEqual(status, 403, "a landing brings no name in: \(target)")
        }
        await talks(page, "the page goes on")
    }

    func testConnectionsThatEndByThemselvesDuringTheCut() async throws {
        let (r, port) = try await listed(Self.both)
        var open: [(Wire, Wire)] = []
        for _ in 0..<12 { open.append(try await tunnel(to: "sign.test", r)) }
        for (n, t) in open.enumerated() {
            if n % 4 == 0 { t.0.c.cancel() }
            if n % 4 == 1 { t.1.c.cancel() }
            if n % 4 == 2 { t.0.send("bye", fin: true) }
        }
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertTrue((3...12).contains(cut), "\(cut)")
        XCTAssertEqual(r.proxy.places, 0)
        try await gone(r)
        let page = try await tunnel(to: "page.test", r)
        await talks(page, "the port goes on")
    }

    /// The proxy's queue stands still while the port closes and a connection comes in, so that one is taken up without its port.
    func testAConnectionThatArrivesWhileThePortClosesStillMeetsTheList() async throws {
        let world = World(1), hold = DispatchSemaphore(value: 0)
        var parts = world.parts()
        let answer = parts.resolve
        parts.resolve = { name, done in
            if name == "page.test" { _ = hold.wait(timeout: .now() + 10) }
            answer(name, done)
        }
        let proxy = WebProxy(parts: parts)
        addTeardownBlock { hold.signal(); proxy.stop() }
        _ = try await proxy.start()
        let port = try await proxy.openPort(names: ["page.test"]) { _ in }
        let first = client(port.at)
        first.send(head("page.test:443", port.at))
        try await until("the queue stands still") { !world.asked.isEmpty || first.c.state == .ready }
        try await pause(0.2)
        port.close()
        let late = client(port.at)
        late.send(head("other.test:443", port.at))
        try await until("it is connected") { late.c.state == .ready }
        try await pause(0.2)
        hold.signal()
        let status = await late.status()
        XCTAssertTrue([0, 403].contains(status), "\(status); 0: the closed port reset it")
        XCTAssertFalse(world.asked.contains("other.test"))
    }

    /// #2921: the end of a sign-in, in one call; also twice, and after `close()`.
    func testTheCutOfAPortEndsItsTunnelsAndThePort() async throws {
        let (r, port) = try await listed(Self.both)
        let elsewhere = try await r.proxy.openPort(names: Self.both) { _ in }
        let other = Rig(proxy: r.proxy, at: elsewhere.at, world: r.world, server: r.server)
        let sign = try await tunnel(to: "sign.test", r), page = try await tunnel(to: "page.test", r), theirs = try await tunnel(to: "page.test", other)
        port.cut()
        XCTAssertEqual(port.names.now, [])
        let rest = await [sign.0.rest(), sign.1.rest(), page.0.rest(), page.1.rest()]
        XCTAssertEqual(rest, ["", "", "", ""])
        try await until("the port is over") { port.isOver }
        port.cut()
        await talks(theirs, "another block goes on")
        elsewhere.close()
        elsewhere.cut()
        let last = await [theirs.0.rest(), theirs.1.rest()]
        XCTAssertEqual(last, ["", ""])
        try await gone(r)
    }

    /// `close()` leaves the tunnels open, and a landing still reaches them. After `stop()` there is nothing left to cut.
    func testALandingAfterThePortClosedAndAfterTheProxyStopped() async throws {
        let (r, port) = try await listed(Self.both)
        let sign = try await tunnel(to: "sign.test", r), page = try await tunnel(to: "page.test", r)
        port.close()
        let cut = await port.narrow(to: ["page.test"])
        XCTAssertEqual(cut, 1)
        let rest = await sign.0.rest()
        XCTAssertEqual(rest, "")
        await talks(page, "the page goes on")
        r.proxy.stop()
        let none = await port.narrow(to: [])
        XCTAssertEqual(none, 0)
    }
}
