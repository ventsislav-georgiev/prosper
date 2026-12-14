// The keystroke feed of snippet expansion (#2577, W9; docs/windows-app-design.md section 4 "Text expansion"):
// a WH_KEYBOARD_LL hook installed on the shell's main (loop) thread, whose callback turns each KBDLLHOOKSTRUCT into a
// `SnippetKeyEvent` and hands it to `KeyboardHookRouter`, the pure seam in front of ProsperCore's SnippetExpander.
//
// The router, per key down:
//   1. skips Prosper's own injected events (dwExtraInfo == 'PROS'), so an expansion never feeds itself;
//   2. reads the focus (`FocusReading`, SecureFocus.swift) and clears the expander's buffer when the focus window
//      changed since the last key (QA q1556 W9 b, c: a keyword is never completed across two fields);
//   3. on a reading that is secure or unknown, or a terminal window, clears the buffer and lets the key through
//      without showing it to the expander, so a password keystroke never sits in the typed buffer (QA q1556 W9 c);
//   4. otherwise calls `SnippetExpander.handle`, with the foreground exe as the bundle id its `ignoresApp` checks.
// True from the router swallows the key (the expander's trigger key); the hook then returns 1, else it calls the next
// hook. The callback must return fast (Windows drops a hook past LowLevelHooksTimeout): the injection and the
// snippets.json re-read are queued through `SnippetKeyboard.afterKey`, never run in it.
//
// The buffer is cleared through the expander's own rule: a caret-move key (VK_LEFT, typed nothing) restarts it.
//
// Tests and the self-test drive the router with fake events; only `KeyboardHook.install` calls SetWindowsHookExW, and
// nothing under XCTest installs it.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// One low-level key event as the router sees it.
public struct SnippetKeyEvent: Equatable, Sendable {
    /// KBDLLHOOKSTRUCT.vkCode.
    public var virtualKey: UInt32
    /// WM_KEYDOWN or WM_SYSKEYDOWN (false for the releases).
    public var isKeyDown: Bool
    /// KBDLLHOOKSTRUCT.dwExtraInfo: `WindowsSnippetKeyboard.ownEventTag` on Prosper's own events.
    public var extraInfo: UInt
    /// The text the key types in the foreground layout (ToUnicodeEx), "" for none.
    public var typed: String
    public var control: Bool
    public var alt: Bool
    /// Either Windows key.
    public var windows: Bool

    public init(virtualKey: UInt32, isKeyDown: Bool = true, extraInfo: UInt = 0, typed: String = "",
                control: Bool = false, alt: Bool = false, windows: Bool = false) {
        self.virtualKey = virtualKey
        self.isKeyDown = isKeyDown
        self.extraInfo = extraInfo
        self.typed = typed
        self.control = control
        self.alt = alt
        self.windows = windows
    }
}

/// The pure seam between the hook and the expander. See the file header.
@MainActor
public final class KeyboardHookRouter {
    public let expander: SnippetExpander
    private let focus: @MainActor () -> FocusReading
    /// The reading the last key down was judged on; the expander's `secureInputActive` reads it.
    public private(set) var lastReading: FocusReading = .unknown
    private var lastFocusWindow: UInt?

    public init(expander: SnippetExpander, focus: @escaping @MainActor () -> FocusReading) {
        self.expander = expander
        self.focus = focus
    }

    /// True when the key is swallowed (an expansion fired on it).
    public func handle(_ event: SnippetKeyEvent) -> Bool {
        guard event.extraInfo != WindowsSnippetKeyboard.ownEventTag else { return false }
        guard event.isKeyDown else { return false }
        let reading = focus()
        lastReading = reading
        if lastFocusWindow != reading.focusWindow {
            lastFocusWindow = reading.focusWindow
            clearBuffer()
        }
        if reading.security.readsAsSecure || SecureFocus.isTerminalWindow(reading.windowClass) {
            clearBuffer()
            return false
        }
        // AltGr arrives as Ctrl+Alt and types text ("@" on a German layout): neither modifier then counts as a chord.
        let altGr = event.control && event.alt
        return expander.handle(keyCode: Int64(event.virtualKey), typed: event.typed,
                               controlHeld: event.control && !altGr,
                               optionHeld: event.alt && !altGr,
                               commandHeld: event.windows || (event.alt && !altGr),
                               bundleId: reading.exeName)
    }

    /// Restarts the expander's typed buffer with a caret-move key that types nothing.
    private func clearBuffer() {
        guard !expander.buffer.isEmpty else { return }
        _ = expander.handle(keyCode: Int64(WindowsSnippetKeyboard.vkLeft), typed: "", controlHeld: false,
                            optionHeld: false, commandHeld: false, bundleId: nil)
    }
}

/// Builds the Windows expander around the three seams and the router that feeds it.
public enum WindowsSnippets {
    /// The expander's `secureInputActive` reads the router's last reading (secure when there is no router), so the
    /// core's own gate and the router agree; no fill-in panel exists on Windows, so `frontmostPID` stays nil and an
    /// `{argument}` snippet is left as typed.
    @MainActor
    public static func router(library: any SnippetLibrary, preferences: any SnippetPreferences,
                              keyboard: WindowsSnippetKeyboard,
                              focus: @escaping @MainActor () -> FocusReading) -> KeyboardHookRouter {
        let expander = SnippetExpander(preferences: preferences, library: library, keyboard: keyboard)
        let router = KeyboardHookRouter(expander: expander, focus: focus)
        expander.secureInputActive = { [weak router] in router?.lastReading.security.readsAsSecure ?? true }
        return router
    }
}

#if os(Windows)
extension Win32 {
    /// WH_KEYBOARD_LL (WinUser.h).
    static let whKeyboardLL: Int32 = 13
    /// HC_ACTION.
    static let hcAction: Int32 = 0
    static let wmKeyDown: UInt = 0x0100
    static let wmSysKeyDown: UInt = 0x0104
    /// ToUnicodeEx flag bit 2: do not change the keyboard state (Windows 10 1607+), so a dead key is not consumed.
    static let toUnicodeNoStateChange: UINT = 0x4
    /// VK_PACKET: a KEYEVENTF_UNICODE event; its scan code is the UTF-16 unit.
    static let vkPacket: DWORD = 0xE7
}

/// The low-level keyboard hook. Installed once, on the shell's loop thread (a WH_KEYBOARD_LL callback runs on the
/// thread that installed it, while that thread waits for or peeks messages: MessageLoop.run).
public enum KeyboardHook {
    /// Written on the loop thread before the hook is set and read only by the callback on that thread.
    nonisolated(unsafe) fileprivate static var router: KeyboardHookRouter?
    nonisolated(unsafe) private static var hook: HHOOK?

    /// SetWindowsHookExW(WH_KEYBOARD_LL). False (GetLastError in `error`) when Windows refused it.
    @MainActor
    public static func install(_ router: KeyboardHookRouter) -> (installed: Bool, error: UInt32) {
        guard hook == nil else { return (true, 0) }
        KeyboardHook.router = router
        hook = SetWindowsHookExW(Win32.whKeyboardLL, keyboardHookProc, GetModuleHandleW(nil), 0)
        guard hook != nil else {
            KeyboardHook.router = nil
            return (false, GetLastError())
        }
        return (true, 0)
    }

    @MainActor
    public static func uninstall() {
        if let hook { _ = UnhookWindowsHookEx(hook) }
        hook = nil
        router = nil
    }

    /// The text `vk` types in the foreground thread's layout, from the live modifier state, without changing the
    /// keyboard state; "" for none or a dead key.
    static func typedText(virtualKey vk: DWORD, scanCode: DWORD) -> String {
        if vk == Win32.vkPacket {
            guard scanCode <= 0xFFFF else { return "" }
            return String(decoding: [UInt16(scanCode)], as: UTF16.self)
        }
        var state = [BYTE](repeating: 0, count: 256)
        // VK_SHIFT, VK_CONTROL, VK_MENU and their left and right forms.
        for key in [0x10, 0x11, 0x12, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5] where GetAsyncKeyState(Int32(key)) < 0 {
            state[key] = 0x80
        }
        if GetKeyState(0x14) & 1 != 0 { state[0x14] = 0x01 }  // VK_CAPITAL toggled
        let thread = GetWindowThreadProcessId(GetForegroundWindow(), nil)
        let layout = GetKeyboardLayout(thread)
        var buffer = [WCHAR](repeating: 0, count: 8)
        let count = ToUnicodeEx(UINT(vk), UINT(scanCode), &state, &buffer, Int32(buffer.count),
                                Win32.toUnicodeNoStateChange, layout)
        guard count > 0, Int(count) <= buffer.count else { return "" }
        return String(decoding: buffer.prefix(Int(count)), as: UTF16.self)
    }
}

/// The WH_KEYBOARD_LL callback. Returns 1 to swallow the key, else the next hook's answer.
func keyboardHookProc(_ code: Int32, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    if code == Win32.hcAction, let router = KeyboardHook.router,
       let info = UnsafePointer<KBDLLHOOKSTRUCT>(bitPattern: Int(lParam))?.pointee {
        let message = UInt(wParam)
        let isDown = message == Win32.wmKeyDown || message == Win32.wmSysKeyDown
        let tag = UInt(info.dwExtraInfo)
        var event = SnippetKeyEvent(virtualKey: info.vkCode, isKeyDown: isDown, extraInfo: tag)
        if isDown, tag != WindowsSnippetKeyboard.ownEventTag {
            event.typed = KeyboardHook.typedText(virtualKey: info.vkCode, scanCode: info.scanCode)
            event.control = GetAsyncKeyState(0x11) < 0  // VK_CONTROL
            event.alt = GetAsyncKeyState(0x12) < 0      // VK_MENU
            event.windows = GetAsyncKeyState(0x5B) < 0 || GetAsyncKeyState(0x5C) < 0  // VK_LWIN, VK_RWIN
        }
        let keyEvent = event
        let swallow = MainActor.assumeIsolated { router.handle(keyEvent) }
        if swallow { return 1 }
    }
    return CallNextHookEx(nil, code, wParam, lParam)
}
#endif
