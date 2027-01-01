import ProsperLauncher
import Foundation
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp

/// #341: every test file and dir lives under $TMPDIR/prosper-tests/, never the $TMPDIR root
/// (millions of entries on a dev Mac, 30-100 ms per create there, and leaks pile up).
/// #1508: FileManager.temporaryDirectory ignores a TMPDIR set in the environment on macOS, so an
/// absolute TMPDIR (the heavy runner sets one per shard) is honoured here; anything else falls back.
func tempRoot(environment: [String: String], fallback: URL) -> URL {
    guard let t = environment["TMPDIR"], t.hasPrefix("/") else { return fallback }
    return URL(fileURLWithPath: t, isDirectory: true)
}

let testTempRoot = tempRoot(environment: ProcessInfo.processInfo.environment, fallback: FileManager.default.temporaryDirectory)
    .appendingPathComponent("prosper-tests", isDirectory: true)

extension XCTestCase {
    /// A fresh, existing directory `prosper-tests/<label>-<8 hex>/`, removed at teardown.
    /// Short suffix keeps unix-socket paths under the 104-byte sun_path limit.
    func tempDir(_ label: String = #function) -> URL {
        let name = label.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let dir = testTempRoot.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// A throwaway in-memory `UserDefaults` (XCTestDefaults, the store `Preferences.defaults` is under
    /// XCTest): nothing reaches CFPreferences, ~/Library/Preferences or the disk, so there is no plist to
    /// clean up. #1057 item 4: it replaces the old absolute-path CoreFoundation suites; no row needs one.
    func scratchDefaults(_ prefix: String) -> UserDefaults {
        XCTestDefaults(suiteName: scratchDefaultsName(prefix))!
    }

    /// #1690: an absolute path, so a domain API XCTestDefaults does not override (register, setPersistentDomain,
    /// removePersistentDomain) writes `<name>.plist` under $TMPDIR, never ~/Library/Preferences. Its own
    /// subdirectory, never the $TMPDIR root (#339); nothing creates the file unless such a call is made.
    func scratchDefaultsName(_ prefix: String) -> String {
        testTempRoot.deletingLastPathComponent().appendingPathComponent("prosper-test-defaults", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)").path
    }
}

/// #528: on some CI runs `Preferences.defaults` stops taking writes mid-run (sets and removes no
/// longer read back, the last value before that point stays), and every later test that reads a
/// leaked value fails far from the cause. This probe runs before EVERY test in the bundle and fails
/// the first victim with the store's state, so one red run names the cause.
enum DefaultsProbe {
    /// No app key lives under `prosper.test.`; the probe removes it again after the read-back.
    static let key = "prosper.test.defaultsProbe"

    /// nil when a fresh value written to `defaults` syncs and reads back, and its removal reads back
    /// too (the CI reds lost both halves); else one line of evidence.
    static func failure(_ defaults: UserDefaults, path: String, previousTest: String? = nil) -> String? {
        let value = UUID().uuidString
        // Set and remove each post didChangeNotification: under LoRATrainer.swift:148, 2 syncScheduler runs per test (benign).
        defaults.set(value, forKey: key)
        let synced = defaults.synchronize()
        let back = defaults.string(forKey: key)
        let setHeld = synced && back == value
        if setHeld {
            defaults.removeObject(forKey: key)
            if defaults.object(forKey: key) == nil { return nil }
        }
        // A failed set keeps the probe until the diagnostics below have read the store.
        defer { if !setHeld { defaults.removeObject(forKey: key) } }
        // Failure path only from here: nothing below runs on a healthy store.
        let fm = FileManager.default
        func describe(_ p: String) -> String {
            guard let a = try? fm.attributesOfItem(atPath: p) else { return "missing" }
            let mode = String((a[.posixPermissions] as? NSNumber)?.intValue ?? -1, radix: 8)
            return "mode \(mode) owner \(a[.ownerAccountName] ?? "?") size \(a[.size] ?? "?")"
        }
        let dir = (path as NSString).deletingLastPathComponent
        let free = (try? fm.attributesOfFileSystem(forPath: dir))?[.systemFreeSize] ?? "?"
        let onDisk = (try? Data(contentsOf: URL(fileURLWithPath: path + ".plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let keys = (defaults.persistentDomain(forName: path) ?? [:]).keys.filter { $0 != key }.sorted()
        return "Preferences.defaults stopped taking writes (#528): "
            + (setHeld ? "the remove did not read back (the probe key is still set); " : "the set did not sync or read back; ")
            + "synchronize()=\(synced), "
            + "read back \(back.map { "\"\($0)\"" } ?? "nil") for \"\(value)\", "
            + "plist on disk has it: \(onDisk?[key] as? String == value); "
            + "suite \(path); dir \(describe(dir)); plist \(describe(path + ".plist")); free \(free) bytes; "
            + "pid \(getpid()); "
            + "previous test \(previousTest ?? "none"); \(keys.count) app keys held: "
            + keys.prefix(40).joined(separator: ",")
    }
}

/// Registered once at bundle load (below); probes `Preferences.defaults` before each test starts.
final class DefaultsProbeObserver: NSObject, XCTestObservation {
    nonisolated(unsafe) static let shared = DefaultsProbeObserver()
    /// The test the probe last ran before: a test reading its own name here proves the observer ran.
    private(set) var lastProbed: String?
    /// One report per run: a frozen store stays frozen, and ~1000 copies of the line bury the log.
    private(set) var reported = false

    func testCaseWillStart(_ testCase: XCTestCase) {
        check(testCase, Preferences.defaults, path: Preferences.scratchSuitePath, previousTest: lastProbed)
        lastProbed = testCase.name
        // #1512: ThemeStore.shared's first touch seeds ThemeRuntime.scale from the prefs; warm it before any row
        // sets a scale, so a pane that reaches the store mid-row (AgentTerminal.userColours) resets nothing.
        MainActor.assumeIsolated { _ = ThemeStore.shared }
    }

    func check(_ testCase: XCTestCase, _ defaults: UserDefaults, path: String, previousTest: String?) {
        guard !reported, let message = DefaultsProbe.failure(defaults, path: path, previousTest: previousTest) else { return }
        reported = true
        // An explicit location and no call stack: capturing one cost 11 s of symbolication on this bundle.
        let here = XCTSourceCodeContext(callStackAddresses: [], location: XCTSourceCodeLocation(filePath: #filePath, lineNumber: #line))
        testCase.record(XCTIssue(type: .assertionFailure, compactDescription: message + "; later tests are not probed",
                                 sourceCodeContext: here))
    }
}

// A SwiftPM test bundle has no Info.plist principal class, so the observer registers from a
// module initializer (SE-0492 `@section`/`@used`): it runs when xctest loads the bundle, on the
// main thread, before any test, under any --filter. `hasAttribute(section)` reads false on 6.4 even
// though the attribute compiles, hence the compiler gate (6.4 = local and CI). An older compiler
// leaves the observer unregistered and testObserverProbedBeforeThisTest fails.
#if compiler(>=6.4)
@used @section("__DATA,__mod_init_func")
private let registerDefaultsProbe: @convention(c) () -> Void = {
    MainActor.assumeIsolated { XCTestObservationCenter.shared.addTestObserver(DefaultsProbeObserver.shared) }
}
#endif

/// #528: the probe itself, driven on private suites under tempDir(), never on Preferences.defaults.
final class DefaultsProbeTests: XCTestCase {
    /// A store whose writes never land: the in-memory read-back the CI flake shows.
    private final class WriteDroppingDefaults: UserDefaults, @unchecked Sendable {
        override func set(_ value: Any?, forKey defaultName: String) {}
    }
    /// A store whose removes never land: the other half of the CI reds.
    private final class RemoveDroppingDefaults: UserDefaults, @unchecked Sendable {
        override func removeObject(forKey defaultName: String) {}
    }

    private func privateSuite() -> String {
        let path = tempDir().appendingPathComponent("suite").path
        addTeardownBlock { UserDefaults(suiteName: path)?.removePersistentDomain(forName: path) }
        return path
    }

    /// The observer probed before THIS test started, so it is registered bundle-wide, not per class.
    func testObserverProbedBeforeThisTest() {
        XCTAssertEqual(DefaultsProbeObserver.shared.lastProbed, name)
    }

    func testHealthyStorePassesAndTheProbeKeyIsRemoved() throws {
        let path = privateSuite()
        let d = try XCTUnwrap(UserDefaults(suiteName: path))
        XCTAssertNil(DefaultsProbe.failure(d, path: path))
        XCTAssertNil(d.object(forKey: DefaultsProbe.key))
        XCTAssertNil(d.persistentDomain(forName: path)?[DefaultsProbe.key])
    }

    /// A read-only suite dir: the write fails on disk (synchronize() is false) and the message names it.
    func testReadOnlySuiteDirFiresWithTheStoreState() throws {
        let path = privateSuite()
        let dir = (path as NSString).deletingLastPathComponent
        let d = try XCTUnwrap(UserDefaults(suiteName: path))
        d.set("leaked", forKey: "userName")
        XCTAssertTrue(d.synchronize())
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir) }
        let message = try XCTUnwrap(DefaultsProbe.failure(d, path: path, previousTest: "-[X testBefore]"))
        for part in ["synchronize()=false", "suite \(path);", "dir mode 555 owner \(NSUserName())", "plist mode ",
                     "free ", "pid \(getpid());", "previous test -[X testBefore]", "1 app keys held: userName"] {
            XCTAssertTrue(message.contains(part), "missing \"\(part)\" in: \(message)")
        }
    }

    /// Writes that never read back fire even when synchronize() reports success.
    func testWritesThatDoNotReadBackFire() throws {
        let path = privateSuite()
        let d = try XCTUnwrap(WriteDroppingDefaults(suiteName: path))
        let message = try XCTUnwrap(DefaultsProbe.failure(d, path: path))
        XCTAssertTrue(message.contains("the set did not sync or read back; synchronize()=true, read back nil"), message)
    }

    /// A removes-only freeze fires too, and says which half failed.
    func testRemovesThatDoNotReadBackFire() throws {
        let path = privateSuite()
        let d = try XCTUnwrap(RemoveDroppingDefaults(suiteName: path))
        let message = try XCTUnwrap(DefaultsProbe.failure(d, path: path))
        XCTAssertTrue(message.contains("the remove did not read back"), message)
        XCTAssertTrue(message.contains("synchronize()=true, read back \""), message)
    }

    /// Catches the issues recorded on it (XCTExpectFailure works too, but costs ~4 s per use here).
    private final class IssueSpy: XCTestCase {
        var issues: [XCTIssue] = []
        override func record(_ issue: XCTIssue) { issues.append(issue) }
    }

    /// The observer turns a probe failure into a failure of the test that is starting.
    /// A private observer: tripping the shared one would silence the real probe for the run.
    func testObserverFailsTheStartingTest() throws {
        let path = privateSuite()
        let d = try XCTUnwrap(WriteDroppingDefaults(suiteName: path))
        let spy = IssueSpy()
        DefaultsProbeObserver().check(spy, d, path: path, previousTest: nil)
        XCTAssertEqual(spy.issues.count, 1)
        XCTAssertEqual(spy.issues.first?.type, .assertionFailure)
        XCTAssertTrue(spy.issues.first?.compactDescription.contains("stopped taking writes") == true)
        XCTAssertTrue(spy.issues.first?.compactDescription.contains(path) == true)
    }

    /// Once per run: after the first report, a still-frozen store fails no further test.
    func testObserverReportsOnlyTheFirstFailure() throws {
        let path = privateSuite()
        let d = try XCTUnwrap(WriteDroppingDefaults(suiteName: path))
        let observer = DefaultsProbeObserver(), first = IssueSpy(), second = IssueSpy()
        observer.check(first, d, path: path, previousTest: nil)
        observer.check(second, d, path: path, previousTest: nil)
        XCTAssertEqual(first.issues.count, 1)
        XCTAssertEqual(second.issues.count, 0)
        XCTAssertTrue(observer.reported)
        XCTAssertFalse(DefaultsProbeObserver.shared.reported, "the real probe already fired this run")
    }
}

/// #305: under XCTest the app's one store is a per-process scratch suite, never the real
/// `com.apple.dt.xctest.tool` domain that `.standard` resolves to here.
final class PreferencesScratchStoreTests: XCTestCase {
    func testPreferencesStoreIsAPerProcessScratchSuite() {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard)
        XCTAssertTrue(Preferences.scratchSuitePath.hasSuffix("prosper-xctest-defaults-\(getpid())"))
        // #339: never the $TMPDIR root, where each synchronous plist rewrite scales with its size.
        XCTAssertNotEqual(URL(fileURLWithPath: Preferences.scratchSuitePath).deletingLastPathComponent().standardizedFileURL,
                          FileManager.default.temporaryDirectory.standardizedFileURL)
        // #381: test dirs live in a prosper-tests subdirectory, never the $TMPDIR root itself.
        XCTAssertNotEqual(testTempRoot.standardizedFileURL, FileManager.default.temporaryDirectory.standardizedFileURL,
                          "testTempRoot must not be the $TMPDIR root")
        XCTAssertEqual(testTempRoot.lastPathComponent, "prosper-tests")
        let key = "prosper.scratchProbe.\(UUID().uuidString)"
        Preferences.defaults.set(true, forKey: key)
        defer { Preferences.defaults.removeObject(forKey: key) }
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
    }

    /// #1690: the scratchDefaults suite name is absolute and under the prosper-test-defaults subdir, not the root.
    func testScratchDefaultsNameIsAnAbsolutePathUnderItsOwnSubdir() {
        let url = URL(fileURLWithPath: scratchDefaultsName("x"))
        XCTAssertTrue(scratchDefaultsName("x").hasPrefix("/"))
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "prosper-test-defaults")
        XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
                       testTempRoot.deletingLastPathComponent().standardizedFileURL)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("x-"))
        XCTAssertNotEqual(scratchDefaultsName("x"), scratchDefaultsName("x"))
    }

    /// #381 leak detector: a direct child of testTempRoot older than 10 minutes is a leftover
    /// from a previous run (a dropped tempDir teardown or an unwaited async writer). 10 minutes
    /// is above any single suite's length (about 2 minutes), so a concurrent or in-flight run's
    /// live dirs are ignored, and below the gap between QA runs. A bundle-end observer is not
    /// possible in a SwiftPM test target without a principal class, so this row is the stand-in.
    /// It deletes nothing: it reports, the operator cleans (OQ-30). No root = pass.
    func testTempRootHoldsNoStaleEntries() throws {
        let staleAfter: TimeInterval = 10 * 60
        let fm = FileManager.default
        guard fm.fileExists(atPath: testTempRoot.path) else { return }
        let children = try fm.contentsOfDirectory(at: testTempRoot, includingPropertiesForKeys: [.contentModificationDateKey])
        let stale = children.filter {
            let mtime = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return Date().timeIntervalSince(mtime) > staleAfter
        }.map(\.lastPathComponent).sorted()
        XCTAssertEqual(stale, [], "stale entries under \(testTempRoot.path) (leaked by an earlier run)")
    }

    private final class Observed: NSObject, @unchecked Sendable {
        var kvo: [Any?] = [], notes = 0
        override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                   change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
            kvo.append(change?[.newKey])
        }
    }

    /// #535 (was #342 M1's plist check): the store keeps its values out of CFPreferences, whose
    /// in-process cache froze the old path suite on CI (a remove that never read back). It is still
    /// the store named `scratchSuitePath`, and it still acts like UserDefaults for its users:
    /// plist-typed values, KVO for @AppStorage, didChangeNotification for LoRATrainer.
    func testPreferencesStoreBypassesCFPreferences() throws {
        // No dots in the key: KVO reads a dotted key as a key path.
        let d = Preferences.defaults, key = "prosperBypassProbe\(UUID().uuidString)", seen = Observed()
        d.addObserver(seen, forKeyPath: key, options: [.new], context: nil)
        let token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: d,
                                                           queue: nil) { _ in seen.notes += 1 }
        defer {
            d.removeObject(forKey: key)
            d.removeObserver(seen, forKeyPath: key)
            NotificationCenter.default.removeObserver(token)
        }
        d.set(7, forKey: key)
        XCTAssertTrue(d.synchronize())
        XCTAssertEqual(d.object(forKey: key) as? Double, 7, "an Int reads back as a number")
        XCTAssertEqual(d.string(forKey: key), "7")
        XCTAssertEqual(d.persistentDomain(forName: Preferences.scratchSuitePath)?[key] as? Int, 7)
        XCTAssertEqual(d.dictionaryRepresentation()[key] as? Int, 7, "what SyncCoordinator reads")
        XCTAssertNil(UserDefaults(suiteName: Preferences.scratchSuitePath)?.object(forKey: key),
                     "the value must never reach CFPreferences")
        d.removeObject(forKey: key)
        XCTAssertNil(d.object(forKey: key), "the remove reads back")
        XCTAssertNil(d.persistentDomain(forName: Preferences.scratchSuitePath)?[key])
        XCTAssertEqual(seen.kvo.count, 2, "KVO on the set and the remove")
        XCTAssertEqual((seen.kvo.first ?? nil) as? Int, 7)
        XCTAssertEqual(seen.notes, 2, "didChangeNotification on the set and the remove")
        let list = NSMutableArray(array: ["a"])
        d.set(list, forKey: key)
        list.add("b")
        XCTAssertEqual(d.stringArray(forKey: key), ["a"], "a property-list copy, as the real store keeps")
    }

    /// QA 505 INFO-3: XCTestDefaults overrides only the key and dictionary paths; the domain
    /// APIs (register(defaults:), persistent/volatile domains, suites) fall through to CFPreferences
    /// and would reach the real store under test. No ProsperApp source calls one, Preferences.swift
    /// included. Exact-line allowlist, comment lines skipped.
    func testNoSourceCallsADefaultsDomainAPI() throws {
        let allowed = [
            // e2e-only throwaway suite (PROSPER_HOME set), cleared before use; never Preferences.defaults.
            "SnippetServices.swift: suite.removePersistentDomain(forName: suiteName)",
        ]
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        // #2557: the ProsperCore package's sources too (Core/Sources).
        let files = try ["Sources/ProsperApp", "Sources/ProsperEngineKernel", "Sources/ProsperDCH", "Sources/ProsperShortcuts", "Sources/ProsperTerminal", "Sources/ProsperLauncher", "Sources/ProsperAgentPool", "Sources/ProsperClipboard", "Sources/ProsperSnippets", "Sources/ProsperControl", "Sources/ProsperExtensions", "Sources/ProsperLedger", "Core/Sources/ProsperCore"].flatMap { dir in
            try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(dir), includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }
        }
        XCTAssertTrue(files.contains { $0.lastPathComponent == "CommandRouterCore.swift" }, "the scan reads the core package")
        XCTAssertTrue(files.contains { $0.lastPathComponent == "AppDefaults.swift" }, "#2643: the scan reads the engine target")
        XCTAssertTrue(files.contains { $0.lastPathComponent == "ExtensionFSWatch.swift" }, "#2729: the scan reads the moved FS watcher")
        XCTAssertTrue(files.contains { $0.lastPathComponent == "LedgerWatch.swift" }, "#2729: the scan reads ProsperLedger (the live watcher)")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperDCH/") && $0.lastPathComponent == "DchCommand.swift" },
                      "#2690: the scan reads ProsperDCH")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperShortcuts/") && $0.lastPathComponent == "KeyCombo.swift" },
                      "#2694: the scan reads ProsperShortcuts")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperTerminal/") && $0.lastPathComponent == "PtyChild.swift" },
                      "#2682: the scan reads ProsperTerminal")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperLauncher/") && $0.lastPathComponent == "Quickdirs.swift" },
                      "#2686: the scan reads ProsperLauncher")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperAgentPool/") && $0.lastPathComponent == "AgentPoolCore.swift" },
                      "#2644: the scan reads ProsperAgentPool")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperClipboard/") && $0.lastPathComponent == "ClipboardServices.swift" },
                      "#2701: the scan reads ProsperClipboard")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperSnippets/") && $0.lastPathComponent == "SnippetServices.swift" },
                      "#2702: the scan reads ProsperSnippets")
        let rule = /\.\s*(register\s*\(\s*defaults\s*:|setPersistentDomain\b|removePersistentDomain\b|setVolatileDomain\b|removeVolatileDomain\b|addSuite\b|removeSuite\b)/.wordBoundaryKind(.simple)
        var hits: [String] = []
        for url in files where url.pathExtension == "swift" {
            for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
                let text = line.trimmingCharacters(in: .whitespaces)
                if !text.hasPrefix("//"), text.contains(rule) { hits.append("\(url.lastPathComponent): \(text)") }
            }
        }
        XCTAssertEqual(hits.sorted(), allowed, "a source calls a UserDefaults domain API XCTestDefaults does not override")
    }

    /// #342 (#305 M4): no ProsperApp source other than Preferences.swift opens its own defaults
    /// store, so every settings reader (CompletionStats, AnalyticsStore, ...) goes through
    /// `Preferences.defaults` and inherits the XCTest scratch suite. Exact-line allowlist.
    func testOnlyPreferencesOpensAnAppDefaultsStore() throws {
        let allowed: [String: String] = [
            // Migrates the legacy bundle-id domain into the real one; runs only in a bundled launch.
            "DefaultsMigration.swift: let defaults = UserDefaults.standard": "legacy-domain migration",
            // Reads the system hotkey domain, never writes.
            "SpotlightShortcutConflict.swift: guard let keys = UserDefaults(suiteName: \"com.apple.symbolichotkeys\")?": "system-domain read",
            // Reads Safari's domain for search-engine import, never writes.
            "BrowserSearchImporter.swift: let suite = UserDefaults(suiteName: \"com.apple.Safari\")": "system-domain read",
            // e2e-only throwaway suite (PROSPER_HOME set); otherwise Preferences.defaults.
            "SnippetServices.swift: if E2EConfig.isolated, let suite = UserDefaults(suiteName: suiteName) {": "e2e isolation suite",
            // #344: menu-bar item spacing is a system-wide (AnyApplication) setting the user opts into.
            "MenuBarSpacing.swift: CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,": "global menu-bar spacing read",
            "MenuBarSpacing.swift: CFPreferencesSetValue(key as CFString, value as CFNumber, kCFPreferencesAnyApplication,": "global menu-bar spacing write",
            "MenuBarSpacing.swift: CFPreferencesSetValue(key as CFString, nil, kCFPreferencesAnyApplication,": "global menu-bar spacing reset",
            // #3338: two settings of macOS, one key each, only after the person allowed it; under XCTest nothing builds this layer.
            "ProtectionNoticeSystem.swift: value: { CFPreferencesCopyValue($0 as CFString, $1 as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) },": "protection notice read",
            "ProtectionNoticeSystem.swift: CFPreferencesCopyKeyList(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)": "protection notice: any keys at all",
            "ProtectionNoticeSystem.swift: set: { CFPreferencesSetValue($0 as CFString, $1 as CFData, $2 as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) }) }": "protection notice write",
        ]
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        // #2557: the ProsperCore package's sources too (Core/Sources): its stores take their defaults injected.
        let files = try ["Sources/ProsperApp", "Sources/ProsperEngineKernel", "Sources/ProsperDCH", "Sources/ProsperShortcuts", "Sources/ProsperTerminal", "Sources/ProsperLauncher", "Sources/ProsperAgentPool", "Sources/ProsperClipboard", "Sources/ProsperSnippets", "Sources/ProsperControl", "Sources/ProsperExtensions", "Sources/ProsperLedger", "Core/Sources/ProsperCore"].flatMap { dir in
            try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(dir), includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }
        }
        XCTAssertTrue(files.contains { $0.lastPathComponent == "FrecencyStore.swift" }, "the scan reads the core package")
        XCTAssertTrue(files.contains { $0.lastPathComponent == "AppDefaults.swift" }, "#2643: the scan reads the engine target")
        XCTAssertTrue(files.contains { $0.lastPathComponent == "ExtensionFSWatch.swift" }, "#2729: the scan reads the moved FS watcher")
        XCTAssertTrue(files.contains { $0.lastPathComponent == "LedgerWatch.swift" }, "#2729: the scan reads ProsperLedger (the live watcher)")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperDCH/") && $0.lastPathComponent == "DchCommand.swift" },
                      "#2690: the scan reads ProsperDCH")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperShortcuts/") && $0.lastPathComponent == "KeyCombo.swift" },
                      "#2694: the scan reads ProsperShortcuts")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperTerminal/") && $0.lastPathComponent == "PtyChild.swift" },
                      "#2682: the scan reads ProsperTerminal")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperLauncher/") && $0.lastPathComponent == "Quickdirs.swift" },
                      "#2686: the scan reads ProsperLauncher")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperAgentPool/") && $0.lastPathComponent == "AgentPoolCore.swift" },
                      "#2644: the scan reads ProsperAgentPool")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperClipboard/") && $0.lastPathComponent == "ClipboardServices.swift" },
                      "#2701: the scan reads ProsperClipboard")
        XCTAssertTrue(files.contains { $0.path.contains("/Sources/ProsperSnippets/") && $0.lastPathComponent == "SnippetServices.swift" },
                      "#2702: the scan reads ProsperSnippets")
        // #385 (QA #155): matched over the whole comment-stripped file, so a call wrapped across lines
        // (`UserDefaults` / `.standard`, `UserDefaults(` / `suiteName:`) still counts, reported at the
        // line the match starts on. Spellings: `UserDefaults.standard`, a typed `UserDefaults = .standard`,
        // `UserDefaults(` and `UserDefaults.init(`, CFPreferences{Set,Copy,Get}, and `@AppStorage` with
        // no `store:` or with `store: .standard`. A wrap can also start a fail-safe false hit on an
        // innocent line; accepted, the same cost-of-an-exact-scan stance as #383. No NSUserDefaults
        // rule: that name does not compile in Swift.
        let rule = /UserDefaults\s*(\.\s*standard\b|(\.\s*init\s*)?\(|=\s*\.standard\b)|CFPreferences(Set|Copy|Get)|@AppStorage\s*\((?![^)]*store:)|@AppStorage\s*\([^)]*store:\s*\.standard\b/.wordBoundaryKind(.simple)
        var hits: [String] = []
        for url in files where url.pathExtension == "swift" && url.lastPathComponent != "Preferences.swift" {
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let text = lines.map { $0.hasPrefix("//") ? "" : $0 }.joined(separator: "\n")
            var seen = Set<Int>()
            for match in text.matches(of: rule) {
                let i = text[..<match.range.lowerBound].filter { $0 == "\n" }.count
                if seen.insert(i).inserted { hits.append("\(url.lastPathComponent): \(lines[i])") }
            }
        }
        XCTAssertEqual(hits.filter { allowed[$0] == nil }, [], "a source outside Preferences.swift opens its own UserDefaults store")
        // #385 (QA #153): a stale key (renamed file, edited or re-indented line) or a duplicated line fails by name.
        for key in allowed.keys.sorted() {
            let n = hits.filter { $0 == key }.count
            XCTAssertEqual(n, 1, "allowlist key matched \(n) times, want exactly once: \(key)")
        }
    }
}
