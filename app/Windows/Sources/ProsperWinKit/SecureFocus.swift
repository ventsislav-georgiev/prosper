// The foreground window's process and whether its focused control may take a snippet (#2577, W9;
// docs/windows-app-design.md section 4 "Secure input, fail closed" and section 8, QA q1556 W9 and q1558 n1).
//
// Windows has no system secure-input flag, so the expander's `secureInputActive` (true by default in ProsperCore)
// reads false only when this file has positively established that the focused control is not a password field:
//
//   - the foreground process opens (PROCESS_QUERY_LIMITED_INFORMATION) and its token says it is NOT elevated; a process
//     that does not open, a token that does not answer, or an elevated process reads as secure (UIPI blocks both the
//     hook and the injection there, and an elevated prompt is where passwords are typed);
//   - the focused control is a classic EDIT or RichEdit window whose style has no ES_PASSWORD bit.
//
// Everything else is UNKNOWN, and unknown reads as secure: no foreground window (the secure desktop, a switch in
// progress), a focused window of any other class (browser and Electron pages, where every field shares one HWND, and
// UI Automation is not asked in this slice), a failed class or style read. The reading is taken on every key by the
// router (cheap user32 and kernel32 calls, no COM; the process facts are kept per foreground window and pid,
// `ProcessFactsCache`, QA q1576 n4) and again at injection time, where the focus window and the exe must still be the
// ones the keyword was typed in (QA q1556 W9 a, b).
//
// Ignored apps match the FOREGROUND WINDOW's exe (QA q1558 n1, binding): a classic console window belongs to
// conhost.exe or OpenConsole.exe, Windows Terminal is WindowsTerminal.exe, so those three are the defaults, never
// powershell.exe or cmd.exe. The console window classes count as terminals too, whichever process
// GetWindowThreadProcessId reports for them.
//
// The policy is pure and builds on the Mac (the tests run it there); only `Win32Focus` calls Win32.
import Foundation

#if os(Windows)
import WinSDK
#endif

/// What is known about the focused control.
public enum FocusSecurity: Equatable, Sendable {
    /// Positively established: a non-elevated process, a classic edit control without ES_PASSWORD.
    case notSecure
    /// A password field, an elevated foreground process, or one that could not be opened.
    case secure
    /// Not established either way.
    case unknown

    /// Fails closed: only a definite "not a password field" lets a snippet expand.
    public var readsAsSecure: Bool { self != .notSecure }
}

/// One reading of the foreground, taken by the router for every key and again before an injection.
public struct FocusReading: Equatable, Sendable {
    /// GetGUIThreadInfo's hwndFocus as an integer, 0 when there is none.
    public var focusWindow: UInt
    /// The lowercased file name of the foreground window's process image ("windowsterminal.exe"), nil when unknown.
    public var exeName: String?
    /// The lowercased class of the foreground window ("consolewindowclass"), nil when unknown.
    public var windowClass: String?
    public var security: FocusSecurity

    public init(focusWindow: UInt, exeName: String?, windowClass: String?, security: FocusSecurity) {
        self.focusWindow = focusWindow
        self.exeName = exeName
        self.windowClass = windowClass
        self.security = security
    }

    /// Nothing known: reads as secure.
    public static let unknown = FocusReading(focusWindow: 0, exeName: nil, windowClass: nil, security: .unknown)
}

public enum SecureFocus {
    /// The shipped ignore list (QA q1558 n1): the foreground exes of Windows Terminal and of a classic console.
    public static let defaultIgnoredExes: [String] = ["windowsterminal.exe", "conhost.exe", "openconsole.exe"]

    /// Foreground window classes that are terminals whatever process they report: the classic console, Windows
    /// Terminal's top-level window, and the pseudo console's window. Lowercased.
    public static let terminalWindowClasses: Set<String> = [
        "consolewindowclass", "cascadia_hosting_window_class", "pseudoconsolewindow",
    ]

    /// ES_PASSWORD (WinUser.h): an edit control that shows bullets.
    public static let esPassword: UInt32 = 0x0020

    /// The lowercased file name of a Win32 image path: "C:\Windows\System32\conhost.exe" gives "conhost.exe". Nil for
    /// an empty name. Both separators are accepted (a QueryFullProcessImageNameW path uses backslashes).
    public static func exeName(fromImagePath path: String) -> String? {
        let name = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? ""
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    /// Whether `exe` (the foreground window's exe name) is on `ignored`, case-insensitively and by file name only.
    public static func ignores(exe: String, ignored: [String]) -> Bool {
        guard let name = exeName(fromImagePath: exe) else { return false }
        return ignored.contains { exeName(fromImagePath: $0) == name }
    }

    /// Whether the foreground window is a terminal by its class.
    public static func isTerminalWindow(_ windowClass: String?) -> Bool {
        guard let windowClass else { return false }
        return terminalWindowClasses.contains(windowClass.lowercased())
    }

    /// The focused control's own answer: a classic EDIT or RichEdit window says it by its style; any other class,
    /// or a class or style that could not be read, is unknown.
    public static func classify(className: String?, style: UInt32?) -> FocusSecurity {
        guard let className, let style else { return .unknown }
        let lower = className.lowercased()
        guard lower == "edit" || lower.hasPrefix("richedit") else { return .unknown }
        return style & esPassword != 0 ? .secure : .notSecure
    }

    /// The reading's security from the process facts and the control's answer. A process that did not open is
    /// secure; a token that did not answer is unknown; an elevated one is secure; otherwise the control decides.
    public static func security(processOpened: Bool, elevated: Bool?, control: FocusSecurity) -> FocusSecurity {
        guard processOpened else { return .secure }
        guard let elevated else { return .unknown }
        if elevated { return .secure }
        return control
    }
}

/// QA q1576 n4: the foreground process's facts (image name, elevation) for the last (foreground window, pid), so the
/// reading on every key does not open the process and its token again. One entry; a different window or pid reloads.
/// Only a complete answer is kept (the process opened and its token answered): a failure is asked again on the next
/// key, still failing closed meanwhile. A process's image and elevation do not change while it runs, and a window
/// number reused after its process ended comes with another pid.
public final class ProcessFactsCache: @unchecked Sendable {
    public struct Facts: Equatable, Sendable {
        public var opened: Bool
        public var exe: String?
        public var elevated: Bool?

        public init(opened: Bool, exe: String?, elevated: Bool?) {
            self.opened = opened
            self.exe = exe
            self.elevated = elevated
        }
    }

    private let lock = NSLock()
    private var window: UInt = 0
    private var pid: UInt32 = 0
    private var facts: Facts?

    public init() {}

    /// The kept facts when `window` and `pid` are the last ones, else `load()`'s, kept when complete.
    public func facts(window: UInt, pid: UInt32, load: () -> Facts) -> Facts {
        lock.lock()
        if let facts, self.window == window, self.pid == pid {
            lock.unlock()
            return facts
        }
        lock.unlock()
        let loaded = load()
        lock.lock()
        if loaded.opened, loaded.elevated != nil {
            self.window = window
            self.pid = pid
            facts = loaded
        } else {
            facts = nil
        }
        lock.unlock()
        return loaded
    }
}

#if os(Windows)
extension Win32 {
    /// PROCESS_QUERY_LIMITED_INFORMATION (WinNT.h).
    static let processQueryLimitedInformation: DWORD = 0x1000
    /// TOKEN_QUERY (WinNT.h).
    static let tokenQuery: DWORD = 0x0008
    /// GWL_STYLE (WinUser.h).
    static let gwlStyle: Int32 = -16
}

/// The real foreground reading. Every call is a cheap user32 or kernel32 query, so it is made for every key (on the
/// main queue, while the low-level hook waits for the answer); UI Automation (COM, cross-process) is not asked here.
public enum Win32Focus {
    /// QA q1576 n4.
    static let processCache = ProcessFactsCache()

    public static func read() -> FocusReading {
        guard let foreground = GetForegroundWindow() else { return .unknown }
        var pid: DWORD = 0
        let thread = GetWindowThreadProcessId(foreground, &pid)
        guard thread != 0, pid != 0 else { return .unknown }
        let windowClass = className(foreground)?.lowercased()

        var info = GUITHREADINFO()
        info.cbSize = DWORD(MemoryLayout<GUITHREADINFO>.size)
        let focus: HWND? = GetGUIThreadInfo(thread, &info) ? info.hwndFocus : nil
        let control: FocusSecurity
        if let focus {
            control = SecureFocus.classify(className: className(focus), style: style(focus))
        } else {
            control = .unknown
        }
        let process = processCache.facts(window: UInt(bitPattern: foreground), pid: UInt32(pid)) {
            let facts = processFacts(pid)
            return ProcessFactsCache.Facts(opened: facts.opened, exe: facts.exe, elevated: facts.elevated)
        }
        return FocusReading(
            focusWindow: focus.map { UInt(bitPattern: $0) } ?? 0,
            exeName: process.exe,
            windowClass: windowClass,
            security: SecureFocus.security(processOpened: process.opened, elevated: process.elevated, control: control))
    }

    /// GetClassNameW; nil when it fails.
    static func className(_ hwnd: HWND) -> String? {
        var buffer = [WCHAR](repeating: 0, count: 256)
        let count = GetClassNameW(hwnd, &buffer, Int32(buffer.count))
        guard count > 0, Int(count) < buffer.count else { return nil }
        return String(decoding: buffer.prefix(Int(count)), as: UTF16.self)
    }

    /// GetWindowLongPtrW(GWL_STYLE); nil when it fails (0 with a last error set).
    static func style(_ hwnd: HWND) -> UInt32? {
        SetLastError(0)
        let value = GetWindowLongPtrW(hwnd, Win32.gwlStyle)
        if value == 0, GetLastError() != 0 { return nil }
        return UInt32(truncatingIfNeeded: value)
    }

    /// Opens the process for limited query: its image name and whether its token is elevated (nil when the token
    /// does not open or answer, which an elevated process gives a normal one).
    static func processFacts(_ pid: DWORD) -> (opened: Bool, exe: String?, elevated: Bool?) {
        guard let process = OpenProcess(Win32.processQueryLimitedInformation, false, pid) else {
            return (false, nil, nil)
        }
        defer { _ = CloseHandle(process) }

        var path = [WCHAR](repeating: 0, count: 1024)
        var size = DWORD(path.count)
        var exe: String?
        if QueryFullProcessImageNameW(process, 0, &path, &size), size > 0, Int(size) < path.count {
            exe = SecureFocus.exeName(fromImagePath: String(decoding: path.prefix(Int(size)), as: UTF16.self))
        }

        var token: HANDLE?
        guard OpenProcessToken(process, Win32.tokenQuery, &token), let token else { return (true, exe, nil) }
        defer { _ = CloseHandle(token) }
        var elevation = TOKEN_ELEVATION()
        var returned: DWORD = 0
        guard GetTokenInformation(token, TokenElevation, &elevation, DWORD(MemoryLayout<TOKEN_ELEVATION>.size),
                                  &returned)
        else { return (true, exe, nil) }
        return (true, exe, elevation.TokenIsElevated != 0)
    }
}
#endif
