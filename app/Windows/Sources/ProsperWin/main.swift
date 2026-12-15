// Prosper for Windows (#2567, docs/windows-app-design.md section 6 row W2): the Win32 shell skeleton. A GUI-subsystem
// exe (no console window) with one UI thread: a message-only window, the message loop that also drains Swift's main
// queue (MessageLoop.swift), and a tray icon whose menu quits (Tray.swift).
//
//   Prosper.exe              runs the loop with the tray icon, (#2569) the clipboard listener, (#2577) the snippet
//                            keyboard hook, (#2574) the launcher hotkey and popup and (#2571) the clipboard history
//                            list on Alt+Shift+V until "Quit Prosper"; (#2579) settings.json in the data folder is
//                            read at launch and again when it changes (hotkeys rebind), and the tray toggles start at
//                            login (HKCU Run)
//   Prosper.exe --background the same; the Run value starts Prosper this way (#2579)
//   Prosper.exe --selftest   posts a WM_APP message to the loop's window, schedules a `Task { @MainActor in }` and a
//                            `DispatchQueue.main.async` block and checks all three ran on the loop thread; then
//                            (#2569) drains the main queue inside a simulated menu loop through the tray's pump
//                            (menuPumpSelfTest, not a word of its own), (#2568) creates the data folder and fetches the
//                            device key twice (dataKeySelfTest), (#2577) drives one snippet expansion through the
//                            hook's router onto a recorder, with no hook and no SendInput, and (#2590) starts and
//                            releases UI Automation (CUIAutomation8) on the loop thread, then starts the
//                            FocusWatchThread, waits for it to be ready and stops it (snippetSelfTest), and (#2569)
//                            captures a text from the real clipboard into a store and skips its own copy-back
//                            (clipboardSelfTest), and (#2574) answers "2+3" through the LauncherModel on the loop
//                            (no window), registers and unregisters Ctrl+Alt+Shift+F12 on the loop's window
//                            (hotKeySelfTest) and creates the launcher popup hidden and destroys it (popupSelfTest),
//                            and (#2571) builds the history list's model over a temp store of two rows, narrows it to
//                            one by search and presses Enter onto recorders (one copy, one tagged Ctrl+V batch to the
//                            remembered window; no real copy, restore or paste), then registers and unregisters
//                            Alt+Shift+V (taken by another app, error 1409: logged, passes) (historySelfTest), and
//                            (#2598) reads both Start-menu Programs folders through SHGetKnownFolderPath and scans
//                            them, capped (StartMenuCatalog.selfTest), and (#2572) puts a 4x3 DIB on the real
//                            clipboard, records it as a PNG image row through WIC and copies it back as PNG and
//                            CF_DIB (ClipboardImages.selfTest), and (#2595, QA q1575) loads WinSparkle.dll from the
//                            exe's folder, resolves its entry points and has it accept the EdDSA public key, with no
//                            win_sparkle_init (Updater.selfTest).
//                            When all of it passed it prints "selftest ok: message, mainactor, mainqueue, datakey,
//                            snippets, clipboard, launcher, history, apps, images, updater" and exits
//                            0, else (or after 10 s) it prints what did not, and exits 1. Output goes to the inherited
//                            stdout (Console in MessageLoop.swift); windows-core.yml redirects it to a file and checks
//                            the line.
//                            QA q1579 n5: --selftest is not side-effect free on the machine it runs on: its clipboard
//                            part (clipboardSelfTest) overwrites the real clipboard twice (the test text, then the
//                            copy-back), so whatever was on the clipboard before is gone. Run it on a CI runner or
//                            expect to lose the current clip.
//                            QA q1571 n2: a bare run (no PROSPER_DATA_ROOT) creates the real %LOCALAPPDATA%\Prosper
//                            data folder and its device.key (dataKeySelfTest). Set PROSPER_DATA_ROOT to a temp folder
//                            (CI sets it under RUNNER_TEMP) to keep the machine untouched.
//   Prosper.exe --selftest-updater <feed-url> <public-key>
//                            (#2615) WinSparkle's init, one check without UI against a local feed with no newer item,
//                            and its cleanup (Updater.checkSelfTest); prints "updater check ok: ..." and exits 0, else
//                            "updater check failed: ..." and 1. windows-core.yml serves the feed and runs it.
//
// Anything else prints the usage to stderr and exits 64. Nothing at top level awaits: an `await` here would make this
// an async main, whose thread parks in dispatch_main() and would never run the loop.
import Foundation

#if os(Windows)
import ProsperCore
import ProsperWinKit
import WinSDK

/// What ran, and on which thread. Written from the paths under test; locked so that a path that wrongly runs on
/// another thread is reported, not a data race. #2574: "launcher" is the LauncherModel's answer, awaited on the loop.
final class SelfTestRecord: @unchecked Sendable {
    static let names = ["message", "mainactor", "mainqueue", "launcher"]
    static let okLine = "selftest ok: message, mainactor, mainqueue, datakey, snippets, clipboard, launcher, history, apps, images, updater"
    private let lock = NSLock()
    private var threads: [String: DWORD] = [:]

    func mark(_ name: String) {
        let thread = GetCurrentThreadId()
        lock.lock()
        threads[name] = thread
        lock.unlock()
    }

    func snapshot() -> [String: DWORD] {
        lock.lock()
        defer { lock.unlock() }
        return threads
    }

    var allRan: Bool { snapshot().count == SelfTestRecord.names.count }
}

/// The self-test (see the header). Returns the exit code.
func runSelfTest() -> Int32 {
    guard let loop = MessageLoop() else {
        Console.error("selftest failed: the message-only window could not be created")
        return 1
    }
    Console.error("prosper: main-queue pump: " + (loop.pump.usesDispatchHandle ? "dispatch handle" : "RunLoop fallback"))
    let record = SelfTestRecord()
    let selfTestMessage = Win32.wmApp + 0x10
    let deadlineTimer: UINT_PTR = 1
    var timedOut = false

    loop.handlers[selfTestMessage] = { _, _ in record.mark("message") }
    loop.handlers[Win32.wmTimer] = { wParam, _ in
        if wParam == deadlineTimer {
            timedOut = true
            loop.quit(1)
        }
    }
    loop.onTurn = {
        if record.allRan { loop.quit(0) }
    }

    // The tray is exercised but not judged: a runner session may have no notification area.
    let tray = Tray.add(onQuit: { loop.quit(0) }, drainMainQueue: { loop.pump.drain() })
    Console.error("prosper: tray " + (tray == nil ? "unavailable" : "added"))

    Task { @MainActor in record.mark("mainactor") }
    DispatchQueue.main.async { record.mark("mainqueue") }
    // #2574: the launcher's logic with no window and no currency step (no network): "2+3" must answer 5.
    let launcherAnswer = SelfTestText()
    Task { @MainActor in
        launcherAnswer.value = await LauncherModel(currency: nil).update(query: "2+3")?.value
        record.mark("launcher")
    }
    guard loop.post(selfTestMessage) else {
        Console.error("selftest failed: PostMessageW failed, error \(GetLastError())")
        tray?.remove()
        return 1
    }
    if SetTimer(loop.hwnd, deadlineTimer, 10_000, nil) == 0 {
        Console.error("selftest failed: SetTimer failed, error \(GetLastError())")
        tray?.remove()
        return 1
    }

    let code = loop.run()
    let menuProblem = menuPumpSelfTest(tray: tray, loop: loop)
    tray?.remove()

    let ran = record.snapshot()
    var problems: [String] = []
    for name in SelfTestRecord.names {
        guard let thread = ran[name] else {
            problems.append("\(name) did not run" + (timedOut ? " within 10 s" : ""))
            continue
        }
        if thread != loop.threadId {
            problems.append("\(name) ran on thread \(thread), not the loop thread \(loop.threadId)")
        }
    }
    if let problem = dataKeySelfTest() { problems.append(problem) }
    if let problem = MainActor.assumeIsolated({ snippetSelfTest() }) { problems.append(problem) }
    if let menuProblem { problems.append(menuProblem) }
    let owner = Int(bitPattern: loop.hwnd)
    if let problem = MainActor.assumeIsolated({ clipboardSelfTest(owner: owner) }) { problems.append(problem) }
    if let problem = MainActor.assumeIsolated({ Win32Clipboard.delayedRenderSelfTest(log: { Console.error("prosper: " + $0) }) }) {
        problems.append(problem)
    }
    if ran["launcher"] != nil, launcherAnswer.value != "5" {
        problems.append("launcher: \"2+3\" answered \(launcherAnswer.value ?? "nothing"), expected 5")
    }
    if let problem = MainActor.assumeIsolated({ hotKeySelfTest(owner: owner) }) { problems.append(problem) }
    if let problem = MainActor.assumeIsolated({ popupSelfTest() }) { problems.append(problem) }
    if let problem = MainActor.assumeIsolated({ historySelfTest(owner: owner) }) { problems.append(problem) }
    if let problem = StartMenuCatalog.selfTest(log: { Console.error("prosper: \($0)") }) { problems.append(problem) }
    if let problem = MainActor.assumeIsolated({ ClipboardImages.selfTest(owner: owner, log: { Console.error("prosper: " + $0) }) }) {
        problems.append(problem)
    }
    if let problem = Updater.selfTest(log: { Console.error("prosper: " + $0) }) { problems.append(problem) }
    if code == 0, problems.isEmpty {
        Console.out(SelfTestRecord.okLine)
        return 0
    }
    if problems.isEmpty { problems.append("the loop ended with code \(code)") }
    Console.out("selftest failed: " + problems.joined(separator: "; "))
    return 1
}

/// #2615, `--selftest-updater <feed-url> <public-key>` (Updater.checkSelfTest): prints UpdaterSelfTest.okLine and
/// returns 0 when WinSparkle's init, check and cleanup passed, else prints "updater check failed: <why>" and returns 1.
func runUpdaterSelfTest(feedURL: String, publicKey: String) -> Int32 {
    if let problem = Updater.checkSelfTest(feedURL: feedURL, publicKey: publicKey,
                                           log: { Console.error("prosper: " + $0) }) {
        Console.out("updater check failed: " + problem)
        return 1
    }
    Console.out(UpdaterSelfTest.okLine)
    return 0
}

/// #2568, the self-test's data part: create the data folder under PROSPER_DATA_ROOT when set (CI sets RUNNER_TEMP), else
/// under the real %LOCALAPPDATA%\Prosper, then fetch or create device.key twice; both reads must give the same 32 bytes. Nil
/// when it passed, else what failed.
func dataKeySelfTest() -> String? {
    do {
        let folder = try dataFolder().create()
        let first = try WindowsDeviceKey.fetchOrCreate(at: folder.deviceKeyFile)
        let second = try WindowsDeviceKey.fetchOrCreate(at: folder.deviceKeyFile)
        if first.count != WindowsDeviceKey.byteCount { return "datakey is \(first.count) bytes, not 32" }
        if first != second { return "datakey reread gave a different key" }
        return nil
    } catch {
        return "datakey failed: \(error)"
    }
}

/// Set from a main-queue block, read by the self-test; both on the loop thread.
final class SelfTestFlag: @unchecked Sendable {
    var isSet = false
}

/// #2574: the launcher model's answer, set from a main-actor Task, read by the self-test; both on the loop thread.
final class SelfTestText: @unchecked Sendable {
    var value: String?
}

/// #2574, the self-test's hotkey part, on the loop's window (`owner`, its HWND's bits): Ctrl+Alt+Shift+F12, a combo
/// no runner app holds, registered (with MOD_NOREPEAT, through the registry) under the highest application id and
/// unregistered; both calls must succeed, and a second UnregisterHotKey must then fail, which shows the first freed it.
/// Nil when it passed, else what failed.
@MainActor
func hotKeySelfTest(owner: Int) -> String? {
    let system = Win32HotKeySystem(window: HWND(bitPattern: owner))
    let registry = HotKeyRegistry(system: system)
    var reports: [String] = []
    registry.report = { reports.append($0) }
    let combo = WindowsHotKey(modifiers: WindowsHotKey.Modifier.control | WindowsHotKey.Modifier.alt
                                  | WindowsHotKey.Modifier.shift, virtualKey: 0x7B)  // VK_F12
    let id = HotKeyRegistry.maxId
    guard registry.bind(id: id, hotKey: combo, label: "selftest", action: {}) else {
        return "launcher: RegisterHotKey(\(combo.display)) failed (\(reports.joined(separator: ", ")))"
    }
    registry.unbind(id: id)
    if !reports.isEmpty { return "launcher: UnregisterHotKey failed (\(reports.joined(separator: ", ")))" }
    if system.unregister(id: id) == nil { return "launcher: \(combo.display) was still registered after UnregisterHotKey" }
    return nil
}

/// #2574, the self-test's popup part: the popup's window class registers and its window is created, hidden (never
/// shown), then destroyed. Nil when it passed, else what failed.
@MainActor
func popupSelfTest() -> String? {
    var reports: [String] = []
    guard let popup = LauncherPopup.create(model: LauncherModel(currency: nil), listener: nil,
                                           report: { reports.append($0) }) else {
        return "launcher: the popup was not created (\(reports.joined(separator: ", ")))"
    }
    let shown = IsWindowVisible(popup.window)
    popup.destroy()
    if shown { return "launcher: the popup was visible on creation" }
    return nil
}

/// #2571, the self-test's history part. (1) A ClipboardStore in a temp folder (removed after; a fixed test secret, not
/// the device key) with two text rows; the list model over it shows both, the search "beta" narrows it to one, and
/// Enter through the session gives exactly one copy (a recorder, not the clipboard) of that row and one tagged Ctrl+V
/// batch sent to the remembered window (a recorder: no SetForegroundWindow, no SendInput). (2) The list window is
/// created hidden and destroyed. (3) Alt+Shift+V is registered under the history id on the loop's window (`owner`) and
/// unregistered; a second UnregisterHotKey must then fail. ERROR_HOTKEY_ALREADY_REGISTERED (1409: another app holds
/// the combo on this machine) is logged and passes. Nil when it passed, else what failed.
@MainActor
func historySelfTest(owner: Int) -> String? {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("prosper-selftest-history-\(UUID().uuidString.prefix(8))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ClipboardStore(dir: dir, keySource: { ClipboardCrypto.key(secret: "prosper-selftest-history") },
                               maxItems: { 50 })
    store.addText("selftest alpha one")
    store.addText("selftest beta two")
    guard store.items.count == 2 else { return "history: the temp store holds \(store.items.count) rows, expected 2" }
    let model = ClipboardListModel(store: store)
    let recorder = ClipboardPasteRecorder(foreground: 0x5150)
    var copies: [ClipboardItem] = []
    var reports: [String] = []
    let session = ClipboardListSession(model: model, system: recorder, copy: { copies.append($0); $1(true) })
    session.report = { reports.append($0) }
    session.willShow()
    guard model.rows.count == 2 else { return "history: the list shows \(model.rows.count) rows, expected 2" }
    model.setQuery("beta")
    guard model.rows.count == 1, let beta = model.rows.first, store.text(for: beta) == "selftest beta two" else {
        return "history: the search \"beta\" kept \(model.rows.count) rows, expected the one beta row"
    }
    let action = session.key(.enter)
    guard action == .copyAndPaste(beta), copies.count == 1, copies.first?.id == beta.id else {
        return "history: Enter gave \(action) and \(copies.count) copies, expected one copy of the beta row"
    }
    guard recorder.restored == [0x5150], recorder.batches.count == 1, let batch = recorder.batches.last,
          batch == ClipboardListSession.pasteKeys,
          batch.allSatisfy({ $0.extraInfo == WindowsSnippetKeyboard.ownEventTag }) else {
        return "history: Enter restored \(recorder.restored) and sent \(recorder.batches.count) batches, expected one "
            + "tagged Ctrl+V to the remembered window (\(reports.joined(separator: ", ")))"
    }

    var windowReports: [String] = []
    let windowSession = ClipboardListSession(model: ClipboardListModel(store: store),
                                             system: ClipboardPasteRecorder(foreground: 0), copy: { $1(false) })
    guard let list = ClipboardListWindow.create(session: windowSession, report: { windowReports.append($0) }) else {
        return "history: the list window was not created (\(windowReports.joined(separator: ", ")))"
    }
    let shown = IsWindowVisible(list.window)
    list.destroy()
    if shown { return "history: the list window was visible on creation" }

    let system = Win32HotKeySystem(window: HWND(bitPattern: owner))
    let combo = WindowsHotKey.clipboardHistoryDefault
    let id = HotKeyRegistry.clipboardHistoryId
    if let error = system.register(id: id, modifiers: combo.modifiers | WindowsHotKey.Modifier.noRepeat,
                                   virtualKey: combo.virtualKey) {
        if error == HotKeyRegistry.errorAlreadyRegistered {
            Console.error("prosper: history hotkey \(combo.display) is taken on this machine (error 1409); logged, "
                + "not judged")
            return nil
        }
        return "history: RegisterHotKey(\(combo.display)) failed, error \(error)"
    }
    if let error = system.unregister(id: id) { return "history: UnregisterHotKey(\(combo.display)) failed, error \(error)" }
    if system.unregister(id: id) == nil { return "history: \(combo.display) was still registered after UnregisterHotKey" }
    return nil
}

/// Runs a Win32 message loop that, like TrackPopupMenu's modal loop, dispatches messages but never drains the main
/// queue, until `done` or `milliseconds` pass. True when `done` became true.
func spinWithoutDrain(milliseconds: UInt64, until done: () -> Bool) -> Bool {
    let deadline = GetTickCount64() + milliseconds
    var msg = MSG()
    while !done() {
        if GetTickCount64() >= deadline { return false }
        while PeekMessageW(&msg, nil, 0, 0, Win32.pmRemove) {
            _ = TranslateMessage(&msg)
            _ = DispatchMessageW(&msg)
        }
        if done() { return true }
        _ = MsgWaitForMultipleObjectsEx(0, nil, 20, Win32.qsAllInput, Win32.mwmoInputAvailable)
    }
    return true
}

/// #2569 (QA q1566 n4), the self-test's menu-loop part, through the tray's own window procedure, with no real menu:
/// WM_ENTERMENULOOP (wParam TRUE, as TrackPopupMenu sends it) is sent to the tray window, a main-queue block is queued,
/// and a loop that only dispatches messages (what the menu's modal loop does) must see the block run within 3 s,
/// which only the pump's WM_TIMER drain can do. After WM_EXITMENULOOP a second block must NOT run within 200 ms (the
/// timer was killed); it is drained here afterwards. Nil when it passed or the tray is unavailable (logged; the tray
/// is not judged), else what failed.
func menuPumpSelfTest(tray: Tray?, loop: MessageLoop) -> String? {
    guard let tray else {
        Console.error("prosper: menu-loop pump not checked (tray unavailable)")
        return nil
    }
    let during = SelfTestFlag()
    _ = SendMessageW(tray.window, Win32.wmEnterMenuLoop, 1, 0)
    DispatchQueue.main.async { during.isSet = true }
    let ranDuring = spinWithoutDrain(milliseconds: 3_000) { during.isSet }
    _ = SendMessageW(tray.window, Win32.wmExitMenuLoop, 1, 0)
    if !ranDuring { return "menupump: a main-queue block did not run within 3 s inside a menu loop" }
    let after = SelfTestFlag()
    DispatchQueue.main.async { after.isSet = true }
    let ranAfter = spinWithoutDrain(milliseconds: 200) { after.isSet }
    loop.pump.drain()
    if ranAfter { return "menupump: the main queue still drained after WM_EXITMENULOOP (the timer was not killed)" }
    Console.error("prosper: menu-loop pump drained the main queue inside a menu loop")
    return nil
}

/// #2569, the self-test's clipboard part, on the runner's real clipboard (CI runs it on an ephemeral VM): a store in
/// the resolved data folder (PROSPER_DATA_ROOT in CI) sealed with the device key, a listener on the loop's window
/// (`owner`, the HWND's bits). Another writer's text (written through the source, not the listener) must come back
/// through `clipboardDidUpdate` as one recorded text row holding that text; then the listener's own copy-back must be
/// read but record nothing (the sequence-number skip); the store's index.json must be on disk after a flush. Nil when
/// it passed, else what failed.
@MainActor
func clipboardSelfTest(owner: Int) -> String? {
    let folder: DataFolder
    do {
        folder = try dataFolder().create()
    } catch {
        return "clipboard: the data folder failed: \(error)"
    }
    let store = ClipboardListener.makeStore(in: folder)
    let source = Win32ClipboardSource(owner: HWND(bitPattern: owner))
    let listener = ClipboardListener(source: source, store: store)
    var reports: [String] = []
    listener.report = { reports.append($0) }
    guard listener.start() else { return "clipboard: AddClipboardFormatListener failed, error \(GetLastError())" }
    defer { listener.stop() }
    let before = store.items.count

    let text = "Prosper selftest \(UUID().uuidString.prefix(8))"
    guard source.open() else { return "clipboard: OpenClipboard failed, error \(GetLastError())" }
    let wrote = source.write(.text(text))
    source.close()
    guard wrote else { return "clipboard: writing the test text failed, error \(GetLastError())" }
    guard let decision = listener.clipboardDidUpdate() else {
        return "clipboard: the update read nothing (\(reports.joined(separator: ", ")))"
    }
    guard decision.kind == .text, decision.record != nil else {
        return "clipboard: the test text decided \(String(describing: decision.kind)), recorded \(decision.record != nil)"
    }
    // #2606: the row is sealed on the image worker and joins the store on this (the main) queue afterwards.
    guard listener.waitForImageWork(timeout: 10) else { return "clipboard: the test text was not sealed within 10 s" }
    guard store.items.count == before + 1, let row = store.items.first, row.kind == .text,
          store.text(for: row) == text else {
        return "clipboard: the store holds \(store.items.count) rows (was \(before)), the newest is not the test text"
    }

    guard listener.copy(.text("Prosper selftest copy-back")) else {
        return "clipboard: copy-back failed (\(reports.joined(separator: ", ")))"
    }
    guard let own = listener.clipboardDidUpdate() else { return "clipboard: the copy-back's update read nothing" }
    if own.record != nil || store.items.count != before + 1 {
        return "clipboard: Prosper's own copy-back was recorded (\(store.items.count) rows, was \(before + 1))"
    }
    store.flush()
    let index = folder.clipboardDir.appendingPathComponent("index.json", isDirectory: false)
    if !FileManager.default.fileExists(atPath: index.path) { return "clipboard: no index.json after the flush" }
    return nil
}

/// #2577, the self-test's snippet part, with no hook and no SendInput: a one-snippet library in memory (";st" -> "ok"),
/// the keyboard on a recorder, a focus that reads as a plain edit field in notepad.exe. The three keys go through the
/// router; the last must be swallowed, and the one batch the recorder holds must erase 2 characters (the field holds
/// ";s", the "t" was swallowed), type "ok", carry the own-event tag on every event; a tagged key must be passed through.
/// Nil when it passed, else what failed.
@MainActor
func snippetSelfTest() -> String? {
    let json = #"{"snippets":[{"name":"selftest","keyword":";st","text":"ok"}]}"#
    let library = WindowsSnippetLibrary(read: { Data(json.utf8) })
    let field = FocusReading(focusWindow: 1, exeName: "notepad.exe", windowClass: "notepad", security: .notSecure)
    let recorder = SyntheticKeyRecorder()
    let keyboard = WindowsSnippetKeyboard(send: { recorder.send($0) }, schedule: { recorder.schedule($0) },
                                          focus: { field })
    let router = WindowsSnippets.router(library: library, preferences: WindowsSnippetPreferences(autoExpandActive: true),
                                        keyboard: keyboard, focus: { field })
    // VK_OEM_1 (';' on a US layout), 'S', 'T'.
    let swallowed = [(UInt32(0xBA), ";"), (0x53, "s"), (0x54, "t")].map { key, typed in
        router.handle(SnippetKeyEvent(virtualKey: key, typed: typed))
    }
    recorder.runPending()
    if swallowed != [false, false, true] { return "snippets: swallowed \(swallowed), expected only the last key" }
    guard recorder.batches.count == 1, let batch = recorder.batches.last else {
        return "snippets: \(recorder.batches.count) batches recorded, expected 1"
    }
    let summary = SyntheticBatchSummary(batch)
    if summary.backspaces != 2 || summary.text != "ok" || summary.leftArrows != 0 {
        return "snippets: batch erased \(summary.backspaces), typed \(summary.text.count) characters, expected 2 and \"ok\""
    }
    if !summary.allTagged || !summary.pairsBalanced { return "snippets: the batch is not all tagged press-release pairs" }
    let own = SnippetKeyEvent(virtualKey: 0x54, extraInfo: WindowsSnippetKeyboard.ownEventTag, typed: "t")
    if router.handle(own) { return "snippets: a tagged own event was swallowed" }
    // #2590: UIAutomationCore loads and CUIAutomation8 starts with its timeouts set, then is released (QA q1575: the
    // install folder run with PATH=System32); then the FocusWatchThread is ready within 2 s (COM, CUIAutomation8, the
    // EVENT_OBJECT_FOCUS hook) and joins when stopped. No focus judgement; the ok line is unchanged.
    if let problem = UIAutomationFocus.selfTest() { return "snippets: " + problem }
    return nil
}

/// #2577: the snippet expander on the real hook, keyboard and focus, over the data folder's snippets.json. Nil (logged)
/// when the data folder does not resolve or the hook is refused; the shell runs on without snippets.
@MainActor
func startSnippets(owner: Int, settings: WindowsSettings) -> KeyboardHookRouter? {
    guard let keyboard = WindowsSnippetKeyboard.live(clipboardOwner: owner) else { return nil }
    let folder: DataFolder
    do {
        folder = try dataFolder().create()
    } catch {
        Console.error("prosper: snippets off, the data folder failed: \(error)")
        return nil
    }
    keyboard.report = { Console.error("prosper: \($0)") }
    keyboard.restoresClipboard = settings.snippetsRestoreClipboard  // #2608 (QA q1608 n1)
    let router = WindowsSnippets.router(library: WindowsSnippetLibrary(file: folder.snippetsFile),
                                        preferences: settings.snippetPreferences, keyboard: keyboard,
                                        focus: { Win32Focus.read() })
    let result = KeyboardHook.install(router)
    guard result.installed else {
        Console.error("prosper: snippets off, SetWindowsHookExW failed, error \(result.error)")
        return nil
    }
    return router
}

/// #2569 (QA q1578, binding): the one data-folder resolver for every DataFolder use here (the datakey self-test,
/// snippets, the clipboard store): `<PROSPER_DATA_ROOT>\Prosper` when the variable is set and not empty (CI sets it
/// under RUNNER_TEMP, so no run there creates the real %LOCALAPPDATA%\Prosper), else `%LOCALAPPDATA%\Prosper`. Not
/// created: call `create()`.
func dataFolder() throws -> DataFolder {
    if let root = ProcessInfo.processInfo.environment["PROSPER_DATA_ROOT"], !root.isEmpty {
        return DataFolder(parent: URL(fileURLWithPath: root, isDirectory: true))
    }
    return try DataFolder.standard()
}

/// #2569: clipboard history on the real clipboard: a ClipboardStore in the data folder's clipboard\ sealed with the
/// DPAPI device key, fed by a listener registered on the loop's window (`owner`, its HWND as bits, so only a Sendable
/// value crosses into the main actor). Nil (logged) when the data folder does not resolve or
/// AddClipboardFormatListener fails; the shell runs on without history.
@MainActor
func startClipboard(owner: Int, settings: WindowsSettingsFile?) -> ClipboardListener? {
    let folder: DataFolder
    do {
        folder = try dataFolder().create()
    } catch {
        Console.error("prosper: clipboard history off, the data folder failed: \(error)")
        return nil
    }
    // #2593: a held test run (ClipboardIndexHold) writes index.json only through the tray's onEndSession.
    let environment = ProcessInfo.processInfo.environment
    if ClipboardIndexHold.isOn(environment: environment) {
        Console.error("prosper: clipboard index held (\(ClipboardIndexHold.variable)): written only at WM_ENDSESSION or WM_CLOSE")
    }
    let delay = ClipboardIndexHold.persistDelay(environment: environment)
    let listener = ClipboardListener(source: Win32ClipboardSource(owner: HWND(bitPattern: owner)),
                                     store: ClipboardListener.makeStore(in: folder, settings: settings, persistDelay: delay))
    listener.report = { Console.error("prosper: \($0)") }
    guard listener.start() else {
        Console.error("prosper: clipboard history off, AddClipboardFormatListener failed, error \(GetLastError())")
        return nil
    }
    return listener
}

/// #2574: the launcher's popup. #2571: the hotkey registry is the shell's (runShell), shared with the history list.
@MainActor
final class Launcher {
    let popup: LauncherPopup

    init(popup: LauncherPopup) {
        self.popup = popup
    }

    /// At quit: the popup window (runShell unbinds every hotkey).
    func stop() {
        popup.destroy()
    }
}

/// #2574: the launcher popup (Enter copies through `clipboard`'s copy-back, a plain copy when it is nil). Its hotkey is
/// bound by `bindHotKeys` (#2579: from settings.json). Nil (logged) when the popup cannot be created.
/// #2579 (QA q1583 n1): the currency rate cache is `currency-rates.json` in the data folder (`CurrencyRateFile`),
/// never `UserDefaults.standard` (corelibs' plist outside the data folder, not isolated by PROSPER_DATA_ROOT, left by
/// the uninstaller). No data folder: no currency step (logged). A cache a lost write only refetches, written at each
/// set, so nothing needs a flush at WM_ENDSESSION (QA q1578).
@MainActor
func startLauncher(clipboard: ClipboardListener?, folder: DataFolder?,
                   preferences: WindowsLauncherPreferences) -> Launcher? {
    let report: @Sendable (String) -> Void = { Console.error("prosper: \($0)") }
    var currency: CurrencyService?
    if let folder {
        currency = CurrencyService(store: CurrencyRateFile(file: folder.currencyCacheFile, report: report))
    } else {
        report("launcher: currency conversion off, no data folder for its rate cache")
    }
    let model = LauncherModel(preferences: preferences, currency: currency)
    model.report = report  // #2605 (QA q1598 n3): a Start-menu scan that runs past 30 s is logged once
    guard let popup = LauncherPopup.create(model: model, listener: clipboard, report: report) else { return nil }
    return Launcher(popup: popup)
}

/// #2571: the clipboard history list over `clipboard`'s store (Enter copies through its copy-back and pastes into the
/// window that was in front). Its hotkey (Alt+Shift+V by default) is bound by `bindHotKeys`. Nil (logged) when there
/// is no clipboard listener (history is off) or the window cannot be created; the hotkey is then not bound.
@MainActor
func startClipboardList(clipboard: ClipboardListener?) -> ClipboardListWindow? {
    let report: (String) -> Void = { Console.error("prosper: \($0)") }
    guard let clipboard else {
        report("clipboard history list off: clipboard history is off")
        return nil
    }
    let session = ClipboardListSession(model: ClipboardListModel(store: clipboard.store),
                                       system: Win32ClipboardPasteSystem(),
                                       copy: { clipboard.copy($0, completion: $1) })
    session.report = report
    return ClipboardListWindow.create(session: session, report: report)
}

/// #2579: binds the launcher's and the history list's hotkeys from `settings` (the stored combos mapped, Windows'
/// defaults when nothing usable is stored; a combo with no Windows equivalent is reported), at launch and again after
/// settings.json changed. An unchanged combo is left registered. A refused combo is reported by the registry and shows
/// in the tray item's title (QA q1583 n3: PowerToys Run holds Alt+Space, error 1409); the item still opens it.
@MainActor
func bindHotKeys(_ settings: WindowsSettings, hotKeys: HotKeyRegistry, launcher: Launcher?,
                 history: ClipboardListWindow?) {
    let resolved = settings.resolvedHotKeys
    for problem in resolved.problems { Console.error("prosper: \(problem)") }
    if let launcher {
        hotKeys.bindIfChanged(id: HotKeyRegistry.launcherId, hotKey: resolved.launcher, label: "Launcher") {
            [weak popup = launcher.popup] in
            popup?.toggle()
        }
    }
    if let history {
        hotKeys.bindIfChanged(id: HotKeyRegistry.clipboardHistoryId, hotKey: resolved.clipboardHistory,
                              label: "Clipboard history") { [weak history] in
            history?.toggle()
        }
    }
}

/// #2579: settings.json in the data folder, written with every key at its Windows value when missing (first launch),
/// then read. Nil (logged) when the data folder does not resolve; the shell then runs on the defaults. #2614:
/// `allowBetaDefault` is the build's channel (`UpdaterConfig.betaDefault`); a pre-release build adds
/// "allowBetaUpdates": true to an existing file without it (`keepBetaChannel`), before the read.
@MainActor
func startSettings(folder: DataFolder?, allowBetaDefault: Bool) -> WindowsSettingsFile? {
    guard let folder else {
        Console.error("prosper: settings.json not read, no data folder; using the defaults")
        return nil
    }
    let file = WindowsSettingsFile(url: folder.settingsFile, allowBetaDefault: allowBetaDefault)
    file.report = { Console.error("prosper: \($0)") }
    file.createIfMissing()
    file.keepBetaChannel()
    file.reloadIfChanged()
    return file
}

/// #2579: "Open settings file": the file in its registered app (ShellExecuteW "open"), else Notepad, as .json has no
/// default app on a fresh Windows. Written first when missing (the user deleted it).
@MainActor
func openSettingsFile(_ file: WindowsSettingsFile) {
    file.createIfMissing()
    let path = StartMenuLaunch.windowsPath(file.url)
    let opened = path.withCString(encodedAs: UTF16.self) { target in
        "open".withCString(encodedAs: UTF16.self) { verb in
            Int(bitPattern: ShellExecuteW(nil, verb, target, nil, nil, Win32.swShowNormal))
        }
    }
    if opened > 32 { return }
    let notepad = "notepad.exe".withCString(encodedAs: UTF16.self) { exe in
        "\"\(path)\"".withCString(encodedAs: UTF16.self) { arguments in
            "open".withCString(encodedAs: UTF16.self) { verb in
                Int(bitPattern: ShellExecuteW(nil, verb, exe, arguments, nil, Win32.swShowNormal))
            }
        }
    }
    if notepad <= 32 {
        Console.error("prosper: opening settings.json failed (ShellExecuteW returned \(opened), Notepad \(notepad))")
    }
}

/// #2579: start at login on the real HKCU Run key, for this exe. Nil (logged) when the exe's path cannot be read; the
/// tray then has no "Start at login" item.
func startLoginItem() -> LoginItem? {
    guard let exe = Win32RunKey.exePath() else {
        Console.error("prosper: start at login unavailable, GetModuleFileNameW failed, error \(GetLastError())")
        return nil
    }
    let item = LoginItem(key: Win32RunKey(), exePath: exe)
    item.report = { Console.error("prosper: \($0)") }
    switch item.state {
    case .otherCommand(let other):
        Console.error("prosper: start at login starts another Prosper (\(other)); the tray's toggle rewrites it")
    case .unknown(let error):
        Console.error("prosper: start at login: the Run key could not be read, error \(error)")
    case .on, .off:
        break
    }
    return item
}

/// #2595: WinSparkle on the shipped package's version (version.txt next to Prosper.exe), its shutdown request posted
/// to the loop's window (`window`). Nil (logged) in a test run (PROSPER_DATA_ROOT set), without a usable version.txt
/// (a development build), when the DLL does not load or lacks an entry point, or when it refuses the EdDSA key; the
/// shell runs on without updates and the tray has no "Check for updates". #2614: `versionFile` is version.txt's bytes
/// (read once at launch, `Updater.versionFile`), `allowBeta` settings.json's "allowBetaUpdates" at launch (the feed).
func startUpdater(window: HWND, versionFile: Data?, allowBeta: Bool) -> Updater? {
    let plan = UpdaterConfig.plan(environment: ProcessInfo.processInfo.environment, versionFile: versionFile)
    guard case .start(let version, let build) = plan else {
        if case .off(let reason) = plan { Console.error("prosper: updater off: \(reason)") }
        return nil
    }
    let updater: Updater
    switch Updater.load() {
    case .failure(let problem):
        Console.error("prosper: updater off: \(problem.message)")
        return nil
    case .success(let loaded):
        updater = loaded
    }
    if let problem = updater.start(version: version, build: build, allowBeta: allowBeta, window: window) {
        Console.error("prosper: updater off: \(problem)")
        updater.unload()
        return nil
    }
    Console.error("prosper: updater on: \(version) (build \(build)), \(UpdaterConfig.appcastURL(allowBeta: allowBeta))")
    return updater
}

/// The app: the loop with the tray icon, the clipboard listener, the snippet hook and the launcher until "Quit
/// Prosper". Returns the exit code.
func runShell() -> Int32 {
    // #2598 (W6 decision a): COM once on the loop thread (apartment-threaded), released at exit. The launcher's opens
    // run on threads of their own with their own COM; the FocusWatchThread has its own.
    let loopCOM = StartMenuLaunch.initializeLoopCOM(report: { Console.error("prosper: \($0)") })
    defer { if loopCOM { StartMenuLaunch.uninitializeLoopCOM() } }
    guard let loop = MessageLoop() else { return 1 }
    let owner = Int(bitPattern: loop.hwnd)
    // #2579: settings.json first; what it says at launch decides the services below.
    let folder: DataFolder? = {
        do {
            return try dataFolder().create()
        } catch {
            Console.error("prosper: the data folder failed: \(error)")
            return nil
        }
    }()
    // #2614: version.txt once, before settings.json: its channel is "allowBetaUpdates"' default, and the updater
    // below starts from it.
    let versionFile = Updater.versionFile()
    let allowBetaDefault = UpdaterConfig.betaDefault(versionFile: versionFile)
    let settingsFile = MainActor.assumeIsolated { startSettings(folder: folder, allowBetaDefault: allowBetaDefault) }
    let settings = MainActor.assumeIsolated {
        settingsFile?.settings ?? WindowsSettings(allowBetaUpdates: allowBetaDefault)
    }
    if !settings.clipboardHistoryEnabled {
        Console.error("prosper: clipboard history off (settings.json \(SettingsKeys.clipboardHistoryEnabled) false)")
    }
    let clipboard: ClipboardListener? = settings.clipboardHistoryEnabled
        ? MainActor.assumeIsolated({ startClipboard(owner: owner, settings: settingsFile) }) : nil
    if let clipboard {
        loop.handlers[Win32.wmClipboardUpdate] = { _, _ in
            MainActor.assumeIsolated { _ = clipboard.clipboardDidUpdate() }
        }
    }
    // QA q1578: the store's pending index.json is written inside WM_ENDSESSION (and WM_CLOSE), before the loop ends;
    // Windows may end the process once WM_ENDSESSION returns. The flush after loop.run covers the menu's Quit.
    // #2579: settings.json and the Run key are written synchronously when they change, so they add nothing here.
    let flush: () -> Void = { MainActor.assumeIsolated { if let clipboard { clipboard.store.flush() } } }
    // #2571: one hotkey registry on the loop's window for the launcher (id 1) and the history list (id 2).
    let hotKeys = MainActor.assumeIsolated { () -> HotKeyRegistry in
        let registry = HotKeyRegistry(system: Win32HotKeySystem(window: HWND(bitPattern: owner)))
        registry.report = { Console.error("prosper: \($0)") }
        return registry
    }
    loop.handlers[Win32.wmHotKey] = { wParam, _ in
        MainActor.assumeIsolated { _ = hotKeys.handleHotKey(wParam: UInt64(wParam)) }
    }
    let launcher = MainActor.assumeIsolated {
        startLauncher(clipboard: clipboard, folder: folder, preferences: settings.launcherPreferences)
    }
    var openLauncher: (() -> Void)?
    if let launcher {
        openLauncher = { MainActor.assumeIsolated { launcher.popup.show() } }
        // #2598 (QA q1585 n1): the Start-menu scan warmed at startup, off the loop thread.
        MainActor.assumeIsolated { _ = launcher.popup.model.warm() }
    }
    // #2571: the history list. Pin and delete go through the store; a pending pin is written by `flush` (QA q1578).
    let history = MainActor.assumeIsolated { startClipboardList(clipboard: clipboard) }
    var openHistory: (() -> Void)?
    if let history {
        openHistory = { MainActor.assumeIsolated { history.show() } }
    }
    MainActor.assumeIsolated { bindHotKeys(settings, hotKeys: hotKeys, launcher: launcher, history: history) }
    // #2579: settings.json is read again when its bytes change, polled every 2 s on the loop's window; a change
    // rebinds the hotkeys. #2608: and (WindowsLiveSettings.apply, on this, the main, thread) trims the clipboard
    // store to a lowered history cap and sets the launcher's emoji keys. The other keys are read at launch (the
    // clipboard and snippet services start from them); a change of one is logged by name (QA q1608 n4).
    let settingsTimer: UINT_PTR = 0x5354  // 'ST'; the loop window's only timer in the shell
    if let settingsFile {
        loop.handlers[Win32.wmTimer] = { wParam, _ in
            guard wParam == settingsTimer else { return }
            MainActor.assumeIsolated {
                let before = settingsFile.settings
                guard settingsFile.reloadIfChanged() else { return }
                let after = settingsFile.settings
                Console.error("prosper: settings.json changed; hotkeys, the history cap and the emoji keys applied")
                bindHotKeys(after, hotKeys: hotKeys, launcher: launcher, history: history)
                if let restart = WindowsLiveSettings.apply(from: before, to: after, store: clipboard?.store,
                                                           launcher: launcher?.popup.model) {
                    Console.error("prosper: \(restart)")
                }
            }
        }
        if SetTimer(loop.hwnd, settingsTimer, 2_000, nil) == 0 {
            Console.error("prosper: settings.json is read at launch only, SetTimer failed, error \(GetLastError())")
        }
    }
    var extras = TrayExtras()
    extras.launcherTitle = {
        MainActor.assumeIsolated { hotKeys.menuTitle(id: HotKeyRegistry.launcherId, title: "Launcher") }
    }
    extras.clipboardHistoryTitle = {
        MainActor.assumeIsolated { hotKeys.menuTitle(id: HotKeyRegistry.clipboardHistoryId, title: "Clipboard history") }
    }
    if let login = startLoginItem() {
        extras.startAtLogin = (isOn: { login.isEnabled }, toggle: { _ = login.toggle() })
    }
    if let settingsFile {
        extras.onOpenSettings = { MainActor.assumeIsolated { openSettingsFile(settingsFile) } }
    }
    // #2595: the updater. WinSparkle's shutdown request (before it runs a downloaded installer) quits the loop as the
    // tray's Quit does. QA q1578: it adds nothing to `flush`; WinSparkle writes its own registry values as it checks.
    let updater = startUpdater(window: loop.hwnd, versionFile: versionFile, allowBeta: settings.allowBetaUpdates)
    if let updater {
        loop.handlers[Updater.shutdownRequestMessage] = { _, _ in loop.quit(0) }
        extras.onCheckForUpdates = { updater.checkWithUI() }
    }
    let tray = Tray.add(onQuit: { loop.quit(0) }, onEndSession: flush, onLauncher: openLauncher,
                        onClipboardHistory: openHistory, extras: extras, drainMainQueue: { loop.pump.drain() })
    let snippets = MainActor.assumeIsolated { startSnippets(owner: owner, settings: settings) }
    let code = loop.run()
    // #2593: a held test run skips this flush, as Windows may end the process once WM_ENDSESSION returns, so
    // windows-core.yml sees only what the tray's onEndSession wrote.
    if ClipboardIndexHold.isOn(environment: ProcessInfo.processInfo.environment) {
        Console.error("prosper: clipboard index held: no flush after the loop")
    } else {
        flush()
    }
    if settingsFile != nil { _ = KillTimer(loop.hwnd, settingsTimer) }
    MainActor.assumeIsolated { hotKeys.unbindAll() }
    if let launcher { MainActor.assumeIsolated { launcher.stop() } }
    if let history { MainActor.assumeIsolated { history.destroy() } }
    if let clipboard { MainActor.assumeIsolated { clipboard.stop() } }
    if snippets != nil { MainActor.assumeIsolated { KeyboardHook.uninstall() } }
    updater?.stop()
    tray?.remove()
    return code
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || arguments == [LoginItem.backgroundArgument] {
    // #2579: the Run value starts Prosper with --background; the shell opens no window at launch either way.
    exit(runShell())
} else if arguments == ["--selftest"] {
    exit(runSelfTest())
} else if arguments.count == 3, arguments.first == UpdaterSelfTest.argument {
    exit(runUpdaterSelfTest(feedURL: arguments[1], publicKey: arguments[2]))
} else {
    Console.error("usage: Prosper.exe [--selftest | --background | \(UpdaterSelfTest.argument) <feed-url> <public-key>]")
    exit(64)
}
#else
// The shell is Win32 only. The target still builds here so `swift build` in app/Windows passes on the Mac.
print("Prosper for Windows: build on Windows")
exit(64)
#endif
