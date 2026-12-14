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

    /// A symbolic link to a folder is not followed (a link back to the root would loop). Mac only: creating a link on
    /// the Windows runner needs a privilege it may not have.
    func testFolderSymlinkIsNotFollowed() throws {
        #if os(Windows)
        throw XCTSkip("symbolic links need SeCreateSymbolicLinkPrivilege on Windows")
        #else
        let root = try tempFolder()
        let outside = try tempFolder("outside")
        try touch(outside, "Outside Example.lnk")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linked", isDirectory: true),
                                                   withDestinationURL: outside)
        try touch(root, "Inside Example.lnk")
        XCTAssertEqual(StartMenuCatalog.scan(roots: [root]).map(\.name), ["Inside Example"])
        #endif
    }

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
    final class FakeSource: AppCatalogSource {
        var entries: [AppEntry]
        private(set) var scans = 0

        init(_ names: [String]) {
            entries = names.map { AppEntry(name: $0, url: LauncherAppTests.shortcut($0), bundleId: nil) }
        }

        func scan() -> [AppEntry] {
            scans += 1
            return entries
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

    /// An exact app name ranks above a fuzzy (subsequence) one through ProsperCore's UnifiedRanker, whatever the
    /// catalog's order.
    func testExactAppNameRanksAboveFuzzy() async {
        let source = FakeSource(["Cool Old Device", "Code"])
        let model = makeModel(source)
        model.willShow()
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
        model.willShow()
        await model.update(query: "example")
        XCTAssertEqual(model.rows.count, LauncherModel.maxRows)
    }

    /// A command answer comes before the apps, in the Mac's order: the answer is the one row and Enter copies it.
    func testAnswerComesBeforeApps() async {
        let source = FakeSource(["2+3"])
        let model = makeModel(source)
        model.willShow()
        await model.update(query: "2+3")
        XCTAssertEqual(model.rows, [LauncherRow(kind: .answer, title: "= 5")])
        XCTAssertEqual(model.action(for: .enter), .copy("5"))
    }

    /// Enter on an app row records one launch of that row's shortcut; Down first moves to the next row.
    func testEnterOnAppRowLaunchesItsShortcutOnce() async {
        let source = FakeSource(["Code", "Cool Old Device"])
        let recorder = LaunchRecorder()
        let model = makeModel(source, recorder: recorder)
        model.willShow()
        await model.update(query: "code")
        XCTAssertEqual(model.action(for: .enter), .launch(Self.shortcut("Code")))
        model.moveSelection(by: 1)
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selection, 1, "Down stops at the last row")
        let action = model.action(for: .enter)
        XCTAssertEqual(action, .launch(Self.shortcut("Cool Old Device")))
        guard case .launch(let shortcut) = action else { return XCTFail("not a launch: \(action)") }
        XCTAssertTrue(model.launch(shortcut))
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
        model.willShow()
        await model.update(query: "code")
        var changes = 0
        model.onChange = { changes += 1 }
        XCTAssertFalse(model.launch(Self.shortcut("Code")))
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
        XCTAssertEqual(source.scans, 1)
        clock.now += 59
        XCTAssertFalse(model.willShow())
        XCTAssertEqual(source.scans, 1)
        source.entries.append(AppEntry(name: "Code Example", url: Self.shortcut("Code Example"), bundleId: nil))
        clock.now += 1
        XCTAssertTrue(model.willShow())
        XCTAssertEqual(source.scans, 2)
        await model.update(query: "code")
        XCTAssertEqual(model.rows.map(\.title), ["Code", "Code Example"], "the rescan's entries are used")
        clock.now -= 3600
        XCTAssertTrue(model.willShow())
        XCTAssertEqual(source.scans, 3)
    }

    /// Hiding empties the rows and the error but keeps the scan.
    func testResetEmptiesRowsAndKeepsTheScan() async {
        let source = FakeSource(["Code"])
        let model = makeModel(source)
        model.willShow()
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
        model.willShow()
        await model.update(query: "example ed")
        guard case .launch(let shortcut) = model.action(for: .enter) else { return XCTFail("no app row") }
        XCTAssertTrue(model.launch(shortcut))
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
