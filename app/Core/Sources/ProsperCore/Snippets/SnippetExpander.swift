import Foundation

/// A pure expansion decision, computed off the typed buffer. Separated from the
/// key-injection side effects so it is unit-testable without a real keyboard.
public enum SnippetExpansionDecision: Equatable, Sendable {
    case none
    /// Plain-text expansion: delete `backspaces`, type `insertText`, then move the
    /// caret left `leftArrows` times (for `{cursor}`).
    case insertPlain(name: String, backspaces: Int, insertText: String, leftArrows: Int)
    /// Rich (RTF) expansion: the platform's keyboard decodes + resolves the body on the main
    /// actor, so the plan only carries the snippet + backspace count.
    case insertRich(name: String, backspaces: Int)
    /// #842: the snippet has `{argument}` fields (required or defaulted, nested
    /// ones included): the fill-in panel asks for them. As with an expansion, the
    /// trigger key is swallowed and `backspaces` erase the keyword at match time;
    /// submit inserts at the caret (re-appending `delimiter`), cancel re-types
    /// `keyword` (as typed) and a printable `delimiter`.
    case needsArguments(name: String, backspaces: Int, delimiter: String, keyword: String)
}

/// Watches the typed-character stream (fed by the platform's key capture: on the Mac
/// the single shared autocomplete CGEvent tap) and performs Alfred/Raycast-style inline
/// snippet expansion: detect a typed keyword, backspace it, and inject the resolved snippet.
///
/// This type owns NO key capture of its own — the platform forwards every keystroke
/// to `handle` first. What only the platform can do comes in through #2559's seams:
/// `SnippetPreferences` (the switches), `SnippetLibrary` (the keyword list and the
/// snippets behind it), `SnippetKeyboard` (key codes, after-key work and the injection),
/// and the closures below (fill-in panel, focus, secure input, the live reads).
/// The Mac app's `SnippetExpander()` / `.shared` wire the Mac's.
@MainActor
public final class SnippetExpander {
    private let preferences: any SnippetPreferences
    private let library: any SnippetLibrary
    private let keyboard: any SnippetKeyboard

    /// Printable characters typed since the last caret-moving key (its own rules,
    /// independent of the autocomplete shadow which is tuned for stale-AX).
    public private(set) var buffer = ""
    /// #842: a fill-in panel is open. Keys typed into it reach this tap too: they
    /// must neither expand nor ask again, and they leave nothing in the buffer.
    public private(set) var prompting = false
    public private(set) var cachedKeywords: [(trigger: String, id: String)] = []
    private var cachedToken: Int = -1

    // e2e tracing — gated on PROSPER_E2E, no-op otherwise. The expansion suite runs
    // the app out-of-process; this is its only window into the trigger pipeline.
    private static let e2eTrace = ProcessInfo.processInfo.environment["PROSPER_E2E"] == "1"
    @_spi(ProsperApp) public static func e2elog(_ msg: @autoclosure () -> String) {
        if e2eTrace { FileHandle.standardError.write(Data("[e2e-snippet] \(msg())\n".utf8)) }
    }

    // #2592 (QA q1576 n3): the trace lines carry lengths and reasons, never what was typed: no typed text, no buffer,
    // and no key code for a key that typed text (on Windows a virtual-key code names the letter).

    /// The line for every key the tap hands over.
    @_spi(ProsperApp) nonisolated public static func handleTraceLine(keyCode: Int64, typed: String, controlHeld: Bool,
                                                   commandHeld: Bool) -> String {
        let key = typed.isEmpty ? String(keyCode) : "text"
        return "handle key=\(key) typedLen=\(typed.utf16.count) ctrl=\(controlHeld) cmd=\(commandHeld)"
    }

    /// The line after a typed character went into the buffer.
    @_spi(ProsperApp) nonisolated public static func bufferTraceLine(buffer: String, bundleId: String?) -> String {
        "bufferLen=\(buffer.count) bundle=\(bundleId ?? "nil")"
    }

    /// The line when the buffer completes no keyword.
    @_spi(ProsperApp) nonisolated public static func noMatchTraceLine(buffer: String, keywordCount: Int) -> String {
        "no match for bufferLen=\(buffer.count) (\(keywordCount) keywords)"
    }

    public init(preferences: any SnippetPreferences, library: any SnippetLibrary, keyboard: any SnippetKeyboard) {
        self.preferences = preferences
        self.library = library
        self.keyboard = keyboard
    }

    // MARK: - Fill-in seams (#842)

    // The platform sets these (the Mac app's `SnippetExpander()`); tests swap them: no real panel, focus change,
    // key event or secure-input read. The defaults ask nothing, focus nothing and read nothing.
    public var prompt: (_ title: String, _ fields: [ArgumentSpec],
                        _ done: @escaping @MainActor ([String: String]?) -> Void) -> Void = { _, _, done in done(nil) }
    /// Brings the open fill-in panel forward (a second argument snippet asked while it is open).
    public var reveal: () -> Void = {}
    /// Says the fill-in's insert or keyword re-type was not sent (secure input came on while
    /// the panel asked, or the target app was not frontmost once focus returned).
    public var alert: () -> Void = {}
    /// Notes why a fill-in's insert or re-type was dropped (Mac: the "snippets" log).
    public var report: (String) -> Void = { _ in }
    /// Brings app `pid` forward; false when it could not.
    public var activateApp: (Int32) -> Bool = { _ in false }
    public var frontmostPID: () -> Int32? = { nil }
    /// #2563: fails closed. A platform that does not wire its secure-input read never expands (a password field
    /// would otherwise take a snippet silently); the Mac convenience init sets the real read, tests set `{ false }`.
    public var secureInputActive: () -> Bool = { true }
    /// #2563: the detail appended to the e2e "bail: snippets disabled" line (Mac: the extension switch and the
    /// user's two toggles). Read only when PROSPER_E2E traces.
    public var bailDetail: () -> String = { "" }
    /// #2554: the live placeholder context's reads, made only when a template asks (`LiveReads`). Seams so a test
    /// counts them and never reads the clipboard store or the snippet files.
    public var readClipboard: () -> String? = { nil }
    public var readHistoryEntry: (Int) -> String? = { _ in nil }
    public var readSnippetBodies: () -> (String) -> String? = { { _ in nil } }
    /// The extension host that resolves extension-contributed placeholders (Mac: the registry). nil = none.
    public var extensionHost: CommandRouterCore.HostProvider = { nil }
    /// Wait between asking the target app forward and checking it came forward.
    public var focusSettle: TimeInterval = 0.15
    /// Performs a decision (backspaces, typing or paste, caret). `arguments` feed a rich body.
    public lazy var execute: (SnippetExpansionDecision, [String: String], String?) -> Void = { [unowned self] in
        self.perform($0, arguments: $1, bundleId: $2)
    }

    /// The e2e trace line for the auto-expand switch being off, with the platform's `bailDetail` when it gives one.
    public func disabledBailLine() -> String {
        let detail = bailDetail()
        return detail.isEmpty ? "bail: snippets disabled" : "bail: snippets disabled \(detail)"
    }

    // MARK: - Tap hook

    /// Called by the platform's key capture for every keyDown (on the Mac `AutocompleteEngine.handle`, before
    /// its own autocomplete logic). Returns true when an expansion fired (the keyword was
    /// erased and the snippet injected).
    public func handle(keyCode: Int64, typed: String, controlHeld: Bool,
                       optionHeld: Bool, commandHeld: Bool, bundleId: String?) -> Bool {
        Self.e2elog(Self.handleTraceLine(keyCode: keyCode, typed: typed, controlHeld: controlHeld,
                                         commandHeld: commandHeld))
        guard !prompting else { buffer = ""; return false }
        // Modifier chords are never snippet text.
        if controlHeld || commandHeld {
            return false
        }

        var didAppend = false
        if keyCode == keyboard.backspaceKeyCode {
            buffer = String(buffer.dropLast())
        } else if keyboard.caretMoveKeyCodes.contains(keyCode) {
            buffer = ""
            return false
        } else if !typed.isEmpty,
                  typed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            buffer += typed
            if buffer.count > 64 { buffer = String(buffer.suffix(64)) }
            didAppend = true
        }

        if didAppend { Self.e2elog(Self.bufferTraceLine(buffer: buffer, bundleId: bundleId)) }

        // Only a freshly-typed character can complete a keyword.
        guard didAppend else { return false }

        // Gating — independent of autocomplete's per-app denylist.
        guard preferences.autoExpandActive else {
            Self.e2elog(disabledBailLine())
            return false
        }
        if let bundleId, preferences.ignoresApp(bundleId) {
            Self.e2elog("bail: bundle ignored \(bundleId)"); return false
        }
        guard !secureInputActive() else { Self.e2elog("bail: secure input"); return false }

        refreshKeywordsInTap()
        guard !cachedKeywords.isEmpty else { Self.e2elog("bail: no keywords cached"); return false }

        // Match first so the live context can pre-resolve any custom placeholders
        // for the specific snippet that fired (resolution touches the MainActor
        // extension registry; doing it eagerly keeps the pure planner isolation-free).
        guard let match = SnippetMatcher.match(buffer: buffer, keywords: cachedKeywords,
                                               wordBoundaryMode: preferences.expandOnWordBoundary),
              let hit = library.snippet(id: match.id) else {
            Self.e2elog(Self.noMatchTraceLine(buffer: buffer, keywordCount: cachedKeywords.count))
            return false
        }
        Self.e2elog("match id=\(match.id) kwLen=\(match.keywordLength) delim=\(match.consumedDelimiter)")

        let context = context(for: hit)
        let decision = Self.plan(
            buffer: buffer,
            keywords: cachedKeywords,
            lookup: { self.library.snippet(id: $0) },
            context: context,
            wordBoundaryMode: preferences.expandOnWordBoundary,
            richPlainText: keyboard.plainText(rich:)
        )
        Self.e2elog("decision=\(decision)")
        return run(decision, hit: hit, context: context, bundleId: bundleId)
    }

    /// Carries out a typed keyword's decision. Returns true when the trigger key is
    /// swallowed: an expansion fired, or a fill-in erased the keyword and asks next tick.
    public func run(_ decision: SnippetExpansionDecision, hit: SnippetHit, context: PlaceholderContext,
                    bundleId: String?) -> Bool {
        guard !prompting else { buffer = ""; return false }
        switch decision {
        case .none:
            return false
        case let .needsArguments(name, backspaces, delimiter, keyword):
            buffer = ""
            // Destructive work happens now, while the field is known (TextExpander's order).
            guard !secureInputActive(), let target = frontmostPID() else { return false }
            execute(.insertPlain(name: name, backspaces: backspaces, insertText: "", leftArrows: 0), [:], bundleId)
            fillIn(hit, fields: Self.fillInFields(hit, snippetByKeyword: context.snippetByKeyword,
                                                  richPlainText: keyboard.plainText(rich:)),
                   context: context, target: target, delimiter: delimiter,
                   retype: Self.retype(keyword: keyword, delimiter: delimiter), bundleId: bundleId)
            return true
        case .insertPlain, .insertRich:
            buffer = ""
            execute(decision, [:], bundleId)
            return true
        }
    }

    // MARK: - Pure planning (unit-tested)

    /// Computes what to do for the current buffer. Pure: no platform calls, no side effects
    /// (rich expansion is deferred to the executor, which needs the platform's rich-text decode;
    /// `richPlainText` is its plain projection, where a rich body's `{argument}` fields are read).
    nonisolated public static func plan(buffer: String,
                                        keywords: [(trigger: String, id: String)],
                                        lookup: (String) -> SnippetHit?,
                                        context: PlaceholderContext,
                                        wordBoundaryMode: Bool,
                                        richPlainText: (String) -> String) -> SnippetExpansionDecision {
        guard let match = SnippetMatcher.match(buffer: buffer, keywords: keywords,
                                               wordBoundaryMode: wordBoundaryMode),
              let hit = lookup(match.id) else { return .none }

        // The trigger key that fired this is SWALLOWED by the tap (still in-flight),
        // so it was never delivered to the field. In immediate mode that final key
        // is the keyword's last char → the field holds `keywordLength - 1` chars. In
        // word-boundary mode the final key is the delimiter (not yet delivered) and
        // the whole keyword is in the field → backspace `keywordLength`.
        let backspaces = match.consumedDelimiter ? match.keywordLength : (match.keywordLength - 1)

        // Re-append the consumed delimiter so the user's word break survives.
        let delimiter = match.consumedDelimiter ? String(buffer.last ?? " ") : ""
        // #732: a Text Replacement types its phrase as written ("{date}" stays), no caret move.
        if hit.literal {
            return .insertPlain(name: hit.name, backspaces: backspaces, insertText: hit.text + delimiter, leftArrows: 0)
        }

        // #842: every field (defaulted too) is asked for unless the context already holds it.
        if fillInFields(hit, snippetByKeyword: context.snippetByKeyword, richPlainText: richPlainText)
            .contains(where: { context.arguments[$0.name] == nil }) {
            let typed = buffer.suffix(match.keywordLength + delimiter.count).prefix(match.keywordLength)
            return .needsArguments(name: hit.name, backspaces: backspaces, delimiter: delimiter, keyword: String(typed))
        }
        return expansion(hit, context, backspaces: backspaces, delimiter: delimiter)
    }

    /// The insert for `hit` rendered against `context` (its arguments filled in).
    nonisolated public static func expansion(_ hit: SnippetHit, _ context: PlaceholderContext,
                                             backspaces: Int, delimiter: String) -> SnippetExpansionDecision {
        if hit.richText {
            return .insertRich(name: hit.name, backspaces: backspaces)
        }
        let (resolved, cursorOffset) = PlaceholderEngine.render(hit.text, context)
        let insertText = resolved + delimiter
        let leftArrows = cursorOffset.map { insertText.count - $0 } ?? 0
        return .insertPlain(name: hit.name, backspaces: backspaces,
                            insertText: insertText, leftArrows: max(0, leftArrows))
    }

    /// The `{argument}` fields inserting `hit` asks for: `PlaceholderEngine.arguments`
    /// order, de-duplicated by name, nested `{snippet:kw}` ones included. A rich body
    /// is read through its plain projection; a Text Replacement never asks.
    nonisolated public static func fillInFields(_ hit: SnippetHit,
                                                snippetByKeyword: (String) -> String?,
                                                richPlainText: (String) -> String) -> [ArgumentSpec] {
        guard !hit.literal else { return [] }
        let template = hit.richText ? richPlainText(hit.text) : hit.text
        return PlaceholderEngine.arguments(in: template, snippetByKeyword: snippetByKeyword)
    }

    /// Whether inserting `hit` asks for `{argument}` values: the one formula behind the
    /// palette's fill-in row action, for Mac and phone rows alike.
    nonisolated public static func asksForArguments(_ hit: SnippetHit, snippetByKeyword: (String) -> String?,
                                                    richPlainText: (String) -> String) -> Bool {
        !fillInFields(hit, snippetByKeyword: snippetByKeyword, richPlainText: richPlainText).isEmpty
    }

    /// What a cancelled typed fill-in puts back: the keyword as typed, then the delimiter
    /// only when printable. Return, Enter and Tab never: in a chat field they would send it.
    nonisolated public static func retype(keyword: String, delimiter: String) -> String {
        let printable = !delimiter.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
        return keyword + (printable ? delimiter : "")
    }

    // MARK: - Live placeholder context

    /// The plan's context for `hit`. A Text Replacement inserts literally and plan() never reads
    /// its context, so it gets an empty one: no clipboard-history decrypt per expansion (#733).
    public func context(for hit: SnippetHit) -> PlaceholderContext {
        hit.literal ? PlaceholderContext() : liveContext(template: hit.text)
    }

    /// Snapshots the MainActor-isolated state (clipboard history, snippet bodies,
    /// pre-resolved custom placeholders for `template`) into plain values so the
    /// resulting context's closures stay pure — safe to call from the `nonisolated`
    /// planner without touching actor state.
    /// #2554: the clipboard, clipboard history and snippet bodies are read the first time the template asks for them
    /// (once per context, `LiveReads`), no longer up front: an expansion inside the key tap used to read the clipboard,
    /// decrypt every clipboard-history entry from disk and load every snippet body for a template that used none.
    private func liveContext(template: String) -> PlaceholderContext {
        let reads = LiveReads(self)
        // Pre-resolve extension-contributed placeholders this template uses, keyed
        // by raw token body (what PlaceholderEngine passes to `custom`).
        var customs: [String: String] = [:]
        if let host = extensionHost() {
            for token in PlaceholderEngine.customTokens(in: template) {
                if let value = host.resolvePlaceholder(name: token.name, raw: token.raw) {
                    customs[token.raw] = value
                }
            }
        }
        var ctx = PlaceholderContext()
        ctx.clipboard = { MainActor.assumeIsolated { reads.clipboard() } }
        ctx.clipboardHistory = { n in MainActor.assumeIsolated { reads.historyEntry(n) } }
        ctx.snippetByKeyword = { key in MainActor.assumeIsolated { reads.snippet(key) } }
        ctx.custom = { _, raw in customs[raw] }
        return ctx
    }

    public func refreshKeywordsIfNeeded() {
        // #733: the re-read once the last one is stale, so an entry added in System Settings expands without an app
        // activation; a change bumps the token, so before the guard.
        if library.sourcesStale { library.rereadSources() }
        rebuildKeywordsIfNeeded()
    }

    /// #2514: the tap callback's form. The 30 s Text Replacements re-read is an NSSpellChecker XPC round trip, so it
    /// runs after the callback (`SnippetKeyboard.afterKey`, with the keyword rebuild a change asks for); this
    /// keystroke matches against the keywords cached so far.
    /// #2554: a token change (a snippet edit, a phone set sync, the first typed key after launch) rebuilds here from
    /// the Text Replacements read so far; the re-read that rebuild used to make in the callback is queued with it.
    public func refreshKeywordsInTap() {
        let changed = cachedToken != library.changeToken
        if changed || library.sourcesStale {
            keyboard.afterKey { [weak self] in self?.rereadTextReplacements() }
        }
        if changed { rebuildKeywords() }
    }

    /// #2554: the queued re-read: a change bumps the token, and the keywords follow it here, not on the next key.
    public func rereadTextReplacements() {
        library.rereadSources()
        if cachedToken != library.changeToken { rebuildKeywords() }
    }

    private func rebuildKeywordsIfNeeded() {
        guard cachedToken != library.changeToken else { return }
        library.rereadSources()   // #732: re-read with every rebuild (a change bumps the token again)
        rebuildKeywords()
    }

    /// The keyword list from the stores and the Text Replacements read so far (no re-read).
    private func rebuildKeywords() {
        cachedKeywords = library.keywords()
        cachedToken = library.changeToken
    }

    // MARK: - Direct insertion (bound hotkey, sn palette: no typed keyword)

    /// Inserts a snippet by name with no buffer to backspace — used by a bound
    /// Shortcuts hotkey (`ExtensionShortcuts.fire`) rather than typed keyword
    /// auto-expansion. The frontmost app is the target.
    public func insertByName(_ name: String, bundleId: String?) {
        guard let hit = library.snippet(named: name) else { return }
        insert(hit, context: context(for: hit), target: frontmostPID(), bundleId: bundleId)
    }

    /// The hotkey's and the `sn` palette's way in: asks for `hit`'s fields first
    /// (then inserts into `target`), else inserts at once. With a fill-in already open
    /// it brings that one forward; with no app to return to it does not ask at all.
    public func insert(_ hit: SnippetHit, context: PlaceholderContext, target: Int32?, bundleId: String?) {
        let fields = Self.fillInFields(hit, snippetByKeyword: context.snippetByKeyword,
                                       richPlainText: keyboard.plainText(rich:))
        guard fields.isEmpty else {
            if prompting { reveal(); return }
            guard let target else { return }
            fillIn(hit, fields: fields, context: context, target: target, delimiter: "", retype: "",
                   bundleId: bundleId)
            return
        }
        execute(Self.expansion(hit, context, backspaces: 0, delimiter: ""), [:], bundleId)
    }

    // MARK: - Fill-in (#842: collect, then insert)

    /// Row action id the `sn` palette puts on a snippet that asks for arguments;
    /// the runner handles it natively (`RunnerPanel.performFileAction`).
    nonisolated public static let fillInActionID = "snippets.fill"

    /// Asks for `fields`, then returns focus to `target` and inserts at its caret, erasing
    /// nothing (a typed keyword was erased at match time). Shared by all three paths.
    /// Cancel returns focus and types `retype` back (a typed keyword; "" from the palette
    /// or a hotkey). A target that is gone or not frontmost once focus returned gets
    /// nothing and a beep; secure input on by then gets nothing and a beep.
    /// Never asks inside a secure input field, nor while another fill-in is open. `prompting`
    /// holds until the insert or re-type is sent, so the expander never reads it back as typed keys.
    public func fillIn(_ hit: SnippetHit, fields: [ArgumentSpec], context: PlaceholderContext,
                       target: Int32, delimiter: String, retype: String, bundleId: String?) {
        guard !prompting, !secureInputActive() else { return }
        prompting = true
        prompt(Self.displayName(hit.name), fields) { [weak self] values in
            guard let self else { return }
            self.buffer = ""
            let decision: SnippetExpansionDecision?
            if let values {
                var ctx = context
                ctx.arguments = values
                decision = Self.expansion(hit, ctx, backspaces: 0, delimiter: delimiter)
            } else {
                decision = retype.isEmpty ? nil
                    : .insertPlain(name: hit.name, backspaces: 0, insertText: retype, leftArrows: 0)
            }
            // #848: anything the panel was going to send and could not beeps, or the erased
            // keyword (and the insert) vanish silently. A palette or hotkey cancel sends nothing.
            let willSend = decision != nil
            let what = values == nil ? "keyword re-type" : "insert"
            guard self.activateApp(target), let decision else {
                if willSend { self.sendDropped(what, "activating the target app failed") }
                self.prompting = false; return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + self.focusSettle) {
                defer { self.prompting = false }
                // Another app came forward meanwhile: its field is not the one the keyword was typed in.
                guard self.frontmostPID() == target else {
                    self.sendDropped(what, "another app is frontmost")
                    return
                }
                guard !self.secureInputActive() else { self.alert(); return }
                self.execute(decision, values ?? [:], bundleId)
            }
        }
    }

    private func sendDropped(_ what: String, _ why: String) {
        report("snippet fill-in: \(what) dropped, \(why)")
        alert()
    }

    /// A phone snippet's name is its namespaced id; the panel shows the snippet's own name.
    nonisolated public static func displayName(_ name: String) -> String {
        name.split(separator: "\u{1}").last.map(String.init) ?? name
    }

    private func perform(_ decision: SnippetExpansionDecision, arguments: [String: String], bundleId: String?) {
        switch decision {
        case let .insertPlain(_, backspaces, insertText, leftArrows):
            keyboard.insertPlain(backspaces: backspaces, text: insertText, leftArrows: leftArrows, bundleId: bundleId)
        case let .insertRich(name, backspaces):
            executeRich(name: name, backspaces: backspaces, arguments: arguments)
        case .none, .needsArguments:
            break
        }
    }

    // MARK: - Rich (RTF) execution

    private func executeRich(name: String, backspaces: Int, arguments: [String: String]) {
        guard let hit = library.snippet(named: name) else { return }
        // Discover/pre-resolve placeholders against the decoded plain projection
        // (tokens are brace-escaped in the RTF source itself).
        let plain = keyboard.plainText(rich: hit.text)
        var context = liveContext(template: plain)
        context.arguments = arguments
        keyboard.insertRich(body: hit.text, context: context, backspaces: backspaces)
    }
}

/// #2554: one live context's reads, each made the first time the template asks for it and then kept, so a context
/// reads the clipboard, a history entry or the snippet bodies at most once, and not at all when nothing asks.
@MainActor
private final class LiveReads {
    private let expander: SnippetExpander
    private var clip: String??
    private var history: [Int: String?] = [:]
    private var bodies: ((String) -> String?)?

    init(_ expander: SnippetExpander) { self.expander = expander }

    func clipboard() -> String? {
        if let clip { return clip }
        let value = expander.readClipboard()
        clip = .some(value)
        return value
    }

    func historyEntry(_ n: Int) -> String? {
        if let kept = history[n] { return kept }
        let value = expander.readHistoryEntry(n)
        history[n] = .some(value)
        return value
    }

    func snippet(_ key: String) -> String? {
        if bodies == nil { bodies = expander.readSnippetBodies() }
        return bodies?(key)
    }
}
