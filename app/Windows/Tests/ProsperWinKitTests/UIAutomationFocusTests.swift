import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// The scripted UI Automation probe: answers `answer`, counts the asks, and can run `during` inside the ask (a focus
/// event delivered while the COM call waits).
final class FakeFocusedElementProbe: FocusedElementProbe {
    var answer: PasswordProbeAnswer
    var asks = 0
    var during: (() -> Void)?

    init(_ answer: PasswordProbeAnswer) {
        self.answer = answer
    }

    func focusedElementIsPassword() -> PasswordProbeAnswer {
        asks += 1
        if let during {
            self.during = nil
            during()
        }
        return answer
    }
}

/// A UI Automation call that does not answer: blocks inside the ask until `release` is signalled, or `bound` passed (so
/// no row, and no mutant, can hang the run), then answers `answer`.
final class BlockingFocusedElementProbe: FocusedElementProbe, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let answer: PasswordProbeAnswer
    private let bound: TimeInterval
    private let lock = NSLock()
    private var count = 0

    init(_ answer: PasswordProbeAnswer, bound: TimeInterval = 3) {
        self.answer = answer
        self.bound = bound
    }

    var asks: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func focusedElementIsPassword() -> PasswordProbeAnswer {
        lock.lock()
        count += 1
        lock.unlock()
        entered.signal()
        _ = release.wait(timeout: .now() + bound)
        return answer
    }
}

/// #2590 (W9b): the UI Automation password check with a fake probe, a scripted foreground and a fake FocusWatchThread
/// loop. No COM, no WinEvent hook, no keyboard hook: these rows run on the Mac as well as on the Windows runner.
@MainActor
final class UIAutomationFocusTests: XCTestCase {
    nonisolated static let window: UInt = 0x100
    nonisolated static let pid: UInt32 = 4242
    nonisolated static let normal = FocusVerdict.Context(processOpened: true, elevated: false, onDefaultDesktop: true)
    nonisolated static let notepad = ProcessFactsCache.Facts(opened: true, exe: "notepad.exe", elevated: false)

    /// One focus event on `window` evaluated with `answer` under `context`; returns the watch (its cell).
    func evaluated(_ answer: PasswordProbeAnswer, context: FocusVerdict.Context = UIAutomationFocusTests.normal,
                   probe: FakeFocusedElementProbe? = nil) -> FocusWatch {
        let watch = FocusWatch()
        watch.attach(probe: probe ?? FakeFocusedElementProbe(answer), context: { context })
        watch.focusEvent(window: Self.window, pid: Self.pid)
        return watch
    }

    /// The reading `Win32Focus.read` would build for the evaluated window: a browser page (no classic edit) unless
    /// `classic` says otherwise.
    func reading(_ watch: FocusWatch, classic: FocusSecurity = .unknown,
                 process: ProcessFactsCache.Facts = UIAutomationFocusTests.notepad,
                 windowClass: String? = "chrome_widgetwin_1") -> FocusReading {
        SecureFocus.reading(focusWindow: Self.window, pid: Self.pid, windowClass: windowClass, classic: classic,
                            process: process, automation: watch)
    }

    // MARK: - The answer

    func testVariantDecodingOnlyAVTBoolIsAnAnswer() {
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: 0, variantType: 11, boolValue: 0), .isPassword(false))
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: 0, variantType: 11, boolValue: -1), .isPassword(true))
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: 0, variantType: 11, boolValue: 1), .isPassword(true))
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: 0, variantType: 0, boolValue: 0), .empty, "VT_EMPTY")
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: 0, variantType: 13, boolValue: 0), .empty,
                       "UIA's not-supported value is a VT_UNKNOWN")
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: PasswordProbeAnswer.eFail, variantType: 11, boolValue: 0),
                       .failed(PasswordProbeAnswer.eFail), "a failed call's VARIANT is not read")
        XCTAssertEqual(PasswordProbeAnswer.decode(hresult: PasswordProbeAnswer.uiaTimeout, variantType: 11,
                                                  boolValue: 0), .timedOut)
    }

    // MARK: - Only a definite VARIANT_FALSE is notSecure

    func testVariantFalseGivesNotSecure() {
        let watch = evaluated(.isPassword(false))
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .notSecure)
        XCTAssertEqual(reading(watch).security, .notSecure, "a browser field UIA cleared does not expand")
    }

    func testVariantTrueGivesSecure() {
        let watch = evaluated(.isPassword(true))
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .secure)
        XCTAssertTrue(reading(watch).security.readsAsSecure)
    }

    func testEmptyErrorAndTimeoutEachGiveSecure() {
        for answer: PasswordProbeAnswer in [.empty, .failed(PasswordProbeAnswer.eFail), .timedOut] {
            XCTAssertEqual(answer.control, .unknown, "\(answer)")
            let watch = evaluated(answer)
            XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .unknown,
                           "\(answer) was published")
            XCTAssertTrue(reading(watch).security.readsAsSecure, "\(answer) read as not secure")
        }
    }

    func testElevatedWindowGivesSecureEvenOnADefiniteFalse() {
        let elevated = FocusVerdict.Context(processOpened: true, elevated: true, onDefaultDesktop: true)
        XCTAssertEqual(evaluated(.isPassword(false), context: elevated).verdict(window: Self.window, pid: Self.pid)
            .security, .secure)
        let closed = FocusVerdict.Context(processOpened: false, elevated: nil, onDefaultDesktop: true)
        XCTAssertEqual(evaluated(.isPassword(false), context: closed).verdict(window: Self.window, pid: Self.pid)
            .security, .secure)
        let silent = FocusVerdict.Context(processOpened: true, elevated: nil, onDefaultDesktop: true)
        XCTAssertEqual(evaluated(.isPassword(false), context: silent).verdict(window: Self.window, pid: Self.pid)
            .security, .unknown)
        // The reading applies the process rule again: an elevated foreground reads secure whatever the cell holds.
        let cleared = evaluated(.isPassword(false))
        let admin = ProcessFactsCache.Facts(opened: true, exe: "notepad.exe", elevated: true)
        XCTAssertEqual(reading(cleared, process: admin).security, .secure)
    }

    func testSecureDesktopGivesSecureWithoutAskingUIA() {
        let probe = FakeFocusedElementProbe(.isPassword(false))
        let winlogon = FocusVerdict.Context(processOpened: true, elevated: false, onDefaultDesktop: false)
        let watch = evaluated(.isPassword(false), context: winlogon, probe: probe)
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .secure)
        XCTAssertEqual(probe.asks, 0, "UIA was asked on the secure desktop")
    }

    // MARK: - The focus generation

    func testAFocusChangeNotYetEvaluatedReadsSecure() {
        let watch = evaluated(.isPassword(false))
        let first = watch.verdict(window: Self.window, pid: Self.pid)
        XCTAssertEqual(first.security, .notSecure)
        let next = watch.cell.focusMoved()
        let now = watch.verdict(window: Self.window, pid: Self.pid)
        XCTAssertEqual(now.generation, next)
        XCTAssertNotEqual(now.generation, first.generation)
        XCTAssertEqual(now.security, .unknown, "a cleared verdict outlived the focus event after it")
    }

    func testAVerdictIsOnlyForItsWindowAndPid() {
        let watch = evaluated(.isPassword(false))
        XCTAssertEqual(watch.verdict(window: 0x200, pid: Self.pid).security, .unknown, "another HWND")
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid + 1).security, .unknown, "another process")
        let none = FocusWatch()
        none.attach(probe: FakeFocusedElementProbe(.isPassword(false)), context: { Self.normal })
        none.focusEvent(window: 0, pid: Self.pid)
        XCTAssertEqual(none.verdict(window: 0, pid: Self.pid).security, .unknown, "no focus window")
    }

    /// A focus event delivered while UIA is asked about the previous one (the COM call pumps messages): the earlier
    /// evaluation is superseded and never published; only the later one counts.
    func testAnEvaluationSupersededByALaterFocusEventIsNotKept() {
        let watch = FocusWatch()
        let probe = FakeFocusedElementProbe(.isPassword(false))
        watch.attach(probe: probe, context: { Self.normal })
        probe.during = {
            probe.answer = .empty
            watch.focusEvent(window: 0x200, pid: Self.pid)
            probe.answer = .isPassword(false)
        }
        watch.focusEvent(window: Self.window, pid: Self.pid)
        XCTAssertEqual(probe.asks, 2)
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .unknown,
                       "the earlier element's answer was published after a later focus event")
        XCTAssertEqual(watch.verdict(window: 0x200, pid: Self.pid).security, .unknown)

        let stale = FocusVerdictCache()
        let old = stale.focusMoved()
        _ = stale.focusMoved()
        stale.record(generation: old, window: Self.window, pid: Self.pid, verdict: .notSecure)
        XCTAssertEqual(stale.lookup(window: Self.window, pid: Self.pid).security, .unknown)
    }

    func testAMovedFocusGenerationAtInjectionDropsTheExpansionAndTheTriggerKey() {
        let rig = SnippetExpansionTests.Rig()
        rig.reading.focusGeneration = 1
        XCTAssertEqual(rig.type(";st").last, true)
        // Another field of the same HWND took the focus before the send (a browser page): same window, same exe.
        rig.reading.focusGeneration = 2
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty, "injected, or typed the trigger back, into another element")
        XCTAssertEqual(rig.reports.count, 1)

        var matched = SnippetExpansionTests.field
        matched.focusGeneration = 1
        var moved = matched
        moved.focusGeneration = 2
        XCTAssertFalse(WindowsSnippetKeyboard.mayInject(matched: matched, now: moved))
        XCTAssertFalse(WindowsSnippetKeyboard.isSameField(matched: matched, now: moved))
        XCTAssertTrue(WindowsSnippetKeyboard.mayInject(matched: matched, now: matched))
    }

    /// The router compares the generation on its next key (the FocusWatchThread never touches the router).
    func testAMovedFocusGenerationBetweenKeysClearsTheBuffer() {
        let rig = SnippetExpansionTests.Rig()
        rig.type(";s")
        rig.reading.focusGeneration = 1
        XCTAssertEqual(rig.type("t"), [false], "a keyword completed across two elements of one HWND")
        XCTAssertEqual(rig.type(";st").last, true)
    }

    // MARK: - The classic check and terminals

    func testESPasswordWinsOverUIAFalse() {
        XCTAssertEqual(SecureFocus.control(classic: .secure, automation: .notSecure), .secure)
        XCTAssertEqual(SecureFocus.control(classic: .notSecure, automation: .secure), .secure)
        XCTAssertEqual(SecureFocus.control(classic: .notSecure, automation: .unknown), .notSecure, "the fast path")
        XCTAssertEqual(SecureFocus.control(classic: .unknown, automation: .notSecure), .notSecure)
        XCTAssertEqual(SecureFocus.control(classic: .unknown, automation: .unknown), .unknown)
        let cleared = evaluated(.isPassword(false))
        XCTAssertEqual(reading(cleared, classic: .secure, windowClass: "edit").security, .secure,
                       "UIA turned a positive ES_PASSWORD into not secure")
        XCTAssertEqual(reading(FocusWatch(), classic: .notSecure, windowClass: "edit").security, .notSecure,
                       "the classic edit without ES_PASSWORD needs no UIA answer")
    }

    /// The accepted limit: a terminal never reports IsPassword, so UIA may clear it; the foreground exe list and the
    /// console window classes keep it out anyway.
    func testATerminalExeGivesSecureEvenWhenUIASaysNo() {
        let cleared = evaluated(.isPassword(false))
        let terminal = ProcessFactsCache.Facts(opened: true, exe: "windowsterminal.exe", elevated: false)
        let rig = SnippetExpansionTests.Rig()
        rig.reading = reading(cleared, process: terminal, windowClass: "cascadia_hosting_window_class")
        XCTAssertEqual(rig.type(";st").last, false, "expanded in Windows Terminal")
        let conhost = ProcessFactsCache.Facts(opened: true, exe: "conhost.exe", elevated: false)
        rig.reading = reading(cleared, process: conhost, windowClass: "notepad")
        XCTAssertEqual(rig.type(";st").last, false, "expanded in a console")
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty)
    }

    // MARK: - QA q1586 ride notes

    /// n1: the probe reads the focus now, so when hwndFocus is no longer the event's window after it, the verdict is
    /// unknown (reads secure), even on a definite VARIANT_FALSE; with hwndFocus still the event's window it stands.
    func testAProbeWhoseFocusWindowMovedRecordsUnknown() {
        let moved = FocusWatch()
        let probe = FakeFocusedElementProbe(.isPassword(false))
        moved.attach(probe: probe, context: { Self.normal }, focusWindowNow: { 0x200 })
        moved.focusEvent(window: Self.window, pid: Self.pid)
        XCTAssertEqual(probe.asks, 1)
        XCTAssertEqual(moved.verdict(window: Self.window, pid: Self.pid).security, .unknown,
                       "a verdict was published for an element the focus had left")
        XCTAssertEqual(moved.verdict(window: 0x200, pid: Self.pid).security, .unknown)
        XCTAssertTrue(reading(moved).security.readsAsSecure)

        let still = FocusWatch()
        still.attach(probe: FakeFocusedElementProbe(.isPassword(false)), context: { Self.normal },
                     focusWindowNow: { Self.window })
        still.focusEvent(window: Self.window, pid: Self.pid)
        XCTAssertEqual(still.verdict(window: Self.window, pid: Self.pid).security, .notSecure)

        // The re-read comes after the probe: a focus that moves during the probe counts.
        let during = FocusWatch()
        let late = FakeFocusedElementProbe(.isPassword(false))
        var focusNow = Self.window
        late.during = { focusNow = 0x300 }
        during.attach(probe: late, context: { Self.normal }, focusWindowNow: { focusNow })
        during.focusEvent(window: Self.window, pid: Self.pid)
        XCTAssertEqual(during.verdict(window: Self.window, pid: Self.pid).security, .unknown,
                       "hwndFocus was read before the probe, not after it")
    }

    /// n3: a reading whose (focus window, pid) never matches the evaluated key logs one line per new foreground window,
    /// never per key; a matching reading or an unevaluated generation logs nothing. The reading stays secure.
    func testAnUnmatchedFocusKeyIsLoggedOncePerForegroundWindow() {
        let watch = evaluated(.isPassword(false))
        let diagnostic = FocusKeyDiagnostic()
        let lines = LineBox()
        diagnostic.report = { lines.add($0) }
        func read(_ window: UInt, pid: UInt32 = Self.pid, foreground: UInt) -> FocusReading {
            SecureFocus.reading(focusWindow: window, pid: pid, windowClass: "applicationframewindow", classic: .unknown,
                                process: Self.notepad, automation: watch, diagnostic: diagnostic,
                                foreground: foreground)
        }
        for _ in 0..<3 { XCTAssertTrue(read(0x300, foreground: 0x900).security.readsAsSecure) }
        XCTAssertEqual(lines.count, 1, "logged per key, not per foreground window")
        let line = lines.last ?? ""
        XCTAssertTrue(line.contains("0x100") && line.contains("0x300") && line.contains("notepad.exe"), line)
        _ = read(0x300, foreground: 0x901)
        _ = read(0x300, foreground: 0x901)
        XCTAssertEqual(lines.count, 2, "a new foreground window was not logged")
        _ = read(Self.window, pid: Self.pid + 1, foreground: 0x902)
        _ = read(Self.window, pid: Self.pid + 1, foreground: 0x902)
        XCTAssertEqual(lines.count, 3, "another pid in the same window was not logged")
        XCTAssertEqual(read(Self.window, foreground: 0x903).security, .notSecure)
        XCTAssertEqual(lines.count, 3, "a matching reading was logged")
        _ = watch.cell.focusMoved()
        _ = read(0x300, foreground: 0x904)
        XCTAssertEqual(lines.count, 3, "a generation not evaluated yet was logged as unmatched")
        _ = SecureFocus.reading(focusWindow: 0x300, pid: Self.pid, windowClass: nil, classic: .unknown,
                                process: Self.notepad, automation: evaluated(.isPassword(false)))
        XCTAssertEqual(lines.count, 3, "a reading with no diagnostic logged")
    }

    /// #2603 (QA q1594 n3): the first key at a foreground switch can beat the focus event, so one non-matching reading
    /// logs nothing; the second of the same foreground in a row does. A matching reading, or a reading of another
    /// foreground, in between starts the count again; a foreground already logged is not logged again.
    func testOnlyTheSecondMismatchOfTheSameForegroundInARowIsLogged() {
        let diagnostic = FocusKeyDiagnostic()
        let lines = LineBox()
        diagnostic.report = { lines.add($0) }
        let stale: (window: UInt, pid: UInt32)? = (window: Self.window, pid: Self.pid)
        func note(_ foreground: UInt, _ unmatched: (window: UInt, pid: UInt32)?) -> Bool {
            diagnostic.note(foreground: foreground, unmatched: unmatched, focusWindow: 0x300, pid: Self.pid,
                            exe: "notepad.exe")
        }
        XCTAssertEqual(FocusKeyDiagnostic.missesBeforeReport, 2)
        XCTAssertFalse(note(0x900, stale), "the first mismatch at a foreground switch was logged")
        XCTAssertFalse(note(0x900, nil))
        XCTAssertFalse(note(0x900, stale), "a mismatch after a matching reading counted the one before it")
        XCTAssertEqual(lines.count, 0)
        XCTAssertFalse(note(0x910, stale))
        XCTAssertFalse(note(0x911, stale))
        XCTAssertFalse(note(0x910, stale), "a mismatch of another foreground in between did not restart the count")
        XCTAssertEqual(lines.count, 0)
        XCTAssertTrue(note(0x920, stale) == false && note(0x920, stale), "two mismatches in a row were not logged")
        XCTAssertEqual(lines.count, 1)
        XCTAssertFalse(note(0x920, stale))
        XCTAssertFalse(note(0x920, stale), "a logged foreground was logged again")
        XCTAssertEqual(lines.count, 1)
    }

    /// n3: an evaluation that came back unknown keeps its key, so a mismatch is still told apart from no evaluation;
    /// a superseded generation's key is dropped.
    func testTheEvaluatedKeyIsKeptForAnUnknownVerdict() {
        let cell = FocusVerdictCache()
        let generation = cell.focusMoved()
        cell.record(generation: generation, window: Self.window, pid: Self.pid, verdict: .unknown)
        XCTAssertEqual(cell.lookup(window: Self.window, pid: Self.pid).security, .unknown)
        XCTAssertEqual(cell.unmatchedKey(window: 0x300, pid: Self.pid)?.window, Self.window)
        XCTAssertTrue(cell.unmatchedKey(window: Self.window, pid: Self.pid) == nil, "a matching key read as unmatched")
        let stale = cell.focusMoved()
        cell.record(generation: stale - 1, window: Self.window, pid: Self.pid, verdict: .notSecure)
        XCTAssertTrue(cell.unmatchedKey(window: 0x300, pid: Self.pid) == nil, "a superseded evaluation's key was kept")
    }

    /// n2: VariantClear runs whatever GetCurrentPropertyValue returned (Windows-only code, so its source is checked).
    func testVariantClearIsUnconditional() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources").appendingPathComponent("ProsperWinKit")
            .appendingPathComponent("UIAutomationFocus.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let clears = lines.filter { $0.contains("variantClear(variant)") }
        XCTAssertEqual(clears, ["_ = variantClear(variant)"], "VariantClear is missing or behind a condition")
    }

    // MARK: - The FocusWatchThread (#2590 r2: UI Automation off the keyboard hook's thread)

    /// A FocusWatchThread on `watch` whose loop evaluates one focus event on `window` and signals `evaluated`, then
    /// waits for its quit (bounded). Its start attaches `probe`, and marks the thread in `record`.
    nonisolated static func watchThread(_ watch: FocusWatch, probe: BlockingFocusedElementProbe, record: ThreadRecord,
                                        evaluated: DispatchSemaphore) -> FocusWatchThread {
        let quit = DispatchSemaphore(value: 0)
        return FocusWatchThread.start(FocusWatchThread.Body(start: {
            record.mark("start")
            watch.attach(probe: probe, context: { UIAutomationFocusTests.normal })
            return HookThread.Started(installed: true, error: 0, threadId: 9)
        }, loop: {
            record.mark("loop")
            watch.focusEvent(window: UIAutomationFocusTests.window, pid: UIAutomationFocusTests.pid)
            evaluated.signal()
            // Longer than the rows' 5 s stop bound, so a stop that never sends the quit cannot join.
            _ = quit.wait(timeout: .now() + 10)
        }, stop: {
            record.mark("stop")
            watch.detach()
        }, quit: { _ in quit.signal() }), timeout: 5)
    }

    /// The router and keyboard on the real composition `Win32Focus.read` uses (a browser page, `SecureFocus.reading`
    /// over `watch`), with a recorder in place of SendInput.
    func watchedRouter(_ watch: FocusWatch) -> (router: KeyboardHookRouter, keyboard: WindowsSnippetKeyboard,
                                                recorder: SyntheticKeyRecorder) {
        let recorder = SyntheticKeyRecorder()
        let focus: @MainActor () -> FocusReading = {
            SecureFocus.reading(focusWindow: Self.window, pid: Self.pid, windowClass: "chrome_widgetwin_1",
                                classic: .unknown, process: Self.notepad, automation: watch)
        }
        let keyboard = WindowsSnippetKeyboard(send: { recorder.send($0) }, schedule: { recorder.schedule($0) },
                                              focus: focus)
        let library = WindowsSnippetLibrary(read: { Data(SnippetExpansionTests.json.utf8) })
        let router = WindowsSnippets.router(library: library,
                                            preferences: WindowsSnippetPreferences(autoExpandActive: true),
                                            keyboard: keyboard, focus: focus)
        return (router, keyboard, recorder)
    }

    func typeKeys(_ text: String, into router: KeyboardHookRouter) -> [Bool] {
        text.map { ch in
            router.handle(SnippetKeyEvent(virtualKey: SnippetExpansionTests.Rig.virtualKey(ch), typed: String(ch)))
        }
    }

    /// The UIA call blocks on the FocusWatchThread; the hook side (the router judging keys, as it does on the main
    /// queue while the low-level hook thread waits) reads the cell, so it answers at once, reads secure while the
    /// verdict is pending, never asks UIA itself, and expands once the definite VARIANT_FALSE is published.
    func testABlockedUIACallDoesNotBlockTheHookSideRead() {
        let watch = FocusWatch()
        let probe = BlockingFocusedElementProbe(.isPassword(false))
        let record = ThreadRecord()
        let evaluated = DispatchSemaphore(value: 0)
        let thread = Self.watchThread(watch, probe: probe, record: record, evaluated: evaluated)
        XCTAssertTrue(thread.isReady)
        XCTAssertEqual(probe.entered.wait(timeout: .now() + 5), .success, "the FocusWatchThread never asked UIA")
        let (router, keyboard, recorder) = watchedRouter(watch)

        let began = Date()
        let pending = typeKeys(";st", into: router)
        let elapsed = Date().timeIntervalSince(began)
        XCTAssertLessThan(elapsed, 1, "the hook-side read waited for the UIA call")
        XCTAssertEqual(pending, [false, false, false], "expanded while the verdict was pending")
        XCTAssertTrue(router.lastReading.security.readsAsSecure, "a pending verdict read as not secure")
        XCTAssertEqual(probe.asks, 1, "the hook side asked UI Automation itself")

        probe.release.signal()
        XCTAssertEqual(evaluated.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .notSecure)
        XCTAssertEqual(typeKeys(";st", into: router).last, true, "the cleared field did not expand once published")
        recorder.runPending()
        XCTAssertEqual(recorder.batches.count, 1)
        withExtendedLifetime(keyboard) {}

        XCTAssertTrue(thread.stop(timeout: 5), "the FocusWatchThread did not join")
        XCTAssertEqual(record.names, ["start", "loop", "stop"])
        XCTAssertEqual(record.onMain("loop"), false, "UIA was asked on the caller's thread")
        XCTAssertTrue(record.sameThread("start", "stop"), "COM would be torn down on another thread than set up")
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .unknown,
                       "a verdict outlived the FocusWatchThread")
    }

    /// The verdict of a focus event that a later one superseded while its UIA call was pending is not published for
    /// the later generation.
    func testAVerdictForAnOlderGenerationIsIgnored() {
        let watch = FocusWatch()
        let probe = BlockingFocusedElementProbe(.isPassword(false))
        let evaluated = DispatchSemaphore(value: 0)
        let thread = Self.watchThread(watch, probe: probe, record: ThreadRecord(), evaluated: evaluated)
        XCTAssertEqual(probe.entered.wait(timeout: .now() + 5), .success)
        let older = watch.verdict(window: Self.window, pid: Self.pid)
        XCTAssertEqual(older.security, .unknown)
        // The next focus event's generation (on Windows the FocusWatchThread moves it when that event is delivered).
        let newer = watch.cell.focusMoved()
        XCTAssertGreaterThan(newer, older.generation)
        probe.release.signal()
        XCTAssertEqual(evaluated.wait(timeout: .now() + 5), .success)
        let now = watch.verdict(window: Self.window, pid: Self.pid)
        XCTAssertEqual(now.generation, newer)
        XCTAssertEqual(now.security, .unknown, "the older generation's VARIANT_FALSE was published for the newer one")
        XCTAssertTrue(thread.stop(timeout: 5))
    }

    /// A FocusWatchThread that is not ready neither loops nor stops, and its stop returns at once; a stopped watch
    /// still moves the generation on a focus event, so nothing evaluated before it reads notSecure.
    func testAFocusWatchThatIsNotRunningReadsSecure() {
        let record = ThreadRecord()
        let refused = FocusWatchThread.start(FocusWatchThread.Body(start: {
            record.mark("start")
            return HookThread.Started(installed: false, error: 5, threadId: 9)
        }, loop: { record.mark("loop") }, stop: { record.mark("stop") }, quit: { _ in record.mark("quit") }),
                                             timeout: 5)
        XCTAssertFalse(refused.isReady)
        XCTAssertTrue(refused.stop(timeout: 5))
        XCTAssertEqual(record.names, ["start"], "a thread that was not ready looped, stopped or was sent a quit")

        let watch = evaluated(.isPassword(false))
        XCTAssertEqual(watch.verdict(window: Self.window, pid: Self.pid).security, .notSecure)
        watch.detach()
        let detached = watch.verdict(window: Self.window, pid: Self.pid)
        XCTAssertEqual(detached.security, .unknown, "a cleared verdict outlived the detach")
        watch.focusEvent(window: Self.window, pid: Self.pid)
        XCTAssertGreaterThan(watch.verdict(window: Self.window, pid: Self.pid).generation, detached.generation,
                             "a focus event with no evaluator did not move the generation")
    }

    /// One FocusWatchThread at a time: a second start keeps the running one; a stop that did not join in time (the
    /// loop still in an evaluation) leaves it lingering, and no new thread starts until it ended.
    func testARunnerStartsNoSecondThreadWhileTheStoppedOneHasNotEnded() {
        let record = ThreadRecord()
        let hold = DispatchSemaphore(value: 0)
        var bodies = 0
        let runner = FocusWatchRunner(startWait: 5, stopWait: 0.2, body: {
            bodies += 1
            let first = bodies == 1
            let quit = DispatchSemaphore(value: 0)
            return FocusWatchThread.Body(start: { HookThread.Started(installed: true, error: 0, threadId: 9) },
                                         loop: {
                                             // The first thread is in a slow UIA call when its quit arrives.
                                             if first { _ = hold.wait(timeout: .now() + 5) }
                                             _ = quit.wait(timeout: .now() + 5)
                                         },
                                         stop: { record.mark("stop") },
                                         quit: { _ in quit.signal() })
        })
        XCTAssertTrue(runner.start())
        XCTAssertTrue(runner.start())
        XCTAssertEqual(bodies, 1, "a second FocusWatchThread started next to the running one")
        XCTAssertFalse(runner.stop(), "joined a thread whose loop had not ended")
        XCTAssertFalse(runner.start(), "started a FocusWatchThread while the stopped one had not ended")
        XCTAssertEqual(bodies, 1)

        hold.signal()
        let deadline = Date().addingTimeInterval(5)
        var restarted = false
        while !restarted, Date() < deadline {
            restarted = runner.start()
            if !restarted { Thread.sleep(forTimeInterval: 0.01) }
        }
        XCTAssertTrue(restarted, "no FocusWatchThread started after the lingering one ended")
        XCTAssertEqual(bodies, 2)
        XCTAssertTrue(runner.stop())
        XCTAssertEqual(record.names, ["stop", "stop"])
    }

    /// The keyboard hook's thread makes no UI Automation or COM call (#2590 review r1): its install, loop and remove
    /// closures in KeyboardHook.swift name none of them, and the FocusWatchThread is started after that thread.
    func testTheKeyboardHookThreadMakesNoUIAutomationCall() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources").appendingPathComponent("ProsperWinKit")
            .appendingPathComponent("KeyboardHook.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        guard let start = text.range(of: "HookThread.start(timeout: installWait"),
              let end = text.range(of: "guard let started else", range: start.upperBound..<text.endIndex)
        else { return XCTFail("the hook thread's closures were not found in \(source.path)") }
        let closures = text[start.lowerBound..<end.lowerBound]
        for name in ["UIAutomationFocus", "FocusWatch", "CoInitializeEx", "CoCreateInstance", "SetWinEventHook",
                     "focusEvent"] {
            XCTAssertFalse(closures.contains(name), "the keyboard hook's thread calls \(name)")
        }
        XCTAssertTrue(text[end.lowerBound...].contains("UIAutomationFocus.startWatching()"),
                      "KeyboardHook.install does not start the FocusWatchThread")
        XCTAssertTrue(text.contains("UIAutomationFocus.stopWatching()"), "KeyboardHook.uninstall does not stop it")
    }
}

/// QA q1586 n3: the diagnostic's lines, collected from its @Sendable report.
final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return lines.count
    }

    var last: String? {
        lock.lock()
        defer { lock.unlock() }
        return lines.last
    }
}
