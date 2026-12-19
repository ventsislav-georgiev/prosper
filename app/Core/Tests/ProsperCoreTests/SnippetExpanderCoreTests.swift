import XCTest
@_spi(ProsperApp) @testable import ProsperCore

/// The snippet switches, scripted.
@MainActor
private final class FakeSnippetPrefs: SnippetPreferences {
    var autoExpandActive = true
    var expandOnWordBoundary = false
    var ignored: Set<String> = []
    func ignoresApp(_ bundleId: String) -> Bool { ignored.contains(bundleId) }
}

/// A scripted keyword library that counts what the expander asks.
@MainActor
private final class FakeSnippetLibrary: SnippetLibrary {
    var changeToken = 0
    var triggers: [(trigger: String, id: String)] = []
    var hits: [String: SnippetHit] = [:]
    var sourcesStale = false
    private(set) var keywordReads = 0
    private(set) var rereads = 0
    private(set) var named: [String] = []

    func keywords() -> [(trigger: String, id: String)] { keywordReads += 1; return triggers }
    func snippet(id: String) -> SnippetHit? { hits[id] }
    func snippet(named name: String) -> SnippetHit? { named.append(name); return hits[name] }
    func rereadSources() { rereads += 1 }
}

/// A keyboard that records what it is asked to inject; its key codes are none a real keyboard sends.
@MainActor
private final class FakeSnippetKeyboard: SnippetKeyboard {
    let backspaceKeyCode: Int64 = 900
    let caretMoveKeyCodes: Set<Int64> = [901]
    private(set) var queued: [@MainActor @Sendable () -> Void] = []
    private(set) var plain: [String] = []
    private(set) var rich: [(body: String, arguments: [String: String], backspaces: Int)] = []

    func afterKey(_ work: @escaping @MainActor @Sendable () -> Void) { queued.append(work) }
    func insertPlain(backspaces: Int, text: String, leftArrows: Int, bundleId: String?) {
        plain.append("\(backspaces)|\(text)|\(leftArrows)|\(bundleId ?? "-")")
    }
    func insertRich(body: String, context: PlaceholderContext, backspaces: Int) {
        rich.append((body, context.arguments, backspaces))
    }
    /// "rtf:<name>" stands for a rich body whose plain text asks for argument <name>; the body itself has no token.
    nonisolated func plainText(rich body: String) -> String {
        body.hasPrefix("rtf:") ? "Dear {argument name=\"\(body.dropFirst(4))\"}" : body
    }
}

/// An extension host that answers one placeholder.
@MainActor
private final class FakePlaceholderHost: CommandExtensionHost {
    private(set) var asked: [String] = []
    func extensionIsLive(_ extensionID: String) -> Bool { true }
    func invokeSync(commandID: String, query: String) -> String? { nil }
    func invokeAsync(commandID: String, query: String) async -> String? { nil }
    func resolvePlaceholder(name: String, raw: String) -> String? {
        asked.append(raw)
        return name == "weather" ? "sunny" : nil
    }
}

/// #2559: ProsperCore's expander reads the platform only through its seams: the switches
/// (`SnippetPreferences`), the keywords and snippets (`SnippetLibrary`), the key codes, after-key
/// work and injection (`SnippetKeyboard`), and the extension host. No real key event, panel or store.
@MainActor
final class SnippetExpanderCoreTests: XCTestCase {
    // Set by `expander()`, which every test calls first.
    private var prefs: FakeSnippetPrefs!
    private var library: FakeSnippetLibrary!
    private var keyboard: FakeSnippetKeyboard!

    private func expander() -> SnippetExpander {
        prefs = FakeSnippetPrefs()
        library = FakeSnippetLibrary()
        keyboard = FakeSnippetKeyboard()
        let e = SnippetExpander(preferences: prefs, library: library, keyboard: keyboard)
        e.secureInputActive = { false }   // #2563: the core default fails closed; these tests expand
        return e
    }

    /// Types `text` one character per key; true when the last key fired.
    @discardableResult
    private func type(_ e: SnippetExpander, _ text: String, bundleId: String? = nil) -> Bool {
        var fired = false
        for ch in text {
            fired = e.handle(keyCode: 0, typed: String(ch), controlHeld: false, optionHeld: false,
                             commandHeld: false, bundleId: bundleId)
        }
        return fired
    }

    /// Runs the main loop until `done` or 0.3 s, so a fill-in's post-focus insert (settle 0) lands.
    private func settle(until done: () -> Bool) {
        let end = Date().addingTimeInterval(0.3)
        while Date() < end, !done() { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testATypedKeywordIsErasedAndInsertedThroughTheKeyboard() {
        let e = expander()
        library.triggers = [(";hi", "greet")]
        library.hits["greet"] = SnippetHit(name: "greet", keyword: ";hi", text: "Hello{cursor}!")
        XCTAssertTrue(type(e, "x;hi", bundleId: "com.example.ed"))
        // ";hi" is 3 keys, the last swallowed: 2 erased; the caret goes back before "!".
        XCTAssertEqual(keyboard.plain, ["2|Hello!|1|com.example.ed"])
        XCTAssertEqual(library.keywordReads, 1, "the first typed key built the keywords from the library")
        XCTAssertEqual(e.buffer, "")
    }

    func testTheSwitchAndTheIgnoredAppComeFromThePreferences() {
        let e = expander()
        library.triggers = [(";hi", "greet")]
        library.hits["greet"] = SnippetHit(name: "greet", keyword: ";hi", text: "Hello")
        prefs.autoExpandActive = false
        XCTAssertFalse(type(e, ";hi"))
        XCTAssertEqual(library.keywordReads, 0, "switched off: the library is never asked")
        prefs.autoExpandActive = true
        prefs.ignored = ["com.example.skip"]
        XCTAssertFalse(type(e, ";hi", bundleId: "com.example.skip"))
        XCTAssertEqual(library.keywordReads, 0, "an ignored app: the library is never asked")
        XCTAssertTrue(type(e, ";hi", bundleId: "com.example.ed"))
        XCTAssertEqual(keyboard.plain, ["2|Hello|0|com.example.ed"])
    }

    func testWordBoundaryModeComesFromThePreferences() {
        var e = expander()
        library.triggers = [("sig", "S")]
        library.hits["S"] = SnippetHit(name: "S", keyword: "sig", text: "Signed")
        XCTAssertTrue(type(e, "sig"), "off: the keyword fires at once")
        XCTAssertEqual(keyboard.plain, ["2|Signed|0|-"])

        e = expander()
        prefs.expandOnWordBoundary = true
        library.triggers = [("sig", "S")]
        library.hits["S"] = SnippetHit(name: "S", keyword: "sig", text: "Signed")
        XCTAssertFalse(type(e, "sig"), "on: no fire before the delimiter")
        XCTAssertTrue(type(e, " "))
        XCTAssertEqual(keyboard.plain, ["3|Signed |0|-"])
    }

    func testTheBackspaceAndCaretKeysAreTheKeyboards() {
        let e = expander()
        library.triggers = [(";ab", "A")]
        library.hits["A"] = SnippetHit(name: "A", keyword: ";ab", text: "done")
        type(e, ";ax")
        XCTAssertFalse(e.handle(keyCode: keyboard.backspaceKeyCode, typed: "", controlHeld: false, optionHeld: false,
                                commandHeld: false, bundleId: nil))
        XCTAssertEqual(e.buffer, ";a", "the keyboard's backspace drops the last typed character")
        XCTAssertTrue(type(e, "b"))
        XCTAssertEqual(keyboard.plain, ["2|done|0|-"])

        type(e, ";a")
        XCTAssertFalse(e.handle(keyCode: 901, typed: "", controlHeld: false, optionHeld: false,
                                commandHeld: false, bundleId: nil))
        XCTAssertEqual(e.buffer, "", "a caret key restarts the buffer")
        XCTAssertFalse(type(e, "b"))
        XCTAssertEqual(keyboard.plain.count, 1)
    }

    func testAChangedTokenRebuildsAndAStaleSourceIsRereadAfterTheKey() {
        let e = expander()
        library.triggers = [(";a", "A")]
        type(e, "x")
        XCTAssertEqual(library.keywordReads, 1)
        XCTAssertEqual(keyboard.queued.count, 1, "a token change queues the source re-read after the key")
        type(e, "y")
        XCTAssertEqual(library.keywordReads, 1, "same token: no rebuild")
        XCTAssertEqual(keyboard.queued.count, 1, "nothing stale: nothing queued")
        library.sourcesStale = true
        type(e, "z")
        XCTAssertEqual(keyboard.queued.count, 2, "a stale source is queued")
        XCTAssertEqual(library.rereads, 0, "never re-read inside the key")
        keyboard.queued.last?()
        XCTAssertEqual(library.rereads, 1, "the queued work re-reads the sources")

        library.changeToken = 5
        library.triggers = [(";b", "B")]
        type(e, "q")
        XCTAssertEqual(library.keywordReads, 2)
        XCTAssertEqual(e.cachedKeywords.map(\.trigger), [";b"])

        e.refreshKeywordsIfNeeded()
        XCTAssertEqual(library.rereads, 2, "the out-of-tap refresh re-reads a stale source itself")
    }

    func testARichBodyAsksThroughItsPlainTextAndIsInsertedByTheKeyboard() {
        let e = expander()
        library.triggers = [(";r", "R")]
        library.hits["R"] = SnippetHit(name: "R", keyword: ";r", text: "rtf:who", richText: true)
        var asked: [[ArgumentSpec]] = []
        var answer: (@MainActor ([String: String]?) -> Void)?
        e.prompt = { _, fields, done in asked.append(fields); answer = done }
        e.frontmostPID = { 7 }
        e.activateApp = { _ in true }
        e.focusSettle = 0
        XCTAssertTrue(type(e, ";r"))
        XCTAssertEqual(asked.first, [ArgumentSpec(name: "who", defaultValue: nil)],
                       "the field is read from the keyboard's plain text of the body")
        XCTAssertEqual(keyboard.plain, ["1||0|-"], "the keyword is erased at match time")
        answer?(["who": "Bo"])
        settle { !keyboard.rich.isEmpty }
        XCTAssertEqual(keyboard.rich.count, 1)
        XCTAssertEqual(keyboard.rich.last?.body, "rtf:who")
        XCTAssertEqual(keyboard.rich.last?.arguments, ["who": "Bo"])
        XCTAssertEqual(keyboard.rich.last?.backspaces, 0)
        XCTAssertEqual(library.named, ["R"], "the executor reads the body by name")
    }

    func testExtensionPlaceholdersResolveThroughTheHost() {
        let e = expander()
        library.triggers = [(";w", "W")]
        library.hits["W"] = SnippetHit(name: "W", keyword: ";w", text: "It is {weather:city}")
        XCTAssertTrue(type(e, ";w"))
        XCTAssertEqual(keyboard.plain.last, "1|It is {weather:city}|0|-", "no host: the token stays")
        let host = FakePlaceholderHost()
        e.extensionHost = { host }
        XCTAssertTrue(type(e, ";w"))
        XCTAssertEqual(keyboard.plain.last, "1|It is sunny|0|-")
        XCTAssertEqual(host.asked, ["weather:city"])
    }

    func testADroppedFillInIsReportedAndAlerted() {
        let e = expander()
        var reports: [String] = [], alerts = 0
        var answer: (@MainActor ([String: String]?) -> Void)?
        e.prompt = { _, _, done in answer = done }
        e.report = { reports.append($0) }
        e.alert = { alerts += 1 }
        e.activateApp = { _ in false }
        e.insert(SnippetHit(name: "ask", text: "Hi {argument}"), context: PlaceholderContext(), target: 9, bundleId: nil)
        answer?(["argument": "x"])
        XCTAssertEqual(reports, ["snippet fill-in: insert dropped, activating the target app failed"])
        XCTAssertEqual(alerts, 1)
        XCTAssertFalse(e.prompting)
    }

    func testInsertByNameReadsTheLibraryByName() {
        let e = expander()
        library.hits["plain"] = SnippetHit(name: "plain", text: "abc")
        e.insertByName("plain", bundleId: "com.example.ed")
        XCTAssertEqual(library.named, ["plain"])
        XCTAssertEqual(keyboard.plain, ["0|abc|0|com.example.ed"])
        e.insertByName("gone", bundleId: nil)
        XCTAssertEqual(keyboard.plain.count, 1, "an unknown name inserts nothing")
    }

    /// #2563: a platform that never wires its secure-input read gets the fail-closed default: no expansion.
    func testTheSecureInputDefaultFailsClosed() {
        let library = FakeSnippetLibrary(), keyboard = FakeSnippetKeyboard()
        let unwired = SnippetExpander(preferences: FakeSnippetPrefs(), library: library, keyboard: keyboard)
        library.triggers = [(";hi", "greet")]
        library.hits["greet"] = SnippetHit(name: "greet", keyword: ";hi", text: "Hello")
        XCTAssertTrue(unwired.secureInputActive(), "the default reads as secure input on")
        XCTAssertFalse(type(unwired, "x;hi"), "the default secure input stops the expansion")
        XCTAssertTrue(keyboard.plain.isEmpty, "nothing erased or typed")
        unwired.secureInputActive = { false }
        XCTAssertTrue(type(unwired, "x;hi"), "the same expander expands once its read says off")
    }

    /// #2563: the e2e "snippets disabled" line carries the platform's detail, and is bare without one.
    func testTheDisabledBailLineCarriesThePlatformDetail() {
        let e = expander()
        XCTAssertEqual(e.disabledBailLine(), "bail: snippets disabled")
        e.bailDetail = { "(ext=true enabled=false auto=true)" }
        XCTAssertEqual(e.disabledBailLine(), "bail: snippets disabled (ext=true enabled=false auto=true)")
    }

    /// #2592 (QA q1576 n3): the e2e trace lines never carry what was typed: no typed text, no buffer, no key code of a
    /// text key; lengths, flags and non-text key codes only.
    func testTheTraceLinesCarryLengthsNotTypedText() {
        let handle = SnippetExpander.handleTraceLine(keyCode: 83, typed: "q", controlHeld: false, commandHeld: true)
        XCTAssertEqual(handle, "handle key=text typedLen=1 ctrl=false cmd=true")
        XCTAssertEqual(SnippetExpander.handleTraceLine(keyCode: 51, typed: "", controlHeld: true, commandHeld: false),
                       "handle key=51 typedLen=0 ctrl=true cmd=false", "a key that typed nothing keeps its code")

        let buffer = SnippetExpander.bufferTraceLine(buffer: ";zq9", bundleId: "com.example.editor")
        XCTAssertEqual(buffer, "bufferLen=4 bundle=com.example.editor")
        XCTAssertEqual(SnippetExpander.bufferTraceLine(buffer: "", bundleId: nil), "bufferLen=0 bundle=nil")

        let noMatch = SnippetExpander.noMatchTraceLine(buffer: ";zq9", keywordCount: 3)
        XCTAssertEqual(noMatch, "no match for bufferLen=4 (3 keywords)")
        for line in [handle, buffer, noMatch] {
            XCTAssertFalse(line.contains("zq9") || line.contains("\"q\"") || line.contains("=83"), line)
        }
    }
}
