import Foundation

/// #3251: a value of a sign-in. Whatever writes it out (a text, a debugger, `dump`) sees sizes, never what it holds.
package protocol PasskeyPrivate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var sizes: KeyValuePairs<String, Int> { get }
}

package extension PasskeyPrivate {
    var description: String { "\(Self.self)(" + sizes.map { "\($0.key): \($0.value)" }.joined(separator: ", ") + ")" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: sizes.map { (label: $0.key, value: $0.value as Any) }, displayStyle: .struct) }
}

/// #3251: a page's question for a passkey that has passed every check. The initializer is the only way to one. Pure: it
/// opens nothing and keeps nothing. The page is hostile and can call the message handler itself, so its message is read
/// field by field, and where the question comes from is taken from WebKit only.
///
/// Not checked here, for the caller (#3252, #3253): that the question comes from a block of this sign-in, that no other
/// one is open in it, how many there were, and which document asked.
package struct PasskeyAsk: Equatable, Sendable, PasskeyPrivate {
    package enum Refusal: String, Error, Sendable, CaseIterable {
        case frame, scheme, port
        /// Not a DNS name as it must be written: an IP address, one label, a dot at the end, a letter outside ASCII, nothing.
        case host
        /// A good name, but none of this sign-in.
        case hostNotListed
        /// Badly written, or neither the host nor a parent of it. A browser says SecurityError here and nowhere else.
        case rpId
        case messageSize, messageType, challenge, keyIds, timeout
        case noTimeLeft
    }

    /// WKFrameInfo.securityOrigin and isMainFrame as WebKit gives them.
    package struct Origin: Sendable, PasskeyPrivate {
        package let scheme, host: String, port: Int, isMainFrame: Bool

        package init(scheme: String, host: String, port: Int, isMainFrame: Bool) {
            (self.scheme, self.host, self.port, self.isMainFrame) = (scheme, host, port, isMainFrame)
        }

        package var sizes: KeyValuePairs<String, Int> { ["scheme": scheme.utf8.count, "host": host.utf8.count] }
    }

    static let maxMessage = 64 * 1024, challengeSizes = 16...1024, maxKeyIds = 64, keyIdSizes = 1...1023
    static let leastSeconds = 180.0

    /// In lower case. The origin that must stand in the answer is "https://" + host.
    package let host: String
    /// In lower case; the host itself when the page names none.
    package let rpId: String
    package let challenge: Data
    /// Empty: the phone chooses among all its passkeys of this rpId.
    package let keyIds: [Data]
    /// How long the question may stay open.
    package let seconds: Double

    package var sizes: KeyValuePairs<String, Int> {
        ["host": host.utf8.count, "rpId": rpId.utf8.count, "challenge": challenge.count, "keyIds": keyIds.count]
    }

    /// `message`: the body of the script message, `{challenge, rpId?, allow?, timeout?}`: bytes as base64url without padding,
    /// the timeout in milliseconds. `hosts`: the exact hosts of this sign-in in lower case; one in another spelling fits
    /// nothing. `secondsLeft`: what is left of the whole sign-in.
    package init(message: Any, from origin: Origin, hosts: Set<String>, secondsLeft: Double) throws(Refusal) {
        guard origin.isMainFrame else { throw .frame }
        guard origin.scheme == "https" else { throw .scheme }
        guard origin.port == 0 || origin.port == 443 else { throw .port }   // 0 is WebKit's word for the usual one
        guard let host = Self.name(origin.host) else { throw .host }
        guard hosts.contains(host) else { throw .hostNotListed }

        guard Self.fits(message) else { throw .messageSize }
        guard let fields = message as? [String: Any] else { throw .messageType }
        var rpId = host
        if let sent = fields["rpId"] {
            // A public suffix of two labels ("co.uk") passes: the system has no public list of them. The phone and iOS refuse it.
            guard let text = sent as? String, let name = Self.name(text), host == name || host.hasSuffix("." + name),
                  !Self.isEncoded(name) || hosts.contains(name) else { throw .rpId }
            rpId = name
        }
        guard let challenge = Self.bytes(fields["challenge"]), Self.challengeSizes.contains(challenge.count) else { throw .challenge }
        var keyIds: [Data] = []
        if let sent = fields["allow"] {
            guard let list = sent as? [Any], list.count <= Self.maxKeyIds else { throw .keyIds }
            keyIds = list.compactMap(Self.bytes)
            guard keyIds.count == list.count, keyIds.allSatisfy({ Self.keyIdSizes.contains($0.count) }),
                  Set(keyIds).count == keyIds.count else { throw .keyIds }
        }
        var timeout: Double?
        if let sent = fields["timeout"] {
            guard let number = sent as? NSNumber, !Self.isBool(number) else { throw .timeout }
            timeout = number.doubleValue
        }
        guard let seconds = Self.seconds(timeout: timeout, left: secondsLeft) else { throw .noTimeLeft }
        (self.host, self.rpId, self.challenge, self.keyIds, self.seconds) = (host, rpId, challenge, keyIds, seconds)
    }

    /// A DNS name of at least two labels, in lower case. ASCII is asked for before the lower case: a Kelvin sign turns into a
    /// plain k there. What a parser reads as an IP address, and "localhost" and "local", is WebAddress's to say.
    static func name(_ text: String) -> String? {
        guard text.utf8.count <= 253, text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let name = text.lowercased()
        let labels = name.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        let dash = UInt8(ascii: "-")
        guard labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != dash && label.last != dash && label.allSatisfy { isLetterOrDigit($0) || $0 == dash }
        }), WebAddress(URL(string: "https://\(name)/")) == .internet else { return nil }
        return name
    }

    /// A name that stands for letters outside ASCII can look like another one, so it counts only when it is listed itself.
    private static func isEncoded(_ name: String) -> Bool { name.split(separator: ".").contains { $0.hasPrefix("xn--") } }

    /// The size of a message that is not decoded yet: the text in it, and 8 bytes for each value so that many small ones, or a
    /// list that holds itself, come to an end as well.
    static func fits(_ message: Any) -> Bool {
        var left = maxMessage, open = [message]
        while let value = open.popLast() {
            left -= 8
            if let text = value as? String {
                left -= text.utf8.count
            } else if let fields = value as? [String: Any] {
                guard fields.count <= left else { return false }
                for (key, value) in fields { left -= key.utf8.count; open.append(value) }
            } else if let list = value as? [Any] {
                guard list.count <= left else { return false }
                open += list
            }
            guard left >= 0 else { return false }
        }
        return true
    }

    /// base64url without padding; nil for anything else.
    static func bytes(_ value: Any?) -> Data? {
        guard let text = value as? String, text.utf8.count % 4 != 1, text.utf8.allSatisfy({
            isLetterOrDigit($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
        }) else { return nil }
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.utf8.count % 4) % 4))
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: false
        }
    }

    /// A number and a truth value are both NSNumber, and `as? Bool` takes 0 and 1.
    static func isBool(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }

    /// What the page wishes (in milliseconds), never under three minutes: the person has to find the phone. Never over what is
    /// left, which is also the answer when the page wishes nothing. Nil when nothing is left.
    static func seconds(timeout: Double?, left: Double) -> Double? {
        guard left.isFinite, left > 0 else { return nil }
        guard let timeout else { return left }
        return min(left, timeout.isNaN ? leastSeconds : max(leastSeconds, timeout / 1000))
    }
}
