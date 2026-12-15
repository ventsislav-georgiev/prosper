// The Windows updater (#2595, W12b; docs/windows-app-design.md sections 5 and 8 "W12, release jobs"): WinSparkle,
// a C DLL that reads a Sparkle appcast, loaded at run time from Prosper.exe's own folder (windows-core.yml fetches it
// from its GitHub release, pinned by sha256, and stages it there; prosper.iss ships it).
//
// - The feed, the EdDSA public key, the names and the version come from UpdaterConfig (ProsperWinKit). The key is set
//   before win_sparkle_init and a refused key leaves the updater off, so no item is ever accepted unsigned.
// - Automatic checks are on, once a day (the Mac's Sparkle settings), and set before init, so WinSparkle never shows
//   its first-run "check automatically?" prompt. "Check for updates" in the tray checks at once, with its UI.
// - When WinSparkle is about to run a downloaded installer it asks the app to quit (its shutdown-request callback, on
//   its own thread): the callback posts `shutdownRequestMessage` to the loop's window and the loop quits as the tray's
//   Quit does (the clipboard flush after loop.run included).
// - QA q1578: nothing of the updater is flushed at logoff. WinSparkle writes its own registry values (last check,
//   skipped version) when it checks; `stop` (win_sparkle_cleanup) runs after the loop ends and adds nothing to the
//   WM_ENDSESSION path.
// - QA q1575: `--selftest` loads the DLL from the exe's folder, resolves every entry point and has WinSparkle accept
//   the EdDSA key, without win_sparkle_init (no thread, no network, no registry write); the ok line ends "updater".
#if os(Windows)
import Foundation
import ProsperWinKit
import WinSDK

/// WinSparkle's entry points (winsparkle.h; x64 has one calling convention). wchar_t is UTF-16 on Windows.
struct WinSparkleAPI {
    typealias VoidCall = @convention(c) () -> Void
    typealias TextCall = @convention(c) (UnsafePointer<CChar>?) -> Void
    typealias TextCheck = @convention(c) (UnsafePointer<CChar>?) -> Int32
    typealias WideCall = @convention(c) (UnsafePointer<UInt16>?) -> Void
    typealias WideCall3 = @convention(c) (UnsafePointer<UInt16>?, UnsafePointer<UInt16>?, UnsafePointer<UInt16>?) -> Void
    typealias IntCall = @convention(c) (Int32) -> Void
    typealias CallbackCall = @convention(c) (VoidCall?) -> Void

    let initialize: VoidCall
    let cleanup: VoidCall
    let setAppcastURL: TextCall
    let setEdDSAPublicKey: TextCheck
    let setAppDetails: WideCall3
    let setAppBuildVersion: WideCall
    let setRegistryPath: TextCall
    let setAutomaticCheck: IntCall
    let setCheckInterval: IntCall
    let setShutdownRequestCallback: CallbackCall
    let checkUpdateWithUI: VoidCall
}

/// Why WinSparkle could not be used.
struct UpdaterProblem: Error {
    let message: String
}

final class Updater {
    /// Posted by WinSparkle's shutdown request to the loop's window; runShell quits the loop on it.
    static let shutdownRequestMessage: UINT = Win32.wmApp + 0x20
    /// The loop window's HWND bits, read by the shutdown-request callback (a C function: no context). Set by `start`
    /// before win_sparkle_init, cleared by `stop` after win_sparkle_cleanup.
    nonisolated(unsafe) static var shutdownWindow: Int = 0

    let path: String
    let api: WinSparkleAPI
    private let module: HMODULE
    private var started = false

    private init(path: String, module: HMODULE, api: WinSparkleAPI) {
        self.path = path
        self.module = module
        self.api = api
    }

    /// WinSparkle.dll from Prosper.exe's folder, by full path (UpdaterConfig.loadLibraryFlags), with every entry point
    /// resolved. A failure says which step failed; a DLL that lacks an entry point is unloaded.
    static func load() -> Result<Updater, UpdaterProblem> {
        guard let exe = Win32RunKey.exePath() else {
            return .failure(UpdaterProblem(message: "GetModuleFileNameW failed, error \(GetLastError())"))
        }
        guard let path = UpdaterConfig.pathBeside(exePath: exe, name: UpdaterConfig.dllName) else {
            return .failure(UpdaterProblem(message: "no folder in the exe path \(exe)"))
        }
        let loaded = path.withCString(encodedAs: UTF16.self) { LoadLibraryExW($0, nil, UpdaterConfig.loadLibraryFlags) }
        guard let module = loaded else {
            let error = GetLastError()
            return .failure(UpdaterProblem(message: "LoadLibraryExW(\(path)) failed, error \(error)"))
        }
        var missing: [String] = []
        func entry<T>(_ name: String, _ type: T.Type) -> T? {
            guard let address = GetProcAddress(module, name) else {
                missing.append(name)
                return nil
            }
            return unsafeBitCast(address, to: type)
        }
        typealias API = WinSparkleAPI
        let initialize = entry(UpdaterConfig.Symbol.initialize, API.VoidCall.self)
        let cleanup = entry(UpdaterConfig.Symbol.cleanup, API.VoidCall.self)
        let setAppcastURL = entry(UpdaterConfig.Symbol.setAppcastURL, API.TextCall.self)
        let setEdDSAPublicKey = entry(UpdaterConfig.Symbol.setEdDSAPublicKey, API.TextCheck.self)
        let setAppDetails = entry(UpdaterConfig.Symbol.setAppDetails, API.WideCall3.self)
        let setAppBuildVersion = entry(UpdaterConfig.Symbol.setAppBuildVersion, API.WideCall.self)
        let setRegistryPath = entry(UpdaterConfig.Symbol.setRegistryPath, API.TextCall.self)
        let setAutomaticCheck = entry(UpdaterConfig.Symbol.setAutomaticCheck, API.IntCall.self)
        let setCheckInterval = entry(UpdaterConfig.Symbol.setCheckInterval, API.IntCall.self)
        let setShutdownRequestCallback = entry(UpdaterConfig.Symbol.setShutdownRequestCallback, API.CallbackCall.self)
        let checkUpdateWithUI = entry(UpdaterConfig.Symbol.checkUpdateWithUI, API.VoidCall.self)
        guard missing.isEmpty, let initialize, let cleanup, let setAppcastURL, let setEdDSAPublicKey, let setAppDetails,
              let setAppBuildVersion, let setRegistryPath, let setAutomaticCheck, let setCheckInterval,
              let setShutdownRequestCallback, let checkUpdateWithUI else {
            _ = FreeLibrary(module)
            return .failure(UpdaterProblem(message: "\(path) lacks \(missing.joined(separator: ", "))"))
        }
        let api = WinSparkleAPI(initialize: initialize, cleanup: cleanup, setAppcastURL: setAppcastURL,
                                setEdDSAPublicKey: setEdDSAPublicKey, setAppDetails: setAppDetails,
                                setAppBuildVersion: setAppBuildVersion, setRegistryPath: setRegistryPath,
                                setAutomaticCheck: setAutomaticCheck, setCheckInterval: setCheckInterval,
                                setShutdownRequestCallback: setShutdownRequestCallback,
                                checkUpdateWithUI: checkUpdateWithUI)
        return .success(Updater(path: path, module: module, api: api))
    }

    /// True when WinSparkle accepted UpdaterConfig.edPublicKey (it returns 1 for a valid Ed25519 public key).
    func acceptsPublicKey() -> Bool {
        UpdaterConfig.edPublicKey.withCString { api.setEdDSAPublicKey($0) } == 1
    }

    /// Configures WinSparkle (feed, key, names, versions, registry key, daily automatic checks, the shutdown request
    /// posted to `window`) and starts it. Every setting comes before win_sparkle_init, as WinSparkle requires. Nil when
    /// it started, else why not (then nothing was started). #2614: the feed is settings.json's "allowBetaUpdates" read at
    /// launch (`allowBeta`).
    func start(version: String, build: String, allowBeta: Bool, window: HWND) -> String? {
        UpdaterConfig.appcastURL(allowBeta: allowBeta).withCString { api.setAppcastURL($0) }
        guard acceptsPublicKey() else { return "WinSparkle refused the EdDSA public key" }
        UpdaterConfig.companyName.withCString(encodedAs: UTF16.self) { company in
            UpdaterConfig.appName.withCString(encodedAs: UTF16.self) { app in
                version.withCString(encodedAs: UTF16.self) { api.setAppDetails(company, app, $0) }
            }
        }
        build.withCString(encodedAs: UTF16.self) { api.setAppBuildVersion($0) }
        UpdaterConfig.registryPath.withCString { api.setRegistryPath($0) }
        api.setAutomaticCheck(1)
        api.setCheckInterval(UpdaterConfig.checkIntervalSeconds)
        Updater.shutdownWindow = Int(bitPattern: window)
        api.setShutdownRequestCallback({ Updater.requestShutdown() })
        api.initialize()
        started = true
        return nil
    }

    /// The tray's "Check for updates": a check now, with WinSparkle's own window (it reports "no update" too).
    func checkWithUI() {
        if started { api.checkUpdateWithUI() }
    }

    /// After the loop ends: win_sparkle_cleanup (ends its thread and closes its windows). The DLL stays loaded until
    /// the process exits. Safe to call twice.
    func stop() {
        if started {
            api.cleanup()
            started = false
        }
        Updater.shutdownWindow = 0
    }

    /// Unloads a DLL that was never started (the self-test, a refused start).
    func unload() {
        if !started { _ = FreeLibrary(module) }
    }

    /// WinSparkle's shutdown request, on its thread: hand it to the loop's thread.
    static func requestShutdown() {
        let window = shutdownWindow
        guard window != 0 else { return }
        _ = PostMessageW(HWND(bitPattern: window), shutdownRequestMessage, 0, 0)
    }

    /// QA q1575, the self-test's updater part: WinSparkle.dll loads from Prosper.exe's folder with every entry point,
    /// and accepts the EdDSA public key; then it is unloaded. win_sparkle_init is never called. What version.txt would
    /// start is logged, not judged (the build folder has none). Nil when it passed, else what failed.
    static func selfTest(log: (String) -> Void) -> String? {
        switch load() {
        case .failure(let problem):
            return "updater: " + problem.message
        case .success(let updater):
            defer { updater.unload() }
            guard updater.acceptsPublicKey() else { return "updater: WinSparkle refused the EdDSA public key" }
            log("updater: \(updater.path) loaded, \(UpdaterConfig.symbols.count) entry points, the EdDSA key accepted")
            switch UpdaterConfig.plan(environment: [:], versionFile: versionFile()) {
            case .start(let version, let build): log("updater: version.txt gives \(version) (build \(build))")
            case .off(let reason): log("updater: would be off: \(reason)")
            }
            return nil
        }
    }

    /// version.txt next to Prosper.exe (its first bytes, UpdaterConfig.readVersionFile), nil when absent.
    static func versionFile() -> Data? {
        guard let exe = Win32RunKey.exePath(),
              let path = UpdaterConfig.pathBeside(exePath: exe, name: UpdaterConfig.versionFileName) else { return nil }
        return UpdaterConfig.readVersionFile(atPath: path)
    }
}
#endif
