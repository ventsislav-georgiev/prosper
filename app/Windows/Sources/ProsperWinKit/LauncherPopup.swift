// The launcher popup (#2574, W5; docs/windows-app-design.md section 4 and section 6 row W5): a borderless topmost
// window with one edit line and one answer line. Typing runs the query through ProsperCore's CommandRouterCore (emoji,
// calc, units, time, currency, in the Mac's order, CommandRouter.swift runUniversal) with no extension host; Enter
// copies the answer and hides; Esc and losing focus hide.
//
//   LauncherModel    the logic, with no window: query in, answer and action out. The tests drive it.
//   LauncherLayout   the popup's frame on a monitor's work area at a DPI, plain arithmetic, tested.
//   LauncherCopy     Enter's copy: W4's ClipboardListener copy-back (so Prosper's own write is skipped by sequence
//                    number), or a plain copy through a ClipboardSource when there is no listener.
//   LauncherPopup    (Windows) the Win32 window, kept thin: it forwards text changes and keys to the model and shows
//                    its answer.
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// The launcher's emoji preferences on Windows: `SettingsKeys.Defaults`.
/// shortcut: settings.json is not read on Windows yet (W10); these are the defaults until it is.
public struct WindowsLauncherPreferences: LauncherPreferences {
    public var emojiSuggestionsEnabled: Bool
    public var emojiGender: EmojiGender
    public var emojiSkinTone: EmojiSkinTone

    public init(emojiSuggestionsEnabled: Bool = SettingsKeys.Defaults.emojiSuggestionsEnabled,
                emojiGender: EmojiGender = SettingsKeys.Defaults.emojiGender,
                emojiSkinTone: EmojiSkinTone = SettingsKeys.Defaults.emojiSkinTone) {
        self.emojiSuggestionsEnabled = emojiSuggestionsEnabled
        self.emojiGender = emojiGender
        self.emojiSkinTone = emojiSkinTone
    }
}

/// One answer: `value` is what Enter copies, `detail` what the answer line shows next to it.
public struct LauncherAnswer: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case emoji, calc, unit, time, currency
    }

    public let kind: Kind
    public let value: String
    public let detail: String

    public init(kind: Kind, value: String, detail: String) {
        self.kind = kind
        self.value = value
        self.detail = detail
    }

    /// The answer line: "= 5", "1.609 km   (mi → km)".
    public var line: String {
        switch kind {
        case .calc: return "= \(value)"
        default: return detail.isEmpty ? value : "\(value)   (\(detail))"
        }
    }
}

/// The keys the popup forwards.
public enum LauncherKey: Sendable {
    case enter, escape
}

/// What the popup does after a key.
public enum LauncherAction: Equatable, Sendable {
    /// Enter with no answer: stay open.
    case none
    /// Enter with an answer: copy this text, then hide.
    case copy(String)
    case hide
}

/// #2574: the launcher's logic, with no window.
@MainActor
public final class LauncherModel {
    public private(set) var query = ""
    /// The current query's answer; nil while it is computed and when there is none.
    public private(set) var answer: LauncherAnswer?
    /// Called when `answer` changes (the popup redraws its answer line).
    public var onChange: @MainActor () -> Void = {}

    private let preferences: any LauncherPreferences
    /// Nil: no currency step (the self-test and the tests; the shell passes one).
    private let currency: CurrencyService?
    private let host: CommandRouterCore.HostProvider
    /// Bumped by every `update`; an answer computed for an older query is dropped.
    private var generation = 0

    public init(preferences: any LauncherPreferences = WindowsLauncherPreferences(), currency: CurrencyService?,
                host: @escaping CommandRouterCore.HostProvider = { nil }) {
        self.preferences = preferences
        self.currency = currency
        self.host = host
    }

    /// The text changed: clears the answer, computes the new one, and keeps it only if no newer `update` started
    /// meanwhile. Returns the answer kept (nil when there is none or it was superseded).
    @discardableResult
    public func update(query: String) async -> LauncherAnswer? {
        generation &+= 1
        let mine = generation
        self.query = query
        if answer != nil {
            answer = nil
            onChange()
        }
        let result = await Self.answer(for: query, preferences: preferences, currency: currency, host: host)
        guard mine == generation else { return nil }
        answer = result
        if result != nil { onChange() }
        return result
    }

    /// Enter copies the answer (nothing without one); Esc hides.
    public func action(for key: LauncherKey) -> LauncherAction {
        switch key {
        case .enter: return answer.map { .copy($0.value) } ?? LauncherAction.none
        case .escape: return .hide
        }
    }

    /// The popup was hidden: the next show starts empty. An answer still being computed is dropped.
    public func reset() {
        generation &+= 1
        query = ""
        answer = nil
    }

    /// CommandRouterCore's answer steps in the Mac's order: emoji, calc, unit, time, currency. Nil for an empty query
    /// or when no step answers.
    public static func answer(for query: String, preferences: any LauncherPreferences, currency: CurrencyService?,
                              host: CommandRouterCore.HostProvider) async -> LauncherAnswer? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let emoji = CommandRouterCore.emojiResult(trimmed, prefs: preferences) {
            return LauncherAnswer(kind: .emoji, value: emoji.emoji, detail: emoji.name)
        }
        if let value = await CommandRouterCore.calcResult(trimmed, host: host) {
            return LauncherAnswer(kind: .calc, value: value, detail: trimmed)
        }
        if let unit = await CommandRouterCore.unitResult(trimmed, host: host) {
            return LauncherAnswer(kind: .unit, value: unit.value, detail: unit.detail)
        }
        if let time = CommandRouterCore.timeResult(trimmed) {
            return LauncherAnswer(kind: .time, value: time.value, detail: time.detail)
        }
        if let currency, let money = await CommandRouterCore.currencyResult(trimmed, host: host, currency: currency) {
            return LauncherAnswer(kind: .currency, value: money.value, detail: money.detail)
        }
        return nil
    }
}

/// #2574: Enter's copy.
@MainActor
public enum LauncherCopy {
    /// Through `listener`'s copy-back when there is one (its own WM_CLIPBOARDUPDATE then records nothing), else one
    /// OpenClipboard, write and CloseClipboard on `plain`. False when the clipboard was busy or a write failed.
    public static func copy(_ text: String, listener: ClipboardListener?, plain: any ClipboardSource) -> Bool {
        if let listener { return listener.copy(.text(text)) }
        guard plain.open() else { return false }
        defer { plain.close() }
        return plain.write(.text(text))
    }
}

/// A rectangle in pixels: screen coordinates for the window, client coordinates for its children.
public struct LauncherRect: Equatable, Sendable {
    public var x: Int32
    public var y: Int32
    public var width: Int32
    public var height: Int32

    public init(x: Int32, y: Int32, width: Int32, height: Int32) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// #2574: the popup's geometry on one monitor. At 96 DPI: 680 wide (narrower on a small work area), two 36-pixel lines
/// with 12-pixel padding, centred horizontally, its top a quarter down the work area; every length scales with DPI.
public struct LauncherLayout: Equatable, Sendable {
    public let window: LauncherRect
    public let edit: LauncherRect
    public let answer: LauncherRect
    /// CreateFontW's cHeight: negative, a character height in pixels.
    public let fontHeight: Int32

    /// The DPI range used: a value outside it (0 when GetDpiForWindow failed) is clamped, 0 to 96.
    public static let dpiRange: ClosedRange<UInt32> = 48...960

    public static func make(workArea: LauncherRect, dpi: UInt32) -> LauncherLayout {
        let usedDpi = Int64(dpi == 0 ? 96 : min(max(dpi, dpiRange.lowerBound), dpiRange.upperBound))
        func scaled(_ value: Int64) -> Int64 { value * usedDpi / 96 }
        let padding = scaled(12), line = scaled(36), margin = scaled(16)
        let workWidth = max(Int64(workArea.width), 0), workHeight = max(Int64(workArea.height), 0)
        let width = max(min(scaled(680), workWidth - 2 * margin), 4 * padding)
        let height = 3 * padding + 2 * line
        let x = Int64(workArea.x) + (workWidth - width) / 2
        let y = Int64(workArea.y) + max(workHeight / 4 - height / 2, 0)
        func clamp(_ value: Int64) -> Int32 { Int32(clamping: value) }
        let inner = width - 2 * padding
        return LauncherLayout(
            window: LauncherRect(x: clamp(x), y: clamp(y), width: clamp(width), height: clamp(height)),
            edit: LauncherRect(x: clamp(padding), y: clamp(padding), width: clamp(inner), height: clamp(line)),
            answer: LauncherRect(x: clamp(padding), y: clamp(2 * padding + line), width: clamp(inner),
                                 height: clamp(line)),
            fontHeight: clamp(-scaled(20)))
    }
}

#if os(Windows)
/// #2574: the popup window. WS_POPUP (no frame, no caption), WS_EX_TOPMOST, WS_EX_TOOLWINDOW (no taskbar button), an
/// EDIT child for the query and a STATIC child for the answer. Created hidden; `show()` places it on the monitor under
/// the cursor and activates it; Esc, losing activation and Enter (after the copy) hide it.
@MainActor
public final class LauncherPopup {
    /// The popup the window procedures serve. Written and read on the loop thread.
    static var current: LauncherPopup?
    static let className = "ProsperLauncherPopup"

    public let model: LauncherModel
    public let window: HWND
    private let edit: HWND
    private let answerLine: HWND
    private let listener: ClipboardListener?
    /// The edit control's own procedure, called for everything the subclass does not take.
    private let editProc: WNDPROC?
    private var font: HFONT?
    private var fontDpi: UINT = 0
    /// Shown and not yet hidden.
    public private(set) var visible = false
    /// Where failures are told (main.swift: stderr), SetForegroundWindow's refusal included.
    public var report: (String) -> Void

    /// Creates the popup hidden. `listener` is W4's clipboard listener (nil: Enter copies with a plain write). Nil,
    /// reported, when the class or a window cannot be created.
    public static func create(model: LauncherModel, listener: ClipboardListener?,
                              report: @escaping (String) -> Void) -> LauncherPopup? {
        let instance = GetModuleHandleW(nil)
        let registered = className.withCString(encodedAs: UTF16.self) { name -> Bool in
            var wc = WNDCLASSEXW()
            wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
            wc.lpfnWndProc = launcherPopupProc
            wc.hInstance = instance
            wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: Win32.idcArrow))
            wc.hbrBackground = HBRUSH(bitPattern: Win32.colorWindow + 1)
            wc.lpszClassName = name
            return RegisterClassExW(&wc) != 0 || GetLastError() == Win32.errorClassAlreadyExists
        }
        guard registered else {
            report("launcher: RegisterClassExW(\(className)) failed, error \(GetLastError())")
            return nil
        }
        // The popup is per-monitor DPI aware (v2) whatever the process is: a window keeps the awareness of the thread
        // context it was created in, so GetDpiForWindow gives the real monitor DPI and the text is not bitmap-scaled.
        let previous = SetThreadDpiAwarenessContext(Win32.dpiAwarenessContextPerMonitorAwareV2)
        defer { if previous != nil { _ = SetThreadDpiAwarenessContext(previous) } }
        let window = className.withCString(encodedAs: UTF16.self) { name in
            CreateWindowExW(Win32.wsExTopmost | Win32.wsExToolWindow, name, name, Win32.wsPopup, 0, 0, 1, 1, nil, nil,
                            instance, nil)
        }
        guard let window else {
            report("launcher: CreateWindowExW(\(className)) failed, error \(GetLastError())")
            return nil
        }
        let edit = child("EDIT", style: Win32.esAutoHScroll, parent: window, id: 1)
        let answer = child("STATIC", style: Win32.ssLeftNoWordWrap | Win32.ssNoPrefix | Win32.ssEndEllipsis,
                           parent: window, id: 2)
        guard let edit, let answer else {
            report("launcher: creating the popup's controls failed, error \(GetLastError())")
            _ = DestroyWindow(window)
            return nil
        }
        // Subclass the edit: a single-line edit control does not tell its parent about Enter or Esc.
        let old = SetWindowLongPtrW(edit, Win32.gwlpWndProc, unsafeBitCast(launcherEditProc as WNDPROC, to: LONG_PTR.self))
        let popup = LauncherPopup(model: model, window: window, edit: edit, answerLine: answer, listener: listener,
                                  editProc: old == 0 ? nil : unsafeBitCast(old, to: WNDPROC.self), report: report)
        current = popup
        model.onChange = { [weak popup] in popup?.showAnswer() }
        return popup
    }

    private static func child(_ className: String, style: DWORD, parent: HWND, id: Int) -> HWND? {
        className.withCString(encodedAs: UTF16.self) { name in
            CreateWindowExW(0, name, nil, Win32.wsChild | Win32.wsVisible | style, 0, 0, 1, 1, parent,
                            HMENU(bitPattern: id), GetModuleHandleW(nil), nil)
        }
    }

    private init(model: LauncherModel, window: HWND, edit: HWND, answerLine: HWND, listener: ClipboardListener?,
                 editProc: WNDPROC?, report: @escaping (String) -> Void) {
        self.model = model
        self.window = window
        self.edit = edit
        self.answerLine = answerLine
        self.listener = listener
        self.editProc = editProc
        self.report = report
    }

    /// Places the popup on the monitor under the cursor, sized for its DPI, shows it topmost and activates it.
    public func show() {
        var point = POINT()
        _ = GetCursorPos(&point)
        var info = MONITORINFO()
        info.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
        var work = LauncherRect(x: 0, y: 0, width: 1024, height: 768)
        if let monitor = MonitorFromPoint(point, Win32.monitorDefaultToNearest), GetMonitorInfoW(monitor, &info) {
            let r = info.rcWork
            work = LauncherRect(x: r.left, y: r.top, width: r.right &- r.left, height: r.bottom &- r.top)
        }
        // Onto that monitor first, so GetDpiForWindow reads its DPI.
        _ = SetWindowPos(window, Win32.hwndTopmost, work.x, work.y, 1, 1, Win32.swpNoActivate)
        let dpi = GetDpiForWindow(window)
        let layout = LauncherLayout.make(workArea: work, dpi: dpi)
        applyFont(dpi: dpi, height: layout.fontHeight)
        for (control, rect) in [(edit, layout.edit), (answerLine, layout.answer)] {
            _ = MoveWindow(control, rect.x, rect.y, rect.width, rect.height, true)
        }
        let frame = layout.window
        visible = true
        _ = SetWindowPos(window, Win32.hwndTopmost, frame.x, frame.y, frame.width, frame.height, Win32.swpShowWindow)
        if !SetForegroundWindow(window) {
            report("launcher: SetForegroundWindow refused (another app holds the foreground lock); the popup shows "
                + "without focus")
        }
        _ = SetFocus(edit)
        _ = SendMessageW(edit, Win32.emSetSel, 0, -1)
    }

    /// The hotkey: shows a hidden popup, hides a shown one (the Mac runner's hotkey toggles too).
    public func toggle() {
        if visible { hide() } else { show() }
    }

    /// Hides the popup and empties it. Once: ShowWindow(SW_HIDE) deactivates the window, and the WM_ACTIVATE
    /// (WA_INACTIVE) it sends comes back here while the first call is still running.
    public func hide() {
        guard visible else { return }
        visible = false
        _ = ShowWindow(window, Win32.swHide)
        model.reset()
        _ = "".withCString(encodedAs: UTF16.self) { SetWindowTextW(edit, $0) }
        showAnswer()
    }

    /// Destroys the window (the self-test, and at quit).
    public func destroy() {
        visible = false
        // The edit control's own procedure back first: its WM_NCDESTROY frees the control's text buffer.
        if let editProc { _ = SetWindowLongPtrW(edit, Win32.gwlpWndProc, unsafeBitCast(editProc, to: LONG_PTR.self)) }
        if LauncherPopup.current === self { LauncherPopup.current = nil }
        if let font { _ = DeleteObject(HGDIOBJ(font)) }
        font = nil
        _ = DestroyWindow(window)
    }

    /// Enter or Esc from the edit control.
    func key(_ key: LauncherKey) {
        switch model.action(for: key) {
        case .none:
            return
        case .hide:
            hide()
        case .copy(let text):
            if LauncherCopy.copy(text, listener: listener, plain: Win32ClipboardSource(owner: window)) {
                hide()
            } else {
                report("launcher: copying the answer failed, error \(GetLastError())")
            }
        }
    }

    /// EN_CHANGE: the edit's text to the model.
    func textChanged() {
        let length = GetWindowTextLengthW(edit)
        var text = ""
        if length > 0 {
            var buffer = [WCHAR](repeating: 0, count: Int(length) + 1)
            let copied = GetWindowTextW(edit, &buffer, length + 1)
            text = String(decoding: buffer.prefix(Int(max(copied, 0))), as: UTF16.self)
        }
        let model = self.model
        Task { @MainActor in await model.update(query: text) }
    }

    func showAnswer() {
        let line = model.answer?.line ?? ""
        _ = line.withCString(encodedAs: UTF16.self) { SetWindowTextW(answerLine, $0) }
    }

    /// A font for `dpi`, made again only when the DPI changed, set on both controls.
    private func applyFont(dpi: UINT, height: Int32) {
        if font != nil, fontDpi == dpi { return }
        let made = "Segoe UI".withCString(encodedAs: UTF16.self) {
            CreateFontW(height, 0, 0, 0, Win32.fwNormal, 0, 0, 0, Win32.defaultCharset, 0, 0, Win32.clearTypeQuality, 0,
                        $0)
        }
        guard let made else {
            report("launcher: CreateFontW failed; the controls keep the system font")
            return
        }
        for control in [edit, answerLine] {
            _ = SendMessageW(control, Win32.wmSetFont, WPARAM(UInt(bitPattern: made)), 1)
        }
        if let font { _ = DeleteObject(HGDIOBJ(font)) }
        font = made
        fontDpi = dpi
    }

    /// The popup window's messages; nil sends one on to DefWindowProcW.
    fileprivate func handle(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT? {
        if message == Win32.wmCommand {
            if (wParam >> 16) & 0xFFFF == WPARAM(Win32.enChange), LPARAM(Int(bitPattern: edit)) == lParam {
                textChanged()
            }
            return 0
        }
        if message == Win32.wmActivate {
            guard wParam & 0xFFFF == Win32.waInactive else { return nil }  // activation: DefWindowProcW
            hide()
            return 0
        }
        if message == Win32.wmClose {
            // Alt+F4 hides; the window lives until quit.
            hide()
            return 0
        }
        return nil
    }

    /// The edit control's messages it takes from the control: Enter and Esc. Nil passes one to the control.
    fileprivate func handleEdit(_ message: UINT, _ wParam: WPARAM) -> LRESULT? {
        if message == Win32.wmKeyDownMsg, wParam == Win32.vkReturn {
            key(.enter)
            return 0
        }
        if message == Win32.wmKeyDownMsg, wParam == Win32.vkEscape {
            key(.escape)
            return 0
        }
        // The WM_CHAR that follows Enter or Esc: swallowed, or the control beeps.
        if message == Win32.wmChar, wParam == Win32.vkReturn || wParam == Win32.vkEscape { return 0 }
        return nil
    }

    fileprivate func callEdit(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        guard let editProc else { return DefWindowProcW(hwnd, message, wParam, lParam) }
        return CallWindowProcW(editProc, hwnd, message, wParam, lParam)
    }

    fileprivate func owns(_ hwnd: HWND?) -> Bool { hwnd == window }
    fileprivate func ownsEdit(_ hwnd: HWND?) -> Bool { hwnd == edit }
}

/// The popup window's procedure. It runs on the loop thread (the process main thread), so it is the main actor.
/// The HWND crosses into the main actor as its bits (a Sendable Int), as main.swift does.
func launcherPopupProc(_ window: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    let bits = Int(bitPattern: window)
    return MainActor.assumeIsolated {
        let hwnd = HWND(bitPattern: bits)
        if let popup = LauncherPopup.current, popup.owns(hwnd), let result = popup.handle(message, wParam, lParam) {
            return result
        }
        return DefWindowProcW(hwnd, message, wParam, lParam)
    }
}

/// The edit control's subclass procedure (SetWindowLongPtrW GWLP_WNDPROC).
func launcherEditProc(_ window: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    let bits = Int(bitPattern: window)
    return MainActor.assumeIsolated {
        let hwnd = HWND(bitPattern: bits)
        guard let popup = LauncherPopup.current, popup.ownsEdit(hwnd) else {
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
        if let result = popup.handleEdit(message, wParam) { return result }
        return popup.callEdit(hwnd, message, wParam, lParam)
    }
}
#endif
