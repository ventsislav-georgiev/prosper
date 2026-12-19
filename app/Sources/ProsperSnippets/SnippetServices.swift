import ProsperClipboard
import AppKit
import CoreGraphics
@_spi(ProsperApp) import ProsperCore
import ProsperEngineKernel
import ProsperShortcuts
import os

/// #2702: this module's name for ProsperClipboard's board. ApplicationServices (through AppKit) declares a `Pasteboard`
/// too; a module-local name wins, as ClipboardSeams.swift does for ProsperApp.
typealias Pasteboard = ProsperClipboard.Pasteboard

// The Mac side of ProsperCore's snippet seams (#2559): the store on `Preferences.defaults` and
// ~/.config/prosper/snippets.json, the keyword merge's Mac sources (phone sets, Text Replacements), the
// expander's switches, library and keyboard (the shared CGEvent tap's key codes, posted key events,
// the pasteboard, rich RTF), and the Mac expander itself. The core never reads any of them itself.
// #2702: moved to ProsperSnippets. The store reads `AppDefaults.store` (what `Preferences.defaults` returns); the app's
// preferences, registry, tap queue and fill-in panel come through `MacSnippetHost` (MacSnippetHost.swift).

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
        return AppDefaults.store
    }()

    /// The app's store: `liveDefaults`, and the human-editable file `~/.config/prosper/snippets.json`.
    package static let live = SnippetStore(
        defaults: liveDefaults,
        fileURL: E2EConfig.home.appendingPathComponent(".config/prosper/snippets.json", isDirectory: false))

    // The calls the app makes, on `live`.
    package static var changeToken: Int { live.token }
    package static var fileURL: URL { live.url }
    package static func all() -> [SnippetHit] { live.all() }
    package static func allCollections() -> [SnippetCollection] { live.allCollections() }
    package static func byName(_ name: String) -> SnippetHit? { live.byName(name) }
    package static func save(_ hit: SnippetHit) { live.save(hit) }
    package static func replaceCollections(_ items: [SnippetCollection]) { live.replaceCollections(items) }
    package static func remove(name: String) { live.remove(name: name) }
    package static func exportJSON() -> String { live.exportJSON() }
    @discardableResult
    package static func importJSON(_ json: String) -> ImportResult { live.importJSON(json) }
    package static func bootstrap() { live.bootstrap() }
    package static func touch() { live.touch() }

    /// The Mac's merged keywords (`SnippetKeywords.effectiveKeywords`, ProsperCore, #2576): the store's, then the
    /// phones' sets, then the macOS Text Replacements.
    package static func effectiveKeywords() -> [(trigger: String, id: String)] {
        effectiveKeywords(all(), collections: live.collectionAffixes(), phone: PhoneSnippetStore.live.sets(),
                          replacements: TextReplacements.items())
    }

    /// The phones' sets converted to the core's value (`PhoneSnippetStore.keywordSets`), then the core merge.
    package static func effectiveKeywords(_ hits: [SnippetHit], collections: [String: (prefix: String, suffix: String)],
                                  phone: [(device: String, set: PhoneSnippetStore.DeviceSet)],
                                  replacements: [String: String] = [:]) -> [(trigger: String, id: String)] {
        SnippetKeywords.effectiveKeywords(hits, collections: collections, phone: PhoneSnippetStore.keywordSets(phone),
                                          replacements: replacements)
    }
}

// MARK: - The expander's seams

/// The snippet switches, straight from `Preferences` and the registry on every read.
/// #2702: `Preferences` through `MacSnippetHost`, read at every call.
package struct MacSnippetPreferences: SnippetPreferences {
    package init() {}
    package var autoExpandActive: Bool { SnippetExpander.autoExpandActive }
    package var expandOnWordBoundary: Bool { MacSnippetHost.expandOnWordBoundary() }
    package func ignoresApp(_ bundleId: String) -> Bool { MacSnippetHost.ignoredBundleIds().contains(bundleId) }
}

/// The Mac's keywords: the store's, then the phones' sets, then the Text Replacements (`SnippetStore.effectiveKeywords`).
package struct MacSnippetLibrary: SnippetLibrary {
    package init() {}
    package var changeToken: Int { SnippetStore.changeToken }
    package func keywords() -> [(trigger: String, id: String)] { SnippetStore.effectiveKeywords() }
    package func snippet(id: String) -> SnippetHit? { PhoneSnippetStore.lookup(id) }
    package func snippet(named name: String) -> SnippetHit? { SnippetStore.byName(name) }
    package var sourcesStale: Bool { TextReplacements.isStale }
    package func rereadSources() { TextReplacements.refresh() }
}

/// The shared tap's key codes, and the expansion posted as tagged key events or pasted (compat apps, rich bodies).
package struct MacSnippetKeyboard: SnippetKeyboard {
    package init() {}
    private static let kDelete: Int64 = 51
    private static let kLeftArrow: CGKeyCode = 123
    private static let caretMoveKeyCodes: Set<Int64> = [
        36, 76,             // return, keypad-enter
        48,                 // tab
        123, 124, 125, 126, // arrows
        115, 116, 119, 121, // home, page-up, end, page-down
    ]

    package var backspaceKeyCode: Int64 { Self.kDelete }
    package var caretMoveKeyCodes: Set<Int64> { Self.caretMoveKeyCodes }

    package func afterKey(_ work: @escaping @MainActor @Sendable () -> Void) {
        MacSnippetHost.afterTap(work)
    }

    package func insertPlain(backspaces: Int, text insertText: String, leftArrows: Int, bundleId: String?) {
        SnippetExpander.e2elog("fire plain backspaces=\(backspaces) insert=\"\(insertText)\" compat=\(MacSnippetHost.compatInsertion(bundleId))")
        sendBackspaces(backspaces)
        // A fill-in's erase carries no text: an empty paste would still clobber the clipboard.
        if !insertText.isEmpty { insert(insertText, bundleId: bundleId) }
        sendLeftArrows(leftArrows)
    }

    // MARK: - Rich (RTF) execution

    package func insertRich(body: String, context: PlaceholderContext, backspaces: Int) {
        guard let resolved = RichSnippet.resolve(rtf: body, context: context) else {
            return
        }
        sendBackspaces(backspaces)
        pasteRich(rtf: resolved.rtfData, plain: resolved.plain)
        sendLeftArrows(resolved.cursorOffsetFromEnd)
    }

    package nonisolated func plainText(rich body: String) -> String {
        RichSnippet.plainText(rtf: body)
    }

    // MARK: - Synthetic keyboard / pasteboard

    private func insert(_ string: String, bundleId: String?) {
        if MacSnippetHost.compatInsertion(bundleId) {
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
        guard MacSnippetHost.restoreClipboard() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            Pasteboard.restore(previous, to: Pasteboard.general, ifChangeCount: written)
        }
    }
}

// MARK: - The Mac expander

@MainActor
extension SnippetExpander {
    package static let shared = SnippetExpander()

    /// Must equal `AutocompleteEngine.syntheticEventMagic` so the shared tap skips
    /// the events this expander posts (backspaces / typing / arrows).
    package nonisolated static let syntheticEventMagic: Int64 = 0x50_52_4F_53 // 'PROS'

    /// #2702: the host's logger (Prosper's: the bundle subsystem, as before), the engine folders' rule (EngineHostTests).
    nonisolated private static let log = EngineHost.current.log.logger(category: "snippets")

    /// #2563: the Mac's secure-input read, behind a seam so a test proves the convenience init wires it (and not a
    /// constant) without engaging Secure Event Input. Read at every call.
    package static var secureInputRead: () -> Bool = { SecureInput.isActive }

    /// The Mac expander: its switches, keywords and keyboard, the fill-in panel, focus by pid, secure input, and
    /// the live reads (the pasteboard, the clipboard history, the snippet bodies). A test swaps the closures.
    package convenience init() {
        self.init(preferences: MacSnippetPreferences(), library: MacSnippetLibrary(), keyboard: MacSnippetKeyboard())
        prompt = { title, fields, done in
            // Next tick: the keyword's backspaces, posted from the tap, reach the target first.
            DispatchQueue.main.async { MacSnippetHost.presentFillIn(title, fields, done) }
        }
        reveal = { MacSnippetHost.revealFillIn() }
        alert = { NSSound.beep() }
        report = { Self.log.info("\($0, privacy: .public)") }
        activateApp = { pid in
            NSRunningApplication(processIdentifier: pid)?.activate(options: []) ?? false
        }
        frontmostPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        secureInputActive = { SnippetExpander.secureInputRead() }
        bailDetail = {
            "(ext=\(MacSnippetHost.extensionLive() ?? true) enabled=\(MacSnippetHost.enabled()) auto=\(MacSnippetHost.autoExpand()))"
        }
        readClipboard = { Pasteboard.general.string(forType: .string) }
        readHistoryEntry = { n in
            SnippetExpander.historyEntry(n, items: ClipboardStore.shared.items, text: { ClipboardStore.shared.text(for: $0) })
        }
        readSnippetBodies = {
            SnippetExpander.snippetLookup(SnippetStore.all(), PhoneSnippetStore.live.sets())
        }
        extensionHost = { MacSnippetHost.extensionHost() }
    }

    /// Inline auto-expansion is on: the Snippets extension is live (disabling it in
    /// Settings › Extensions stops expansion, not just its Lua side) and the user's own
    /// toggles allow it. A cached Bool on the registry: this runs on every keyDown.
    /// No registry (tests; the app sets one at launch) = ungated by the extension.
    /// #2702: the registry and `Preferences` through `MacSnippetHost`, read at every call.
    package static var autoExpandActive: Bool {
        (MacSnippetHost.extensionLive() ?? true)
            && MacSnippetHost.enabled() && MacSnippetHost.autoExpand()
    }

    // The core's planning with the Mac's rich bodies (RTF) read through `RichSnippet.plainText`.

    package nonisolated static func plan(buffer: String, keywords: [(trigger: String, id: String)],
                                 lookup: (String) -> SnippetHit?, context: PlaceholderContext,
                                 wordBoundaryMode: Bool) -> SnippetExpansionDecision {
        plan(buffer: buffer, keywords: keywords, lookup: lookup, context: context, wordBoundaryMode: wordBoundaryMode,
             richPlainText: RichSnippet.plainText(rtf:))
    }

    package nonisolated static func fillInFields(_ hit: SnippetHit, snippetByKeyword: (String) -> String?) -> [ArgumentSpec] {
        fillInFields(hit, snippetByKeyword: snippetByKeyword, richPlainText: RichSnippet.plainText(rtf:))
    }

    package nonisolated static func asksForArguments(_ hit: SnippetHit, snippetByKeyword: (String) -> String?) -> Bool {
        asksForArguments(hit, snippetByKeyword: snippetByKeyword, richPlainText: RichSnippet.plainText(rtf:))
    }

    /// `{snippet:key}` lookup: the Mac store by keyword or name, then the phones' sets.
    package nonisolated static func snippetLookup(_ snippets: [SnippetHit],
                                          _ phone: [(device: String, set: PhoneSnippetStore.DeviceSet)])
        -> (String) -> String? {
        { key in
            snippets.first { $0.keyword == key || $0.name == key }?.text ?? PhoneSnippetStore.text(forKey: key, in: phone)
        }
    }

    /// #2554: the `n`th textual clipboard-history entry (0 = newest), decrypted, else its preview: element `n` of the
    /// list the context used to build in full. Decrypts that one entry only (`text`: the store's decrypting read).
    package static func historyEntry(_ n: Int, items: [ClipboardItem], text: (ClipboardItem) -> String?) -> String? {
        var seen = 0   // a negative n matches no entry
        for item in items where item.kind.isTextual {
            if seen == n { return text(item) ?? item.preview }
            seen += 1
        }
        return nil
    }
}
