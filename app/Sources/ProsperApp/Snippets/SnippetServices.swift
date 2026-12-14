import AppKit
import CoreGraphics
import ProsperCore
import os

// The Mac side of ProsperCore's snippet seams (#2559): the store on `Preferences.defaults` and
// ~/.config/prosper/snippets.json, the merged keyword list (phone sets, Text Replacements), the
// expander's switches, library and keyboard (the shared CGEvent tap's key codes, posted key events,
// the pasteboard, rich RTF), and the Mac expander itself. The core never reads any of them itself.

// MARK: - The Mac store

extension SnippetStore {
    /// UserDefaults backing the runtime maps + mirror. Normally `.standard`; under
    /// e2e (PROSPER_HOME set) a throwaway suite, wiped at launch so `bootstrap()`
    /// re-imports the seeded `snippets.json` instead of merging the real mirror.
    nonisolated(unsafe) private static let liveDefaults: UserDefaults = {
        let suiteName = "com.prosper.snippets.e2e"
        if E2EConfig.isolated, let suite = UserDefaults(suiteName: suiteName) {
            suite.removePersistentDomain(forName: suiteName)
            return suite
        }
        return Preferences.defaults
    }()

    /// The app's store: `liveDefaults`, and the human-editable file `~/.config/prosper/snippets.json`.
    static let live = SnippetStore(
        defaults: liveDefaults,
        fileURL: E2EConfig.home.appendingPathComponent(".config/prosper/snippets.json", isDirectory: false))

    // The calls the app makes, on `live`.
    static var changeToken: Int { live.token }
    static var fileURL: URL { live.url }
    static func all() -> [SnippetHit] { live.all() }
    static func allCollections() -> [SnippetCollection] { live.allCollections() }
    static func byName(_ name: String) -> SnippetHit? { live.byName(name) }
    static func save(_ hit: SnippetHit) { live.save(hit) }
    static func replaceCollections(_ items: [SnippetCollection]) { live.replaceCollections(items) }
    static func remove(name: String) { live.remove(name: name) }
    static func exportJSON() -> String { live.exportJSON() }
    @discardableResult
    static func importJSON(_ json: String) -> ImportResult { live.importJSON(json) }
    static func bootstrap() { live.bootstrap() }
    static func touch() { live.touch() }

    /// Effective triggers for every snippet that has a keyword AND opts into
    /// auto-expansion, paired with the snippet name. Feeds `SnippetMatcher`.
    /// #731: then the phones' read-only keywords (PhoneSnippetStore.triggers): the Mac's own wins.
    /// #732: then the macOS Text Replacements, behind both.
    static func effectiveKeywords() -> [(trigger: String, id: String)] {
        effectiveKeywords(all(), collections: live.collectionAffixes(), phone: PhoneSnippetStore.live.sets(),
                          replacements: TextReplacements.items())
    }

    static func effectiveKeywords(_ hits: [SnippetHit], collections: [String: (prefix: String, suffix: String)],
                                  phone: [(device: String, set: PhoneSnippetStore.DeviceSet)],
                                  replacements: [String: String] = [:]) -> [(trigger: String, id: String)] {
        let keyed = hits.filter { !$0.keyword.isEmpty }.map {
            (hit: $0, trigger: effectiveTrigger(keyword: $0.keyword, collection: $0.collection, collections: collections))
        }
        let mac = keyed.compactMap { k -> (trigger: String, id: String)? in
            k.hit.autoExpand && !k.trigger.isEmpty ? (k.trigger, k.hit.name) : nil
        }
        return PhoneSnippetStore.triggers(mac: mac, macKeywords: Set(keyed.map(\.trigger)), sets: phone,
                                          replacements: replacements)
    }
}

// MARK: - The expander's seams

/// The snippet switches, straight from `Preferences` and the registry on every read.
struct MacSnippetPreferences: SnippetPreferences {
    var autoExpandActive: Bool { SnippetExpander.autoExpandActive }
    var expandOnWordBoundary: Bool { Preferences.snippetsExpandOnWordBoundary }
    func ignoresApp(_ bundleId: String) -> Bool { Preferences.snippetsIgnoredBundleIds.contains(bundleId) }
}

/// The Mac's keywords: the store's, then the phones' sets, then the Text Replacements (`SnippetStore.effectiveKeywords`).
struct MacSnippetLibrary: SnippetLibrary {
    var changeToken: Int { SnippetStore.changeToken }
    func keywords() -> [(trigger: String, id: String)] { SnippetStore.effectiveKeywords() }
    func snippet(id: String) -> SnippetHit? { PhoneSnippetStore.lookup(id) }
    func snippet(named name: String) -> SnippetHit? { SnippetStore.byName(name) }
    var sourcesStale: Bool { TextReplacements.isStale }
    func rereadSources() { TextReplacements.refresh() }
}

/// The shared tap's key codes, and the expansion posted as tagged key events or pasted (compat apps, rich bodies).
struct MacSnippetKeyboard: SnippetKeyboard {
    private static let kDelete: Int64 = 51
    private static let kLeftArrow: CGKeyCode = 123
    private static let caretMoveKeyCodes: Set<Int64> = [
        36, 76,             // return, keypad-enter
        48,                 // tab
        123, 124, 125, 126, // arrows
        115, 116, 119, 121, // home, page-up, end, page-down
    ]

    var backspaceKeyCode: Int64 { Self.kDelete }
    var caretMoveKeyCodes: Set<Int64> { Self.caretMoveKeyCodes }

    func afterKey(_ work: @escaping @MainActor @Sendable () -> Void) {
        AutocompleteEngine.afterTap(work)
    }

    func insertPlain(backspaces: Int, text insertText: String, leftArrows: Int, bundleId: String?) {
        SnippetExpander.e2elog("fire plain backspaces=\(backspaces) insert=\"\(insertText)\" compat=\(Preferences.usesCompatInsertion(forBundleId: bundleId))")
        sendBackspaces(backspaces)
        // A fill-in's erase carries no text: an empty paste would still clobber the clipboard.
        if !insertText.isEmpty { insert(insertText, bundleId: bundleId) }
        sendLeftArrows(leftArrows)
    }

    // MARK: - Rich (RTF) execution

    func insertRich(body: String, context: PlaceholderContext, backspaces: Int) {
        guard let resolved = RichSnippet.resolve(rtf: body, context: context) else {
            return
        }
        sendBackspaces(backspaces)
        pasteRich(rtf: resolved.rtfData, plain: resolved.plain)
        sendLeftArrows(resolved.cursorOffsetFromEnd)
    }

    nonisolated func plainText(rich body: String) -> String {
        RichSnippet.plainText(rtf: body)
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
            down.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticEventMagic)
            down.post(tap: .cgSessionEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) {
            up.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticEventMagic)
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
        keyDown.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticEventMagic)
        keyUp.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticEventMagic)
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
        down?.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticEventMagic)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        up?.flags = .maskCommand
        up?.setIntegerValueField(.eventSourceUserData, value: SnippetExpander.syntheticEventMagic)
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

// MARK: - The Mac expander

@MainActor
extension SnippetExpander {
    static let shared = SnippetExpander()

    /// Must equal `AutocompleteEngine.syntheticEventMagic` so the shared tap skips
    /// the events this expander posts (backspaces / typing / arrows).
    nonisolated static let syntheticEventMagic: Int64 = 0x50_52_4F_53 // 'PROS'

    nonisolated private static let log = Logger(subsystem: "eu.illegible.prosper", category: "snippets")

    /// #2563: the Mac's secure-input read, behind a seam so a test proves the convenience init wires it (and not a
    /// constant) without engaging Secure Event Input. Read at every call.
    static var secureInputRead: () -> Bool = { SecureInput.isActive }

    /// The Mac expander: its switches, keywords and keyboard, the fill-in panel, focus by pid, secure input, and
    /// the live reads (the pasteboard, the clipboard history, the snippet bodies). A test swaps the closures.
    convenience init() {
        self.init(preferences: MacSnippetPreferences(), library: MacSnippetLibrary(), keyboard: MacSnippetKeyboard())
        prompt = { title, fields, done in
            // Next tick: the keyword's backspaces, posted from the tap, reach the target first.
            DispatchQueue.main.async { SnippetFillInPanel.shared.present(title: title, fields: fields, done: done) }
        }
        reveal = { SnippetFillInPanel.shared.reveal() }
        alert = { NSSound.beep() }
        report = { Self.log.info("\($0, privacy: .public)") }
        activateApp = { pid in
            NSRunningApplication(processIdentifier: pid)?.activate(options: []) ?? false
        }
        frontmostPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        secureInputActive = { SnippetExpander.secureInputRead() }
        bailDetail = {
            "(ext=\(CommandRouter.registry?.snippetsLive ?? true) enabled=\(Preferences.snippetsEnabled) auto=\(Preferences.snippetsAutoExpand))"
        }
        readClipboard = { Pasteboard.general.string(forType: .string) }
        readHistoryEntry = { n in
            SnippetExpander.historyEntry(n, items: ClipboardStore.shared.items, text: { ClipboardStore.shared.text(for: $0) })
        }
        readSnippetBodies = {
            SnippetExpander.snippetLookup(SnippetStore.all(), PhoneSnippetStore.live.sets())
        }
        extensionHost = CommandRouter.extensionHost
    }

    /// Inline auto-expansion is on: the Snippets extension is live (disabling it in
    /// Settings › Extensions stops expansion, not just its Lua side) and the user's own
    /// toggles allow it. A cached Bool on the registry: this runs on every keyDown.
    /// No registry (tests; the app sets one at launch) = ungated by the extension.
    static var autoExpandActive: Bool {
        (CommandRouter.registry?.snippetsLive ?? true)
            && Preferences.snippetsEnabled && Preferences.snippetsAutoExpand
    }

    // The core's planning with the Mac's rich bodies (RTF) read through `RichSnippet.plainText`.

    nonisolated static func plan(buffer: String, keywords: [(trigger: String, id: String)],
                                 lookup: (String) -> SnippetHit?, context: PlaceholderContext,
                                 wordBoundaryMode: Bool) -> SnippetExpansionDecision {
        plan(buffer: buffer, keywords: keywords, lookup: lookup, context: context, wordBoundaryMode: wordBoundaryMode,
             richPlainText: RichSnippet.plainText(rtf:))
    }

    nonisolated static func fillInFields(_ hit: SnippetHit, snippetByKeyword: (String) -> String?) -> [ArgumentSpec] {
        fillInFields(hit, snippetByKeyword: snippetByKeyword, richPlainText: RichSnippet.plainText(rtf:))
    }

    nonisolated static func asksForArguments(_ hit: SnippetHit, snippetByKeyword: (String) -> String?) -> Bool {
        asksForArguments(hit, snippetByKeyword: snippetByKeyword, richPlainText: RichSnippet.plainText(rtf:))
    }

    /// `{snippet:key}` lookup: the Mac store by keyword or name, then the phones' sets.
    nonisolated static func snippetLookup(_ snippets: [SnippetHit],
                                          _ phone: [(device: String, set: PhoneSnippetStore.DeviceSet)])
        -> (String) -> String? {
        { key in
            snippets.first { $0.keyword == key || $0.name == key }?.text ?? PhoneSnippetStore.text(forKey: key, in: phone)
        }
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
}
