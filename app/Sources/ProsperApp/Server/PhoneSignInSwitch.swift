import AppKit
import Combine
import LocalAuthentication
import ProsperClipboard
import ProsperEngineKernel
import ProsperWebBlock
import Security

/// #3486: the iPhone a person let in with the switch in Settings. That it is there and fits IS the switch. It prints as a size.
struct PhoneSignInRecord: Codable, Equatable, Sendable, PasskeyPrivate {
    static let version = 1

    var version = Self.version
    /// The hash of the Mac's key the iPhone had confirmed.
    let key: String
    /// Tailscale's stable id of the device.
    let node: String
    /// Cleaned already.
    let name: String
    let date: Date

    var sizes: KeyValuePairs<String, Int> { ["records": 1] }

    static func read(_ data: Data) throws(PhoneSignInProblem) -> PhoneSignInRecord {
        guard let record = try? JSONDecoder().decode(Self.self, from: data), record.version == version, !record.key.isEmpty, !record.node.isEmpty else {
            throw .unreadable
        }
        return record
    }
}

/// Why the keychain gave, took or removed nothing. Each one means no.
enum PhoneSignInProblem: Error, Equatable, Sendable {
    /// A build without Prosper's keychain group.
    case noGroup
    case locked
    case refused(OSStatus)
    /// Also one of a newer Prosper.
    case unreadable
    /// A test came to the real keychain.
    case underTest

    init?(_ status: OSStatus) {
        switch status {
        case errSecSuccess: return nil
        case errSecMissingEntitlement: self = .noGroup
        case errSecInteractionNotAllowed: self = .locked
        default: self = .refused(status)
        }
    }
}

/// Where the record lies. Calls may block, so they come on a queue.
protocol PhoneSignInStore: Sendable {
    /// nil: there is none.
    func read() throws(PhoneSignInProblem) -> Data?
    func write(_ data: Data) throws(PhoneSignInProblem)
    /// None there is as good as removed.
    func remove() throws(PhoneSignInProblem)
}

/// One item in Prosper's group of the data protection keychain, this Mac only, as MacKeyRealKeychain. Another program of this user
/// does not reach it, which is why the switch is here and not in the settings.
struct PhoneSignInKeychain: PhoneSignInStore {
    static let service = "eu.illegible.prosper.phone-sign-in"

    /// macOS is never to ask the person here: it refuses instead.
    func query() -> [String: Any] {
        let quiet = LAContext()
        quiet.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: "confirmed-iphone",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: quiet,
        ]
    }

    func addition(_ data: Data) -> [String: Any] {
        query().merging([
            kSecAttrLabel as String: "Prosper: the iPhone that may sign in",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]) { $1 }
    }

    private func isLive() throws(PhoneSignInProblem) {
        guard NSClassFromString("XCTestCase") == nil else { throw .underTest }
    }

    func read() throws(PhoneSignInProblem) -> Data? {
        try isLive()
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query().merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        if let problem = PhoneSignInProblem(status) { throw problem }
        guard let data = found as? Data else { throw .unreadable }
        return data
    }

    func write(_ data: Data) throws(PhoneSignInProblem) {
        try isLive()
        var status = SecItemUpdate(query() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(addition(data) as CFDictionary, nil) }
        if let problem = PhoneSignInProblem(status) { throw problem }
    }

    func remove() throws(PhoneSignInProblem) {
        try isLive()
        let status = SecItemDelete(query() as CFDictionary)
        if status != errSecItemNotFound, let problem = PhoneSignInProblem(status) { throw problem }
    }
}

/// #3486: who may answer the sign-ins from the phone. The phone's word is only an offer, held in memory; a person's press in Settings makes
/// the record of it. Memory counts after the one reading at the start, and only while the record's hash is that of the Mac's key now.
/// Nothing of it goes to a log.
@MainActor final class PhoneSignInSwitch {
    /// A device that says it has confirmed this Mac's key.
    struct Offer: Equatable, Identifiable, Sendable, PasskeyPrivate {
        /// Tailscale's stable id.
        let id: String
        let name: String, key: String
        var sizes: KeyValuePairs<String, Int> { ["offers": 1] }
    }

    static let shared: PhoneSignInSwitch = PhoneSignInSwitch(store: PhoneSignInKeychain(), defaults: EngineHost.current.defaults,
                                          changed: { AgentWebPages.shared.signIns.phoneChanged() })
    nonisolated static let mostOffers = 3
    /// The switch before the record, which any program of this user could write. It is removed and never read.
    nonisolated static let oldSetting = "phoneSignIn"
    /// "To go": what lies in the keychain counts for nothing and is still to be removed. Of this Mac only: not one of SyncedKeys.
    nonisolated static let toGoSetting = "phoneSignIn.toGo"

    private let store: any PhoneSignInStore, defaults: UserDefaults
    /// What counts, an offer or a problem is another one.
    var changed: @MainActor () -> Void
    private let queue = DispatchQueue(label: "eu.illegible.prosper.phone-sign-in", qos: .userInitiated)

    private(set) var record: PhoneSignInRecord?
    /// In the order the devices came; of more than `mostOffers` the newest.
    private(set) var offers: [Offer] = []
    private(set) var problem: PhoneSignInProblem?
    /// The hash of the Mac's key now; nil: it is not known, or a new one is being made.
    private var key: String?
    /// False until the keychain has said what is there; one that is locked or refused has not, and is asked again at an unlock.
    private(set) var isRead = false
    /// Who took its word back before the record was read.
    private var left: Set<String> = []
    private var isSaving = false
    /// Goes up with each call to the keychain: only the answer of the last one counts.
    private var step = 0
    private var hears: [AnyCancellable] = []

    init(store: any PhoneSignInStore, defaults: UserDefaults, changed: @escaping @MainActor () -> Void = {}) {
        (self.store, self.defaults, self.changed) = (store, defaults, changed)
    }

    /// The one answer to "is it on".
    var isOn: Bool { record.map { $0.key == key } ?? false }
    func mayAnswer(_ node: String) -> Bool { isOn && record?.node == node }
    var isToGo: Bool { defaults.bool(forKey: Self.toGoSetting) }

    // MARK: the start, and what it hears

    /// Of the running app, once, and only in a build with the frames.
    func startLive(server: DchSessionServer = .shared) {
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ hear: @escaping @MainActor @Sendable () -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { hear() } }
            hears.append(AnyCancellable { center.removeObserver(token) })
        }
        for (name, event) in ScreenGate.notifications where event == .unlock {
            on(DistributedNotificationCenter.default(), name) { [weak self] in self?.unlocked() }
        }
        on(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { [weak self] in self?.woke() }
        hears.append(server.$tlsState.combineLatest(server.$makingKey).sink { [weak self] state, isMaking in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.macKey(is: Self.key(state, isMaking: isMaking, last: self.key))
            }
        })
        start()
    }

    func start() {
        defaults.removeObject(forKey: Self.oldSetting)
        look()
    }

    /// The hash as the server tells it. A listener that is down for a while changes no key, so the last one stays.
    nonisolated static func key(_ state: DchTLSState, isMaking: Bool, last: String?) -> String? {
        if isMaking { return nil }
        return switch state {
        case .ready(let hash, _): hash.text
        case .replaced, .unavailable: nil
        case .off, .starting, .noAddress, .portTaken, .notListening, .failed: last
        }
    }

    /// Without a key nothing counts; with another one the record is removed.
    func macKey(is new: String?) {
        guard new != key else { return }
        key = new
        offers.removeAll { $0.key != new }
        if isOfAnotherKey { off() } else { changed() }
    }
    private var isOfAnotherKey: Bool {
        guard let record, let key else { return false }
        return record.key != key
    }

    func unlocked() {
        if isToGo { triesAgain() } else if !isRead { look() }
    }
    func woke() {
        if isToGo { triesAgain() }
    }
    private func triesAgain() {
        guard !isSaving else { return }
        problem = nil
        clear()
    }

    private func look() {
        guard !isToGo else {
            isRead = true
            return clear()
        }
        run({ store throws(PhoneSignInProblem) -> PhoneSignInRecord? in
            guard let data = try store.read() else { return nil }
            return try PhoneSignInRecord.read(data)
        }) { [weak self] in self?.came($0) }
    }

    private func came(_ found: Result<PhoneSignInRecord?, PhoneSignInProblem>) {
        switch found {
        case .failure(let why):
            problem = why
            isRead = switch why {
            case .locked, .refused: false
            case .noGroup, .unreadable, .underTest: true
            }
        case .success(let found):
            (problem, isRead, record) = (nil, true, found)
            if let found {
                if left.contains(found.node) || isOfAnotherKey { return off() }
                offers.removeAll { $0.id == found.node }
            }
        }
        if isRead { left = [] }
        changed()
    }

    // MARK: the phone

    /// `confirmed` of the frame 0x36, from a device the owner check knows as the same person's. An empty key: it no longer confirms this Mac.
    func confirmed(_ key: String, from node: TailscaleNode) -> WebSignInConfirmed {
        let id = node.nodeID
        guard !id.isEmpty else { return .off }
        if key.isEmpty {
            takesBack(id)
            return canCountAgain ? .off : .none
        }
        guard let mac = self.key else { return .off }
        guard key == mac else {
            takesBack(id)
            return .otherKey
        }
        if mayAnswer(id) { return .on }
        let offer = Offer(id: id, name: OutsideText.shown(node.name, max: 64), key: key)
        // Said again it stays in its place: a row must not move away under the pointer.
        if let at = offers.firstIndex(where: { $0.id == id }) {
            guard offers[at] != offer else { return .offered }
            offers[at] = offer
        } else {
            offers = (offers + [offer]).suffix(Self.mostOffers)
        }
        changed()
        return .offered
    }

    /// A record that was not read, or not understood, may be by a later start, and who took its word back is kept in memory only. The iPhone says
    /// it once, so it gets `none` only when this is false, and tells its person to look here otherwise. The same for every device.
    private var canCountAgain: Bool { (!isRead || problem != nil) && !isToGo }

    /// The recorded device ends what the person allowed; any other one only its own offer.
    private func takesBack(_ id: String) {
        let had = offers.count
        offers.removeAll { $0.id == id }
        if record?.node == id { return off() }
        if !isRead { left.insert(id) }
        if offers.count != had { changed() }
    }

    // MARK: the person, in Settings

    /// The press for the device the person saw: an offer that is gone or another one by now does nothing. What a device before it had open
    /// ends at once. It is on when the keychain has the record, and a write that fails leaves it off.
    func turnOn(_ offer: Offer, date: Date = Date()) {
        guard offers.contains(offer), offer.key == key else { return }
        let new = PhoneSignInRecord(key: offer.key, node: offer.id, name: offer.name, date: date)
        nothingCounts()
        isSaving = true
        changed()
        run({ store throws(PhoneSignInProblem) -> Void in
            guard let data = try? JSONEncoder().encode(new) else { throw .unreadable }
            try store.write(data)
        }) { [weak self] in self?.wrote(new, offer, $0) }
    }

    private func wrote(_ new: PhoneSignInRecord, _ offer: Offer, _ done: Result<Void, PhoneSignInProblem>) {
        isSaving = false
        if case .failure(let why) = done {
            problem = why
            changed()
            return clear()
        }
        // The device or the key may have gone meanwhile.
        guard offers.contains(offer), key == new.key else { return off() }
        defaults.removeObject(forKey: Self.toGoSetting)
        record = new
        offers.removeAll { $0.id == new.node }
        changed()
    }

    /// At once in memory, whatever the keychain says.
    func off() {
        nothingCounts()
        isSaving = false
        changed()
        clear()
    }

    /// The note comes before the keychain is touched, so a crash in between leaves it off.
    private func nothingCounts() {
        (record, problem, isRead, left) = (nil, nil, true, [])
        defaults.set(true, forKey: Self.toGoSetting)
    }

    private func clear() {
        run({ store throws(PhoneSignInProblem) -> Void in try store.remove() }) { [weak self] done in
            guard let self else { return }
            switch done {
            case .success: defaults.removeObject(forKey: Self.toGoSetting)
            case .failure(let why): problem = why
            }
            changed()
        }
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable (any PhoneSignInStore) throws(PhoneSignInProblem) -> T,
                                  then: @escaping @MainActor @Sendable (Result<T, PhoneSignInProblem>) -> Void) {
        step += 1
        let (store, mine) = (store, step)
        queue.async { [weak self] in
            let done = Result { () throws(PhoneSignInProblem) in try work(store) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if self?.step == mine { then(done) } }
            }
        }
    }
}
