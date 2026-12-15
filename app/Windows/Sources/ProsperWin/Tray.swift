// The notification-area (tray) icon (#2567, docs/windows-app-design.md section 4 "Tray icon"): the default
// application icon with a right-click menu: "Launcher" (#2574), "Clipboard history" (#2571), each when the shell
// wires it, (#2579) "Start at login" (checked while on) and "Open settings file", (#2595) "Check for updates" when the
// updater runs, and "Quit Prosper".
//
// The icon is owned by a hidden top-level window of its own, not the loop's message-only window: a message-only window
// cannot become the foreground window, which TrackPopupMenu needs to dismiss the menu on an outside click, and it does
// not receive the broadcast "TaskbarCreated" that asks for the icon again after Explorer restarts.
//
// A tray failure is never fatal: CI runners and some sessions have no shell. `Tray.add` logs and returns nil.
#if os(Windows)
import ProsperWinKit
import WinSDK

final class Tray {
    /// The tray's window, read by its procedure. Written on the loop thread; the procedure runs on the same thread.
    nonisolated(unsafe) static var current: Tray?

    static let iconId: UINT = 1
    static let callbackMessage: UINT = Win32.wmApp + 1
    static let quitCommand: UINT = 1001
    /// #2574: the "Launcher" item, shown when `onLauncher` is set.
    static let launcherCommand: UINT = 1002
    /// #2571: the "Clipboard history" item, shown when `onClipboardHistory` is set.
    static let clipboardHistoryCommand: UINT = 1003
    /// #2579: the "Start at login" item (checked while on), shown when `extras.startAtLogin` is set.
    static let startAtLoginCommand: UINT = 1004
    /// #2579: the "Open settings file" item, shown when `extras.onOpenSettings` is set.
    static let openSettingsCommand: UINT = 1005
    /// #2595: the "Check for updates" item, shown when `extras.onCheckForUpdates` is set.
    static let checkForUpdatesCommand: UINT = 1006

    private let hwnd: HWND
    private var data: NOTIFYICONDATAW
    private let taskbarCreated: UINT
    private var versionFour = false
    private var added = false
    private let onQuit: () -> Void
    /// #2574: opens the launcher popup; nil leaves the "Launcher" item out of the menu (the self-test).
    private let onLauncher: (() -> Void)?
    /// #2571: opens the clipboard history list; nil leaves the "Clipboard history" item out of the menu.
    private let onClipboardHistory: (() -> Void)?
    /// #2569 (QA q1578): what must reach disk before the process may end (the clipboard store's pending index.json).
    /// Called synchronously inside WM_ENDSESSION (wParam TRUE), before onQuit: Windows may end the process as soon as
    /// that message returns, so nothing after loop.run is relied on there.
    private let onEndSession: () -> Void
    /// #2569 (QA q1566 n4): drains the main queue while a menu's modal loop runs.
    private let menuPump: MenuLoopPump
    /// #2579: the item titles and the start-at-login and settings-file items.
    private let extras: TrayExtras

    /// The tray's window (the self-test drives the menu-loop pump through it).
    var window: HWND { hwnd }

    /// Adds the icon. Nil, with the reason on stderr, when the window or the icon cannot be created.
    static func add(onQuit: @escaping () -> Void, onEndSession: @escaping () -> Void = {},
                    onLauncher: (() -> Void)? = nil, onClipboardHistory: (() -> Void)? = nil,
                    extras: TrayExtras = TrayExtras(), drainMainQueue: @escaping () -> Void) -> Tray? {
        guard let hwnd = makeWindow(className: "ProsperTrayWindow", messageOnly: false, proc: trayWindowProc) else {
            Console.error("prosper: tray unavailable (no window)")
            return nil
        }
        let tray = Tray(hwnd: hwnd, onQuit: onQuit, onEndSession: onEndSession, onLauncher: onLauncher,
                        onClipboardHistory: onClipboardHistory, extras: extras, drainMainQueue: drainMainQueue)
        Tray.current = tray
        guard tray.addIcon() else {
            Console.error("prosper: tray unavailable (Shell_NotifyIconW NIM_ADD failed, error \(GetLastError()))")
            Tray.current = nil
            _ = DestroyWindow(hwnd)
            return nil
        }
        return tray
    }

    private init(hwnd: HWND, onQuit: @escaping () -> Void, onEndSession: @escaping () -> Void,
                 onLauncher: (() -> Void)?, onClipboardHistory: (() -> Void)?, extras: TrayExtras,
                 drainMainQueue: @escaping () -> Void) {
        self.hwnd = hwnd
        self.extras = extras
        self.onQuit = onQuit
        self.onLauncher = onLauncher
        self.onClipboardHistory = onClipboardHistory
        self.onEndSession = onEndSession
        menuPump = MenuLoopPump(drain: drainMainQueue)
        taskbarCreated = "TaskbarCreated".withCString(encodedAs: UTF16.self) { RegisterWindowMessageW($0) }
        var data = NOTIFYICONDATAW()
        data.cbSize = DWORD(MemoryLayout<NOTIFYICONDATAW>.stride)
        data.hWnd = hwnd
        data.uID = Tray.iconId
        data.uFlags = 0x1 | 0x2 | 0x4 | 0x80  // NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP
        data.uCallbackMessage = Tray.callbackMessage
        data.hIcon = LoadIconW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))  // IDI_APPLICATION
        withUnsafeMutableBytes(of: &data.szTip) { raw in
            let tip = raw.bindMemory(to: UInt16.self)
            let units = Array("Prosper".utf16.prefix(tip.count - 1))
            for (index, unit) in units.enumerated() { tip[index] = unit }
            tip[units.count] = 0
        }
        self.data = data
    }

    /// NIM_ADD, then NIM_SETVERSION 4 (right click arrives as WM_CONTEXTMENU). A failed version call keeps the old
    /// callback style (right click as WM_RBUTTONUP); both carry the event in the low word of lParam.
    private func addIcon() -> Bool {
        guard Shell_NotifyIconW(0x0, &data) else { return false }  // NIM_ADD
        added = true
        data.uVersion = 4  // NOTIFYICON_VERSION_4
        versionFour = Shell_NotifyIconW(0x4, &data)  // NIM_SETVERSION
        return true
    }

    /// Removes the icon (NIM_DELETE) and the window. Safe to call twice.
    func remove() {
        if added {
            _ = Shell_NotifyIconW(0x2, &data)  // NIM_DELETE
            added = false
        }
        if Tray.current === self { Tray.current = nil }
        _ = DestroyWindow(hwnd)
    }

    /// The procedure's result for a message the tray handles; nil sends it on to DefWindowProcW.
    ///
    /// #2591: the installer closes a running Prosper through Restart Manager (prosper.iss, CloseApplications=yes), which
    /// sends this window, the process's one top-level window, WM_QUERYENDSESSION and WM_ENDSESSION with lParam
    /// ENDSESSION_CLOSEAPP, and may send WM_CLOSE. Each ends the loop through onQuit, as the menu's Quit does, so the
    /// process exits and releases Prosper.exe and its DLLs. Left to DefWindowProcW, WM_CLOSE only destroyed this
    /// window and the loop ran on, holding the files, and the update failed with "file in use".
    fileprivate func handle(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT? {
        if menuPump.handle(hwnd, message, wParam) { return 0 }
        if message == Tray.callbackMessage {
            let event = UINT(truncatingIfNeeded: lParam & 0xFFFF)
            if event == (versionFour ? Win32.wmContextMenu : Win32.wmRButtonUp) { showMenu() }
            return 0
        }
        if message == Win32.wmCommand {
            let command = UINT(truncatingIfNeeded: wParam & 0xFFFF)
            if command == Tray.quitCommand { onQuit() }
            if command == Tray.launcherCommand, let onLauncher { onLauncher() }
            if command == Tray.clipboardHistoryCommand, let onClipboardHistory { onClipboardHistory() }
            if command == Tray.startAtLoginCommand, let startAtLogin = extras.startAtLogin { startAtLogin.toggle() }
            if command == Tray.openSettingsCommand, let onOpenSettings = extras.onOpenSettings { onOpenSettings() }
            if command == Tray.checkForUpdatesCommand, let onCheckForUpdates = extras.onCheckForUpdates { onCheckForUpdates() }
            return 0
        }
        if message == Win32.wmQueryEndSession {
            // TRUE: Prosper agrees to close (nothing unsaved to ask about). The close itself comes with WM_ENDSESSION.
            return 1
        }
        if message == Win32.wmEndSession {
            // wParam FALSE: the session end or the close was cancelled, keep running.
            if wParam != 0 {
                onEndSession()
                onQuit()
            }
            return 0
        }
        if message == Win32.wmClose {
            // Not DestroyWindow: remove() does that after the loop ends, together with the icon. #2569: the flush runs
            // here too, as Restart Manager may end the process soon after a WM_CLOSE it sent.
            onEndSession()
            onQuit()
            return 0
        }
        if message == taskbarCreated, taskbarCreated != 0 {
            // Explorer restarted: the old icon is gone with it.
            added = false
            if !addIcon() { Console.error("prosper: tray re-add after an Explorer restart failed, error \(GetLastError())") }
            return 0
        }
        return nil
    }

    /// The right-click menu. SetForegroundWindow first and a WM_NULL after are the documented pair that lets the menu
    /// close on an outside click. The choice arrives as WM_COMMAND.
    private func showMenu() {
        guard let menu = CreatePopupMenu() else {
            Console.error("prosper: CreatePopupMenu failed, error \(GetLastError())")
            return
        }
        defer { _ = DestroyMenu(menu) }
        // #2574: "Launcher" above the existing item, only when the shell wired it.
        // #2579 (QA q1583 n3): its title carries the hotkey, or that the hotkey is taken by another app.
        if onLauncher != nil { append(menu, extras.launcherTitle(), Tray.launcherCommand) }
        // #2571: "Clipboard history" below it, only when the shell wired it.
        if onClipboardHistory != nil { append(menu, extras.clipboardHistoryTitle(), Tray.clipboardHistoryCommand) }
        // #2579: "Start at login", checked while the Run value is there (read when the menu opens), and "Open settings
        // file".
        if let startAtLogin = extras.startAtLogin {
            append(menu, "Start at login", Tray.startAtLoginCommand, flags: startAtLogin.isOn() ? 0x8 : 0x0)  // MF_CHECKED
        }
        if extras.onOpenSettings != nil { append(menu, "Open settings file", Tray.openSettingsCommand) }
        // #2595: "Check for updates", only when the updater runs (a packaged build, not a test run).
        if extras.onCheckForUpdates != nil { append(menu, "Check for updates", Tray.checkForUpdatesCommand) }
        let appended = "Quit Prosper".withCString(encodedAs: UTF16.self) {
            AppendMenuW(menu, 0x0, UINT_PTR(Tray.quitCommand), $0)  // MF_STRING
        }
        guard appended else { return }
        var point = POINT()
        _ = GetCursorPos(&point)
        _ = SetForegroundWindow(hwnd)
        _ = TrackPopupMenu(menu, 0x0002 | 0x0020, point.x, point.y, 0, hwnd, nil)  // TPM_RIGHTBUTTON | TPM_BOTTOMALIGN
        _ = PostMessageW(hwnd, Win32.wmNull, 0, 0)
    }

    /// AppendMenuW(MF_STRING | `flags`); a failure is logged and the menu shows without the item.
    private func append(_ menu: HMENU, _ title: String, _ command: UINT, flags: UINT = 0x0) {
        let added = title.withCString(encodedAs: UTF16.self) {
            AppendMenuW(menu, flags, UINT_PTR(command), $0)  // MF_STRING is 0
        }
        if !added { Console.error("prosper: AppendMenuW(\(title)) failed, error \(GetLastError())") }
    }
}

/// #2579: what the shell adds to the tray menu beyond Launcher, Clipboard history and Quit. Every closure runs on the
/// loop thread (the tray window's procedure).
struct TrayExtras {
    /// The "Launcher" and "Clipboard history" titles, asked each time the menu opens.
    var launcherTitle: () -> String = { "Launcher" }
    var clipboardHistoryTitle: () -> String = { "Clipboard history" }
    /// "Start at login": `isOn` sets the check mark when the menu opens, `toggle` runs on the click. Nil leaves the
    /// item out (the self-test).
    var startAtLogin: (isOn: () -> Bool, toggle: () -> Void)?
    /// "Open settings file"; nil leaves the item out.
    var onOpenSettings: (() -> Void)?
    /// #2595: "Check for updates" (the updater's check, with its own window); nil leaves the item out (updater off).
    var onCheckForUpdates: (() -> Void)?
}

func trayWindowProc(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    if let tray = Tray.current, tray.owns(hwnd), let result = tray.handle(message, wParam, lParam) { return result }
    return DefWindowProcW(hwnd, message, wParam, lParam)
}

extension Tray {
    fileprivate func owns(_ window: HWND?) -> Bool { window == hwnd }
}

/// #2569 (QA q1566 n4, binding): TrackPopupMenu runs a modal loop of its own that dispatches Win32 messages but never
/// waits on the main queue's handle or drains it (MessageLoop.run is not running), so `@MainActor` jobs and
/// `DispatchQueue.main` blocks stall while the tray menu is open. Between WM_ENTERMENULOOP and WM_EXITMENULOOP a
/// window timer fires every `intervalMilliseconds`; the menu's loop dispatches its WM_TIMER to the window, which drains
/// the main queue with the same drain MessageLoop uses (MainQueuePump.drain).
final class MenuLoopPump {
    static let timerId: UINT_PTR = 0x5052  // 'PR'; the tray window has no other timer
    static let intervalMilliseconds: UINT = 15

    private let drain: () -> Void
    private(set) var running = false

    init(drain: @escaping () -> Void) {
        self.drain = drain
    }

    /// True when `message` was the pump's (the window procedure returns 0 for it).
    func handle(_ hwnd: HWND, _ message: UINT, _ wParam: WPARAM) -> Bool {
        if message == Win32.wmEnterMenuLoop {
            if !running {
                running = SetTimer(hwnd, MenuLoopPump.timerId, MenuLoopPump.intervalMilliseconds, nil) != 0
                if !running { Console.error("prosper: menu-loop pump SetTimer failed, error \(GetLastError())") }
            }
            return true
        }
        if message == Win32.wmExitMenuLoop {
            if running {
                _ = KillTimer(hwnd, MenuLoopPump.timerId)
                running = false
            }
            return true
        }
        if message == Win32.wmTimer, wParam == MenuLoopPump.timerId {
            drain()
            return true
        }
        return false
    }
}
#endif
