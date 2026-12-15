// The launcher popup (#2574, W5; docs/windows-app-design.md section 4 and section 6 row W5): a borderless topmost
// window with one edit line and its result lines. Typing runs the query through ProsperCore's CommandRouterCore
// (emoji, calc, units, time, currency, in the Mac's order, CommandRouter.swift runUniversal) with no extension host.
// #2575 (W6): with no answer, the Start-menu apps (StartMenuCatalog.swift) are ranked through ProsperCore's
// UnifiedRanker, as the Mac's unified search runs after those steps, and shown as up to 8 rows. Enter copies the
// answer, or opens the selected app's shortcut, and hides; Up/Down move the selection; Esc and losing focus hide.
//
//   LauncherModel    the logic, with no window: query in, answer, rows and action out. The tests drive it.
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

/// The launcher's emoji preferences on Windows. #2608 (QA q1608 n1): settings.json's emoji keys
/// (`WindowsSettings.launcherPreferences`); `SettingsKeys.Defaults` when built with no arguments.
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
    /// Enter with no answer and no app row: stay open.
    case none
    /// Enter with an answer: copy this text, then hide.
    case copy(String)
    case hide
    /// #2575: Enter on an app row: open this shortcut (`LauncherModel.launch`), then hide; a failure stays open.
    case launch(URL)
}

/// #2575: one line of the launcher's list: the answer, or a Start-menu app.
public struct LauncherRow: Equatable, Sendable {
    public enum Kind: Sendable {
        case answer, app
    }

    public let kind: Kind
    /// The text shown: the answer's line, or the app's name.
    public let title: String
    /// App rows: the shortcut Enter opens.
    public let shortcut: URL?

    public init(kind: Kind, title: String, shortcut: URL? = nil) {
        self.kind = kind
        self.title = title
        self.shortcut = shortcut
    }
}

/// #2574: the launcher's logic, with no window.
@MainActor
public final class LauncherModel {
    public private(set) var query = ""
    /// The current query's answer; nil while it is computed and when there is none.
    public private(set) var answer: LauncherAnswer?
    /// #2575: the list: the answer's one row, or (no answer) the ranked app rows, at most `maxRows`.
    public private(set) var rows: [LauncherRow] = []
    /// #2575: the selected row's index in `rows` (0 when there are none); Up/Down move it.
    public private(set) var selection = 0
    /// #2575: the last failed launch's line, shown above the rows until the query changes or the popup hides.
    public private(set) var error: String?
    /// Called when `answer`, `rows`, `selection` or `error` change (the popup redraws its lines).
    public var onChange: @MainActor () -> Void = {}

    /// #2575: the most app rows shown (the Mac shows 12; the Windows popup is kept to 8 plain lines).
    public nonisolated static let maxRows = 8
    /// #2575: a popup show rescans the Start menu when the last scan is this old (seconds) or older.
    public nonisolated static let rescanAge: TimeInterval = 60
    /// #2600 (QA q1593 n1): the name of the Thread a scan runs on (the tests check the scan ran there).
    public nonisolated static let scanThreadName = "ProsperStartMenuScan"
    /// #2605 (QA q1598 n3): a scan still running this long (seconds) after it started is logged once.
    public nonisolated static let scanStallAge: TimeInterval = 30
    /// #2605 (QA q1598 n3): where a stalled scan is told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }
    /// #2605: the scan in flight was already logged as stalled.
    private var stallReported = false

    /// #2608: read by every `update`; settings.json's emoji keys, set again after the file changes
    /// (`WindowsLiveSettings.apply`).
    public var preferences: any LauncherPreferences
    /// Nil: no currency step (the self-test and the tests; the shell passes one).
    private let currency: CurrencyService?
    private let host: CommandRouterCore.HostProvider
    /// Bumped by every `update`; an answer computed for an older query is dropped.
    private var generation = 0
    /// #2575: where the app rows come from (nil: no app rows). #2598: Sendable, scanned off the loop thread.
    private let source: (any AppCatalogSource & Sendable)?
    /// #2575: ProsperCore's catalog over the Start menu (nil: no app rows). #2598: it holds the last scan's entries
    /// (`AppCatalog.install`); it never scans itself, so nothing walks the Start menu on the loop thread.
    private let catalog: AppCatalog?
    /// #2575: the catalog's entries and lowercased names as of the last finished scan; nil until the first one ends.
    private var apps: (apps: [AppEntry], lower: [String])?
    /// #2575: when the last scan started, by `clock`.
    private var scannedAt: Date?
    /// #2598 (QA q1585 n1): the scan in flight, nil when none; never two at once. #2600 (QA q1593 n1): it stays set
    /// until its thread returns, however long that takes, so a hung walk never has a second one started beside it
    /// (#2601's deadline, which gave a hung scan up and started another, is gone: each given-up scan pinned a thread).
    private var scanTask: Task<Void, Never>?
    /// #2598: bumped each time a scan's entries arrive.
    public private(set) var scanGeneration = 0
    /// #2598: an `update` is computing its answer; arriving scan entries leave the rows to it.
    private var answerPending = false
    /// #2598: a launch is in flight (off the loop thread); Enter does nothing until it ends. #2601 (QA q1592 n1):
    /// cleared by `reset()` too, so a hung launch does not leave Enter dead in later shows.
    public private(set) var launching = false
    /// #2601 (QA q1592 n1): bumped by every `reset()` (the popup hid). A launch's result that arrives under a newer
    /// show neither hides nor shows anything in it, and leaves its `launching` alone.
    private var showGeneration = 0
    private let clock: () -> Date
    /// #2575: opens a shortcut and returns its result (#2598: StartMenuLaunch.openOffLoop; tests pass a recorder).
    private let open: @MainActor (URL) async -> Int

    /// `apps` is where the app rows come from (the real Start menu by default; tests pass a temp folder or a fake),
    /// scanned off the loop thread from the first `willShow` or `warm`, never in init. `open` and `clock` are the
    /// launch and time seams.
    public init(preferences: any LauncherPreferences = WindowsLauncherPreferences(), currency: CurrencyService?,
                host: @escaping CommandRouterCore.HostProvider = { nil },
                apps: (any AppCatalogSource & Sendable)? = StartMenuCatalogSource.live,
                open: @escaping @MainActor (URL) async -> Int = StartMenuLaunch.openOffLoop,
                clock: @escaping () -> Date = { Date() }) {
        self.preferences = preferences
        self.currency = currency
        self.host = host
        self.source = apps
        self.catalog = apps.map { AppCatalog(source: $0) }
        self.open = open
        self.clock = clock
    }

    /// #2575: the popup is about to show. #2598 (QA q1585 n1): starts a scan of the Start menu OFF the loop thread on
    /// the first show, and again when the last scan started `rescanAge` ago or more or in the future
    /// (the clock was set back), unless one is already running; it never waits for it. The popup shows at once with
    /// the last scan's rows (none before the first scan ends), and the new entries arrive through `onChange`. Returns
    /// true when it started a scan. #2600 (QA q1593 n1): the walk runs on a Thread of its own (`scanOffLoop`, as
    /// `StartMenuLaunch.openOffLoop` does), never a cooperative-pool thread; and while a scan's thread still runs, no
    /// show starts another, whatever its age or the clock says (#2601 gave a scan up after 30 s and started a new one:
    /// with a folder that stays hung each given-up walk kept a pool thread, and after as many as the cores every async
    /// hop stalled). A scan that ends late installs its entries (it is the newest scan; none started beside it).
    @discardableResult
    public func willShow() -> Bool {
        guard let source else { return false }
        if scanTask != nil {
            reportStalledScan()
            return false
        }
        let now = clock()
        if let scannedAt {
            let age = now.timeIntervalSince(scannedAt)
            if age >= 0, age < Self.rescanAge { return false }
        }
        scannedAt = now
        stallReported = false
        scanTask = Task { [weak self] in
            let entries = await Self.scanOffLoop(source)
            self?.scanFinished(entries)
        }
        return true
    }

    /// #2605 (QA q1598 n3): a show found the scan in flight. Once per scan, when it started `scanStallAge` ago or more
    /// by `clock`, it is logged: while it runs no rescan starts, so a walk that hung (an offline redirected folder)
    /// would otherwise leave the app rows stale for the process lifetime without a word. A clock set back (a negative
    /// age) logs nothing.
    private func reportStalledScan() {
        guard !stallReported, let scannedAt else { return }
        guard clock().timeIntervalSince(scannedAt) >= Self.scanStallAge else { return }
        stallReported = true
        report("launcher: the Start menu scan has run for over \(Int(Self.scanStallAge)) s (a folder may not answer); "
            + "the app rows stay as they are and no new scan starts until it ends")
    }

    /// #2600 (QA q1593 n1): `source.scan()` on a new Thread (named `scanThreadName`), the caller suspended on a
    /// continuation meanwhile: a walk that blocks (an offline redirected folder) holds that one thread only, never a
    /// thread of the cooperative pool the main actor's async work and the launcher's answers need.
    nonisolated static func scanOffLoop(_ source: any AppCatalogSource & Sendable) async -> [AppEntry] {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: source.scan()) }
            thread.name = scanThreadName
            thread.start()
        }
    }

    /// #2598 (QA q1585 n1): the scan at startup (runShell), so the first show already has rows. `willShow`'s rules.
    @discardableResult
    public func warm() -> Bool { willShow() }

    /// #2598: waits for the scan in flight, if any (the tests).
    public func waitForScan() async {
        await scanTask?.value
    }

    /// #2598: a scan's entries, on the main actor: kept in the catalog, and the rows for the current query filled in
    /// when no answer is shown or being computed for it. #2600: only one scan ever runs, so its entries always install.
    private func scanFinished(_ entries: [AppEntry]) {
        scanTask = nil
        guard let catalog else { return }
        catalog.install(apps: entries)
        apps = catalog.entriesWithLower()
        scanGeneration &+= 1
        guard !answerPending, answer == nil, let apps else { return }
        let fresh = Self.appRows(for: query, apps: apps)
        guard fresh != rows else { return }
        rows = fresh
        selection = min(selection, max(rows.count - 1, 0))
        onChange()
    }

    /// The text changed: clears the answer and the rows, computes the new answer, and keeps it only if no newer
    /// `update` started meanwhile; with no answer, the rows are the ranked apps. Returns the answer kept (nil when there
    /// is none or it was superseded).
    @discardableResult
    public func update(query: String) async -> LauncherAnswer? {
        generation &+= 1
        let mine = generation
        self.query = query
        answerPending = true
        if answer != nil || !rows.isEmpty || error != nil {
            answer = nil
            rows = []
            selection = 0
            error = nil
            onChange()
        }
        let result = await Self.answer(for: query, preferences: preferences, currency: currency, host: host)
        guard mine == generation else { return nil }
        answerPending = false
        answer = result
        if let result {
            rows = [LauncherRow(kind: .answer, title: result.line)]
        } else if let apps {
            rows = Self.appRows(for: query, apps: apps)
        }
        if !rows.isEmpty { onChange() }
        return result
    }

    /// #2575: the app rows for `query`: ProsperCore's UnifiedRanker over the catalog (no quicklinks on Windows yet),
    /// best first, at most `maxRows`.
    static func appRows(for query: String, apps: (apps: [AppEntry], lower: [String])) -> [LauncherRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = UnifiedRanker.rank(query: trimmed, apps: apps, links: [])
        return hits.filter { $0.kind == .app }.prefix(maxRows).map {
            LauncherRow(kind: .app, title: $0.title, shortcut: $0.appURL)
        }
    }

    /// Enter copies the answer, or opens the selected app row's shortcut (nothing with neither); Esc hides.
    public func action(for key: LauncherKey) -> LauncherAction {
        switch key {
        case .enter:
            if launching { return LauncherAction.none }
            if let answer { return .copy(answer.value) }
            if rows.indices.contains(selection), let shortcut = rows[selection].shortcut { return .launch(shortcut) }
            return LauncherAction.none
        case .escape:
            return .hide
        }
    }

    /// #2575: Up (negative) or Down (positive) moves the selection one row, kept inside the rows.
    public func moveSelection(by delta: Int) {
        guard !rows.isEmpty, delta != 0 else { return }
        let next = delta < 0 ? max(selection - 1, 0) : min(selection + 1, rows.count - 1)
        guard next != selection else { return }
        selection = next
        onChange()
    }

    /// #2575: opens `shortcut` through the launch seam. True on success (the popup hides); false on a failure, with
    /// `error` set to the failure's line and the query and rows kept, so the popup stays open showing it. #2598: the
    /// open runs off the loop thread (`StartMenuLaunch.openOffLoop`) and this suspends meanwhile, with `launching` set
    /// (Enter does nothing until it ends); a failure that ends after the popup was hidden or the query changed shows
    /// no error line (the popup still reports it). The Mac records no frecency for an app launch (FrecencyStore is
    /// file engagements only), so neither does this. #2601 (QA q1592 n1): the show is captured too: a result that
    /// arrives after the popup hid (`reset()`, which also cleared `launching`) is `.stale`, whatever it was: no error
    /// line, `launching` left to the newer show (it may hold a newer launch), and the popup only logs it
    /// (`LauncherLaunchEnd`), so an old launch never hides the popup being typed in.
    /// #2600 (QA q1593 n2): `token` is taken by `beginLaunch()` in the key handler itself, before any Task runs, so
    /// an Esc or a WA_INACTIVE in between cannot make the launch belong to the next show, and an autorepeat Enter finds
    /// `launching` already set.
    public func launch(_ shortcut: URL, token: LauncherLaunchToken) async -> LauncherLaunchResult {
        let mine = token.generation
        let show = token.show
        let code = await open(shortcut)
        let failure = StartMenuLaunch.failure(code: code, shortcut: shortcut)
        if let failure { lastLaunchFailure = failure }
        guard show == showGeneration else {
            return .stale("launcher: a launch from an earlier show ended after the popup was hidden: "
                + (failure ?? "opened \(shortcut.lastPathComponent)"))
        }
        launching = false
        guard let failure else {
            if mine == generation { error = nil }
            return .opened
        }
        if mine == generation {
            error = failure
            onChange()
        }
        return .failed(failure)
    }

    /// #2600 (QA q1593 n2): the start of a launch, synchronous, in the key handler that saw Enter return `.launch`:
    /// `launching` is set (a second Enter, autorepeat included, now does nothing) and the query and show generations
    /// are captured as they are at that key, for `launch(_:token:)`.
    public func beginLaunch() -> LauncherLaunchToken {
        launching = true
        return LauncherLaunchToken(generation: generation, show: showGeneration)
    }

    /// `beginLaunch()` and then the launch, in one call (the tests that do not care when the token is taken).
    public func launch(_ shortcut: URL) async -> LauncherLaunchResult {
        await launch(shortcut, token: beginLaunch())
    }

    /// #2598: the last failed launch's line, kept after the popup hid (for the report).
    public private(set) var lastLaunchFailure: String?

    /// #2575: the popup's lines: the error first when there is one, then the rows; with more than one row, or app
    /// rows, the selected row is marked "> " and the others indented.
    public var lines: [String] {
        var out: [String] = []
        if let error { out.append(error) }
        let marked = rows.count > 1 || rows.first?.kind == .app
        for (index, row) in rows.enumerated() {
            out.append(marked ? (index == selection ? "> " : "   ") + row.title : row.title)
        }
        return out
    }

    /// The popup was hidden: the next show starts empty. An answer still being computed is dropped. The scan is kept.
    /// #2601 (QA q1592 n1): a launch still in flight now belongs to an earlier show: its result will be `.stale`, and
    /// Enter works again in the next show.
    public func reset() {
        generation &+= 1
        showGeneration &+= 1
        launching = false
        answerPending = false
        query = ""
        answer = nil
        rows = []
        selection = 0
        error = nil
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
    /// OpenClipboard, write and CloseClipboard on `plain`. False when the clipboard was busy or the text's write
    /// failed. #2598 (q1556 own writes): the plain write is `ClipboardListener.writeOwn`, so the own-write formats
    /// keep a launcher copy out of Win+V history, the cloud clipboard and other monitors as the copy-back does; an
    /// own-write format that did not set is reported by name (q1588 n4) and the copy still counts (the text is on the
    /// clipboard).
    public static func copy(_ text: String, listener: ClipboardListener?, plain: any ClipboardSource,
                            report: (String) -> Void = { _ in }) -> Bool {
        if let listener { return listener.copy(.text(text)) }
        guard plain.open() else { return false }
        defer { plain.close() }
        let written = ClipboardListener.writeOwn(.text(text), to: plain)
        if written.wrote, !written.failedFormats.isEmpty {
            report("launcher: copy: own-write format not set: " + written.failedFormats.joined(separator: ", "))
        }
        return written.wrote
    }
}

/// #2598 (QA q1583 n2): the end of the popup's show, with no window. A popup shown TOPMOST that Windows refused to
/// activate never gets WA_INACTIVE (it was never active), so it would stay up while Esc and every key go to the other
/// app; it hides again, reported, as the history list does (`ClipboardListSession.activationRefused`).
@MainActor
public enum LauncherActivation {
    public static let refusedReport = "launcher: SetForegroundWindow refused (another app holds the foreground lock); "
        + "the popup was hidden again, press the hotkey again"

    /// `setForeground` (SetForegroundWindow on the popup); when it is refused, `report` and then `hide`. True when
    /// the popup was activated.
    @discardableResult
    public static func activate(_ setForeground: () -> Bool, hide: () -> Void, report: (String) -> Void) -> Bool {
        guard setForeground() else {
            report(refusedReport)
            hide()
            return false
        }
        return true
    }
}

/// #2600 (QA q1593 n2): which query (`generation`) and show a launch belongs to, taken when its Enter was handled.
public struct LauncherLaunchToken: Equatable, Sendable {
    let generation: Int
    let show: Int
}

/// #2600 (QA q1593 n2): Enter's launch from the popup's key handler, with no window. The token (`beginLaunch`) is
/// taken synchronously, in the handler's own main-queue turn; only the open and its end run in the Task. Before, the
/// Task took it one turn late: an Esc or WA_INACTIVE in between made the launch belong to the next show, and two
/// autorepeat Enters before the Task ran made two launches.
@MainActor
public enum LauncherEnterLaunch {
    @discardableResult
    public static func start(_ shortcut: URL, model: LauncherModel,
                             end: @escaping @MainActor (LauncherLaunchResult) -> Void) -> Task<Void, Never> {
        let token = model.beginLaunch()
        return Task { @MainActor in
            let result = await model.launch(shortcut, token: token)
            end(result)
        }
    }
}

/// #2601 (QA q1592 n1): how a launch ended, for the popup that started it.
public enum LauncherLaunchResult: Equatable, Sendable {
    /// The shortcut opened, in the show it was started from: the popup hides.
    case opened
    /// It failed in the show it was started from: the line (also the model's `error`) is reported, the popup stays.
    case failed(String)
    /// It ended (either way) after that show was hidden: this log line only; the popup shown now is left alone.
    case stale(String)
}

/// #2601 (QA q1592 n1): the popup's part of a launch's end, with no window: `.opened` hides, `.failed` reports the
/// failure, `.stale` only logs (through `report`, the shell's log) and never hides the popup being typed in.
@MainActor
public enum LauncherLaunchEnd {
    public static func apply(_ result: LauncherLaunchResult, hide: () -> Void, report: (String) -> Void) {
        switch result {
        case .opened:
            hide()
        case .failed(let line):
            report("launcher: " + line)
        case .stale(let line):
            report(line)
        }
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
    /// The first result line (the answer line of #2574).
    public let answer: LauncherRect
    /// #2575: every result line, top to bottom, one 36-pixel line each; `answer` is the first.
    public let lines: [LauncherRect]
    /// CreateFontW's cHeight: negative, a character height in pixels.
    public let fontHeight: Int32

    /// The DPI range used: a value outside it (0 when GetDpiForWindow failed) is clamped, 0 to 96.
    public static let dpiRange: ClosedRange<UInt32> = 48...960
    /// #2575: the most result lines: the rows plus the error line above them.
    public static let maxLines = LauncherModel.maxRows + 1

    /// `lines` result lines (clamped to 1...maxLines). The top stays where the one-line popup's top is, so the popup
    /// grows downward as rows arrive.
    public static func make(workArea: LauncherRect, dpi: UInt32, lines: Int = 1) -> LauncherLayout {
        let usedDpi = Int64(dpi == 0 ? 96 : min(max(dpi, dpiRange.lowerBound), dpiRange.upperBound))
        func scaled(_ value: Int64) -> Int64 { value * usedDpi / 96 }
        let padding = scaled(12), line = scaled(36), margin = scaled(16)
        let count = Int64(min(max(lines, 1), maxLines))
        let workWidth = max(Int64(workArea.width), 0), workHeight = max(Int64(workArea.height), 0)
        let width = max(min(scaled(680), workWidth - 2 * margin), 4 * padding)
        let oneLineHeight = 3 * padding + 2 * line
        let height = 3 * padding + (1 + count) * line
        let x = Int64(workArea.x) + (workWidth - width) / 2
        let y = Int64(workArea.y) + max(workHeight / 4 - oneLineHeight / 2, 0)
        func clamp(_ value: Int64) -> Int32 { Int32(clamping: value) }
        let inner = width - 2 * padding
        let rects = (0..<count).map {
            LauncherRect(x: clamp(padding), y: clamp(2 * padding + (1 + $0) * line), width: clamp(inner),
                         height: clamp(line))
        }
        return LauncherLayout(
            window: LauncherRect(x: clamp(x), y: clamp(y), width: clamp(width), height: clamp(height)),
            edit: LauncherRect(x: clamp(padding), y: clamp(padding), width: clamp(inner), height: clamp(line)),
            answer: rects.first ?? LauncherRect(x: 0, y: 0, width: 0, height: 0),
            lines: rects,
            fontHeight: clamp(-scaled(20)))
    }
}

#if os(Windows)
/// #2574: the popup window. WS_POPUP (no frame, no caption), WS_EX_TOPMOST, WS_EX_TOOLWINDOW (no taskbar button), an
/// EDIT child for the query and #2575's STATIC children, one per result line (`LauncherLayout.maxLines`), the first the
/// answer line of #2574. Created hidden; `show()` scans the Start menu when stale (`LauncherModel.willShow`), places it on
/// the monitor under the cursor and activates it; Esc, losing activation and Enter (after the copy or a launch) hide it.
@MainActor
public final class LauncherPopup {
    /// The popup the window procedures serve. Written and read on the loop thread.
    static var current: LauncherPopup?
    static let className = "ProsperLauncherPopup"

    public let model: LauncherModel
    public let window: HWND
    private let edit: HWND
    /// #2575: the result lines, top to bottom (`LauncherLayout.maxLines` of them); the first is #2574's answer line.
    private let resultLines: [HWND]
    private let listener: ClipboardListener?
    /// The edit control's own procedure, called for everything the subclass does not take.
    private let editProc: WNDPROC?
    private var font: HFONT?
    private var fontDpi: UINT = 0
    /// #2575: the monitor work area and DPI of the last show, for the resize as the line count changes.
    private var workArea = LauncherRect(x: 0, y: 0, width: 1024, height: 768)
    private var shownDpi: UINT = 0
    /// #2575: the line count the window is sized for.
    private var laidOutLines = 1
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
            wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.stride)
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
        // #2575: one single-line STATIC per result line (ids 2, 3, ...), each with its own end ellipsis.
        let lines = (0..<LauncherLayout.maxLines).compactMap {
            child("STATIC", style: Win32.ssLeftNoWordWrap | Win32.ssNoPrefix | Win32.ssEndEllipsis, parent: window,
                  id: 2 + $0)
        }
        guard let edit, lines.count == LauncherLayout.maxLines else {
            report("launcher: creating the popup's controls failed, error \(GetLastError())")
            _ = DestroyWindow(window)
            return nil
        }
        // Subclass the edit: a single-line edit control does not tell its parent about Enter or Esc.
        let old = SetWindowLongPtrW(edit, Win32.gwlpWndProc, unsafeBitCast(launcherEditProc as WNDPROC, to: LONG_PTR.self))
        let popup = LauncherPopup(model: model, window: window, edit: edit, resultLines: lines, listener: listener,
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

    private init(model: LauncherModel, window: HWND, edit: HWND, resultLines: [HWND], listener: ClipboardListener?,
                 editProc: WNDPROC?, report: @escaping (String) -> Void) {
        self.model = model
        self.window = window
        self.edit = edit
        self.resultLines = resultLines
        self.listener = listener
        self.editProc = editProc
        self.report = report
    }

    /// Places the popup on the monitor under the cursor, sized for its DPI, shows it topmost and activates it. #2575:
    /// first a scan of the Start menu is started when the model's scan is missing or stale (#2598, QA q1585 n1: off
    /// the loop thread; the popup shows at once with the last scan's rows and the new ones arrive through onChange).
    /// #2598 (QA q1583 n2): a refused activation hides it again, reported (`LauncherActivation`).
    public func show() {
        model.willShow()
        var point = POINT()
        _ = GetCursorPos(&point)
        var info = MONITORINFO()
        info.cbSize = DWORD(MemoryLayout<MONITORINFO>.stride)
        var work = LauncherRect(x: 0, y: 0, width: 1024, height: 768)
        if let monitor = MonitorFromPoint(point, Win32.monitorDefaultToNearest), GetMonitorInfoW(monitor, &info) {
            let r = info.rcWork
            work = LauncherRect(x: r.left, y: r.top, width: r.right &- r.left, height: r.bottom &- r.top)
        }
        // Onto that monitor first, so GetDpiForWindow reads its DPI.
        _ = SetWindowPos(window, Win32.hwndTopmost, work.x, work.y, 1, 1, Win32.swpNoActivate)
        let dpi = GetDpiForWindow(window)
        workArea = work
        shownDpi = dpi
        let layout = placeControls()
        applyFont(dpi: dpi, height: layout.fontHeight)
        let frame = layout.window
        visible = true
        _ = SetWindowPos(window, Win32.hwndTopmost, frame.x, frame.y, frame.width, frame.height, Win32.swpShowWindow)
        let window = self.window
        guard LauncherActivation.activate({ SetForegroundWindow(window) }, hide: { hide() }, report: report) else {
            return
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
            if LauncherCopy.copy(text, listener: listener, plain: Win32ClipboardSource(owner: window), report: report) {
                hide()
            } else {
                report("launcher: copying the answer failed, error \(GetLastError())")
            }
        case .launch(let shortcut):
            // #2575: hidden only on success; a failure stays open with the model's error line shown, and is reported.
            // #2598: the open runs off the loop thread; the popup acts when it ends. #2601 (QA q1592 n1): a result
            // that arrives after this show was hidden is only logged (LauncherLaunchEnd), never a hide of a newer show.
            // #2600 (QA q1593 n2): the token is taken in this key's handler (LauncherEnterLaunch), not in a Task.
            LauncherEnterLaunch.start(shortcut, model: model) { [weak self] result in
                guard let self else { return }
                LauncherLaunchEnd.apply(result, hide: { self.hide() }, report: self.report)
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

    /// #2575: the model's lines into the result controls (the rest emptied), and the window resized when the line count
    /// changed while it is shown.
    func showAnswer() {
        let lines = model.lines
        for (index, control) in resultLines.enumerated() {
            let text = index < lines.count ? lines[index] : ""
            _ = text.withCString(encodedAs: UTF16.self) { SetWindowTextW(control, $0) }
        }
        let wanted = min(max(lines.count, 1), LauncherLayout.maxLines)
        guard visible, wanted != laidOutLines else { return }
        let frame = placeControls().window
        _ = SetWindowPos(window, nil, frame.x, frame.y, frame.width, frame.height,
                         Win32.swpNoActivate | Win32.swpNoZOrder)
    }

    /// #2575: the layout for the model's line count on the last show's work area and DPI, with the edit and every
    /// result line moved into it (lines past the count get a zero size). Returns the layout.
    @discardableResult
    private func placeControls() -> LauncherLayout {
        let count = min(max(model.lines.count, 1), LauncherLayout.maxLines)
        let layout = LauncherLayout.make(workArea: workArea, dpi: shownDpi, lines: count)
        laidOutLines = count
        _ = MoveWindow(edit, layout.edit.x, layout.edit.y, layout.edit.width, layout.edit.height, true)
        for (index, control) in resultLines.enumerated() {
            let rect = index < layout.lines.count ? layout.lines[index] : LauncherRect(x: 0, y: 0, width: 0, height: 0)
            _ = MoveWindow(control, rect.x, rect.y, rect.width, rect.height, true)
        }
        return layout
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
        for control in [edit] + resultLines {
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
        // #2575: Up/Down move the row selection; the single-line edit has no use for them.
        if message == Win32.wmKeyDownMsg, wParam == Win32.vkUpArrow || wParam == Win32.vkDownArrow {
            model.moveSelection(by: wParam == Win32.vkUpArrow ? -1 : 1)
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
