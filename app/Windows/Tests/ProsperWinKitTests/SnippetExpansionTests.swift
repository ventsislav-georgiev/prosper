import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2577 (W9): snippet expansion through the hook's router, ProsperCore's expander and the Windows keyboard, with fake
/// key events, a scripted focus and a recorder in place of SendInput. No hook is installed and SendInput is never
/// called: these rows run on the Mac as well as on the Windows runner.
@MainActor
final class SnippetExpansionTests: XCTestCase {
    /// A plain edit field in a normal app.
    static let field = FocusReading(focusWindow: 0x100, exeName: "notepad.exe", windowClass: "notepad",
                                    security: .notSecure)

    static let json = #"""
    {"version": 1,
     "collections": [{"name": "Work", "prefix": ";;"}],
     "snippets": [
       {"name": "Sig", "keyword": ";st", "text": "ok"},
       {"name": "Addr", "keyword": "addr", "text": "1 Example St", "collection": "Work"},
       {"name": "Caret", "keyword": ";cu", "text": "a{cursor}bc"},
       {"name": "Lines", "keyword": ";nl", "text": "one\ntwo"},
       {"name": "Rich", "keyword": ";rt", "text": "{\\rtf1 rich}", "richText": true},
       {"name": "Off", "keyword": ";off", "text": "never", "autoExpand": false},
       {"name": "Ask", "keyword": ";ask", "text": "Hi {argument}"}
     ]}
    """#

    /// The scripted foreground: what the focus reads now, and how often it was read.
    @MainActor
    final class FocusScript {
        var reading: FocusReading = SnippetExpansionTests.field
        var reads = 0

        func read() -> FocusReading {
            reads += 1
            return reading
        }
    }

    /// The pieces of one expansion pipeline. `reading` is what the focus reads now; change it between keys.
    @MainActor
    final class Rig {
        let recorder: SyntheticKeyRecorder
        let script: FocusScript
        var reports: [String] = []
        let keyboard: WindowsSnippetKeyboard
        let router: KeyboardHookRouter

        var reading: FocusReading {
            get { script.reading }
            set { script.reading = newValue }
        }
        var focusReads: Int { script.reads }

        init(json: String = SnippetExpansionTests.json,
             preferences: WindowsSnippetPreferences = WindowsSnippetPreferences(autoExpandActive: true)) {
            let recorder = SyntheticKeyRecorder()
            let script = FocusScript()
            let library = WindowsSnippetLibrary(read: { Data(json.utf8) })
            let keyboard = WindowsSnippetKeyboard(send: { recorder.send($0) }, schedule: { recorder.schedule($0) },
                                                  focus: { script.read() })
            self.recorder = recorder
            self.script = script
            self.keyboard = keyboard
            router = WindowsSnippets.router(library: library, preferences: preferences, keyboard: keyboard,
                                            focus: { script.read() })
            keyboard.report = { [unowned self] in self.reports.append($0) }
        }

        /// Types `text` one key at a time; returns which keys were swallowed.
        @discardableResult
        func type(_ text: String, extraInfo: UInt = 0, control: Bool = false, alt: Bool = false) -> [Bool] {
            text.map { ch in
                router.handle(SnippetKeyEvent(virtualKey: Rig.virtualKey(ch), extraInfo: extraInfo,
                                              typed: String(ch), control: control, alt: alt))
            }
        }

        /// A plausible US-layout virtual key for `ch` (the expander keys on `typed`; the code matters for backspace and
        /// the caret keys only).
        static func virtualKey(_ ch: Character) -> UInt32 {
            if let ascii = ch.uppercased().unicodeScalars.first?.value, ch.isLetter || ch.isNumber { return ascii }
            if ch == " " { return 0x20 }
            return 0xBA  // VK_OEM_1
        }

        var summaries: [SyntheticBatchSummary] { recorder.batches.map(SyntheticBatchSummary.init) }
    }

    // MARK: - The expander driven with fake key events

    func testTypedKeywordSwallowsTheLastKeyAndSendsOneTaggedBatch() {
        let rig = Rig()
        XCTAssertEqual(rig.type(";st"), [false, false, true])
        XCTAssertTrue(rig.recorder.batches.isEmpty, "the batch was sent inside the hook callback")
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 1)
        let summary = rig.summaries.last
        XCTAssertEqual(summary?.backspaces, 2, "the field holds ';s': the swallowed 't' never reached it")
        XCTAssertEqual(summary?.text, "ok")
        XCTAssertEqual(summary?.leftArrows, 0)
        XCTAssertEqual(summary?.allTagged, true)
        XCTAssertEqual(summary?.pairsBalanced, true)
    }

    func testCollectionPrefixAndWordBoundaryModeEraseTheWholeKeywordAndKeepTheDelimiter() {
        let rig = Rig(preferences: WindowsSnippetPreferences(autoExpandActive: true, expandOnWordBoundary: true))
        XCTAssertEqual(rig.type(";;addr").contains(true), false, "a keyword fired before its delimiter")
        XCTAssertEqual(rig.type(" "), [true])
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 1)
        XCTAssertEqual(rig.summaries.last?.backspaces, 6)
        XCTAssertEqual(rig.summaries.last?.text, "1 Example St ")
    }

    func testCursorPlaceholderMovesTheCaretLeftAndNewlinesAreReturnKeys() {
        let rig = Rig()
        rig.type(";cu")
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.text, "abc")
        XCTAssertEqual(rig.summaries.last?.leftArrows, 2)

        rig.type(";nl")
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 2)
        let batch = rig.recorder.batches.last ?? []
        XCTAssertTrue(batch.contains { $0.code == .virtualKey(WindowsSnippetKeyboard.vkReturn) })
        XCTAssertFalse(batch.contains { $0.code == .unicode(0x0A) }, "a line break went out as a unicode LF")
        XCTAssertEqual(rig.summaries.last?.text, "one\ntwo")
    }

    func testRichAutoExpandOffAndArgumentSnippetsNeverInject() {
        let rig = Rig()
        XCTAssertEqual(rig.type(";rt").last, false, "a rich snippet fired")
        XCTAssertEqual(rig.type(";off").last, false, "an autoExpand=false snippet fired")
        XCTAssertEqual(rig.type(";ask").last, false, "an argument snippet erased its keyword with no panel to ask")
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty)
    }

    func testBackspaceAndCaretKeysEditTheTypedBuffer() {
        let rig = Rig()
        rig.type(";sx")
        _ = rig.router.handle(SnippetKeyEvent(virtualKey: UInt32(WindowsSnippetKeyboard.vkBack)))
        XCTAssertEqual(rig.type("t"), [true], "backspace did not drop the x from the buffer")
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 1)

        rig.type(";s")
        _ = rig.router.handle(SnippetKeyEvent(virtualKey: 0x24))  // VK_HOME moves the caret
        XCTAssertEqual(rig.type("t"), [false], "a keyword completed across a caret move")
    }

    func testControlChordIsNotTextButAltGrIs() {
        let rig = Rig(json: #"{"snippets":[{"name":"At","keyword":"x@","text":"at"}]}"#)
        rig.type("x")
        XCTAssertEqual(rig.type("@", control: true), [false], "a Ctrl chord counted as text")
        XCTAssertEqual(rig.expanderBuffer, "x")
        XCTAssertEqual(rig.type("@", control: true, alt: true), [true], "AltGr text did not count")
    }

    func testKeyReleasesAreIgnored() {
        let rig = Rig()
        rig.type(";s")
        XCTAssertFalse(rig.router.handle(SnippetKeyEvent(virtualKey: 0x54, isKeyDown: false, typed: "t")))
        XCTAssertEqual(rig.expanderBuffer, ";s")
    }

    // MARK: - Own tagged events

    func testOwnTaggedEventsNeverReachTheExpander() {
        let rig = Rig()
        rig.type(";s")
        let reads = rig.focusReads
        XCTAssertEqual(rig.type("t", extraInfo: WindowsSnippetKeyboard.ownEventTag), [false])
        XCTAssertEqual(rig.focusReads, reads, "an own event was judged at all")
        XCTAssertEqual(rig.expanderBuffer, ";s", "an own event changed the typed buffer")
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty)
        // The same key from the user (another tag, or none) completes the keyword.
        XCTAssertEqual(rig.type("t", extraInfo: 0x1234), [true])
    }

    func testAnExpansionTypedBackThroughTheRouterDoesNotExpandAgain() {
        // The expansion contains the keyword: replaying the sent batch as hook events must not trigger again.
        let rig = Rig(json: #"{"snippets":[{"name":"Echo","keyword":";e","text":"x;e"}]}"#)
        XCTAssertEqual(rig.type(";e").last, true)
        rig.recorder.runPending()
        let batch = rig.recorder.batches.last ?? []
        let replayed = batch.filter { !$0.keyUp }.map { key -> Bool in
            let typed: String
            if case let .unicode(unit) = key.code { typed = String(decoding: [unit], as: UTF16.self) } else { typed = "" }
            return rig.router.handle(SnippetKeyEvent(virtualKey: 0xE7, extraInfo: key.extraInfo, typed: typed))
        }
        rig.recorder.runPending()
        XCTAssertFalse(replayed.contains(true))
        XCTAssertEqual(rig.recorder.batches.count, 1, "the injected text expanded again")
    }

    // MARK: - The SendInput batch

    func testPlainBatchCountsTagsAndPairs() {
        let keys = WindowsSnippetKeyboard.plainBatch(backspaces: 3, text: "h\u{E9}\r\n\t\u{1F600}", leftArrows: 2)
        let summary = SyntheticBatchSummary(keys)
        XCTAssertEqual(summary.backspaces, 3)
        XCTAssertEqual(summary.leftArrows, 2)
        XCTAssertEqual(summary.text, "h\u{E9}\n\t\u{1F600}", "CR LF must be one return")
        XCTAssertTrue(summary.allTagged)
        XCTAssertTrue(summary.pairsBalanced)
        // 3 backspaces + h, e-acute, return, tab, a surrogate pair (2 units) + 2 arrows, each a press and a release.
        XCTAssertEqual(keys.count, 2 * (3 + 6 + 2))
        XCTAssertEqual(keys.first, SyntheticKey(code: .virtualKey(0x08), keyUp: false, extraInfo: 0x5052_4F53))
        XCTAssertEqual(keys.last, SyntheticKey(code: .virtualKey(0x25), keyUp: true, extraInfo: 0x5052_4F53))
    }

    func testPlainBatchOfNothingIsEmptyAndNegativeCountsSendNothing() {
        XCTAssertTrue(WindowsSnippetKeyboard.plainBatch(backspaces: 0, text: "", leftArrows: 0).isEmpty)
        XCTAssertTrue(WindowsSnippetKeyboard.plainBatch(backspaces: -2, text: "", leftArrows: -1).isEmpty)
        let rig = Rig()
        rig.keyboard.insertPlain(backspaces: 0, text: "", leftArrows: 0, bundleId: nil)
        XCTAssertTrue(rig.recorder.pending.isEmpty, "an empty insert scheduled a send")
    }

    func testOwnEventTagIsTheMacMagic() {
        XCTAssertEqual(WindowsSnippetKeyboard.ownEventTag, 0x5052_4F53)
        XCTAssertEqual(rig().keyboard.backspaceKeyCode, 0x08)
        XCTAssertTrue(rig().keyboard.caretMoveKeyCodes.isSuperset(of: [0x0D, 0x09, 0x25, 0x26, 0x27, 0x28, 0x24, 0x23]))
    }

    func testShortSendIsReported() {
        let rig = Rig()
        let short = WindowsSnippetKeyboard(send: { _ in 0 }, schedule: { rig.recorder.schedule($0) },
                                           focus: { Self.field })
        var reports: [String] = []
        short.report = { reports.append($0) }
        short.insertPlain(backspaces: 1, text: "a", leftArrows: 0, bundleId: nil)
        rig.recorder.runPending()
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.last?.contains("0 of 4") ?? false, reports.last ?? "")
    }

    // MARK: - Secure focus

    func testUnknownFocusReadsAsSecureAndNothingExpands() {
        let rig = Rig()
        rig.reading.security = .unknown
        XCTAssertEqual(rig.type(";st"), [false, false, false])
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty)
        XCTAssertEqual(rig.expanderBuffer, "", "keys typed into an unknown field were kept")
    }

    func testSecureFocusExpandsNothingAndKeepsNoKeystroke() {
        let rig = Rig()
        rig.reading.security = .secure
        XCTAssertEqual(rig.type(";st"), [false, false, false])
        XCTAssertEqual(rig.expanderBuffer, "")
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty)
    }

    func testASecureReadingClearsWhatWasTypedBefore() {
        let rig = Rig()
        rig.type(";s")
        rig.reading.security = .unknown
        rig.type("x")
        rig.reading.security = .notSecure
        XCTAssertEqual(rig.type("t"), [false], "a keyword completed across a secure reading")
    }

    func testFocusWindowChangeClearsTheBuffer() {
        let rig = Rig()
        rig.type(";s")
        rig.reading.focusWindow = 0x200
        XCTAssertEqual(rig.type("t"), [false], "a keyword completed across two fields")
        XCTAssertEqual(rig.type(";st").last, true)
    }

    func testInjectionIsDroppedWhenTheFieldTurnsSecureBeforeTheSend() {
        let rig = Rig()
        XCTAssertEqual(rig.type(";st").last, true)
        rig.reading.security = .unknown
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty, "injected into a field that no longer reads as not secure")
        XCTAssertEqual(rig.reports.count, 1)
    }

    func testInjectionIsDroppedWhenTheFocusMovedBeforeTheSend() {
        let rig = Rig()
        rig.type(";st")
        rig.reading.focusWindow = 0x300
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty, "injected into another window")

        let other = Rig()
        other.type(";st")
        other.reading.exeName = "other.exe"
        other.recorder.runPending()
        XCTAssertTrue(other.recorder.batches.isEmpty, "injected into another app")
    }

    func testMayInjectNeedsTwoDefiniteNotSecureReadsOfTheSameWindow() {
        let ok = Self.field
        XCTAssertTrue(WindowsSnippetKeyboard.mayInject(matched: ok, now: ok))
        var unknown = ok
        unknown.security = .unknown
        var secure = ok
        secure.security = .secure
        var none = ok
        none.focusWindow = 0
        XCTAssertFalse(WindowsSnippetKeyboard.mayInject(matched: ok, now: unknown))
        XCTAssertFalse(WindowsSnippetKeyboard.mayInject(matched: ok, now: secure))
        XCTAssertFalse(WindowsSnippetKeyboard.mayInject(matched: unknown, now: ok))
        XCTAssertFalse(WindowsSnippetKeyboard.mayInject(matched: none, now: none))
    }

    func testExpanderSecureGateFollowsTheRouterAndFailsClosedWithoutOne() {
        let rig = Rig()
        rig.type(";")
        XCTAssertFalse(rig.router.expander.secureInputActive())
        rig.reading.security = .unknown
        rig.type("s")
        XCTAssertTrue(rig.router.expander.secureInputActive())

        var expander: SnippetExpander?
        do {
            let temporary = Rig()
            expander = temporary.router.expander
        }
        XCTAssertEqual(expander?.secureInputActive(), true, "with no router left the gate must read secure")
    }

    func testClassifyAndProcessFacts() {
        XCTAssertEqual(FocusSecurity.unknown.readsAsSecure, true)
        XCTAssertEqual(FocusSecurity.secure.readsAsSecure, true)
        XCTAssertEqual(FocusSecurity.notSecure.readsAsSecure, false)

        XCTAssertEqual(SecureFocus.classify(className: "Edit", style: 0x5001_0080), .notSecure)
        XCTAssertEqual(SecureFocus.classify(className: "Edit", style: 0x5001_00A0), .secure)
        XCTAssertEqual(SecureFocus.classify(className: "RICHEDIT50W", style: 0x20), .secure)
        XCTAssertEqual(SecureFocus.classify(className: "RichEdit20W", style: 0), .notSecure)
        XCTAssertEqual(SecureFocus.classify(className: "Chrome_RenderWidgetHostHWND", style: 0), .unknown)
        XCTAssertEqual(SecureFocus.classify(className: nil, style: 0), .unknown)
        XCTAssertEqual(SecureFocus.classify(className: "Edit", style: nil), .unknown)

        XCTAssertEqual(SecureFocus.security(processOpened: false, elevated: false, control: .notSecure), .secure)
        XCTAssertEqual(SecureFocus.security(processOpened: true, elevated: nil, control: .notSecure), .unknown)
        XCTAssertEqual(SecureFocus.security(processOpened: true, elevated: true, control: .notSecure), .secure)
        XCTAssertEqual(SecureFocus.security(processOpened: true, elevated: false, control: .notSecure), .notSecure)
        XCTAssertEqual(SecureFocus.security(processOpened: true, elevated: false, control: .unknown), .unknown)
        XCTAssertEqual(SecureFocus.security(processOpened: true, elevated: false, control: .secure), .secure)
    }

    // MARK: - Ignored apps: the foreground window's exe

    func testTerminalDefaultsAreTheForegroundExesNotTheShells() {
        XCTAssertEqual(SecureFocus.defaultIgnoredExes, ["windowsterminal.exe", "conhost.exe", "openconsole.exe"])
        let prefs = WindowsSnippetPreferences()
        for exe in ["WindowsTerminal.exe", "conhost.exe", "OpenConsole.exe",
                    #"C:\Program Files\WindowsApps\Microsoft.WindowsTerminal_1.0_x64\WindowsTerminal.exe"#] {
            XCTAssertTrue(prefs.ignoresApp(exe), exe)
        }
        for exe in ["powershell.exe", "pwsh.exe", "cmd.exe", "notepad.exe", "terminal.exe", ""] {
            XCTAssertFalse(prefs.ignoresApp(exe), exe)
        }
        XCTAssertEqual(SecureFocus.exeName(fromImagePath: #"C:\Windows\System32\conhost.exe"#), "conhost.exe")
        XCTAssertEqual(SecureFocus.exeName(fromImagePath: ""), nil)
    }

    func testIgnoredForegroundExeExpandsNothingAndAShellExeDoes() {
        let rig = Rig()
        rig.reading.exeName = "windowsterminal.exe"
        XCTAssertEqual(rig.type(";st").last, false, "expanded in Windows Terminal")
        rig.reading.exeName = "openconsole.exe"
        XCTAssertEqual(rig.type(";st").last, false, "expanded in OpenConsole")
        // A shell exe is not the foreground window's exe of a console; when it is (an edit field in it), it expands.
        rig.reading.exeName = "powershell.exe"
        XCTAssertEqual(rig.type(";st").last, true)
    }

    func testConsoleWindowClassIsATerminalWhateverExeItReports() {
        let rig = Rig()
        rig.reading.exeName = "cmd.exe"
        rig.reading.windowClass = "consolewindowclass"
        XCTAssertEqual(rig.type(";st"), [false, false, false])
        XCTAssertEqual(rig.expanderBuffer, "")
        XCTAssertTrue(SecureFocus.isTerminalWindow("ConsoleWindowClass"))
        XCTAssertTrue(SecureFocus.isTerminalWindow("CASCADIA_HOSTING_WINDOW_CLASS"))
        XCTAssertFalse(SecureFocus.isTerminalWindow("Notepad"))
        XCTAssertFalse(SecureFocus.isTerminalWindow(nil))
    }

    func testAutoExpandOffExpandsNothing() {
        let rig = Rig(preferences: WindowsSnippetPreferences())
        XCTAssertEqual(SettingsKeys.Defaults.snippetsAutoExpand, false, "the shared default changed: revisit W9's default")
        XCTAssertEqual(rig.type(";st").last, false)
    }

    // MARK: - snippets.json

    func testLibraryReadsTheMacFileFormatFromTheDataFolder() throws {
        let folder = try DataFolder(parent: try tempFolder()).create()
        try Data(Self.json.utf8).write(to: folder.snippetsFile)
        let library = WindowsSnippetLibrary(file: folder.snippetsFile)
        let triggers = Dictionary(library.keywords().map { ($0.trigger, $0.id) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(triggers[";st"], "Sig")
        XCTAssertEqual(triggers[";;addr"], "Addr", "the Work collection prefix was not applied")
        XCTAssertTrue(triggers["addr"] == nil)
        XCTAssertTrue(triggers[";rt"] == nil, "a rich snippet got a trigger")
        XCTAssertTrue(triggers[";off"] == nil, "an autoExpand=false snippet got a trigger")
        XCTAssertEqual(library.snippet(id: "Sig")?.text, "ok")
        XCTAssertEqual(library.snippet(named: " Sig ")?.text, "ok")
        XCTAssertEqual(library.snippets.count, 7)
    }

    func testLibraryRereadsAChangedFileAndKeepsTheLastGoodSetOnABadOne() throws {
        let folder = try DataFolder(parent: try tempFolder()).create()
        var clock = Date(timeIntervalSince1970: 1_000)
        try Data(#"{"snippets":[{"name":"A","keyword":";a","text":"1"}]}"#.utf8).write(to: folder.snippetsFile)
        let library = WindowsSnippetLibrary(file: folder.snippetsFile, now: { clock })
        let first = library.changeToken
        XCTAssertFalse(library.sourcesStale)
        clock += WindowsSnippetLibrary.rereadInterval
        XCTAssertTrue(library.sourcesStale)

        library.rereadSources()
        XCTAssertEqual(library.changeToken, first, "an unchanged file moved the token")
        XCTAssertFalse(library.sourcesStale)

        try Data(#"{"snippets":[{"name":"B","keyword":";b","text":"2"}]}"#.utf8).write(to: folder.snippetsFile)
        library.rereadSources()
        XCTAssertNotEqual(library.changeToken, first)
        XCTAssertEqual(library.keywords().map(\.trigger), [";b"])

        let afterB = library.changeToken
        try Data("{ half written".utf8).write(to: folder.snippetsFile)
        library.rereadSources()
        XCTAssertEqual(library.keywords().map(\.trigger), [";b"], "a file that does not decode dropped the snippets")
        XCTAssertEqual(library.changeToken, afterB)

        try FileManager.default.removeItem(at: folder.snippetsFile)
        library.rereadSources()
        XCTAssertTrue(library.keywords().isEmpty, "a removed file kept its snippets")
    }

    func testLibraryDropsNamelessAndEmptySnippetsAndSanitizesKeywords() {
        let json = #"{"snippets":[{"name":" ","keyword":";x","text":"x"},{"name":"E","keyword":";e","text":""},"#
            + #"{"name":"S","keyword":" ;s p ","text":"sp"}]}"#
        let library = WindowsSnippetLibrary(read: { Data(json.utf8) })
        XCTAssertEqual(library.snippets.map(\.name), ["S"])
        XCTAssertEqual(library.keywords().map(\.trigger), [";sp"])
    }

    func testMissingFileIsNoSnippets() throws {
        let folder = DataFolder(parent: try tempFolder())
        let library = WindowsSnippetLibrary(file: folder.snippetsFile)
        XCTAssertTrue(library.keywords().isEmpty)
    }

    private func rig() -> Rig { Rig() }
}

extension SnippetExpansionTests.Rig {
    var expanderBuffer: String { router.expander.buffer }
}
