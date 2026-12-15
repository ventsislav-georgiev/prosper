// The clipboard history list (#2571, W7; docs/windows-app-design.md section 4 and section 6 row W7): Alt+Shift+V shows a
// borderless topmost window with a search line, a kind-filter row and up to 12 history rows drawn as plain text lines.
// The rows are ProsperCore's C3 list (ClipboardHistoryModel: the query and kind filter, pinned first, then the day
// sections). Up/Down select; Enter copies the selected row through W4's ClipboardListener copy-back and pastes it into
// the window that was in front before the list opened (#2598: and moves it to the top, as the Mac's re-record does;
// Shift+Enter and Alt+Enter are ignored); Ctrl+P pins or unpins; Shift+Delete or Ctrl+Delete removes, and so does a
// plain Delete with the search empty or the caret at its end (#2598, QA q1589 n1; elsewhere it edits the search); Tab
// steps the kind filter; Esc and losing focus hide. #2600 (QA q1589): the rows are read again while the list is shown
// (n4); Enter into an elevated window copies only (n2) and waits briefly for the target's focus before Ctrl+V (n3).
// #2607: a copy that fails with the list open shows on the window's status line (its footer, left, transient) until
// the next key or show; an image row's copy whose list was closed meanwhile is not written (QA q1601 n1).
//
//   ClipboardListStore     the store seam: the rows, pin, delete (ClipboardStore conforms; tests pass a fake).
//   ClipboardListModel     the list's logic, with no window: query, filter, groups, rows, selection, keys to actions.
//   ClipboardListSession   the show and Enter paths, with no window: remembers the foreground window at show, and
//                          runs copy, hide, SetForegroundWindow and the tagged Ctrl+V through `ClipboardPasteSystem`.
//   ClipboardListLayout    the window's frame on a monitor's work area at a DPI, plain arithmetic, tested.
//   ClipboardListWindow    (Windows) the Win32 window, kept thin: it forwards text and keys and draws the model's lines.
//
// Pin and delete go through the store (ClipboardStore.togglePin persists on the burst delay, delete at once); W4's
// flush at WM_ENDSESSION writes a pending pin, so the list adds nothing to flush at logoff (QA q1578).
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// #2571: what the list needs from the clipboard store. `ClipboardStore` conforms; the tests pass a fake that records.
@MainActor
public protocol ClipboardListStore: AnyObject {
    /// The rows, in the store's order (the model sorts them through C3; it never relies on this order).
    var items: [ClipboardItem] { get }
    func togglePin(_ item: ClipboardItem)
    func delete(_ item: ClipboardItem)
    /// #2598 (W7 ordering): `item` was copied back from the list; it moves to `date` (the top of its section).
    func movePastedToTop(_ item: ClipboardItem, at date: Date)
}

extension ClipboardStore: ClipboardListStore {
    /// #2598 (W7 ordering): the Mac re-records a pasted row (its monitor reads the copy-back), so the row moves to the
    /// top there; Windows skips its own write by sequence number, so the row is moved here instead, through the
    /// store's existing content dedupe, `dedupe(sha256:kind:date:)`: the row holding this sha256 (of a matching kind)
    /// gets `date` when that is newer, and the store re-sorts and persists. A row with no sha256 (a file row, an
    /// oversize clip) has nothing to match by and stays where it is.
    public func movePastedToTop(_ item: ClipboardItem, at date: Date) {
        guard let sha256 = item.sha256 else { return }
        dedupe(sha256: sha256, kind: item.kind, date: date)
    }
}

/// #2571: the keys the list window forwards.
public enum ClipboardListKey: Sendable, Equatable {
    case up, down, enter, escape
    /// Ctrl+P.
    case togglePin
    /// The Delete key.
    case delete
    /// Tab: the next kind in C3's filter cycle.
    case nextFilter
}

/// #2598 (QA q1589): what a WM_KEYDOWN in the list's search edit is, with no window: the virtual key, the modifiers
/// held (GetKeyState) and where the edit's caret is (EM_GETSEL).
public struct ClipboardListKeyContext: Equatable, Sendable {
    public var control: Bool
    public var shift: Bool
    public var alt: Bool
    /// The search edit holds no text.
    public var queryEmpty: Bool
    /// The caret is at the end of the search text with nothing selected.
    public var caretAtEnd: Bool

    public init(control: Bool = false, shift: Bool = false, alt: Bool = false, queryEmpty: Bool = true,
                caretAtEnd: Bool = true) {
        self.control = control
        self.shift = shift
        self.alt = alt
        self.queryEmpty = queryEmpty
        self.caretAtEnd = caretAtEnd
    }
}

/// #2571: the list keys from the search edit's WM_KEYDOWN; #2598 (QA q1589 n1, n5) moved here from the window so the
/// rules run on the Mac too.
public enum ClipboardListKeys {
    /// VK_RETURN, VK_ESCAPE, VK_UP, VK_DOWN, VK_TAB, VK_DELETE and 'P' (WinUser.h), as WM_KEYDOWN's wParam.
    public static let returnKey: UInt = 0x0D
    public static let escapeKey: UInt = 0x1B
    public static let upKey: UInt = 0x26
    public static let downKey: UInt = 0x28
    public static let tabKey: UInt = 0x09
    public static let deleteKey: UInt = 0x2E
    public static let letterP: UInt = 0x50

    /// The list key for `virtualKey`; nil for a key the edit control keeps.
    /// - q1589 n1: Delete removes the selected row only with Shift or Ctrl held, or when the search is empty or the
    ///   caret is at its end (nothing there to forward-delete); in the middle of the search text it forward-deletes a
    ///   character, as in any edit field (the Mac removes a row only with Cmd+Backspace).
    /// - q1589 n5: Enter with Shift or Alt held is the edit's: the paste's Ctrl+V would reach the target window with
    ///   that modifier still physically down (Ctrl+Shift+V pastes as plain text or not at all). Ignoring it was chosen
    ///   over releasing the held modifiers in the batch: a synthetic Shift-up while the key is still down leaves the
    ///   target app's key state out of step with the keyboard, and the user presses plain Enter again.
    public static func key(virtualKey: UInt, context: ClipboardListKeyContext) -> ClipboardListKey? {
        switch virtualKey {
        case returnKey: return context.shift || context.alt ? nil : .enter
        case escapeKey: return .escape
        case upKey: return .up
        case downKey: return .down
        case tabKey: return .nextFilter
        case deleteKey:
            if context.shift || context.control { return .delete }
            return context.queryEmpty || context.caretAtEnd ? .delete : nil
        case letterP where context.control: return .togglePin
        default: return nil
        }
    }
}

/// #2571: what a key asks of the window.
public enum ClipboardListAction: Equatable, Sendable {
    /// Nothing more (a selection move, a filter step, Enter or Ctrl+P or Delete with no row).
    case none
    /// Enter on a row: copy it, hide, and paste into the window that was in front (`ClipboardListSession`).
    case copyAndPaste(ClipboardItem)
    /// Ctrl+P: the row's pin was toggled through the store.
    case pinToggled(ClipboardItem)
    /// Delete: the row was removed through the store.
    case deleted(ClipboardItem)
    case hide
}

/// #2571: the clipboard history list's logic, with no window.
@MainActor
public final class ClipboardListModel {
    /// The most rows drawn at once; the rest scroll into view as the selection moves.
    public nonisolated static let maxVisibleRows = 12
    /// A row line shows at most this many characters of the row's title.
    public nonisolated static let maxTitleLength = 160

    public private(set) var query = ""
    /// The kind filter; nil is "all".
    public private(set) var filter: ClipboardKind?
    /// C3's sections of the rows the query and filter keep (pinned first, then the day sections).
    public private(set) var groups: [ClipboardHistoryModel.Group] = []
    /// The rows in draw order (`groups` flattened).
    public private(set) var rows: [ClipboardItem] = []
    /// The selected row's id; nil when there are no rows (#2600: the tests set it, for the nil-selection rows).
    public internal(set) var selection: Foundation.UUID?
    /// The index in `rows` of the first drawn row.
    public private(set) var firstVisible = 0
    /// Called after the rows, the query, the filter or the selection changed (the window redraws its lines).
    public var onChange: @MainActor () -> Void = {}

    private let store: any ClipboardListStore
    /// #2600 (QA q1589 n4): the store's rows as of the last read (`recompute`), to tell a change under the list.
    private var lastSeen: [ClipboardItem] = []
    private let now: () -> Date
    private let calendar: Calendar

    /// `now` and `calendar` are C3's day-section inputs (the tests fix them).
    public init(store: any ClipboardListStore, now: @escaping () -> Date = { Date() }, calendar: Calendar = .current) {
        self.store = store
        self.now = now
        self.calendar = calendar
        recompute()
        selection = rows.first?.id
    }

    /// The selected row, if any.
    public var selectedItem: ClipboardItem? {
        guard let selection else { return nil }
        return rows.first { $0.id == selection }
    }

    /// The selected row's index in `rows`, if any.
    public var selectedIndex: Int? {
        guard let selection else { return nil }
        return rows.firstIndex { $0.id == selection }
    }

    /// The list is about to show: empty query, all kinds, the store's rows read again, the first row selected.
    public func willShow() {
        query = ""
        filter = nil
        recompute()
        selection = rows.first?.id
        firstVisible = 0
        onChange()
    }

    /// The search text changed: the rows the new query keeps, the first selected.
    public func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        recompute()
        selection = rows.first?.id
        firstVisible = 0
        onChange()
    }

    /// The kind filter (nil: all); the first row the new filter keeps is selected.
    public func setFilter(_ kind: ClipboardKind?) {
        filter = kind
        recompute()
        selection = rows.first?.id
        firstVisible = 0
        onChange()
    }

    /// The store changed under the list: the rows read again, the selection kept when still listed, else C3's
    /// reselect (the next row still listed, else the last), else the first.
    public func refresh() {
        let old = rows.map(\.id)
        recompute()
        let new = rows.map(\.id)
        selection = ClipboardHistoryModel.reselect(selection, old: old, new: new) ?? new.first
        scrollToSelection()
        onChange()
    }

    /// #2600 (QA q1589 n4): `refresh()` when the store's rows differ from the last read; true when they did. The
    /// window calls it on a timer while the list is shown (nothing tells the list of a store change: a capture, a
    /// trim at the store's cap, a delete elsewhere), and Enter calls it before it copies.
    @discardableResult
    public func refreshIfStoreChanged() -> Bool {
        guard !Self.sameRows(store.items, lastSeen) else { return false }
        refresh()
        return true
    }

    /// #2600: the same rows as drawn: ids in the same order and each one's pin, date and title unchanged
    /// (ClipboardItem's own `==` compares the id only, so a pin or a rename made elsewhere would not show).
    static func sameRows(_ left: [ClipboardItem], _ right: [ClipboardItem]) -> Bool {
        guard left.count == right.count else { return false }
        return zip(left, right).allSatisfy {
            $0.id == $1.id && $0.pinned == $1.pinned && $0.createdAt == $1.createdAt && $0.title == $1.title
        }
    }

    /// Up (negative) or Down (positive) one row, kept inside the rows, scrolled into view. #2600 (QA q1589 n6): with
    /// no row selected (or the selected one no longer listed), either key selects the first row.
    public func moveSelection(by delta: Int) {
        guard !rows.isEmpty, delta != 0 else { return }
        let next: Int
        if let current = selectedIndex {
            next = delta < 0 ? max(current - 1, 0) : min(current + 1, rows.count - 1)
            guard next != current else { return }
        } else {
            next = 0
        }
        selection = rows[next].id
        scrollToSelection()
        onChange()
    }

    /// What `key` does. Up, Down and Tab change the model and return `.none`; Ctrl+P and Delete go through the store
    /// and return what they did; Enter returns the selected row to copy and paste; Esc hides.
    public func action(for key: ClipboardListKey) -> ClipboardListAction {
        switch key {
        case .up:
            moveSelection(by: -1)
            return .none
        case .down:
            moveSelection(by: 1)
            return .none
        case .nextFilter:
            setFilter(ClipboardHistoryModel.nextFilter(after: filter))
            return .none
        case .escape:
            return .hide
        case .enter:
            // #2600 (QA q1589 n4): a row trimmed or deleted since the last read is not copied (its text is gone):
            // the rows are read again and redrawn, the selection moved off it, and the user sees what Enter will take.
            let chosen = selection
            if refreshIfStoreChanged(), selection != chosen { return .none }
            guard let item = selectedItem else { return .none }
            return .copyAndPaste(item)
        case .togglePin:
            guard let item = selectedItem else { return .none }
            store.togglePin(item)
            refresh()
            return .pinToggled(item)
        case .delete:
            guard let item = selectedItem else { return .none }
            let ids = rows.map(\.id)
            store.delete(item)
            recompute()
            let next = ClipboardHistoryModel.afterDelete(item.id, in: ids)
            selection = rows.contains { $0.id == next } ? next : rows.first?.id
            scrollToSelection()
            onChange()
            return .deleted(item)
        }
    }

    /// #2598 (W7 ordering): a row copied back from the list moves to the top of the store, as the Mac's re-record does.
    public func movePastedToTop(_ item: ClipboardItem) {
        store.movePastedToTop(item, at: now())
    }

    /// The kind-filter row: every kind of C3's cycle, the current one in brackets.
    public var filterLine: String {
        let parts = ClipboardHistoryModel.filterCycle.map { kind -> String in
            let name = Self.filterName(kind)
            return kind == filter ? "[\(name)]" : name
        }
        return "Kind (Tab):  " + parts.joined(separator: "  ")
    }

    /// The drawn row lines, at most `maxVisibleRows`, from `firstVisible`: "> 3. [link] * title" with ">" on the
    /// selected row and "*" on a pinned one. With no rows, one line saying why.
    public var rowLines: [String] {
        if rows.isEmpty {
            if store.items.isEmpty { return ["No clipboard history yet"] }
            return ["No matches"]
        }
        let end = min(firstVisible + Self.maxVisibleRows, rows.count)
        guard firstVisible < end else { return [] }
        return (firstVisible..<end).map { index in
            let item = rows[index]
            let mark = item.id == selection ? ">" : " "
            let pin = item.pinned ? "* " : ""
            return "\(mark) \(index + 1). [\(item.kind.rawValue)] \(pin)\(Self.title(of: item))"
        }
    }

    /// A row's title on one line: the display title with line breaks and tabs as spaces, cut to `maxTitleLength`.
    /// #2572: an image row the user did not rename reads "Image, W x H, about N KB" (`imageTitle`).
    static func title(of item: ClipboardItem) -> String {
        if item.title?.isEmpty != false, let image = imageTitle(of: item) { return image }
        let flat = item.displayTitle.map { $0.isNewline || $0 == "\t" ? " " : String($0) }.joined()
        guard flat.count > maxTitleLength else { return flat }
        return String(flat.prefix(maxTitleLength - 1)) + "…"
    }

    /// #2572: a stored image's row: "Image, W x H, about N KB", W and H from the store's "Image W×H" preview and N the
    /// PNG's size in KB, rounded, at least 1. "about" (QA q1590 n7): sizes shown for clipboard rows are estimates.
    /// Nil for any other row or a preview not in that form (an oversize image's "Image W×H — too large to store",
    /// which has no bytes stored, keeps its preview).
    static func imageTitle(of item: ClipboardItem) -> String? {
        guard item.kind == .image, item.preview.hasPrefix("Image ") else { return nil }
        let sides = item.preview.dropFirst("Image ".count).split(separator: "×", omittingEmptySubsequences: false)
        guard sides.count == 2, let width = Int(sides[0]), let height = Int(sides[1]), width > 0, height > 0 else {
            return nil
        }
        let kilobytes = max(1, item.byteCount / 1024 + (item.byteCount % 1024 >= 512 ? 1 : 0))
        return "Image, \(width) x \(height), about \(kilobytes) KB"
    }

    /// The filter row's name for a kind.
    static func filterName(_ kind: ClipboardKind?) -> String {
        guard let kind else { return "All" }
        return kind.rawValue.prefix(1).uppercased() + kind.rawValue.dropFirst()
    }

    private func recompute() {
        lastSeen = store.items
        let kept = ClipboardHistoryModel.filter(lastSeen, query: query, kind: filter)
        groups = ClipboardHistoryModel.sections(kept, now: now(), calendar: calendar)
        rows = groups.flatMap(\.items)
    }

    /// `firstVisible` moved so the selected row is drawn.
    private func scrollToSelection() {
        guard let index = selectedIndex else {
            firstVisible = 0
            return
        }
        if index < firstVisible { firstVisible = index }
        if index >= firstVisible + Self.maxVisibleRows { firstVisible = index - Self.maxVisibleRows + 1 }
        firstVisible = max(0, min(firstVisible, max(rows.count - Self.maxVisibleRows, 0)))
    }
}

/// #2571: the seam around the paste path's Win32 calls. Windows are their HWND's bits (0 is none).
@MainActor
public protocol ClipboardPasteSystem: AnyObject {
    /// GetForegroundWindow.
    func foregroundWindow() -> Int
    /// SetForegroundWindow on `window`; false when Windows refused it (or the window is gone).
    func setForegroundWindow(_ window: Int) -> Bool
    /// One SendInput call for `keys`; the number of events inserted.
    func send(_ keys: [SyntheticKey]) -> Int
    /// #2600 (QA q1589 n2): the facts (opened, elevation) of the process that owns `window`, through
    /// `ProcessFactsCache`; nil when the window has no process (gone).
    func processFacts(of window: Int) -> ProcessFactsCache.Facts?
    /// #2600 (QA q1589 n2): Prosper's own process runs elevated (UIPI then lets its input into any window).
    func ownProcessElevated() -> Bool
    /// #2600 (QA q1589 n3): `window` is the foreground window and its thread has a focus window (GetGUIThreadInfo's
    /// hwndFocus): a Ctrl+V sent now reaches a control.
    func focusReady(in window: Int) -> Bool
    /// #2600 (QA q1589 n3): blocks the loop thread for `milliseconds` (Sleep), between two `focusReady` probes.
    func pause(milliseconds: Int)
    /// #2605 (QA q1598 n1): a monotonic clock in nanoseconds, for the focus wait's wall-clock deadline (a Sleep(5)
    /// takes about 15.6 ms at Windows' default timer resolution, so counting the milliseconds asked overshoots).
    func monotonicNanoseconds() -> UInt64
}

/// #2571: how Enter ended.
public enum ClipboardPasteOutcome: Equatable, Sendable {
    /// Copied, the list hidden, the previous window restored and Ctrl+V sent.
    case pasted
    /// Copied and hidden, but not pasted (no previous window, the restore refused, the target elevated (#2600), or
    /// SendInput blocked); reported.
    case copiedOnly
    /// The copy failed (busy clipboard, an image whose PNG does not convert, a row whose text is gone, #2606 a
    /// clipboard that changed while an image row converted); the list stays open; reported.
    case copyFailed
}

/// #2605: the history list's copy-back seam: `ClipboardListener.copy(_:completion:)` (main.swift) or a fake. It calls
/// its completion once, on the main queue: at once for a text or file row, after the off-main conversion for an image
/// row; true when the row is on the clipboard. #2607 (QA q1601 n1): the completion is a `ClipboardCopyRequest`, which
/// also carries the session's still-wanted check (false once the show that asked has ended); the listener asks it right
/// before an image row's write. It is called as a closure (`$1(true)`), so the existing call sites read the same.
public typealias ClipboardListCopy = @MainActor (ClipboardItem, ClipboardCopyRequest) -> Void

/// #2571: the list's show and Enter paths, with no window.
@MainActor
public final class ClipboardListSession {
    /// Ctrl+V as one batch: Ctrl down, V down, V up, Ctrl up, every event tagged with the own-event tag ('PROS') so
    /// the snippet keyboard hook passes it through (KeyboardHook skips events carrying it).
    public nonisolated static let pasteKeys: [SyntheticKey] = {
        let tag = WindowsSnippetKeyboard.ownEventTag
        let control = ClipboardListSession.vkControl, v = ClipboardListSession.vkV
        return [SyntheticKey(code: .virtualKey(control), keyUp: false, extraInfo: tag),
                SyntheticKey(code: .virtualKey(v), keyUp: false, extraInfo: tag),
                SyntheticKey(code: .virtualKey(v), keyUp: true, extraInfo: tag),
                SyntheticKey(code: .virtualKey(control), keyUp: true, extraInfo: tag)]
    }()
    /// VK_CONTROL and 'V' (WinUser.h).
    public nonisolated static let vkControl: UInt16 = 0x11
    public nonisolated static let vkV: UInt16 = 0x56
    /// #2600 (QA q1589 n3): after the restore, the target's focus is waited for at most this long (milliseconds),
    /// probed every `focusPollMilliseconds`; then Ctrl+V is sent whether or not it was seen.
    public nonisolated static let focusWaitMilliseconds = 50
    public nonisolated static let focusPollMilliseconds = 5

    /// #2600 (QA q1589 n2): whether UIPI would drop Prosper's SendInput into the target, silently (SendInput still
    /// returns the full count, so the old count check read it as pasted). Never when Prosper itself runs elevated, nor
    /// when the window has no process (the restore has failed already then). Otherwise blocked when the target is
    /// elevated, when its token did not answer (a medium process is refused a higher one's token), and when the
    /// process did not open at all: a paste that is not sent costs the user one Ctrl+V; a paste that is lost costs a
    /// paste they think happened, so an unknown target is copy-only (as SecureFocus fails closed).
    public nonisolated static func uipiBlocks(target: ProcessFactsCache.Facts?, ownElevated: Bool) -> Bool {
        if ownElevated { return false }
        guard let target else { return false }
        guard target.opened, let elevated = target.elevated else { return true }
        return elevated
    }

    public let model: ClipboardListModel
    private let system: any ClipboardPasteSystem
    private let copy: ClipboardListCopy
    /// #2605: bumped by every `willShow` and `didHide`: a copy that answers under a newer value was started in a show
    /// that has ended, so it pastes nothing (the user closed the list, or opened it again over another window).
    private var showGeneration = 0
    /// #2605: the `showGeneration` of the copy whose completion has not come yet, nil when none: Enter in that same
    /// show is ignored until it answers.
    private var pendingCopy: Int?
    /// #2605: how the last Enter ended, set when its copy answered (an image row's after the off-main conversion).
    public private(set) var lastOutcome: ClipboardPasteOutcome?
    /// #2605: told each Enter's outcome when its copy answered (the tests; nothing in the shell needs it).
    public var onOutcome: (ClipboardPasteOutcome) -> Void = { _ in }
    /// The window that was in front when the list showed (its HWND's bits); Enter pastes there. Nil when none was
    /// or it was the list itself.
    public private(set) var pasteTarget: Int?
    /// The list window's own HWND bits, never remembered as the paste target.
    public var ownWindow = 0
    /// Hides the list window (the window sets it; it must be safe to call when already hidden).
    public var hideWindow: () -> Void = {}
    /// Where failures are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }
    /// #2607: the list window's status line (its footer, left, transient): the last failure that left the list open,
    /// shown until the next key or the next show; nil is an empty line.
    public private(set) var status: String?
    /// #2607: told after `status` changed (the window redraws its status line).
    public var onStatusChange: () -> Void = {}
    /// #2607: the status after a copy that failed in this show (the list stays open). #2608 (QA q1606 n1): short, so
    /// a narrow work area's end ellipsis never cuts "Enter to retry".
    public nonisolated static let copyFailedStatus = "Copy failed — Enter to retry"

    /// `copy` is W4's copy-back (#2605: `ClipboardListener.copy(_:completion:)`, which converts an image row off the
    /// main queue); `system` the Win32 paste calls or a recorder.
    public init(model: ClipboardListModel, system: any ClipboardPasteSystem, copy: @escaping ClipboardListCopy) {
        self.model = model
        self.system = system
        self.copy = copy
    }

    /// #2605: an Enter's copy has not answered yet in this show; another Enter is ignored until it does.
    public var copyPending: Bool { pendingCopy == showGeneration }

    /// Before the list activates: remembers the foreground window (not the list itself) and resets the model.
    /// #2607: the status line is emptied.
    public func willShow() {
        showGeneration &+= 1
        let front = system.foregroundWindow()
        pasteTarget = front != 0 && front != ownWindow ? front : nil
        clearStatus()
        model.willShow()
    }

    /// #2607: the status line emptied (the next key, the next show; the window calls it for every key the search edit
    /// gets, a typed character too).
    public func clearStatus() {
        setStatus(nil)
    }

    private func setStatus(_ text: String?) {
        guard text != status else { return }
        status = text
        onStatusChange()
    }

    /// SetForegroundWindow on the list itself was refused at show (QA q1583 n2): a list without the keyboard would
    /// take no keys, so it hides again, reported.
    public func activationRefused() {
        report("clipboard list: SetForegroundWindow refused (another app holds the foreground lock); the list was "
            + "hidden again, press the hotkey again")
        hideWindow()
    }

    /// #2605: the list window was hidden (Esc, the hotkey, lost focus, or Enter's own hide): a copy still running
    /// from this show answers into a show that has ended and pastes nothing. #2607 (QA q1601 n1): the bump also clears
    /// that copy's still-wanted check (`ClipboardCopyRequest.stillWanted`), so an image row still converting is not
    /// written to the clipboard at all.
    public func didHide() {
        showGeneration &+= 1
    }

    /// A key from the window: the model's action, and for Esc the hide, for Enter the copy and paste. #2605: Enter
    /// while this show's copy has not answered (an image row converting) is ignored: `.none`, and the rows are not
    /// read again under the copy. #2607: every key empties the status line first (a failure it causes sets it again).
    /// QA q1601 n2: only Enter waits for a pending copy; Delete of the row being copied removes it (the copy's own
    /// blob read then fails, a harmless copyFailed).
    @discardableResult
    public func key(_ key: ClipboardListKey) -> ClipboardListAction {
        clearStatus()
        if key == .enter, copyPending { return .none }
        let action = model.action(for: key)
        switch action {
        case .hide:
            hideWindow()
        case .copyAndPaste(let item):
            copyAndPaste(item)
        case .none, .pinToggled, .deleted:
            break
        }
        return action
    }

    /// Enter: copies `item`; on success hides the list, restores the remembered window and sends the tagged Ctrl+V.
    /// A failed copy leaves the list open; a missing or refused restore leaves the clip on the clipboard unpasted.
    /// #2605: the copy answers through its completion (an image row after its DIB was converted off the main queue);
    /// the hide and the paste wait for it. The outcome is returned when the copy answered before this returns (a text
    /// or file row), else nil, and it goes to `lastOutcome` and `onOutcome` when it comes. Nil and nothing done while
    /// this show's previous copy has not answered.
    @discardableResult
    public func copyAndPaste(_ item: ClipboardItem) -> ClipboardPasteOutcome? {
        guard !copyPending else { return nil }
        let generation = showGeneration
        pendingCopy = generation
        var answered: ClipboardPasteOutcome?
        // #2607 (QA q1601 n1): the copy is wanted only while the show that asked lasts; `didHide` and `willShow` bump
        // the generation, so the listener writes no image row the user closed the list on.
        let request = ClipboardCopyRequest(stillWanted: { [weak self] in self?.showGeneration == generation }) {
            [weak self] copied in
            guard let self else { return }
            let outcome = self.copyAnswered(item, copied: copied, generation: generation)
            answered = outcome
            self.lastOutcome = outcome
            self.onOutcome(outcome)
        }
        copy(item, request)
        return answered
    }

    /// #2605: the copy of `item` started in show `generation` answered `copied`: a failure is reported with the list
    /// left open; a success moves the row to the top and pastes, unless that show has ended (the list was hidden or
    /// shown again meanwhile): then the row stays on the clipboard unpasted, reported. #2607: a failure in the show
    /// still on screen also goes to the status line; one from an ended show (#2607 n1: the listener's skipped write
    /// among them) is reported only, as nothing copied.
    private func copyAnswered(_ item: ClipboardItem, copied: Bool, generation: Int) -> ClipboardPasteOutcome {
        if pendingCopy == generation { pendingCopy = nil }
        guard copied else {
            guard generation == showGeneration else {
                report("clipboard list: the list was closed before the row's copy ended; nothing copied")
                return .copyFailed
            }
            report("clipboard list: copying the row failed")
            setStatus(Self.copyFailedStatus)
            return .copyFailed
        }
        model.movePastedToTop(item)
        guard generation == showGeneration else {
            report("clipboard list: the list was closed before the row's copy ended; copied only, paste with Ctrl+V")
            return .copiedOnly
        }
        return paste()
    }

    /// The paste after a successful copy: hides the list, restores the remembered window and sends the tagged Ctrl+V.
    private func paste() -> ClipboardPasteOutcome {
        let target = pasteTarget
        pasteTarget = nil
        hideWindow()
        guard let target else {
            report("clipboard list: no window was in front before the list; copied only, paste with Ctrl+V")
            return .copiedOnly
        }
        guard system.setForegroundWindow(target) else {
            report("clipboard list: SetForegroundWindow on the previous window was refused; copied only, paste with "
                + "Ctrl+V")
            return .copiedOnly
        }
        // #2600 (QA q1589 n2): restored first (the user's Ctrl+V then lands there), but no input is sent where UIPI
        // would drop it.
        if Self.uipiBlocks(target: system.processFacts(of: target), ownElevated: system.ownProcessElevated()) {
            report("clipboard list: the previous window runs elevated (or its process could not be read), where "
                + "Windows drops Prosper's keystrokes; copied only, paste with Ctrl+V")
            return .copiedOnly
        }
        if !waitForFocus(in: target) {
            report("clipboard list: the previous window had no focused control after "
                + "\(Self.focusWaitMilliseconds) ms; Ctrl+V sent anyway")
        }
        let keys = Self.pasteKeys
        let inserted = system.send(keys)
        guard inserted == keys.count else {
            report("clipboard list: SendInput inserted \(inserted) of \(keys.count) paste events (the window may run "
                + "elevated); copied only")
            return .copiedOnly
        }
        return .pasted
    }

    /// #2600 (QA q1589 n3): some windows (Java, Electron) take the focus a little after SetForegroundWindow returns
    /// and drop a Ctrl+V sent before. Probes `focusReady` until it holds, pausing `focusPollMilliseconds` between
    /// probes, `focusWaitMilliseconds` in all at most: a window that is ready at once is not waited for at all (no
    /// blind sleep). False when it never held. #2605 (QA q1598 n1): the 50 ms is a wall-clock deadline on
    /// `monotonicNanoseconds`, not a sum of the pauses asked (each Sleep(5) takes about 15.6 ms at the default timer
    /// resolution, so ten of them held the loop thread about 160 ms, near the snippet hook's 0.18 s); the pauses are
    /// also capped at `focusWaitMilliseconds / focusPollMilliseconds`, so a clock that does not move still ends the
    /// wait.
    func waitForFocus(in target: Int) -> Bool {
        let start = system.monotonicNanoseconds()
        let limit = UInt64(Self.focusWaitMilliseconds) * 1_000_000
        let maxPauses = Self.focusWaitMilliseconds / Self.focusPollMilliseconds
        var pauses = 0
        while !system.focusReady(in: target) {
            let now = system.monotonicNanoseconds()
            let elapsed = now &- start  // a clock that went back reads as past the deadline: the wait ends
            guard elapsed < limit, pauses < maxPauses else { return false }
            system.pause(milliseconds: Self.focusPollMilliseconds)
            pauses += 1
        }
        return true
    }
}

/// #2571: records the paste path's calls, for the tests and the self-test (no real paste): a fixed foreground
/// window, each restore and each batch. `refuseRestore` makes SetForegroundWindow fail.
@MainActor
public final class ClipboardPasteRecorder: ClipboardPasteSystem {
    public var foreground: Int
    public var refuseRestore = false
    public private(set) var restored: [Int] = []
    public private(set) var batches: [[SyntheticKey]] = []
    /// Every call in order: "foreground", "restore <n>", "facts <n>", "focus <n>" (each probe), "send <count>".
    public private(set) var calls: [String] = []
    /// Also told each call, so a test can interleave the window's hide with these.
    public var log: (String) -> Void = { _ in }

    /// #2600: the target's process facts (default: opened, not elevated) and Prosper's own elevation.
    public var targetFacts: ProcessFactsCache.Facts? = ProcessFactsCache.Facts(opened: true, exe: "example.exe",
                                                                                 elevated: false)
    public var ownElevated = false
    /// #2600: how many `focusReady` probes answer false before one answers true (nil: never true).
    public var focusLateProbes: Int? = 0
    private var focusProbes = 0
    /// #2600: every pause asked for, in milliseconds.
    public private(set) var pauses: [Int] = []

    public init(foreground: Int) {
        self.foreground = foreground
    }

    public func processFacts(of window: Int) -> ProcessFactsCache.Facts? {
        record("facts \(window)")
        return targetFacts
    }

    public func ownProcessElevated() -> Bool { ownElevated }

    public func focusReady(in window: Int) -> Bool {
        focusProbes += 1
        record("focus \(window)")
        guard let late = focusLateProbes else { return false }
        return focusProbes > late
    }

    public func pause(milliseconds: Int) {
        pauses.append(milliseconds)
        clockNanoseconds &+= pauseNanoseconds ?? UInt64(max(milliseconds, 0)) &* 1_000_000
    }

    /// #2605 (QA q1598 n1): the fake monotonic clock; each `pause` moves it by `pauseNanoseconds`, or by the
    /// milliseconds asked when that is nil (0: a clock that never moves).
    public var clockNanoseconds: UInt64 = 1_000_000_000
    public var pauseNanoseconds: UInt64?

    public func monotonicNanoseconds() -> UInt64 { clockNanoseconds }

    public func foregroundWindow() -> Int {
        record("foreground")
        return foreground
    }

    public func setForegroundWindow(_ window: Int) -> Bool {
        record("restore \(window)")
        if refuseRestore { return false }
        restored.append(window)
        return true
    }

    public func send(_ keys: [SyntheticKey]) -> Int {
        record("send \(keys.count)")
        batches.append(keys)
        return keys.count
    }

    private func record(_ call: String) {
        calls.append(call)
        log(call)
    }
}

/// #2571: the list window's geometry on one monitor. At 96 DPI: 720 wide (narrower on a small work area), 12-pixel
/// padding, 28-pixel lines: the search line, the kind row, then `ClipboardListModel.maxVisibleRows` row lines, then
/// (#2607) the status line, the window's footer; centred horizontally, its top a sixth down the work area, kept inside
/// the work area when it fits.
public struct ClipboardListLayout: Equatable, Sendable {
    public let window: LauncherRect
    public let edit: LauncherRect
    public let filter: LauncherRect
    public let rows: [LauncherRect]
    /// #2607: the status line, under the last row line (empty unless a failure is shown).
    public let status: LauncherRect
    /// CreateFontW's cHeight: negative, a character height in pixels.
    public let fontHeight: Int32

    public static func make(workArea: LauncherRect, dpi: UInt32) -> ClipboardListLayout {
        let range = LauncherLayout.dpiRange
        let usedDpi = Int64(dpi == 0 ? 96 : min(max(dpi, range.lowerBound), range.upperBound))
        func scaled(_ value: Int64) -> Int64 { value * usedDpi / 96 }
        let padding = scaled(12), line = scaled(28), margin = scaled(16)
        let count = Int64(ClipboardListModel.maxVisibleRows)
        let workWidth = max(Int64(workArea.width), 0), workHeight = max(Int64(workArea.height), 0)
        let width = max(min(scaled(720), workWidth - 2 * margin), 4 * padding)
        let height = 3 * padding + (3 + count) * line
        let x = Int64(workArea.x) + (workWidth - width) / 2
        let room = max(workHeight - height, 0)
        let y = Int64(workArea.y) + min(workHeight / 6, room)
        func clamp(_ value: Int64) -> Int32 { Int32(clamping: value) }
        let inner = width - 2 * padding
        func lineRect(_ top: Int64) -> LauncherRect {
            LauncherRect(x: clamp(padding), y: clamp(top), width: clamp(inner), height: clamp(line))
        }
        return ClipboardListLayout(
            window: LauncherRect(x: clamp(x), y: clamp(y), width: clamp(width), height: clamp(height)),
            edit: lineRect(padding),
            filter: lineRect(2 * padding + line),
            rows: (0..<count).map { lineRect(2 * padding + (2 + $0) * line) },
            status: lineRect(2 * padding + (2 + count) * line),
            fontHeight: clamp(-scaled(17)))
    }
}

#if os(Windows)
extension Win32 {
    /// #2598 (QA q1589): VK_SHIFT and VK_MENU (Alt), as GetKeyState's argument; EM_GETSEL (WinUser.h).
    public static let vkShiftState: Int32 = 0x10
    public static let vkAltState: Int32 = 0x12
    public static let emGetSel: UINT = 0x00B0
}

/// #2571: the real paste calls.
@MainActor
public final class Win32ClipboardPasteSystem: ClipboardPasteSystem {
    public init() {}

    /// The foreground window; 0 when there is none or it is one of Prosper's own (the tray window after its menu, the
    /// launcher popup): there is nothing to paste into there.
    public func foregroundWindow() -> Int {
        guard let hwnd = GetForegroundWindow() else { return 0 }
        var process: DWORD = 0
        _ = GetWindowThreadProcessId(hwnd, &process)
        return process == GetCurrentProcessId() ? 0 : Int(bitPattern: hwnd)
    }

    public func setForegroundWindow(_ window: Int) -> Bool {
        guard let hwnd = HWND(bitPattern: window), IsWindow(hwnd) else { return false }
        return SetForegroundWindow(hwnd)
    }

    public func send(_ keys: [SyntheticKey]) -> Int { Win32SendInput.send(keys) }

    /// #2600 (QA q1589 n2): the window's process facts through SecureFocus's `ProcessFactsCache`
    /// (`Win32Focus.foregroundFacts`, one (window, pid) entry, a complete answer kept); nil when the window has no
    /// process (GetWindowThreadProcessId gave no pid).
    public func processFacts(of window: Int) -> ProcessFactsCache.Facts? {
        guard let hwnd = HWND(bitPattern: window) else { return nil }
        var pid: DWORD = 0
        let thread = GetWindowThreadProcessId(hwnd, &pid)
        guard thread != 0, pid != 0 else { return nil }
        return Win32Focus.foregroundFacts(hwnd, pid: pid)
    }

    /// #2600: Prosper's own token, read once (a process's elevation does not change while it runs). A token that did
    /// not answer reads as not elevated, so the target check decides.
    private lazy var ownElevated: Bool = Win32Focus.processFacts(GetCurrentProcessId()).elevated == true

    public func ownProcessElevated() -> Bool { ownElevated }

    /// #2600 (QA q1589 n3): `window` is the foreground window and GetGUIThreadInfo of its thread names a focus window.
    public func focusReady(in window: Int) -> Bool {
        guard let hwnd = HWND(bitPattern: window), GetForegroundWindow() == hwnd else { return false }
        let thread = GetWindowThreadProcessId(hwnd, nil)
        guard thread != 0 else { return false }
        var info = GUITHREADINFO()
        info.cbSize = DWORD(MemoryLayout<GUITHREADINFO>.stride)
        return GetGUIThreadInfo(thread, &info) && info.hwndFocus != nil
    }

    public func pause(milliseconds: Int) { Sleep(DWORD(clamping: milliseconds)) }

    /// #2605 (QA q1598 n1): Dispatch's monotonic uptime clock.
    public func monotonicNanoseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

/// #2571: the list window. WS_POPUP, WS_EX_TOPMOST, WS_EX_TOOLWINDOW; an EDIT child for the search, a STATIC for the
/// kind row, one STATIC per row line and (#2607) one STATIC for the status line under them. Created hidden, per-monitor
/// DPI aware (v2) as the launcher popup is; `show()` places it on the monitor under the cursor and activates it.
@MainActor
public final class ClipboardListWindow {
    static var current: ClipboardListWindow?
    static let className = "ProsperClipboardList"
    /// #2600 (QA q1589 n4): the timer that reads the store again while the list is shown (`refreshIfStoreChanged`;
    /// the store has no change hook and the list does not own the listener), and its period in milliseconds.
    static let refreshTimerId: UINT_PTR = 0x434C  // 'CL'; the list window has no other timer
    static let refreshMilliseconds: UINT = 500

    public let session: ClipboardListSession
    public var model: ClipboardListModel { session.model }
    public let window: HWND
    private let edit: HWND
    private let filterLine: HWND
    private let rowLines: [HWND]
    /// #2607: the session's status (`ClipboardListSession.status`), the footer line.
    private let statusLine: HWND
    private let editProc: WNDPROC?
    private var font: HFONT?
    private var fontDpi: UINT = 0
    public private(set) var visible = false
    public var report: (String) -> Void

    /// Creates the window hidden and wires `session` to it. Nil, reported, when the class or a window cannot be made.
    public static func create(session: ClipboardListSession, report: @escaping (String) -> Void) -> ClipboardListWindow? {
        let instance = GetModuleHandleW(nil)
        let registered = className.withCString(encodedAs: UTF16.self) { name -> Bool in
            var wc = WNDCLASSEXW()
            wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.stride)
            wc.lpfnWndProc = clipboardListProc
            wc.hInstance = instance
            wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: Win32.idcArrow))
            wc.hbrBackground = HBRUSH(bitPattern: Win32.colorWindow + 1)
            wc.lpszClassName = name
            return RegisterClassExW(&wc) != 0 || GetLastError() == Win32.errorClassAlreadyExists
        }
        guard registered else {
            report("clipboard list: RegisterClassExW(\(className)) failed, error \(GetLastError())")
            return nil
        }
        let previous = SetThreadDpiAwarenessContext(Win32.dpiAwarenessContextPerMonitorAwareV2)
        defer { if previous != nil { _ = SetThreadDpiAwarenessContext(previous) } }
        let window = className.withCString(encodedAs: UTF16.self) { name in
            CreateWindowExW(Win32.wsExTopmost | Win32.wsExToolWindow, name, name, Win32.wsPopup, 0, 0, 1, 1, nil, nil,
                            instance, nil)
        }
        guard let window else {
            report("clipboard list: CreateWindowExW(\(className)) failed, error \(GetLastError())")
            return nil
        }
        let lineStyle = Win32.ssLeftNoWordWrap | Win32.ssNoPrefix | Win32.ssEndEllipsis
        let edit = child("EDIT", style: Win32.esAutoHScroll, parent: window, id: 1)
        let filter = child("STATIC", style: lineStyle, parent: window, id: 2)
        let rows = (0..<ClipboardListModel.maxVisibleRows).compactMap {
            child("STATIC", style: lineStyle, parent: window, id: 3 + $0)
        }
        let status = child("STATIC", style: lineStyle, parent: window, id: 3 + ClipboardListModel.maxVisibleRows)
        guard let edit, let filter, rows.count == ClipboardListModel.maxVisibleRows, let status else {
            report("clipboard list: creating the list's controls failed, error \(GetLastError())")
            _ = DestroyWindow(window)
            return nil
        }
        let old = SetWindowLongPtrW(edit, Win32.gwlpWndProc,
                                    unsafeBitCast(clipboardListEditProc as WNDPROC, to: LONG_PTR.self))
        let list = ClipboardListWindow(session: session, window: window, edit: edit, filterLine: filter, rowLines: rows,
                                       statusLine: status,
                                       editProc: old == 0 ? nil : unsafeBitCast(old, to: WNDPROC.self), report: report)
        current = list
        session.ownWindow = Int(bitPattern: window)
        session.hideWindow = { [weak list] in list?.hide() }
        session.model.onChange = { [weak list] in list?.drawLines() }
        session.onStatusChange = { [weak list] in list?.drawStatus() }
        return list
    }

    private static func child(_ className: String, style: DWORD, parent: HWND, id: Int) -> HWND? {
        className.withCString(encodedAs: UTF16.self) { name in
            CreateWindowExW(0, name, nil, Win32.wsChild | Win32.wsVisible | style, 0, 0, 1, 1, parent,
                            HMENU(bitPattern: id), GetModuleHandleW(nil), nil)
        }
    }

    private init(session: ClipboardListSession, window: HWND, edit: HWND, filterLine: HWND, rowLines: [HWND],
                 statusLine: HWND, editProc: WNDPROC?, report: @escaping (String) -> Void) {
        self.session = session
        self.window = window
        self.edit = edit
        self.filterLine = filterLine
        self.rowLines = rowLines
        self.statusLine = statusLine
        self.editProc = editProc
        self.report = report
    }

    /// Remembers the window in front, reads the store, places the list on the monitor under the cursor sized for its
    /// DPI, shows it topmost and activates it. A refused activation hides it again, reported (QA q1583 n2).
    public func show() {
        session.willShow()
        var point = POINT()
        _ = GetCursorPos(&point)
        var info = MONITORINFO()
        info.cbSize = DWORD(MemoryLayout<MONITORINFO>.stride)
        var work = LauncherRect(x: 0, y: 0, width: 1024, height: 768)
        if let monitor = MonitorFromPoint(point, Win32.monitorDefaultToNearest), GetMonitorInfoW(monitor, &info) {
            let r = info.rcWork
            work = LauncherRect(x: r.left, y: r.top, width: r.right &- r.left, height: r.bottom &- r.top)
        }
        _ = SetWindowPos(window, Win32.hwndTopmost, work.x, work.y, 1, 1, Win32.swpNoActivate)
        let dpi = GetDpiForWindow(window)
        let layout = ClipboardListLayout.make(workArea: work, dpi: dpi)
        _ = MoveWindow(edit, layout.edit.x, layout.edit.y, layout.edit.width, layout.edit.height, true)
        _ = MoveWindow(filterLine, layout.filter.x, layout.filter.y, layout.filter.width, layout.filter.height, true)
        for (control, rect) in zip(rowLines, layout.rows) {
            _ = MoveWindow(control, rect.x, rect.y, rect.width, rect.height, true)
        }
        _ = MoveWindow(statusLine, layout.status.x, layout.status.y, layout.status.width, layout.status.height, true)
        applyFont(dpi: dpi, height: layout.fontHeight)
        drawLines()
        drawStatus()
        let frame = layout.window
        visible = true
        if SetTimer(window, Self.refreshTimerId, Self.refreshMilliseconds, nil) == 0 {
            report("clipboard list: SetTimer failed, error \(GetLastError()); rows captured while the list is open "
                + "show on its next show")
        }
        _ = SetWindowPos(window, Win32.hwndTopmost, frame.x, frame.y, frame.width, frame.height, Win32.swpShowWindow)
        guard SetForegroundWindow(window) else {
            session.activationRefused()
            return
        }
        _ = SetFocus(edit)
    }

    /// The hotkey and the tray item: shows a hidden list, hides a shown one.
    public func toggle() {
        if visible { hide() } else { show() }
    }

    /// Hides the list and empties the search. Once: the WM_ACTIVATE (WA_INACTIVE) that SW_HIDE sends comes back here.
    public func hide() {
        guard visible else { return }
        visible = false
        session.didHide()
        _ = KillTimer(window, Self.refreshTimerId)
        _ = ShowWindow(window, Win32.swHide)
        _ = "".withCString(encodedAs: UTF16.self) { SetWindowTextW(edit, $0) }
    }

    /// Destroys the window (the self-test, and at quit).
    public func destroy() {
        visible = false
        if let editProc { _ = SetWindowLongPtrW(edit, Win32.gwlpWndProc, unsafeBitCast(editProc, to: LONG_PTR.self)) }
        if ClipboardListWindow.current === self { ClipboardListWindow.current = nil }
        if let font { _ = DeleteObject(HGDIOBJ(font)) }
        font = nil
        _ = DestroyWindow(window)
    }

    /// The model's kind row and row lines into the STATIC controls (the unused ones emptied).
    func drawLines() {
        _ = model.filterLine.withCString(encodedAs: UTF16.self) { SetWindowTextW(filterLine, $0) }
        let lines = model.rowLines
        for (index, control) in rowLines.enumerated() {
            let text = index < lines.count ? lines[index] : ""
            _ = text.withCString(encodedAs: UTF16.self) { SetWindowTextW(control, $0) }
        }
    }

    /// #2607: the session's status into the footer STATIC (emptied when there is none).
    func drawStatus() {
        _ = (session.status ?? "").withCString(encodedAs: UTF16.self) { SetWindowTextW(statusLine, $0) }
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
        model.setQuery(text)
    }

    private func applyFont(dpi: UINT, height: Int32) {
        if font != nil, fontDpi == dpi { return }
        let made = "Segoe UI".withCString(encodedAs: UTF16.self) {
            CreateFontW(height, 0, 0, 0, Win32.fwNormal, 0, 0, 0, Win32.defaultCharset, 0, 0, Win32.clearTypeQuality, 0,
                        $0)
        }
        guard let made else {
            report("clipboard list: CreateFontW failed; the controls keep the system font")
            return
        }
        for control in [edit, filterLine] + rowLines + [statusLine] {
            _ = SendMessageW(control, Win32.wmSetFont, WPARAM(UInt(bitPattern: made)), 1)
        }
        if let font { _ = DeleteObject(HGDIOBJ(font)) }
        font = made
        fontDpi = dpi
    }

    fileprivate func handle(_ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT? {
        if message == Win32.wmCommand {
            if (wParam >> 16) & 0xFFFF == WPARAM(Win32.enChange), LPARAM(Int(bitPattern: edit)) == lParam {
                textChanged()
            }
            return 0
        }
        if message == Win32.wmActivate {
            guard wParam & 0xFFFF == Win32.waInactive else { return nil }
            hide()
            return 0
        }
        if message == Win32.wmClose {
            hide()
            return 0
        }
        // #2600 (QA q1589 n4): the store read again while shown; the rows redraw only when it changed.
        if message == Win32.wmTimer, wParam == Self.refreshTimerId {
            if visible { model.refreshIfStoreChanged() }
            return 0
        }
        return nil
    }

    /// The list's keys, taken from the edit control; nil passes a message on to the control.
    fileprivate func handleEdit(_ message: UINT, _ wParam: WPARAM) -> LRESULT? {
        // #2607: any key empties the status line, a key the edit keeps (a typed character) too.
        if message == Win32.wmKeyDownMsg { session.clearStatus() }
        if message == Win32.wmKeyDownMsg, let key = Self.listKey(wParam, context: keyContext()) {
            session.key(key)
            return 0
        }
        // The WM_CHAR after Enter, Esc, Tab and Ctrl+P: swallowed, or the control beeps or types it.
        if message == Win32.wmChar,
           wParam == Win32.vkReturn || wParam == Win32.vkEscape || wParam == Win32.charTab || wParam == Win32.charCtrlP {
            return 0
        }
        return nil
    }

    /// The list key for a WM_KEYDOWN's virtual key; nil for a key the edit control keeps (`ClipboardListKeys`).
    static func listKey(_ wParam: WPARAM, context: ClipboardListKeyContext) -> ClipboardListKey? {
        ClipboardListKeys.key(virtualKey: UInt(wParam), context: context)
    }

    /// #2598 (QA q1589): the modifiers held (GetKeyState: the high bit is "down") and the search edit's caret
    /// (EM_GETSEL's start and end against GetWindowTextLengthW).
    private func keyContext() -> ClipboardListKeyContext {
        var start: DWORD = 0
        var end: DWORD = 0
        withUnsafeMutablePointer(to: &start) { startPointer in
            withUnsafeMutablePointer(to: &end) { endPointer in
                _ = SendMessageW(edit, Win32.emGetSel, WPARAM(UInt(bitPattern: startPointer)),
                                 LPARAM(Int(bitPattern: endPointer)))
            }
        }
        let length = GetWindowTextLengthW(edit)
        return ClipboardListKeyContext(control: GetKeyState(Win32.vkControlState) < 0,
                                       shift: GetKeyState(Win32.vkShiftState) < 0,
                                       alt: GetKeyState(Win32.vkAltState) < 0,
                                       queryEmpty: length <= 0,
                                       caretAtEnd: start == end && Int64(end) >= Int64(length))
    }

    fileprivate func callEdit(_ hwnd: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
        guard let editProc else { return DefWindowProcW(hwnd, message, wParam, lParam) }
        return CallWindowProcW(editProc, hwnd, message, wParam, lParam)
    }

    fileprivate func owns(_ hwnd: HWND?) -> Bool { hwnd == window }
    fileprivate func ownsEdit(_ hwnd: HWND?) -> Bool { hwnd == edit }
}

/// The list window's procedure, on the loop thread (the main actor), as launcherPopupProc.
func clipboardListProc(_ window: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    let bits = Int(bitPattern: window)
    return MainActor.assumeIsolated {
        let hwnd = HWND(bitPattern: bits)
        if let list = ClipboardListWindow.current, list.owns(hwnd), let result = list.handle(message, wParam, lParam) {
            return result
        }
        return DefWindowProcW(hwnd, message, wParam, lParam)
    }
}

/// The search edit's subclass procedure.
func clipboardListEditProc(_ window: HWND?, _ message: UINT, _ wParam: WPARAM, _ lParam: LPARAM) -> LRESULT {
    let bits = Int(bitPattern: window)
    return MainActor.assumeIsolated {
        let hwnd = HWND(bitPattern: bits)
        guard let list = ClipboardListWindow.current, list.ownsEdit(hwnd) else {
            return DefWindowProcW(hwnd, message, wParam, lParam)
        }
        if let result = list.handleEdit(message, wParam) { return result }
        return list.callEdit(hwnd, message, wParam, lParam)
    }
}
#endif
