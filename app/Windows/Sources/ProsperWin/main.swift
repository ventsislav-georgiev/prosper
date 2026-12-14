// Prosper for Windows (#2567, docs/windows-app-design.md section 6 row W2): the Win32 shell skeleton. A GUI-subsystem
// exe (no console window) with one UI thread: a message-only window, the message loop that also drains Swift's main
// queue (MessageLoop.swift), and a tray icon whose menu quits (Tray.swift).
//
//   Prosper.exe              runs the loop with the tray icon and (#2577) the snippet keyboard hook until "Quit Prosper"
//   Prosper.exe --selftest   posts a WM_APP message to the loop's window, schedules a `Task { @MainActor in }` and a
//                            `DispatchQueue.main.async` block and checks all three ran on the loop thread; then
//                            (#2568) creates the data folder and fetches the device key twice (dataKeySelfTest), and
//                            (#2577) drives one snippet expansion through the hook's router onto a recorder, with no
//                            hook and no SendInput (snippetSelfTest). When all of it passed it prints "selftest ok:
//                            message, mainactor, mainqueue, datakey, snippets" and exits
//                            0, else (or after 10 s) it prints what did not, and exits 1. Output goes to the inherited
//                            stdout (Console in MessageLoop.swift); windows-core.yml redirects it to a file and checks
//                            the line.
//
// Anything else prints the usage to stderr and exits 64. Nothing at top level awaits: an `await` here would make this
// an async main, whose thread parks in dispatch_main() and would never run the loop.
import Foundation

#if os(Windows)
import ProsperWinKit
import WinSDK

/// What ran, and on which thread. Written from the three paths under test; locked so that a path that wrongly runs on
/// another thread is reported, not a data race.
final class SelfTestRecord: @unchecked Sendable {
    static let names = ["message", "mainactor", "mainqueue"]
    static let okLine = "selftest ok: message, mainactor, mainqueue, datakey, snippets"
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
    let tray = Tray.add(onQuit: { loop.quit(0) })
    Console.error("prosper: tray " + (tray == nil ? "unavailable" : "added"))

    Task { @MainActor in record.mark("mainactor") }
    DispatchQueue.main.async { record.mark("mainqueue") }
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
    if code == 0, problems.isEmpty {
        Console.out(SelfTestRecord.okLine)
        return 0
    }
    if problems.isEmpty { problems.append("the loop ended with code \(code)") }
    Console.out("selftest failed: " + problems.joined(separator: "; "))
    return 1
}

/// #2568, the self-test's data part: create the data folder under PROSPER_DATA_ROOT when set (CI sets RUNNER_TEMP), else
/// under the real %LOCALAPPDATA%, then fetch or create device.key twice; both reads must give the same 32 bytes. Nil
/// when it passed, else what failed.
func dataKeySelfTest() -> String? {
    do {
        let folder: DataFolder
        if let root = ProcessInfo.processInfo.environment["PROSPER_DATA_ROOT"], !root.isEmpty {
            folder = DataFolder(parent: URL(fileURLWithPath: root, isDirectory: true))
        } else {
            folder = try DataFolder.standard()
        }
        try folder.create()
        let first = try WindowsDeviceKey.fetchOrCreate(at: folder.deviceKeyFile)
        let second = try WindowsDeviceKey.fetchOrCreate(at: folder.deviceKeyFile)
        if first.count != WindowsDeviceKey.byteCount { return "datakey is \(first.count) bytes, not 32" }
        if first != second { return "datakey reread gave a different key" }
        return nil
    } catch {
        return "datakey failed: \(error)"
    }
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
    return nil
}

/// #2577: the snippet expander on the real hook, keyboard and focus, over the data folder's snippets.json. Nil (logged)
/// when the data folder does not resolve or the hook is refused; the shell runs on without snippets.
@MainActor
func startSnippets() -> KeyboardHookRouter? {
    guard let keyboard = WindowsSnippetKeyboard.live() else { return nil }
    let folder: DataFolder
    do {
        folder = try DataFolder.standard().create()
    } catch {
        Console.error("prosper: snippets off, the data folder failed: \(error)")
        return nil
    }
    keyboard.report = { Console.error("prosper: \($0)") }
    let router = WindowsSnippets.router(library: WindowsSnippetLibrary(file: folder.snippetsFile),
                                        preferences: WindowsSnippetPreferences(), keyboard: keyboard,
                                        focus: { Win32Focus.read() })
    let result = KeyboardHook.install(router)
    guard result.installed else {
        Console.error("prosper: snippets off, SetWindowsHookExW failed, error \(result.error)")
        return nil
    }
    return router
}

/// The app: the loop with the tray icon and the snippet hook until "Quit Prosper". Returns the exit code.
func runShell() -> Int32 {
    guard let loop = MessageLoop() else { return 1 }
    let tray = Tray.add(onQuit: { loop.quit(0) })
    let snippets = MainActor.assumeIsolated { startSnippets() }
    let code = loop.run()
    if snippets != nil { MainActor.assumeIsolated { KeyboardHook.uninstall() } }
    tray?.remove()
    return code
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    exit(runShell())
} else if arguments == ["--selftest"] {
    exit(runSelfTest())
} else {
    Console.error("usage: Prosper.exe [--selftest]")
    exit(64)
}
#else
// The shell is Win32 only. The target still builds here so `swift build` in app/Windows passes on the Mac.
print("Prosper for Windows: build on Windows")
exit(64)
#endif
