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

    /// The feeds are the Mac feed's siblings, appcast-windows.xml and appcast-windows-beta.xml of the latest Release,
    /// the names release.yml publishes there (a beta's feeds re-attached to the latest stable).
    func testTheAppcastsAreTheWindowsFeedsOfTheLatestRelease() throws {
        let mac = try XCTUnwrap(try macInfo()["SUFeedURL"] as? String)
        XCTAssertTrue(mac.hasSuffix("/releases/latest/download/appcast.xml"), mac)
        let folder = String(mac.dropLast("appcast.xml".count))
        XCTAssertEqual(UpdaterConfig.stableAppcastURL, folder + "appcast-windows.xml")
        XCTAssertEqual(UpdaterConfig.betaAppcastURL, folder + "appcast-windows-beta.xml")
        let release = try lines(".github", "workflows", "release.yml")
        XCTAssertTrue(release.contains { $0.contains("/releases/latest/download/appcast-windows.xml\"") })
        XCTAssertTrue(release.contains { $0.contains("/releases/latest/download/appcast-windows-beta.xml\"") })
        XCTAssertTrue(release.contains("FEEDS=(dist-windows/appcast-windows-beta.xml)"))
        XCTAssertTrue(release.contains(
            "if [[ -f dist-windows/appcast-windows.xml ]]; then FEEDS+=(dist-windows/appcast-windows.xml); fi"))
        XCTAssertTrue(release.contains(
            #"gh release upload "${STABLE}" "${FEEDS[@]}" --clobber -R "${GITHUB_REPOSITORY}""#))
    }

    /// #2613, #2614: WinSparkle ignores sparkle:channel, so the feed is the URL, picked by settings.json's
    /// "allowBetaUpdates": true reads the beta feed, false the stable-only feed.
    func testTheFeedIsChosenByAllowBetaUpdates() {
        XCTAssertEqual(UpdaterConfig.appcastURL(allowBeta: true), UpdaterConfig.betaAppcastURL)
        XCTAssertEqual(UpdaterConfig.appcastURL(allowBeta: false), UpdaterConfig.stableAppcastURL)
        XCTAssertTrue(UpdaterConfig.betaAppcastURL.hasSuffix("/appcast-windows-beta.xml"))
        XCTAssertTrue(UpdaterConfig.stableAppcastURL.hasSuffix("/appcast-windows.xml"))
    }

    /// #2614: "allowBetaUpdates"' default is the build's own channel: a release (version.txt without "-") defaults to
    /// false, any pre-release, -ci.N included, to true; no usable version.txt (a development build) to false.
    func testTheBetaDefaultIsTheBuildsOwnChannel() {
        let rows: [(String, Bool)] = [
            ("2.90.0", false), ("9999.999.999", false), ("0.0.1", false), ("2.90.0\r\n", false),
            ("2.90.0-beta.1", true), ("2.90.0-rc.2", true), ("2.90.0-ci.1234", true), ("2.90.0-beta.998\n", true),
        ]
        for (text, beta) in rows {
            let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(UpdaterConfig.isPrerelease(version), beta, version)
            XCTAssertEqual(UpdaterConfig.betaDefault(versionFile: Data(text.utf8)), beta, version)
            // Every row is a version the shell starts with (version.txt), so it reaches the choice.
            XCTAssertTrue(UpdaterConfig.version(from: Data(text.utf8)) == version, version)
        }
        XCTAssertFalse(UpdaterConfig.betaDefault(versionFile: nil), "no version.txt")
        XCTAssertFalse(UpdaterConfig.betaDefault(versionFile: Data("beta-".utf8)), "an unusable version.txt")
        XCTAssertFalse(UpdaterConfig.betaDefault(versionFile: Data(("2.90.0-beta.1" + String(repeating: " ", count: 64)).utf8)),
                       "an over-long version.txt")
        XCTAssertNotEqual(UpdaterConfig.stableAppcastURL, UpdaterConfig.betaAppcastURL)
    }

    /// The build version is windows_appcast.py's sparkle:version, on its own test vectors (windows_appcast_test.py
    /// BuildVersionTests.test_the_dotted_form).
    func testTheBuildVersionIsTheAppcastWritersSparkleVersion() {
        XCTAssertEqual(UpdaterConfig.buildVersion("2.55.0-beta.1"), "2.55.0.1")
        XCTAssertEqual(UpdaterConfig.buildVersion("2.55.0-beta.2"), "2.55.0.2")
        XCTAssertEqual(UpdaterConfig.buildVersion("2.55.0"), "2.55.0.999")
        XCTAssertEqual(UpdaterConfig.buildVersion("2.54.0"), "2.54.0.999")
        XCTAssertEqual(UpdaterConfig.buildVersion("2.90.0-ci.1234"), "2.90.0.0")
        XCTAssertEqual(UpdaterConfig.buildVersion("2.90.0-beta.998"), "2.90.0.998")
        XCTAssertEqual(UpdaterConfig.buildVersion("2.90.0-rc.5"), "2.90.0.5")
        XCTAssertEqual(UpdaterConfig.buildVersion("9999.999.999"), "9999.999.999.999")
        XCTAssertEqual(UpdaterConfig.buildVersion("0.0.1"), "0.0.1.999")
        XCTAssertEqual(UpdaterConfig.buildVersion("1.2.3-x-y.7"), "1.2.3.7")
        XCTAssertEqual(UpdaterConfig.buildVersion("02.090.000-beta.007"), "2.90.0.7")
    }

    /// What the script refuses has no build version (its list, shapes its pattern refuses, and non-ASCII digits).
    func testUnusableVersionsHaveNoBuildVersion() {
        for bad in ["v2.90.0", "2.90", "", "2.90.0-beta.999", "2.90.0-beta.0", "2.90.0-rc", "2.1000.0", "2.1.1000",
                    "2.90.0-beta.0001", "10000.0.0", "2.90.0-", "2.90.0-ci.", "2..0", "2.90.0.1", " 2.90.0",
                    "2.90.0-beta 1", "2.90.0-beta_1", "\u{0661}.2.3", "2.90.0-beta.\u{0661}", "2.90.0-\u{0661}.7"] {
            XCTAssertTrue(UpdaterConfig.buildVersion(bad) == nil, "\(bad) has a build version")
        }
    }

    // MARK: - WinSparkle's comparison (QA q1612)

    /// Every build version is four digit runs split by periods, each within Int32 (WinSparkle reads a run with atoi).
    func testEveryDigitRunOfTheBuildVersionFitsWinSparklesAtoi() {
        for version in ["9999.999.999", "9999.999.999-beta.998", "9999.999.999-ci.4294967296", "2.199.0", "2.147.483",
                        "0.0.0-ci.1"] {
            let runs = Self.split(UpdaterConfig.buildVersion(version) ?? "")
            XCTAssertEqual(runs.count, 7, version)
            for (offset, run) in runs.enumerated() {
                let first = run.first.map(Self.kind)
                if offset % 2 == 1 {
                    XCTAssertTrue(run == [UInt8(ascii: ".")], "\(version): run \(offset) is not a period")
                } else {
                    XCTAssertTrue(first == .number, "\(version): run \(offset) is not a number")
                    XCTAssertTrue(run.count <= 10 && (Int64(String(decoding: run, as: UTF8.self)) ?? .max) <= Int64(Int32.max),
                                  "\(version): run \(offset) is past Int32.max")
                }
            }
        }
    }

    /// The port, on the cases WinSparkle's own comments name, and the old single integer saturating past INT_MAX.
    func testThePortOfWinSparklesCompareVersions() {
        XCTAssertEqual(Self.split("1.20rc3").map { String(decoding: $0, as: UTF8.self) }, ["1", ".", "20", "rc", "3"])
        XCTAssertEqual(Self.split("1..2").map { String(decoding: $0, as: UTF8.self) }, ["1", ".", ".", "2"])
        XCTAssertGreaterThan(Self.compare("1.2.0", "1.2rc1"), 0)
        XCTAssertLessThan(Self.compare("1.2rc1", "1.2.0"), 0)
        XCTAssertGreaterThan(Self.compare("1.5", "1.5b3"), 0)
        XCTAssertGreaterThan(Self.compare("1.5.1", "1.5"), 0)
        XCTAssertLessThan(Self.compare("1.5", "1.5.1"), 0)
        XCTAssertEqual(Self.compare("1.10", "1.10"), 0)
        XCTAssertGreaterThan(Self.compare("1.10", "1.9"), 0)
        // QA q1612: (MAJ*1e6 + MIN*1e3 + PAT)*1000 + PRE for 2.199.0 and 2.200.0 both read as INT_MAX.
        XCTAssertEqual(Self.compare("2147483647", "2147483648"), 0)
        XCTAssertEqual(Self.compare("2199000999", "2200000999"), 0)
    }

    /// ci < beta.1 < beta.2 < release < the next version's ci, also past 2.147.483 where the integer saturated.
    func testWinSparkleOrdersCIBetaReleaseAndTheNextVersion() {
        let chains = [
            ["2.90.0-ci.1234", "2.90.0-beta.1", "2.90.0-beta.2", "2.90.0-rc.3", "2.90.0", "2.91.0-ci.1", "2.91.0"],
            ["2.147.483", "2.199.0-ci.9", "2.199.0-beta.1", "2.199.0-beta.998", "2.199.0", "2.199.1-ci.1", "2.200.0",
             "3.0.0-beta.1", "3.0.0", "10.0.0", "9999.999.999"],
            ["0.0.1", "0.1.0", "0.10.0", "1.0.0"],
        ]
        for chain in chains {
            for (older, newer) in zip(chain, chain.dropFirst()) {
                guard let a = UpdaterConfig.buildVersion(older), let b = UpdaterConfig.buildVersion(newer) else {
                    XCTFail("\(older) or \(newer) has no build version")
                    continue
                }
                XCTAssertLessThan(Self.compare(a, b), 0, "\(a) (\(older)) is not below \(b) (\(newer))")
                XCTAssertGreaterThan(Self.compare(b, a), 0, "\(b) (\(newer)) is not above \(a) (\(older))")
            }
        }
        XCTAssertEqual(Self.compare(UpdaterConfig.buildVersion("2.90.0-ci.1") ?? "", UpdaterConfig.buildVersion("2.90.0-ci.2") ?? "x"), 0)
    }

    /// A port of WinSparkle 0.9.4's version comparison (src/updatechecker.cpp: ClassifyChar, SplitVersionString,
    /// UpdateChecker::CompareVersions, itself after Sparkle's SUStandardVersionComparator), reconstructed from memory of
    /// that source, not copied; scripts/windows_appcast_test.py holds the same port. WinSparkle offers an item only when
    /// compare(the app's build version, the item's sparkle:version) < 0. It works on the bytes (std::string).
    private enum RunKind { case number, period, string }

    private static func kind(_ c: UInt8) -> RunKind {
        if c == UInt8(ascii: ".") { return .period }
        if c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9") { return .number }
        return .string
    }

    /// Runs of one kind; every period is a run of its own.
    private static func split(_ version: String) -> [[UInt8]] {
        let bytes = Array(version.utf8)
        guard let first = bytes.first else { return [] }
        var parts: [[UInt8]] = []
        var run = [first]
        var previous = kind(first)
        for c in bytes.dropFirst() {
            let current = kind(c)
            if current != previous || previous == .period {
                parts.append(run)
                run = [c]
            } else {
                run.append(c)
            }
            previous = current
        }
        parts.append(run)
        return parts
    }

    /// MSVC atoi on a run of ASCII digits: past INT_MAX it returns INT_MAX.
    private static func atoi(_ run: [UInt8]) -> Int64 {
        var value: Int64 = 0
        for c in run { value = min(value * 10 + Int64(c - UInt8(ascii: "0")), Int64(Int32.max)) }
        return value
    }

    /// <0, 0 or >0 as WinSparkle's CompareVersions(a, b).
    private static func compare(_ a: String, _ b: String) -> Int {
        let partsA = split(a), partsB = split(b)
        for (x, y) in zip(partsA, partsB) {
            guard let fx = x.first, let fy = y.first else { continue }
            let tx = kind(fx), ty = kind(fy)
            if tx == ty {
                if tx == .string, x != y { return x.lexicographicallyPrecedes(y) ? -1 : 1 }
                if tx == .number, atoi(x) != atoi(y) { return atoi(x) < atoi(y) ? -1 : 1 }
            } else if tx != .string && ty == .string {
                return 1   // 1.2.0 > 1.2rc1
            } else if tx == .string {
                return -1  // 1.2rc1 < 1.2.0
            } else {
                return tx == .number ? 1 : -1  // a number against a period
            }
        }
        if partsA.count == partsB.count { return 0 }
        let sign = partsA.count > partsB.count ? 1 : -1
        let longer = partsA.count > partsB.count ? partsA : partsB
        let missing = longer.dropFirst(min(partsA.count, partsB.count)).first?.first.map(kind)
        return missing == .string ? -sign : sign  // 1.5 > 1.5b3, 1.5.1 > 1.5
    }

    // MARK: - The launch decision

    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testAPackagedVersionStartsTheUpdater() {
        XCTAssertEqual(UpdaterConfig.plan(environment: [:], versionFile: data("2.90.0-beta.1\n")),
                       .start(version: "2.90.0-beta.1", build: "2.90.0.1"))
        XCTAssertEqual(UpdaterConfig.plan(environment: ["PATH": "C:\\Windows"], versionFile: data("\u{FEFF}2.90.0\r\n")),
                       .start(version: "2.90.0", build: "2.90.0.999"))
    }

    /// A test run (PROSPER_DATA_ROOT set) never starts it, even with a good version; an empty value is not a test run.
    func testATestRunLeavesTheUpdaterOff() {
        let plan = UpdaterConfig.plan(environment: ["PROSPER_DATA_ROOT": "C:\\runner\\temp"], versionFile: data("2.90.0"))
        XCTAssertEqual(plan, .off("PROSPER_DATA_ROOT is set (a test run): no registry key, no live feed"))
        XCTAssertEqual(UpdaterConfig.plan(environment: ["PROSPER_DATA_ROOT": ""], versionFile: data("2.90.0")),
                       .start(version: "2.90.0", build: "2.90.0.999"))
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
        XCTAssertEqual(Set(UpdaterConfig.symbols).count, 15)
        XCTAssertEqual(UpdaterConfig.symbols.count, 15)
        XCTAssertTrue(UpdaterConfig.symbols.allSatisfy { $0.hasPrefix("win_sparkle_") })
        XCTAssertEqual(UpdaterConfig.checkIntervalSeconds, 86_400)
        XCTAssertEqual(UpdaterConfig.registryPath, #"Software\Prosper\WinSparkle"#)
    }

    // MARK: - The Windows-only code, by its source

    /// Every setting reaches WinSparkle before win_sparkle_init, and a refused key returns before any of them.
    func testTheUpdaterConfiguresEverythingBeforeInit() throws {
        let source = try lines("app", "Windows", "Sources", "ProsperWin", "Updater.swift")
        guard let start = source.firstIndex(of:
                "func start(version: String, build: String, allowBeta: Bool, window: HWND) -> String? {"),
              let end = source[start...].firstIndex(of: "return nil") else {
            return XCTFail("Updater.start not found")
        }
        let body = Array(source[(start + 1)..<end])
        // #2614: the feed settings.json's "allowBetaUpdates" picks (the `allowBeta` start was given), not one fixed URL.
        XCTAssertEqual(body.first,
                       "UpdaterConfig.appcastURL(allowBeta: allowBeta).withCString { api.setAppcastURL($0) }")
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
        // #2615: the other init and key check are the self-test check's (testTheSelfTestCheckRunsInitCheckAndCleanup).
        XCTAssertEqual(source.filter { $0.contains("api.initialize()") }, ["api.initialize()", "api.initialize()"])
        XCTAssertEqual(source.filter { $0.contains("== 1") },
                       ["UpdaterConfig.edPublicKey.withCString { api.setEdDSAPublicKey($0) } == 1",
                        "guard publicKey.withCString({ api.setEdDSAPublicKey($0) }) == 1 else {"])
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
            "let plan = UpdaterConfig.plan(environment: ProcessInfo.processInfo.environment, versionFile: versionFile)",
            "if let problem = updater.start(version: version, build: build, allowBeta: allowBeta, window: window) {",
            Self.startUpdaterLine,
            "loop.handlers[Updater.shutdownRequestMessage] = { _, _ in loop.quit(0) }",
            "extras.onCheckForUpdates = { updater.checkWithUI() }",
            "updater?.stop()",
        ] {
            XCTAssertEqual(main.filter { $0 == expected }.count, 1, expected)
        }
        let started = main.firstIndex(of: Self.startUpdaterLine)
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

    static let startUpdaterLine =
        "let updater = startUpdater(window: loop.hwnd, versionFile: versionFile, allowBeta: settings.allowBetaUpdates)"

    /// #2614: version.txt is read once, before settings.json; its channel is "allowBetaUpdates"' default for the
    /// settings file (and for no data folder); a pre-release adds the key to an existing file between the first-launch
    /// write and the read; the updater starts after the read, on the read value and the same version.txt bytes.
    func testTheShellReadsTheBetaSettingBeforeTheUpdater() throws {
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        let rows = [
            "let versionFile = Updater.versionFile()",
            "let allowBetaDefault = UpdaterConfig.betaDefault(versionFile: versionFile)",
            "let settingsFile = MainActor.assumeIsolated { startSettings(folder: folder, allowBetaDefault: allowBetaDefault) }",
            "settingsFile?.settings ?? WindowsSettings(allowBetaUpdates: allowBetaDefault)",
            Self.startUpdaterLine,
        ]
        var previous = -1
        for row in rows {
            XCTAssertEqual(main.filter { $0 == row }.count, 1, row)
            let at = main.firstIndex(of: row) ?? -1
            XCTAssertTrue(at > previous, "\(row) is out of order")
            previous = at
        }
        XCTAssertEqual(main.filter { $0.contains("Updater.versionFile()") }, ["let versionFile = Updater.versionFile()"])
        XCTAssertEqual(main.filter { $0.contains("UpdaterConfig.appcastURL(") },
                       [#"Console.error("prosper: updater on: \(version) (build \(build)), \(UpdaterConfig.appcastURL(allowBeta: allowBeta))")"#])

        guard let start = main.firstIndex(of: "func startSettings(folder: DataFolder?, allowBetaDefault: Bool) -> WindowsSettingsFile? {"),
              let end = main[start...].firstIndex(of: "return file") else {
            return XCTFail("startSettings not found")
        }
        XCTAssertEqual(Array(main[(start + 1)..<end]).suffix(5), [
            "let file = WindowsSettingsFile(url: folder.settingsFile, allowBetaDefault: allowBetaDefault)",
            #"file.report = { Console.error("prosper: \($0)") }"#,
            "file.createIfMissing()",
            "file.keepBetaChannel()",
            "file.reloadIfChanged()",
        ])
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

    /// QA q1612: the installed self-test must log a dotted build version of this package's X.Y.Z, and the Windows feed
    /// is merged by windows_appcast.py (dotted sparkle:version), never by the Mac's integer merge_appcast.py.
    func testTheWorkflowsCheckAndMergeTheDottedBuildVersion() throws {
        let core = try lines(".github", "workflows", "windows-core.yml")
        XCTAssertEqual(core.filter { $0.hasPrefix("$build = [regex]::Match($stderr, ") },
                       [#"$build = [regex]::Match($stderr, [regex]::Escape($gives) + '(\d{1,4})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\)')"#])
        XCTAssertTrue(core.contains { $0.hasPrefix("if (-not $build.Success) { throw ") })
        XCTAssertTrue(core.contains { $0.hasPrefix("foreach ($i in 1..3) { if ([int]$build.Groups[$i].Value -ne [int]$core.Groups[$i].Value) { throw ") })

        let release = try lines(".github", "workflows", "release.yml")
        XCTAssertEqual(release.filter { $0.contains("scripts/merge_appcast.py") && !$0.hasPrefix("#") },
                       ["python3 scripts/merge_appcast.py canonical.xml dist/appcast.xml dist/appcast.xml"],
                       "merge_appcast.py merges a feed other than the Mac's")
        XCTAssertEqual(release.filter { $0.contains("\"${CANONICAL_ARGS[@]}\"") },
                       [#""${PUBKEY_ARGS[@]}" "${CANONICAL_ARGS[@]}""#])
        XCTAssertTrue(release.contains(
            #"--out dist-windows/appcast-windows.xml --beta-out dist-windows/appcast-windows-beta.xml \"#))
        XCTAssertTrue(release.contains("CANONICAL_ARGS+=(--canonical canonical-windows.xml)"))
        XCTAssertTrue(release.contains("CANONICAL_ARGS+=(--beta-canonical canonical-windows-beta.xml)"))
        let signed = release.firstIndex(of: "python3 -I -B scripts/windows_appcast.py \\")
        for fetch in ["/releases/latest/download/appcast-windows.xml\" canonical-windows.xml",
                      "/releases/latest/download/appcast-windows-beta.xml\" canonical-windows-beta.xml"] {
            guard let at = release.firstIndex(where: { $0.hasSuffix(fetch) }), at > 0, let signed else {
                XCTFail("\(fetch) not before the merge"); continue
            }
            XCTAssertLessThan(at, signed, "\(fetch) not before the merge")
            XCTAssertEqual(release[at - 1], "scripts/ci/fetch-feed.sh \\", "\(fetch) without the tries of fetch-feed.sh")
        }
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

    // MARK: - #2615: the self-test check (`--selftest-updater`)

    /// A throwaway 32-byte public key (not the release key).
    private static let throwawayKey = Data(repeating: 7, count: 32).base64EncodedString()

    /// Only a loopback http feed with a file path, and only a 32-byte base64 key that is not the release key.
    func testTheSelfTestCheckTakesOnlyALocalFeedAndAThrowawayKey() {
        let key = Self.throwawayKey
        for good in ["http://127.0.0.1:49152/appcast-windows.xml", "http://localhost:8080/feed.xml"] {
            XCTAssertTrue(UpdaterSelfTest.argumentsProblem(feedURL: good, publicKey: key) == nil, good)
        }
        for bad in [UpdaterConfig.stableAppcastURL, UpdaterConfig.betaAppcastURL, "https://127.0.0.1:49152/a.xml",
                    "file:///C:/feed/appcast.xml", "http://127.0.0.1/appcast.xml", "http://127.0.0.1:49152/",
                    "http://127.0.0.1:49152", "http://10.0.0.1:49152/a.xml", "http://example.com:80/a.xml",
                    "http://user:pw@127.0.0.1:49152/a.xml", "http://user@127.0.0.1:49152/a.xml",
                    "http://127.0.0.1.example.com:80/a.xml", ""] {
            XCTAssertEqual(UpdaterSelfTest.argumentsProblem(feedURL: bad, publicKey: key),
                           "the feed \(bad) is not an http://127.0.0.1:<port>/<file> URL (a local feed only)", bad)
        }
        let feed = "http://127.0.0.1:49152/appcast-windows.xml"
        for bad in ["", "not base64", Data(repeating: 7, count: 31).base64EncodedString(),
                    Data(repeating: 7, count: 33).base64EncodedString()] {
            XCTAssertEqual(UpdaterSelfTest.argumentsProblem(feedURL: feed, publicKey: bad),
                           "the public key is not a 32-byte base64 Ed25519 public key", bad)
        }
        XCTAssertEqual(UpdaterSelfTest.argumentsProblem(feedURL: feed, publicKey: UpdaterConfig.edPublicKey),
                       "the public key is the release key, not a throwaway one")
    }

    /// Passes only on exactly one "no update" callback and no visible window; no callback is the deadline.
    func testTheSelfTestCheckVerdict() {
        XCTAssertTrue(UpdaterSelfTest.verdict(outcomes: [.noUpdate], visibleWindows: 0) == nil)
        XCTAssertEqual(UpdaterSelfTest.verdict(outcomes: [], visibleWindows: 0),
                       "the check did not call back within 30 s")
        XCTAssertEqual(UpdaterSelfTest.verdict(outcomes: [.updateFound], visibleWindows: 0),
                       "the check reported an update, expected no update")
        XCTAssertEqual(UpdaterSelfTest.verdict(outcomes: [.error], visibleWindows: 0),
                       "the check reported an error, expected no update")
        XCTAssertEqual(UpdaterSelfTest.verdict(outcomes: [.noUpdate, .error], visibleWindows: 0),
                       "the check reported no update, an error, expected no update")
        XCTAssertEqual(UpdaterSelfTest.verdict(outcomes: [.noUpdate], visibleWindows: 1),
                       "1 visible window(s) of Prosper.exe after the check")
        XCTAssertEqual(UpdaterSelfTest.verdict(outcomes: [], visibleWindows: 2),
                       "the check did not call back within 30 s")
        XCTAssertEqual(UpdaterSelfTest.deadlineMilliseconds, 30_000)
    }

    /// The callbacks come from WinSparkle's thread: every one is kept, in order, and a snapshot is a copy.
    func testTheCheckRecordKeepsEveryCallback() {
        let record = UpdaterCheckRecord()
        XCTAssertEqual(record.snapshot(), [])
        record.add(.noUpdate)
        let first = record.snapshot()
        record.add(.error)
        XCTAssertEqual(first, [.noUpdate])
        XCTAssertEqual(record.snapshot(), [.noUpdate, .error])
        DispatchQueue.concurrentPerform(iterations: 200) { _ in record.add(.updateFound) }
        XCTAssertEqual(record.snapshot().count, 202)
        XCTAssertEqual(record.snapshot().filter { $0 == .updateFound }.count, 200)
    }

    /// The check reports the feed item's own version, so WinSparkle finds it not newer (its comparison gives 0) and
    /// offers nothing; its settings key is its own, outside the real install's Software\Prosper.
    func testTheSelfTestCheckIsNeverOfferedTheFeedsItem() {
        let build = UpdaterConfig.buildVersion(UpdaterSelfTest.version)
        XCTAssertEqual(build, "1.0.0.999")
        XCTAssertEqual(Self.compare(build ?? "", build ?? "x"), 0)
        XCTAssertFalse(UpdaterConfig.isPrerelease(UpdaterSelfTest.version), "a pre-release writes no stable feed")
        XCTAssertEqual(UpdaterSelfTest.registryPath, #"Software\ProsperSelfTest\WinSparkle"#)
        XCTAssertFalse(UpdaterSelfTest.registryPath.hasPrefix(#"Software\Prosper\"#))
        XCTAssertNotEqual(UpdaterSelfTest.registryPath, UpdaterConfig.registryPath)
        XCTAssertEqual(UpdaterSelfTest.argument, "--selftest-updater")
    }

    /// The test mode: arguments checked first; WinSparkle configured with the given feed and key (a refused key
    /// unloads), UpdaterSelfTest's version and key, automatic checks off and the three callbacks, all before init;
    /// then one check without UI, the wait, the verdict, and cleanup through `stop`. It never names the real feed, key
    /// or registry key, nor anything that shows UI or quits the app.
    func testTheSelfTestCheckRunsInitCheckAndCleanup() throws {
        let source = try lines("app", "Windows", "Sources", "ProsperWin", "Updater.swift")
        guard let start = source.firstIndex(of:
                "static func checkSelfTest(feedURL: String, publicKey: String, log: (String) -> Void) -> String? {"),
              let end = source[start...].firstIndex(of: "return verdict") else {
            return XCTFail("Updater.checkSelfTest not found")
        }
        let body = Array(source[(start + 1)..<end])
        XCTAssertEqual(body.first,
                       "if let problem = UpdaterSelfTest.argumentsProblem(feedURL: feedURL, publicKey: publicKey) { return problem }")
        let ordered = [
            "guard let build = UpdaterConfig.buildVersion(UpdaterSelfTest.version) else {",
            "switch load() {",
            "feedURL.withCString { api.setAppcastURL($0) }",
            "guard publicKey.withCString({ api.setEdDSAPublicKey($0) }) == 1 else {",
            "updater.unload()",
            #"return "WinSparkle refused the throwaway EdDSA public key""#,
            "UpdaterSelfTest.version.withCString(encodedAs: UTF16.self) { api.setAppDetails(company, app, $0) }",
            "build.withCString(encodedAs: UTF16.self) { api.setAppBuildVersion($0) }",
            "UpdaterSelfTest.registryPath.withCString { api.setRegistryPath($0) }",
            "api.setAutomaticCheck(0)",
            "api.setDidNotFindUpdateCallback({ Updater.checkRecord.add(.noUpdate) })",
            "api.setDidFindUpdateCallback({ Updater.checkRecord.add(.updateFound) })",
            "api.setErrorCallback({ Updater.checkRecord.add(.error) })",
            "api.initialize()",
            "updater.started = true",
            "api.checkUpdateWithoutUI()",
            "let deadline = GetTickCount64() + UpdaterSelfTest.deadlineMilliseconds",
            "while checkRecord.snapshot().isEmpty, GetTickCount64() < deadline { Sleep(50) }",
            "let outcomes = checkRecord.snapshot()",
            "let windows = visibleWindowCount()",
            "let verdict = UpdaterSelfTest.verdict(outcomes: outcomes, visibleWindows: windows)",
            "updater.stop()",
        ]
        var previous = -1
        for row in ordered {
            XCTAssertEqual(body.filter { $0 == row }.count, 1, row)
            let at = body.firstIndex(of: row) ?? -1
            XCTAssertTrue(at > previous, "\(row) is out of order")
            previous = at
        }
        for banned in ["UpdaterConfig.appcastURL", "UpdaterConfig.edPublicKey", "UpdaterConfig.registryPath",
                       "setAutomaticCheck(1)", "setCheckInterval", "checkUpdateWithUI", "setShutdownRequestCallback",
                       "start(version:"] {
            XCTAssertFalse(body.contains { $0.contains(banned) }, "the self-test check uses \(banned)")
        }
        // The visible-window count: every top-level window, this process's visible ones counted.
        guard let count = source.firstIndex(of: "static func visibleWindowCount() -> Int {"),
              let countEnd = source[count...].firstIndex(of: "return count") else {
            return XCTFail("Updater.visibleWindowCount not found")
        }
        let countBody = Array(source[(count + 1)..<countEnd])
        for row in ["let me = GetCurrentProcessId()",
                    "while seen < 100_000, let window = FindWindowExW(nil, after, nil, nil) {",
                    "_ = GetWindowThreadProcessId(window, &owner)",
                    "if owner == me, IsWindowVisible(window) { count += 1 }",
                    "after = window"] {
            XCTAssertEqual(countBody.filter { $0 == row }.count, 1, row)
        }
        // The DLL's four extra entry points are resolved by `load` like the others (a DLL lacking one is not used).
        for (field, symbol) in [("checkUpdateWithoutUI", "checkUpdateWithoutUI"),
                                ("setDidFindUpdateCallback", "setDidFindUpdateCallback"),
                                ("setDidNotFindUpdateCallback", "setDidNotFindUpdateCallback"),
                                ("setErrorCallback", "setErrorCallback")] {
            XCTAssertEqual(source.filter { $0.hasPrefix("let \(field) = entry(UpdaterConfig.Symbol.\(symbol), ") }.count, 1,
                           field)
            XCTAssertTrue(source.contains { $0.hasPrefix("let \(field): ") }, field)
        }
    }

    /// main.swift runs the check only for `--selftest-updater <feed> <key>`, prints the ok line the workflow compares
    /// on a pass and "updater check failed: ..." with exit 1 otherwise.
    func testTheShellRunsTheSelfTestCheckOnItsArgument() throws {
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        let branch = "} else if arguments.count == 3, arguments.first == UpdaterSelfTest.argument {"
        guard let at = main.firstIndex(of: branch), at + 1 < main.count else { return XCTFail("no --selftest-updater branch") }
        XCTAssertEqual(main.filter { $0 == branch }.count, 1)
        XCTAssertEqual(main[at + 1], "exit(runUpdaterSelfTest(feedURL: arguments[1], publicKey: arguments[2]))")
        XCTAssertEqual(main.filter { $0.contains("Updater.checkSelfTest(") },
                       ["if let problem = Updater.checkSelfTest(feedURL: feedURL, publicKey: publicKey,"])
        guard let run = main.firstIndex(of: "func runUpdaterSelfTest(feedURL: String, publicKey: String) -> Int32 {"),
              run + 8 < main.count else {
            return XCTFail("runUpdaterSelfTest not found")
        }
        XCTAssertEqual(Array(main[(run + 2)...(run + 8)]), [
            #"log: { Console.error("prosper: " + $0) }) {"#,
            #"Console.out("updater check failed: " + problem)"#,
            "return 1",
            "}",
            "Console.out(UpdaterSelfTest.okLine)",
            "return 0",
            "}",
        ])
    }

    /// windows-core.yml: after the self-test, a step signs a one-item feed of UpdaterSelfTest.version with a throwaway
    /// key, serves it on the loopback, runs the check on it within a deadline and compares the ok line; the server must
    /// have served the feed and WinSparkle must have written LastCheckTime under the test key, which is deleted in a
    /// finally; the real install's key must not exist.
    func testTheWorkflowRunsTheSelfTestCheckOnALocalSignedFeed() throws {
        let workflow = try lines(".github", "workflows", "windows-core.yml")
        let name = "- name: Prosper.exe --selftest-updater (a local signed feed)"
        guard let step = workflow.firstIndex(of: name),
              let next = workflow[(step + 1)...].firstIndex(where: { $0.hasPrefix("- name: ") }) else {
            return XCTFail("the --selftest-updater step not found")
        }
        XCTAssertEqual(workflow.filter { $0 == name }.count, 1)
        let selfTest = workflow.firstIndex(of: "- name: Prosper.exe --selftest")
        XCTAssertTrue(selfTest != nil && selfTest! < step, "the check runs after Prosper.exe and WinSparkle.dll are in place")
        XCTAssertEqual(workflow[next], "- name: Upload prosper-smoke")
        let body = Array(workflow[(step + 1)..<next])
        XCTAssertEqual(body.first, "timeout-minutes: 3")
        func index(_ row: String) -> Int? {
            XCTAssertEqual(body.filter { $0 == row }.count, 1, row)
            return body.firstIndex(of: row)
        }
        func indexPrefix(_ prefix: String) -> Int? {
            XCTAssertEqual(body.filter { $0.hasPrefix(prefix) }.count, 1, prefix)
            return body.firstIndex { $0.hasPrefix(prefix) }
        }
        let feedLine = index(#"$feed = "http://127.0.0.1:$port/appcast-windows.xml""#)
        let sample = "http://127.0.0.1:49152/appcast-windows.xml"
        XCTAssertTrue(UpdaterSelfTest.argumentsProblem(feedURL: sample, publicKey: Self.throwawayKey) == nil)
        let signed = index("--url \"http://127.0.0.1:$port/Prosper-Setup-selftest.exe\" --out (Join-Path $feedDir 'appcast-windows.xml') `")
        XCTAssertTrue(body.contains("(Join-Path $env:GITHUB_WORKSPACE 'scripts\\windows_appcast.py') --installer $installer --version '\(UpdaterSelfTest.version)' `"),
                      "the feed's item is not UpdaterSelfTest.version")
        XCTAssertTrue(body.contains("--beta-out (Join-Path $feedDir 'appcast-windows-beta.xml') --public-key $public"))
        XCTAssertEqual(body.filter { $0.contains("SPARKLE_PRIVATE_KEY") }, [
            "$env:SPARKLE_PRIVATE_KEY = [Convert]::ToBase64String($privateDer, 16, 32)",
            "Remove-Item -LiteralPath 'Env:SPARKLE_PRIVATE_KEY' -ErrorAction SilentlyContinue",
        ])
        let server = indexPrefix("$server = Start-Process -FilePath $python -ArgumentList '-I', '-u', '-m', 'http.server', \"$port\", '--bind', '127.0.0.1', ")
        let run = indexPrefix("$p = Start-Process -FilePath $exe -ArgumentList '\(UpdaterSelfTest.argument)', $feed, $public ")
        let wait = index("if (-not $p.WaitForExit(90000)) {")
        XCTAssertTrue(90_000 > UpdaterSelfTest.deadlineMilliseconds, "the step's wait is shorter than the check's deadline")
        let ok = index("if ($stdout -ne '\(UpdaterSelfTest.okLine)') { throw \"Prosper.exe --selftest-updater printed '$stdout'\" }")
        let exitCode = index("if ($p.ExitCode -ne 0) { throw \"Prosper.exe --selftest-updater exited $($p.ExitCode)\" }")
        let served = index(#"if ($served -notmatch '"GET /appcast-windows\.xml HTTP/1\.[01]" 200') { throw "http.server did not serve the feed to WinSparkle" }"#)
        let lastCheck = indexPrefix("if ($null -eq $settings -or $null -eq $settings.LastCheckTime) { throw ")
        // Two finally blocks: the key's environment variable, then the server and the registry key.
        XCTAssertEqual(body.filter { $0 == "} finally {" }.count, 2)
        let finally = body.lastIndex(of: "} finally {")
        let removed = index("Remove-Item -LiteralPath $selfTestKey -Recurse -Force -ErrorAction SilentlyContinue")
        let real = index("if (Test-Path -LiteralPath $realKey) { throw \"the real install's '$realKey' was written\" }")
        let order = [feedLine, signed, server, run, wait, exitCode, ok, served, lastCheck, removed, real]
        XCTAssertTrue(order.allSatisfy { $0 != nil }, "a row of the step is missing")
        let found = order.compactMap { $0 }
        XCTAssertEqual(found, found.sorted(), "the step's rows are out of order")
        XCTAssertTrue(finally != nil && removed != nil && lastCheck != nil && lastCheck! < finally! && finally! < removed!,
                      "the test key is not deleted in the finally after the checks")
        XCTAssertTrue(body.contains("if (-not $server.HasExited) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }"))
        // The keys the step names are the shell's: the test key's parent, and the real install's key.
        XCTAssertTrue(body.contains("$selfTestKey = 'HKCU:\\Software\\ProsperSelfTest'"))
        XCTAssertTrue(body.contains("$settings = Get-ItemProperty -LiteralPath \"$selfTestKey\\WinSparkle\" -ErrorAction SilentlyContinue"))
        XCTAssertEqual("HKCU:\\Software\\ProsperSelfTest" + "\\WinSparkle", "HKCU:\\" + UpdaterSelfTest.registryPath)
        XCTAssertTrue(body.contains("$realKey = 'HKCU:\\\(UpdaterConfig.registryPath)'"))
    }
}
