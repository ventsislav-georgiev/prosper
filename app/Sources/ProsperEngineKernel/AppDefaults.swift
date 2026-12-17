import Foundation

// #2643 (docs/prosper-as-library.md section 3 step 4): the app's one defaults store and its XCTest stand-in, moved here
// from Preferences.swift so EngineHost (ProsperEngineKernel) defaults to the same store without ProsperApp. Preferences.defaults
// and Preferences.scratchSuitePath return these.

/// #535: `Preferences.defaults` under XCTest. Its values live in this object, never in
/// CFPreferences. On CI the old absolute-path suite froze mid-run (#528 probe, 7 hits): a remove
/// reached the plist on disk, yet the removed value kept reading back for the rest of the run.
/// Observed: cfprefsd had not restarted, the disk and modes were fine, and no app code was seen
/// touching the store off main. Inferred, never proven: a stale copy in CFPreferences' own
/// in-process cache. Keeping values here sidesteps that whatever the cause. Reads never fall through to
/// CFPreferences either: a key not written here is nil, whatever the machine's global domain holds.
package final class XCTestDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private let name: String

    package override init?(suiteName: String?) {
        name = suiteName ?? ""
        super.init(suiteName: suiteName)
    }

    /// Every typed getter (bool, integer, string, url...), value(forKey:) and @AppStorage read
    /// comes through here.
    package override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }

    /// Every typed setter and @AppStorage write comes through here. The value is stored as a
    /// property-list copy, as CFPreferences stores it: a non-plist value traps like the real store,
    /// and a mutable value changed after the write does not change what reads back.
    package override func set(_ value: Any?, forKey key: String) {
        guard let value else { return removeObject(forKey: key) }
        let data = try! PropertyListSerialization.data(fromPropertyList: [key: value], format: .binary, options: 0)
        let copy = (try! PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any])[key]
        change(key) { values[key] = copy }
    }

    package override func removeObject(forKey key: String) {
        change(key) { values[key] = nil }
    }

    /// KVO (@AppStorage observes the store) and didChangeNotification (LoRATrainer.startScheduler),
    /// as the real store sends them.
    private func change(_ key: String, _ body: () -> Void) {
        willChangeValue(forKey: key)
        lock.withLock(body)
        didChangeValue(forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    package override func persistentDomain(forName domainName: String) -> [String: Any]? {
        domainName == name ? lock.withLock { values } : super.persistentDomain(forName: domainName)
    }

    package override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { values }
    }

    package override func synchronize() -> Bool { true }
}

/// The app's one UserDefaults store (Preferences.defaults returns it).
/// #2704: `@usableFromInline` (with `store`), not public: EngineHost's public init names `store` as its default.
@usableFromInline
package enum AppDefaults {
    /// Every ProsperApp `.standard` reader goes through it (as Preferences.defaults).
    /// Under XCTest it is an in-memory per-process store named `scratchSuitePath` instead of the
    /// real `com.apple.dt.xctest.tool` domain, so a test run never writes the user's real
    /// defaults, two concurrent `swift test` runs never share state, and no write goes through
    /// CFPreferences (#535, see `XCTestDefaults`).
    @usableFromInline
    package nonisolated(unsafe) static let store: UserDefaults = {
        guard NSClassFromString("XCTestCase") != nil else { return .standard }
        return XCTestDefaults(suiteName: scratchSuitePath)!
    }()

    /// The XCTest store's name (#535: no plist is written there any more). In the small
    /// `prosper-test-defaults` dir (no longer shared with the tests' `scratchDefaults`, which is in memory), not
    /// the $TMPDIR root: a path suite rewrites its plist synchronously on every `set` (temp
    /// file + rename beside it), on every keystroke via `AnalyticsStore.bumpUsage`. A create or
    /// rename in the root measured 30-100 ms on 2026-10-10 with ~2.1M entries there; QA #120's
    /// search-budget regression did not reproduce with this path reverted to the root on
    /// 2026-10-10, so that cost is not a confirmed cause. The subdirectory keeps the suite
    /// independent of the root's state either way (#339).
    package static let scratchSuitePath: String = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prosper-test-defaults", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("prosper-xctest-defaults-\(getpid())").path
    }()
}
