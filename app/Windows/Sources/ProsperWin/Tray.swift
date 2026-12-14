// The notification-area (tray) icon (#2567, docs/windows-app-design.md section 4 "Tray icon"): the default
// application icon with a right-click menu of one item, "Quit Prosper". Later slices add the other items.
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

    private let hwnd: HWND
    private var data: NOTIFYICONDATAW
    private let taskbarCreated: UINT
    private var versionFour = false
    private var added = false
    private let onQuit: () -> Void

    /// Adds the icon. Nil, with the reason on stderr, when the window or the icon cannot be created.
    static func add(onQuit: @escaping () -> Void) -> Tray? {
        guard let hwnd = makeWindow(className: "ProsperTrayWindow", messageOnly: false, proc: trayWindowProc) else {
            Console.error("prosper: tray unavailable (no window)")
            return nil
        }
        let tray = Tray(hwnd: hwnd, onQuit: onQuit)
        Tray.current = tray
        guard tray.addIcon() else {
            Console.error("prosper: tray unavailable (Shell_NotifyIconW NIM_ADD failed, error \(GetLastError()))")
            Tray.current = nil
            _ = DestroyWindow(hwnd)
            return nil
        }
        return tray
    }

    private init(hwnd: HWND, onQuit: @escaping () -> Void) {
        self.hwnd = hwnd
        self.onQuit = onQuit
        taskbarCreated = "TaskbarCreated".withCString(encodedAs: UTF16.self) { RegisterWindowMessageW($0) }
        var data = NOTIFYICONDATAW()
        data.cbSize = DWORD(MemoryLayout<NOTIFYICONDATAW>.size)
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
        if message == Tray.callbackMessage {
            let event = UINT(truncatingIfNeeded: lParam & 0xFFFF)
            if event == (versionFour ? Win32.wmContextMenu : Win32.wmRButtonUp) { showMenu() }
            return 0
        }
        if message == Win32.wmCommand {
            if UINT(truncatingIfNeeded: wParam & 0xFFFF) == Tray.quitCommand { onQuit() }
            return 0
        }
        if message == Win32.wmQueryEndSession {
            // TRUE: Prosper agrees to close (nothing unsaved to ask about). The close itself comes with WM_ENDSESSION.
            return 1
        }
        if message == Win32.wmEndSession {
            // wParam FALSE: the session end or the close was cancelled, keep running.
            if wParam != 0 { onQuit() }
            return 0
        }
        if message == Win32.wmClose {
            // Not DestroyWindow: remove() does that after the loop ends, together with the icon.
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
}

func trayWindowProc(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    if let tray = Tray.current, tray.owns(hwnd), let result = tray.handle(message, wParam, lParam) { return result }
    return DefWindowProcW(hwnd, message, wParam, lParam)
}

extension Tray {
    fileprivate func owns(_ window: HWND?) -> Bool { window == hwnd }
}
#endif
