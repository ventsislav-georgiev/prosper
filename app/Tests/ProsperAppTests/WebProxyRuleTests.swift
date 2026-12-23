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
        ]
        for a in refused { XCTAssertFalse(try address(a).isPublic, a) }
        let outside = [
            "1.0.0.0", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255", "128.0.0.0",
            "169.253.255.255", "169.255.0.0", "172.15.255.255", "172.32.0.0", "191.255.255.255", "192.0.1.0",
            "192.167.255.255", "192.169.0.0", "198.17.255.255", "198.20.0.0", "223.255.255.255",
            "fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "fe00::", "fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            "2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "2001:1::", "64:ff9b:0:ffff:ffff:ffff:ffff:ffff", "64:ff9b:2::",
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
        let own: Set = [try address("198.51.100.7"), try address("2001:db8::7")]
        for a in ["198.51.100.7", "::ffff:198.51.100.7", "64:ff9b::198.51.100.7", "2002:c633:6407::1", "2001:db8::7"] {
            XCTAssertFalse(try address(a).isAllowed(own: own), a)
        }
        XCTAssertFalse(try address("198.51.100.7").isAllowed(own: [try address("::ffff:198.51.100.7")]))
        for a in ["198.51.100.8", "2001:db8::8"] { XCTAssertTrue(try address(a).isAllowed(own: own), a) }
        XCTAssertFalse(try address("10.0.0.1").isAllowed(own: []))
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
        for h in [[], ["Proxy-Authorization: Basic bad"], ["Proxy-Authorization: good"], ["Authorization: Basic good"], ["Proxy-Authorization:"],
                  ["Proxy-Authorization: Basic good", "Proxy-Authorization: Basic bad"]] {
            XCTAssertEqual(parse("CONNECT a.test:80 HTTP/1.1", h), .failure(.credential), "\(h)")
            XCTAssertEqual(parse("nonsense", h), .failure(.credential), "\(h)")
        }
    }

    /// The real parts, as far as they go without a lookup of a name or a connection: a numeric host never leaves getaddrinfo.
    func testTheRealPartsWithoutTheNetwork() async throws {
        let found = await withCheckedContinuation { c in WebProxyParts.lookUp("198.51.100.7") { c.resume(returning: $0) } }
        XCTAssertEqual(found, [try address("198.51.100.7")])
        let own = try XCTUnwrap(WebProxyParts.ownAddresses())
        XCTAssertTrue(own.contains(try address("127.0.0.1")))
        let direct = try XCTUnwrap(WebProxyParts.directConnection(try address("198.51.100.7"), 443))   // never started
        XCTAssertEqual(direct.endpoint, .hostPort(host: "198.51.100.7", port: 443))
        XCTAssertTrue(direct.parameters.preferNoProxies)
        XCTAssertEqual(try WebProxyParts.loopbackListener().parameters.requiredLocalEndpoint, .hostPort(host: "127.0.0.1", port: .any))
    }
}
