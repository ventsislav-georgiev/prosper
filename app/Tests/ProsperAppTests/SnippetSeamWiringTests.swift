import ProsperSnippets
import AppKit
import XCTest
@testable import ProsperApp
import ProsperCore

/// #2559: the app's side of ProsperCore's snippet seams. The store is `Preferences.defaults`
/// (the XCTest in-memory store) and snippets.json; the expander's switches read `Preferences`,
/// its library the store, the phones' sets and the Text Replacements, its keyboard the shared
/// tap's codes and after-callback queue, and `SnippetExpander()` the router's registry. No key
/// event is posted, no pasteboard, panel or app is touched, nothing is written to a file.
@MainActor
final class SnippetSeamWiringTests: SnippetsSeamsTestCase {   // #2702: the app halves of ProsperSnippets seams installed

    /// Set a `Preferences.defaults` key (the XCTest in-memory store) for the test only.
    private func setPref(_ value: Any, _ key: String) {
        let d = Preferences.defaults
        let old = d.object(forKey: key)
        d.set(value, forKey: key)
        addTeardownBlock {
            if let old { d.set(old, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }

    /// No registry for the test: the Snippets extension switch reads as on.
    private func noRegistry() {
        let previous = CommandRouter.registry
        CommandRouter.registry = nil
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
    }

    /// One saved snippet, straight in the store's UserDefaults map (no file is written).
    private func seedStore() throws {
        let entries = [SnippetStore.Entry(name: "zq2559 sig", keyword: ";zq2559", text: "Regards")]
        let json = try XCTUnwrap(String(data: try JSONEncoder().encode(entries), encoding: .utf8))
        setPref(json, "ext.\(SnippetStore.extensionID).items")
        let token = "ext.\(SnippetStore.extensionID).changeToken"
        setPref(Preferences.defaults.integer(forKey: token), token)   // a touch here is undone on teardown
    }

    /// Text Replacements read through their seams (a fake read and clock), reset on teardown.
    private final class Replacements: @unchecked Sendable {
        var clock = Date(timeIntervalSince1970: 4_000_000)
        var dict = ["zq2559a": "Phrase A"]
        var reads = 0
    }

    private func fakeReplacements() -> Replacements {
        let r = Replacements()
        let savedRead = TextReplacements.read, savedNow = TextReplacements.now
        TextReplacements.now = { r.clock }
        TextReplacements.read = { r.reads += 1; return r.dict }
        setPref(true, "snippetsTextReplacements")
        addTeardownBlock { @MainActor in
            TextReplacements.read = { [:] }
            TextReplacements.refresh()
            TextReplacements.read = savedRead
            TextReplacements.now = savedNow
        }
        return r
    }

    func testMacPreferencesReadPreferencesOnEveryRead() {
        noRegistry()
        let prefs = MacSnippetPreferences()
        setPref(true, "snippetsEnabled")
        setPref(true, "snippetsAutoExpand")
        XCTAssertTrue(prefs.autoExpandActive)
        setPref(false, "snippetsAutoExpand")
        XCTAssertFalse(prefs.autoExpandActive, "the user's auto-expand toggle")
        setPref(true, "snippetsExpandOnWordBoundary")
        XCTAssertTrue(prefs.expandOnWordBoundary)
        setPref(false, "snippetsExpandOnWordBoundary")
        XCTAssertFalse(prefs.expandOnWordBoundary)
        setPref(["com.example.skip"], "snippetsIgnoredBundleIds")
        XCTAssertTrue(prefs.ignoresApp("com.example.skip"))
        XCTAssertFalse(prefs.ignoresApp("com.example.ed"))
    }

    func testTheStoreIsPreferencesDefaultsAndSnippetsJSON() throws {
        try seedStore()
        XCTAssertEqual(SnippetStore.all().map(\.name), ["zq2559 sig"], "the store reads Preferences.defaults")
        SnippetStore.touch()
        XCTAssertEqual(SnippetStore.changeToken,
                       Preferences.defaults.integer(forKey: "ext.\(SnippetStore.extensionID).changeToken"))
        XCTAssertTrue(SnippetStore.fileURL.path.hasSuffix("/.config/prosper/snippets.json"))
    }

    func testMacLibraryReadsTheStoreAndTheTextReplacements() throws {
        try seedStore()
        let r = fakeReplacements()
        let lib = MacSnippetLibrary()
        TextReplacements.refresh()
        let before = lib.changeToken
        XCTAssertEqual(before, SnippetStore.changeToken)
        SnippetStore.touch()
        XCTAssertEqual(lib.changeToken, before &+ 1, "the store's token, read live")

        let keywords = lib.keywords()
        XCTAssertTrue(keywords.contains { $0.trigger == ";zq2559" && $0.id == "zq2559 sig" }, "the store's keyword")
        XCTAssertTrue(keywords.contains { $0.trigger == "zq2559a" && $0.id == TextReplacements.id("zq2559a") },
                      "the Text Replacements' shortcut")
        XCTAssertEqual(lib.snippet(id: "zq2559 sig")?.text, "Regards")
        XCTAssertEqual(lib.snippet(id: TextReplacements.id("zq2559a"))?.text, "Phrase A")
        XCTAssertEqual(lib.snippet(named: "zq2559 sig")?.text, "Regards")
        XCTAssertTrue(lib.snippet(named: TextReplacements.id("zq2559a")) == nil, "by name: the store's own only")

        XCTAssertFalse(lib.sourcesStale)
        r.clock += TextReplacements.staleAfter
        XCTAssertTrue(lib.sourcesStale, "the Text Replacements' own throttle")
        r.dict["zq2559b"] = "Phrase B"
        r.reads = 0
        lib.rereadSources()
        XCTAssertEqual(r.reads, 1)
        XCTAssertFalse(lib.sourcesStale)
        XCTAssertEqual(lib.snippet(id: TextReplacements.id("zq2559b"))?.text, "Phrase B")
    }

    func testMacKeyboardCodesRichTextAndAfterKey() throws {
        let kb = MacSnippetKeyboard()
        XCTAssertEqual(kb.backspaceKeyCode, 51)
        XCTAssertEqual(kb.caretMoveKeyCodes, [36, 76, 48, 123, 124, 125, 126, 115, 116, 119, 121])
        let attributed = NSAttributedString(string: "Dear {argument name=\"who\"},")
        let data = try XCTUnwrap(attributed.rtf(from: NSRange(location: 0, length: attributed.length),
                                                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]))
        let rtf = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(kb.plainText(rich: rtf), "Dear {argument name=\"who\"},", "RichSnippet's plain projection")

        final class Box: @unchecked Sendable {
            var queued: [@MainActor @Sendable () -> Void] = []
            var ran = 0
        }
        let box = Box()
        let saved = AutocompleteEngine.afterTap
        AutocompleteEngine.afterTap = { box.queued.append($0) }
        defer { AutocompleteEngine.afterTap = saved }
        kb.afterKey { box.ran += 1 }
        XCTAssertEqual(box.queued.count, 1, "the work goes on the tap's after-callback queue")
        XCTAssertEqual(box.ran, 0)
        box.queued.first?()
        XCTAssertEqual(box.ran, 1)
    }

    func testMacExpanderReadsTheRouterRegistryAndTheStoreBodies() throws {
        noRegistry()
        let e = SnippetExpander()
        XCTAssertTrue(e.extensionHost() == nil, "no registry: no host")
        let reg = try gateFixture([(CommandRouter.calcID, [])]).registry()
        CommandRouter.registry = reg
        XCTAssertTrue(e.extensionHost() === reg, "the registry set now, read at the call")

        try seedStore()
        let bodies = e.readSnippetBodies()
        XCTAssertEqual(bodies(";zq2559"), "Regards", "a {snippet:key} embed reads the store by keyword")
        XCTAssertEqual(bodies("zq2559 sig"), "Regards", "or by name")
    }

    /// #2563: the core default fails closed, so the Mac init must wire the real secure-input read, read at every
    /// call (swapped through its seam here: Secure Event Input is never engaged).
    func testMacExpanderReadsTheSecureInputSeamAtEveryCall() {
        let saved = SnippetExpander.secureInputRead
        defer { SnippetExpander.secureInputRead = saved }
        var on = true
        SnippetExpander.secureInputRead = { on }
        let e = SnippetExpander()
        XCTAssertTrue(e.secureInputActive(), "on: the Mac read says secure input")
        on = false
        XCTAssertFalse(e.secureInputActive(), "off: the same expander follows the read")
        SnippetExpander.secureInputRead = { true }
        XCTAssertTrue(e.secureInputActive(), "a swapped source is read at the call, not captured at init")
    }

    /// #2563: the Mac's e2e "snippets disabled" line names the extension switch and the user's two toggles.
    func testMacBailDetailNamesTheSwitchAndTheToggles() throws {
        noRegistry()
        let e = SnippetExpander()
        setPref(true, "snippetsEnabled")
        setPref(false, "snippetsAutoExpand")
        XCTAssertEqual(e.disabledBailLine(), "bail: snippets disabled (ext=true enabled=true auto=false)")
        setPref(false, "snippetsEnabled")
        setPref(true, "snippetsAutoExpand")
        XCTAssertEqual(e.disabledBailLine(), "bail: snippets disabled (ext=true enabled=false auto=true)")
        CommandRouter.registry = try gateFixture([(CommandRouter.calcID, [])]).registry()   // no Snippets extension
        XCTAssertEqual(e.disabledBailLine(), "bail: snippets disabled (ext=false enabled=false auto=true)",
                       "the registry read at the call")
    }

    /// #2563: the seam's own default is the real Secure Event Input read. No unit test can engage Secure Event
    /// Input, so the source line is pinned: a constant there would let snippets expand inside password fields.
    func testTheMacSecureInputSeamDefaultsToTheRealRead() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperSnippets/SnippetServices.swift")
        let text = try String(contentsOf: src, encoding: .utf8)
        XCTAssertTrue(text.contains("static var secureInputRead: () -> Bool = { SecureInput.isActive }"),
                      "the Mac secure-input seam must default to SecureInput.isActive")
    }
}
