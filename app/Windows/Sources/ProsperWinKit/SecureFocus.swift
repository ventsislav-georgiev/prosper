// The foreground window's process and whether its focused control may take a snippet (#2577, W9;
// docs/windows-app-design.md section 4 "Secure input, fail closed" and section 8, QA q1556 W9 and q1558 n1).
//
// Windows has no system secure-input flag, so the expander's `secureInputActive` (true by default in ProsperCore)
// reads false only when this file has positively established that the focused control is not a password field:
//
//   - the foreground process opens (PROCESS_QUERY_LIMITED_INFORMATION) and its token says it is NOT elevated; a process
//     that does not open, a token that does not answer, or an elevated process reads as secure (UIPI blocks both the
//     hook and the injection there, and an elevated prompt is where passwords are typed);
//   - the focused control is a classic EDIT or RichEdit window whose style has no ES_PASSWORD bit (the fast path), or
//     (#2590) UI Automation answered a definite VARIANT_FALSE for IsPassword on the focus event of this same focus
//     window, pid and focus generation (`UIAutomationFocus`, published in the cell `FocusVerdictCache`). A positive
//     ES_PASSWORD, or a UIA IsPassword true, is secure whatever the other says (`control(classic:automation:)`).
//
// Everything else is UNKNOWN, and unknown reads as secure: no foreground window (the secure desktop, a switch in
// progress), a focused window of another class that UIA has not positively cleared (no answer, an error, a timeout, a
// focus event not yet evaluated, another window or pid than the one evaluated), a failed class or style read. The
// reading is taken on every key by the router (cheap user32 and kernel32 calls and a cell lookup, no COM: UIA is asked
// on the FocusWatchThread when the focus moves, never on the hook thread; the process facts are kept per foreground
// window and pid,
// `ProcessFactsCache`, QA q1576 n4) and again at injection time, where the focus window, the exe and the focus
// generation must still be the ones the keyword was typed in (QA q1556 W9 a, b).
//
// Accepted limit (QA q1556 W9): terminals (conhost, Windows Terminal, and sudo, ssh or runas prompts inside them) never
// report IsPassword, so UIA cannot see a password typed there. They are kept out by the exe list and the console
// window classes below, not by UIA.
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
    /// #2590: the focus generation (`FocusVerdictCache`) the reading was taken in; it moves on every focus event, also
    /// between two fields of one HWND (a browser page), so a keyword is never completed or injected across it.
    public var focusGeneration: UInt64

    public init(focusWindow: UInt, exeName: String?, windowClass: String?, security: FocusSecurity,
                focusGeneration: UInt64 = 0) {
        self.focusWindow = focusWindow
        self.exeName = exeName
        self.windowClass = windowClass
        self.security = security
        self.focusGeneration = focusGeneration
    }

    /// Nothing known: reads as secure.
    public static let unknown = FocusReading(focusWindow: 0, exeName: nil, windowClass: nil, security: .unknown)
}

public enum SecureFocus {
    /// The shipped ignore list (QA q1558 n1): the foreground exes of Windows Terminal and of a classic console, and
    /// (#2598, QA q1583 n5) Prosper's own, so a keyword typed into the launcher popup's or the history list's search
    /// edit (query fields) is never expanded there.
    public static let defaultIgnoredExes: [String] = ["windowsterminal.exe", "conhost.exe", "openconsole.exe",
                                                      "prosper.exe"]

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

    /// #2590: the control's answer from the classic check and UI Automation's cached verdict. Either one saying secure
    /// (ES_PASSWORD, or IsPassword true) is secure, so UIA never turns a positive ES_PASSWORD into notSecure; a classic
    /// edit without ES_PASSWORD is notSecure (the fast path); otherwise UIA decides (unknown unless a definite no).
    public static func control(classic: FocusSecurity, automation: FocusSecurity) -> FocusSecurity {
        if classic == .secure { return .secure }
        if automation == .secure { return .secure }
        if classic == .notSecure { return .notSecure }
        return automation
    }

    /// The reading's security from the process facts and the control's answer. A process that did not open is
    /// secure; a token that did not answer is unknown; an elevated one is secure; otherwise the control decides.
    public static func security(processOpened: Bool, elevated: Bool?, control: FocusSecurity) -> FocusSecurity {
        guard processOpened else { return .secure }
        guard let elevated else { return .unknown }
        if elevated { return .secure }
        return control
    }

    /// #2590: the reading from its parts, as `Win32Focus.read` builds it: UIA's verdict for this focus window and pid
    /// when the current focus generation was evaluated (`automation.verdict`: the cell only, never a UIA call),
    /// combined with the classic check, under the process rule; the reading carries the current focus generation.
    ///
    /// QA q1586 n3: with a `diagnostic`, a reading whose (window, pid) is not the one the current generation was
    /// evaluated for is noted there with `foreground` (one line per new foreground window). The reading itself is the
    /// same either way (fails closed). The verdict and the key are two reads of the cell; a focus event between them
    /// can at worst log one line for a window that was just evaluated (it decides nothing).
    public static func reading(focusWindow: UInt, pid: UInt32, windowClass: String?, classic: FocusSecurity,
                               process: ProcessFactsCache.Facts, automation: FocusWatch,
                               diagnostic: FocusKeyDiagnostic? = nil, foreground: UInt = 0) -> FocusReading {
        let verdict = automation.verdict(window: focusWindow, pid: pid)
        if let diagnostic {
            let unmatched = automation.cell.unmatchedKey(window: focusWindow, pid: pid)
            diagnostic.note(foreground: foreground, unmatched: unmatched, focusWindow: focusWindow, pid: pid,
                            exe: process.exe)
        }
        let combined = SecureFocus.control(classic: classic, automation: verdict.security)
        return FocusReading(focusWindow: focusWindow, exeName: process.exe, windowClass: windowClass,
                            security: SecureFocus.security(processOpened: process.opened, elevated: process.elevated,
                                                           control: combined),
                            focusGeneration: verdict.generation)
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
/// main queue, while the low-level hook waits for the answer); UI Automation (COM, cross-process) is not asked here,
/// only its published verdict (#2590: asked on the FocusWatchThread when the focus moves, UIAutomationFocus.swift).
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
        info.cbSize = DWORD(MemoryLayout<GUITHREADINFO>.stride)
        let focus: HWND? = GetGUIThreadInfo(thread, &info) ? info.hwndFocus : nil
        let focusWindow = focus.map { UInt(bitPattern: $0) } ?? 0
        let classic: FocusSecurity
        if let focus {
            classic = SecureFocus.classify(className: className(focus), style: style(focus))
        } else {
            classic = .unknown
        }
        return SecureFocus.reading(focusWindow: focusWindow, pid: UInt32(pid), windowClass: windowClass,
                                   classic: classic, process: foregroundFacts(foreground, pid: pid),
                                   automation: UIAutomationFocus.watch,
                                   diagnostic: UIAutomationFocus.keyDiagnostic,
                                   foreground: UInt(bitPattern: foreground))
    }

    /// The foreground process's facts through `processCache` (QA q1576 n4); also read by the focus evaluation on the
    /// FocusWatchThread (#2590), which the cache's lock allows.
    static func foregroundFacts(_ foreground: HWND, pid: DWORD) -> ProcessFactsCache.Facts {
        processCache.facts(window: UInt(bitPattern: foreground), pid: UInt32(pid)) {
            let facts = processFacts(pid)
            return ProcessFactsCache.Facts(opened: facts.opened, exe: facts.exe, elevated: facts.elevated)
        }
    }

    /// GetGUIThreadInfo's hwndFocus of the foreground window's thread, nil when there is none (#2590: the focus that is
    /// already there when the focus hook starts).
    static func currentFocusWindow() -> HWND? {
        guard let foreground = GetForegroundWindow() else { return nil }
        let thread = GetWindowThreadProcessId(foreground, nil)
        guard thread != 0 else { return nil }
        var info = GUITHREADINFO()
        info.cbSize = DWORD(MemoryLayout<GUITHREADINFO>.stride)
        return GetGUIThreadInfo(thread, &info) ? info.hwndFocus : nil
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
        guard GetTokenInformation(token, TokenElevation, &elevation, DWORD(MemoryLayout<TOKEN_ELEVATION>.stride),
                                  &returned)
        else { return (true, exe, nil) }
        return (true, exe, elevation.TokenIsElevated != 0)
    }
}
#endif
