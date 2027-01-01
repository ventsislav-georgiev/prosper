import CryptoKit
import Foundation
import XCTest
@testable import ProsperWebBlock

/// #3251: which answers of the phone may go to the page. The key is made up in the test.
final class PasskeyAnswerTests: XCTestCase {
    private typealias S = PasskeySample
    private typealias Refusal = PasskeyAnswer.Refusal

    private static let key = P256.Signing.PrivateKey()

    /// The four fields a real phone sent, in its order.
    private func client(challenge: Data = S.bytes(32), type: String = "webauthn.get", origin: String = "https://" + S.host,
                        more: String = #","crossOrigin":false"#) -> String {
        #"{"type":"\#(type)","challenge":"\#(S.text(challenge))","origin":"\#(origin)"\#(more)}"#
    }

    private func authenticator(rpId: String = "shop.example", flags: UInt8 = 0x1D, counter: [UInt8] = [0, 0, 0, 0]) -> Data {
        Data(SHA256.hash(data: Data(rpId.utf8))) + [flags] + counter
    }

    /// What a phone would send: signed as the standard says.
    private func raw(client: Data? = nil, authenticator: Data? = nil) throws -> PasskeyAnswer.Raw {
        let client = client ?? Data(self.client().utf8), authenticator = authenticator ?? self.authenticator()
        let signature = try Self.key.signature(for: authenticator + Data(SHA256.hash(data: client)))
        return .init(keyId: S.bytes(20), clientDataJSON: client, authenticatorData: authenticator, signature: signature.derRepresentation,
                     userHandle: S.bytes(16))
    }

    private func refusal(_ raw: PasskeyAnswer.Raw, for ask: PasskeyAsk) -> Refusal? {
        do throws(Refusal) {
            _ = try PasskeyAnswer(raw, for: ask)
            return nil
        } catch { return error }
    }

    private func refusal(client: String) throws -> Refusal? { try refusal(raw(client: Data(client.utf8)), for: S.ask()) }

    /// The measured shape: 37 bytes, flags 0x1D, counter 0, a key id of 20 bytes, four fields.
    func testAnAnswerAsARealPhoneGivesItPasses() throws {
        let raw = try raw(), answer = try PasskeyAnswer(raw, for: S.ask())
        XCTAssertEqual(raw.authenticatorData.count, 37)
        XCTAssertEqual(answer.raw.keyId, raw.keyId)
        XCTAssertEqual(answer.raw.clientDataJSON, raw.clientDataJSON)
        XCTAssertEqual(answer.raw.authenticatorData, raw.authenticatorData)
        XCTAssertEqual(answer.raw.signature, raw.signature)
        XCTAssertEqual(answer.raw.userHandle, raw.userHandle)
        let signed = answer.raw.authenticatorData + Data(SHA256.hash(data: answer.raw.clientDataJSON))
        XCTAssertTrue(Self.key.publicKey.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: answer.raw.signature), for: signed))
    }

    /// #3610: more fields may come, 64 levels deep at most.
    func testFieldsOfSixtyFourLevelsPassAndOfMoreDoNot() throws {
        for nest in [JSONDepthReadersTests.lists, JSONDepthReadersTests.maps] {
            XCTAssertNil(try refusal(client: client(more: #","other":"# + nest(63))))
            XCTAssertEqual(try refusal(client: client(more: #","other":"# + nest(64))), .clientDataShape)
        }
    }

    /// Bytes cut out of a frame do not start at index 0.
    func testSlicesOfALongerDataPass() throws {
        func slice(_ data: Data) -> Data { (Data([9, 9, 9]) + data).dropFirst(3) }
        var raw = try raw()
        raw = .init(keyId: slice(raw.keyId), clientDataJSON: slice(raw.clientDataJSON), authenticatorData: slice(raw.authenticatorData),
                    signature: slice(raw.signature), userHandle: slice(S.bytes(16)))
        XCTAssertNil(try refusal(raw, for: S.ask()))
    }

    func testClientDataIsComparedByItsFields() throws {
        let c = S.text(S.bytes(32)), o = "https://" + S.host
        let rows: [(String, Refusal?)] = [
            (client(more: ""), nil),
            (#" { "origin" : "\#(o)" , "new" : {"type":[1,{"a":"b:c"}]}, "challenge":"\#(c)", "crossOrigin":false, "type":"webauthn.get" } "#, nil),
            (client(more: #","topOrigin":"\#(o)""#), nil),
            (client(origin: o.replacing("/", with: #"\/"#)), nil),
            (client(type: "webauthn.create"), .type), (client(type: "webauthn.get "), .type), (client(type: ""), .type),
            (client(challenge: S.bytes(32, 2)), .challenge), (client(challenge: S.bytes(31)), .challenge), (client(challenge: S.bytes(33)), .challenge),
            (client().replacing(c, with: "\(c)="), .challenge), (client().replacing(c, with: ""), .challenge),
            (client(origin: "http://\(S.host)"), .origin), (client(origin: "\(o)/"), .origin), (client(origin: "\(o):443"), .origin),
            (client(origin: "\(o).evil.test"), .origin), (client(origin: "https://shop.example"), .origin), (client(origin: S.host), .origin),
            (client(origin: "https://LOGIN.shop.example"), .origin), (client(origin: ""), .origin),
            (client(more: #","crossOrigin":true"#), .crossOrigin), (client(more: #","crossOrigin":0"#), .crossOrigin),
            (client(more: #","crossOrigin":null"#), .crossOrigin), (client(more: #","crossOrigin":"false""#), .crossOrigin),
            (client(more: #","crossOrigin":[]"#), .crossOrigin),
            (client(more: #","topOrigin":"https://other.test""#), .topOrigin), (client(more: #","topOrigin":null"#), .topOrigin),
            (client(more: #","topOrigin":1"#), .topOrigin), (client(more: #","topOrigin":"""#), .topOrigin),
            (#"{"challenge":"\#(c)","origin":"\#(o)"}"#, .type), (#"{"type":1,"challenge":"\#(c)","origin":"\#(o)"}"#, .type),
            (#"{"type":"webauthn.get","origin":"\#(o)"}"#, .challenge), (#"{"type":"webauthn.get","challenge":[1],"origin":"\#(o)"}"#, .challenge),
            (#"{"type":"webauthn.get","challenge":"\#(c)"}"#, .origin), (#"{"type":"webauthn.get","challenge":"\#(c)","origin":{}}"#, .origin),
            ("", .clientDataShape), ("null", .clientDataShape), ("7", .clientDataShape), (#""a""#, .clientDataShape), ("[]", .clientDataShape),
            ("[\(client())]", .clientDataShape), ("{}", .type), (String(client().dropLast()), .clientDataShape), ("\(client())}", .clientDataShape),
            ("\(client())\0", .clientDataShape), (String(repeating: "[", count: 4096), .clientDataShape),
        ]
        for (text, want) in rows { XCTAssertEqual(try refusal(client: text), want, text) }
    }

    func testAKeyThatStandsTwiceIsRefused() throws {
        let o = "https://" + S.host
        for more in [#","origin":"\#(o)""#, #","origin":"https://other.test""#, #","\u006frigin":"\#(o)""#, #","\u0074\u0079pe":"webauthn.create""#,
                     #","crossOrigin":false,"crossOrigin":true"#, #","crossOrigin":true,"crossOrigin":false"#, #","x":1,"x":1"#,
                     #","a\"b:":1,"a\u0022b:":2"#] {
            XCTAssertEqual(try refusal(client: client(more: more)), .clientDataDoubleKey, more)
        }
        // Not twice: inside another object, or a key and a colon that only stand in a text.
        for more in [#","x":{"a":1,"a":2}"#, #","x":[{"a":1,"a":2}]"#, #","x":"\",\"type\":\"y\"""#, #","x\\":"a:b","x":":""#, #","Type":1"#] {
            XCTAssertNil(try refusal(client: client(more: more)), more)
        }
    }

    func testClientDataThatIsNotUTF8OrTooLarge() throws {
        let ask = try S.ask()
        for bytes in [[0xFF], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0xC3]] as [[UInt8]] {
            let data = Data(client(more: #","x":""#).utf8.dropLast()) + bytes + Data(#""}"#.utf8)
            XCTAssertEqual(refusal(try raw(client: data), for: ask), .clientDataShape, "\(bytes)")
        }
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            let data = try XCTUnwrap(client().data(using: encoding))
            XCTAssertEqual(refusal(try raw(client: data), for: ask), .clientDataShape, "\(encoding)")
        }
        let room = 4096 - client(more: #","x":"""#).utf8.count
        XCTAssertNil(try refusal(client: client(more: #","x":"\#(String(repeating: "a", count: room))""#)))
        XCTAssertEqual(try refusal(client: client(more: #","x":"\#(String(repeating: "a", count: room + 1))""#)), .clientDataSize)
    }

    func testAuthenticatorData() throws {
        let ask = try S.ask()
        let rows: [(Data, Refusal?, String)] = [
            (Data(), .authenticatorDataSize, "nothing"), (authenticator(counter: [0, 0, 0]), .authenticatorDataSize, "36"),
            (authenticator(counter: [0, 0, 0, 0, 0]), .authenticatorDataSize, "38"),
            (authenticator(rpId: S.host), .rpIdHash, "the host, not the rpId"), (authenticator(rpId: "other.test"), .rpIdHash, "another"),
            (authenticator(rpId: "SHOP.example"), .rpIdHash, "not in lower case"),
            (authenticator(counter: [0, 0, 0, 1]), nil, "counter 1"), (authenticator(counter: [255, 255, 255, 255]), nil, "the largest counter"),
        ]
        for (data, want, name) in rows { XCTAssertEqual(refusal(try raw(authenticator: data), for: ask), want, name) }
        XCTAssertNil(refusal(try raw(authenticator: authenticator(rpId: S.host)), for: try S.ask(["rpId": nil])), "no rpId: the host's")
    }

    func testEachFlag() throws {
        let ask = try S.ask()
        let rows: [(UInt8, Refusal?)] = [
            (0x00, .personNotPresent), (0x01, .personNotVerified), (0x04, .personNotPresent), (0x08, .personNotPresent), (0x10, .personNotPresent),
            (0x40, .personNotPresent), (0x80, .personNotPresent), (0x05, nil), (0x0D, nil), (0x1D, nil), (0x1C, .personNotPresent),
            (0x19, .personNotVerified), (0x15, .syncedButNotSyncable), (0x45, .moreDataFlags), (0x85, .moreDataFlags), (0xDD, .moreDataFlags),
            (0x07, nil), (0x25, nil),
        ]
        for (flags, want) in rows {
            XCTAssertEqual(refusal(try raw(authenticator: authenticator(flags: flags)), for: ask), want, String(flags, radix: 16))
        }
    }

    func testKeyIdSignatureAndUserHandle() throws {
        let listed = try S.ask(), open = try S.ask(["allow": [String]()]), good = try raw()
        func with(_ change: (inout PasskeyAnswer.Raw) -> Void, for ask: PasskeyAsk) -> Refusal? {
            var raw = good
            change(&raw)
            return refusal(raw, for: ask)
        }
        XCTAssertEqual(with({ $0.keyId = S.bytes(20, 2) }, for: listed), .keyIdNotAsked)
        XCTAssertEqual(with({ $0.keyId = S.bytes(19) }, for: listed), .keyIdNotAsked)
        for (count, want) in [(0, .keyIdSize), (1, nil), (1023, nil), (1024, .keyIdSize)] as [(Int, Refusal?)] {
            XCTAssertEqual(with({ $0.keyId = S.bytes(count) }, for: open), want, "key id \(count)")
        }
        for (count, want) in [(0, .userHandle), (1, nil), (64, nil), (65, .userHandle)] as [(Int, Refusal?)] {
            XCTAssertEqual(with({ $0.userHandle = S.bytes(count) }, for: listed), want, "user handle \(count)")
        }
        XCTAssertNil(with({ $0.userHandle = nil }, for: listed))
        for (count, want) in [(2, .signature), (7, .signature), (8, nil), (72, nil), (73, .signature)] as [(Int, Refusal?)] {
            XCTAssertEqual(with({ $0.signature = Data([0x30, UInt8(count - 2)]) + S.bytes(count - 2) }, for: listed), want, "signature \(count)")
        }
        for bytes in [[], [0x30]] as [[UInt8]] { XCTAssertEqual(with({ $0.signature = Data(bytes) }, for: listed), .signature) }
        XCTAssertEqual(with({ $0.signature = Data([0x31, 68]) + S.bytes(68) }, for: listed), .signature, "not a sequence")
        for length in [67, 69, 0x80, 0xFF] as [UInt8] {
            XCTAssertEqual(with({ $0.signature = Data([0x30, length]) + S.bytes(68) }, for: listed), .signature, "length \(length)")
        }
    }

    func testTwoQuestionsWithSwappedAnswers() throws {
        let one = try S.ask(), two = try S.ask(["challenge": S.text(S.bytes(32, 7))]), other = try S.ask(["rpId": nil], host: "other.test")
        let rawOne = try raw(), rawTwo = try raw(client: Data(client(challenge: S.bytes(32, 7)).utf8))
        XCTAssertEqual(refusal(rawTwo, for: one), .challenge)
        XCTAssertEqual(refusal(rawOne, for: two), .challenge)
        XCTAssertEqual(refusal(rawOne, for: other), .origin)
        let answerOne = try PasskeyAnswer(rawOne, for: one), answerTwo = try PasskeyAnswer(rawTwo, for: two)
        XCTAssertTrue(answerOne.answers(one))
        XCTAssertTrue(answerTwo.answers(two))
        XCTAssertFalse(answerOne.answers(two))
        XCTAssertFalse(answerTwo.answers(one))
        XCTAssertFalse(answerOne.answers(try S.ask(["allow": nil])), "the same challenge, but another list")
    }

    /// Every way to write a value out shows its type and sizes only.
    func testNoTextShowsWhatAValueHolds() throws {
        let ask = try S.ask(), raw = try raw(), answer = try PasskeyAnswer(raw, for: ask), origin = S.origin()
        XCTAssertEqual("\(ask)", "PasskeyAsk(host: 18, rpId: 12, challenge: 32, keyIds: 1)")
        XCTAssertEqual("\(origin)", "Origin(scheme: 5, host: 18)")
        XCTAssertEqual("\(answer)", "PasskeyAnswer(keyId: 20, clientDataJSON: \(raw.clientDataJSON.count), authenticatorData: 37, "
            + "signature: \(raw.signature.count), userHandle: 16)")
        for value in [ask, raw, answer, origin] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            dump([value], to: &dumped)
            for text in ["\(value)", String(reflecting: value), String(describing: Optional(value)), "\([value])", dumped] {
                for secret in ["shop", "example", "https", "webauthn", S.text(S.bytes(32)), S.text(S.bytes(20)), "bytes", "0x"] {
                    XCTAssertFalse(text.contains(secret), "\(type(of: value)) shows \(secret)")
                }
            }
            XCTAssertTrue(Mirror(reflecting: value).children.allSatisfy { $0.value is Int }, "\(type(of: value))")
        }
        for name in PasskeyAsk.Refusal.allCases.map({ "\($0)" }) + Refusal.allCases.map({ "\($0)" }) {
            XCTAssertTrue(name.allSatisfy(\.isLetter), "a refusal is one word")
        }
    }
}
