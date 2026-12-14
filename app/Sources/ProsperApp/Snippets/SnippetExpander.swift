import AppKit
import CoreGraphics
import os

/// A pure expansion decision, computed off the typed buffer. Separated from the
/// CGEvent side effects so it is unit-testable without AppKit / a real keyboard.
enum SnippetExpansionDecision: Equatable {
    case none
    /// Plain-text expansion: delete `backspaces`, type `insertText`, then move the
    /// caret left `leftArrows` times (for `{cursor}`).
    case insertPlain(name: String, backspaces: Int, insertText: String, leftArrows: Int)
    /// Rich (RTF) expansion: the executor decodes + resolves the RTF on the main
    /// actor (AppKit), so the plan only carries the snippet + backspace count.
    case insertRich(name: String, backspaces: Int)
    /// #842: the snippet has `{argument}` fields (required or defaulted, nested
    /// ones included): the fill-in panel asks for them. As with an expansion, the
    /// trigger key is swallowed and `backspaces` erase the keyword at match time;
    /// submit inserts at the caret (re-appending `delimiter`), cancel re-types
    /// `keyword` (as typed) and a printable `delimiter`.
    case needsArguments(name: String, backspaces: Int, delimiter: String, keyword: String)
}

/// Watches the typed-character stream (fed by the single shared autocomplete
/// CGEvent tap) and performs Alfred/Raycast-style inline snippet expansion:
/// detect a typed keyword, backspace it, and inject the resolved snippet.
///
/// This type owns NO event tap of its own — `AutocompleteEngine.handle` forwards
/// every keystroke here first. Its synthetic events carry the same
/// `syntheticEventMagic` tag the autocomplete engine filters, so neither feature
/// re-enters on the other's injected keystrokes.
@MainActor
final class SnippetExpander {
    static let shared = SnippetExpander()

    /// Must equal `AutocompleteEngine.syntheticEventMagic` so the shared tap skips
    /// the events this expander posts (backspaces / typing / arrows).
    static let syntheticEventMagic: Int64 = 0x50_52_4F_53 // 'PROS'

    private static let kDelete: Int64 = 51
    private static let kLeftArrow: CGKeyCode = 123
    private static let caretMoveKeyCodes: Set<Int64> = [
        36, 76,             // return, keypad-enter
        48,                 // tab
        123, 124, 125, 126, // arrows
        115, 116, 119, 121, // home, page-up, end, page-down
    ]

    /// Printable characters typed since the last caret-moving key (its own rules,
    /// independent of the autocomplete shadow which is tuned for stale-AX).
    private(set) var buffer = ""
    /// #842: a fill-in panel is open. Keys typed into it reach this tap too: they
    /// must neither expand nor ask again, and they leave nothing in the buffer.
    private(set) var prompting = false
    private(set) var cachedKeywords: [(trigger: String, id: String)] = []
    private var cachedToken: Int = -1

    // e2e tracing — gated on PROSPER_E2E, no-op otherwise. The expansion suite runs
    // the app out-of-process; this is its only window into the trigger pipeline.
    private static let e2eTrace = ProcessInfo.processInfo.environment["PROSPER_E2E"] == "1"
    private static func e2elog(_ msg: @autoclosure () -> String) {
        if e2eTrace { FileHandle.standardError.write(Data("[e2e-snippet] \(msg())\n".utf8)) }
    }

    init() {}

    // MARK: - Fill-in seams (#842)

    // Tests swap these: no real panel, focus change, key event or secure-input read.
    var prompt: (_ title: String, _ fields: [ArgumentSpec],
                 _ done: @escaping @MainActor ([String: String]?) -> Void) -> Void = { title, fields, done in
        // Next tick: the keyword's backspaces, posted from the tap, reach the target first.
        DispatchQueue.main.async { SnippetFillInPanel.shared.present(title: title, fields: fields, done: done) }
    }
    /// Brings the open fill-in panel forward (a second argument snippet asked while it is open).
    var reveal: () -> Void = { SnippetFillInPanel.shared.reveal() }
    /// Says the fill-in's insert or keyword re-type was not sent (secure input came on while
    /// the panel asked, or the target app was not frontmost once focus returned).
    var alert: () -> Void = { NSSound.beep() }
    nonisolated private static let log = Logger(subsystem: "eu.illegible.prosper", category: "snippets")
    var activateApp: (pid_t) -> Bool = { pid in
        NSRunningApplication(processIdentifier: pid)?.activate(options: []) ?? false
    }
    var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var secureInputActive: () -> Bool = { SecureInput.isActive }
    /// #2554: the live placeholder context's reads, made only when a template asks (`LiveReads`). Seams so a test
    /// counts them and never reads the clipboard store or the snippet files.
    var readClipboard: () -> String? = { Pasteboard.general.string(forType: .string) }
    var readHistoryEntry: (Int) -> String? = { n in
        SnippetExpander.historyEntry(n, items: ClipboardStore.shared.items, text: { ClipboardStore.shared.text(for: $0) })
    }
    var readSnippetBodies: () -> (String) -> String? = {
        SnippetExpander.snippetLookup(SnippetStore.all(), PhoneSnippetStore.live.sets())
    }
    /// Wait between asking the target app forward and checking it came forward.
    var focusSettle: TimeInterval = 0.15
    /// Performs a decision (backspaces, typing or paste, caret). `arguments` feed a rich body.
    lazy var execute: (SnippetExpansionDecision, [String: String], String?) -> Void = { [unowned self] in
        self.perform($0, arguments: $1, bundleId: $2)
    }

    /// Inline auto-expansion is on: the Snippets extension is live (disabling it in
    /// Settings › Extensions stops expansion, not just its Lua side) and the user's own
    /// toggles allow it. A cached Bool on the registry: this runs on every keyDown.
    /// No registry (tests; the app sets one at launch) = ungated by the extension.
    static var autoExpandActive: Bool {
        (CommandRouter.registry?.snippetsLive ?? true)
            && Preferences.snippetsEnabled && Preferences.snippetsAutoExpand
    }

    // MARK: - Tap hook

    /// Called by `AutocompleteEngine.handle` for every keyDown (before its own
    /// autocomplete logic). Returns true when an expansion fired (the keyword was
    /// erased and the snippet injected).
    func handle(keyCode: Int64, typed: String, controlHeld: Bool,
                optionHeld: Bool, commandHeld: Bool, bundleId: String?) -> Bool {
        Self.e2elog("handle key=\(keyCode) typed=\"\(typed)\" ctrl=\(controlHeld) cmd=\(commandHeld)")
        guard !prompting else { buffer = ""; return false }
        // Modifier chords are never snippet text.
        if controlHeld || commandHeld {
            return false
        }

        var didAppend = false
        if keyCode == Self.kDelete {
            buffer = String(buffer.dropLast())
        } else if Self.caretMoveKeyCodes.contains(keyCode) {
            buffer = ""
            return false
        } else if !typed.isEmpty,
                  typed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            buffer += typed
            if buffer.count > 64 { buffer = String(buffer.suffix(64)) }
            didAppend = true
        }

        if didAppend { Self.e2elog("buffer=\"\(buffer.suffix(16))\" key=\(keyCode) bundle=\(bundleId ?? "nil")") }

        // Only a freshly-typed character can complete a keyword.
        guard didAppend else { return false }

        // Gating — independent of autocomplete's per-app denylist.
        guard Self.autoExpandActive else {
            Self.e2elog("bail: snippets disabled (ext=\(CommandRouter.registry?.snippetsLive ?? true) enabled=\(Preferences.snippetsEnabled) auto=\(Preferences.snippetsAutoExpand))")
            return false
        }
        if let bundleId, Preferences.snippetsIgnoredBundleIds.contains(bundleId) {
            Self.e2elog("bail: bundle ignored \(bundleId)"); return false
        }
        guard !secureInputActive() else { Self.e2elog("bail: secure input"); return false }

        refreshKeywordsInTap()
        guard !cachedKeywords.isEmpty else { Self.e2elog("bail: no keywords cached"); return false }

        // Match first so the live context can pre-resolve any custom placeholders
        // for the specific snippet that fired (resolution touches the MainActor
        // extension registry; doing it eagerly keeps the pure planner isolation-free).
        guard let match = SnippetMatcher.match(buffer: buffer, keywords: cachedKeywords,
                                               wordBoundaryMode: Preferences.snippetsExpandOnWordBoundary),
              let hit = PhoneSnippetStore.lookup(match.id) else {
            Self.e2elog("no match for buffer=\"\(buffer.suffix(16))\" (\(cachedKeywords.count) keywords)")
            return false
        }
        Self.e2elog("match id=\(match.id) kwLen=\(match.keywordLength) delim=\(match.consumedDelimiter)")

        let context = context(for: hit)
        let decision = Self.plan(
            buffer: buffer,
            keywords: cachedKeywords,
            lookup: { PhoneSnippetStore.lookup($0) },
            context: context,
            wordBoundaryMode: Preferences.snippetsExpandOnWordBoundary
        )
        Self.e2elog("decision=\(decision)")
        return run(decision, hit: hit, context: context, bundleId: bundleId)
    }

    /// Carries out a typed keyword's decision. Returns true when the trigger key is
    /// swallowed: an expansion fired, or a fill-in erased the keyword and asks next tick.
    func run(_ decision: SnippetExpansionDecision, hit: SnippetHit, context: PlaceholderContext,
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
            fillIn(hit, fields: Self.fillInFields(hit, snippetByKeyword: context.snippetByKeyword),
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

    /// Computes what to do for the current buffer. Pure: no AppKit, no side effects
    /// (rich expansion is deferred to the executor, which needs AppKit RTF decode).
    nonisolated static func plan(buffer: String,
                                 keywords: [(trigger: String, id: String)],
                                 lookup: (String) -> SnippetHit?,
                                 context: PlaceholderContext,
                                 wordBoundaryMode: Bool) -> SnippetExpansionDecision {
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
        if fillInFields(hit, snippetByKeyword: context.snippetByKeyword).contains(where: { context.arguments[$0.name] == nil }) {
            let typed = buffer.suffix(match.keywordLength + delimiter.count).prefix(match.keywordLength)
            return .needsArguments(name: hit.name, backspaces: backspaces, delimiter: delimiter, keyword: String(typed))
        }
        return expansion(hit, context, backspaces: backspaces, delimiter: delimiter)
    }

    /// The insert for `hit` rendered against `context` (its arguments filled in).
    nonisolated static func expansion(_ hit: SnippetHit, _ context: PlaceholderContext,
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
    nonisolated static func fillInFields(_ hit: SnippetHit,
                                         snippetByKeyword: (String) -> String?) -> [ArgumentSpec] {
        guard !hit.literal else { return [] }
        let template = hit.richText ? RichSnippet.plainText(rtf: hit.text) : hit.text
        return PlaceholderEngine.arguments(in: template, snippetByKeyword: snippetByKeyword)
    }

    /// Whether inserting `hit` asks for `{argument}` values: the one formula behind the
    /// palette's fill-in row action, for Mac and phone rows alike.
    nonisolated static func asksForArguments(_ hit: SnippetHit, snippetByKeyword: (String) -> String?) -> Bool {
        !fillInFields(hit, snippetByKeyword: snippetByKeyword).isEmpty
    }

    /// What a cancelled typed fill-in puts back: the keyword as typed, then the delimiter
    /// only when printable. Return, Enter and Tab never: in a chat field they would send it.
    nonisolated static func retype(keyword: String, delimiter: String) -> String {
        let printable = !delimiter.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
        return keyword + (printable ? delimiter : "")
    }

    /// `{snippet:key}` lookup: the Mac store by keyword or name, then the phones' sets.
    nonisolated static func snippetLookup(_ snippets: [SnippetHit],
                                          _ phone: [(device: String, set: PhoneSnippetStore.DeviceSet)])
        -> (String) -> String? {
        { key in
            snippets.first { $0.keyword == key || $0.name == key }?.text ?? PhoneSnippetStore.text(forKey: key, in: phone)
        }
    }

    // MARK: - Live placeholder context

    /// The plan's context for `hit`. A Text Replacement inserts literally and plan() never reads
    /// its context, so it gets an empty one: no clipboard-history decrypt per expansion (#733).
    func context(for hit: SnippetHit) -> PlaceholderContext {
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
        if let registry = CommandRouter.registry {
            for token in PlaceholderEngine.customTokens(in: template) {
                if let value = registry.resolvePlaceholder(name: token.name, raw: token.raw) {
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

    /// #2554: the `n`th textual clipboard-history entry (0 = newest), decrypted, else its preview: element `n` of the
    /// list the context used to build in full. Decrypts that one entry only (`text`: the store's decrypting read).
    static func historyEntry(_ n: Int, items: [ClipboardItem], text: (ClipboardItem) -> String?) -> String? {
        var seen = 0   // a negative n matches no entry
        for item in items where item.kind.isTextual {
            if seen == n { return text(item) ?? item.preview }
            seen += 1
        }
        return nil
    }

    func refreshKeywordsIfNeeded() {
        TextReplacements.refreshIfStale()   // #733: a change bumps the token, so before the guard
        rebuildKeywordsIfNeeded()
    }

    /// #2514: the tap callback's form. The 30 s Text Replacements re-read is an NSSpellChecker XPC round trip, so it
    /// runs after the callback (`AutocompleteEngine.afterTap`, with the keyword rebuild a change asks for); this
    /// keystroke matches against the keywords cached so far.
    /// #2554: a token change (a snippet edit, a phone set sync, the first typed key after launch) rebuilds here from
    /// the Text Replacements read so far; the re-read that rebuild used to make in the callback is queued with it.
    func refreshKeywordsInTap() {
        let changed = cachedToken != SnippetStore.changeToken
        if changed || TextReplacements.isStale {
            AutocompleteEngine.afterTap { [weak self] in self?.rereadTextReplacements() }
        }
        if changed { rebuildKeywords() }
    }

    /// #2554: the queued re-read: a change bumps the token, and the keywords follow it here, not on the next key.
    func rereadTextReplacements() {
        TextReplacements.refresh()
        if cachedToken != SnippetStore.changeToken { rebuildKeywords() }
    }

    private func rebuildKeywordsIfNeeded() {
        guard cachedToken != SnippetStore.changeToken else { return }
        TextReplacements.refresh()   // #732: re-read with every rebuild (a change bumps the token again)
        rebuildKeywords()
    }

    /// The keyword list from the stores and the Text Replacements read so far (no re-read).
    private func rebuildKeywords() {
        cachedKeywords = SnippetStore.effectiveKeywords()
        cachedToken = SnippetStore.changeToken
    }

    // MARK: - Direct insertion (bound hotkey, sn palette: no typed keyword)

    /// Inserts a snippet by name with no buffer to backspace — used by a bound
    /// Shortcuts hotkey (`ExtensionShortcuts.fire`) rather than typed keyword
    /// auto-expansion. The frontmost app is the target.
    func insertByName(_ name: String, bundleId: String?) {
        guard let hit = SnippetStore.byName(name) else { return }
        insert(hit, context: context(for: hit), target: frontmostPID(), bundleId: bundleId)
    }

    /// The hotkey's and the `sn` palette's way in: asks for `hit`'s fields first
    /// (then inserts into `target`), else inserts at once. With a fill-in already open
    /// it brings that one forward; with no app to return to it does not ask at all.
    func insert(_ hit: SnippetHit, context: PlaceholderContext, target: pid_t?, bundleId: String?) {
        let fields = Self.fillInFields(hit, snippetByKeyword: context.snippetByKeyword)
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
    nonisolated static let fillInActionID = "snippets.fill"

    /// Asks for `fields`, then returns focus to `target` and inserts at its caret, erasing
    /// nothing (a typed keyword was erased at match time). Shared by all three paths.
    /// Cancel returns focus and types `retype` back (a typed keyword; "" from the palette
    /// or a hotkey). A target that is gone or not frontmost once focus returned gets
    /// nothing and a beep; secure input on by then gets nothing and a beep.
    /// Never asks inside a secure input field, nor while another fill-in is open. `prompting`
    /// holds until the insert or re-type is sent, so the expander never reads it back as typed keys.
    func fillIn(_ hit: SnippetHit, fields: [ArgumentSpec], context: PlaceholderContext,
                target: pid_t, delimiter: String, retype: String, bundleId: String?) {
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
        Self.log.info("snippet fill-in: \(what, privacy: .public) dropped, \(why, privacy: .public)")
        alert()
    }

    /// A phone snippet's name is its namespaced id; the panel shows the snippet's own name.
    nonisolated static func displayName(_ name: String) -> String {
        name.split(separator: "\u{1}").last.map(String.init) ?? name
    }

    private func perform(_ decision: SnippetExpansionDecision, arguments: [String: String], bundleId: String?) {
        switch decision {
        case let .insertPlain(_, backspaces, insertText, leftArrows):
            Self.e2elog("fire plain backspaces=\(backspaces) insert=\"\(insertText)\" compat=\(Preferences.usesCompatInsertion(forBundleId: bundleId))")
            sendBackspaces(backspaces)
            // A fill-in's erase carries no text: an empty paste would still clobber the clipboard.
            if !insertText.isEmpty { insert(insertText, bundleId: bundleId) }
            sendLeftArrows(leftArrows)
        case let .insertRich(name, backspaces):
            executeRich(name: name, backspaces: backspaces, bundleId: bundleId, arguments: arguments)
        case .none, .needsArguments:
            break
        }
    }

    // MARK: - Rich (RTF) execution

    private func executeRich(name: String, backspaces: Int, bundleId: String?, arguments: [String: String]) {
        guard let hit = SnippetStore.byName(name) else { return }
        // Discover/pre-resolve placeholders against the decoded plain projection
        // (tokens are brace-escaped in the RTF source itself).
        let plain = RichSnippet.plainText(rtf: hit.text)
        var context = liveContext(template: plain)
        context.arguments = arguments
        guard let resolved = RichSnippet.resolve(rtf: hit.text, context: context) else {
            return
        }
        sendBackspaces(backspaces)
        pasteRich(rtf: resolved.rtfData, plain: resolved.plain)
        sendLeftArrows(resolved.cursorOffsetFromEnd)
    }

    // MARK: - Synthetic keyboard / pasteboard

    private func insert(_ string: String, bundleId: String?) {
        if Preferences.usesCompatInsertion(forBundleId: bundleId) {
            pasteString(string)
        } else {
            typeString(string)
        }
    }

    private func sendBackspaces(_ count: Int) {
        guard count > 0 else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        let deleteKey: CGKeyCode = 51
        for _ in 0..<count {
            postKey(source: source, key: deleteKey)
        }
    }

    private func sendLeftArrows(_ count: Int) {
        guard count > 0 else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        for _ in 0..<count {
            postKey(source: source, key: Self.kLeftArrow)
        }
    }

    private func postKey(source: CGEventSource?, key: CGKeyCode) {
        if let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true) {
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
            down.post(tap: .cgSessionEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
            up.post(tap: .cgSessionEventTap)
        }
    }

    private func typeString(_ string: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let utf16 = Array(string.utf16)
        guard !utf16.isEmpty,
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return
        }
        utf16.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            keyDown.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
            keyUp.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
        }
        keyDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
        keyUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }

    private func pasteString(_ string: String) {
        let pb = Pasteboard.general
        let previous = Pasteboard.save(pb, access: Pasteboard.access())
        pb.clearContents()
        pb.setString(string, forType: .string)
        let written = pb.changeCount
        postCmdV()
        restoreClipboard(previous, ifChangeCount: written)
    }

    private func pasteRich(rtf: Data, plain: String) {
        let pb = Pasteboard.general
        let previous = Pasteboard.save(pb, access: Pasteboard.access())
        pb.clearContents()
        // Both RTF and a plain fallback, so non-rich targets still receive text.
        pb.setData(rtf, forType: .rtf)
        pb.setString(plain, forType: .string)
        let written = pb.changeCount
        postCmdV()
        restoreClipboard(previous, ifChangeCount: written)
    }

    private func postCmdV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        down?.flags = .maskCommand
        down?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        up?.flags = .maskCommand
        up?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
        down?.post(tap: .cgSessionEventTap)
        up?.post(tap: .cgSessionEventTap)
    }

    private func restoreClipboard(_ previous: Pasteboard.SavedClip, ifChangeCount written: Int) {
        guard Preferences.snippetsRestoreClipboard else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            Pasteboard.restore(previous, to: Pasteboard.general, ifChangeCount: written)
        }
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
