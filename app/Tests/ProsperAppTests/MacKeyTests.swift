import Foundation
import Security
import XCTest
@testable import ProsperApp

/// Stands in for the keychain and counts. No row here reaches the real one or the Secure Enclave.
private final class FakeMacKeychain: MacKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SecKey?
    private var _makes = 0, _removes = 0
    var makes: Int { lock.withLock { _makes } }
    var removes: Int { lock.withLock { _removes } }
    var holds: SecKey? { lock.withLock { key } }

    /// Set before the first call. A status here is what that call answers instead of doing its work.
    var findStatus: OSStatus?, makeStatus: OSStatus?, removeStatus: OSStatus?
    /// What every look after a making answers.
    var afterMake: MacKeyFound?
    /// Another program's key, there by the time ours is to be made.
    var meanwhile: SecKey?

    init(_ key: SecKey? = nil) { self.key = key }

    func find() -> MacKeyFound {
        lock.withLock {
            if let findStatus { return .status(findStatus) }
            if _makes > 0, let afterMake { return afterMake }
            return key.map(MacKeyFound.key) ?? .status(errSecItemNotFound)
        }
    }

    func make() -> MacKeyFound {
        usleep(2000)   // room for a second call to come in between
        return lock.withLock {
            _makes += 1
            if let meanwhile { key = meanwhile; return .status(errSecDuplicateItem) }
            if let makeStatus { return .status(makeStatus) }
            let new = macKeyTestKey()
            key = new
            return .key(new)
        }
    }

    func remove() -> OSStatus {
        lock.withLock {
            _removes += 1
            if let removeStatus { return removeStatus }
            defer { key = nil }
            return key == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}

/// An ordinary P-256 key in memory only.
private func macKeyTestKey() -> SecKey {
    let attributes: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits as String: 256,
        kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
    ]
    return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
}

private func macKeyTestPoint(_ key: SecKey) -> Data {
    SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
}

private func macKeyTestBytes(_ hex: String) -> Data {
    let digits = Array(hex)
    return Data(stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) })
}

private extension MacKeyAnswer {
    var hash: MacKeyHash? {
        switch self {
        case .ready(_, let hash), .new(_, let hash): hash
        case .replacedNeedsAPerson, .unavailable, .failed: nil
        }
    }
}

final class MacKeyStoreTests: XCTestCase {
    private func text(_ key: SecKey) -> String { MacKey.hash(of: key)!.text }

    private func settings(_ hash: Any? = nil) -> UserDefaults {
        let defaults = scratchDefaults("macKey")
        if let hash { defaults.set(hash, forKey: MacKey.hashSetting) }
        return defaults
    }

    private func kept(_ settings: UserDefaults) -> String? { settings.string(forKey: MacKey.hashSetting) }

    /// One row: the answer, how many keys were made, what the settings hold afterwards.
    private func check(_ row: String, _ keychain: FakeMacKeychain, _ settings: UserDefaults, answer: String, key: SecKey? = nil,
                       makes: Int, kept: String?, line: UInt = #line) {
        let got = MacKey(keychain: keychain, settings: settings).answer()
        XCTAssertEqual("\(got)", answer, row, line: line)
        XCTAssertEqual(got.hash?.text, key.map(text), row, line: line)
        XCTAssertEqual(keychain.makes, makes, "\(row): keys made", line: line)
        XCTAssertEqual(self.kept(settings), kept, "\(row): settings", line: line)
        XCTAssertEqual(keychain.removes, 0, "\(row): keys removed", line: line)
    }

    func testAKeyThatIsThere() {
        let key = macKeyTestKey(), other = macKeyTestKey()
        check("same hash", FakeMacKeychain(key), settings(text(key)), answer: "ready", key: key, makes: 0, kept: text(key))
        check("no hash", FakeMacKeychain(key), settings(), answer: "ready", key: key, makes: 0, kept: text(key))
        check("another hash", FakeMacKeychain(key), settings(text(other)), answer: "replaced, needs a person", makes: 0, kept: text(other))
    }

    func testNothingThereMakesOneKeyAndKeepsItsHash() {
        let keychain = FakeMacKeychain(), defaults = settings()
        let key = MacKey(keychain: keychain, settings: defaults)
        let first = key.answer(), second = key.answer()
        XCTAssertEqual("\(first)", "new")
        XCTAssertEqual("\(second)", "ready")
        XCTAssertNotNil(first.hash)
        XCTAssertEqual(first.hash, second.hash)
        XCTAssertEqual(kept(defaults), first.hash?.text)
        XCTAssertEqual(keychain.holds.map(text), first.hash?.text)
        XCTAssertEqual(keychain.makes, 1)
    }

    func testAHashWithoutItsKeyMakesNoKey() {
        let old = text(macKeyTestKey())
        check("key missing", FakeMacKeychain(), settings(old), answer: "replaced, needs a person", makes: 0, kept: old)
        check("not text", FakeMacKeychain(), settings(7), answer: "replaced, needs a person", makes: 0, kept: "7")
        check("empty text", FakeMacKeychain(), settings(""), answer: "replaced, needs a person", makes: 0, kept: "")
    }

    func testAnyOtherStatusMakesNoKey() {
        for (status, answer) in [(errSecInteractionNotAllowed, "failed (-25308)"), (errSecMissingEntitlement, "unavailable"),
                                 (errSecNotAvailable, "failed (-25291)"), (errSecIO, "failed (-36)")] {
            for hash in [nil, "kept"] as [String?] {
                let keychain = FakeMacKeychain(macKeyTestKey())
                keychain.findStatus = status
                check("status \(status)", keychain, settings(hash), answer: answer, makes: 0, kept: hash)
            }
        }
    }

    func testLockedIsReadyOnceItIsUnlocked() {
        let own = macKeyTestKey(), keychain = FakeMacKeychain(own), defaults = settings(text(own))
        let key = MacKey(keychain: keychain, settings: defaults)
        keychain.findStatus = errSecInteractionNotAllowed
        XCTAssertEqual("\(key.answer())", "failed (-25308)")
        keychain.findStatus = nil
        XCTAssertEqual("\(key.answer())", "ready")
        XCTAssertEqual(keychain.makes, 0)
    }

    func testAMakingThatFailsKeepsNoHash() {
        let refused = FakeMacKeychain()
        refused.makeStatus = errSecIO
        check("refused", refused, settings(), answer: "failed (-36)", makes: 1, kept: nil)
        let noGroup = FakeMacKeychain()
        noGroup.makeStatus = errSecMissingEntitlement
        check("no group", noGroup, settings(), answer: "unavailable", makes: 1, kept: nil)
    }

    func testAKeyIsReadBackBeforeItCounts() {
        let differs = FakeMacKeychain()
        differs.afterMake = .key(macKeyTestKey())
        check("differs", differs, settings(), answer: "failed (-67808)", makes: 1, kept: nil)
        let gone = FakeMacKeychain()
        gone.afterMake = .status(errSecItemNotFound)
        check("gone", gone, settings(), answer: "failed (-25300)", makes: 1, kept: nil)

        // Locked in between, or ended there: the key that was made is the one found the next time.
        let locked = FakeMacKeychain(), defaults = settings()
        locked.afterMake = .status(errSecInteractionNotAllowed)
        check("locked", locked, defaults, answer: "failed (-25308)", makes: 1, kept: nil)
        locked.afterMake = nil
        check("found again", locked, defaults, answer: "ready", key: locked.holds, makes: 1, kept: locked.holds.map(text))
    }

    func testAnotherProgramsKeyCountsWhenItWasFirst() {
        let theirs = macKeyTestKey(), keychain = FakeMacKeychain()
        keychain.meanwhile = theirs
        check("meanwhile", keychain, settings(), answer: "ready", key: theirs, makes: 1, kept: text(theirs))
    }

    func testEightCallsAtOnceMakeOneKey() {
        let keychain = FakeMacKeychain(), defaults = settings()
        let key = MacKey(keychain: keychain, settings: defaults)
        let lock = NSLock()
        nonisolated(unsafe) var answers: [MacKeyAnswer] = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let answer = key.answer()
            lock.withLock { answers.append(answer) }
        }
        XCTAssertEqual(keychain.makes, 1)
        XCTAssertEqual(answers.map { "\($0)" }.sorted(), ["new"] + Array(repeating: "ready", count: 7))
        XCTAssertEqual(Set(answers.map { $0.hash?.text }), [kept(defaults)])
        XCTAssertNotNil(kept(defaults))
    }

    func testMakeNewKeyReplacesKeyAndHash() {
        let old = macKeyTestKey(), keychain = FakeMacKeychain(old), defaults = settings(text(old))
        let key = MacKey(keychain: keychain, settings: defaults)
        let answer = key.makeNewKey()
        XCTAssertEqual("\(answer)", "new")
        XCTAssertNotNil(answer.hash)
        XCTAssertNotEqual(answer.hash?.text, text(old))
        XCTAssertEqual(kept(defaults), answer.hash?.text)
        XCTAssertEqual("\(key.answer())", "ready")
        XCTAssertEqual([keychain.removes, keychain.makes], [1, 1])

        // What the button is there for: the hash is kept and the key is gone.
        let gone = FakeMacKeychain(), before = settings(text(old))
        XCTAssertEqual("\(MacKey(keychain: gone, settings: before).makeNewKey())", "new")
        XCTAssertEqual(kept(before), gone.holds.map(text))
    }

    func testAMakeNewKeyThatFailsKeepsTheOldHash() {
        let old = macKeyTestKey()
        func row(_ name: String, answer: String, makes: Int, then: String, _ change: (FakeMacKeychain) -> Void) {
            let keychain = FakeMacKeychain(old), defaults = settings(text(old))
            change(keychain)
            let key = MacKey(keychain: keychain, settings: defaults)
            XCTAssertEqual("\(key.makeNewKey())", answer, name)
            XCTAssertEqual(keychain.makes, makes, name)
            XCTAssertEqual(kept(defaults), text(old), name)
            XCTAssertEqual("\(key.answer())", then, "\(name), then")
            XCTAssertEqual(keychain.makes, makes, "\(name): none made by itself afterwards")
        }
        row("making fails", answer: "failed (-36)", makes: 1, then: "replaced, needs a person") { $0.makeStatus = errSecIO }
        row("another was first", answer: "failed (-25299)", makes: 1, then: "replaced, needs a person") { $0.meanwhile = macKeyTestKey() }
        row("read back differs", answer: "failed (-67808)", makes: 1, then: "replaced, needs a person") { $0.afterMake = .key(macKeyTestKey()) }
        row("removing fails", answer: "failed (-25308)", makes: 0, then: "ready") { $0.removeStatus = errSecInteractionNotAllowed }
        row("no group", answer: "unavailable", makes: 0, then: "ready") { $0.removeStatus = errSecMissingEntitlement }
    }

    func testNoDescriptionShowsTheHash() throws {
        let key = macKeyTestKey(), hash = try XCTUnwrap(MacKey.hash(of: key))
        for answer in [MacKeyAnswer.ready(key, hash), .new(key, hash)] {
            for shown in ["\(answer)", String(reflecting: answer), "\([answer])", "\(hash)", String(reflecting: hash), "\([hash])"] {
                XCTAssertFalse(shown.contains(hash.text) || shown.contains(hash.short) || shown.contains("SecKey"))
            }
        }
    }

    /// Another Mac that got this hash would hold a hash without its key.
    func testTheHashIsNotSyncedToOtherMacs() {
        XCTAssertFalse(SyncedKeys.isSynced(MacKey.hashSetting))
    }

    /// Reads what the real calls would be given; none is made.
    func testTheRealQueries() throws {
        let real = MacKeyRealKeychain()
        let attributes = try XCTUnwrap(real.attributes())
        XCTAssertEqual(attributes[kSecAttrTokenID as String] as? String, kSecAttrTokenIDSecureEnclave as String)
        XCTAssertEqual(attributes[kSecAttrKeyType as String] as? String, kSecAttrKeyTypeECSECPrimeRandom as String)
        XCTAssertEqual(attributes[kSecAttrKeySizeInBits as String] as? Int, 256)
        XCTAssertEqual(attributes[kSecUseDataProtectionKeychain as String] as? Bool, true)
        let key = try XCTUnwrap(attributes[kSecPrivateKeyAttrs as String] as? [String: Any])
        XCTAssertEqual(key[kSecAttrIsPermanent as String] as? Bool, true)
        XCTAssertEqual(key[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(key[kSecAttrApplicationTag as String] as? Data, MacKeyRealKeychain.tag)
        let access = try XCTUnwrap(key[kSecAttrAccessControl as String]) as CFTypeRef
        func made(_ when: CFString, _ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
            try XCTUnwrap(SecAccessControlCreateWithFlags(nil, when, flags, nil))
        }
        XCTAssertTrue(CFEqual(access, try made(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage)))
        XCTAssertFalse(CFEqual(access, try made(kSecAttrAccessibleAfterFirstUnlock, .privateKeyUsage)))
        XCTAssertFalse(CFEqual(access, try made(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, [.privateKeyUsage, .userPresence])))

        let query = real.query()
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassKey as String)
        XCTAssertEqual(query[kSecAttrKeyClass as String] as? String, kSecAttrKeyClassPrivate as String)
        XCTAssertEqual(query[kSecAttrApplicationTag as String] as? Data, MacKeyRealKeychain.tag)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        for group in [query, attributes, key] { XCTAssertTrue(group[kSecAttrAccessGroup as String] == nil, "the default group") }
    }
}

final class MacKeyCertificateTests: XCTestCase {
    /// The phone holds the same two: the P-256 base point and twice the base point.
    func testTheHashOfTwoKnownPoints() throws {
        let one = try XCTUnwrap(MacKeyHash(point: macKeyTestBytes("046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"
            + "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")))
        XCTAssertEqual(one.text, "aYvqY9xEo0RmP_FCmuoQhC3ye2uZHvJYZrLGwCzcxb4")
        XCTAssertEqual(one.short, "D65Y-MRYW-8JHM-8SHZ")
        let two = try XCTUnwrap(MacKeyHash(point: macKeyTestBytes("047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978"
            + "07775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1")))
        XCTAssertEqual(two.text, "qfMA61lg6JEzr3NiARoeJvDi6i423EAqBK9sGSuJGow")
        XCTAssertEqual(two.short, "N7SG-1TTS-C3M9-2CXF")
    }

    func testOtherBytesHaveNoHashAndNoCertificate() {
        for point in [Data(), Data([4]), Data([4]) + Data(count: 63), Data([4]) + Data(count: 65), Data([2]) + Data(count: 64)] {
            XCTAssertTrue(MacKeyHash(point: point) == nil)
            XCTAssertTrue(MacKeyCertificate.der(point: point, sign: { _ in Data([1]) }) == nil)
        }
        XCTAssertTrue(MacKeyCertificate.der(point: Data([4]) + Data(count: 64), sign: { _ in nil }) == nil)
    }

    func testLengths() {
        for (count, head) in [(0, [0]), (127, [127]), (128, [0x81, 128]), (255, [0x81, 255]), (256, [0x82, 1, 0]),
                              (65536, [0x83, 1, 0, 0])] as [(Int, [UInt8])] {
            let content = [UInt8](repeating: 7, count: count)
            XCTAssertEqual(MacKeyCertificate.item(4, content), [4] + head + content, "\(count)")
        }
    }

    func testTheSystemReadsTheCertificateAndItsSignatureHolds() throws {
        let key = macKeyTestKey()
        var body = Data(), signature = Data()
        let der = try XCTUnwrap(MacKeyCertificate.der(point: macKeyTestPoint(key)) {
            body = $0
            signature = (SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, $0 as CFData, nil) as Data?) ?? Data()
            return signature
        })
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let inside = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        XCTAssertEqual(MacKeyHash(point: inside), MacKey.hash(of: key))
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificate) as String?, "Prosper")
        // What was signed is what stands in the certificate, right behind its own head of four bytes.
        XCTAssertEqual(der.dropFirst(4).prefix(body.count), body)
        XCTAssertEqual(der.suffix(signature.count), signature)
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256, body as CFData, signature as CFData, nil))
        XCTAssertTrue(der.range(of: Data("491231235959Z".utf8)) != nil)
    }

    func testTheIdentityHoldsTheKeyAndSaysNothingOfTheMac() throws {
        let key = macKeyTestKey(), hash = MacKey.hash(of: key)
        XCTAssertNotNil(hash)
        for _ in 0..<2 {   // two starts: two certificates, one hash
            let identity = try XCTUnwrap(MacKey.identity(of: key))
            var certificate: SecCertificate?, own: SecKey?
            XCTAssertEqual(SecIdentityCopyCertificate(identity, &certificate), errSecSuccess)
            XCTAssertEqual(SecIdentityCopyPrivateKey(identity, &own), errSecSuccess)
            XCTAssertEqual(own.flatMap { MacKey.hash(of: $0) }, hash)
            let made = try XCTUnwrap(certificate), publicKey = try XCTUnwrap(SecCertificateCopyKey(made))
            XCTAssertEqual(MacKey.hash(of: publicKey), hash)
            let text = String(decoding: SecCertificateCopyData(made) as Data, as: UTF8.self).lowercased()
            let host = ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? ""
            for name in [host, NSUserName(), NSFullUserName()] where name.count > 2 {
                XCTAssertFalse(text.contains(name.lowercased()), "a name of this Mac or its user")
            }
        }
    }

    /// Apart from the key and the signature every Mac's certificate is the same.
    func testOnlyTheKeyDiffers() throws {
        let one = macKeyTestPoint(macKeyTestKey()), two = macKeyTestPoint(macKeyTestKey())
        var first = try XCTUnwrap(MacKeyCertificate.der(point: one) { _ in Data([1]) })
        let second = try XCTUnwrap(MacKeyCertificate.der(point: two) { _ in Data([1]) })
        XCTAssertNotEqual(first, second)
        first.replaceSubrange(try XCTUnwrap(first.range(of: one)), with: two)
        XCTAssertEqual(first, second)
    }
}
