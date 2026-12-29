import Darwin
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3295: a localhost link in a session of another Mac opens at the IPv4 address dch connects to, never at dch's label.
/// Fakes only: the lookup, the wait and this Mac's own addresses are seams; no resolver, no interface, no dch, no browser.
@MainActor
final class RemoteWebLinkTests: XCTestCase {
    typealias Host = AgentRemoteList.Host
    typealias IPv4 = RemoteWebLink.IPv4

    /// Lookups and waits stand still until the row answers them.
    @MainActor final class FakeNet {
        var asked: [(name: String, done: @Sendable ([IPv4]) -> Void)] = []
        var waits: [(time: TimeInterval, work: @MainActor () -> Void)] = []
        var own: Set<IPv4>? = []

        func install() {
            RemoteWebLink.net = .init(lookup: { [unowned self] in asked.append(($0, $1)) },
                                      after: { [unowned self] in waits.append(($0, $1)) }, own: { [unowned self] in own })
        }
        func answer(_ i: Int = 0, _ found: String...) {
            guard asked.indices.contains(i) else { return XCTFail("no lookup \(i)") }
            asked[i].done(found.map { RemoteWebLinkTests.ip($0) })
        }
        func limit(_ i: Int = 0) {
            guard waits.indices.contains(i) else { return XCTFail("no wait \(i)") }
            waits[i].work()
        }
    }

    static func ip(_ s: String) -> IPv4 {
        let v = s.split(separator: ".").compactMap { UInt32($0) }.reduce(UInt32(0)) { ($0 << 8) | ($1 & 0xff) }
        return IPv4(value: v)
    }
    static func host(_ addr: String?, stale: Bool = false) -> Host { Host(host: "studio", stale: stale, groups: nil, addr: addr) }

    /// One of the two callers, a terminal or an X-ray panel, with what it opened and said.
    @MainActor final class Way {
        let name: String, net = FakeNet()
        var entry: Host?
        var opened: [String] = [], said: [String] = []
        var click: (String) -> Void = { _ in }
        var close: () -> Void = {}
        init(_ name: String, _ entry: Host?) { (self.name, self.entry) = (name, entry); net.install() }
    }

    /// `body` once by each caller. `label`: dch's for the Mac.
    private func both(_ entry: Host?, label: String = "studio", _ body: (Way) throws -> Void) rethrows {
        do {
            let w = Way("terminal", entry), r = RemoteImagePasteTests.Rows(AgentSessionKey(dir: "@" + label, name: "api"))
            defer { r.tearDown() }
            r.rig.c.openURL = { w.opened.append($0.absoluteString) }
            r.rig.c.announce = { w.said.append($0) }
            r.rig.c.remoteEntry = { $0 == label ? w.entry : nil }
            w.click = { r.rig.c.open($0) }
            w.close = { r.rig.c.attach(nil) }
            try body(w)
        }
        let w = Way("xray", entry), p = XrayPanelModel(target: XrayTarget(name: label + ":api", dir: nil), tab: .tasks)
        var isOpen = true
        p.otherMac = { label }
        p.openURL = { w.opened.append($0.absoluteString) }
        p.say = { w.said.append($0) }
        p.remotePlace = .init(entry: { $0 == label ? w.entry : nil }, isOpen: { isOpen })
        w.click = { if let u = URL(string: $0) { p.openSessionLink(u) } }
        w.close = { isOpen = false }
        try body(w)
    }

    private static let link = "http://localhost:3000/x"
    private static let good = "http://100.64.0.7:3000/x", openedGood = "Opened http://100.64.0.7:3000/x on studio"
    private static func no(_ why: String) -> String { why + " Nothing was opened." }
    private static let unknown = no("The address of studio is not known: it is not connected right now, or dch here or on that Mac is too old.")
    private static let stale = no("studio is not connected right now.")
    private static let thisMac = no("The address of studio belongs to this Mac.")
    private static let unusable = no("The address of studio is not one that a link can open at.")
    private static let missing = no("The address of studio was not found.")
    private static let late = no("Looking up the address of studio took too long.")
    private static let changed = no("The address of studio changed just now.")

    // MARK: The entry

    func testNoAddressAndAStaleEntryOpenNothingAndAskNobody() {
        for (entry, line) in [(nil, Self.unknown), (Self.host(nil), Self.unknown), (Self.host("100.64.0.7", stale: true), Self.stale),
                              (Self.host("studio.example", stale: true), Self.stale), (Self.host(nil, stale: true), Self.stale)] as [(Host?, String)] {
            both(entry) { w in
                w.click(Self.link)
                XCTAssertEqual(w.opened, [], w.name)
                XCTAssertEqual(w.said, [line], w.name)
                XCTAssertEqual(w.net.asked.count, 0, w.name)
            }
        }
    }

    func testAnIPv4AddressOpensAtOnceAndKeepsThePlace() {
        for (link, want) in [(Self.link, Self.good), ("http://localhost", "http://100.64.0.7"),
                             ("https://user:password@localhost:8443/a%20b/c?q=1&r=%2F#part", "https://100.64.0.7:8443/a%20b/c?q=1&r=%2F#part"),
                             ("http://user@127.0.0.1/x", "http://100.64.0.7/x"), ("http://[::1]:5173/x", "http://100.64.0.7:5173/x")] {
            both(Self.host("100.64.0.7")) { w in
                w.click(link)
                XCTAssertEqual(w.opened, [want], w.name)
                XCTAssertEqual(w.said, ["Opened \(want) on studio"], w.name)
                XCTAssertTrue(w.net.asked.isEmpty && w.net.waits.isEmpty, "on the click's own turn")
            }
        }
    }

    func testAnIPv6AddressOpensNothing() {
        for a in ["fd7a:115c:a1e0::7", "::1", "2001:db8::1", "::ffff:100.64.0.7", "studio:8771"] {
            both(Self.host(a)) { w in
                w.click(Self.link)
                XCTAssertEqual(w.opened, [], a)
                XCTAssertEqual(w.said, [Self.unusable], a)
                XCTAssertEqual(w.net.asked.count, 0, a)
            }
        }
    }

    /// Whatever dch calls the Mac, the link opens at `addr`; without one, nowhere.
    func testTheLabelIsNeverAnAddress() {
        for label in ["studio", "mini", "other.example", "127.0.0.1", "localhost", "my mac", "sam@studio", "10.0.0.9", "fd7a::1"] {
            both(Self.host("100.64.0.7"), label: label) { w in
                w.click(Self.link)
                XCTAssertEqual(w.opened, [Self.good], label)
            }
            both(Self.host(nil), label: label) { w in
                w.click(Self.link)
                XCTAssertEqual(w.opened, [], label)
                XCTAssertEqual(w.net.asked.count, 0, "\(label): nor is it looked up")
                XCTAssertEqual(w.said.count, 1, label)
            }
        }
    }

    func testEveryOtherLinkOpensAsWrittenAndAsksNothing() {
        for link in ["http://studio:3000/x", "http://100.64.0.7:3000/", "https://user:pw@example.com/a", "http://10.0.0.7/"] {
            for entry in [nil, Self.host("100.64.0.7"), Self.host("studio.example", stale: true)] {
                both(entry) { w in
                    w.net.own = nil
                    w.click(link)
                    XCTAssertEqual(w.opened, [link], w.name)
                    XCTAssertEqual(w.said, [], w.name)
                    XCTAssertTrue(w.net.asked.isEmpty && w.net.waits.isEmpty, w.name)
                }
            }
        }
    }

    // MARK: What is refused

    private static let ranges: [(first: String, last: String, line: String)] = [
        ("0.0.0.0", "0.0.0.0", thisMac), ("0.0.0.1", "0.255.255.255", unusable), ("127.0.0.0", "127.255.255.255", thisMac),
        ("169.254.0.0", "169.254.255.255", unusable), ("224.0.0.0", "239.255.255.255", unusable), ("240.0.0.0", "255.255.255.255", unusable),
    ]

    func testEachRefusedRangeAtBothEndsAndOneStepOutside() {
        for r in Self.ranges {
            for a in [r.first, r.last] {
                both(Self.host(a)) { w in
                    w.click(Self.link)
                    XCTAssertEqual(w.opened, [], a)
                    XCTAssertEqual(w.said, [r.line], a)
                }
                both(Self.host("studio.example")) { w in
                    w.click(Self.link)
                    w.net.answer(0, a)
                    XCTAssertEqual(w.opened, [], "from a name: \(a)")
                    XCTAssertEqual(w.said, [r.line], a)
                }
            }
        }
        for a in ["1.0.0.0", "126.255.255.255", "128.0.0.0", "169.253.255.255", "169.255.0.0", "223.255.255.255", "10.0.0.7", "192.168.1.7", "100.64.0.7"] {
            both(Self.host(a)) { w in
                w.click(Self.link)
                XCTAssertEqual(w.opened, ["http://\(a):3000/x"])
            }
        }
    }

    func testThisMacsOwnAddressOpensNothing() {
        for own in ["100.64.0.7", "192.168.1.7"] {
            both(Self.host(own)) { w in
                w.net.own = [Self.ip("10.0.0.1"), Self.ip(own)]
                w.click(Self.link)
                w.entry = Self.host("studio.example")
                w.click(Self.link)
                w.net.answer(0, own)
                XCTAssertEqual(w.opened, [])
                XCTAssertEqual(w.said, [Self.thisMac, Self.thisMac])
                w.net.own = [Self.ip("10.0.0.1")]   // it moved: read at each click
                w.entry = Self.host(own)
                w.click(Self.link)
                XCTAssertEqual(w.opened, ["http://\(own):3000/x"])
            }
        }
        both(Self.host("100.64.0.7")) { w in
            w.net.own = nil
            w.click(Self.link)
            XCTAssertEqual(w.opened, [], "they cannot be read")
            XCTAssertEqual(w.said, [Self.no("Prosper could not check the address of studio.")])
        }
    }

    // MARK: A name

    /// Only what `text` writes is an address; the resolver may read the others in its own way.
    func testEveryOtherSpellingIsANameAndOpensAsAnAddress() {
        for name in ["studio", "studio.example", "127.1", "0x7f.1", "1681915911", "0100.64.0.7", "100.64.0.07", "100.64.0.7."] {
            both(Self.host(name)) { w in
                w.click(Self.link)
                XCTAssertEqual(w.net.asked.map(\.name), [name])
                XCTAssertEqual(w.net.waits.map(\.time), [3])
                XCTAssertTrue(w.opened.isEmpty && w.said.isEmpty, "nothing before the answer")
                w.net.answer(0, "100.64.0.7", "10.0.0.7")
                XCTAssertEqual(w.opened, [Self.good], "the first, as an address")
                XCTAssertEqual(w.said, [Self.openedGood])
                w.net.limit()
                XCTAssertEqual(w.said, [Self.openedGood], "the limit after the answer says nothing")
            }
        }
    }

    func testOneRefusedAnswerAmongGoodOnesOpensNothing() {
        for (found, line) in [(["100.64.0.7", "127.0.0.1"], Self.thisMac), (["127.0.0.1", "100.64.0.7"], Self.thisMac),
                              (["100.64.0.7", "169.254.1.1"], Self.unusable), (["100.64.0.7", "10.0.0.1"], Self.thisMac)] {
            both(Self.host("studio.example")) { w in
                w.net.own = [Self.ip("10.0.0.1")]
                w.click(Self.link)
                w.net.asked.last?.done(found.map(Self.ip))
                XCTAssertEqual(w.opened, [], "\(found)")
                XCTAssertEqual(w.said, [line], "\(found)")
            }
        }
    }

    func testNoAnswerAndALateOneOpenNothing() {
        both(Self.host("studio.example")) { w in
            w.click(Self.link)
            w.net.answer()
            XCTAssertEqual(w.said, [Self.missing])
            w.click(Self.link)
            w.net.limit(1)
            XCTAssertEqual(w.said, [Self.missing, Self.late])
            w.net.answer(1, "100.64.0.7")
            XCTAssertEqual(w.opened, [])
            XCTAssertEqual(w.said.count, 2, "a late answer is dropped")
        }
    }

    func testTheEntryIsReadAgainAfterTheLookup() {
        for (now, line) in [(Self.host("other.example"), Self.changed), (Self.host("100.64.0.7"), Self.changed), (Self.host("studio.example", stale: true), Self.stale),
                            (Self.host(nil), Self.unknown), (nil, Self.unknown)] as [(Host?, String)] {
            both(Self.host("studio.example")) { w in
                w.click(Self.link)
                w.entry = now
                w.net.answer(0, "100.64.0.7")
                XCTAssertEqual(w.opened, [])
                XCTAssertEqual(w.said, [line])
            }
        }
    }

    func testAPaneClosedMeanwhileOpensAndSaysNothing() {
        both(Self.host("studio.example")) { w in
            w.click(Self.link)
            w.click(Self.link)
            w.close()
            w.net.answer(0, "100.64.0.7")
            w.net.limit(1)
            XCTAssertEqual(w.opened, [], w.name)
            XCTAssertEqual(w.said, [], w.name)
        }
    }

    func testEachClickOpensOnce() {
        both(Self.host("studio.example")) { w in
            w.click("http://localhost:3000/a")
            w.click("http://localhost:3000/b")
            w.net.answer(1, "100.64.0.7")
            w.net.answer(0, "100.64.0.7")
            w.net.answer(0, "100.64.0.7")
            w.net.limit(0)
            w.net.limit(1)
            XCTAssertEqual(w.opened, ["http://100.64.0.7:3000/b", "http://100.64.0.7:3000/a"])
            XCTAssertEqual(w.said.count, 2)
        }
    }

    // MARK: The resolver and the interfaces, by a fake of each

    /// Off the main thread, for IPv4 alone; an IPv6 answer that comes all the same is left out.
    func testTheLookupIsForIPv4AndRunsOffTheMainThread() {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var families: [Int32] = [], onMain: [Bool] = [], found: [[String]] = []
        }
        let seen = Seen()
        func look(_ status: Int32, _ list: [(Int32, String)]) {
            let done = expectation(description: "answered")
            RemoteWebLink.lookUp("studio.example", resolve: { _, hints, out in
                seen.lock.withLock { seen.families.append(hints.ai_family); seen.onMain.append(Thread.isMainThread) }
                out = Self.addresses(list)
                return status
            }, free: { Self.free($0) }, done: { found in
                seen.lock.withLock { seen.found.append(found.map(\.text)) }
                done.fulfill()
            })
            wait(for: [done], timeout: 10)
        }
        look(0, [(AF_INET6, "fd7a::7"), (AF_INET, "100.64.0.7"), (AF_INET, "10.0.0.7")])
        look(0, [(AF_INET6, "fd7a::7")])
        look(0, [])
        look(EAI_NONAME, [])
        seen.lock.withLock {
            XCTAssertEqual(seen.families, Array(repeating: AF_INET, count: 4))
            XCTAssertEqual(seen.onMain, Array(repeating: false, count: 4))
            XCTAssertEqual(seen.found, [["100.64.0.7", "10.0.0.7"], [], [], []])
        }
    }

    func testTheOwnAddressesAreTheIPv4OnesOfEveryInterface() {
        var nodes: [UnsafeMutablePointer<ifaddrs>] = []
        for a in [(AF_INET, "127.0.0.1"), (AF_INET6, "fd7a::7"), nil, (AF_INET, "100.64.0.9")] as [(Int32, String)?] {
            let n = UnsafeMutablePointer<ifaddrs>.allocate(capacity: 1)
            n.initialize(to: ifaddrs())
            n.pointee.ifa_addr = a.map { Self.address($0.0, $0.1) }
            nodes.last?.pointee.ifa_next = n
            nodes.append(n)
        }
        defer { for n in nodes { n.pointee.ifa_addr.map { UnsafeMutableRawPointer($0).deallocate() }; n.deallocate() } }
        var freed = 0
        XCTAssertEqual(RemoteWebLink.ownAddresses(read: { $0 = nodes.first; return 0 }, free: { _ in freed += 1 }),
                       [Self.ip("127.0.0.1"), Self.ip("100.64.0.9")])
        XCTAssertEqual(freed, 1)
        XCTAssertTrue(RemoteWebLink.ownAddresses(read: { _ in -1 }, free: { _ in freed += 1 }) == nil)
        XCTAssertEqual(freed, 1)
    }

    nonisolated private static func address(_ family: Int32, _ text: String) -> UnsafeMutablePointer<sockaddr> {
        let p = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<sockaddr_in6>.size, alignment: 8)
        if family == AF_INET {
            var a = sockaddr_in()
            (a.sin_len, a.sin_family) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(family))
            inet_pton(family, text, &a.sin_addr)
            p.initializeMemory(as: sockaddr_in.self, to: a)
        } else {
            var a = sockaddr_in6()
            (a.sin6_len, a.sin6_family) = (UInt8(MemoryLayout<sockaddr_in6>.size), sa_family_t(family))
            inet_pton(family, text, &a.sin6_addr)
            p.initializeMemory(as: sockaddr_in6.self, to: a)
        }
        return p.assumingMemoryBound(to: sockaddr.self)
    }
    nonisolated private static func addresses(_ list: [(Int32, String)]) -> UnsafeMutablePointer<addrinfo>? {
        var next: UnsafeMutablePointer<addrinfo>?
        for (family, text) in list.reversed() {
            let n = UnsafeMutablePointer<addrinfo>.allocate(capacity: 1)
            n.initialize(to: addrinfo())
            (n.pointee.ai_family, n.pointee.ai_addr, n.pointee.ai_next) = (family, address(family, text), next)
            next = n
        }
        return next
    }
    nonisolated private static func free(_ first: UnsafeMutablePointer<addrinfo>) {
        var n: UnsafeMutablePointer<addrinfo>? = first
        while let now = n {
            n = now.pointee.ai_next
            UnsafeMutableRawPointer(now.pointee.ai_addr).deallocate()
            now.deallocate()
        }
    }

    // MARK: The list

    func testTheParserTakesAHostNameOrAnAddressOnly() throws {
        func read(_ v: String) throws -> String? {
            let list = try XCTUnwrap(AgentRemoteList.parse(Data(#"{"sessions":[],"hosts":[{"host":"studio","addr":\#(v),"stale":false}]}"#.utf8)))
            XCTAssertEqual(list.hosts?.map(\.host), ["studio"], "a bad address never costs the host")
            return list.hosts?.first?.addr
        }
        for good in ["100.64.0.7", "studio", "Studio_2.example.com", "fd7a:115c:a1e0::7", String(repeating: "a", count: 253)] {
            XCTAssertEqual(try read("\"\(good)\""), good)
        }
        for bad in ["\"\"", "null", "7", "true", "[\"studio\"]", #""a b""#, #""sam@studio""#, #""studio/x""#, #""studio?x""#, #""[::1]""#, #""fe80::1%en0""#, #""st\u00fcdio""#,
                    #""a\nb""#, #""a\u0000b""#, "\"\(String(repeating: "a", count: 254))\""] {
            XCTAssertTrue(try read(bad) == nil, bad)
        }
    }

    private static func line(_ addr: String?, stale: Bool = false, activity: Int = 1_767_000_060) -> String {
        #"{"sessions":[{"name":"api","alias":"","host":"studio","state":"idle","stale":false,"activity":\#(activity)}],"hosts":[{"host":"studio""#
            + (addr.map { #","addr":"\#($0)""# } ?? "") + #","stale":\#(stale),"groups":[]}]}"# + "\n"
    }

    /// Through the window model, by both callers: a line with a new address only builds nothing and the next click has it.
    func testANewAddressAloneBuildsNothingAndTheNextClickUsesIt() throws {
        let (m, _, rig) = AgentWindowRemoteFollowTests().model([1, 307, 0])
        defer { m.close() }
        let net = FakeNet()
        net.install()
        let model = XrayPanels.model
        defer { XrayPanels.model = model }
        XrayPanels.model = { [weak m] _ in m }
        _ = AgentWindowD1Tests().fakeTerminal(m)
        var opened: [String] = []
        m.openURL = { opened.append($0.absoluteString) }
        m.terminal.openURL = { opened.append($0.absoluteString) }
        m.terminal.announce = { _ in }
        let child = try XCTUnwrap(rig.follows.last)
        let p = XrayPanelModel(target: XrayTarget(name: "studio:api", dir: nil), tab: .tasks)
        XrayPanels().wire(p, m.layout.focused)
        let url = try XCTUnwrap(URL(string: Self.link))
        func click() -> [String] {
            opened = []
            p.openSessionLink(url)
            m.terminal.attach(RemoteImagePasteTests.remote)
            m.terminal.open(Self.link)
            return opened
        }
        XCTAssertEqual(click(), [], "the child has not spoken")
        child.send(Self.line("100.64.0.7"))
        XCTAssertEqual(click(), [Self.good, Self.good])
        XCTAssertEqual(m.terminal.notice, Self.openedGood)
        let (builds, refreshes) = (m.sectionBuilds, m.refreshes)
        child.send(Self.line("100.64.0.8"))
        XCTAssertTrue(m.sectionBuilds == builds && m.refreshes == refreshes, "nothing of the list is built or read again")
        XCTAssertEqual(click(), ["http://100.64.0.8:3000/x", "http://100.64.0.8:3000/x"])
        child.send(Self.line("100.64.0.9", activity: 1_767_000_120))
        XCTAssertEqual(m.sectionBuilds, builds, "with new times: re-aged only")
        XCTAssertEqual(click(), ["http://100.64.0.9:3000/x", "http://100.64.0.9:3000/x"])
        child.send(Self.line("100.64.0.10", stale: true))
        XCTAssertEqual(click(), [], "it moved: stale")
        child.send(Self.line(nil))
        XCTAssertEqual(click(), [], "no longer said: the one from before is not used")
        child.send(Self.line("100.64.0.7"))
        XCTAssertEqual(click(), [Self.good, Self.good])
        child.exit(1)
        XCTAssertEqual(click(), [], "no child runs: what it said last may be old")
    }

    /// The bare array says no address: one from before does not stay.
    func testTheBareArrayLeavesNoAddress() {
        var flow = AgentRemoteFlow()
        let r = AgentSidebar.Remote(host: "studio", name: "api", alias: "", stale: false, cwd: nil, state: .idle)
        let whole = AgentRemoteList(rows: [r], hosts: [Self.host("100.64.0.7")])
        let shown = flow.take(whole, first: true, shown: .init(rows: [], hosts: []))
        XCTAssertEqual(shown.hosts?.map(\.addr), ["100.64.0.7"])
        let bare = flow.take(.init(rows: [r], hosts: nil), first: false, shown: shown)
        XCTAssertEqual(bare.hosts?.map(\.host), ["studio"])
        XCTAssertEqual(bare.hosts?.map(\.addr), [nil])
    }

    func testAWindowClosedDuringTheLookupOpensNothing() throws {
        let (m, _, rig) = AgentWindowRemoteFollowTests().model([1, 307, 0])
        defer { m.close() }
        let net = FakeNet()
        net.install()
        let model = XrayPanels.model
        defer { XrayPanels.model = model }
        XrayPanels.model = { _ in m }   // as a window that is on its way out still answers
        _ = AgentWindowD1Tests().fakeTerminal(m)
        var opened: [String] = []
        m.openURL = { opened.append($0.absoluteString) }
        m.terminal.openURL = { opened.append($0.absoluteString) }
        m.terminal.announce = { _ in }
        try XCTUnwrap(rig.follows.last).send(Self.line("studio.example"))
        let p = XrayPanelModel(target: XrayTarget(name: "studio:api", dir: nil), tab: .tasks)
        XrayPanels().wire(p, m.layout.focused)
        for closes in [false, true] {
            opened = []
            net.asked = []
            p.openSessionLink(try XCTUnwrap(URL(string: Self.link)))
            m.terminal.attach(RemoteImagePasteTests.remote)
            m.terminal.open(Self.link)
            XCTAssertEqual(net.asked.map(\.name), ["studio.example", "studio.example"])
            if closes { m.close() }
            for a in net.asked { a.done([Self.ip("100.64.0.7")]) }
            XCTAssertEqual(opened, closes ? [] : [Self.good, Self.good])
        }
    }

    override func tearDown() async throws { RemoteWebLink.net = .system }

    /// Under XCTest the product's own seams touch nothing.
    func testTheProductsSeamsAreOffInRows() {
        final class Found: @unchecked Sendable { var all: [[IPv4]] = [] }
        let found = Found()
        RemoteWebLink.Net.system.lookup("studio.example") { found.all.append($0) }   // at once, on this thread
        XCTAssertEqual(found.all, [[]])
        XCTAssertTrue(RemoteWebLink.Net.system.own() == nil)
    }
}
