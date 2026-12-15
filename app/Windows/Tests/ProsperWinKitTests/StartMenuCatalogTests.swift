import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2575 (W6): the Start-menu walk over a temp folder of empty fake shortcut files; never the real Start menu. Plain
/// Foundation; runs on the Mac and on the Windows runner.
final class StartMenuCatalogTests: XCTestCase {
    private func touch(_ root: URL, _ relative: String) throws {
        let file = root.appendingPathComponent(relative, isDirectory: false)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()), relative)
    }

    /// Nested .lnk, .url and .appref-ms files are found and named by their file name; Uninstall shortcuts, desktop.ini
    /// and other files are skipped; a name in both roots is the per-user (first) root's.
    func testScanFindsNestedShortcutsSkipsUninstallAndDedupesPerUserFirst() throws {
        let base = try tempFolder()
        let perUser = base.appendingPathComponent("user", isDirectory: true)
        let allUsers = base.appendingPathComponent("common", isDirectory: true)
        try touch(allUsers, "Accessories/Example Pad.lnk")
        try touch(allUsers, "Tools/Deep/Example Tool.appref-ms")
        try touch(allUsers, "Example Site.url")
        try touch(allUsers, "Example Suite/Uninstall Example Suite.lnk")
        try touch(allUsers, "uninstall example two.LNK")
        try touch(allUsers, "desktop.ini")
        try touch(allUsers, "Accessories/desktop.ini")
        try touch(allUsers, "Readme.txt")
        try touch(allUsers, "Shared App.lnk")
        try touch(perUser, "Mine/Shared App.lnk")
        try touch(perUser, "Example Notes.LNK")

        let entries = StartMenuCatalog.scan(roots: StartMenuCatalog.orderedRoots(perUser: perUser, allUsers: allUsers))
        XCTAssertEqual(entries.map(\.name), ["Example Notes", "Example Pad", "Example Site", "Example Tool",
                                             "Shared App"])
        let shared = entries.first { $0.name == "Shared App" }
        XCTAssertEqual(shared?.url.deletingLastPathComponent().lastPathComponent, "Mine",
                       "the per-user shortcut wins over the all-users one")
        XCTAssertEqual(entries.first { $0.name == "Example Tool" }?.url.lastPathComponent, "Example Tool.appref-ms")
        XCTAssertTrue(entries.allSatisfy { $0.bundleId == nil })
    }

    /// The live roots are per-user first; a missing root is left out.
    func testOrderedRootsArePerUserFirst() {
        let user = URL(fileURLWithPath: "/Users/example/user", isDirectory: true)
        let common = URL(fileURLWithPath: "/Users/example/common", isDirectory: true)
        XCTAssertEqual(StartMenuCatalog.orderedRoots(perUser: user, allUsers: common), [user, common])
        XCTAssertEqual(StartMenuCatalog.orderedRoots(perUser: nil, allUsers: common), [common])
    }

    /// The name rules: the extension dropped in any case; Uninstall shortcuts in any case are skipped, a name merely
    /// starting with the letters is not; other files and an empty name are not listed.
    func testDisplayNameRules() {
        XCTAssertEqual(StartMenuCatalog.displayName(forFileName: "Example.LNK"), "Example")
        XCTAssertEqual(StartMenuCatalog.displayName(forFileName: "Example.App.appref-ms"), "Example.App")
        XCTAssertEqual(StartMenuCatalog.displayName(forFileName: "Uninstaller Guide.url"), "Uninstaller Guide")
        for skipped in ["Uninstall Example.lnk", "UNINSTALL example.url", "desktop.ini", "Example.exe", ".lnk",
                        "Example.lnk.txt"] {
            XCTAssertTrue(StartMenuCatalog.displayName(forFileName: skipped) == nil, skipped)
        }
    }

    /// Folders deeper than the depth cap are not walked; items past the item cap are not looked at.
    func testDepthAndItemCaps() throws {
        let root = try tempFolder()
        try touch(root, "One/Two/At Depth Two.lnk")
        try touch(root, "One/Two/Three/At Depth Three.lnk")
        XCTAssertEqual(StartMenuCatalog.scan(roots: [root], maxDepth: 2).map(\.name), ["At Depth Two"])
        let flat = try tempFolder()
        for name in ["A Example", "B Example", "C Example"] { try touch(flat, "\(name).lnk") }
        XCTAssertEqual(StartMenuCatalog.scan(roots: [flat], maxItems: 2).map(\.name), ["A Example", "B Example"])
    }

    /// A folder link to `target` at `link`, removed (the link only) before the temp folders are. #2598 (QA q1585 n2):
    /// on Windows a directory junction, `cmd /c mklink /J`, which needs no privilege, so the row runs on the runner;
    /// on the Mac a symbolic link.
    private func folderLink(at link: URL, to target: URL) throws {
        #if os(Windows)
        let cmd = ProcessInfo.processInfo.environment["ComSpec"] ?? #"C:\Windows\System32\cmd.exe"#
        func run(_ arguments: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cmd)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        let linkPath = StartMenuLaunch.windowsPath(link)
        let status = try run(["/c", "mklink", "/J", linkPath, StartMenuLaunch.windowsPath(target)])
        XCTAssertEqual(status, 0, "mklink /J failed")
        // rmdir on a junction removes the junction, never its target's contents; registered after tempFolder's, so
        // it runs first (teardown blocks run last-in first-out).
        addTeardownBlock { _ = try? run(["/c", "rmdir", linkPath]) }
        #else
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        addTeardownBlock { try? FileManager.default.removeItem(at: link) }
        #endif
    }

    /// #2598 (QA q1585 n2): a folder link is not followed: on the Windows runner a junction (a reparse point, skipped
    /// whatever Foundation's isSymbolicLink says of it), on the Mac a symbolic link. One link leads outside the root,
    /// one loops back to the root itself. #2600: the caps on a loop are `testCapsBoundAnEndlessFolderTree`'s (the old
    /// followed half here walked the Mac's symbolic links through a `followLinks` seam, found nothing, and never ran
    /// on CI).
    func testFolderJunctionIsNotFollowed() throws {
        let root = try tempFolder()
        let outside = try tempFolder("outside")
        try touch(outside, "Outside Example.lnk")
        try touch(root, "Inside Example.lnk")
        try folderLink(at: root.appendingPathComponent("Linked", isDirectory: true), to: outside)
        try folderLink(at: root.appendingPathComponent("Loop", isDirectory: true), to: root)
        XCTAssertEqual(StartMenuCatalog.scan(roots: [root]).map(\.name), ["Inside Example"])
    }

    /// #2600: a fake file system whose every folder holds "Item <depth>.lnk" and a sub-folder "Loop" (a link when
    /// `loopIsLink`), so the tree never ends, as a junction loop would make it. Each list call is counted.
    private final class EndlessTree: @unchecked Sendable {
        private let lock = NSLock()
        private var _lists = 0
        var lists: Int { lock.lock(); defer { lock.unlock() }; return _lists }

        func fileSystem(loopIsLink: Bool) -> StartMenuFileSystem {
            StartMenuFileSystem(
                list: { [self] dir in
                    lock.lock()
                    _lists += 1
                    lock.unlock()
                    let depth = dir.pathComponents.filter { $0 == "Loop" }.count
                    return [dir.appendingPathComponent("Item \(depth).lnk", isDirectory: false),
                            dir.appendingPathComponent("Loop", isDirectory: true)]
                },
                kind: { item in (directory: item.lastPathComponent == "Loop", link: loopIsLink) })
        }
    }

    /// #2600: the depth cap and the item cap each end a walk over a tree that never ends (on the Mac and on the
    /// runner alike, no real link needed); a link in it is not followed.
    func testCapsBoundAnEndlessFolderTree() {
        let root = URL(fileURLWithPath: "/Users/example/Start Menu", isDirectory: true)
        let byDepth = EndlessTree()
        let deep = StartMenuCatalog.scan(roots: [root], maxDepth: 3, fileSystem: byDepth.fileSystem(loopIsLink: false))
        XCTAssertEqual(deep.map(\.name), ["Item 0", "Item 1", "Item 2", "Item 3"], "the depth cap ends it")
        XCTAssertEqual(byDepth.lists, 4, "folders at depth 0 to 3 are listed, depth 4 is not")
        // 3 items: the root's "Item 0.lnk" and "Loop", then "Loop"'s "Item 1.lnk"; its "Loop" is past the cap.
        let byItems = EndlessTree()
        let capped = StartMenuCatalog.scan(roots: [root], maxItems: 3,
                                           fileSystem: byItems.fileSystem(loopIsLink: false))
        XCTAssertEqual(capped.map(\.name), ["Item 0", "Item 1"], "the item cap ends it")
        XCTAssertEqual(byItems.lists, 2)
        let linked = EndlessTree()
        let notFollowed = StartMenuCatalog.scan(roots: [root], fileSystem: linked.fileSystem(loopIsLink: true))
        XCTAssertEqual(notFollowed.map(\.name), ["Item 0"], "a linked folder is not walked")
        XCTAssertEqual(linked.lists, 1)
    }

    #if os(Windows)
    /// #2601 (QA q1592 n2): the reparse check itself on a real junction. The not-followed row above passes on the runner
    /// without it (corelibs does not walk a junction either way), so this row is what pins `isReparsePoint`: a
    /// `mklink /J` junction carries FILE_ATTRIBUTE_REPARSE_POINT, a plain folder does not.
    func testIsReparsePointSeesARealJunctionAndNotAPlainFolder() throws {
        let root = try tempFolder()
        let target = try tempFolder("target")
        let plainFolder = root.appendingPathComponent("Plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plainFolder, withIntermediateDirectories: true)
        let junction = root.appendingPathComponent("Junction", isDirectory: true)
        try folderLink(at: junction, to: target)
        XCTAssertTrue(StartMenuCatalog.isReparsePoint(junction) == true, "a junction is a reparse point")
        XCTAssertTrue(StartMenuCatalog.isReparsePoint(plainFolder) == false, "a plain folder is not")
    }
    #endif

    /// A walk that cannot read a root (missing) gives nothing, not a failure.
    func testMissingRootGivesNothing() throws {
        let missing = try tempFolder().appendingPathComponent("absent", isDirectory: true)
        XCTAssertEqual(StartMenuCatalog.scan(roots: [missing]).count, 0)
    }

    /// ShellExecuteW gets the native form of the shortcut's path.
    func testWindowsPathIsNative() {
        XCTAssertEqual(StartMenuLaunch.windowsPath(URL(fileURLWithPath: "/C:/ProgramData/Start Menu/Example.lnk")),
                       "C:\\ProgramData\\Start Menu\\Example.lnk")
    }

    /// ShellExecuteW's return: above 32 is success, 32 or less a failure line naming the app and the code.
    func testShellExecuteReturnReading() {
        let shortcut = URL(fileURLWithPath: "/Users/example/Example App.lnk")
        XCTAssertTrue(StartMenuLaunch.failure(code: 33, shortcut: shortcut) == nil)
        XCTAssertTrue(StartMenuLaunch.failure(code: 42, shortcut: shortcut) == nil)
        for code in [0, 2, 31, 32] {
            let line = StartMenuLaunch.failure(code: code, shortcut: shortcut) ?? ""
            XCTAssertTrue(line.contains("Example App") && line.contains("returned \(code)"), line)
        }
    }
}

/// #2575: the launcher model's app rows, launch and rescan, over a fake catalog source, a launch recorder and an
/// injected clock. Nothing is scanned from the real Start menu and nothing is opened.
@MainActor
final class LauncherAppTests: XCTestCase {
    /// #2598: scanned off the main actor, so its state is behind a lock. `hold` makes a scan wait until `release()`
    /// (a slow Start menu); `maxConcurrent` is the most scans that ever ran at once.
    final class FakeSource: AppCatalogSource, @unchecked Sendable {
        private let lock = NSLock()
        private var _entries: [AppEntry]
        private var _scans = 0
        private var running = 0
        private var _maxConcurrent = 0
        private var _scanThreadWasMain: Bool?
        private var _scanThreadName: String?
        private let gate = DispatchSemaphore(value: 0)
        private var holding = false
        /// #2601: `gatedEach`: scan n (1-based, in call order) waits for `release(scan: n)`, so a test picks which of
        /// two running scans ends first. `script`: scan n returns `script[n - 1]` when there is one (else `entries`).
        private let gatedEach: Bool
        private var gates: [Int: DispatchSemaphore] = [:]
        private let script: [[AppEntry]]
        private var _finished = 0

        init(_ names: [String], hold: Bool = false, gatedEach: Bool = false, script: [[String]] = []) {
            _entries = names.map { AppEntry(name: $0, url: LauncherAppTests.shortcut($0), bundleId: nil) }
            holding = hold
            self.gatedEach = gatedEach
            self.script = script.map { $0.map { AppEntry(name: $0, url: LauncherAppTests.shortcut($0), bundleId: nil) } }
        }

        var finished: Int { lock.lock(); defer { lock.unlock() }; return _finished }

        /// Called with `lock` held.
        private func gateLocked(_ scan: Int) -> DispatchSemaphore {
            if let gate = gates[scan] { return gate }
            let made = DispatchSemaphore(value: 0)
            gates[scan] = made
            return made
        }

        /// #2601: lets scan n (1-based) finish, now or when it starts.
        func release(scan: Int) {
            lock.lock()
            let gate = gateLocked(scan)
            lock.unlock()
            gate.signal()
        }

        var entries: [AppEntry] {
            get { lock.lock(); defer { lock.unlock() }; return _entries }
            set { lock.lock(); _entries = newValue; lock.unlock() }
        }
        var scans: Int { lock.lock(); defer { lock.unlock() }; return _scans }
        var maxConcurrent: Int { lock.lock(); defer { lock.unlock() }; return _maxConcurrent }
        var scanThreadWasMain: Bool? { lock.lock(); defer { lock.unlock() }; return _scanThreadWasMain }
        /// #2600: the name of the thread the last scan ran on.
        var scanThreadName: String? { lock.lock(); defer { lock.unlock() }; return _scanThreadName }

        /// Lets every held scan (now and later) finish.
        func release() {
            lock.lock()
            let wasHolding = holding
            holding = false
            lock.unlock()
            if wasHolding { gate.signal() }
        }

        func scan() -> [AppEntry] {
            lock.lock()
            _scans += 1
            let index = _scans
            running += 1
            _maxConcurrent = max(_maxConcurrent, running)
            _scanThreadWasMain = Thread.isMainThread
            _scanThreadName = Thread.current.name
            let wait = holding
            let own = gatedEach ? gateLocked(index) : nil
            let scripted = index <= script.count ? script[index - 1] : nil
            lock.unlock()
            if wait {
                _ = gate.wait(timeout: .now() + 10)
                gate.signal()  // the next held scan, if any, passes too
            }
            if let own { _ = own.wait(timeout: .now() + 10) }
            lock.lock()
            running -= 1
            _finished += 1
            let result = scripted ?? _entries
            lock.unlock()
            return result
        }
    }

    final class LaunchRecorder {
        var calls: [URL] = []
        /// What the fake ShellExecuteW returns (above 32: success).
        var code = 42

        func open(_ shortcut: URL) -> Int {
            calls.append(shortcut)
            return code
        }
    }

    final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    nonisolated static func shortcut(_ name: String) -> URL {
        URL(fileURLWithPath: "/Users/example/Start Menu/\(name).lnk")
    }

    private func makeModel(_ source: FakeSource, recorder: LaunchRecorder = LaunchRecorder(),
                       clock: Clock = Clock()) -> LauncherModel {
        LauncherModel(currency: nil, apps: source, open: { recorder.open($0) }, clock: { clock.now })
    }

    /// The popup's show and then the end of the scan it started (#2598: the scan runs off the main actor).
    private func shown(_ model: LauncherModel) async {
        model.willShow()
        await model.waitForScan()
    }

    /// An exact app name ranks above a fuzzy (subsequence) one through ProsperCore's UnifiedRanker, whatever the
    /// catalog's order.
    func testExactAppNameRanksAboveFuzzy() async {
        let source = FakeSource(["Cool Old Device", "Code"])
        let model = makeModel(source)
        await shown(model)
        let answer = await model.update(query: "code")
        XCTAssertTrue(answer == nil)
        XCTAssertEqual(model.rows.map(\.title), ["Code", "Cool Old Device"])
        XCTAssertEqual(model.rows.first?.kind, .app)
        XCTAssertEqual(model.lines, ["> Code", "   Cool Old Device"])
    }

    /// The rows are capped at maxRows.
    func testRowsAreCappedAtEight() async {
        let source = FakeSource((1...12).map { "Example \($0)" })
        let model = makeModel(source)
        await shown(model)
        await model.update(query: "example")
        XCTAssertEqual(model.rows.count, LauncherModel.maxRows)
    }

    /// A command answer comes before the apps, in the Mac's order: the answer is the one row and Enter copies it.
    func testAnswerComesBeforeApps() async {
        let source = FakeSource(["2+3"])
        let model = makeModel(source)
        await shown(model)
        await model.update(query: "2+3")
        XCTAssertEqual(model.rows, [LauncherRow(kind: .answer, title: "= 5")])
        XCTAssertEqual(model.action(for: .enter), .copy("5"))
    }

    /// Enter on an app row records one launch of that row's shortcut; Down first moves to the next row.
    func testEnterOnAppRowLaunchesItsShortcutOnce() async {
        let source = FakeSource(["Code", "Cool Old Device"])
        let recorder = LaunchRecorder()
        let model = makeModel(source, recorder: recorder)
        await shown(model)
        await model.update(query: "code")
        XCTAssertEqual(model.action(for: .enter), .launch(Self.shortcut("Code")))
        model.moveSelection(by: 1)
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 1, "Down stops at the last row")
        let action = model.action(for: .enter)
        XCTAssertEqual(action, .launch(Self.shortcut("Cool Old Device")))
        guard case .launch(let shortcut) = action else { return XCTFail("not a launch: \(action)") }
        let launched = await model.launch(shortcut)
        XCTAssertEqual(launched, .opened)
        XCTAssertEqual(recorder.calls, [Self.shortcut("Cool Old Device")])
        XCTAssertTrue(model.error == nil)
        model.moveSelection(by: -1)
        model.moveSelection(by: -1)
        XCTAssertEqual(model.selection, 0, "Up stops at the first row")
    }

    /// A failed launch (ShellExecuteW returned 32 or less) keeps the query and rows and shows an error line first; a
    /// new query clears it.
    func testFailedLaunchKeepsTheStateWithAnError() async {
        let source = FakeSource(["Code"])
        let recorder = LaunchRecorder()
        recorder.code = 2
        let model = makeModel(source, recorder: recorder)
        await shown(model)
        await model.update(query: "code")
        var changes = 0
        model.onChange = { changes += 1 }
        let launched = await model.launch(Self.shortcut("Code"))
        XCTAssertEqual(launched, .failed(model.error ?? "no error line"))
        XCTAssertEqual(recorder.calls.count, 1)
        let error = model.error ?? ""
        XCTAssertTrue(error.contains("Code") && error.contains("returned 2"), error)
        XCTAssertEqual(model.query, "code")
        XCTAssertEqual(model.rows.map(\.title), ["Code"])
        XCTAssertEqual(model.lines.first, error)
        XCTAssertEqual(changes, 1, "the popup redraws to show the error")
        await model.update(query: "cod")
        XCTAssertTrue(model.error == nil)
    }

    /// No scan before the first show (the default model never walks the Start menu on its own); the first show scans,
    /// a show within 60 s does not, one 60 s or more later does, and a clock set back rescans.
    func testStaleScanRescansOnShowAndFreshDoesNot() async {
        let source = FakeSource(["Code"])
        let clock = Clock()
        let model = makeModel(source, clock: clock)
        await model.update(query: "code")
        XCTAssertEqual(source.scans, 0)
        XCTAssertEqual(model.rows.count, 0, "no app rows before the first show")
        XCTAssertTrue(model.willShow())
        await model.waitForScan()
        XCTAssertEqual(source.scans, 1)
        clock.now += 59
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(source.scans, 1)
        source.entries.append(AppEntry(name: "Code Example", url: Self.shortcut("Code Example"), bundleId: nil))
        clock.now += 1
        XCTAssertTrue(model.willShow())
        await model.waitForScan()
        XCTAssertEqual(source.scans, 2)
        await model.update(query: "code")
        XCTAssertEqual(model.rows.map(\.title), ["Code", "Code Example"], "the rescan's entries are used")
        clock.now -= 3600
        XCTAssertTrue(model.willShow())
        await model.waitForScan()
        XCTAssertEqual(source.scans, 3)
    }

    /// #2598 (QA q1585 n1): with a slow Start menu the show does not wait: the rows typed against are empty while the
    /// scan runs (off the main thread), and when it ends the typed query's app rows arrive through onChange.
    func testShowWithASlowScanAppearsAtOnceAndFillsInOnCompletion() async {
        let source = FakeSource(["Code", "Example Editor"], hold: true)
        let model = makeModel(source)
        var changes = 0
        model.onChange = { changes += 1 }
        XCTAssertTrue(model.willShow(), "the show started a scan")
        XCTAssertTrue(model.scanGeneration == 0, "the show returned before the scan ended")
        await model.update(query: "code")
        XCTAssertEqual(model.rows.count, 0, "no rows before the first scan ends")
        XCTAssertEqual(changes, 0)
        source.release()
        await model.waitForScan()
        XCTAssertEqual(model.scanGeneration, 1)
        XCTAssertEqual(model.rows.map(\.title), ["Code"], "the rows arrived for the query already typed")
        XCTAssertEqual(changes, 1, "the popup was told to redraw")
        XCTAssertEqual(source.scanThreadWasMain, false, "the scan ran off the main thread")
        // corelibs Foundation on Windows reads Thread.current.name back as "" for a name set before start, so the
        // check runs on the Mac, where the scan code is the same.
        #if !os(Windows)
        XCTAssertEqual(source.scanThreadName, LauncherModel.scanThreadName,
                       "#2600: the scan ran on a Thread of its own, not a cooperative-pool thread")
        #endif
    }

    /// #2598 (QA q1585 n1): never two scans at once: a show while a scan runs starts none, the startup warm counts as
    /// the first scan, and after it ends a stale show scans again.
    func testNoTwoScansRunAtOnce() async {
        let source = FakeSource(["Code"], hold: true)
        let clock = Clock()
        let model = makeModel(source, clock: clock)
        XCTAssertTrue(model.warm(), "startup warms the scan")
        clock.now += 29
        XCTAssertFalse(model.willShow(), "a second scan started while the first ran")
        XCTAssertFalse(model.warm())
        source.release()
        await model.waitForScan()
        XCTAssertEqual(source.scans, 1)
        XCTAssertEqual(source.maxConcurrent, 1)
        // The age counts from a scan's start: the warm scan started rescanAge ago, so this show scans again.
        clock.now += LauncherModel.rescanAge - 29
        XCTAssertTrue(model.willShow(), "a show after the warm scan ended and went stale scans again")
        await model.waitForScan()
        XCTAssertEqual(source.scans, 2)
        XCTAssertFalse(model.willShow(), "the second scan is fresh")
        clock.now += LauncherModel.rescanAge
        XCTAssertTrue(model.willShow())
        await model.waitForScan()
        XCTAssertEqual(source.scans, 3)
        XCTAssertEqual(source.maxConcurrent, 1)
    }

    /// #2598: a scan that ends while the query's answer is shown leaves the answer as the one row.
    func testScanEndingUnderAnAnswerKeepsTheAnswer() async {
        let source = FakeSource(["2+3 Example"], hold: true)
        let model = makeModel(source)
        model.willShow()
        await model.update(query: "2+3")
        source.release()
        await model.waitForScan()
        XCTAssertEqual(model.rows, [LauncherRow(kind: .answer, title: "= 5")])
    }

    /// #2598 (W6 decision b): a failed launch leaves the popup's state with the report line, and Enter does nothing
    /// while a launch is in flight.
    func testLaunchFailureStaysOpenWithTheReport() async {
        let source = FakeSource(["Code"])
        let model = LauncherModel(currency: nil, apps: source, open: { _ in
            // ERROR_NO_ASSOCIATION from GetLastError (hInstApp held no SE_ERR code).
            -1155
        })
        await shown(model)
        await model.update(query: "code")
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        let launched = await model.launch(shortcut)
        XCTAssertEqual(launched, .failed(model.lastLaunchFailure ?? "no failure line"))
        let report = model.lastLaunchFailure ?? ""
        XCTAssertTrue(report.contains("Code") && report.contains("Windows error 1155"), report)
        XCTAssertEqual(model.lines.first, report, "the popup shows the failure above its rows")
        XCTAssertEqual(model.rows.map(\.title), ["Code"], "the popup stays open with its rows")
    }

    /// #2598: Enter while a launch is in flight launches nothing more.
    func testEnterDuringALaunchDoesNothing() async {
        let source = FakeSource(["Code"])
        let gate = AsyncGate()
        let model = LauncherModel(currency: nil, apps: source, open: { _ in
            await gate.wait()
            return 42
        })
        await shown(model)
        await model.update(query: "code")
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        let launch = Task { await model.launch(shortcut) }
        var spins = 0
        while !model.launching, spins < 10_000 {
            spins += 1
            await Task.yield()
        }
        XCTAssertTrue(model.launching, "the launch did not start")
        XCTAssertEqual(model.action(for: .enter), LauncherAction.none)
        await gate.open()
        let launched = await launch.value
        XCTAssertEqual(launched, .opened)
        XCTAssertFalse(model.launching)
        XCTAssertEqual(model.action(for: .enter), .launch(shortcut))
    }

    /// A one-shot gate an async test opens.
    actor AsyncGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    /// #2601: a fake ShellExecuteEx whose every call (0-based, in call order) ends only when the test completes it
    /// with a code. `finishAll` ends whatever is left, so no continuation outlives the test.
    @MainActor
    final class ControlledLauncher {
        private(set) var calls: [URL] = []
        private var pending: [Int: CheckedContinuation<Int, Never>] = [:]

        func open(_ shortcut: URL) async -> Int {
            let index = calls.count
            calls.append(shortcut)
            return await withCheckedContinuation { pending[index] = $0 }
        }

        func complete(_ index: Int, code: Int) {
            pending.removeValue(forKey: index)?.resume(returning: code)
        }

        func finishAll() {
            for index in Array(pending.keys) { complete(index, code: 42) }
        }
    }

    /// Spins (bounded: 10 000 yields) until `condition` holds; false when it never did.
    private func settle(_ condition: () -> Bool) async -> Bool {
        var spins = 0
        while !condition(), spins < 10_000 {
            spins += 1
            await Task.yield()
        }
        return condition()
    }

    /// Waits (bounded: 10 s of 5 ms sleeps) for work on another thread, then checks `condition`; false when it never
    /// held.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// A model over `source` whose launches go through `launcher`, shown with `query` typed and its app rows in.
    private func typed(_ query: String, source: FakeSource, launcher: ControlledLauncher) async -> LauncherModel {
        let model = LauncherModel(currency: nil, apps: source, open: { await launcher.open($0) })
        await shown(model)
        await model.update(query: query)
        return model
    }

    /// #2601 (QA q1592 n1): Enter on a slow shortcut, Esc (the popup hides), the hotkey again and typing; then the old
    /// ShellExecuteEx returns success. The result is `.stale`: the new show keeps its query, rows and lines with no
    /// error line, and the popup only logs it (no hide).
    func testLateLaunchSuccessFromAHiddenShowLeavesTheNewShowAlone() async {
        let source = FakeSource(["Code", "Example Editor"])
        let launcher = ControlledLauncher()
        let model = await typed("code", source: source, launcher: launcher)
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        let launch = Task { await model.launch(shortcut) }
        let started = await settle { launcher.calls.count == 1 }
        XCTAssertTrue(started, "the launch did not start")
        model.reset()  // Esc: the popup hid
        model.willShow()  // the hotkey again
        await model.update(query: "example")
        var changes = 0
        model.onChange = { changes += 1 }
        let linesBefore = model.lines
        XCTAssertEqual(linesBefore, ["> Example Editor"])
        launcher.complete(0, code: 42)
        let result = await launch.value
        guard case .stale(let line) = result else {
            launcher.finishAll()
            return XCTFail("a late success was not stale: \(result)")
        }
        XCTAssertTrue(line.contains("earlier show") && line.contains("Code.lnk"), line)
        XCTAssertEqual(model.lines, linesBefore, "the new show's lines are untouched")
        XCTAssertEqual(model.query, "example")
        XCTAssertTrue(model.error == nil)
        XCTAssertEqual(changes, 0, "no redraw of the new show")
        var events: [String] = []
        LauncherLaunchEnd.apply(result, hide: { events.append("hide") }, report: { events.append("log: " + $0) })
        XCTAssertEqual(events, ["log: " + line], "logged, never a hide of the popup being typed in")
        launcher.finishAll()
    }

    /// #2601 (QA q1592 n1): a failure that ends after the hide is stale too: no error line in the new show (it would
    /// read as a failure of something the user did not just do); the failure is still kept for the log.
    func testLateLaunchFailureFromAHiddenShowShowsNoErrorInTheNewShow() async {
        let source = FakeSource(["Code"])
        let launcher = ControlledLauncher()
        let model = await typed("code", source: source, launcher: launcher)
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        let launch = Task { await model.launch(shortcut) }
        let started = await settle { launcher.calls.count == 1 }
        XCTAssertTrue(started, "the launch did not start")
        model.reset()
        model.willShow()
        await model.update(query: "code")
        launcher.complete(0, code: 2)
        let result = await launch.value
        guard case .stale(let line) = result else {
            launcher.finishAll()
            return XCTFail("a late failure was not stale: \(result)")
        }
        XCTAssertTrue(line.contains("returned 2"), line)
        XCTAssertTrue(model.error == nil, "no error line in the new show")
        XCTAssertEqual(model.lines, ["> Code"])
        XCTAssertTrue((model.lastLaunchFailure ?? "").contains("returned 2"))
        launcher.finishAll()
    }

    /// #2601 (QA q1592 n1): a launch that hangs does not leave Enter dead after the popup hid: reset clears
    /// `launching`, Enter launches again in the next show, and the hung launch's late result does not clear the newer
    /// launch's flag (Enter stays blocked until the newer one ends).
    func testResetClearsLaunchingAndALateResultKeepsTheNewerLaunchsFlag() async {
        let source = FakeSource(["Code"])
        let launcher = ControlledLauncher()
        let model = await typed("code", source: source, launcher: launcher)
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        let hung = Task { await model.launch(shortcut) }
        let firstStarted = await settle { launcher.calls.count == 1 }
        XCTAssertTrue(firstStarted && model.launching, "the first launch did not start")
        model.reset()
        XCTAssertFalse(model.launching, "reset cleared the launching flag")
        model.willShow()
        await model.update(query: "code")
        XCTAssertEqual(model.action(for: .enter), .launch(shortcut), "Enter works in the next show")
        let newer = Task { await model.launch(shortcut) }
        let secondStarted = await settle { launcher.calls.count == 2 }
        XCTAssertTrue(secondStarted && model.launching, "the second launch did not start")
        launcher.complete(0, code: 42)
        let hungResult = await hung.value
        XCTAssertTrue(hungResult != .opened, "the hung launch's result is stale")
        XCTAssertTrue(model.launching, "the late result left the newer launch's flag set")
        XCTAssertEqual(model.action(for: .enter), LauncherAction.none)
        launcher.complete(1, code: 42)
        let newerResult = await newer.value
        XCTAssertEqual(newerResult, .opened)
        XCTAssertFalse(model.launching)
        launcher.finishAll()
    }

    /// #2600 (QA q1593 n1): a scan that hangs (an offline redirected folder) is never joined by a second one, however
    /// long it runs and whatever the clock says (#2601 gave it up after 30 s and started another, and each given-up
    /// walk kept a thread): shows an hour later and with the clock set back start nothing. When it finally returns,
    /// its entries are installed (it is the only scan), and the next stale show scans again.
    func testHungScanBlocksEveryNewScanAndInstallsWhenItEnds() async {
        let source = FakeSource([], gatedEach: true, script: [["Code"], ["Code", "Code Example"]])
        let clock = Clock()
        let model = makeModel(source, clock: clock)
        XCTAssertTrue(model.willShow(), "the first show scans")
        let firstStarted = await eventually { source.scans == 1 }
        XCTAssertTrue(firstStarted, "the first scan did not start")
        await model.update(query: "code")
        clock.now += 30
        XCTAssertFalse(model.willShow(), "a show at #2601's old deadline started a second scan")
        clock.now += 3600
        XCTAssertFalse(model.willShow(), "a show an hour on started a second scan")
        clock.now -= 7200
        XCTAssertFalse(model.willShow(), "a show with the clock set back started a second scan")
        XCTAssertFalse(model.warm())
        source.release(scan: 1)
        await model.waitForScan()
        XCTAssertEqual(source.scans, 1, "no scan started beside the hung one")
        XCTAssertEqual(source.maxConcurrent, 1)
        XCTAssertEqual(model.scanGeneration, 1, "the late scan's entries were installed")
        XCTAssertEqual(model.rows.map(\.title), ["Code"], "the late scan filled the rows of the query typed")
        // The clock is now before that scan's start: the next show scans again (the set-back rule of #2575).
        XCTAssertTrue(model.willShow())
        source.release(scan: 2)
        await model.waitForScan()
        XCTAssertEqual(source.scans, 2)
        await model.update(query: "code")
        XCTAssertEqual(model.rows.map(\.title), ["Code", "Code Example"])
    }

    /// #2605 (QA q1598 n3): a scan still running when a show comes 30 s or more after it started is logged once (no
    /// rescan starts while it runs, so it would otherwise go unseen); a show before 30 s, later shows and a clock set
    /// back log nothing more. The next scan that stalls is logged again.
    func testStalledScanIsLoggedOncePerScan() async {
        let source = FakeSource([], gatedEach: true, script: [["Code"], ["Code"]])
        let clock = Clock()
        let model = makeModel(source, clock: clock)
        var reports: [String] = []
        model.report = { reports.append($0) }
        XCTAssertTrue(model.willShow())
        clock.now += LauncherModel.scanStallAge - 1
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(reports, [], "logged before 30 s")
        clock.now += 1
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(reports.count, 1, "a scan running for 30 s was not logged")
        XCTAssertTrue(reports.first?.contains("Start menu scan") == true)
        clock.now += 3600
        XCTAssertFalse(model.willShow())
        clock.now -= 7200
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(reports.count, 1, "the same stalled scan was logged again")
        source.release(scan: 1)
        await model.waitForScan()
        XCTAssertTrue(model.willShow(), "the clock set back before the scan's start rescans")
        clock.now += LauncherModel.scanStallAge
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(reports.count, 2, "the second stalled scan was not logged")
        source.release(scan: 2)
        await model.waitForScan()
    }

    /// #2600 (QA q1593 n2): Enter's launch token is taken in the key handler itself (`LauncherEnterLaunch.start`),
    /// before its Task runs: an autorepeat Enter in the same turn launches nothing more, and an Esc (the popup hid)
    /// and a new show before the open ends make its result stale, never a hide of the new show.
    func testEnterLaunchTakesItsTokenBeforeTheTaskRuns() async {
        let source = FakeSource(["Code"])
        let launcher = ControlledLauncher()
        let model = await typed("code", source: source, launcher: launcher)
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        var results: [LauncherLaunchResult] = []
        let task = LauncherEnterLaunch.start(shortcut, model: model) { results.append($0) }
        // The same main-queue turn: no await between the key and these.
        XCTAssertTrue(model.launching, "launching was not set in the key handler")
        XCTAssertEqual(model.action(for: .enter), LauncherAction.none, "an autorepeat Enter would launch again")
        model.reset()  // Esc before the Task ran
        model.willShow()
        await model.update(query: "code")
        let started = await settle { launcher.calls.count == 1 }
        XCTAssertTrue(started, "the launch did not start")
        launcher.complete(0, code: 42)
        await task.value
        XCTAssertEqual(launcher.calls.count, 1)
        guard case .stale? = results.last else {
            launcher.finishAll()
            return XCTFail("the launch took the new show as its own: \(results)")
        }
        XCTAssertEqual(results.count, 1)
        launcher.finishAll()
    }

    /// Hiding empties the rows and the error but keeps the scan.
    func testResetEmptiesRowsAndKeepsTheScan() async {
        let source = FakeSource(["Code"])
        let model = makeModel(source)
        await shown(model)
        await model.update(query: "code")
        model.reset()
        XCTAssertTrue(model.rows.isEmpty && model.error == nil && model.selection == 0)
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(source.scans, 1)
    }

    /// The walk feeds the model end to end: a temp folder's shortcut is a row, and Enter launches that file.
    func testTempFolderCatalogFeedsTheModel() async throws {
        let root = try tempFolder()
        let file = root.appendingPathComponent("Example Editor.lnk", isDirectory: false)
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        let recorder = LaunchRecorder()
        let model = LauncherModel(currency: nil, apps: StartMenuCatalogSource(roots: { [root] }),
                                  open: { recorder.open($0) })
        await shown(model)
        await model.update(query: "example ed")
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        let launched = await model.launch(shortcut)
        XCTAssertEqual(launched, .opened)
        XCTAssertEqual(recorder.calls.map(\.lastPathComponent), ["Example Editor.lnk"])
    }

    /// The layout grows downward by one line per row and keeps the one-line popup's top.
    func testLayoutGrowsDownwardWithLines() {
        let work = LauncherRect(x: 0, y: 0, width: 1920, height: 1040)
        let one = LauncherLayout.make(workArea: work, dpi: 96)
        let three = LauncherLayout.make(workArea: work, dpi: 96, lines: 3)
        XCTAssertEqual(three.window, LauncherRect(x: 620, y: one.window.y, width: 680, height: 180))
        XCTAssertEqual(three.lines.count, 3)
        XCTAssertEqual(three.lines.last, LauncherRect(x: 12, y: 132, width: 656, height: 36))
        XCTAssertEqual(three.answer, one.answer)
        XCTAssertEqual(LauncherLayout.make(workArea: work, dpi: 96, lines: 50).lines.count, LauncherLayout.maxLines)
    }
}
