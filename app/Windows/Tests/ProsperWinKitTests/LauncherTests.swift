import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2574 (W5): the stored-combo mapping. Plain Swift; runs on the Mac and on the Windows runner.
final class WindowsHotKeyMappingTests: XCTestCase {
    private typealias Carbon = SettingsKeys.CarbonModifier
    private typealias Mod = WindowsHotKey.Modifier

    private func combo(_ keyCode: UInt32, _ modifiers: UInt32, _ display: String = "fake") -> SettingsKeys.HotKey {
        SettingsKeys.HotKey(keyCode: keyCode, carbonModifiers: modifiers, display: display)
    }

    /// Each Carbon modifier maps to its own Win32 flag: option Alt, shift Shift, control Ctrl, command Win.
    func testEachModifierMapsToItsWin32Flag() {
        let rows: [(UInt32, UInt32)] = [(Carbon.option, Mod.alt), (Carbon.shift, Mod.shift),
                                        (Carbon.control, Mod.control), (Carbon.command, Mod.win)]
        for (carbon, win32) in rows {
            XCTAssertEqual(WindowsHotKey.mapping(combo(0x00, carbon)),
                           WindowsHotKey(modifiers: win32, virtualKey: 0x41), "Carbon 0x\(String(carbon, radix: 16))")
        }
        let all = WindowsHotKey.mapping(combo(0x6F, Carbon.option | Carbon.shift | Carbon.control | Carbon.command))
        XCTAssertEqual(all, WindowsHotKey(modifiers: Mod.alt | Mod.shift | Mod.control | Mod.win, virtualKey: 0x7B))
        XCTAssertEqual(all?.display, "Ctrl+Alt+Shift+Win+F12")
    }

    /// Key codes by ANSI position: letters, digits, space, punctuation, a function key, an arrow.
    func testKeyCodesMapByPosition() {
        let rows: [(UInt32, UInt32)] = [(0x00, 0x41), (0x09, 0x56), (0x2E, 0x4D), (0x1D, 0x30), (0x12, 0x31),
                                        (0x31, 0x20), (0x29, 0xBA), (0x2C, 0xBF), (0x7A, 0x70), (0x5A, 0x83),
                                        (0x7E, 0x26), (0x24, 0x0D)]
        for (mac, vk) in rows {
            XCTAssertEqual(WindowsHotKey.virtualKey(forMacKeyCode: mac), vk, "kVK 0x\(String(mac, radix: 16))")
        }
    }

    /// The Mac's launcher default (Cmd+Space) would map to Win+Space, Windows' input-language switch: resolved, it
    /// gives Windows' own Alt+Space, with no report. Nothing stored gives the same.
    func testMacDefaultResolvesToAltSpaceNotWinSpace() {
        let macDefault = SettingsKeys.Defaults.launcherHotKey
        XCTAssertEqual(WindowsHotKey.mapping(macDefault), WindowsHotKey(modifiers: Mod.win, virtualKey: 0x20),
                       "the plain mapping of Cmd+Space is Win+Space, which is why it is never used")
        let fromMac = WindowsHotKey.resolve(stored: macDefault, macDefault: macDefault,
                                            windowsDefault: .launcherDefault, label: "Launcher")
        XCTAssertEqual(fromMac.hotKey, WindowsHotKey(modifiers: Mod.alt, virtualKey: 0x20))
        XCTAssertEqual(fromMac.hotKey.display, "Alt+Space")
        XCTAssertTrue(fromMac.problem == nil)
        let nothing = WindowsHotKey.resolve(stored: nil, macDefault: macDefault, windowsDefault: .launcherDefault,
                                            label: "Launcher")
        XCTAssertEqual(nothing.hotKey, .launcherDefault)
        XCTAssertTrue(nothing.problem == nil)
    }

    /// A user's own combo maps and is used, not the default.
    func testValidUserComboIsUsed() {
        let user = combo(0x25, Carbon.control | Carbon.option, "⌃⌥L")
        let resolved = WindowsHotKey.resolve(stored: user, macDefault: SettingsKeys.Defaults.launcherHotKey,
                                             windowsDefault: .launcherDefault, label: "Launcher")
        XCTAssertEqual(resolved.hotKey, WindowsHotKey(modifiers: Mod.control | Mod.alt, virtualKey: 0x4C))
        XCTAssertTrue(resolved.problem == nil)
    }

    /// An unmappable combo (an unknown key code, an unknown modifier bit, no modifier) falls back to the default and
    /// is reported with both combos named.
    func testUnmappableComboFallsBackAndIsReported() {
        let rows = [combo(0x3F, Carbon.option, "fn-key"), combo(0x00, Carbon.option | 0x0001, "odd-bit"),
                    combo(0x00, 0, "bare-A")]
        for stored in rows {
            XCTAssertTrue(WindowsHotKey.mapping(stored) == nil, stored.display)
            let resolved = WindowsHotKey.resolve(stored: stored, macDefault: SettingsKeys.Defaults.launcherHotKey,
                                                 windowsDefault: .launcherDefault, label: "Launcher")
            XCTAssertEqual(resolved.hotKey, .launcherDefault, stored.display)
            let problem = resolved.problem ?? ""
            XCTAssertTrue(problem.contains(stored.display) && problem.contains("Alt+Space"), problem)
        }
    }

    /// Windows' clipboard-history default is Alt+Shift+V.
    func testClipboardHistoryDefaultIsAltShiftV() {
        XCTAssertEqual(WindowsHotKey.clipboardHistoryDefault.display, "Alt+Shift+V")
    }
}

/// #2574: the hotkey registry over a recording fake system; no real hotkey is registered.
@MainActor
final class HotKeyRegistryTests: XCTestCase {
    final class FakeSystem: HotKeySystem {
        var calls: [String] = []
        /// The error the next register returns (nil: success).
        var registerError: UInt32?
        var unregisterError: UInt32?

        func register(id: Int32, modifiers: UInt32, virtualKey: UInt32) -> UInt32? {
            calls.append("register \(id) mods=0x\(String(modifiers, radix: 16)) vk=0x\(String(virtualKey, radix: 16))")
            return registerError
        }

        func unregister(id: Int32) -> UInt32? {
            calls.append("unregister \(id)")
            return unregisterError
        }
    }

    /// RegisterHotKey gets the combo's modifiers with MOD_NOREPEAT and its VK; WM_HOTKEY's id runs the action.
    func testBindRegistersWithNoRepeatAndHotKeyRunsTheAction() {
        let system = FakeSystem()
        let registry = HotKeyRegistry(system: system)
        var fired = 0
        XCTAssertTrue(registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") { fired += 1 })
        XCTAssertEqual(system.calls, ["register 1 mods=0x4001 vk=0x20"])
        XCTAssertTrue(registry.handleHotKey(wParam: 1))
        XCTAssertEqual(fired, 1)
        XCTAssertFalse(registry.handleHotKey(wParam: 2), "an unbound id runs nothing")
        XCTAssertFalse(registry.handleHotKey(wParam: UInt64.max), "IDHOT_SNAPWINDOW (-1) matches no id")
        XCTAssertEqual(fired, 1)
    }

    /// A combo another app holds (ERROR_HOTKEY_ALREADY_REGISTERED) is refused, reported by name, and not bound.
    func testAlreadyRegisteredIsReportedNotSilent() {
        let system = FakeSystem()
        system.registerError = HotKeyRegistry.errorAlreadyRegistered
        let registry = HotKeyRegistry(system: system)
        var reports: [String] = []
        registry.report = { reports.append($0) }
        XCTAssertFalse(registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") {})
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.last?.contains("Alt+Space") == true && reports.last?.contains("already registered") == true,
                      reports.last ?? "")
        XCTAssertEqual(registry.boundIds, [])
        XCTAssertFalse(registry.handleHotKey(wParam: 1))
    }

    /// Binding an id again (a changed combo) unregisters the old one first; unbindAll releases every id.
    func testRebindUnregistersFirstAndUnbindAllReleases() {
        let system = FakeSystem()
        let registry = HotKeyRegistry(system: system)
        registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") {}
        registry.bind(id: 1, hotKey: .clipboardHistoryDefault, label: "Launcher") {}
        registry.bind(id: 7, hotKey: .launcherDefault, label: "Other") {}
        registry.unbindAll()
        XCTAssertEqual(system.calls, ["register 1 mods=0x4001 vk=0x20", "unregister 1", "register 1 mods=0x4005 vk=0x56",
                                      "register 7 mods=0x4001 vk=0x20", "unregister 1", "unregister 7"])
        XCTAssertEqual(registry.boundIds, [])
    }

    /// An id outside RegisterHotKey's application range is refused before any call.
    func testIdOutsideTheApplicationRangeIsRefused() {
        let system = FakeSystem()
        let registry = HotKeyRegistry(system: system)
        var reports: [String] = []
        registry.report = { reports.append($0) }
        XCTAssertFalse(registry.bind(id: HotKeyRegistry.maxId + 1, hotKey: .launcherDefault, label: "x") {})
        XCTAssertFalse(registry.bind(id: -1, hotKey: .launcherDefault, label: "x") {})
        XCTAssertEqual(system.calls, [])
        XCTAssertEqual(reports.count, 2)
    }
}

/// #2574: the launcher's logic with no window: CommandRouterCore answers with no host and no currency step (no
/// network), Enter copies, Esc hides.
@MainActor
final class LauncherModelTests: XCTestCase {
    func testCalcAnswers() async {
        let model = LauncherModel(currency: nil)
        let answer = await model.update(query: "2+3")
        XCTAssertEqual(answer?.kind, .calc)
        XCTAssertEqual(answer?.value, "5")
        XCTAssertEqual(model.answer?.line, "= 5")
    }

    func testUnitAnswers() async {
        let model = LauncherModel(currency: nil)
        let answer = await model.update(query: "1 km to m")
        XCTAssertEqual(answer?.kind, .unit)
        XCTAssertEqual(answer?.value, "1000 m")
    }

    func testEmojiAnswers() async {
        let model = LauncherModel(currency: nil)
        let answer = await model.update(query: ":smile")
        XCTAssertEqual(answer?.kind, .emoji)
        XCTAssertEqual(answer?.value, "😄")
    }

    func testEmptyQueryHasNoAnswer() async {
        let model = LauncherModel(currency: nil)
        let empty = await model.update(query: "")
        let blank = await model.update(query: "   ")
        XCTAssertTrue(empty == nil && blank == nil && model.answer == nil)
        XCTAssertEqual(model.action(for: .enter), LauncherAction.none, "Enter with no answer stays open")
    }

    func testUnknownQueryHasNoAnswer() async {
        let model = LauncherModel(currency: nil)
        let answer = await model.update(query: "hello example world")
        XCTAssertTrue(answer == nil && model.answer == nil)
    }

    /// Enter copies the answer's value; Esc hides.
    func testEnterCopiesAndEscapeHides() async {
        let model = LauncherModel(currency: nil)
        await model.update(query: "6*7")
        XCTAssertEqual(model.action(for: .enter), .copy("42"))
        XCTAssertEqual(model.action(for: .escape), .hide)
    }

    /// A new query clears the old answer at once, so Enter never copies an answer for text no longer typed; reset
    /// (the popup hid) empties the model.
    func testNewQueryClearsTheOldAnswerAndResetEmpties() async {
        let model = LauncherModel(currency: nil)
        await model.update(query: "2+3")
        var changes = 0
        model.onChange = { changes += 1 }
        await model.update(query: "hello example world")
        XCTAssertTrue(model.answer == nil)
        XCTAssertEqual(changes, 1)
        await model.update(query: "2+3")
        model.reset()
        XCTAssertTrue(model.answer == nil && model.query.isEmpty)
    }
}

/// #2574: Enter's copy goes through the clipboard listener's copy-back when there is one (so its own update records
/// nothing), else a plain write on the source. Fake sources only; the real clipboard is never touched.
@MainActor
final class LauncherCopyTests: XCTestCase {
    func testCopyGoesThroughTheListenerCopyBack() throws {
        let source = ClipboardListenerTests.FakeSource()
        let store = ClipboardStore(dir: try tempFolder(), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 500 })
        let listener = ClipboardListener(source: source, store: store)
        XCTAssertTrue(listener.start())
        let plain = ClipboardListenerTests.FakeSource()
        XCTAssertTrue(LauncherCopy.copy("5", listener: listener, plain: plain))
        XCTAssertEqual(source.written, [.text("5")])
        XCTAssertEqual(plain.written, [], "the plain source is not used when there is a listener")
        let update = listener.clipboardDidUpdate()
        XCTAssertTrue(update != nil && update?.record == nil, "Prosper's own copy was recorded")
        XCTAssertEqual(store.items.count, 0)
    }

    func testCopyWithoutListenerWritesPlainly() {
        let plain = ClipboardListenerTests.FakeSource()
        XCTAssertTrue(LauncherCopy.copy("5", listener: nil, plain: plain))
        XCTAssertEqual(plain.written, [.text("5")])
        XCTAssertEqual(plain.opens, plain.closes)
        plain.busyOpens = 1
        XCTAssertFalse(LauncherCopy.copy("6", listener: nil, plain: plain), "a busy clipboard is a failed copy")
        XCTAssertEqual(plain.written.count, 1)
    }

    /// #2598 (q1556 own writes): the plain copy sets every own-write format in the same open section, after the text,
    /// so a launcher copy stays out of Win+V history and the cloud clipboard.
    func testPlainCopySetsTheOwnWriteFormats() {
        let plain = ClipboardListenerTests.FakeSource()
        var reports: [String] = []
        XCTAssertTrue(LauncherCopy.copy("5", listener: nil, plain: plain, report: { reports.append($0) }))
        XCTAssertEqual(plain.written, [.text("5")])
        XCTAssertEqual(plain.dataSets.map(\.name), ClipboardListener.ownWriteFormats.map(\.name))
        XCTAssertEqual(plain.dataSets.map(\.bytes), ClipboardListener.ownWriteFormats.map(\.bytes))
        let ownSets = ClipboardListener.ownWriteFormats.map { "set:" + $0.name }
        XCTAssertEqual(plain.calls.filter { $0 != "seq" }, ["open", "write"] + ownSets + ["close"])
        XCTAssertEqual(reports, [])
    }

    /// #2598 (q1588 n4): an own-write format that does not set is reported by name; the copy still counts.
    func testFailedOwnWriteFormatIsReportedByName() {
        let plain = FormatRefusingSource(refusing: [ClipboardListener.canUploadToCloudFormat])
        var reports: [String] = []
        XCTAssertTrue(LauncherCopy.copy("5", listener: nil, plain: plain, report: { reports.append($0) }))
        XCTAssertEqual(plain.written, [.text("5")])
        XCTAssertEqual(reports.count, 1)
        let line = reports.last ?? ""
        XCTAssertTrue(line.contains(ClipboardListener.canUploadToCloudFormat), line)
        XCTAssertFalse(line.contains(ClipboardListener.excludeFormat), line)
        XCTAssertEqual(plain.closes, 1)
    }

    /// A clipboard that writes and refuses the named formats; nothing else of it is read by the copy.
    final class FormatRefusingSource: ClipboardSource {
        let refusing: Set<String>
        var written: [ClipboardContent] = []
        var closes = 0

        init(refusing: Set<String>) {
            self.refusing = refusing
        }

        func sequenceNumber() -> Int { 1 }
        func addListener() -> Bool { true }
        func removeListener() {}
        func open() -> Bool { true }
        func close() { closes += 1 }
        func hasFormat(named name: String) -> Bool { false }
        func dword(named name: String) -> UInt32? { nil }
        func ownerExeName() -> String? { nil }
        func files() -> [String] { [] }
        func textByteCount() -> Int? { nil }
        func text(maxUnits: Int) -> String? { nil }
        func write(_ content: ClipboardContent) -> Bool {
            written.append(content)
            return true
        }
        func setData(named name: String, bytes: [UInt8]) -> Bool { !refusing.contains(name) }
        func pause(milliseconds: Int) {}
    }
}

/// #2598 (QA q1583 n2): the popup's activation at show, with no window: a refused SetForegroundWindow reports and
/// then hides the popup; an accepted one does neither.
@MainActor
final class LauncherActivationTests: XCTestCase {
    func testRefusedForegroundAtShowHidesAndReports() {
        var events: [String] = []
        let activated = LauncherActivation.activate({ events.append("foreground"); return false },
                                                    hide: { events.append("hide") },
                                                    report: { events.append("report: " + $0) })
        XCTAssertFalse(activated)
        XCTAssertEqual(events, ["foreground", "report: " + LauncherActivation.refusedReport, "hide"])
        XCTAssertTrue(LauncherActivation.refusedReport.contains("SetForegroundWindow refused"))
    }

    func testAcceptedForegroundKeepsThePopup() {
        var events: [String] = []
        let activated = LauncherActivation.activate({ events.append("foreground"); return true },
                                                    hide: { events.append("hide") },
                                                    report: { events.append("report: " + $0) })
        XCTAssertTrue(activated)
        XCTAssertEqual(events, ["foreground"])
    }
}

/// #2601 (QA q1592 n1): the popup's part of a launch's end, with no window: an open hides, a failure is reported
/// and the popup stays, a stale result (its show was hidden) is only logged and never hides the popup shown now.
@MainActor
final class LauncherLaunchEndTests: XCTestCase {
    private func events(for result: LauncherLaunchResult) -> [String] {
        var events: [String] = []
        LauncherLaunchEnd.apply(result, hide: { events.append("hide") }, report: { events.append("report: " + $0) })
        return events
    }

    func testOpenedHides() {
        XCTAssertEqual(events(for: .opened), ["hide"])
    }

    func testFailedReportsAndStays() {
        XCTAssertEqual(events(for: .failed("Could not open Example")), ["report: launcher: Could not open Example"])
    }

    func testStaleOnlyLogs() {
        XCTAssertEqual(events(for: .stale("launcher: a launch from an earlier show ended")),
                       ["report: launcher: a launch from an earlier show ended"])
    }
}

/// #2574: the popup's geometry, plain arithmetic.
final class LauncherLayoutTests: XCTestCase {
    func testLayoutAt96And192Dpi() {
        let work = LauncherRect(x: 0, y: 0, width: 1920, height: 1040)
        let one = LauncherLayout.make(workArea: work, dpi: 96)
        XCTAssertEqual(one.window, LauncherRect(x: 620, y: 206, width: 680, height: 108))
        XCTAssertEqual(one.edit, LauncherRect(x: 12, y: 12, width: 656, height: 36))
        XCTAssertEqual(one.answer, LauncherRect(x: 12, y: 60, width: 656, height: 36))
        XCTAssertEqual(one.fontHeight, -20)
        let two = LauncherLayout.make(workArea: LauncherRect(x: 1920, y: 0, width: 3840, height: 2080), dpi: 192)
        XCTAssertEqual(two.window, LauncherRect(x: 1920 + 1240, y: 412, width: 1360, height: 216))
        XCTAssertEqual(two.fontHeight, -40)
    }

    /// A narrow work area narrows the popup; DPI 0 (GetDpiForWindow failed) reads as 96.
    func testNarrowWorkAreaAndZeroDpi() {
        let layout = LauncherLayout.make(workArea: LauncherRect(x: 0, y: 0, width: 400, height: 300), dpi: 0)
        XCTAssertEqual(layout.window.width, 368)
        XCTAssertEqual(layout.window.x, 16)
        XCTAssertEqual(layout.fontHeight, -20)
    }
}
