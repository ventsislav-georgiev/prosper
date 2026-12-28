import Dispatch
import Foundation
import LocalAuthentication
import os
import Security

/// #3152: one Always Allow. `name` is for the list in Settings only.
package struct AppKept: Codable, Sendable, Hashable {
    package let bundleID: String, team: String, name: String, since: Date
    package var who: AppWho { .made(bundleID: bundleID, team: team) }
}

/// Why the kept allowances do not count, or one could not be kept or taken back.
package enum AppKeptProblem: Error, Sendable, Equatable {
    /// A build without Prosper's Keychain group.
    case noGroup
    case locked
    case refused(OSStatus)
    case garbage
    /// Written by a newer Prosper.
    case newer
    /// It may still do what it was asked.
    case noAnswer
    /// "Take back all" did not reach the Keychain, so nothing in it counts until it does.
    case notTakenBack

    package var sentence: String {
        switch self {
        case .noGroup: "This build of Prosper has no place in the Keychain, so Always Allow is not there."
        case .locked: "The Keychain is locked, so what you always allow does not count now."
        case .refused(let status): "The Keychain refused (\(status)), so what you always allow does not count now."
        case .garbage: "Prosper cannot read its list of what you always allow, so it does not count. Take back all in Settings begins a new one."
        case .newer: "A newer Prosper wrote the list of what you always allow, so it does not count here. Update Prosper, or take back all in Settings to begin a new one."
        case .noAnswer: "The Keychain did not answer in time. Look at the list in Settings again."
        case .notTakenBack: "The Keychain still holds what you took back. It does not count until Prosper is started again: take it back once more."
        }
    }
}

/// Where the list lies. Both calls may block, so they come on a queue. Nothing is ever deleted.
package protocol AppKeptStore: Sendable {
    /// nil: there is nothing.
    func read() throws(AppKeptProblem) -> Data?
    /// `replacing`: there was something, and only then is it written over.
    func write(_ data: Data, replacing: Bool) throws(AppKeptProblem)
}

/// One item in the data protection Keychain, as AgentPoolKeychainSecrets: Prosper's group, this Mac only.
package struct AppKeptKeychain: AppKeptStore {
    package let service: String
    package init(service: String) { self.service = service }

    /// macOS is never to ask the person for a password here: it refuses instead.
    func query() -> [String: Any] {
        let quiet = LAContext()
        quiet.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "always-allowed",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: quiet,
        ]
    }

    func addition(_ data: Data) -> [String: Any] {
        query().merging([
            kSecAttrLabel as String: "Prosper: apps agents may always use",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]) { $1 }
    }

    static func problem(_ status: OSStatus) -> AppKeptProblem? {
        switch status {
        case errSecSuccess: nil
        case errSecMissingEntitlement: .noGroup
        case errSecInteractionNotAllowed: .locked
        default: .refused(status)
        }
    }

    package func read() throws(AppKeptProblem) -> Data? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query().merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        if let problem = Self.problem(status) { throw problem }
        guard let data = found as? Data else { throw .garbage }
        return data
    }

    package func write(_ data: Data, replacing: Bool) throws(AppKeptProblem) {
        let status = replacing ? SecItemUpdate(query() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            : SecItemAdd(addition(data) as CFDictionary, nil)
        if let problem = Self.problem(status) { throw problem }
    }
}

/// #3152: the list of Always Allow: read when it is first needed, written whole, one step after the other.
@MainActor final class AppKeptList {
    private struct File: Codable { var version = AppKeptList.version, apps: [AppKept] }
    private struct Version: Codable { let version: Int }
    nonisolated static let version = 1

    private let store: any AppKeptStore, limit: Duration
    private let queue = DispatchQueue(label: "eu.illegible.prosper.app-kept")
    private var known: [AppKept]?
    /// Goes up when a write begins and when it ends: what was read meanwhile is read again.
    private var writes = 0
    /// Taken back, whatever the Keychain says: a write can fail.
    private var takenBack: Set<AppWho> = [], allTakenBack = false

    init(store: any AppKeptStore, limit: Duration) { (self.store, self.limit) = (store, limit) }

    /// Read again the next time.
    func forget() { known = nil; writes += 1 }

    func load() async -> Result<[AppKept], AppKeptProblem> {
        for _ in 0..<3 {
            if allTakenBack { return .failure(.notTakenBack) }
            if let known { return .success(counting(known)) }
            let at = writes
            let read = await step { store throws(AppKeptProblem) in try Self.decode(store.read()) }
            guard at == writes else { continue }
            if case .success(let apps) = read { known = apps }
            return read.map(counting)
        }
        return .failure(.noAnswer)
    }

    private func counting(_ apps: [AppKept]) -> [AppKept] { apps.filter { !takenBack.contains($0.who) } }

    func add(_ app: AppKept) async -> AppKeptProblem? {
        if allTakenBack { return .notTakenBack }
        let wasTakenBack = takenBack.remove(app.who) != nil
        let problem = await change { $0.filter { $0.who != app.who } + [app] }
        // The Keychain may still hold the one that was taken back.
        if problem != nil, wasTakenBack { takenBack.insert(app.who) }
        return problem
    }

    /// Taken back from here on; nil: every one.
    func mark(_ who: AppWho?) {
        if let who { takenBack.insert(who) } else { allTakenBack = true }
    }

    func remove(_ who: AppWho?) async -> AppKeptProblem? {
        mark(who)
        guard let who else {
            let problem = await write(Self.clear)
            if problem == nil { allTakenBack = false }
            return problem
        }
        return await change { $0.filter { $0.who != who } }
    }

    /// Every one, whatever is there. An empty list allows nothing, so this alone writes over garbage and a newer list too.
    @Sendable private nonisolated static func clear(_ store: any AppKeptStore) throws(AppKeptProblem) {
        do throws(AppKeptProblem) {
            guard let data = try store.read(), try !decode(data).isEmpty else { return }
        } catch {
            guard error == .garbage || error == .newer else { throw error }
        }
        guard let new = try? JSONEncoder().encode(File(apps: [])) else { throw .garbage }
        try store.write(new, replacing: true)
    }

    /// Reads, changes and writes in one step. A list that cannot be read is not written over.
    private func change(_ change: @escaping @Sendable ([AppKept]) -> [AppKept]) async -> AppKeptProblem? {
        await write { store throws(AppKeptProblem) in
            let data = try store.read(), before = try Self.decode(data), after = change(before)
            guard after != before else { return }
            guard let new = try? JSONEncoder().encode(File(apps: after)) else { throw .garbage }
            try store.write(new, replacing: data != nil)
        }
    }

    private func write(_ work: @escaping @Sendable (any AppKeptStore) throws(AppKeptProblem) -> Void) async -> AppKeptProblem? {
        forget()
        let done = await step(work)
        forget()
        if case .failure(let problem) = done { return problem }
        return nil
    }

    private func step<T: Sendable>(_ work: @escaping @Sendable (any AppKeptStore) throws(AppKeptProblem) -> T) async -> Result<T, AppKeptProblem> {
        let (store, queue) = (store, queue)
        return await appWithin(limit) {
            await withCheckedContinuation { done in
                queue.async { done.resume(returning: Result { () throws(AppKeptProblem) in try work(store) }) }
            }
        } ?? .failure(.noAnswer)
    }

    nonisolated static func decode(_ data: Data?) throws(AppKeptProblem) -> [AppKept] {
        guard let data else { return [] }
        guard let version = try? JSONDecoder().decode(Version.self, from: data).version, version >= 1 else { throw .garbage }
        guard version == Self.version else { throw .newer }
        guard let file = try? JSONDecoder().decode(File.self, from: data),
              file.apps.allSatisfy({ !$0.bundleID.isEmpty && !$0.team.isEmpty }) else { throw .garbage }
        return file.apps
    }
}

/// The answer of `work`, or nil after `limit`; then its answer is dropped, whenever it comes.
func appWithin<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
    await withCheckedContinuation { (waiting: CheckedContinuation<T?, Never>) in
        let first = OSAllocatedUnfairLock<CheckedContinuation<T?, Never>?>(initialState: waiting)
        let take: @Sendable () -> CheckedContinuation<T?, Never>? = { first.withLock { waiting in defer { waiting = nil }; return waiting } }
        let clock = Task.detached {
            try? await Task.sleep(for: limit)
            take()?.resume(returning: nil)
        }
        Task.detached {
            let answer = await work()
            take()?.resume(returning: answer)   // before the clock is stopped, which would answer nil
            clock.cancel()
        }
    }
}
