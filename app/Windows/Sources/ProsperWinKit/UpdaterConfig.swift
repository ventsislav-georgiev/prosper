// The Windows updater's fixed values and its start decision (#2595, W12b; docs/windows-app-design.md sections 5 and
// 8 "W12, release jobs"). The shell's Updater.swift (ProsperWin) loads WinSparkle.dll and hands it these; everything
// here is plain Foundation, so the Mac build compiles it and its rows run on both.
//
// - The feed is one of two assets of the latest GitHub Release (release.yml windows-publish writes both), never the
//   Mac's appcast.xml, so Mac Sparkle clients never see a Windows item: appcast-windows.xml (stable items only) for a
//   release, appcast-windows-beta.xml (betas and stables) for a pre-release (#2613), chosen by settings.json's
//   "allowBetaUpdates" (appcastURL(allowBeta:), #2614), whose default is the build's own channel (betaDefault).
// - The EdDSA public key is the Mac's SUPublicEDKey (scripts/Info.plist): windows-publish signs every installer with
//   the same Sparkle key, so WinSparkle refuses an unsigned or wrongly signed item.
// - sparkle:version in that feed is the dotted "MAJ.MIN.PAT.PRE" (scripts/windows_appcast.py build_version), so the
//   shell reports the same text as its build version (buildVersion) and the package version for display.
// - The text version is version.txt next to Prosper.exe, written by windows-core.yml when it stages the package; a
//   build without it (a development build) runs with the updater off.
import Foundation

public enum UpdaterConfig {
    /// The DLL, shipped next to Prosper.exe (windows-core.yml stages it, prosper.iss refuses to build without it).
    public static let dllName = "WinSparkle.dll"
    /// The stable Windows feed (release.yml windows-publish), the latest Release's asset: stable items only.
    public static let stableAppcastURL =
        "https://github.com/ventsislav-georgiev/prosper/releases/latest/download/appcast-windows.xml"
    /// The beta Windows feed, beside it: betas and stables, so a beta install is offered the next stable too.
    public static let betaAppcastURL =
        "https://github.com/ventsislav-georgiev/prosper/releases/latest/download/appcast-windows-beta.xml"

    /// #2614: the feed settings.json's "allowBetaUpdates" picks. WinSparkle 0.9.4 ignores sparkle:channel and offers
    /// the newest item of its feed, so the channel is the URL: true reads the beta feed, false the stable feed.
    public static func appcastURL(allowBeta: Bool) -> String {
        allowBeta ? betaAppcastURL : stableAppcastURL
    }

    /// #2613: a pre-release (any "-" suffix, release.yml's PRERELEASE rule and windows_appcast.py is_prerelease). A
    /// -ci.N build (the dry run's package, never published) is one too: on the stable feed it would only ever be
    /// offered the stable it was cut from, on the beta feed it gets the newest beta or stable.
    public static func isPrerelease(_ version: String) -> Bool {
        version.contains("-")
    }

    /// #2614: "allowBetaUpdates" when settings.json does not say: true for a pre-release in version.txt's bytes
    /// (`versionFile`), false for a release and for no usable version.txt (a development build, where the updater is
    /// off anyway).
    public static func betaDefault(versionFile: Data?) -> Bool {
        guard let versionFile, let version = version(from: versionFile) else { return false }
        return isPrerelease(version)
    }
    /// scripts/Info.plist SUPublicEDKey: the Sparkle Ed25519 public key, base64.
    public static let edPublicKey = "FDGYa9u6ip6f93IilJhHfof0DgQnggdXx5Ow/LhbBVs="
    /// The package version, one line, next to Prosper.exe.
    public static let versionFileName = "version.txt"
    /// A longer version.txt is not a version (and is not read further).
    public static let versionFileMaxBytes = 64
    /// WinSparkle's names for the app (its dialogs show them).
    public static let companyName = "Prosper"
    public static let appName = "Prosper"
    /// WinSparkle's settings (last check time, skipped version) under HKEY_CURRENT_USER; prosper.iss deletes the key
    /// at uninstall.
    public static let registryPath = #"Software\Prosper\WinSparkle"#
    /// The Mac's SUScheduledCheckInterval: one automatic check a day.
    public static let checkIntervalSeconds: Int32 = 86_400
    /// LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR (0x100) | LOAD_LIBRARY_SEARCH_SYSTEM32 (0x800): WinSparkle.dll is loaded by its
    /// full path, and what it needs is looked up only beside it and in System32 (never the current directory or PATH).
    public static let loadLibraryFlags: UInt32 = 0x0000_0900
    /// The environment variable that isolates a test run's data (main.swift dataFolder, QA q1578). Set, the updater
    /// stays off: WinSparkle would write its registry key and check the live feed, both outside that isolation.
    public static let testRunVariable = "PROSPER_DATA_ROOT"

    /// WinSparkle's C entry points the shell resolves (winsparkle.h). A DLL missing any one is not used.
    public enum Symbol {
        public static let initialize = "win_sparkle_init"
        public static let cleanup = "win_sparkle_cleanup"
        public static let setAppcastURL = "win_sparkle_set_appcast_url"
        public static let setEdDSAPublicKey = "win_sparkle_set_eddsa_public_key"
        public static let setAppDetails = "win_sparkle_set_app_details"
        public static let setAppBuildVersion = "win_sparkle_set_app_build_version"
        public static let setRegistryPath = "win_sparkle_set_registry_path"
        public static let setAutomaticCheck = "win_sparkle_set_automatic_check_for_updates"
        public static let setCheckInterval = "win_sparkle_set_update_check_interval"
        public static let setShutdownRequestCallback = "win_sparkle_set_shutdown_request_callback"
        public static let checkUpdateWithUI = "win_sparkle_check_update_with_ui"
        /// #2615: the check `--selftest-updater` runs (UpdaterSelfTest) and the callbacks it waits on.
        public static let checkUpdateWithoutUI = "win_sparkle_check_update_without_ui"
        public static let setDidFindUpdateCallback = "win_sparkle_set_did_find_update_callback"
        public static let setDidNotFindUpdateCallback = "win_sparkle_set_did_not_find_update_callback"
        public static let setErrorCallback = "win_sparkle_set_error_callback"
    }

    public static let symbols = [
        Symbol.initialize, Symbol.cleanup, Symbol.setAppcastURL, Symbol.setEdDSAPublicKey, Symbol.setAppDetails,
        Symbol.setAppBuildVersion, Symbol.setRegistryPath, Symbol.setAutomaticCheck, Symbol.setCheckInterval,
        Symbol.setShutdownRequestCallback, Symbol.checkUpdateWithUI, Symbol.checkUpdateWithoutUI,
        Symbol.setDidFindUpdateCallback, Symbol.setDidNotFindUpdateCallback, Symbol.setErrorCallback,
    ]

    /// What the shell does with the updater at launch.
    public enum Plan: Equatable, Sendable {
        /// Start WinSparkle with this display version and build version (buildVersion), both as text.
        case start(version: String, build: String)
        /// Leave it off, for this reason (logged).
        case off(String)
    }

    /// The launch decision: off in a test run (`testRunVariable` set and not empty), off without a usable
    /// version.txt, else start with its version and build version.
    public static func plan(environment: [String: String], versionFile: Data?) -> Plan {
        if let root = environment[testRunVariable], !root.isEmpty {
            return .off("\(testRunVariable) is set (a test run): no registry key, no live feed")
        }
        guard let versionFile else { return .off("no \(versionFileName) next to Prosper.exe (a development build)") }
        guard let version = version(from: versionFile) else {
            return .off("\(versionFileName) holds no usable version")
        }
        guard let build = buildVersion(version) else {
            return .off("\(versionFileName) holds \(version), which has no build version")
        }
        return .start(version: version, build: build)
    }

    /// The version in version.txt's bytes: UTF-8, an optional BOM and surrounding whitespace dropped, one line of
    /// X.Y.Z or X.Y.Z-<pre>. Nil for anything else, and for more than `versionFileMaxBytes` bytes.
    public static func version(from data: Data) -> String? {
        guard data.count <= versionFileMaxBytes, var text = String(data: data, encoding: .utf8) else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, buildVersion(text) != nil else { return nil }
        return text
    }

    /// scripts/windows_appcast.py build_version, the feed's sparkle:version and WinSparkle's build version:
    /// "MAJ.MIN.PAT.PRE", PRE 999 for a release, 0 for a CI package (-ci.N), else the pre-release's trailing number N
    /// (1...998), so ci < beta.1 < beta.2 < release < the next version's ci. MAJ has at most 4 digits, MIN and PAT at
    /// most 3, so every number is at most 9999. Not one integer: WinSparkle 0.9.4 compares digit runs with atoi, and the
    /// Mac's (MAJ*1e6 + MIN*1e3 + PAT)*1000 + PRE passes INT_MAX from 2.147.483 on, where every later version compared
    /// equal (QA q1612). Nil for anything the script refuses.
    public static func buildVersion(_ version: String) -> String? {
        let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = parts.first else { return nil }
        let numbers = core.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3 else { return nil }
        let limits = [4, 3, 3]
        var values: [Int] = []
        for (number, limit) in zip(numbers, limits) {
            guard !number.isEmpty, number.count <= limit, number.allSatisfy(isASCIIDigit),
                  let value = Int(number) else { return nil }
            values.append(value)
        }
        let base = values.map(String.init).joined(separator: ".")
        guard parts.count == 2 else { return base + ".999" }
        let pre = parts[1]
        guard !pre.isEmpty, pre.allSatisfy({ isASCIIDigit($0) || ($0.isASCII && $0.isLetter) || $0 == "." || $0 == "-" })
        else { return nil }
        if pre.hasPrefix("ci."), pre.count > 3, pre.dropFirst(3).allSatisfy(isASCIIDigit) { return base + ".0" }
        let tail = pre.reversed().prefix(while: isASCIIDigit)
        guard !tail.isEmpty, tail.count <= 3, let number = Int(String(tail.reversed())),
              (1...998).contains(number) else { return nil }
        return base + "." + String(number)
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }

    /// `<folder of exePath>\<name>`, for a Windows path to Prosper.exe. Nil when the path has no folder or no file name.
    public static func pathBeside(exePath: String, name: String) -> String? {
        guard let separator = exePath.lastIndex(where: { $0 == "\\" || $0 == "/" }),
              exePath.index(after: separator) != exePath.endIndex else { return nil }
        let folder = exePath[..<separator]
        guard !folder.isEmpty else { return nil }
        return folder + "\\" + name
    }

    /// The first `versionFileMaxBytes + 1` bytes of the file at `path` (one more than a version may have, so an
    /// over-long file is seen as such without reading all of it). Nil when it cannot be opened.
    public static func readVersionFile(atPath path: String) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: versionFileMaxBytes + 1) ?? Data()
    }
}

/// #2615 (QA q1615/q1617 n2): `Prosper.exe --selftest-updater <feed-url> <public-key>`, the one run of WinSparkle's
/// init, check and cleanup on the runner (windows-core.yml). The feed is a local one (http on the loopback only: never
/// the real feeds), whose item windows_appcast.py signs with a throwaway key; the key is that key's public half (never
/// the release key). The check reports `version`, the version of the feed's item, so nothing is newer and nothing is
/// offered. WinSparkle's settings go to `registryPath` under HKCU, never the real install's key; the step deletes it.
public enum UpdaterSelfTest {
    public static let argument = "--selftest-updater"
    /// The version the check reports and windows-core.yml's feed item carries (`--version`): an equal version.
    public static let version = "1.0.0"
    /// WinSparkle's names for the test (its dialogs would show them; none is shown).
    public static let appName = "Prosper Self-Test"
    /// HKCU\Software\ProsperSelfTest\WinSparkle: a key of its own, outside Software\Prosper (the real install's).
    public static let registryPath = #"Software\ProsperSelfTest\WinSparkle"#
    /// How long the check may take to call back (a local feed answers in milliseconds).
    public static let deadlineMilliseconds: UInt64 = 30_000
    /// stdout when it passed; windows-core.yml compares it.
    public static let okLine = "updater check ok: init, check, no update, no window, cleanup"

    /// What one of WinSparkle's check callbacks reported.
    public enum Outcome: String, Sendable {
        case noUpdate = "no update"
        case updateFound = "an update"
        case error = "an error"
    }

    /// Nil when the arguments are a loopback http feed with a path and a 32-byte base64 public key that is not the
    /// release key; else why not (nothing is loaded then).
    public static func argumentsProblem(feedURL: String, publicKey: String) -> String? {
        guard let url = URLComponents(string: feedURL), url.scheme == "http",
              let host = url.host, host == "127.0.0.1" || host == "localhost", url.port != nil,
              url.path.count > 1, url.user == nil, url.password == nil else {
            return "the feed \(feedURL) is not an http://127.0.0.1:<port>/<file> URL (a local feed only)"
        }
        guard Data(base64Encoded: publicKey)?.count == 32 else {
            return "the public key is not a 32-byte base64 Ed25519 public key"
        }
        if publicKey == UpdaterConfig.edPublicKey { return "the public key is the release key, not a throwaway one" }
        return nil
    }

    /// Nil when the check called back exactly once, with "no update", and no window of the process is visible; else
    /// what was wrong. No callback means the deadline passed.
    public static func verdict(outcomes: [Outcome], visibleWindows: Int) -> String? {
        if outcomes.isEmpty { return "the check did not call back within \(deadlineMilliseconds / 1_000) s" }
        if outcomes != [.noUpdate] {
            return "the check reported " + outcomes.map(\.rawValue).joined(separator: ", ") + ", expected no update"
        }
        if visibleWindows != 0 { return "\(visibleWindows) visible window(s) of Prosper.exe after the check" }
        return nil
    }
}

/// #2615: the outcomes WinSparkle's callbacks report, from its check thread; read by the waiting thread.
public final class UpdaterCheckRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [UpdaterSelfTest.Outcome] = []

    public init() {}

    public func add(_ outcome: UpdaterSelfTest.Outcome) {
        lock.lock()
        outcomes.append(outcome)
        lock.unlock()
    }

    public func snapshot() -> [UpdaterSelfTest.Outcome] {
        lock.lock()
        defer { lock.unlock() }
        return outcomes
    }
}
