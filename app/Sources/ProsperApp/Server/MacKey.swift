import Foundation
import ProsperEngineKernel
import Security

/// What the keychain answered: a private key, or the status that says why there is none.
enum MacKeyFound: @unchecked Sendable {   // a SecKey never changes
    case key(SecKey)
    case status(OSStatus)
}

/// Where the Mac's key lies. Calls may block.
protocol MacKeychain: Sendable {
    func find() -> MacKeyFound
    /// Makes a key that stays in the keychain.
    func make() -> MacKeyFound
    /// Removes the key for good.
    func remove() -> OSStatus
}

/// #3271. Its description is the case and the status only, never the key or its hash.
enum MacKeyAnswer: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case ready(SecKey, MacKeyHash)
    /// As ready; the key was made just now.
    case new(SecKey, MacKeyHash)
    /// The settings hold a hash and the keychain does not hold its key. Only a person may go on: a new key locks out
    /// every paired phone.
    case replacedNeedsAPerson
    /// A build without Prosper's keychain group: no key, no TLS, and never a key in a file.
    case unavailable
    /// To be tried again.
    case failed(OSStatus)

    init(_ status: OSStatus) { self = status == errSecMissingEntitlement ? .unavailable : .failed(status) }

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

/// #3271: the key that proves to the phone that this is the right Mac. The key lies in the keychain; its hash lies in the
/// settings too, so that a build that cannot see the key does not take that for a new Mac.
final class MacKey: @unchecked Sendable {   // UserDefaults may be used from any thread; the rest never changes
    /// Of this Mac only: not one of SyncedKeys.
    static let hashSetting = "macKey.hash"

    private let keychain: any MacKeychain
    private let settings: UserDefaults
    private let log = EngineHost.current.log.logger(category: "DchServer")
    /// One call after the other, so that two at once make one key.
    private let lock = NSLock()

    init(keychain: any MacKeychain, settings: UserDefaults) { (self.keychain, self.settings) = (keychain, settings) }

    /// The Mac's key. It is made here only when the keychain has none and the settings never saw one.
    func answer() -> MacKeyAnswer { lock.withLock { logged(current()) } }

    /// ONLY for the button "Make a new key" (#3272), after a person said yes: every paired phone has to be paired again.
    /// If it fails, the settings keep the old hash, so `answer()` does not make a key by itself afterwards.
    func makeNewKey() -> MacKeyAnswer {
        lock.withLock {
            let removed = keychain.remove()
            guard removed == errSecSuccess || removed == errSecItemNotFound else { return logged(MacKeyAnswer(removed)) }
            return logged(made())
        }
    }

    private func current() -> MacKeyAnswer {
        switch keychain.find() {
        case .key(let key): return found(key)
        case .status(errSecItemNotFound):
            guard keptHash == nil else { return .replacedNeedsAPerson }
            let answer = made()
            // Another program of ours made it meanwhile: that one counts.
            if case .failed(errSecDuplicateItem) = answer, case .key(let key) = keychain.find() { return found(key) }
            return answer
        case .status(let status): return MacKeyAnswer(status)
        }
    }

    private func found(_ key: SecKey) -> MacKeyAnswer {
        guard let hash = Self.hash(of: key) else { return .failed(errSecInvalidKeyRef) }
        guard let keptHash else {
            settings.set(hash.text, forKey: Self.hashSetting)
            return .ready(key, hash)
        }
        return keptHash == hash.text ? .ready(key, hash) : .replacedNeedsAPerson
    }

    /// Nothing counts before the keychain gave the same key back.
    private func made() -> MacKeyAnswer {
        switch keychain.make() {
        case .status(let status): return MacKeyAnswer(status)
        case .key(let new):
            guard let hash = Self.hash(of: new) else { return .failed(errSecInvalidKeyRef) }
            switch keychain.find() {
            case .status(let status): return MacKeyAnswer(status)
            case .key(let key):
                guard Self.hash(of: key) == hash else { return .failed(errSecVerifyFailed) }
                settings.set(hash.text, forKey: Self.hashSetting)
                return .new(key, hash)
            }
        }
    }

    /// Anything under the name counts as a hash, also what is not text: then no key is the right one.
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

    func find() -> MacKeyFound {
        var found: CFTypeRef?
        let one = query().merging([kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        let status = SecItemCopyMatching(one as CFDictionary, &found)
        guard status == errSecSuccess else { return .status(status) }
        guard let found, CFGetTypeID(found) == SecKeyGetTypeID() else { return .status(errSecInvalidKeyRef) }
        return .key(found as! SecKey)
    }

    func make() -> MacKeyFound {
        guard let attributes = attributes() else { return .status(errSecParam) }
        var error: Unmanaged<CFError>?
        if let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) { return .key(key) }
        guard let error = error?.takeRetainedValue() else { return .status(errSecInternalComponent) }
        return .status(OSStatus(exactly: CFErrorGetCode(error)) ?? errSecInternalComponent)
    }

    func remove() -> OSStatus { SecItemDelete(query() as CFDictionary) }
}
