// The Windows shell's one UI thread (#2567, docs/windows-app-design.md section 3 and section 6 row W2): a message-only
// window for the shell's own messages, and a loop that services both Win32 messages and Swift's main dispatch queue,
// so `@MainActor` Tasks and `DispatchQueue.main.async` blocks run on this thread, the way they run on the Mac's main
// thread under AppKit.
#if os(Windows)
import Foundation
import ProsperWinKit  // Win32 (the spelled-out constants; #2568 moved them to ProsperWinKit/Win32.swift)
import WinSDK

/// Writes to the standard handles. A GUI-subsystem exe has no console: when its parent redirected stdout or stderr
/// (CI's Start-Process, a pipe) the inherited handle is used; when it has none, the parent's console is attached (a
/// command prompt that started it) and written through CONOUT$; with neither, the text is dropped. #2611: a console
/// handle takes UTF-16 through WriteConsoleW; a file or pipe takes UTF-8 through WriteFile.
enum Console {
    static func out(_ line: String) { write(line + "\n", stdHandle: DWORD(bitPattern: -11)) }  // STD_OUTPUT_HANDLE
    static func error(_ line: String) { write(line + "\n", stdHandle: DWORD(bitPattern: -12)) }  // STD_ERROR_HANDLE

    nonisolated(unsafe) private static var consoleOut: HANDLE?
    nonisolated(unsafe) private static var triedConsole = false

    private static func isUsable(_ handle: HANDLE?) -> Bool {
        guard let handle else { return false }
        return Int(bitPattern: handle) != -1  // INVALID_HANDLE_VALUE
    }

    private static func write(_ text: String, stdHandle: DWORD) {
        var handle = GetStdHandle(stdHandle)
        if !isUsable(handle) {
            if !triedConsole {
                triedConsole = true
                // ATTACH_PARENT_PROCESS = (DWORD)-1. #2585 (QA q1566 n3): CONOUT$ is opened the way the console docs
                // ("Console Handles") open it: GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                // OPEN_EXISTING. #2611 (QA q1611 n1): the console's output code page is left alone. It belongs to
                // the parent cmd, and a SetConsoleOutputCP(CP_UTF8) here outlived Prosper there, so later programs
                // that print in the OEM code page showed mojibake; the text goes in as UTF-16 instead (below).
                if AttachConsole(DWORD(bitPattern: -1)) {
                    consoleOut = "CONOUT$".withCString(encodedAs: UTF16.self) {
                        CreateFileW($0, DWORD(0xC000_0000), DWORD(0x0000_0003), nil, DWORD(3), 0, nil)
                    }
                }
            }
            handle = consoleOut
        }
        guard isUsable(handle) else { return }
        // #2611: a real console (CONOUT$, or a std handle that is one) answers GetConsoleMode and takes the text as
        // UTF-16 through WriteConsoleW, which needs no code page. A file or a pipe (CI's --selftest redirects stdout
        // and stderr to files and reads "selftest ok:" from them) fails GetConsoleMode and gets UTF-8 through WriteFile.
        var mode: DWORD = 0
        if GetConsoleMode(handle, &mode) {
            var units = Array(text.utf16)
            var charsWritten: DWORD = 0
            _ = WriteConsoleW(handle, &units, DWORD(units.count), &charsWritten, nil)
            return
        }
        var bytes = Array(text.utf8)
        var written: DWORD = 0
        _ = WriteFile(handle, &bytes, DWORD(bytes.count), &written, nil)
    }
}

/// Registers a window class with `proc` and creates one window of it: message-only under HWND_MESSAGE, or a hidden
/// top-level window (never shown) when `messageOnly` is false. Nil, with the error on stderr, when either call fails.
func makeWindow(className: String, messageOnly: Bool, proc: WNDPROC) -> HWND? {
    let instance = GetModuleHandleW(nil)
    return className.withCString(encodedAs: UTF16.self) { name -> HWND? in
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.stride)  // #2585: C's sizeof is the stride (trailing padding in)
        wc.lpfnWndProc = proc
        wc.hInstance = instance
        wc.lpszClassName = name
        if RegisterClassExW(&wc) == 0 {
            let error = GetLastError()
            if error != Win32.errorClassAlreadyExists {
                Console.error("prosper: RegisterClassExW(\(className)) failed, error \(error)")
                return nil
            }
        }
        let parent: HWND? = messageOnly ? Win32.hwndMessage : nil
        guard let hwnd = CreateWindowExW(0, name, name, 0, 0, 0, 0, 0, parent, nil, instance, nil) else {
            Console.error("prosper: CreateWindowExW(\(className)) failed, error \(GetLastError())")
            return nil
        }
        return hwnd
    }
}

/// How the loop gets at Swift's main dispatch queue.
///
/// Choice: libdispatch's CoreFoundation hooks, resolved from dispatch.dll at run time.
/// `_dispatch_get_main_queue_handle_4CF()` returns the main queue's wake-up handle, on Windows an auto-reset event
/// (`dispatch_runloop_handle_t` is `void *` there; libdispatch's queue.c creates it with CreateEventW and SetEvent's
/// it whenever work is enqueued on the main queue), and `_dispatch_main_queue_callback_4CF(NULL)` drains the queue on
/// the thread that owns it (the process main thread, which runs this loop). These are what corelibs Foundation's
/// CFRunLoop uses on Windows to serve `RunLoop.main`, so they are exported by every toolchain that ships Foundation.
/// The event goes into MsgWaitForMultipleObjectsEx next to the Win32 input queue: the thread sleeps until either has
/// work, with no timer and no busy loop. Swift concurrency's main executor on Windows is the dispatch main queue, so
/// the same drain runs `@MainActor` jobs.
///
/// Why not `RunLoop.main.run(mode:before:)`: it has no handle to add to the wait, so it needs a timer poll, and it
/// runs CFRunLoop's own wait and sources inside our turn. Why GetProcAddress and not `@_silgen_name`: the hooks are C
/// functions not in the Dispatch module's headers, and a `@convention(c)` pointer gets the C calling convention by
/// construction.
///
/// Fallback (dispatch.dll or either symbol missing): RunLoop.main is run for an instant each turn and the wait times
/// out after 16 ms, so the main queue still drains, with at most one frame of latency. It is logged to stderr.
struct MainQueuePump {
    typealias GetHandle = @convention(c) () -> UnsafeMutableRawPointer?
    typealias Drain = @convention(c) (UnsafeMutableRawPointer?) -> Void

    /// The main queue's wake-up event; nil in the fallback.
    let handle: HANDLE?
    private let drainFunction: Drain?

    var usesDispatchHandle: Bool { handle != nil && drainFunction != nil }

    init() {
        let module = "dispatch.dll".withCString(encodedAs: UTF16.self) { GetModuleHandleW($0) }
        guard let module,
              let getProc = GetProcAddress(module, "_dispatch_get_main_queue_handle_4CF"),
              let drainProc = GetProcAddress(module, "_dispatch_main_queue_callback_4CF")
        else {
            Console.error("prosper: dispatch.dll main-queue hooks not found; draining through RunLoop.main every 16 ms")
            handle = nil
            drainFunction = nil
            return
        }
        let getHandle = unsafeBitCast(getProc, to: GetHandle.self)
        let event = getHandle()
        if event == nil {
            Console.error("prosper: _dispatch_get_main_queue_handle_4CF returned no handle; draining through RunLoop.main")
            handle = nil
            drainFunction = nil
            return
        }
        handle = event
        drainFunction = unsafeBitCast(drainProc, to: Drain.self)
    }

    /// #2594 (QA q1579 n1): shared by every copy of the pump (the tray's menu-loop pump holds a closure over it).
    private let draining = ReentryGuard()

    /// Runs every block and job queued on the main queue so far (and those they queue, via the event on the next turn).
    /// A drain called while one is running (a block that runs a nested modal loop whose WM_TIMER reaches the menu-loop
    /// pump) returns at once: the outer drain goes on with the queue when the block returns.
    ///
    /// QA q1588 n5, a rule for callers: never run a modal loop (TrackPopupMenu, MessageBoxW, DialogBoxW, a nested
    /// GetMessage loop) from inside a `DispatchQueue.main` block or a `@MainActor` job. Because of this guard every
    /// drain inside that loop returns at once, so the main queue starves until the loop ends: queued blocks and
    /// `@MainActor` Tasks stall, and the keyboard hook's HookHandoff waits on the main queue would time out. Open
    /// modal UI from the window procedure (as Tray.swift opens the tray menu) or post a message that does.
    func drain() {
        draining.run {
            if let drainFunction, handle != nil {
                drainFunction(nil)
            } else {
                _ = RunLoop.main.run(mode: .default, before: Date())
            }
        }
    }

    /// Sleeps until a Win32 message is available or the main queue has work. Returns MsgWaitForMultipleObjectsEx's
    /// result.
    func wait() -> DWORD {
        if let handle {
            let handles: [HANDLE?] = [handle]
            return MsgWaitForMultipleObjectsEx(1, handles, Win32.infinite, Win32.qsAllInput, Win32.mwmoInputAvailable)
        }
        return MsgWaitForMultipleObjectsEx(0, nil, 16, Win32.qsAllInput, Win32.mwmoInputAvailable)
    }
}

/// The shell's message loop. One per process, created and run on the process main thread (the thread libdispatch
/// binds the main queue to). Handlers run on that thread.
final class MessageLoop {
    /// The loop whose window the window procedure serves. Written once, on the loop thread, before any message can
    /// reach the procedure; read only from the procedure, which runs on the same thread.
    nonisolated(unsafe) static var current: MessageLoop?

    let hwnd: HWND
    let threadId: DWORD
    let pump: MainQueuePump
    /// Handlers by message number for the message-only window; a handled message returns 0.
    var handlers: [UINT: (WPARAM, LPARAM) -> Void] = [:]
    /// Runs after every turn's drains, before the loop sleeps.
    var onTurn: (() -> Void)?
    private var quitCode: Int32?

    /// Nil when the message-only window cannot be created (logged).
    init?() {
        guard let hwnd = makeWindow(className: "ProsperMessageLoop", messageOnly: true, proc: messageLoopWindowProc)
        else { return nil }
        self.hwnd = hwnd
        threadId = GetCurrentThreadId()
        pump = MainQueuePump()
        MessageLoop.current = self
    }

    /// Posts `message` to the message-only window. False when PostMessageW fails (the queue is full or the window is
    /// gone).
    @discardableResult
    func post(_ message: UINT, wParam: WPARAM = 0, lParam: LPARAM = 0) -> Bool {
        PostMessageW(hwnd, message, wParam, lParam)
    }

    /// Ends `run()` with `code` once the current turn finishes. Call on the loop thread.
    func quit(_ code: Int32) {
        if quitCode == nil { quitCode = code }
        PostQuitMessage(code)
    }

    /// Runs until `quit(_:)` or a WM_QUIT; returns the exit code. Each turn: dispatch every pending Win32 message,
    /// drain the main queue, run `onTurn`, then sleep in MsgWaitForMultipleObjectsEx until either has more work.
    /// #2585 (QA q1566 n1): on every return the loop lets go of its handlers, `onTurn` and `MessageLoop.current`
    /// (`releaseHandlers`), so the closures that capture the loop no longer keep it alive and its deinit destroys the
    /// window once the caller drops it. Run it once: a second `run()` would have no handlers.
    func run() -> Int32 {
        defer { releaseHandlers() }
        var msg = MSG()
        while true {
            while PeekMessageW(&msg, nil, 0, 0, Win32.pmRemove) {
                if msg.message == Win32.wmQuit {
                    return quitCode ?? Int32(truncatingIfNeeded: msg.wParam)
                }
                _ = TranslateMessage(&msg)
                _ = DispatchMessageW(&msg)
            }
            pump.drain()
            onTurn?()
            if let quitCode { return quitCode }
            let woke = pump.wait()
            if woke == Win32.waitFailed {
                Console.error("prosper: MsgWaitForMultipleObjectsEx failed, error \(GetLastError())")
                return 1
            }
        }
    }

    /// Breaks the cycles through the loop: the handlers and `onTurn` capture it, and the static `current` holds it.
    /// Messages that reach the window afterwards go to DefWindowProcW. Call on the loop thread.
    func releaseHandlers() {
        handlers = [:]
        onTurn = nil
        if MessageLoop.current === self { MessageLoop.current = nil }
    }

    deinit {
        _ = DestroyWindow(hwnd)
    }
}

/// The message-only window's procedure: a registered handler, else DefWindowProcW (which also covers the creation
/// messages that arrive before `MessageLoop.current` is set).
func messageLoopWindowProc(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    if let loop = MessageLoop.current, loop.hwnd == hwnd, let handler = loop.handlers[message] {
        handler(wParam, lParam)
        return 0
    }
    return DefWindowProcW(hwnd, message, wParam, lParam)
}
#endif
