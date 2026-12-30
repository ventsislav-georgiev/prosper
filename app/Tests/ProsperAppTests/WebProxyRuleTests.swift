import Foundation
import Network
@testable import ProsperWebBlock
import XCTest

/// #2819: the pure rules of the web block's proxy: which addresses are public, which hosts are names, which heads are taken.
final class WebProxyRuleTests: XCTestCase {
    private func address(_ s: String, file: StaticString = #filePath, line: UInt = #line) throws -> WebProxyAddress {
        try XCTUnwrap(WebProxyAddress(s), s, file: file, line: line)
    }

    func testEveryRefusedRangeAtItsEdges() throws {
        let refused = [
            "0.0.0.0", "0.255.255.255", "10.0.0.0", "10.255.255.255", "100.64.0.0", "100.127.255.255",
            "127.0.0.0", "127.0.0.1", "127.255.255.255", "169.254.0.0", "169.254.255.255", "172.16.0.0", "172.31.255.255",
            "192.0.0.0", "192.0.0.255", "192.168.0.0", "192.168.255.255", "198.18.0.0", "198.19.255.255",
            "224.0.0.0", "239.255.255.255", "240.0.0.0", "255.255.255.255",
            "::", "::1", "fc00::", "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "fe80::", "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "fec0::", "feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "ff00::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "2001::", "2001:0:ffff:ffff:ffff:ffff:ffff:ffff", "64:ff9b:1::", "64:ff9b:1:ffff:ffff:ffff:ffff:ffff",
            "::ffff:0:0:0", "::ffff:0:198.51.100.1", "::ffff:0:ffff:ffff",
        ]
        for a in refused { XCTAssertFalse(try address(a).isPublic, a) }
        let outside = [
            "1.0.0.0", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255", "128.0.0.0",
            "169.253.255.255", "169.255.0.0", "172.15.255.255", "172.32.0.0", "191.255.255.255", "192.0.1.0",
            "192.167.255.255", "192.169.0.0", "198.17.255.255", "198.20.0.0", "223.255.255.255",
            "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "fe00::", "fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "2001:1::", "64:ff9b:0:ffff:ffff:ffff:ffff:ffff", "64:ff9b:2::",
            "::fffe:ffff:ffff:ffff", "::ffff:1:0:0", "192.88.99.0", "192.88.99.255",
        ]
        for a in outside { XCTAssertTrue(try address(a).isPublic, a) }
    }

    func testAWrappedIPv4AddressIsJudgedByTheOneInside() throws {
        for (prefix, name) in [("::ffff:", "mapped"), ("::", "compatible"), ("64:ff9b::", "NAT64")] {
            for a in ["10.0.0.1", "127.0.0.1", "192.168.255.255", "255.255.255.255"] { XCTAssertFalse(try address(prefix + a).isPublic, name) }
            for a in ["198.51.100.1", "1.0.0.0"] { XCTAssertTrue(try address(prefix + a).isPublic, name) }
        }
        XCTAssertFalse(try address("2002:7f00:1::").isPublic)
        XCTAssertFalse(try address("2002:c0a8:101:1::1").isPublic)
        XCTAssertTrue(try address("2002:c633:6401::").isPublic)
    }

    func testAnOwnPublicAddressIsRefusedInEverySpelling() throws {
        let own = [WebProxyNetwork(try address("198.51.100.7")), WebProxyNetwork(try address("2001:db8::7"))]
        for a in ["198.51.100.7", "::ffff:198.51.100.7", "64:ff9b::198.51.100.7", "2002:c633:6407::1", "2001:db8::7"] {
            XCTAssertFalse(try address(a).isAllowed(own: own), a)
        }
        XCTAssertFalse(try address("198.51.100.7").isAllowed(own: [WebProxyNetwork(try address("::ffff:198.51.100.7"))]))
        for a in ["198.51.100.8", "2001:db8::8"] { XCTAssertTrue(try address(a).isAllowed(own: own), a) }
        XCTAssertFalse(try address("10.0.0.1").isAllowed(own: []))
    }

    func testEveryAddressOfAnOwnNetworkIsRefused() throws {
        let v6 = "ffff:ffff:ffff:ffff"
        let rows: [(own: String, mask: String, refused: [String], allowed: [String])] = [
            ("2001:db8:1:2::9", "\(v6)::", ["2001:db8:1:2::", "2001:db8:1:2::9", "2001:db8:1:2:\(v6)"],
             ["2001:db8:1:1:\(v6)", "2001:db8:1:3::", "198.51.100.1"]),
            ("198.51.101.9", "255.255.252.0",
             ["198.51.100.0", "198.51.101.9", "198.51.103.255", "::ffff:198.51.100.0", "64:ff9b::198.51.103.255", "2002:c633:6601::1"],
             ["198.51.99.255", "198.51.104.0", "::ffff:198.51.99.255", "64:ff9b::198.51.104.0", "2002:c633:6801::1", "2001:db8::1"]),
            ("198.51.100.9", "0.0.0.0", ["198.51.100.9"], ["198.51.100.8", "198.51.100.10", "203.0.113.1"]),
            ("2001:db8::9", "::", ["2001:db8::9"], ["2001:db8::8", "2001:db8::a"]),
            ("198.51.100.9", "255.0.255.0", ["198.51.100.9"], ["198.51.100.8", "198.7.100.9"]),
            ("2002:c633:6407::1", "ffff::", ["2002:c633:6501::1", "198.51.100.7"], ["198.51.101.1"]),
        ]
        for row in rows {
            let own = [WebProxyNetwork(try address(row.own), mask: try address(row.mask).bytes)]
            for a in row.refused { XCTAssertFalse(try address(a).isAllowed(own: own), "\(a) in \(row.own) \(row.mask)") }
            for a in row.allowed { XCTAssertTrue(try address(a).isAllowed(own: own), "\(a) not in \(row.own) \(row.mask)") }
        }
    }

    func testOnlyAWholeMaskMakesANetwork() throws {
        let v4 = try address("198.51.100.9"), v6 = try address("2001:db8::9")
        for (mask, bits) in [([255, 255, 252, 0], 22), ([128, 0, 0, 0], 1), ([255, 255, 255, 254], 31), ([255, 255, 255, 255], 32), ([0, 0, 0, 0], 32),
                             ([255, 0, 255, 0], 32), ([255, 253, 0, 0], 32), ([0, 255, 255, 255], 32), ([255, 255], 32), ([], 32)] as [([UInt8], Int)] {
            XCTAssertEqual(WebProxyNetwork(v4, mask: mask).bits, bits, "\(mask)")
            XCTAssertEqual(WebProxyNetwork(v4, mask: mask, pointToPoint: true).bits, 32, "\(mask)")
        }
        XCTAssertEqual(WebProxyNetwork(v4).bits, 32)
        XCTAssertEqual(WebProxyNetwork(v6).bits, 128)
        XCTAssertEqual(WebProxyNetwork(v6, mask: Array(repeating: 255, count: 8) + Array(repeating: 0, count: 8)).bits, 64)
        XCTAssertEqual(WebProxyNetwork(v6, mask: Array(repeating: 255, count: 16)).bits, 128)
    }

    /// As getifaddrs hands them out: a mask is cut after its last byte that is not zero, and what follows is not part of it.
    func testAnInterfaceIsReadWithItsCutMask() throws {
        func network(_ mask: [UInt8]?, flags: Int32) -> WebProxyNetwork? {
            var a: [UInt8] = [16, UInt8(AF_INET), 0, 0, 198, 51, 100, 9] + Array(repeating: 0, count: 8)
            var m = (mask ?? []) + Array(repeating: 0xff, count: 16)
            return a.withUnsafeMutableBytes { a in
                m.withUnsafeMutableBytes { m in
                    var i = ifaddrs()
                    i.ifa_flags = UInt32(flags)
                    i.ifa_addr = a.baseAddress?.assumingMemoryBound(to: sockaddr.self)
                    i.ifa_netmask = mask == nil ? nil : m.baseAddress?.assumingMemoryBound(to: sockaddr.self)
                    return WebProxyNetwork(i)
                }
            }
        }
        let cut: [UInt8] = [7, UInt8(AF_INET), 0, 0, 255, 255, 252]
        XCTAssertEqual(network(cut, flags: IFF_UP)?.bits, 22)
        XCTAssertEqual(network(cut, flags: 0)?.bits, 22, "an interface that is down counts")
        XCTAssertEqual(network(cut, flags: IFF_UP | IFF_POINTOPOINT)?.bits, 32)
        XCTAssertEqual(network([0, 0], flags: IFF_UP)?.bits, 32)
        XCTAssertEqual(network(nil, flags: IFF_UP)?.bits, 32)
        XCTAssertEqual(network(nil, flags: IFF_UP)?.address, try address("198.51.100.9"))
    }

    func testIPv4AndIPv6ShareThePlacesInTheOrderGiven() throws {
        func chosen(_ v6: Int, _ v4: Int, most: Int = 8) throws -> [String] {
            let six = try (0..<v6).map { try address("2001:db8::\($0 + 1)") }, four = try (0..<v4).map { try address("198.51.100.\($0 + 1)") }
            let all = [try address("10.0.0.1"), try address("fe80::1")] + six + four, got = WebProxyAddress.choose(all, own: [], most: most)
            XCTAssertEqual(got, all.filter(got.contains), "in order")
            return got.map { $0.bytes.count == 16 ? "6" : "4" }
        }
        for (v6, v4, want) in [(10, 10, "66664444"), (10, 1, "66666664"), (1, 10, "64444444"), (10, 0, "66666666"), (0, 10, "44444444"),
                               (3, 10, "66644444"), (2, 3, "66444"), (0, 0, "")] {
            XCTAssertEqual(try chosen(v6, v4).joined(), want, "\(v6) and \(v4)")
        }
        XCTAssertEqual(try chosen(0, 3, most: 3).joined(), "444")
        XCTAssertEqual(try chosen(3, 0, most: 3).joined(), "666")
        XCTAssertEqual(try chosen(2, 2, most: 0), [])
    }

    func testOnlyANameIsAHost() {
        for h in ["example.test", "a-b.c_d.example", "xn--bcher-kva.example", "router", "1.example", "0x7f.example", "local.example"] {
            XCTAssertTrue(WebProxyRequest.isName(h), h)
        }
        let long = String(repeating: "a", count: 64)
        for h in ["", ".", "127.0.0.1", "127.1", "2130706433", "0x7f000001", "0x7f.0x1", "0x", "017700000001", "1.2.3.4.5", "example.1",
                  "[::1]", "::1", "::ffff:127.0.0.1", "localhost", "a.localhost", "local", "printer.local", "localhost.", "example.test.",
                  "a..example", ".example", "a b.example", "a%2eb", "bücher.example", "a\0.example", "a/b", "u@example", long + ".example",
                  Array(repeating: String(long.dropLast()), count: 4).joined(separator: ".")] {
            XCTAssertFalse(WebProxyRequest.isName(h), h)
        }
    }

    func testOnlyAConnectWithTheCredentialIsTaken() {
        func parse(_ line: String, _ headers: [String] = ["Proxy-Authorization: Basic good"]) -> Result<WebProxyRequest, WebProxyRequest.Refusal> {
            WebProxyRequest.parse(Data(([line] + headers).joined(separator: "\r\n").utf8), authorization: "Basic good")
        }
        XCTAssertEqual(parse("CONNECT Example.test:443 HTTP/1.1"), .success(.init(host: "example.test", port: 443)))
        XCTAssertEqual(parse("CONNECT a.test:80 HTTP/1.1", ["Host: a.test", "proxy-authorization:Basic good "]), .success(.init(host: "a.test", port: 80)))
        for l in ["GET http://a.test/ HTTP/1.1", "GET / HTTP/1.1", "connect a.test:80 HTTP/1.1", "CONNECT a.test HTTP/1.1", "CONNECT a.test: HTTP/1.1",
                  "CONNECT a.test:0 HTTP/1.1", "CONNECT a.test:65536 HTTP/1.1", "CONNECT a.test:-1 HTTP/1.1", "CONNECT :443 HTTP/1.1",
                  "CONNECT a.test:80 HTTP/2", "CONNECT a.test:80 HTTP/1.0", "CONNECT  a.test:80 HTTP/1.1", "CONNECT a.test:80", ""] {
            XCTAssertEqual(parse(l), .failure(.malformed), l)
        }
        for l in ["CONNECT [::1]:443 HTTP/1.1", "CONNECT 127.0.0.1:80 HTTP/1.1", "CONNECT ::1:80 HTTP/1.1"] { XCTAssertEqual(parse(l), .failure(.forbidden), l) }
        // #2832: none sent, or a wrong one.
        let none = [[], ["Authorization: Basic good"]]
        let wrong = [["Proxy-Authorization: Basic bad"], ["Proxy-Authorization: good"], ["Proxy-Authorization:"],
                     ["Proxy-Authorization: Basic good", "Proxy-Authorization: Basic bad"]]
        for (headers, refusal) in [(none, WebProxyRequest.Refusal.credential), (wrong, .forbidden)] {
            for h in headers {
                XCTAssertEqual(parse("CONNECT a.test:80 HTTP/1.1", h), .failure(refusal), "\(h)")
                XCTAssertEqual(parse("nonsense", h), .failure(refusal), "\(h)")
            }
        }
    }

    func testAListTakesItsNamesLetterForLetterOnPort443() {
        func parse(_ target: String, _ names: Set<String>?, _ header: String = "Proxy-Authorization: Basic good") -> Result<WebProxyRequest, WebProxyRequest.Refusal> {
            WebProxyRequest.parse(Data("CONNECT \(target) HTTP/1.1\r\n\(header)".utf8), authorization: "Basic good", names: names)
        }
        let names: Set<String> = ["a.test", "b.a.test", "Upper.test", "c.test.", "*.d.test", "printer.local"]
        for t in ["a.test:443", "A.TEST:443", "b.a.test:443"] {
            XCTAssertEqual(parse(t, names), .success(.init(host: t.dropLast(4).lowercased(), port: 443)), t)
        }
        for t in ["a.test:80", "a.test:444", "a.test.:443", "c.test.:443", "c.test:443", "upper.test:443", "x.a.test:443", "a.test.x:443", "xa.test:443",
                  "x.d.test:443", "*.d.test:443", "printer.local:443", "test:443"] {
            XCTAssertEqual(parse(t, names), .failure(.forbidden), t)
        }
        XCTAssertEqual(parse("a.test:443", []), .failure(.forbidden))
        XCTAssertEqual(parse("x.test:80", nil), .success(.init(host: "x.test", port: 80)))
        // Without the password nothing tells whether a name is listed.
        for t in ["a.test:443", "x.test:443"] {
            XCTAssertEqual(parse(t, names, "Host: x"), .failure(.credential), t)
            XCTAssertEqual(parse(t, names, "Proxy-Authorization: Basic bad"), .failure(.forbidden), t)
        }
    }

    /// The real parts, as far as they go without a lookup of a name or a connection: a numeric host never leaves getaddrinfo.
    func testTheRealPartsWithoutTheNetwork() async throws {
        let found = await withCheckedContinuation { c in WebProxyParts.lookUp("198.51.100.7") { c.resume(returning: $0) } }
        XCTAssertEqual(found, [try address("198.51.100.7")])
        let own = try XCTUnwrap(WebProxyParts.ownNetworks())
        XCTAssertTrue(own.contains(WebProxyNetwork(try address("127.0.0.1"), mask: [255, 0, 0, 0])), "lo0 is 127.0.0.1/8")
        let direct = try XCTUnwrap(WebProxyParts.directConnection(try address("198.51.100.7"), 443))   // never started
        XCTAssertEqual(direct.endpoint, .hostPort(host: "198.51.100.7", port: 443))
        XCTAssertTrue(direct.parameters.preferNoProxies)
        let listening = try WebProxyParts.loopbackListener().parameters
        XCTAssertEqual(listening.requiredLocalEndpoint, .hostPort(host: "127.0.0.1", port: .any))
        for p in [direct.parameters, listening] {
            let tcp = try XCTUnwrap(p.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
            XCTAssertTrue(tcp.enableKeepalive)
            XCTAssertEqual([tcp.keepaliveIdle, tcp.keepaliveInterval, tcp.keepaliveCount], [60, 15, 4])
        }
    }
}
