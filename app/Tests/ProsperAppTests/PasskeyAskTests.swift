import Foundation
import XCTest
@testable import ProsperWebBlock

/// #3251: made-up bytes and hosts for both passkey test classes.
enum PasskeySample {
    static let host = "login.shop.example"
    static let hosts: Set<String> = [host, "shop.example", "other.test"]

    static func bytes(_ count: Int, _ first: UInt8 = 1) -> Data { Data((0..<count).map { first &+ UInt8(truncatingIfNeeded: $0) }) }

    static func text(_ data: Data) -> String {
        data.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    static func origin(_ host: String = host, scheme: String = "https", port: Int = 0, main: Bool = true) -> PasskeyAsk.Origin {
        .init(scheme: scheme, host: host, port: port, isMainFrame: main)
    }

    /// `change`: fields to set over a good message; nil takes the field away.
    static func message(_ change: [String: Any?] = [:]) -> [String: Any] {
        var out: [String: Any] = ["challenge": text(bytes(32)), "rpId": "shop.example", "allow": [text(bytes(20))], "timeout": 60_000]
        for (key, value) in change { out[key] = value }
        return out
    }

    static func ask(_ change: [String: Any?] = [:], host: String = host) throws -> PasskeyAsk {
        try PasskeyAsk(message: message(change), from: origin(host), hosts: hosts, secondsLeft: 300)
    }
}

/// #3251: which questions of a page may go to the phone.
final class PasskeyAskTests: XCTestCase {
    private typealias S = PasskeySample

    private func refusal(_ message: Any = S.message(), from origin: PasskeyAsk.Origin = S.origin(), hosts: Set<String> = S.hosts,
                         left: Double = 300) -> PasskeyAsk.Refusal? {
        do throws(PasskeyAsk.Refusal) {
            _ = try PasskeyAsk(message: message, from: origin, hosts: hosts, secondsLeft: left)
            return nil
        } catch { return error }
    }

    func testAGoodQuestionKeepsWhatWasAsked() throws {
        let ask = try S.ask(["unknown": ["a": 1], "op": "get"])
        XCTAssertEqual(ask.host, S.host)
        XCTAssertEqual(ask.rpId, "shop.example")
        XCTAssertEqual(ask.challenge, S.bytes(32))
        XCTAssertEqual(ask.keyIds, [S.bytes(20)])
        XCTAssertEqual(ask.seconds, 180)
    }

    func testWhereTheQuestionComesFrom() {
        XCTAssertNil(refusal(from: S.origin(port: 443)))
        XCTAssertNil(refusal(from: S.origin("LOGIN.Shop.Example")), "compared in lower case")
        XCTAssertEqual(refusal(from: S.origin(main: false)), .frame)
        for scheme in ["http", "", "file", "about", "wss", "https:"] { XCTAssertEqual(refusal(from: S.origin(scheme: scheme)), .scheme, scheme) }
        for port in [80, 8443, 1, -1, 65_979, Int.max, Int.min] { XCTAssertEqual(refusal(from: S.origin(port: port)), .port, "\(port)") }
    }

    /// Each host is also in the list, so it is refused for its spelling and not because it is unknown.
    func testAHostIsADNSNameOfTwoLabels() {
        let long = Array(repeating: String(repeating: "a", count: 61), count: 4).joined(separator: ".")   // 247
        let label = String(repeating: "a", count: 63)
        for host in ["", ".", "example", "localhost", "a.localhost", "printer.local", "shop.example.", ".shop.example", "shop..example",
                     "192.0.2.1", "192.0.2.1.", "127.1", "2130706433", "0x7f.1", "0300.0.2.1", "192.0.2.0x1", "2001:db8::1", "[2001:db8::1]",
                     "::ffff:192.0.2.1", "shop example.test", "shop.example:443", "a@shop.example", "shop.example/a", "shop%2eexample",
                     "my_shop.example", "-a.example", "a-.example", "b\u{fc}cher.example", "\u{212a}iosk.example", "shop\u{3002}example",
                     "shop.example\0", "shop.example\n", "a\(label).example", "\(long).example"] {
            XCTAssertEqual(refusal(S.message(["rpId": nil]), from: S.origin(host), hosts: [host, host.lowercased()]), .host, host)
        }
        for host in ["a.test", "1.shop.example", "a-b.example", "\(label).example", "\(long).test1"] {
            XCTAssertNil(refusal(S.message(["rpId": nil]), from: S.origin(host), hosts: [host]), host)
        }
    }

    func testAHostMustBeOneOfTheGivenOnesExactly() {
        for host in ["evilshop.example", "a.login.shop.example", "login.shop.example.evil.test", "shop.test", "xn--bcher-kva.example"] {
            XCTAssertEqual(refusal(S.message(["rpId": nil]), from: S.origin(host)), .hostNotListed, host)
        }
        XCTAssertEqual(refusal(hosts: []), .hostNotListed)
        XCTAssertNil(refusal(S.message(["rpId": nil]), from: S.origin("xn--bcher-kva.example"), hosts: ["xn--bcher-kva.example"]))
    }

    func testThePasskeyHostIsTheHostOrAParentOfIt() throws {
        XCTAssertEqual(try S.ask(["rpId": nil]).rpId, S.host, "absent: the host")
        XCTAssertEqual(try S.ask(["rpId": S.host]).rpId, S.host)
        XCTAssertEqual(try S.ask(["rpId": "SHOP.example"]).rpId, "shop.example")
        let bad: [Any] = ["", "example", ".example", "hop.example", "a.login.shop.example", "other.test", "shop.example.", ".shop.example",
                          "192.0.2.1", "https://shop.example", "shop.example:443", "\u{17f}hop.example", 7, true, NSNull(), ["shop.example"]]
        for value in bad { XCTAssertEqual(refusal(S.message(["rpId": value])), .rpId, "\(value)") }
        // The label border: a longer name that only ends in the same letters.
        XCTAssertEqual(refusal(S.message(["rpId": "google.example"]), from: S.origin("evilgoogle.example"), hosts: ["evilgoogle.example"]), .rpId)
        XCTAssertNil(refusal(S.message(["rpId": "google.example"]), from: S.origin("accounts.google.example"), hosts: ["accounts.google.example"]))
    }

    /// The parent is part of the listed host's own name.
    func testAnEncodedParentIsAParentLikeAnyOther() {
        let host = "login.xn--bcher-kva.example"
        XCTAssertNil(refusal(S.message(["rpId": "xn--bcher-kva.example"]), from: S.origin(host), hosts: [host]))
        XCTAssertEqual(refusal(S.message(["rpId": "xn--kva.example"]), from: S.origin(host), hosts: [host]), .rpId)
    }

    func testAKeyIdNamedTwiceIsKeptOnce() throws {
        let ids = [S.bytes(8), S.bytes(9), S.bytes(8), S.bytes(7)].map(S.text)
        XCTAssertEqual(try S.ask(["allow": ids]).keyIds.map(\.count), [8, 9, 7], "in the order of the page")
    }

    func testSizesAtTheirLimitAndOnePast() {
        for (count, want) in [(0, .challenge), (15, .challenge), (16, nil), (1024, nil), (1025, .challenge)] as [(Int, PasskeyAsk.Refusal?)] {
            XCTAssertEqual(refusal(S.message(["challenge": S.text(S.bytes(count))])), want, "challenge \(count)")
        }
        for (count, want) in [(0, .keyIds), (1, nil), (1023, nil), (1024, .keyIds)] as [(Int, PasskeyAsk.Refusal?)] {
            XCTAssertEqual(refusal(S.message(["allow": [S.text(S.bytes(count))]])), want, "key id \(count)")
        }
        for (count, want) in [(0, nil), (64, nil), (65, .keyIds)] as [(Int, PasskeyAsk.Refusal?)] {
            XCTAssertEqual(refusal(S.message(["allow": (0..<count).map { S.text(S.bytes(8, UInt8($0))) }])), want, "\(count) key ids")
        }
        XCTAssertNil(refusal(S.message(["allow": nil])), "no list: the phone chooses")
    }

    func testTheWholeMessageAtItsLimitAndOnePast() {
        let challenge = S.text(S.bytes(32))
        // Three values of 8, the names "challenge" and "x", the challenge and the filling.
        let room = 65_536 - 3 * 8 - 9 - 1 - challenge.utf8.count
        XCTAssertNil(refusal(["challenge": challenge, "x": String(repeating: "a", count: room)]))
        XCTAssertEqual(refusal(["challenge": challenge, "x": String(repeating: "a", count: room + 1)]), .messageSize)
        XCTAssertEqual(refusal(["challenge": challenge, "x": String(repeating: "\u{fc}", count: room / 2 + 1)]), .messageSize, "bytes, not letters")
        XCTAssertEqual(refusal(["challenge": challenge, String(repeating: "k", count: 65_536): 1]), .messageSize, "a long name")
        XCTAssertEqual(refusal(["challenge": challenge, "x": Array(repeating: 1, count: 10_000)]), .messageSize, "many small values")
        XCTAssertEqual(refusal(["challenge": challenge, "x": Array(repeating: 1, count: 100_000)]), .messageSize)
        XCTAssertEqual(refusal(Dictionary(uniqueKeysWithValues: (0..<70_000).map { ("\($0)", 1) })), .messageSize)
        let ring = NSMutableArray()
        ring.add(ring)
        XCTAssertEqual(refusal(["challenge": challenge, "x": ring]), .messageSize, "a list that holds itself comes to an end")
        ring.removeAllObjects()
    }

    /// Counted only when it is taken out, such a list needs half a gigabyte and 0.2 s here, and far more at its largest. The
    /// best of five: a machine that stands still for a moment does not count.
    func testAListThatHoldsItselfManyTimesCostsNothing() {
        let ring = NSMutableArray()
        for _ in 0..<1000 { ring.add(ring) }
        let clock = ContinuousClock()
        let best = (0..<5).map { _ in clock.measure { XCTAssertFalse(PasskeyAsk.fits(ring)) } }.min()!
        XCTAssertLessThan(best, .milliseconds(50))
        ring.removeAllObjects()
    }

    func testAWrongTypeIsARefusal() {
        for body in [NSNull(), "text", 7, true, [S.message()], Date(), Data("{}".utf8), [1: 2]] as [Any] {
            XCTAssertEqual(refusal(body), .messageType, "\(type(of: body))")
        }
        let good = S.text(S.bytes(32))
        for value in [nil, NSNull(), 7, true, [good], S.bytes(32), ["0": 1], "\(good)=", "\(good)\n", " \(good)", "+\(good.dropFirst())",
                      "/\(good.dropFirst())", "\u{e4}\(good.dropFirst())", String(repeating: "A", count: 33)] as [Any?] {
            XCTAssertEqual(refusal(S.message(["challenge": value])), .challenge, "\(String(describing: value))")
        }
        for value in [NSNull(), 7, true, good, ["0": good], [7], [NSNull()], [good, 7], [[good]], ["a b="], [S.bytes(20)]] as [Any] {
            XCTAssertEqual(refusal(S.message(["allow": value])), .keyIds, "\(value)")
        }
        for value in [NSNull(), "60000", true, false, [60_000], ["a": 1], Date()] as [Any] {
            XCTAssertEqual(refusal(S.message(["timeout": value])), .timeout, "\(value)")
        }
    }

    func testHowLongTheQuestionMayStayOpen() throws {
        let rows: [(Any?, Double, Double?)] = [
            (nil, 300, 300), (0, 300, 180), (-5, 300, 180), (30_000, 300, 180), (180_000, 300, 180), (181_000, 300, 181), (900_000, 300, 300),
            (Double.nan, 300, 180), (Double.infinity, 300, 300), (-Double.infinity, 300, 180), (Double.greatestFiniteMagnitude, 300, 300),
            (UInt64.max, 300, 300), (Int.min, 300, 180), (nil, 40, 40), (0, 40, 40), (900_000, 0.5, 0.5),
            (60_000, 0, nil), (nil, -1, nil), (nil, .nan, nil), (nil, .infinity, nil), (nil, -.infinity, nil),
        ]
        for (timeout, left, want) in rows {
            let name = "\(String(describing: timeout)) of \(left)", message = S.message(["timeout": timeout])
            XCTAssertEqual(refusal(message, left: left), want == nil ? .noTimeLeft : nil, name)
            let ask = try? PasskeyAsk(message: message, from: S.origin(), hosts: S.hosts, secondsLeft: left)
            XCTAssertEqual(ask?.seconds, want, name)
        }
    }

    /// What WebKit hands over are Foundation's objects, not Swift's.
    func testAMessageOfFoundationObjects() {
        let body = NSMutableDictionary(dictionary: ["challenge": S.text(S.bytes(16)) as NSString, "allow": NSArray(array: [S.text(S.bytes(4)) as NSString]),
                                                    "timeout": NSNumber(value: 1), "rpId": "shop.example" as NSString])
        XCTAssertNil(refusal(body))
        body["timeout"] = NSNumber(value: true)
        XCTAssertEqual(refusal(body), .timeout)
        body["timeout"] = nil
        body["allow"] = NSDate()
        XCTAssertEqual(refusal(body), .keyIds)
    }
}
