import Foundation
@_spi(ProsperApp) import ProsperCore
import XCTest
@testable import ProsperWinKit

/// #2593 (from the #2569 review): the test hold on the clipboard index (ClipboardIndexHold) that lets windows-core.yml's
/// update step show that WM_ENDSESSION itself writes a pending index.json: the decision (a test run only), a held
/// store writing index.json only on a flush, and, by reading their source, the shell's wiring in main.swift and the
/// step's lines in windows-core.yml. Temp folders and a fake key only. The checkout is CRLF on Windows, so lines are
/// split with isNewline.
@MainActor
final class ClipboardIndexHoldTests: XCTestCase {
    nonisolated(unsafe) private var bound: TestBound?
    nonisolated override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }
    nonisolated override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    /// A fake key, so the store seals and writes its index on the Mac (DPAPI fails closed there).
    private static let fakeKey: ClipboardCrypto.KeySource = { ClipboardCrypto.key(secret: "fake-test-secret") }

    /// The repository root (this file is app/Windows/Tests/ProsperWinKitTests/ClipboardIndexHoldTests.swift).
    private var root: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url = url.deletingLastPathComponent() }
        return url
    }

    /// The trimmed lines of a file under the repository root.
    private func lines(_ parts: String...) throws -> [String] {
        var url = root
        for part in parts { url = url.appendingPathComponent(part) }
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Runs the main run loop (where the store's burst write is scheduled) until `done` or `seconds` pass.
    private func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    // MARK: - The decision

    /// Held only when the variable is "1" and PROSPER_DATA_ROOT is set and not empty.
    func testTheHoldIsOnOnlyInATestRunThatAsksForIt() {
        let root = UpdaterConfig.testRunVariable
        let hold = ClipboardIndexHold.variable
        XCTAssertEqual(hold, "PROSPER_TEST_HOLD_CLIPBOARD_INDEX")
        XCTAssertFalse(ClipboardIndexHold.isOn(environment: [:]))
        XCTAssertFalse(ClipboardIndexHold.isOn(environment: [hold: "1"]), "held without a data root")
        XCTAssertFalse(ClipboardIndexHold.isOn(environment: [hold: "1", root: ""]), "held with an empty data root")
        XCTAssertFalse(ClipboardIndexHold.isOn(environment: [root: #"C:\Users\example\ci"#]))
        XCTAssertFalse(ClipboardIndexHold.isOn(environment: [hold: "0", root: #"C:\Users\example\ci"#]))
        XCTAssertFalse(ClipboardIndexHold.isOn(environment: [hold: "", root: #"C:\Users\example\ci"#]))
        XCTAssertTrue(ClipboardIndexHold.isOn(environment: [hold: "1", root: #"C:\Users\example\ci"#]))
    }

    /// The store's delay: the burst delay unless held, then an hour.
    func testThePersistDelayIsTheBurstDelayUnlessHeld() {
        let root = UpdaterConfig.testRunVariable
        let hold = ClipboardIndexHold.variable
        XCTAssertEqual(ClipboardIndexHold.heldDelay, 3_600)
        XCTAssertEqual(ClipboardIndexHold.persistDelay(environment: [:]), ClipboardStore.burstDelay)
        XCTAssertEqual(ClipboardIndexHold.persistDelay(environment: [hold: "1"]), ClipboardStore.burstDelay)
        XCTAssertEqual(ClipboardIndexHold.persistDelay(environment: [hold: "1", root: #"C:\Users\example\ci"#]),
                       ClipboardIndexHold.heldDelay)
    }

    // MARK: - The store

    /// A held store (makeStore with `heldDelay`) writes no index.json after the burst delay has passed; its flush
    /// writes it. Beside it, a store with the default delay writes it on its own: what the step would see without the
    /// hold, so its check could not tell the WM_ENDSESSION flush from the burst write.
    func testAHeldStoreWritesTheIndexOnlyOnAFlush() throws {
        let held = try DataFolder(parent: try tempFolder("held")).create()
        let store = ClipboardListener.makeStore(in: held, keySource: Self.fakeKey,
                                                persistDelay: ClipboardIndexHold.heldDelay)
        let index = held.clipboardDir.appendingPathComponent("index.json", isDirectory: false)
        store.insertCaptured(store.sealCapture(.text("fake held clip", encrypt: true), date: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(store.items.count, 1)
        spin(ClipboardStore.burstDelay * 3)
        XCTAssertEqual(store.indexWrites, 0, "a held store wrote index.json on its own")
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        store.flush()
        XCTAssertEqual(store.indexWrites, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path), "the flush wrote no index.json")
        let reloaded = ClipboardListener.makeStore(in: held, keySource: Self.fakeKey)
        XCTAssertEqual(reloaded.items.compactMap { reloaded.text(for: $0) }, ["fake held clip"])

        let plain = try DataFolder(parent: try tempFolder("plain")).create()
        let burst = ClipboardListener.makeStore(in: plain, keySource: Self.fakeKey)
        burst.insertCaptured(burst.sealCapture(.text("fake burst clip", encrypt: true), date: Date(timeIntervalSince1970: 1_700_000_000)))
        spin(10) { burst.indexWrites > 0 }
        XCTAssertEqual(burst.indexWrites, 1, "the default store did not write index.json after its burst delay")
        burst.flush()
    }

    // MARK: - The wiring (main.swift, Windows-only)

    /// The shell logs the hold, gives the store the hold's delay, and skips its flush after the loop only when held.
    func testTheShellHoldsTheIndexOnlyWhenHeld() throws {
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        for expected in [
            "let environment = ProcessInfo.processInfo.environment",
            "let delay = ClipboardIndexHold.persistDelay(environment: environment)",
            "store: ClipboardListener.makeStore(in: folder, settings: settings, persistDelay: delay))",
            #"Console.error("prosper: clipboard index held (\(ClipboardIndexHold.variable)): written only at WM_ENDSESSION or WM_CLOSE")"#,
        ] {
            XCTAssertEqual(main.filter { $0 == expected }.count, 1, expected)
        }
        guard let run = main.lastIndex(of: "let code = loop.run()"), run + 6 < main.count else {
            return XCTFail("the loop's run not found")
        }
        XCTAssertEqual(Array(main[(run + 1)...(run + 6)]), [
            "// #2593: a held test run skips this flush, as Windows may end the process once WM_ENDSESSION returns, so",
            "// windows-core.yml sees only what the tray's onEndSession wrote.",
            "if ClipboardIndexHold.isOn(environment: ProcessInfo.processInfo.environment) {",
            #"Console.error("prosper: clipboard index held: no flush after the loop")"#,
            "} else {",
            "flush()",
        ])
        XCTAssertEqual(main.filter { $0 == "flush()" }.count, 1, "another flush() in main.swift")
    }

    // MARK: - The step (windows-core.yml)

    /// The update step's endsession run: its own data root and the hold, set only around its start; a copied text; no
    /// index.json before WM_ENDSESSION; after the exit both hold lines in stderr and the copied text a row of the
    /// index.json that OpenIndex opens. The lines it compares are the ones main.swift logs.
    func testTheUpdateStepReadsTheIndexTheEndSessionWrote() throws {
        let workflow = try lines(".github", "workflows", "windows-core.yml")
        guard let step = workflow.firstIndex(of: "- name: Update over a running Prosper, uninstall"),
              let next = workflow[(step + 1)...].firstIndex(where: { $0.hasPrefix("- name: ") }) else {
            return XCTFail("the update step not found")
        }
        let body = Array(workflow[step..<next])
        func at(_ line: String) -> Int? {
            let found = body.indices.filter { body[$0] == line }
            XCTAssertEqual(found.count, 1, line)
            return found.first
        }
        let start = at("$run = Start-Prosper 'endsession'")
        let rootSet = at("$env:PROSPER_DATA_ROOT = Join-Path $env:RUNNER_TEMP 'prosper-endsession-data'")
        let holdSet = at("$env:PROSPER_TEST_HOLD_CLIPBOARD_INDEX = '1'")
        // The step's own root is set once at its top and set back once after the endsession run's start.
        let rootLines = body.indices.filter { body[$0] == "$env:PROSPER_DATA_ROOT = Join-Path $env:RUNNER_TEMP 'prosper-update-data'" }
        XCTAssertEqual(rootLines.count, 2, "the update data root is not set exactly at the top and after the endsession start")
        let rootBack = rootLines.count == 2 ? rootLines.last : nil
        let holdOff = at("Remove-Item -LiteralPath 'Env:PROSPER_TEST_HOLD_CLIPBOARD_INDEX' -ErrorAction SilentlyContinue")
        let copy = at("Set-Clipboard -Value $copied")
        let before = at("if (Test-Path -LiteralPath $endIndex) {")
        let endFalse = at("[void](Send-TrayMessage $run $WM_ENDSESSION 0 $ENDSESSION_CLOSEAPP)")
        let endTrue = at("[void](Send-TrayMessage $run $WM_ENDSESSION 1 $ENDSESSION_CLOSEAPP)")
        let exited = at("Assert-Exited $run 10 'WM_ENDSESSION'")
        let written = at(#"if (-not (Test-Path -LiteralPath $endIndex -PathType Leaf)) { throw "WM_ENDSESSION wrote no '$endIndex' (the copied text was not flushed); stderr: $endErr" }"#)
        let open = at("$endJson = [ProsperCi.Win]::OpenIndex([IO.File]::ReadAllBytes((Join-Path $endData 'device.key')), [IO.File]::ReadAllBytes($endIndex))")
        let found = at("$endFound = @($endRows | Where-Object { $_.preview -eq $copied })")
        let one = at(#"if ($endFound.Count -ne 1) { throw "index.json after WM_ENDSESSION holds $($endRows.Count) rows, $($endFound.Count) of them the copied '$copied'" }"#)
        let update = at("$run = Start-Prosper 'update'")
        let order = [rootSet, holdSet, start, rootBack, holdOff, copy, before, endFalse, endTrue, exited, written, open,
                     found, one, update]
        let positions = order.compactMap { $0 }
        XCTAssertEqual(positions.count, order.count, "a line of the endsession run is missing")
        XCTAssertEqual(positions, positions.sorted(), "the endsession run's lines are out of order")
        XCTAssertTrue(body.contains("$endIndex = Join-Path $endData 'clipboard\\index.json'"))
        XCTAssertTrue(body.contains("$endData = Join-Path (Join-Path $env:RUNNER_TEMP 'prosper-endsession-data') 'Prosper'"))

        // The two hold lines the step requires are the ones main.swift logs.
        let main = try lines("app", "Windows", "Sources", "ProsperWin", "main.swift")
        XCTAssertTrue(body.contains(
            "foreach ($held in @('prosper: clipboard index held (\(ClipboardIndexHold.variable)): written only at WM_ENDSESSION or WM_CLOSE',"))
        XCTAssertTrue(body.contains("'prosper: clipboard index held: no flush after the loop')) {"))
        XCTAssertTrue(main.contains(#"Console.error("prosper: clipboard index held: no flush after the loop")"#))
        XCTAssertTrue(main.contains(#"Console.error("prosper: clipboard index held (\(ClipboardIndexHold.variable)): written only at WM_ENDSESSION or WM_CLOSE")"#))

        // OpenIndex opens the index as the store seals it: DPAPI without a prompt, the hex secret's SHA-256, AES-GCM
        // with a 12-byte nonce first and a 16-byte tag last.
        for expected in [
            "if (!CryptUnprotectData(ref blob, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 1, ref output)) {",
            #"foreach (var b in key) { secret.Append(b.ToString("x2")); }"#,
            "var aesKey = System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(secret.ToString()));",
            "Array.Copy(index, 0, nonce, 0, 12);",
            "Array.Copy(index, index.Length - 16, tag, 0, 16);",
            "using (var aes = new System.Security.Cryptography.AesGcm(aesKey, 16)) { aes.Decrypt(nonce, cipher, tag, plain); }",
        ] {
            XCTAssertEqual(body.filter { $0 == expected }.count, 1, expected)
        }
        // Every throw between the endsession run's start and its exit ends that run's own pid first.
        if let copy, let exited, copy < exited {
            let between = Array(body[copy..<exited])
            for (offset, line) in between.enumerated() where line.hasPrefix("throw ") {
                let previous = offset > 0 ? between[offset - 1] : ""
                XCTAssertEqual(previous, "Stop-Process -Id $run.Process.Id -Force -ErrorAction SilentlyContinue",
                               "a throw before the endsession run ends leaves its process running: \(line)")
            }
        }
    }
}
