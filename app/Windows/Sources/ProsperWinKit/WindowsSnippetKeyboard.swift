// The Windows side of ProsperCore's snippet seams (#2577, W9; docs/windows-app-design.md section 4 "Text expansion"):
//
//   WindowsSnippetKeyboard     SnippetKeyboard: virtual-key codes, after-key work on the main queue, and the injection,
//                              one SendInput batch of VK_BACK, KEYEVENTF_UNICODE text and VK_LEFT, every event tagged
//                              with dwExtraInfo 'PROS' (0x50524F53, the Mac's syntheticEventMagic) so the hook skips it.
//   WindowsSnippetLibrary      SnippetLibrary over the data folder's snippets.json (the Mac's ~/.config/prosper format),
//                              keywords merged by ProsperCore's SnippetKeywords (no phones, no Text Replacements).
//   WindowsSnippetPreferences  SnippetPreferences: the switches, and the ignore list matched by exe name.
//
// Matching, the backspace count and placeholder rendering are ProsperCore's SnippetExpander; nothing here re-decides
// them. The injection never runs while the hook waits for the key's answer: insertPlain is called from the expander
// while the router judges the key (on the main queue, with the hook thread waiting in HookHandoff), so it only builds
// the batch and schedules it (a later main-queue job, after the hook has its answer); before it is sent the focus is
// read again and must still be the same window, exe and focus generation (#2590), and not secure (QA q1556 W9 a).
// When it is not sent, or SendInput inserts nothing, the swallowed trigger key is typed back if the focus is still that
// field (QA q1576 n1). QA q1580 n1: it is dropped, with nothing typed back, when the hook let a key through between the
// fire and the send (`HookHandoff.keysWentThrough(since:)`), since that key is in the field ahead of the backspaces.
// The send itself is a seam: tests and the self-test pass a recorder, never SendInput.
//
// #2599 (design section 4 "Text expansion", section 7 "W7 and W9, own writes", QA q1556 binding): a body longer than
// `pasteThresholdUnits` goes through the clipboard and one tagged Ctrl+V instead of a unicode tap per unit, and the
// clipboard is put back `restoreDelay` later when its sequence number is still the paste's own. Both writes go through
// `ClipboardListener.writeOwn`, so neither the snippet nor the restored clip lands in Win+V history or the cloud
// clipboard; a failed own-write format is reported by name (QA q1588 n4). The clipboard is a seam (`clipboard`, a
// `ClipboardSource`); with none, a previous clip Prosper cannot put back (nothing it reads, or a busy clipboard), or
// (supervisor, D2) a previous clip that carries a privacy marker or comes from an ignored owner (never read, not even
// to put it back), the body is typed as before. Only the previous clip's text or file list is restored.
//
// #2603 (QA q1594 on #2599): a clip Prosper would not put back whole is never pasted over. The formats on the clipboard
// are listed first (`ClipboardFormatListing`, EnumClipboardFormats, no data fetched): any format but CF_UNICODETEXT,
// CF_TEXT, CF_OEMTEXT, CF_LOCALE, CF_HDROP, the privacy marker formats and OLE's "DataObject" and "Ole Private Data"
// (a Word paragraph's RTF and HTML, an Excel range, an image, Explorer's shell formats) types the body instead (n1). A CF_UNICODETEXT over `ClipboardListener.maxTextUnits` (its GlobalSize,
// checked before any decoding) types it too (n2). main.swift passes the loop window, so the long paste is live.
//
// Not in this slice: rich (RTF) snippets (no RTF reader on Windows yet; the library leaves them out of the keywords, so
// they never fire), and `{argument}` fill-ins (no panel: the expander's frontmostPID stays nil, so such a keyword is
// left as typed).
import Foundation
import ProsperCore

#if os(Windows)
import WinSDK
#endif

/// One synthetic key event of an injection batch. Plain values, so a recorder can check what would be sent.
public struct SyntheticKey: Equatable, Sendable {
    public enum Code: Equatable, Sendable {
        /// A virtual-key press (VK_BACK, VK_LEFT, VK_RETURN, VK_TAB).
        case virtualKey(UInt16)
        /// One UTF-16 code unit sent with KEYEVENTF_UNICODE.
        case unicode(UInt16)
    }

    public var code: Code
    public var keyUp: Bool
    /// The INPUT's dwExtraInfo: `WindowsSnippetKeyboard.ownEventTag` for every event Prosper sends.
    public var extraInfo: UInt

    public init(code: Code, keyUp: Bool, extraInfo: UInt) {
        self.code = code
        self.keyUp = keyUp
        self.extraInfo = extraInfo
    }
}

/// What a batch does, read back from its events (the recorder's and the self-test's check).
public struct SyntheticBatchSummary: Equatable, Sendable {
    public var backspaces: Int
    public var text: String
    public var leftArrows: Int
    /// #2599: Ctrl+V chords (`WindowsSnippetKeyboard.pasteChord`: Ctrl down, V down, V up, Ctrl up), the long paste.
    public var pastes: Int
    /// Every event carries the own-event tag.
    public var allTagged: Bool
    /// Every press is followed by its release (a paste chord counts as balanced).
    public var pairsBalanced: Bool

    public init(_ keys: [SyntheticKey]) {
        var backspaces = 0, leftArrows = 0, pastes = 0
        var units: [UInt16] = []
        var balanced = true
        var index = 0
        let chord = WindowsSnippetKeyboard.pasteChord.map(\.code)
        let chordUps = WindowsSnippetKeyboard.pasteChord.map(\.keyUp)
        while index + 1 < keys.count {
            if index + chord.count <= keys.count,
               Array(keys[index..<(index + chord.count)].map(\.code)) == chord,
               Array(keys[index..<(index + chord.count)].map(\.keyUp)) == chordUps {
                pastes += 1
                index += chord.count
                continue
            }
            let down = keys[index], up = keys[index + 1]
            if down.keyUp || !up.keyUp || down.code != up.code { balanced = false }
            switch down.code {
            case .virtualKey(WindowsSnippetKeyboard.vkBack): backspaces += 1
            case .virtualKey(WindowsSnippetKeyboard.vkLeft): leftArrows += 1
            case .virtualKey(WindowsSnippetKeyboard.vkReturn): units.append(0x0A)
            case .virtualKey(WindowsSnippetKeyboard.vkTab): units.append(0x09)
            case .virtualKey: break
            case let .unicode(unit): units.append(unit)
            }
            index += 2
        }
        // An odd event left over is a press without its release.
        if index != keys.count { balanced = false }
        self.backspaces = backspaces
        self.text = String(decoding: units, as: UTF16.self)
        self.leftArrows = leftArrows
        self.pastes = pastes
        self.allTagged = keys.allSatisfy { $0.extraInfo == WindowsSnippetKeyboard.ownEventTag }
        self.pairsBalanced = balanced
    }
}

/// #2603 n1: one format on the clipboard, as EnumClipboardFormats lists it.
public enum ClipboardFormatEntry: Equatable, Sendable {
    /// A format number: a standard one (below 0xC000: predefined, private or GDI), or a registered one whose name did
    /// not read (GetClipboardFormatNameW failed).
    case number(UInt32)
    /// A registered format (0xC000 and up) by its name.
    case registered(String)
}

/// #2603 n1: the EnumClipboardFormats seam of the long paste's clipboard (Windows: `Win32ClipboardSource`).
public protocol ClipboardFormatListing: AnyObject {
    /// Every format on the open clipboard, in EnumClipboardFormats' order; nil when the enumeration failed. Reads no
    /// format's data, so nothing is rendered.
    func formatsPresent() -> [ClipboardFormatEntry]?
}

/// Records the batches the keyboard would send and the work it schedules, so a test or the self-test drives an
/// expansion with no hook and no SendInput. `runPending()` plays the role of the main queue after the hook returned.
@MainActor
public final class SyntheticKeyRecorder {
    public private(set) var batches: [[SyntheticKey]] = []
    public private(set) var pending: [@MainActor @Sendable () -> Void] = []

    public init() {}

    /// The `send` seam: records the batch and reports every event inserted.
    public func send(_ keys: [SyntheticKey]) -> Int {
        batches.append(keys)
        return keys.count
    }

    /// The `schedule` seam: queues `work` for `runPending()`.
    public func schedule(_ work: @escaping @MainActor @Sendable () -> Void) {
        pending.append(work)
    }

    /// Runs the queued work in order, including work it queues, the way the main queue would after the callback.
    public func runPending() {
        while !pending.isEmpty {
            let work = pending.removeFirst()
            work()
        }
    }
}

/// SnippetKeyboard for Windows. See the file header.
@MainActor
public final class WindowsSnippetKeyboard: SnippetKeyboard {
    /// dwExtraInfo of every event Prosper injects: 'PROS', the Mac's `SnippetExpander.syntheticEventMagic`.
    public nonisolated static let ownEventTag: UInt = 0x5052_4F53

    // Virtual-key codes (WinUser.h).
    public nonisolated static let vkBack: UInt16 = 0x08
    public nonisolated static let vkTab: UInt16 = 0x09
    public nonisolated static let vkReturn: UInt16 = 0x0D
    public nonisolated static let vkLeft: UInt16 = 0x25
    /// #2599: VK_CONTROL and 'V', for the long paste's Ctrl+V.
    public nonisolated static let vkControl: UInt16 = 0x11
    public nonisolated static let vkV: UInt16 = 0x56

    /// #2599: a body of more UTF-16 units than this is pasted (clipboard plus Ctrl+V), not typed.
    public nonisolated static let pasteThresholdUnits = 200
    /// #2599: how long after the paste's Ctrl+V the previous clipboard is put back (the Mac's 0.25 s), so the target
    /// app has read the clipboard first.
    public nonisolated static let restoreDelay: TimeInterval = 0.25
    /// #2599: Ctrl+V as four tagged events (Ctrl down, V down, V up, Ctrl up), so the hook passes them through.
    public nonisolated static let pasteChord: [SyntheticKey] = [
        SyntheticKey(code: .virtualKey(vkControl), keyUp: false, extraInfo: ownEventTag),
        SyntheticKey(code: .virtualKey(vkV), keyUp: false, extraInfo: ownEventTag),
        SyntheticKey(code: .virtualKey(vkV), keyUp: true, extraInfo: ownEventTag),
        SyntheticKey(code: .virtualKey(vkControl), keyUp: true, extraInfo: ownEventTag),
    ]

    /// Keys that move the caret, so the typed buffer restarts: the Mac's list in virtual keys (return and keypad
    /// enter are both VK_RETURN, tab, page up and down, end, home, the four arrows).
    public nonisolated static let caretMoveVirtualKeys: Set<Int64> = [
        0x0D,                   // VK_RETURN
        0x09,                   // VK_TAB
        0x21, 0x22, 0x23, 0x24, // VK_PRIOR, VK_NEXT, VK_END, VK_HOME
        0x25, 0x26, 0x27, 0x28, // VK_LEFT, VK_UP, VK_RIGHT, VK_DOWN
    ]

    private let send: @MainActor ([SyntheticKey]) -> Int
    private let schedule: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
    private let focus: @MainActor () -> FocusReading
    /// Why an injection was dropped or came short (the shell logs it; never the typed text).
    public var report: (String) -> Void = { _ in }
    /// QA q1576 n1: the text of the key the expander is firing on (the router's `triggerInFlight`), nil outside the
    /// router. `insertPlain` reads it once, when it is called, so the swallowed key can be typed back.
    public var triggerText: @MainActor () -> String? = { nil }
    /// QA q1580 n1: the hook's handoff in front of the router (`WindowsSnippets.router` wires the router's), nil when
    /// keys come straight to the router. `insertPlain` takes its mark when it is called, the job checks it.
    public var handoff: @MainActor () -> HookHandoff? = { nil }
    /// #2599: the clipboard the long paste writes through (Windows: `Win32ClipboardSource` on the loop's window, which
    /// must own the clipboard for SetClipboardData to work); nil types every body. #2603: it also lists the formats
    /// present (`ClipboardFormatListing`).
    public var clipboard: (any ClipboardSource & ClipboardFormatListing)?
    /// #2608 (QA q1608 n1): whether a long paste puts the previous clipboard back (settings.json's
    /// snippetsRestoreClipboard, set by main.swift's `startSnippets` at launch).
    public var restoresClipboard = SettingsKeys.Defaults.snippetsRestoreClipboard
    private let scheduleAfter: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void

    /// `send` performs a batch and returns how many events went in (Windows: SendInput); `schedule` runs work after
    /// the hook callback (Windows: the main queue); `focus` reads the foreground (Windows: `Win32Focus.read`).
    /// `scheduleAfter` (#2599) runs the clipboard restore after a delay (Windows: the main queue's asyncAfter); nil
    /// hands it to `schedule` without the delay (tests, the self-test).
    public init(send: @escaping @MainActor ([SyntheticKey]) -> Int,
                schedule: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void,
                focus: @escaping @MainActor () -> FocusReading,
                clipboard: (any ClipboardSource & ClipboardFormatListing)? = nil,
                scheduleAfter: (@MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void)? = nil) {
        self.send = send
        self.schedule = schedule
        self.focus = focus
        self.clipboard = clipboard
        self.scheduleAfter = scheduleAfter ?? { _, work in schedule(work) }
    }

    /// The real keyboard: SendInput, the main queue and the real focus read. Nil off Windows. `clipboardOwner`
    /// (#2599) is the loop window's HWND bits; with it long bodies paste, without it they are typed. #2603: main.swift
    /// passes the loop window (`startSnippets(owner:)`).
    public static func live(clipboardOwner: Int? = nil) -> WindowsSnippetKeyboard? {
        #if os(Windows)
        return WindowsSnippetKeyboard(send: { Win32SendInput.send($0) },
                                      schedule: { WindowsSnippetKeyboard.onMainQueue($0) },
                                      focus: { Win32Focus.read() },
                                      clipboard: clipboardOwner.map {
                                          Win32ClipboardSource(owner: HWND(bitPattern: $0))
                                      },
                                      scheduleAfter: { delay, work in
                                          DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                              MainActor.assumeIsolated { work() }
                                          }
                                      })
        #else
        return nil
        #endif
    }

    /// Runs `work` as a later main-queue job, after the router has answered the current key.
    public nonisolated static func onMainQueue(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    public var backspaceKeyCode: Int64 { Int64(Self.vkBack) }
    public var caretMoveKeyCodes: Set<Int64> { Self.caretMoveVirtualKeys }

    public func afterKey(_ work: @escaping @MainActor @Sendable () -> Void) {
        schedule(work)
    }

    /// Called by the expander while the router judges the trigger key: builds the batch and the focus it was matched
    /// in, and schedules the send. The send happens only when the focus is still that window and exe and reads not
    /// secure.
    ///
    /// QA q1576 n1: the trigger key was swallowed when the expander fired, so when the expansion does not happen the
    /// field would lose that character and keep the partial keyword. It is typed back, as tagged unicode taps, when the
    /// injection is dropped but the focus is still the same field (`isSameField`: it now reads secure or unknown), or
    /// when SendInput inserted none of the batch. On a focus move it is dropped: the key was never meant for the new
    /// field. A short but non-zero insert is only reported: part of the batch went in, so retyping the key could land
    /// in the middle of it.
    ///
    /// QA q1580 n1: the job runs on a later main-queue turn than this call, and the hook may let a key through in
    /// between; that key is in the field before the batch, so the backspaces would erase it instead of the keyword. The
    /// handoff's mark is taken here (the count when the trigger key was claimed) and the job drops the whole batch when
    /// a key went through since or one is still waiting (`HookHandoff.keysWentThrough(since:)`). Nothing is typed back
    /// then: the trigger would land after the key that went through, out of order. No handoff or no mark (a direct
    /// `router.handle`) checks nothing, as before.
    ///
    /// #2599: a body over `pasteThresholdUnits` is pasted (`pasteBody`), with every check above unchanged; when the
    /// clipboard cannot take it the typed batch is sent instead.
    public func insertPlain(backspaces: Int, text: String, leftArrows: Int, bundleId: String?) {
        let batch = Self.plainBatch(backspaces: backspaces, text: text, leftArrows: leftArrows)
        guard !batch.isEmpty else { return }
        let matched = focus()
        let trigger = triggerText()
        let gate = self.handoff()
        let mark = gate?.markForKeyInFlight()
        schedule { [weak self] in
            guard let self else { return }
            if let gate, let mark, gate.keysWentThrough(since: mark) {
                // QA q1587 n3: the swallowed trigger key is not typed back here (it would land after the key that went
                // through), so the report says it is lost.
                self.report(Self.droppedForKeyThrough)
                return
            }
            let now = self.focus()
            guard Self.mayInject(matched: matched, now: now) else {
                self.report("snippet: injection dropped, the focus changed or reads as secure")
                if Self.isSameField(matched: matched, now: now) { self.typeBack(trigger) }
                return
            }
            var keys = batch
            var saved: (previous: ClipboardContent, sequence: Int)?
            if let clipboard = self.clipboard, Self.pastes(text), let pasted = self.pasteBody(text, on: clipboard) {
                keys = Self.pasteBatch(backspaces: backspaces, leftArrows: leftArrows)
                saved = pasted
            }
            let inserted = self.send(keys)
            if inserted != keys.count {
                self.report("snippet: SendInput inserted \(inserted) of \(keys.count) events")
            }
            // #2599: put back whether or not the Ctrl+V went in (a paste that inserted nothing still took the clip).
            // #2608 (QA q1608 n1): only when settings.json's snippetsRestoreClipboard is on (the Mac's
            // `Preferences.snippetsRestoreClipboard`); off leaves the snippet on the clipboard.
            if let saved, self.restoresClipboard {
                self.scheduleAfter(Self.restoreDelay) { [weak self] in
                    self?.restoreClipboard(saved.previous, ifSequence: saved.sequence)
                }
            }
            if inserted == 0 { self.typeBack(trigger) }
        }
    }

    /// QA q1580 n1, q1587 n3: the report of a batch dropped because a key went through between the fire and the send.
    public nonisolated static let droppedForKeyThrough =
        "snippet: injection dropped, a key went through before it; trigger key lost"

    /// #2599: whether `text` is long enough to paste.
    public nonisolated static func pastes(_ text: String) -> Bool { text.utf16.count > pasteThresholdUnits }

    /// #2599: the long paste's batch: `backspaces` VK_BACK taps, the tagged Ctrl+V chord, `leftArrows` VK_LEFT taps.
    public nonisolated static func pasteBatch(backspaces: Int, leftArrows: Int) -> [SyntheticKey] {
        plainBatch(backspaces: backspaces, text: "", leftArrows: 0) + pasteChord
            + plainBatch(backspaces: 0, text: "", leftArrows: leftArrows)
    }

    /// #2599: in one open section, saves the clip there now (its file list, else its text), then puts `text` on the
    /// clipboard through `ClipboardListener.writeOwn` and reads the paste's sequence number before CloseClipboard.
    /// Returns the saved clip and the paste's sequence number for the restore, or nil (type instead) when the clipboard
    /// stayed busy, held a private clip, (#2603) held a format Prosper would not put back or a text over
    /// `ClipboardListener.maxTextUnits`, held nothing Prosper can put back, or the write failed (the saved clip is
    /// then put back at once). A
    /// failed own-write format is reported by name and the paste goes on (the text is on the clipboard).
    private func pasteBody(_ text: String, on source: any ClipboardSource & ClipboardFormatListing)
        -> (previous: ClipboardContent, sequence: Int)? {
        let prepared = Self.withOpenClipboard(source) { () -> (previous: ClipboardContent, sequence: Int)? in
            // Supervisor on #2599 (D2): a clip a password manager marked private is never read, not even to put it
            // back: the markers are tested first, and a concealed clip makes the snippet type instead.
            guard !Self.isConcealed(source) else {
                report("snippet: long snippet typed, the clipboard holds a private clip")
                return nil
            }
            // #2603 n1: a clip with any format Prosper would not put back (rich text, a spreadsheet range, an image)
            // is never replaced; the formats are listed with no data fetched.
            guard let formats = source.formatsPresent() else {
                report("snippet: long snippet typed, the clipboard formats did not list")
                return nil
            }
            guard Self.onlyRestorableFormats(formats) else {
                report("snippet: long snippet typed, the clipboard holds formats Prosper cannot put back")
                return nil
            }
            let previous: ClipboardContent
            switch Self.savedContent(source) {
            case .restorable(let content):
                previous = content
            case .textTooLong:
                report("snippet: long snippet typed, the clipboard text is too long to put back")
                return nil
            case .nothing:
                report("snippet: long snippet typed, the clipboard holds nothing Prosper can put back")
                return nil
            }
            let written = ClipboardListener.writeOwn(.text(text), to: source)
            guard written.wrote else {
                let back = ClipboardListener.writeOwn(previous, to: source)
                report("snippet: long snippet typed, the clipboard write failed"
                       + (back.wrote ? "" : "; the previous clipboard was not put back"))
                return nil
            }
            if !written.failedFormats.isEmpty {
                report("snippet: paste: own-write format not set: " + written.failedFormats.joined(separator: ", "))
            }
            return (previous, source.sequenceNumber())
        }
        guard let opened = prepared else {
            report("snippet: long snippet typed, the clipboard is busy")
            return nil
        }
        return opened
    }

    /// #2599: puts `previous` back through `ClipboardListener.writeOwn` when the clipboard's sequence number is still
    /// the paste's (`sequence`); a clip copied since is left alone. Reports a busy clipboard, a failed write and each
    /// own-write format that did not set. Nothing when the clipboard seam was taken away meanwhile.
    private func restoreClipboard(_ previous: ClipboardContent, ifSequence sequence: Int) {
        guard let source = clipboard else { return }
        let outcome = Self.withOpenClipboard(source) { () -> String? in
            guard source.sequenceNumber() == sequence else {
                return "snippet: clipboard restore skipped, the clipboard changed after the paste"
            }
            let written = ClipboardListener.writeOwn(previous, to: source)
            guard written.wrote else { return "snippet: clipboard restore failed, the write did not go through" }
            guard written.failedFormats.isEmpty else {
                return "snippet: clipboard restore: own-write format not set: "
                    + written.failedFormats.joined(separator: ", ")
            }
            return nil
        }
        guard let opened = outcome else {
            report("snippet: clipboard restore failed, the clipboard is busy")
            return
        }
        if let line = opened { report(line) }
    }

    /// #2599 (D2): the clip on the clipboard is concealed by ClipboardListener's rules (`privacyMarkers`), checked
    /// the same way before any content format is fetched: ExcludeClipboardContentFromMonitorProcessing or "Clipboard
    /// Viewer Ignore" present; CanIncludeInClipboardHistory or CanUploadToCloudClipboard present and not a non-zero
    /// DWORD (only the marker format's own bytes are read); else an owner exe on `ClipboardListener.ignoredOwnerExes`.
    static func isConcealed(_ source: any ClipboardSource) -> Bool {
        for name in [ClipboardListener.excludeFormat, ClipboardListener.viewerIgnoreFormat]
        where source.hasFormat(named: name) {
            return true
        }
        for name in [ClipboardListener.canIncludeInHistoryFormat, ClipboardListener.canUploadToCloudFormat]
        where source.hasFormat(named: name) && (source.dword(named: name) ?? 0) == 0 {
            return true
        }
        return ClipboardListener.ignoresOwner(source.ownerExeName())
    }

    /// #2603: what `savedContent` found.
    enum SavedClip: Equatable {
        /// The clip to put back.
        case restorable(ClipboardContent)
        /// n2: a CF_UNICODETEXT over `ClipboardListener.maxTextUnits`, not decoded.
        case textTooLong
        /// No file list and no non-empty text.
        case nothing
    }

    /// #2599: the clip to put back after a paste: its CF_HDROP paths, else its CF_UNICODETEXT (read whole; the
    /// GlobalSize in bytes is checked before it is halved). #2603 n2: a text over `ClipboardListener.maxTextUnits`
    /// units (GlobalSize / 2) is not decoded at all (`textTooLong`): the decode runs on the main queue.
    static func savedContent(_ source: any ClipboardSource) -> SavedClip {
        let files = source.files()
        if !files.isEmpty { return .restorable(.files(files)) }
        guard let bytes = source.textByteCount(), bytes > 0 else { return .nothing }
        guard bytes / 2 <= ClipboardListener.maxTextUnits else { return .textTooLong }
        guard let text = source.text(maxUnits: bytes / 2), !text.isEmpty else { return .nothing }
        return .restorable(.text(text))
    }

    /// #2603 n1: the format numbers a restorable clip may carry: CF_TEXT (1), CF_OEMTEXT (7), CF_UNICODETEXT (13),
    /// CF_HDROP (15), CF_LOCALE (16). Windows synthesizes CF_TEXT, CF_OEMTEXT and CF_LOCALE from CF_UNICODETEXT, so a
    /// plain text copy lists all four.
    public nonisolated static let restorableFormatNumbers: Set<UInt32> = [1, 7, 13, 15, 16]

    /// #2603 n1: the registered formats a restorable clip may carry: the privacy marker formats (a Can* format
    /// holding a non-zero DWORD reaches this check; the others conceal before it). Supervisor on #2603: also OLE's
    /// "DataObject" and "Ole Private Data", plumbing any OleSetClipboard copy adds (modern Notepad, browsers) with no
    /// content the restore would lose; every other registered name still types the snippet.
    public static let restorableFormatNames: Set<String> = [
        ClipboardListener.excludeFormat, ClipboardListener.viewerIgnoreFormat,
        ClipboardListener.canIncludeInHistoryFormat, ClipboardListener.canUploadToCloudFormat,
        "DataObject", "Ole Private Data",
    ]

    /// #2603 n1: whether every format present is one `savedContent` and the own-write formats cover, so putting the
    /// clip back loses nothing. Any other format (RTF, HTML, an Excel range's formats, an image, Explorer's shell formats, a
    /// registered format whose name did not read) means the snippet is typed.
    static func onlyRestorableFormats(_ formats: [ClipboardFormatEntry]) -> Bool {
        formats.allSatisfy { entry in
            switch entry {
            case .number(let number): return restorableFormatNumbers.contains(number)
            case .registered(let name): return restorableFormatNames.contains(name)
            }
        }
    }

    /// #2599: `body` with the clipboard open, as `ClipboardListener` opens it: tried once and then
    /// `ClipboardListener.openRetries` more times, n x `backoffMilliseconds` apart. Nil when every attempt failed.
    static func withOpenClipboard<T>(_ source: any ClipboardSource, _ body: () -> T) -> T? {
        var attempt = 0
        while !source.open() {
            guard attempt < ClipboardListener.openRetries else { return nil }
            attempt += 1
            source.pause(milliseconds: attempt * ClipboardListener.backoffMilliseconds)
        }
        defer { source.close() }
        return body()
    }

    /// Types the swallowed trigger key back: its text as tagged unicode press-release pairs, one SendInput call.
    /// Nothing when there is no trigger (a direct insert, not from the router). Reports the outcome, never the text.
    private func typeBack(_ trigger: String?) {
        guard let trigger, !trigger.isEmpty else { return }
        let taps = Self.plainBatch(backspaces: 0, text: trigger, leftArrows: 0)
        let inserted = send(taps)
        report(inserted == taps.count
               ? "snippet: the trigger key was typed back"
               : "snippet: typing the trigger key back inserted \(inserted) of \(taps.count) events")
    }

    /// Rich snippets never fire on Windows (the library leaves them out of the keywords); a direct insert gets nothing.
    public func insertRich(body: String, context: PlaceholderContext, backspaces: Int) {
        report("snippet: rich snippets are not supported on Windows yet")
    }

    /// No RTF reader on Windows yet: a rich body has no plain projection here.
    public nonisolated func plainText(rich body: String) -> String { "" }

    // MARK: - Pure

    /// QA q1556 W9 a, b: inject only into the window and exe the keyword was typed in, and only on a definite "not
    /// secure" read now. #2590 (design section 7 item a): `now` is read on the main queue just before the send, never in
    /// the hook callback, and its security for a non-classic control is UI Automation's cached verdict for the CURRENT
    /// focus generation; a generation that moved since the keyword was matched (another element, even in the same HWND,
    /// or a focus event not yet evaluated) reads secure and the expansion is dropped.
    public nonisolated static func mayInject(matched: FocusReading, now: FocusReading) -> Bool {
        guard !now.security.readsAsSecure, !matched.security.readsAsSecure else { return false }
        guard now.focusGeneration == matched.focusGeneration else { return false }
        guard now.focusWindow != 0, now.focusWindow == matched.focusWindow else { return false }
        return now.exeName == matched.exeName
    }

    /// QA q1576 n1: the focus is still the field the keyword was typed in (the same focus window of the same exe, and
    /// since #2590 the same focus generation), whatever it reads now; a window number reused by another exe is another
    /// field, and so is another element of the same HWND (a moved generation), so the trigger key is not typed back.
    public nonisolated static func isSameField(matched: FocusReading, now: FocusReading) -> Bool {
        now.focusWindow != 0 && now.focusWindow == matched.focusWindow && now.exeName == matched.exeName
            && now.focusGeneration == matched.focusGeneration
    }

    /// The batch for an expansion: `backspaces` VK_BACK taps, `text` as KEYEVENTF_UNICODE taps (a line break, CR LF
    /// or either alone, as one VK_RETURN, a tab as VK_TAB, which apps take where a unicode control character is
    /// dropped), then `leftArrows` VK_LEFT taps. Every press is followed by its release; every event is tagged.
    public nonisolated static func plainBatch(backspaces: Int, text: String, leftArrows: Int) -> [SyntheticKey] {
        var keys: [SyntheticKey] = []
        func tap(_ code: SyntheticKey.Code) {
            keys.append(SyntheticKey(code: code, keyUp: false, extraInfo: ownEventTag))
            keys.append(SyntheticKey(code: code, keyUp: true, extraInfo: ownEventTag))
        }
        for _ in 0..<max(0, backspaces) { tap(.virtualKey(vkBack)) }
        var afterCR = false
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\r":
                tap(.virtualKey(vkReturn))
                afterCR = true
                continue
            case "\n":
                if !afterCR { tap(.virtualKey(vkReturn)) }
            case "\t":
                tap(.virtualKey(vkTab))
            default:
                for unit in String(scalar).utf16 { tap(.unicode(unit)) }
            }
            afterCR = false
        }
        for _ in 0..<max(0, leftArrows) { tap(.virtualKey(vkLeft)) }
        return keys
    }
}

/// SnippetPreferences for Windows. The switches start from the shared defaults (SettingsKeys.Defaults) until W10's
/// settings.json feeds them; `ignoresApp` is given the foreground window's exe name.
public struct WindowsSnippetPreferences: SnippetPreferences {
    public var autoExpandActive: Bool
    public var expandOnWordBoundary: Bool
    public var ignoredExes: [String]

    public init(autoExpandActive: Bool = SettingsKeys.Defaults.snippetsEnabled && SettingsKeys.Defaults.snippetsAutoExpand,
                expandOnWordBoundary: Bool = SettingsKeys.Defaults.snippetsExpandOnWordBoundary,
                ignoredExes: [String] = SecureFocus.defaultIgnoredExes) {
        self.autoExpandActive = autoExpandActive
        self.expandOnWordBoundary = expandOnWordBoundary
        self.ignoredExes = ignoredExes
    }

    public func ignoresApp(_ bundleId: String) -> Bool {
        SecureFocus.ignores(exe: bundleId, ignored: ignoredExes)
    }
}

/// SnippetLibrary over snippets.json. The file is read at init and re-read (outside the hook: the expander queues
/// `rereadSources` through `afterKey`) once the last read is `rereadInterval` old; a change of its bytes moves
/// `changeToken`. A file that exists but does not decode keeps the snippets read before it (a half-written save);
/// a missing file is no snippets.
@MainActor
public final class WindowsSnippetLibrary: SnippetLibrary {
    public nonisolated static let rereadInterval: TimeInterval = 2

    /// The Mac's snippets.json shape (SnippetStore's Document): `version` is ignored, `collections` is optional.
    struct Document: Decodable {
        var collections: [SnippetStore.CollectionEntry]?
        var snippets: [SnippetStore.Entry]
    }

    private let read: () -> Data?
    private let now: () -> Date
    private var lastRead: Date
    private var lastBytes: Data?
    private var hits: [SnippetHit] = []
    private var affixes: [String: (prefix: String, suffix: String)] = [:]
    public private(set) var changeToken = 0

    /// Reads `file` (the data folder's snippets.json).
    public convenience init(file: URL, now: @escaping () -> Date = Date.init) {
        self.init(read: { try? Data(contentsOf: file) }, now: now)
    }

    /// `read` returns the file's bytes, nil when there is none (the seam the self-test and tests use).
    public init(read: @escaping () -> Data?, now: @escaping () -> Date = Date.init) {
        self.read = read
        self.now = now
        lastRead = now()
        load()
    }

    /// Every saved snippet, rich ones included (the keywords leave those out).
    public var snippets: [SnippetHit] { hits }

    public func keywords() -> [(trigger: String, id: String)] {
        SnippetKeywords.effectiveKeywords(hits.filter { !$0.richText }, collections: affixes, phone: [])
    }

    public func snippet(id: String) -> SnippetHit? { hits.first { $0.name == id } }

    public func snippet(named name: String) -> SnippetHit? {
        let key = name.trimmingCharacters(in: .whitespaces)
        return hits.first { $0.name == key }
    }

    public var sourcesStale: Bool { now().timeIntervalSince(lastRead) >= Self.rereadInterval }

    public func rereadSources() { load() }

    private func load() {
        lastRead = now()
        let bytes = read()
        guard bytes != lastBytes else { return }
        lastBytes = bytes
        guard let bytes else {
            hits = []
            affixes = [:]
            changeToken &+= 1
            return
        }
        guard let document = try? JSONDecoder().decode(Document.self, from: bytes) else { return }
        // As SnippetStore.importJSON: a nameless or empty snippet is dropped, keywords are sanitized.
        hits = document.snippets.compactMap { entry -> SnippetHit? in
            var entry = entry
            entry.name = entry.name.trimmingCharacters(in: .whitespaces)
            guard !entry.name.isEmpty, !entry.text.isEmpty else { return nil }
            entry.keyword = entry.keyword.map(SnippetStore.sanitizeKeyword)
            return SnippetStore.hit(from: entry)
        }
        var affixes: [String: (prefix: String, suffix: String)] = [:]
        for collection in document.collections ?? [] {
            affixes[collection.name] = (collection.prefix ?? "", collection.suffix ?? "")
        }
        self.affixes = affixes
        changeToken &+= 1
    }
}

#if os(Windows)
extension Win32 {
    /// INPUT_KEYBOARD (WinUser.h).
    static let inputKeyboard: DWORD = 1
    /// KEYEVENTF_KEYUP.
    static let keyeventfKeyUp: DWORD = 0x0002
    /// KEYEVENTF_UNICODE.
    static let keyeventfUnicode: DWORD = 0x0004
}

/// #2603 n1: the long paste's format listing on the real clipboard (open, as every `ClipboardSource` read).
extension Win32ClipboardSource: ClipboardFormatListing {
    /// More formats than any clip carries: past it the listing counts as failed (the snippet is typed).
    static let maxListedFormats = 512

    /// EnumClipboardFormats from 0 until it returns 0; the end is told from a failure by the last error (ERROR_SUCCESS
    /// at the end). A number from 0xC000 up is a registered format, named by GetClipboardFormatNameW.
    public func formatsPresent() -> [ClipboardFormatEntry]? {
        var entries: [ClipboardFormatEntry] = []
        var format: UINT = 0
        while entries.count < Self.maxListedFormats {
            SetLastError(0)
            format = EnumClipboardFormats(format)
            if format == 0 { return GetLastError() == 0 ? entries : nil }
            entries.append(Self.entry(format))
        }
        return nil
    }

    /// One listed format: a registered one by name (up to 255 units, the longest a registered name may be), else its
    /// number.
    static func entry(_ format: UINT) -> ClipboardFormatEntry {
        guard format >= 0xC000 else { return .number(UInt32(format)) }
        var buffer = [WCHAR](repeating: 0, count: 256)
        let count = GetClipboardFormatNameW(format, &buffer, Int32(buffer.count))
        guard count > 0, Int(count) < buffer.count else { return .number(UInt32(format)) }
        return .registered(String(decoding: buffer.prefix(Int(count)), as: UTF16.self))
    }
}

/// The real send: one SendInput call for the whole batch, so no physical key can land between its events.
public enum Win32SendInput {
    /// Returns the number of events SendInput inserted (0 when UIPI or another failure blocked them).
    public static func send(_ keys: [SyntheticKey]) -> Int {
        guard !keys.isEmpty else { return 0 }
        var inputs: [INPUT] = keys.map { key in
            var keyboard = KEYBDINPUT()
            switch key.code {
            case let .virtualKey(vk):
                keyboard.wVk = vk
                keyboard.wScan = 0
                keyboard.dwFlags = 0
            case let .unicode(unit):
                keyboard.wVk = 0
                keyboard.wScan = unit
                keyboard.dwFlags = Win32.keyeventfUnicode
            }
            if key.keyUp { keyboard.dwFlags |= Win32.keyeventfKeyUp }
            keyboard.time = 0
            keyboard.dwExtraInfo = ULONG_PTR(key.extraInfo)
            var input = INPUT()
            input.type = Win32.inputKeyboard
            input.ki = keyboard
            return input
        }
        let inserted = SendInput(UINT(inputs.count), &inputs, Int32(MemoryLayout<INPUT>.stride))
        return Int(inserted)
    }
}
#endif
