import CryptoKit
import Foundation
import ProsperEngineKernel

/// #3251: the phone's answer to one question, checked against it: the only thing that may go to the page. The initializer is
/// the only way to one. Pure.
///
/// The signature itself is not checked: that takes the public key, which only the site has. The site checks it.
///
/// Not checked here, for the caller. #3252: the document that asked is still the one in the block, and the question is still
/// open and not answered yet. #3254 (M4, the frames): the answer came through the tunnel, from the device that opened this
/// sign-in, and names this request.
package struct PasskeyAnswer: Sendable, PasskeyPrivate {
    package enum Refusal: String, Error, Sendable, CaseIterable {
        case keyIdSize, keyIdNotAsked
        case clientDataSize
        /// Not UTF-8, not JSON, not an object.
        case clientDataShape
        case clientDataDoubleKey
        case type, challenge, origin, crossOrigin, topOrigin
        case authenticatorDataSize, rpIdHash
        case personNotPresent, personNotVerified, syncedButNotSyncable
        /// The flags say that more data follows, and none does.
        case moreDataFlags
        case signature, userHandle
    }

    /// What came from the phone, not checked.
    package struct Raw: Sendable, PasskeyPrivate {
        package var keyId, clientDataJSON, authenticatorData, signature: Data, userHandle: Data?

        package init(keyId: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data, userHandle: Data?) {
            (self.keyId, self.clientDataJSON, self.authenticatorData) = (keyId, clientDataJSON, authenticatorData)
            (self.signature, self.userHandle) = (signature, userHandle)
        }

        package var sizes: KeyValuePairs<String, Int> {
            ["keyId": keyId.count, "clientDataJSON": clientDataJSON.count, "authenticatorData": authenticatorData.count,
             "signature": signature.count, "userHandle": userHandle?.count ?? 0]
        }
    }

    static let maxClientData = 4 * 1024, authenticatorDataSize = 37, signatureSizes = 8...72, userHandleSizes = 1...64

    /// The bytes as the phone sent them: the site's check of the signature needs exactly these.
    package let raw: Raw
    private let ask: PasskeyAsk

    package var sizes: KeyValuePairs<String, Int> { raw.sizes }

    package init(_ raw: Raw, for ask: PasskeyAsk) throws(Refusal) {
        guard PasskeyAsk.keyIdSizes.contains(raw.keyId.count) else { throw .keyIdSize }
        guard ask.keyIds.isEmpty || ask.keyIds.contains(raw.keyId) else { throw .keyIdNotAsked }
        try Self.checkClientData(raw.clientDataJSON, for: ask)
        try Self.checkAuthenticatorData([UInt8](raw.authenticatorData), for: ask)
        // ES256 in DER: a sequence (0x30) whose length, one byte at these sizes, is all the rest.
        let signature = [UInt8](raw.signature)
        guard Self.signatureSizes.contains(signature.count), signature[0] == 0x30, Int(signature[1]) == signature.count - 2 else {
            throw .signature
        }
        if let userHandle = raw.userHandle, !Self.userHandleSizes.contains(userHandle.count) { throw .userHandle }
        (self.raw, self.ask) = (raw, ask)
    }

    /// The same question: true only for the one this answer was checked with. Two questions with the same content are the same
    /// here, so which document asked and which phone answered stays the caller's to compare (see above).
    package func answers(_ ask: PasskeyAsk) -> Bool { self.ask == ask }

    /// By its fields, not by its bytes: the phone's system writes it and may add fields or change their order.
    private static func checkClientData(_ data: Data, for ask: PasskeyAsk) throws(Refusal) {
        guard data.count <= maxClientData else { throw .clientDataSize }
        // A NUL is never JSON, but in UTF-16, which JSONSerialization would read as well.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              let fields = JSONDepth.object(data) as? [String: Any] else { throw .clientDataShape }
        guard members(of: data) == fields.count else { throw .clientDataDoubleKey }
        guard fields["type"] as? String == "webauthn.get" else { throw .type }
        guard PasskeyAsk.bytes(fields["challenge"]) == ask.challenge else { throw .challenge }
        guard let origin = fields["origin"] as? String, origin == "https://" + ask.host else { throw .origin }
        if let sent = fields["crossOrigin"] {
            guard let number = sent as? NSNumber, PasskeyAsk.isBool(number), !number.boolValue else { throw .crossOrigin }
        }
        if let sent = fields["topOrigin"] {
            guard sent as? String == origin else { throw .topOrigin }
        }
    }

    /// How many members the outer object has as it is written. JSONSerialization keeps one of two members with the same key and
    /// says nothing; then this is more than it returns, also when one key is written with \u escapes. The text is known to be
    /// valid JSON, so outside of texts each colon at the first level is one member.
    private static func members(of json: Data) -> Int {
        var depth = 0, count = 0, inText = false, isEscaped = false
        for byte in json {
            if inText {
                if isEscaped { isEscaped = false }
                else if byte == UInt8(ascii: "\\") { isEscaped = true }
                else if byte == UInt8(ascii: "\"") { inText = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inText = true
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ":") where depth == 1: count += 1
            default: break
            }
        }
        return count
    }

    /// SHA-256 of the rpId (32 bytes), flags (1), counter (4). Any counter is right: a synced key always says 0. Exactly these
    /// bytes: more would be extensions, and we ask for none. The two reserved flags (0x02, 0x20) mean nothing yet and are let be.
    private static func checkAuthenticatorData(_ bytes: [UInt8], for ask: PasskeyAsk) throws(Refusal) {
        guard bytes.count == authenticatorDataSize else { throw .authenticatorDataSize }
        guard bytes.prefix(32).elementsEqual(SHA256.hash(data: Data(ask.rpId.utf8))) else { throw .rpIdHash }
        let flags = bytes[32]
        guard flags & 0x01 != 0 else { throw .personNotPresent }
        guard flags & 0x04 != 0 else { throw .personNotVerified }   // whatever the page asked: "preferred" is not enough
        guard flags & 0x10 == 0 || flags & 0x08 != 0 else { throw .syncedButNotSyncable }
        guard flags & 0xC0 == 0 else { throw .moreDataFlags }
    }
}
