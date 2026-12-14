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
// Not in this slice: rich (RTF) snippets (no RTF reader on Windows yet; the library leaves them out of the keywords, so
// they never fire), the clipboard paste for long bodies (W7's clipboard writer, with the privacy formats of QA q1556),
// and `{argument}` fill-ins (no panel: the expander's frontmostPID stays nil, so such a keyword is left as typed).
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
    /// Every event carries the own-event tag.
    public var allTagged: Bool
    /// Every press is followed by its release.
    public var pairsBalanced: Bool

    public init(_ keys: [SyntheticKey]) {
        var backspaces = 0, leftArrows = 0
        var units: [UInt16] = []
        var balanced = keys.count % 2 == 0
        var index = 0
        while index + 1 < keys.count {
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
        self.backspaces = backspaces
        self.text = String(decoding: units, as: UTF16.self)
        self.leftArrows = leftArrows
        self.allTagged = keys.allSatisfy { $0.extraInfo == WindowsSnippetKeyboard.ownEventTag }
        self.pairsBalanced = balanced
    }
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

    /// `send` performs a batch and returns how many events went in (Windows: SendInput); `schedule` runs work after
    /// the hook callback (Windows: the main queue); `focus` reads the foreground (Windows: `Win32Focus.read`).
    public init(send: @escaping @MainActor ([SyntheticKey]) -> Int,
                schedule: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void,
                focus: @escaping @MainActor () -> FocusReading) {
        self.send = send
        self.schedule = schedule
        self.focus = focus
    }

    /// The real keyboard: SendInput, the main queue and the real focus read. Nil off Windows.
    public static func live() -> WindowsSnippetKeyboard? {
        #if os(Windows)
        return WindowsSnippetKeyboard(send: { Win32SendInput.send($0) },
                                      schedule: { WindowsSnippetKeyboard.onMainQueue($0) },
                                      focus: { Win32Focus.read() })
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
                self.report("snippet: injection dropped, a key went through before it")
                return
            }
            let now = self.focus()
            guard Self.mayInject(matched: matched, now: now) else {
                self.report("snippet: injection dropped, the focus changed or reads as secure")
                if Self.isSameField(matched: matched, now: now) { self.typeBack(trigger) }
                return
            }
            let inserted = self.send(batch)
            if inserted != batch.count {
                self.report("snippet: SendInput inserted \(inserted) of \(batch.count) events")
            }
            if inserted == 0 { self.typeBack(trigger) }
        }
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
        let inserted = SendInput(UINT(inputs.count), &inputs, Int32(MemoryLayout<INPUT>.size))
        return Int(inserted)
    }
}
#endif
