import Foundation
import ProsperEngineKernel
import Security

/// What the keychain made: a private key, or the status that says why there is none.
enum MacKeyMade: @unchecked Sendable {   // a SecKey never changes
    case key(SecKey)
    case status(OSStatus)
}

/// What the keychain holds: all our keys in any order, none if the list is empty, or the status of any other answer.
enum MacKeysFound: @unchecked Sendable {   // a SecKey never changes
    case keys([SecKey])
    case status(OSStatus)
}

/// Where the Mac's key lies. Calls may block.
protocol MacKeychain: Sendable {
    /// All of them: two Prospers at their first start can each have made one.
    func find() -> MacKeysFound
    /// Makes a key that stays in the keychain.
    func make() -> MacKeyMade
    /// Removes every key of ours for good.
    func remove() -> OSStatus
}

/// #3271. Its description is the case and the status only, never the key or its hash.
enum MacKeyAnswer: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case ready(SecKey, MacKeyHash)
    /// As ready; the key was made just now.
    case new(SecKey, MacKeyHash)
    /// The settings hold a hash and the keychain holds no key at all. Only a person may go on: a new key locks out
    /// every paired phone.
    case replacedNeedsAPerson
    /// A build without Prosper's keychain group: no key, no TLS, and never a key in a file.
    case unavailable
    /// To be tried again.
    case failed(OSStatus)

    init(_ status: OSStatus) { self = status == errSecMissingEntitlement ? .unavailable : .failed(status) }

    /// #3272: why no key came; nil with one.
    var failure: OSStatus? {
        switch self {
        case .ready, .new: nil
        case .replacedNeedsAPerson: errSecItemNotFound
        case .unavailable: errSecMissingEntitlement
        case .failed(let status): status
        }
    }

    var description: String {
        switch self {
        case .ready: "ready"
        case .new: "new"
        case .replacedNeedsAPerson: "replaced, needs a person"
        case .unavailable: "unavailable"
        case .failed(let status): "failed (\(status))"
        }
    }
    var debugDescription: String { description }
}

/// #3271: the key that proves to the phone that this is the right Mac. The key lies in the keychain, and a key that is
/// there wins: any program of the user can write the settings. Its hash lies in the settings too, for two things only: it
/// picks one of several keys, and where no key is found it says that there was one, so that none is made in silence.
final class MacKey: @unchecked Sendable {   // UserDefaults may be used from any thread; the rest never changes
    /// The one of the running app: `lock` holds only within one object.
    static let shared = MacKey(keychain: MacKeyRealKeychain(), settings: EngineHost.current.defaults)

    /// Of this Mac only: not one of SyncedKeys.
    static let hashSetting = "macKey.hash"
    /// #3272: true from the moment another key takes the place of the one the settings knew until a person has seen its
    /// code. A yes or no, never the hash; of this Mac only as well.
    static let pairAgainSetting = "macKey.pairAgain"

    private enum Chosen {
        case key(SecKey, MacKeyHash)
        case status(OSStatus)
    }

    private let keychain: any MacKeychain
    private let settings: UserDefaults
    private let log = EngineHost.current.log.logger(category: "DchServer")
    /// One call after the other, so that two at once make one key.
    private let lock = NSLock()

    init(keychain: any MacKeychain, settings: UserDefaults) { (self.keychain, self.settings) = (keychain, settings) }

    /// The Mac's key. It is made here only when the keychain has none and the settings never saw one.
    func answer() -> MacKeyAnswer { lock.withLock { logged(current()) } }

    /// ONLY for the button "Make a new key" (#3272), after a person said yes: every paired phone has to be paired again.
    /// If the making fails, the settings keep the old hash, so `answer()` does not make a key by itself afterwards.
    func makeNewKey() -> MacKeyAnswer {
        lock.withLock {
            let removed = keychain.remove()
            guard removed == errSecSuccess || removed == errSecItemNotFound else { return logged(MacKeyAnswer(removed)) }
            return logged(made())
        }
    }

    private func current() -> MacKeyAnswer {
        switch look() {
        case .key(let key, let hash): return ready(key, hash)
        case .status(errSecItemNotFound):
            guard keptHash == nil else { return .replacedNeedsAPerson }
            let answer = made()
            // Another program of ours made it meanwhile: that one counts.
            if case .failed(errSecDuplicateItem) = answer, case .key(let key, let hash) = look() { return ready(key, hash) }
            return answer
        case .status(let status): return MacKeyAnswer(status)
        }
    }

    /// The one key of all that are there: the one with the kept hash, else the one with the smallest hash, so that two
    /// Prospers choose the same. errSecItemNotFound: there is none.
    private func look() -> Chosen {
        switch keychain.find() {
        case .status(let status): return .status(status)
        case .keys(let keys):
            let kept = keptHash
            let hashed = keys.compactMap { key in Self.hash(of: key).map { (key: key, hash: $0) } }
            if let one = hashed.first(where: { $0.hash.text == kept }) { return .key(one.key, one.hash) }
            // One that cannot be read may be the right one.
            guard hashed.count == keys.count else { return .status(errSecInvalidKeyRef) }
            guard let one = hashed.min(by: { $0.hash.text.utf8.lexicographicallyPrecedes($1.hash.text.utf8) }) else {
                return .status(errSecItemNotFound)
            }
            return .key(one.key, one.hash)
        }
    }

    /// The settings follow the key.
    private func ready(_ key: SecKey, _ hash: MacKeyHash) -> MacKeyAnswer {
        if let kept = keptHash, kept != hash.text { log.notice("Mac key: the settings held another hash, corrected") }
        pairAgain(for: hash)
        if keptHash != hash.text { settings.set(hash.text, forKey: Self.hashSetting) }
        return .ready(key, hash)
    }

    /// The hash is kept as soon as there is a key, before the keychain gives it back: a key that is then never found
    /// needs a person, instead of one more key at every call.
    private func made() -> MacKeyAnswer {
        switch keychain.make() {
        case .status(let status): return MacKeyAnswer(status)
        case .key(let new):
            guard let hash = Self.hash(of: new) else { return .failed(errSecInvalidKeyRef) }
            pairAgain(for: hash)
            settings.set(hash.text, forKey: Self.hashSetting)
            switch look() {
            case .status(let status): return MacKeyAnswer(status)
            case .key(let key, let chosen): return chosen == hash ? .new(key, chosen) : ready(key, chosen)
            }
        }
    }

    /// #3272, before the hash is kept: a first key has no phone that knows another one.
    private func pairAgain(for hash: MacKeyHash) {
        if let kept = keptHash, kept != hash.text { settings.set(true, forKey: Self.pairAgainSetting) }
    }

    /// Anything under the name counts as a hash, also what is not text: there was a key once.
    private var keptHash: String? { settings.object(forKey: Self.hashSetting).map { $0 as? String ?? "" } }

    private func logged(_ answer: MacKeyAnswer) -> MacKeyAnswer {
        log.notice("Mac key: \(answer.description, privacy: .public)")
        return answer
    }

    private static func point(of key: SecKey) -> Data? {
        SecKeyCopyPublicKey(key).flatMap { SecKeyCopyExternalRepresentation($0, nil) } as Data?
    }

    static func hash(of key: SecKey) -> MacKeyHash? { point(of: key).flatMap(MacKeyHash.init(point:)) }

    /// The key with a certificate for TLS, made in memory at each start and stored nowhere.
    static func identity(of key: SecKey) -> SecIdentity? {
        guard let point = point(of: key),
              let der = MacKeyCertificate.der(point: point, sign: {
                  SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, $0 as CFData, nil) as Data?
              }),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
        return SecIdentityCreate(nil, certificate, key)
    }
}

/// The real one: Prosper's group in the data protection keychain, this Mac only, as the other stores' items.
struct MacKeyRealKeychain: MacKeychain {
    /// The kind of key, decided once before the first release (sec-1, C3). A running program never falls back to another
    /// kind: that would be another key, and every paired phone would refuse this Mac.
    static let kind = kSecAttrTokenIDSecureEnclave as String
    static let tag = Data("eu.illegible.prosper.mac-key".utf8)

    func query() -> [String: Any] {
        [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: Self.tag,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }

    /// All keys under the tag, of any kind: the kind is checked on what comes back.
    func search() -> [String: Any] {
        query().merging([kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitAll]) { $1 }
    }

    /// Usable with the screen locked, once the Mac was unlocked after its start; the person is never asked.
    func attributes() -> [String: Any]? {
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                                           .privateKeyUsage, nil) else { return nil }
        return [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: Self.kind,
            kSecUseDataProtectionKeychain as String: true,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: Self.tag,
                kSecAttrAccessControl as String: access,
                kSecAttrSynchronizable as String: false,
            ] as [String: Any],
        ]
    }

    func find() -> MacKeysFound {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(search() as CFDictionary, &found)
        let (answer, ignored) = Self.read(status, found)
        if ignored > 0 {
            EngineHost.current.log.logger(category: "DchServer").error("Mac key: \(ignored, privacy: .public) under our tag not in the Enclave, ignored")
        }
        return answer
    }

    /// There are keys under our tag and none says that it lies in the Enclave. A status of its own, and not "no key": if the
    /// system ever stops telling us, a person must not be asked to delete a good key for a new one that is hidden as well.
    static let noneInTheEnclave = errSecNoSuchAttr

    /// What a search gave, without the keys of another kind, and how many of those there were.
    static func read(_ status: OSStatus, _ found: CFTypeRef?) -> (MacKeysFound, ignored: Int) {
        if status == errSecItemNotFound { return (.keys([]), 0) }
        guard status == errSecSuccess else { return (.status(status), 0) }
        guard let items = found as? [AnyObject], items.allSatisfy({ CFGetTypeID($0) == SecKeyGetTypeID() }) else {
            return (.status(errSecInvalidKeyRef), 0)
        }
        let ours = items.map { $0 as! SecKey }.filter { isOurKind(SecKeyCopyAttributes($0) as? [String: Any]) }
        return (ours.isEmpty && !items.isEmpty ? .status(noneInTheEnclave) : .keys(ours), items.count - ours.count)
    }

    /// Only a key that lies in the Enclave counts; any other is never used.
    static func isOurKind(_ attributes: [String: Any]?) -> Bool {
        attributes?[kSecAttrTokenID as String] as? String == kind
    }

    func make() -> MacKeyMade {
        guard let attributes = attributes() else { return .status(errSecParam) }
        var error: Unmanaged<CFError>?
        if let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) { return .key(key) }
        guard let error = error?.takeRetainedValue() else { return .status(errSecInternalComponent) }
        return .status(OSStatus(exactly: CFErrorGetCode(error)) ?? errSecInternalComponent)
    }

    /// Of any kind.
    func remove() -> OSStatus { SecItemDelete(query() as CFDictionary) }
}
