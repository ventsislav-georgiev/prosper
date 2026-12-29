import CryptoKit
import Foundation

/// #3271: what the phone and the Mac compare. Defined here only; the phone builds the same from the same bytes.
struct MacKeyHash: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// SHA-256 over the 65 bytes of the uncompressed point, base64url without padding: 43 characters.
    let text: String
    /// The first 80 bits of the same SHA-256 for typing, Crockford base32: XXXX-XXXX-XXXX-XXXX.
    let short: String

    /// nil: not an uncompressed P-256 point (0x04, X, Y).
    init?(point: Data) {
        guard point.count == 65, point.first == 4 else { return nil }
        let hash = SHA256.hash(data: point)
        text = Data(hash).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let bytes = Array(hash), letters = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        let typed = (0..<16).map { i in
            let bit = i * 5, two = Int(bytes[bit / 8]) << 8 | Int(bytes[bit / 8 + 1])
            return letters[two >> (11 - bit % 8) & 31]
        }
        short = stride(from: 0, to: 16, by: 4).map { String(typed[$0..<$0 + 4]) }.joined(separator: "-")
    }

    /// Never the hash itself: a description ends up in logs.
    var description: String { "MacKeyHash" }
    var debugDescription: String { description }
}

/// #3271: the self-signed X.509 v3 certificate TLS needs around the Mac's key. Only the key counts: the name, the serial
/// number and the dates are the same on every Mac and say nothing about it.
enum MacKeyCertificate {
    /// DER. `sign` gets the certificate's body and returns the ecdsa-with-SHA256 signature (DER) over it.
    static func der(point: Data, sign: (Data) -> Data?) -> Data? {
        guard point.count == 65, point.first == 4 else { return nil }
        let ecdsaWithSHA256 = sequence(item(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 4, 3, 2]))
        let ecPublicKey = item(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 2, 1])
        let p256 = item(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 3, 1, 7])
        let commonName = item(0x06, [0x55, 4, 3])
        let name = sequence(item(0x31, sequence(commonName + item(0x0C, Array("Prosper".utf8)))))
        let dates = sequence(item(0x17, Array("250101000000Z".utf8)) + item(0x17, Array("491231235959Z".utf8)))
        let publicKey = sequence(sequence(ecPublicKey + p256) + item(0x03, [0] + point))
        let version3 = item(0xA0, item(0x02, [2])), serial = item(0x02, [1])
        // Issuer, dates, subject: the issuer is the subject.
        let body = sequence(version3 + serial + ecdsaWithSHA256 + name + dates + name + publicKey)
        guard let signature = sign(Data(body)) else { return nil }
        return Data(sequence(body + ecdsaWithSHA256 + item(0x03, [0] + signature)))
    }

    private static func sequence(_ content: [UInt8]) -> [UInt8] { item(0x30, content) }

    /// One DER item: tag, length, content. A length of 128 and more is 0x80 + the count of its bytes, then those bytes.
    static func item(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var length: [UInt8] = [], rest = content.count
        while rest > 0 { length.insert(UInt8(rest & 0xFF), at: 0); rest >>= 8 }
        if content.count < 128 { length = [UInt8(content.count)] } else { length.insert(0x80 | UInt8(length.count), at: 0) }
        return [tag] + length + content
    }
}
