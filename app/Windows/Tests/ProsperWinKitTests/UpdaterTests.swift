import Foundation
import ProsperWinKit
import XCTest

/// #2595 (W12b): the updater's values and launch decision (UpdaterConfig, plain Swift: these rows run on the Mac and
/// the runner), and, by reading their source, the Windows-only parts: Updater.swift, its wiring in main.swift and
/// Tray.swift, the self-test line windows-core.yml checks, the pinned WinSparkle fetch and the installer. The checkout
/// is CRLF on Windows, so lines are split with isNewline.
final class WindowsUpdaterTests: XCTestCase {
    private var bound: TestBound?
    override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }
    override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    /// The repository root (this file is app/Windows/Tests/ProsperWinKitTests/UpdaterTests.swift).
    private var root: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url = url.deletingLastPathComponent() }
        return url
    }

    private func text(_ parts: String...) throws -> String {
        var url = root
        for part in parts { url = url.appendingPathComponent(part) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The trimmed lines of a file under the repository root.
    private func lines(_ parts: String...) throws -> [String] {
        var url = root
        for part in parts { url = url.appendingPathComponent(part) }
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// scripts/Info.plist, the Mac app's Sparkle keys.
    private func macInfo() throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent("scripts").appendingPathComponent("Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    // MARK: - The values

    /// The key WinSparkle checks every item against is the one windows-publish verifies every signature against.
    func testThePublicKeyIsTheMacSUPublicEDKey() throws {
        let info = try macInfo()
        XCTAssertEqual(info["SUPublicEDKey"] as? String, UpdaterConfig.edPublicKey)
        XCTAssertEqual(Data(base64Encoded: UpdaterConfig.edPublicKey)?.count, 32, "not a 32-byte Ed25519 public key")
    }

    /// The feed is the Mac feed's sibling, appcast-windows.xml of the latest Release, the name release.yml publishes.
    func testTheAppcastIsTheWindowsFeedOfTheLatestRelease() throws {
        let mac = try XCTUnwrap(try macInfo()["SUFeedURL"] as? String)
        XCTAssertTrue(mac.hasSuffix("/releases/latest/download/appcast.xml"), mac)
        XCTAssertEqual(UpdaterConfig.appcastURL,
                       String(mac.dropLast("appcast.xml".count)) + "appcast-windows.xml")
        let release = try text(".github", "workflows", "release.yml")
        XCTAssertTrue(release.contains("/releases/latest/download/appcast-windows.xml"))
        XCTAssertTrue(release.contains("gh release upload \"${STABLE}\" dist-windows/appcast-windows.xml"))
    }

    /// The build number is windows_appcast.py's sparkle:version, on its own test vectors.
    func testTheBuildNumberIsTheAppcastWritersSparkleVersion() {
        XCTAssertEqual(UpdaterConfig.buildNumber("2.55.0-beta.1"), 2_055_000_001)
        XCTAssertEqual(UpdaterConfig.buildNumber("2.55.0-beta.2"), 2_055_000_002)
        XCTAssertEqual(UpdaterConfig.buildNumber("2.55.0"), 2_055_000_999)
        XCTAssertEqual(UpdaterConfig.buildNumber("2.54.0"), 2_054_000_999)
        XCTAssertEqual(UpdaterConfig.buildNumber("2.90.0-ci.1234"), 2_090_000_000)
        XCTAssertEqual(UpdaterConfig.buildNumber("2.90.0-beta.998"), 2_090_000_998)
        XCTAssertEqual(UpdaterConfig.buildNumber("2.90.0-rc.5"), 2_090_000_005)
        XCTAssertEqual(UpdaterConfig.buildNumber("9999.999.999"), 9_999_999_999_999)
        XCTAssertEqual(UpdaterConfig.buildNumber("0.0.1"), 1_999)
        XCTAssertEqual(UpdaterConfig.buildNumber("1.2.3-x-y.7"), 1_002_003_007)
    }

    /// What the script refuses has no build number (its list, shapes its pattern refuses, and non-ASCII digits).
    func testUnusableVersionsHaveNoBuildNumber() {
        for bad in ["v2.90.0", "2.90", "", "2.90.0-beta.999", "2.90.0-beta.0", "2.90.0-rc", "2.1000.0", "2.1.1000",
                    "2.90.0-beta.0001", "10000.0.0", "2.90.0-", "2.90.0-ci.", "2..0", "2.90.0.1", " 2.90.0",
                    "2.90.0-beta 1", "2.90.0-beta_1", "\u{0661}.2.3", "2.90.0-beta.\u{0661}", "2.90.0-\u{0661}.7"] {
            XCTAssertTrue(UpdaterConfig.buildNumber(bad) == nil, "\(bad) has a build number")
        }
    }

    // MARK: - The launch decision

    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testAPackagedVersionStartsTheUpdater() {
        XCTAssertEqual(UpdaterConfig.plan(environment: [:], versionFile: data("2.90.0-beta.1\n")),
                       .start(version: "2.90.0-beta.1", build: "2090000001"))
        XCTAssertEqual(UpdaterConfig.plan(environment: ["PATH": "C:\\Windows"], versionFile: data("\u{FEFF}2.90.0\r\n")),
                       .start(version: "2.90.0", build: "2090000999"))
    }

    /// A test run (PROSPER_DATA_ROOT set) never starts it, even with a good version; an empty value is not a test run.
    func testATestRunLeavesTheUpdaterOff() {
        let plan = UpdaterConfig.plan(environment: ["PROSPER_DATA_ROOT": "C:\\runner\\temp"], versionFile: data("2.90.0"))
        XCTAssertEqual(plan, .off("PROSPER_DATA_ROOT is set (a test run): no registry key, no live feed"))
        XCTAssertEqual(UpdaterConfig.plan(environment: ["PROSPER_DATA_ROOT": ""], versionFile: data("2.90.0")),
                       .start(version: "2.90.0", build: "2090000999"))
        XCTAssertEqual(UpdaterConfig.testRunVariable, "PROSPER_DATA_ROOT")
    }

    func testNoUsableVersionLeavesTheUpdaterOff() {
        XCTAssertEqual(UpdaterConfig.plan(environment: [:], versionFile: nil),
                       .off("no version.txt next to Prosper.exe (a development build)"))
        for bad in ["", "\n", "v2.90.0", "2.90.0-beta.0", "2.90.0\n2.91.0", "2.90.0 extra"] {
            XCTAssertEqual(UpdaterConfig.plan(environment: [:], versionFile: data(bad)),
                           .off("version.txt holds no usable version"), bad)
        }
        XCTAssertEqual(UpdaterConfig.plan(environment: [:], versionFile: Data([0xFF, 0xFE, 0x32])),
                       .off("version.txt holds no usable version"), "not UTF-8")
    }

    /// More than 64 bytes is not a version, even when it starts with one.
    func testAnOverlongVersionFileIsRefused() {
        let padded = "2.90.0" + String(repeating: " ", count: 64 - 6)
        XCTAssertEqual(UpdaterConfig.version(from: data(padded)), "2.90.0")
        XCTAssertTrue(UpdaterConfig.version(from: data(padded + " ")) == nil)
    }

    /// The reader stops one byte past the cap and says nil for a missing file.
    func testTheVersionFileIsReadUpToOnePastTheCap() throws {
        let dir = try tempFolder()
        let short = dir.appendingPathComponent("short.txt")
        try data("2.90.0\n").write(to: short)
        XCTAssertEqual(UpdaterConfig.readVersionFile(atPath: short.path), data("2.90.0\n"))
        let long = dir.appendingPathComponent("long.txt")
        try Data(repeating: 0x31, count: 4_096).write(to: long)
        XCTAssertEqual(UpdaterConfig.readVersionFile(atPath: long.path)?.count, UpdaterConfig.versionFileMaxBytes + 1)
        XCTAssertTrue(UpdaterConfig.readVersionFile(atPath: dir.appendingPathComponent("none.txt").path) == nil)
    }

    func testFilesBesideTheExe() {
        XCTAssertEqual(UpdaterConfig.pathBeside(exePath: #"C:\Users\example\AppData\Local\Programs\Prosper\Prosper.exe"#,
                                                name: "WinSparkle.dll"),
                       #"C:\Users\example\AppData\Local\Programs\Prosper\WinSparkle.dll"#)
        XCTAssertEqual(UpdaterConfig.pathBeside(exePath: #"C:\Prosper.exe"#, name: "version.txt"), #"C:\version.txt"#)
        XCTAssertTrue(UpdaterConfig.pathBeside(exePath: "Prosper.exe", name: "WinSparkle.dll") == nil)
        XCTAssertTrue(UpdaterConfig.pathBeside(exePath: #"C:\Programs\"#, name: "WinSparkle.dll") == nil)
        XCTAssertTrue(UpdaterConfig.pathBeside(exePath: #"\Prosper.exe"#, name: "WinSparkle.dll") == nil)
    }

    /// The DLL is looked for by full path, its dependencies only beside it and in System32; every entry point the shell
    /// uses is named once.
    func testTheLoadFlagsAndEntryPoints() {
        XCTAssertEqual(UpdaterConfig.loadLibraryFlags, 0x100 | 0x800)
        XCTAssertEqual(Set(UpdaterConfig.symbols).count, 11)
        XCTAssertTrue(UpdaterConfig.symbols.allSatisfy { $0.hasPrefix("win_sparkle_") })
        XCTAssertEqual(UpdaterConfig.checkIntervalSeconds, 86_400)
        XCTAssertEqual(UpdaterConfig.registryPath, #"Software\Prosper\WinSparkle"#)
    }

    // MARK: - The Windows-only code, by its source

    /// Every setting reaches WinSparkle before win_sparkle_init, and a refused key returns before any of them.
    func testTheUpdaterConfiguresEverythingBeforeInit() throws {
        let source = try lines("app", "Windows", "Sources", "ProsperWin", "Updater.swift")
        guard let start = source.firstIndex(of: "func start(version: String, build: String, window: HWND) -> String? {"),
              let end = source[start...].firstIndex(of: "return nil") else {
            return XCTFail("Updater.start not found")
        }
        let body = Array(source[(start + 1)..<end])
        XCTAssertEqual(body.first, "UpdaterConfig.appcastURL.withCString { api.setAppcastURL($0) }")
        XCTAssertEqual(body.dropFirst().first,
                       #"guard acceptsPublicKey() else { return "WinSparkle refused the EdDSA public key" }"#)
        let initialize = body.firstIndex(of: "api.initialize()")
        XCTAssertEqual(initialize, body.count - 2, "win_sparkle_init is not the last call: \(body)")
        for call in ["api.setAppDetails(", "api.setAppBuildVersion(", "api.setRegistryPath(", "api.setAutomaticCheck(1)",
                     "api.setCheckInterval(UpdaterConfig.checkIntervalSeconds)",
                     "Updater.shutdownWindow = Int(bitPattern: window)",
                     "api.setShutdownRequestCallback({ Updater.requestShutdown() })"] {
            let at = body.firstIndex { $0.contains(call) }
            XCTAssertTrue(at != nil && initialize != nil && at! < initialize!, "\(call) is not before win_sparkle_init")
        }
        XCTAssertEqual(source.filter { $0.contains("api.initialize()") }.count, 1)
        XCTAssertEqual(source.filter { $0.contains("== 1") },
                       ["UpdaterConfig.edPublicKey.withCString { api.setEdDSAPublicKey($0) } == 1"])
        XCTAssertTrue(source.contains("let loaded = path.withCString(encodedAs: UTF16.self) { LoadLibraryExW($0, nil, UpdaterConfig.loadLibraryFlags) }"))
    }

    /// QA q1575: the self-test runs the updater part and the ok line ends with "updater", the line windows-core.yml
    /// compares; the self-test never calls win_sparkle_init.
    func testTheSelfTestLoadsTheDLLAndItsWordEndsTheOkLine() throws {
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        let prefix = "static let okLine = \""
        let ok = main.filter { $0.hasPrefix(prefix) }
        XCTAssertEqual(ok.count, 1)
        let line = String(ok.first?.dropFirst(prefix.count).dropLast() ?? "")
        XCTAssertTrue(line.hasSuffix(", images, updater"), line)
        XCTAssertEqual(main.filter { $0.contains("Updater.selfTest(") },
                       [#"if let problem = Updater.selfTest(log: { Console.error("prosper: " + $0) }) { problems.append(problem) }"#])
        let workflow = try lines(".github", "workflows", "windows-core.yml")
        XCTAssertEqual(workflow.filter { $0.hasPrefix("if ($stdout -ne 'selftest ok:") },
                       ["if ($stdout -ne '\(line)') { throw \"Prosper.exe --selftest printed '$stdout'\" }"])

        let updater = try lines("app", "Windows", "Sources", "ProsperWin", "Updater.swift")
        guard let selfTest = updater.firstIndex(of: "static func selfTest(log: (String) -> Void) -> String? {"),
              let end = updater[selfTest...].firstIndex(of: "}") else {
            return XCTFail("Updater.selfTest not found")
        }
        let body = updater[selfTest..<end]
        XCTAssertTrue(body.contains("switch load() {"))
        XCTAssertTrue(body.contains("defer { updater.unload() }"))
        XCTAssertTrue(body.contains(#"guard updater.acceptsPublicKey() else { return "updater: WinSparkle refused the EdDSA public key" }"#))
        XCTAssertFalse(body.contains { $0.contains("updater.start(") || $0.contains("api.initialize") }, "the self-test starts WinSparkle")
    }

    /// The shell: the updater starts on the plan, its shutdown request quits the loop, the tray's item checks with UI,
    /// and win_sparkle_cleanup runs after the loop ends.
    func testTheShellWiresTheUpdaterAndTheTrayItem() throws {
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        for expected in [
            "let plan = UpdaterConfig.plan(environment: ProcessInfo.processInfo.environment, versionFile: Updater.versionFile())",
            "if let problem = updater.start(version: version, build: build, window: window) {",
            "let updater = startUpdater(window: loop.hwnd)",
            "loop.handlers[Updater.shutdownRequestMessage] = { _, _ in loop.quit(0) }",
            "extras.onCheckForUpdates = { updater.checkWithUI() }",
            "updater?.stop()",
        ] {
            XCTAssertEqual(main.filter { $0 == expected }.count, 1, expected)
        }
        let started = main.firstIndex(of: "let updater = startUpdater(window: loop.hwnd)")
        let tray = main.firstIndex { $0.hasPrefix("let tray = Tray.add(onQuit: { loop.quit(0) }, onEndSession: flush") }
        let run = main.lastIndex(of: "let code = loop.run()")
        let stop = main.firstIndex(of: "updater?.stop()")
        XCTAssertTrue(started != nil && tray != nil && started! < tray!, "the updater starts after the tray is added")
        XCTAssertTrue(run != nil && stop != nil && run! < stop!, "win_sparkle_cleanup runs before the loop ends")

        let traySource = try lines("app", "Windows", "Sources", "ProsperWin", "Tray.swift")
        XCTAssertEqual(traySource.filter { $0.contains("Tray.checkForUpdatesCommand") }, [
            "if command == Tray.checkForUpdatesCommand, let onCheckForUpdates = extras.onCheckForUpdates { onCheckForUpdates() }",
            #"if extras.onCheckForUpdates != nil { append(menu, "Check for updates", Tray.checkForUpdatesCommand) }"#,
        ])
        let commands = traySource.filter { $0.hasPrefix("static let") && $0.contains("Command: UINT = ") }
        XCTAssertEqual(commands.count, 6)
        XCTAssertEqual(Set(commands.compactMap { $0.split(separator: "=").last }).count, 6, "two tray commands share an id")
        // The item sits above "Quit Prosper".
        let item = traySource.firstIndex { $0.contains(#"append(menu, "Check for updates""#) }
        let quit = traySource.firstIndex { $0.contains(#"let appended = "Quit Prosper""#) }
        XCTAssertTrue(item != nil && quit != nil && item! < quit!)
    }

    /// QA q1578: nothing of the updater is flushed at logoff: the WM_ENDSESSION path (`flush`, the tray's
    /// onEndSession) holds no updater call.
    func testNothingOfTheUpdaterIsFlushedAtLogoff() throws {
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        let flush = main.filter { $0.hasPrefix("let flush: () -> Void = ") }
        XCTAssertEqual(flush, ["let flush: () -> Void = { MainActor.assumeIsolated { if let clipboard { clipboard.store.flush() } } }"])
        let tray = try lines("app", "Windows", "Sources", "ProsperWin", "Tray.swift")
        guard let endSession = tray.firstIndex(of: "if message == Win32.wmEndSession {"),
              let end = tray[endSession...].firstIndex(of: "return 0") else {
            return XCTFail("the WM_ENDSESSION branch not found")
        }
        XCTAssertEqual(Array(tray[(endSession + 1)..<end]), [
            "// wParam FALSE: the session end or the close was cancelled, keep running.",
            "if wParam != 0 {",
            "onEndSession()",
            "onQuit()",
            "}",
        ])
        XCTAssertFalse(tray.contains { $0.lowercased().contains("sparkle") }, "the tray calls WinSparkle itself")
    }

    /// The workflow fetches the pinned zip, fails on another sha256 (printing the one it computed), and puts the x64
    /// DLL next to Prosper.exe in the self-test folder and the package stage, with version.txt.
    func testTheWorkflowPinsAndStagesWinSparkle() throws {
        let workflow = try lines(".github", "workflows", "windows-core.yml")
        let pins = workflow.filter { $0.hasPrefix("WINSPARKLE_SHA256: ") }
        XCTAssertEqual(pins.count, 1)
        let pin = String(pins.first?.dropFirst("WINSPARKLE_SHA256: ".count) ?? "")
        XCTAssertTrue(pin.count == 64 && pin.allSatisfy { $0.isHexDigit && !$0.isUppercase },
                      "WINSPARKLE_SHA256 is not a lowercase sha256: \(pin)")
        XCTAssertTrue(workflow.contains("$url = \"https://github.com/vslavik/winsparkle/releases/download/v$env:WINSPARKLE_VERSION/$name\""))
        XCTAssertTrue(workflow.contains("$sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLowerInvariant()"))
        XCTAssertTrue(workflow.contains("if ($sha -ne $env:WINSPARKLE_SHA256) { throw \"$name has sha256 $sha, not the pinned WINSPARKLE_SHA256 '$env:WINSPARKLE_SHA256'\" }"))
        XCTAssertTrue(workflow.contains("if ($machine -ne 0x8664) { throw \"$($x64[0].FullName) is machine 0x$($machine.ToString('X4')), not x64 (0x8664)\" }"))
        let copies = workflow.filter {
            $0.hasPrefix("Copy-Item -LiteralPath (Join-Path (Join-Path $env:RUNNER_TEMP 'winsparkle-x64') 'WinSparkle.dll') -Destination ")
        }
        XCTAssertEqual(copies.map { $0.split(separator: " ").last.map(String.init) ?? "" }, ["$dist", "$stage"])
        let fetch = workflow.firstIndex(of: "- name: Fetch WinSparkle (pinned)")
        let build = workflow.firstIndex(of: "- name: Build Prosper")
        XCTAssertTrue(fetch != nil && build != nil && fetch! < build!, "WinSparkle is fetched after the build that needs it")
        XCTAssertEqual(workflow.filter { $0.contains("'version.txt'") },
                       ["[System.IO.File]::WriteAllText((Join-Path $stage 'version.txt'), \"$env:PROSPER_VERSION`n\", [System.Text.UTF8Encoding]::new($false))"])
    }

    /// The installer is not built without WinSparkle.dll and version.txt in the stage, and the uninstaller deletes
    /// WinSparkle's settings key (never created at install).
    func testTheInstallerShipsWinSparkleAndDeletesItsKey() throws {
        let iss = try lines("app", "Windows", "Installer", "prosper.iss")
        for name in [UpdaterConfig.dllName, UpdaterConfig.versionFileName] {
            let check = "#if !FileExists(AddBackslash(StageDir) + \"\(name)\")"
            guard let at = iss.firstIndex(of: check), at + 2 < iss.count else { return XCTFail("no check for \(name)") }
            XCTAssertTrue(iss[at + 1].hasPrefix("#error \(name) is not in StageDir"), iss[at + 1])
            XCTAssertEqual(iss[at + 2], "#endif")
        }
        let key = "Root: HKCU; Subkey: \"\(UpdaterConfig.registryPath)\"; Flags: dontcreatekey uninsdeletekey"
        let parent = #"Root: HKCU; Subkey: "Software\Prosper"; Flags: dontcreatekey uninsdeletekeyifempty"#
        let section = iss.firstIndex(of: "[Registry]")
        let keyAt = iss.firstIndex(of: key)
        let parentAt = iss.firstIndex(of: parent)
        XCTAssertTrue(section != nil && parentAt != nil && keyAt != nil && section! < parentAt! && parentAt! < keyAt!,
                      "the WinSparkle key entries are not in [Registry], parent first")
    }
}
