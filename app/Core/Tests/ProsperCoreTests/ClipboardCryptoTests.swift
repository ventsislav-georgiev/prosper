#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@_spi(ProsperApp) @testable import ProsperCore

/// #2560: the clipboard history's at-rest sealing, run on every platform the core builds for (the Mac on CryptoKit,
/// Windows on swift-crypto): the AES-GCM round trip, the self-describing combined box, the tamper and wrong-key
/// rejections, the legacy-plaintext read, and the key's derivation from a device secret. Fake secrets only.
final class ClipboardCryptoTests: XCTestCase {

    private let payload = Data("a clip that may hold a token".utf8)

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    func testRoundTripOpensUnderTheSameKey() throws {
        let key = ClipboardCrypto.key(secret: "fake-device-secret")
        let sealed = try ClipboardCrypto.encrypt(payload, key: key)
        XCTAssertNotEqual(sealed, payload)
        XCTAssertNil(sealed.range(of: payload), "the plaintext is not in the sealed bytes")
        XCTAssertEqual(try ClipboardCrypto.decrypt(sealed, key: key), payload)
        XCTAssertEqual(ClipboardCrypto.decryptOrPlaintext(sealed, key: key), payload)
    }

    /// The on-disk format: nonce (12) ‖ ciphertext ‖ tag (16), the box the Mac builds have always written.
    func testSealedBoxIsTheCombinedNonceCiphertextTag() throws {
        let key = ClipboardCrypto.key(secret: "fake-device-secret")
        let sealed = try ClipboardCrypto.encrypt(payload, key: key)
        XCTAssertEqual(sealed.count, 12 + payload.count + 16)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: sealed.prefix(12)),
                                        ciphertext: sealed.dropFirst(12).dropLast(16), tag: sealed.suffix(16))
        XCTAssertEqual(try AES.GCM.open(box, using: key), payload)
        // A fresh nonce per seal: the same clip never seals to the same bytes.
        XCTAssertNotEqual(try ClipboardCrypto.encrypt(payload, key: key), sealed)
    }

    func testTamperedBoxIsRejected() throws {
        let key = ClipboardCrypto.key(secret: "fake-device-secret")
        let sealed = try ClipboardCrypto.encrypt(payload, key: key)
        for index in [0, 12, sealed.count - 1] {   // the nonce, the ciphertext, the tag
            var tampered = sealed
            tampered[tampered.startIndex + index] ^= 0x01
            XCTAssertThrowsError(try ClipboardCrypto.decrypt(tampered, key: key), "byte \(index) flipped")
            XCTAssertEqual(ClipboardCrypto.decryptOrPlaintext(tampered, key: key), tampered,
                           "a box that does not authenticate is never opened")
        }
    }

    func testWrongKeyIsRejected() throws {
        let sealed = try ClipboardCrypto.encrypt(payload, key: ClipboardCrypto.key(secret: "fake-device-secret"))
        let other = ClipboardCrypto.key(secret: "another-fake-secret")
        XCTAssertThrowsError(try ClipboardCrypto.decrypt(sealed, key: other))
        XCTAssertEqual(ClipboardCrypto.decryptOrPlaintext(sealed, key: other), sealed)
    }

    /// Clips written by a pre-encryption build read back unchanged (the next write seals them).
    func testDecryptOrPlaintextPassesLegacyPlaintextThrough() {
        let key = ClipboardCrypto.key(secret: "fake-device-secret")
        XCTAssertEqual(ClipboardCrypto.decryptOrPlaintext(payload, key: key), payload)
        XCTAssertEqual(ClipboardCrypto.decryptOrPlaintext(Data(), key: key), Data())
        XCTAssertThrowsError(try ClipboardCrypto.decrypt(payload, key: key))
    }

    /// The key is SHA-256 of the secret's UTF-8 bytes (shasum -a 256 of the same string): the key every Mac
    /// history so far was sealed under, so an upgrade still opens it.
    func testKeyIsTheSHA256OfTheSecret() {
        let key = ClipboardCrypto.key(secret: "fake-device-secret")
        XCTAssertEqual(key.bitCount, 256)
        XCTAssertEqual(key.withUnsafeBytes { hex(Data($0)) },
                       "f04db6accf0d653896fddb31d3bd2a11d3f6253f207df298bbd43d3d525b3f27")
    }
}
