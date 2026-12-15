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
        /// QA q1580 n2: run once, inside the next read (a judge that blocks in its focus read).
        var stall: (() -> Void)?

        func read() -> FocusReading {
            if let stall {
                self.stall = nil
                stall()
            }
            reads += 1
            return reading
        }
    }

    /// What the send seam reports inserted: the next of `inserted` while there is one, else every event (the recorder).
    @MainActor
    final class SendScript {
        var inserted: [Int] = []

        func result(recorded: Int) -> Int { inserted.isEmpty ? recorded : inserted.removeFirst() }
    }

    /// The pieces of one expansion pipeline. `reading` is what the focus reads now; change it between keys.
    @MainActor
    final class Rig {
        let recorder: SyntheticKeyRecorder
        let script: FocusScript
        let sends: SendScript
        var reports: [String] = []
        let keyboard: WindowsSnippetKeyboard
        let router: KeyboardHookRouter
        /// #2599: the work the keyboard schedules with a delay (the clipboard restore), kept until a row runs it.
        let delayed: DelayedWork

        var reading: FocusReading {
            get { script.reading }
            set { script.reading = newValue }
        }
        var focusReads: Int { script.reads }

        init(json: String = SnippetExpansionTests.json,
             preferences: WindowsSnippetPreferences = WindowsSnippetPreferences(autoExpandActive: true),
             clipboard: FakeSnippetClipboard? = nil) {
            let recorder = SyntheticKeyRecorder()
            let script = FocusScript()
            let library = WindowsSnippetLibrary(read: { Data(json.utf8) })
            let sends = SendScript()
            let delayed = DelayedWork()
            let keyboard = WindowsSnippetKeyboard(send: { sends.result(recorded: recorder.send($0)) },
                                                  schedule: { recorder.schedule($0) },
                                                  focus: { script.read() },
                                                  clipboard: clipboard,
                                                  scheduleAfter: { delayed.add($0, $1) })
            self.recorder = recorder
            self.script = script
            self.sends = sends
            self.delayed = delayed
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

    /// QA q1576 n1: the expansion is dropped in the same field (it now reads unknown): the swallowed "t" is typed back,
    /// so the field holds ";st" as the user typed it, and nothing of the snippet goes in.
    func testInjectionIsDroppedWhenTheFieldTurnsSecureBeforeTheSendAndTheTriggerKeyIsTypedBack() {
        let rig = Rig()
        XCTAssertEqual(rig.type(";st").last, true)
        rig.reading.security = .unknown
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 1, "expected only the trigger key typed back")
        let back = rig.summaries.last
        XCTAssertEqual(back?.text, "t", "the swallowed trigger key was not typed back")
        XCTAssertEqual(back?.backspaces, 0, "injected into a field that no longer reads as not secure")
        XCTAssertEqual(back?.allTagged, true)
        XCTAssertEqual(back?.pairsBalanced, true)
        XCTAssertEqual(rig.recorder.batches.last?.count, 2, "one press and one release")
        XCTAssertEqual(rig.reports.count, 2)
        XCTAssertEqual(rig.reports.last, "snippet: the trigger key was typed back")
        XCTAssertTrue(rig.router.triggerInFlight == nil, "the trigger outlived the key it belongs to")
    }

    /// QA q1576 n1: on a focus move (another window, another app, no focus) the expansion and the trigger key are both
    /// dropped: the key was never meant for the new field.
    func testInjectionIsDroppedWhenTheFocusMovedBeforeTheSendAndTheTriggerKeyIsNotTypedBack() {
        let rig = Rig()
        XCTAssertEqual(rig.type(";st").last, true)
        rig.reading.focusWindow = 0x300
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty, "injected or typed the trigger back into another window")
        XCTAssertEqual(rig.reports.count, 1)

        let other = Rig()
        XCTAssertEqual(other.type(";st").last, true)
        other.reading.exeName = "other.exe"
        other.recorder.runPending()
        XCTAssertTrue(other.recorder.batches.isEmpty, "injected or typed the trigger back into another app")

        let none = Rig()
        XCTAssertEqual(none.type(";st").last, true)
        none.reading.focusWindow = 0
        none.recorder.runPending()
        XCTAssertTrue(none.recorder.batches.isEmpty, "typed the trigger back with no focus window")
    }

    /// QA q1576 n1: SendInput inserted none of the batch (UIPI): the field still holds ";s", so the swallowed "t" is
    /// typed back. A short but non-zero insert is only reported.
    func testZeroEventsInsertedTypesTheTriggerKeyBackAndAShortInsertDoesNot() {
        let rig = Rig()
        rig.sends.inserted = [0]
        XCTAssertEqual(rig.type(";st").last, true)
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 2, "expected the expansion, then the trigger key typed back")
        XCTAssertEqual(rig.summaries.first?.text, "ok")
        XCTAssertEqual(rig.summaries.last?.text, "t")
        XCTAssertEqual(rig.summaries.last?.backspaces, 0)
        XCTAssertEqual(rig.summaries.last?.allTagged, true)
        XCTAssertEqual(rig.reports.last, "snippet: the trigger key was typed back")

        let short = Rig()
        short.sends.inserted = [3]
        XCTAssertEqual(short.type(";st").last, true)
        short.recorder.runPending()
        XCTAssertEqual(short.recorder.batches.count, 1, "a partial insert typed the trigger back")
        XCTAssertEqual(short.reports.count, 1)
    }

    func testSameFieldNeedsTheSameNonZeroWindowOfTheSameExe() {
        let field = Self.field
        var unknown = field
        unknown.security = .unknown
        XCTAssertTrue(WindowsSnippetKeyboard.isSameField(matched: field, now: unknown))
        var moved = field
        moved.focusWindow = 0x300
        XCTAssertFalse(WindowsSnippetKeyboard.isSameField(matched: field, now: moved))
        var otherExe = field
        otherExe.exeName = "other.exe"
        XCTAssertFalse(WindowsSnippetKeyboard.isSameField(matched: field, now: otherExe))
        var none = field
        none.focusWindow = 0
        XCTAssertFalse(WindowsSnippetKeyboard.isSameField(matched: none, now: none))
    }

    // MARK: - The hook's own thread (QA q1576 n2)

    /// A key the hook let through while the main queue was behind restarts the buffer, so the next key does not
    /// complete a keyword the field no longer holds.
    func testAKeyThatWentThroughRestartsTheBuffer() {
        let rig = Rig()
        rig.type(";s")
        rig.router.keyWentThrough(SnippetKeyEvent(virtualKey: 0x58, typed: "x"))
        XCTAssertEqual(rig.expanderBuffer, "")
        XCTAssertEqual(rig.type("t"), [false], "completed ;st over a field that holds ;sxt")
        // A release or an own event that went through says nothing about the field.
        rig.type(";s")
        rig.router.keyWentThrough(SnippetKeyEvent(virtualKey: 0x58, isKeyDown: false, typed: "x"))
        rig.router.keyWentThrough(SnippetKeyEvent(virtualKey: 0x58, extraInfo: WindowsSnippetKeyboard.ownEventTag))
        XCTAssertEqual(rig.expanderBuffer, "t;s", "the t typed above stays; neither event cleared the buffer")
    }

    func testHandoffAnswersOwnEventsAndReleasesWithoutTheMainQueue() {
        let posted = PostedWork()
        let handoff = HookHandoff(waitLimit: 5, post: { posted.add($0) }, deliver: { _, _ in true })
        XCTAssertEqual(handoff.decide(SnippetKeyEvent(virtualKey: 0x54, extraInfo: WindowsSnippetKeyboard.ownEventTag)),
                       .passedThrough)
        XCTAssertEqual(handoff.decide(SnippetKeyEvent(virtualKey: 0x54, isKeyDown: false)), .passedThrough)
        XCTAssertEqual(posted.count, 0, "an own event or a release waited for the main queue")
    }

    /// The router on the main queue answers in time: the hook swallows exactly when the router fired.
    func testHandoffCarriesTheRoutersAnswer() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 5, post: { posted.add($0) })
        var answers: [HookHandoff.Decision] = []
        for ch in ";st" {
            let event = SnippetKeyEvent(virtualKey: Rig.virtualKey(ch), typed: String(ch))
            answers.append(try decideOffMain(handoff, event, posted: posted, runWork: true))
        }
        XCTAssertEqual(answers, [.answered(false), .answered(false), .answered(true)])
        XCTAssertEqual(answers.last?.swallows, true)
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.text, "ok")
    }

    /// The main queue does not claim the key in time: it goes through, later keys go through at once until the main
    /// queue caught up, and the router is told each went through instead of judging it.
    func testHandoffLetsAKeyThroughWhenTheMainQueueIsBehind() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 0.05, post: { posted.add($0) })
        rig.type(";s")
        let late = try decideOffMain(handoff, SnippetKeyEvent(virtualKey: 0x58, typed: "x"), posted: posted,
                                     runWork: false)
        XCTAssertEqual(late, .timedOut)
        XCTAssertEqual(handoff.decide(SnippetKeyEvent(virtualKey: 0x54, typed: "t")), .skipped,
                       "a key waited again while the main queue was still behind")
        XCTAssertEqual(posted.count, 2, "a key that went through never reached the router")
        posted.runAll()
        XCTAssertEqual(rig.expanderBuffer, "", "the router judged keys the hook had already let through")
        rig.recorder.runPending()
        XCTAssertTrue(rig.recorder.batches.isEmpty, "a key that went through fired an expansion")
        // Caught up: the next key is judged again.
        let next = try decideOffMain(handoff, SnippetKeyEvent(virtualKey: 0xBA, typed: ";"), posted: posted,
                                     runWork: true)
        XCTAssertEqual(next, .answered(false))
        XCTAssertEqual(rig.expanderBuffer, ";")
    }

    // MARK: - A key through between the fire and the injection (QA q1580)

    /// QA q1587 n3: the literal, so a report that loses the "trigger key lost" wording fails these rows.
    static let droppedForKeyThrough = "snippet: injection dropped, a key went through before it; trigger key lost"

    /// QA q1587 n3: the dropped batch's report says the swallowed trigger key is lost (it is not typed back).
    func testADroppedBatchReportsTheTriggerKeyLost() {
        XCTAssertTrue(WindowsSnippetKeyboard.droppedForKeyThrough.contains("trigger key lost"),
                      WindowsSnippetKeyboard.droppedForKeyThrough)
        XCTAssertEqual(WindowsSnippetKeyboard.droppedForKeyThrough, Self.droppedForKeyThrough)
    }

    /// Types `text` through the handoff, the main queue answering each key in time; returns the decisions.
    private func typeThrough(_ handoff: HookHandoff, _ text: String, posted: PostedWork) throws -> [HookHandoff.Decision] {
        try text.map { ch in
            try decideOffMain(handoff, SnippetKeyEvent(virtualKey: Rig.virtualKey(ch), typed: String(ch)), posted: posted,
                              runWork: true)
        }
    }

    /// n1: the expansion fired on "t", then a key timed out in the hook before the injection job ran. The field holds
    /// ";sx" (the "t" was swallowed), so the batch's two backspaces would erase "x" and "s": the whole batch is dropped,
    /// reported, and nothing is typed back. The key's keyWentThrough is reached first here, so only the count tells.
    func testAKeyThroughBetweenTheFireAndTheInjectionDropsTheBatch() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 0.05, post: { posted.add($0) })
        XCTAssertEqual(try typeThrough(handoff, ";st", posted: posted).last, .answered(true))
        XCTAssertTrue(rig.recorder.batches.isEmpty, "the batch was sent inside the judge")
        let late = try decideOffMain(handoff, SnippetKeyEvent(virtualKey: 0x58, typed: "x"), posted: posted,
                                     runWork: false)
        XCTAssertEqual(late, .timedOut)
        XCTAssertEqual(handoff.passedThroughCount, 1, "a key that timed out was not counted")
        XCTAssertEqual(handoff.decide(SnippetKeyEvent(virtualKey: 0x59, typed: "y")), .skipped)
        XCTAssertEqual(handoff.passedThroughCount, 2, "a skipped key was not counted")
        posted.runAll()
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 0, "injected after a key went through, or typed the trigger back")
        XCTAssertEqual(rig.reports, [Self.droppedForKeyThrough])
    }

    /// n1: a key the hook is still holding when the injection job runs (posted, not claimed) lands ahead of the batch
    /// too (the batch's own events queue behind it in the hook): dropped, though nothing went through yet.
    func testAKeyStillHeldByTheHookWhenTheInjectionRunsDropsTheBatch() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 5, post: { posted.add($0) })
        XCTAssertEqual(try typeThrough(handoff, ";st", posted: posted).last, .answered(true))
        let box = DecisionBox()
        DispatchQueue.global().async { box.set(handoff.decide(SnippetKeyEvent(virtualKey: 0x58, typed: "x"))) }
        let deadline = Date().addingTimeInterval(5)
        while posted.count == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(posted.count, 1, "the held key was not posted")
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 0, "injected while the hook held a key")
        XCTAssertEqual(rig.reports, [Self.droppedForKeyThrough])
        posted.runAll()
        while box.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(box.value, .answered(false))
        XCTAssertEqual(handoff.passedThroughCount, 0)
    }

    /// n1: with no key through between the fire and the job the batch runs as before, also after an earlier key went
    /// through (counted before the trigger was claimed, so it does not drop this one).
    func testWithNoKeyBetweenTheFireAndTheInjectionTheBatchRuns() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 0.05, post: { posted.add($0) })
        XCTAssertEqual(try decideOffMain(handoff, SnippetKeyEvent(virtualKey: 0x58, typed: "x"), posted: posted,
                                         runWork: false), .timedOut)
        posted.runAll()
        XCTAssertEqual(handoff.passedThroughCount, 1)
        XCTAssertEqual(try typeThrough(handoff, ";st", posted: posted),
                       [.answered(false), .answered(false), .answered(true)])
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 1)
        XCTAssertEqual(rig.summaries.last?.backspaces, 2)
        XCTAssertEqual(rig.summaries.last?.text, "ok")
        XCTAssertEqual(rig.reports, [])
        XCTAssertEqual(handoff.passedThroughCount, 1)
        XCTAssertTrue(handoff.markForKeyInFlight() == nil, "a mark outlived the judge it was taken for")
    }

    /// n2: the main queue claimed the key but its judge blocks past `claimedWaitLimit`: the hook stops waiting, the
    /// key goes through and is counted. The router then fires on it anyway; that late fire is safe, since the count
    /// moved after the claim, so its injection is dropped.
    func testAClaimedJudgePastTheBoundGoesThroughAndItsLateFireIsDropped() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 1, claimedWaitLimit: 0.05, post: { posted.add($0) })
        XCTAssertEqual(try typeThrough(handoff, ";s", posted: posted), [.answered(false), .answered(false)])
        let box = DecisionBox()
        let deadline = Date().addingTimeInterval(4)
        // The judge's focus read blocks until the hook has given up (or 4 s pass, when it never would).
        rig.script.stall = {
            while box.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        }
        DispatchQueue.global().async { box.set(handoff.decide(SnippetKeyEvent(virtualKey: 0x54, typed: "t"))) }
        while posted.count == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        posted.runAll()
        while box.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(box.value, .judgeTimedOut, "the hook waited for a claimed judge past the bound")
        XCTAssertEqual(box.value?.swallows, false)
        XCTAssertEqual(handoff.passedThroughCount, 1, "a key that went through after its claim was not counted")
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 0, "a fire on a key that went through was injected")
        XCTAssertEqual(rig.reports, [Self.droppedForKeyThrough])
    }

    // MARK: - One total deadline (QA q1587 n1)

    /// The default total is under the sum of the two limits (0.1 + 0.15 s), and a wait never ends past it.
    func testTheTotalDeadlineIsUnderTheSumOfTheLimits() {
        XCTAssertEqual(HookHandoff.defaultTotalDeadline, 0.18, accuracy: 0.0001)
        XCTAssertLessThan(HookHandoff.defaultTotalDeadline,
                          HookHandoff.defaultWaitLimit + HookHandoff.defaultClaimedWaitLimit)
        let handoff = HookHandoff(post: { _ in }, deliver: { _, _ in false })
        let past = DispatchTime.now() - 1
        XCTAssertTrue(handoff.waitEnd(limit: 5, entered: past) <= DispatchTime.now(), "a past deadline still waited")
        let entered = DispatchTime.now()
        XCTAssertTrue(handoff.waitEnd(limit: 5, entered: entered) <= entered + HookHandoff.defaultTotalDeadline,
                      "a wait ends past the total")
        let soon = handoff.waitEnd(limit: 0.01, entered: DispatchTime.now())
        XCTAssertTrue(soon <= DispatchTime.now() + 0.02, "the shorter limit was not kept")
    }

    /// The first wait is cut to what is left of the total: a key entered 0.2 s ago with a 0.18 s total and a 3 s wait
    /// limit goes through at once (timedOut), and is counted.
    func testTheFirstWaitNeverRunsPastTheTotalDeadline() {
        let posted = PostedWork()
        let handoff = HookHandoff(waitLimit: 3, claimedWaitLimit: 3, totalDeadline: 0.18, post: { posted.add($0) },
                                  deliver: { _, _ in false })
        let box = DecisionBox()
        let took = ElapsedBox()
        let entered = DispatchTime.now() - 0.2
        DispatchQueue.global().async {
            let start = Date()
            let decision = handoff.decide(SnippetKeyEvent(virtualKey: 0x58, typed: "x"), entered: entered)
            took.set(Date().timeIntervalSince(start))
            box.set(decision)
        }
        let deadline = Date().addingTimeInterval(6)
        while box.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(box.value, .timedOut)
        XCTAssertLessThan(took.value ?? 99, 1.5, "the first wait ran its 3 s limit past the total")
        XCTAssertEqual(handoff.passedThroughCount, 1, "a key past the deadline was not counted")
        posted.runAll()
    }

    /// A claim at the edge: the main queue claims the key at once but its judge blocks. With 3 s limits and a 0.3 s
    /// total, the hook gives up at the total (judgeTimedOut, counted), never after the 3 s claimed limit; the late
    /// fire's injection is then dropped.
    func testAClaimAtTheEdgeNeverWaitsPastTheTotalDeadline() throws {
        let rig = Rig()
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 3, claimedWaitLimit: 3, totalDeadline: 0.3,
                                  post: { posted.add($0) })
        // Straight to the router, so no key before the trigger depends on the 0.3 s total.
        XCTAssertEqual(rig.type(";s"), [false, false])
        let box = DecisionBox()
        let took = ElapsedBox()
        let deadline = Date().addingTimeInterval(2.5)
        // The judge's focus read blocks until the hook has given up (or 2.5 s pass, when it never would in time).
        rig.script.stall = {
            while box.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        }
        DispatchQueue.global().async {
            let start = Date()
            let decision = handoff.decide(SnippetKeyEvent(virtualKey: 0x54, typed: "t"))
            took.set(Date().timeIntervalSince(start))
            box.set(decision)
        }
        while posted.count == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        posted.runAll()
        let after = Date().addingTimeInterval(6)
        while box.value == nil, Date() < after { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(box.value, .judgeTimedOut, "the hook waited for a claimed judge past the total deadline")
        XCTAssertLessThan(took.value ?? 99, 1.5, "the claimed wait ran past the total")
        XCTAssertEqual(handoff.passedThroughCount, 1)
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 0, "a fire on a key that went through was injected")
        XCTAssertEqual(rig.reports, [Self.droppedForKeyThrough])
    }

    // MARK: - The long paste and its restore (#2599, QA q1556 own writes, q1588 n4)

    static let longText = String(repeating: "a", count: WindowsSnippetKeyboard.pasteThresholdUnits + 100)
    static let longJSON = #"{"snippets":[{"name":"Long","keyword":";lg","text":"\#(longText)"},"#
        + #"{"name":"Sig","keyword":";st","text":"ok"}]}"#
    static let ownFormats = ClipboardListener.ownWriteFormats.map(\.name)

    func testOnlyABodyOverTheThresholdPastes() {
        let limit = WindowsSnippetKeyboard.pasteThresholdUnits
        XCTAssertFalse(WindowsSnippetKeyboard.pastes(String(repeating: "a", count: limit)))
        XCTAssertTrue(WindowsSnippetKeyboard.pastes(String(repeating: "a", count: limit + 1)))
        let chord = SyntheticBatchSummary(WindowsSnippetKeyboard.pasteBatch(backspaces: 2, leftArrows: 1))
        XCTAssertEqual(chord.pastes, 1)
        XCTAssertEqual(chord.backspaces, 2)
        XCTAssertEqual(chord.leftArrows, 1)
        XCTAssertEqual(chord.text, "")
        XCTAssertTrue(chord.allTagged)
        XCTAssertTrue(chord.pairsBalanced)
        let odd = [SyntheticKey(code: .virtualKey(WindowsSnippetKeyboard.vkBack), keyUp: false,
                                extraInfo: WindowsSnippetKeyboard.ownEventTag)]
        XCTAssertFalse(SyntheticBatchSummary(odd).pairsBalanced, "a press without its release read as balanced")
    }

    /// The paste writes the body with every own-write format, sends backspaces and one tagged Ctrl+V, and the restore
    /// puts the previous text back with every own-write format, after `restoreDelay`.
    func testALongSnippetPastesAndRestoresWithTheOwnWriteFormats() {
        let clipboard = FakeSnippetClipboard(content: .text("before"))
        let rig = Rig(json: Self.longJSON, clipboard: clipboard)
        XCTAssertEqual(rig.type(";lg").last, true)
        rig.recorder.runPending()
        XCTAssertEqual(rig.recorder.batches.count, 1)
        let summary = rig.summaries.last
        XCTAssertEqual(summary?.pastes, 1, "the long body was not pasted")
        XCTAssertEqual(summary?.backspaces, 2)
        XCTAssertEqual(summary?.text, "", "the long body was typed as well")
        XCTAssertEqual(summary?.allTagged, true)
        XCTAssertEqual(clipboard.writes, [.text(Self.longText)])
        XCTAssertEqual(clipboard.formats.last, Self.ownFormats, "the paste's write lacks the own-write formats")
        XCTAssertEqual(rig.delayed.delays, [WindowsSnippetKeyboard.restoreDelay])
        rig.delayed.runAll()
        XCTAssertEqual(clipboard.writes.count, 2)
        XCTAssertEqual(clipboard.writes.last, .text("before"), "the previous clipboard was not put back")
        XCTAssertEqual(clipboard.formats.last, Self.ownFormats, "the restore's write lacks the own-write formats")
        XCTAssertEqual(clipboard.opens, clipboard.closes, "an open section was left open")
        XCTAssertEqual(rig.reports, [])
    }

    func testARestoreOfFilesPutsTheFileListBack() {
        let files = [#"C:\Users\example\a.txt"#]
        let clipboard = FakeSnippetClipboard(content: .files(files))
        let rig = Rig(json: Self.longJSON, clipboard: clipboard)
        rig.type(";lg")
        rig.recorder.runPending()
        rig.delayed.runAll()
        XCTAssertEqual(clipboard.writes.last, .files(files))
        XCTAssertEqual(clipboard.formats.last, Self.ownFormats)
    }

    /// q1588 n4: an own-write format that does not set is reported by name, on the paste and on the restore; the paste
    /// and the restore still happen.
    func testAFailedOwnWriteFormatIsReportedByNameOnThePasteAndTheRestore() {
        let clipboard = FakeSnippetClipboard(content: .text("before"))
        clipboard.failing = [ClipboardListener.canUploadToCloudFormat]
        let rig = Rig(json: Self.longJSON, clipboard: clipboard)
        rig.type(";lg")
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.pastes, 1)
        XCTAssertEqual(rig.reports, ["snippet: paste: own-write format not set: CanUploadToCloudClipboard"])
        rig.delayed.runAll()
        XCTAssertEqual(clipboard.writes.last, .text("before"))
        XCTAssertEqual(rig.reports.last,
                       "snippet: clipboard restore: own-write format not set: CanUploadToCloudClipboard")
        XCTAssertEqual(rig.reports.count, 2)
    }

    /// A clip copied after the paste (the sequence number moved) is never overwritten by the restore.
    func testARestoreIsSkippedWhenTheClipboardChangedAfterThePaste() {
        let clipboard = FakeSnippetClipboard(content: .text("before"))
        let rig = Rig(json: Self.longJSON, clipboard: clipboard)
        rig.type(";lg")
        rig.recorder.runPending()
        clipboard.sequence += 1
        rig.delayed.runAll()
        XCTAssertEqual(clipboard.writes.count, 1, "the restore overwrote a newer clip")
        XCTAssertEqual(rig.reports.last, "snippet: clipboard restore skipped, the clipboard changed after the paste")
    }

    /// A short body is typed and never touches the clipboard; a long one is typed when there is nothing to put back, the
    /// clipboard stays busy, or the write fails (the previous clip is then put back at once).
    func testTheLongSnippetIsTypedWhenTheClipboardCannotTakeIt() {
        let short = FakeSnippetClipboard(content: .text("before"))
        let typed = Rig(json: Self.longJSON, clipboard: short)
        typed.type(";st")
        typed.recorder.runPending()
        XCTAssertEqual(typed.summaries.last?.text, "ok")
        XCTAssertEqual(short.opens, 0, "a short snippet opened the clipboard")

        let empty = FakeSnippetClipboard(content: nil)
        let nothing = Rig(json: Self.longJSON, clipboard: empty)
        nothing.type(";lg")
        nothing.recorder.runPending()
        XCTAssertEqual(nothing.summaries.last?.text, Self.longText)
        XCTAssertEqual(nothing.summaries.last?.pastes, 0)
        XCTAssertTrue(empty.writes.isEmpty, "the snippet replaced a clip that cannot be put back")
        XCTAssertEqual(nothing.reports,
                       ["snippet: long snippet typed, the clipboard holds nothing Prosper can put back"])

        let held = FakeSnippetClipboard(content: .text("before"))
        held.refusals = 99
        let busy = Rig(json: Self.longJSON, clipboard: held)
        busy.type(";lg")
        busy.recorder.runPending()
        XCTAssertEqual(busy.summaries.last?.text, Self.longText)
        XCTAssertEqual(busy.reports, ["snippet: long snippet typed, the clipboard is busy"])
        XCTAssertEqual(held.pauses, ClipboardListener.openRetries, "the open was not retried as the listener's")

        let refusing = FakeSnippetClipboard(content: .text("before"))
        refusing.failWrites = 1
        let failed = Rig(json: Self.longJSON, clipboard: refusing)
        failed.type(";lg")
        failed.recorder.runPending()
        XCTAssertEqual(failed.summaries.last?.text, Self.longText)
        XCTAssertEqual(refusing.writes.last, .text("before"), "the previous clip was not put back after a failed write")
        XCTAssertTrue(failed.delayed.delays.isEmpty, "a restore was scheduled for a paste that never happened")
        XCTAssertEqual(failed.reports, ["snippet: long snippet typed, the clipboard write failed"])
    }

    /// Supervisor D2: a clip a password manager marked private (any privacy marker, or an ignored owner, the listener's
    /// rules) is never read, not even to put it back: the long snippet is typed, with zero data reads on the source and
    /// no write. A Can* format holding a non-zero DWORD does not conceal, so that clip is pasted over and restored.
    func testAConcealedClipboardMakesALongSnippetTypeWithNoDataRead() {
        let cases: [(String, (FakeSnippetClipboard) -> Void)] = [
            ("exclude", { $0.markers = [ClipboardListener.excludeFormat] }),
            ("viewer ignore", { $0.markers = [ClipboardListener.viewerIgnoreFormat] }),
            ("history 0", {
                $0.markers = [ClipboardListener.canIncludeInHistoryFormat]
                $0.dwords = [ClipboardListener.canIncludeInHistoryFormat: 0]
            }),
            ("cloud, no DWORD", { $0.markers = [ClipboardListener.canUploadToCloudFormat] }),
            ("ignored owner", { $0.owner = #"C:\Program Files\KeePassXC\KeePassXC.exe"# }),
        ]
        for (name, conceal) in cases {
            let clipboard = FakeSnippetClipboard(content: .text("secret"))
            conceal(clipboard)
            let rig = Rig(json: Self.longJSON, clipboard: clipboard)
            rig.type(";lg")
            rig.recorder.runPending()
            XCTAssertEqual(rig.summaries.last?.text, Self.longText, "\(name): the long snippet was not typed")
            XCTAssertEqual(rig.summaries.last?.pastes, 0, name)
            XCTAssertEqual(clipboard.dataReads, 0, "\(name): a concealed clip was read")
            XCTAssertTrue(clipboard.writes.isEmpty, "\(name): a concealed clip was replaced")
            XCTAssertTrue(rig.delayed.delays.isEmpty, name)
            XCTAssertEqual(rig.reports, ["snippet: long snippet typed, the clipboard holds a private clip"], name)
            XCTAssertEqual(clipboard.opens, clipboard.closes, name)
        }

        let allowed = FakeSnippetClipboard(content: .text("before"))
        allowed.markers = [ClipboardListener.canIncludeInHistoryFormat]
        allowed.dwords = [ClipboardListener.canIncludeInHistoryFormat: 1]
        allowed.owner = #"C:\Windows\notepad.exe"#
        let rig = Rig(json: Self.longJSON, clipboard: allowed)
        rig.type(";lg")
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.pastes, 1, "a clip that allows history was treated as private")
        rig.delayed.runAll()
        XCTAssertEqual(allowed.writes.last, .text("before"))
    }

    // MARK: - #2603 (QA q1594): rich and huge clips are never pasted over; the privacy rules agree

    static let richReport = "snippet: long snippet typed, the clipboard holds formats Prosper cannot put back"

    /// n1: every format of a plain text or file clip, and each marker format, is restorable; any other format is not
    /// (CF_BITMAP, CF_DIB, CF_ENHMETAFILE, a private format, RTF, HTML, an Excel range, Explorer's shell formats, a
    /// registered format whose name did not read), and one such format among restorable ones makes the clip
    /// unrestorable. OLE's "DataObject" and "Ole Private Data" are restorable (supervisor on #2603).
    func testOnlyPlainTextFileAndMarkerFormatsAreRestorable() {
        for number: UInt32 in [1, 7, 13, 15, 16] {
            XCTAssertTrue(WindowsSnippetKeyboard.onlyRestorableFormats([.number(number)]), "format \(number)")
        }
        for name in [ClipboardListener.excludeFormat, ClipboardListener.viewerIgnoreFormat,
                     ClipboardListener.canIncludeInHistoryFormat, ClipboardListener.canUploadToCloudFormat,
                     "DataObject", "Ole Private Data"] {
            XCTAssertTrue(WindowsSnippetKeyboard.onlyRestorableFormats([.registered(name)]), name)
        }
        XCTAssertTrue(WindowsSnippetKeyboard.onlyRestorableFormats([]))
        for number: UInt32 in [2, 8, 14, 17, 0x0200, 0xC123] {
            XCTAssertFalse(WindowsSnippetKeyboard.onlyRestorableFormats([.number(number)]), "format \(number)")
        }
        for name in ["Rich Text Format", "HTML Format", "XML Spreadsheet", "Biff12", "Shell IDList Array",
                     "Preferred DropEffect", "FileNameW", "PNG", ""] {
            XCTAssertFalse(WindowsSnippetKeyboard.onlyRestorableFormats([.registered(name)]), name)
        }
        XCTAssertFalse(WindowsSnippetKeyboard.onlyRestorableFormats([.number(13), .number(1), .registered("HTML Format")]),
                       "one rich format among plain ones was restorable")
    }

    /// n1: a copied Word paragraph, Excel range or image is never replaced by a long snippet (it would come back as
    /// plain text, or not at all): the snippet is typed, with no content read and no write. A listing that fails types
    /// it too. A plain text clip that also carries an allowing Can* format still pastes (the existing D2 row).
    func testARichClipboardMakesALongSnippetTypeAndIsNeverReplaced() {
        let cases: [(String, ClipboardContent, [ClipboardFormatEntry])] = [
            ("word", .text("para"), [.registered("Rich Text Format"), .registered("HTML Format")]),
            ("excel", .text("1\t2"), [.registered("XML Spreadsheet"), .registered("Biff12"), .number(14)]),
            ("image beside text", .text("caption"), [.number(8)]),
            ("files with shell formats", .files([#"C:\Users\example\a.txt"#]), [.registered("Shell IDList Array")]),
            ("unnamed registered", .text("x"), [.number(0xC123)]),
            ("image", .image(png: Data([1]), dib: [1]), []),
        ]
        for (name, content, extra) in cases {
            let clipboard = FakeSnippetClipboard(content: content)
            clipboard.extraFormats = extra
            let rig = Rig(json: Self.longJSON, clipboard: clipboard)
            rig.type(";lg")
            rig.recorder.runPending()
            XCTAssertEqual(rig.summaries.last?.text, Self.longText, "\(name): the long snippet was not typed")
            XCTAssertEqual(rig.summaries.last?.pastes, 0, name)
            XCTAssertEqual(clipboard.formatLists, 1, name)
            XCTAssertEqual(clipboard.dataReads, 0, "\(name): the clip was read though it cannot be put back")
            XCTAssertTrue(clipboard.writes.isEmpty, "\(name): a rich clip was replaced")
            XCTAssertTrue(rig.delayed.delays.isEmpty, name)
            XCTAssertEqual(rig.reports, [Self.richReport], name)
            XCTAssertEqual(clipboard.opens, clipboard.closes, name)
        }

        let failing = FakeSnippetClipboard(content: .text("before"))
        failing.listFails = true
        let rig = Rig(json: Self.longJSON, clipboard: failing)
        rig.type(";lg")
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.text, Self.longText)
        XCTAssertEqual(failing.dataReads, 0)
        XCTAssertTrue(failing.writes.isEmpty, "a clip whose formats did not list was replaced")
        XCTAssertEqual(rig.reports, ["snippet: long snippet typed, the clipboard formats did not list"])
    }

    /// Supervisor on #2603: an OLE plain-text copy (text plus "DataObject" and "Ole Private Data", as modern Notepad puts
    /// it) pastes and is restored; the same with "HTML Format" beside it is typed and never replaced.
    func testAnOLEPlainTextCopyPastesAndOneWithHTMLTypes() {
        let ole: [ClipboardFormatEntry] = [.registered("DataObject"), .registered("Ole Private Data")]
        let plain = FakeSnippetClipboard(content: .text("before"))
        plain.extraFormats = ole
        let pasted = Rig(json: Self.longJSON, clipboard: plain)
        pasted.type(";lg")
        pasted.recorder.runPending()
        XCTAssertEqual(pasted.summaries.last?.pastes, 1, "an OLE plain-text copy was not pasted over")
        XCTAssertEqual(pasted.summaries.last?.text, "")
        XCTAssertEqual(plain.writes.first, .text(Self.longText))
        pasted.delayed.runAll()
        XCTAssertEqual(plain.writes.count, 2)
        XCTAssertEqual(plain.writes.last, .text("before"), "the OLE plain-text copy was not put back")
        XCTAssertEqual(pasted.reports, [])

        let html = FakeSnippetClipboard(content: .text("before"))
        html.extraFormats = ole + [.registered("HTML Format")]
        let typed = Rig(json: Self.longJSON, clipboard: html)
        typed.type(";lg")
        typed.recorder.runPending()
        XCTAssertEqual(typed.summaries.last?.text, Self.longText, "a copy with HTML Format was not typed")
        XCTAssertEqual(typed.summaries.last?.pastes, 0)
        XCTAssertTrue(html.writes.isEmpty, "a copy with HTML Format was replaced")
        XCTAssertEqual(html.dataReads, 0)
        XCTAssertEqual(typed.reports, [Self.richReport])
    }

    /// n2: a CF_UNICODETEXT over the listener's `maxTextUnits` (its GlobalSize / 2) is never decoded on the main queue
    /// and never replaced: the long snippet is typed. At the cap it is decoded and put back.
    func testAClipboardTextOverTheCapMakesALongSnippetTypeWithNoDecode() {
        let cap = ClipboardListener.maxTextUnits
        let huge = FakeSnippetClipboard(content: .text("before"))
        huge.textBytesOverride = (cap + 1) * 2
        let rig = Rig(json: Self.longJSON, clipboard: huge)
        rig.type(";lg")
        rig.recorder.runPending()
        XCTAssertEqual(rig.summaries.last?.text, Self.longText, "the long snippet was not typed over a huge clip")
        XCTAssertEqual(rig.summaries.last?.pastes, 0)
        XCTAssertEqual(huge.textDecodes, 0, "a huge clip was decoded")
        XCTAssertTrue(huge.writes.isEmpty, "a huge clip was replaced")
        XCTAssertEqual(rig.reports, ["snippet: long snippet typed, the clipboard text is too long to put back"])

        let atCap = FakeSnippetClipboard(content: .text("before"))
        atCap.textBytesOverride = cap * 2 + 1
        XCTAssertEqual(WindowsSnippetKeyboard.savedContent(atCap), .restorable(.text("before")))
        XCTAssertEqual(atCap.textDecodes, 1)
        let over = FakeSnippetClipboard(content: .text("before"))
        over.textBytesOverride = cap * 2 + 2
        XCTAssertEqual(WindowsSnippetKeyboard.savedContent(over), .textTooLong)
        XCTAssertEqual(over.textDecodes, 0)
    }

    /// n5: until the two are one rule, the long paste's `isConcealed` and the listener's privacy rule (its markers, and
    /// what its public `clipboardDidUpdate` decides) agree over the same fake clips.
    func testTheLongPastePrivacyRuleAgreesWithTheListeners() throws {
        let history = ClipboardListener.canIncludeInHistoryFormat, cloud = ClipboardListener.canUploadToCloudFormat
        let cases: [(String, Set<String>, [String: UInt32], String?)] = [
            ("plain", [], [:], nil),
            ("exclude", [ClipboardListener.excludeFormat], [:], nil),
            ("viewer ignore", [ClipboardListener.viewerIgnoreFormat], [:], nil),
            ("history 0", [history], [history: 0], nil),
            ("history 1", [history], [history: 1], nil),
            ("history, no DWORD", [history], [:], nil),
            ("cloud 0", [cloud], [cloud: 0], nil),
            ("cloud 1", [cloud], [cloud: 1], nil),
            ("cloud, no DWORD", [cloud], [:], nil),
            ("history 1, cloud 0", [history, cloud], [history: 1, cloud: 0], nil),
            ("both 1", [history, cloud], [history: 1, cloud: 1], nil),
            ("ignored owner", [], [:], #"C:\Program Files\KeePassXC\KeePassXC.exe"#),
            ("ignored owner, upper case", [], [:], #"C:\Program Files\Bitwarden\BITWARDEN.EXE"#),
            ("ignored owner, history 1", [history], [history: 1], #"C:\Program Files\KeePass\KeePass.exe"#),
            ("other owner", [], [:], #"C:\Windows\notepad.exe"#),
        ]
        var concealedCount = 0
        for (index, (name, markers, dwords, owner)) in cases.enumerated() {
            let clipboard = FakeSnippetClipboard(content: .text("clip \(index)"))
            clipboard.markers = markers
            clipboard.dwords = dwords
            clipboard.owner = owner
            let concealed = WindowsSnippetKeyboard.isConcealed(clipboard)
            if concealed { concealedCount += 1 }
            let store = ClipboardStore(dir: try tempFolder("agree\(index)"),
                                       keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                       maxItems: { 500 })
            let listener = ClipboardListener(source: clipboard, store: store)
            XCTAssertEqual(ClipboardCapture.isConcealed(listener.privacyMarkers()), concealed,
                           "\(name): the listener's markers disagree")
            XCTAssertTrue(listener.start(), name)
            clipboard.sequence += 1
            let decision = listener.clipboardDidUpdate()
            XCTAssertTrue(decision != nil, "\(name): the listener read nothing")
            XCTAssertEqual(decision?.kind == nil, concealed, "\(name): the listener's decision disagrees")
        }
        XCTAssertEqual(concealedCount, 10, "the cases no longer cover both answers as written")
    }

    /// #2603: main.swift passes the loop window to the live keyboard, so the long paste is wired (Windows-only code, so
    /// its source is checked).
    func testTheShellWiresTheLoopWindowAsTheClipboardOwner() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources").appendingPathComponent("ProsperWin")
            .appendingPathComponent("main.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines.filter { $0.contains("WindowsSnippetKeyboard.live(") },
                       ["guard let keyboard = WindowsSnippetKeyboard.live(clipboardOwner: owner) else { return nil }"])
        XCTAssertEqual(lines.filter { $0.contains("startSnippets(") },
                       ["func startSnippets(owner: Int, settings: WindowsSettings) -> KeyboardHookRouter? {",
                        "let snippets = MainActor.assumeIsolated { startSnippets(owner: owner, settings: settings) }"])
        XCTAssertTrue(lines.contains("let owner = Int(bitPattern: loop.hwnd)"), "the loop window is not the owner")
    }

    /// q1580 n1 still holds for a paste: a key through between the fire and the job drops it before the clipboard is
    /// touched.
    func testADroppedLongSnippetNeverTouchesTheClipboard() throws {
        let clipboard = FakeSnippetClipboard(content: .text("before"))
        let rig = Rig(json: Self.longJSON, clipboard: clipboard)
        let posted = PostedWork()
        let handoff = HookHandoff(router: rig.router, waitLimit: 0.05, post: { posted.add($0) })
        XCTAssertEqual(try typeThrough(handoff, ";lg", posted: posted).last, .answered(true))
        XCTAssertEqual(try decideOffMain(handoff, SnippetKeyEvent(virtualKey: 0x58, typed: "x"), posted: posted,
                                         runWork: false), .timedOut)
        posted.runAll()
        rig.recorder.runPending()
        XCTAssertEqual(clipboard.opens, 0)
        XCTAssertEqual(rig.reports, [Self.droppedForKeyThrough])
    }

    /// QA q1586 n3: the router wires the focus key diagnostic to the keyboard's report, through the main queue.
    func testTheRouterWiresTheFocusKeyDiagnosticToTheKeyboardReport() {
        let rig = Rig()
        UIAutomationFocus.keyDiagnostic.report("snippet: diagnostic line")
        let deadline = Date().addingTimeInterval(3)
        while rig.reports.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(rig.reports, ["snippet: diagnostic line"])
    }

    /// The hook is installed and pumps its messages on a thread of its own, never the caller's (the loop thread), and
    /// removes it there once its loop ends.
    func testHookThreadInstallsAndLoopsOffTheCallersThread() {
        let record = ThreadRecord()
        let quit = DispatchSemaphore(value: 0)
        let (thread, started) = HookThread.start(timeout: 5, install: {
            record.mark("install")
            return HookThread.Started(installed: true, error: 0, threadId: 7)
        }, loop: {
            record.mark("loop")
            _ = quit.wait(timeout: .now() + 2)
        }, remove: {
            record.mark("remove")
        })
        XCTAssertEqual(started, HookThread.Started(installed: true, error: 0, threadId: 7))
        XCTAssertEqual(record.onMain("install"), false, "the hook was installed on the caller's thread")
        quit.signal()
        XCTAssertTrue(thread.waitForExit(timeout: 5))
        XCTAssertEqual(record.names, ["install", "loop", "remove"])
        XCTAssertEqual(record.onMain("loop"), false)
        XCTAssertTrue(record.sameThread("install", "remove"), "removed on another thread than it was installed on")
    }

    func testARefusedHookThreadNeitherLoopsNorRemoves() {
        let record = ThreadRecord()
        let (thread, started) = HookThread.start(timeout: 5, install: {
            record.mark("install")
            return HookThread.Started(installed: false, error: 5, threadId: 7)
        }, loop: { record.mark("loop") }, remove: { record.mark("remove") })
        XCTAssertEqual(started?.installed, false)
        XCTAssertEqual(started?.error, 5)
        XCTAssertTrue(thread.waitForExit(timeout: 5))
        XCTAssertEqual(record.names, ["install"])
    }

    /// A hook thread that answers after `start` gave up removes its hook at once instead of running unstoppable.
    func testAnAbandonedHookThreadRemovesItsHookWithoutLooping() {
        let record = ThreadRecord()
        let release = DispatchSemaphore(value: 0)
        let (thread, started) = HookThread.start(timeout: 0.05, install: {
            _ = release.wait(timeout: .now() + 2)
            record.mark("install")
            return HookThread.Started(installed: true, error: 0, threadId: 7)
        }, loop: { record.mark("loop") }, remove: { record.mark("remove") })
        XCTAssertTrue(started == nil, "start did not give up on a thread that did not answer")
        release.signal()
        XCTAssertTrue(thread.waitForExit(timeout: 5))
        XCTAssertEqual(record.names, ["install", "remove"])
    }

    // MARK: - Process facts per window (QA q1576 n4)

    func testProcessFactsAreKeptPerWindowAndPidAndFailuresAreAskedAgain() {
        let cache = ProcessFactsCache()
        let good = ProcessFactsCache.Facts(opened: true, exe: "notepad.exe", elevated: false)
        var loads = 0
        func read(_ window: UInt, _ pid: UInt32, _ facts: ProcessFactsCache.Facts = good) -> ProcessFactsCache.Facts {
            cache.facts(window: window, pid: pid) {
                loads += 1
                return facts
            }
        }
        XCTAssertEqual(read(0x10, 100), good)
        XCTAssertEqual(read(0x10, 100), good)
        XCTAssertEqual(loads, 1, "the same window and pid opened the process again")
        _ = read(0x20, 100)
        XCTAssertEqual(loads, 2, "another window used the kept facts")
        _ = read(0x20, 200)
        XCTAssertEqual(loads, 3, "another pid used the kept facts")

        let closed = ProcessFactsCache.Facts(opened: false, exe: nil, elevated: nil)
        XCTAssertEqual(read(0x30, 300, closed), closed)
        XCTAssertEqual(read(0x30, 300, closed), closed)
        XCTAssertEqual(loads, 5, "a process that did not open was kept")
        let silent = ProcessFactsCache.Facts(opened: true, exe: "app.exe", elevated: nil)
        _ = read(0x40, 400, silent)
        _ = read(0x40, 400, silent)
        XCTAssertEqual(loads, 7, "a token that did not answer was kept")
        XCTAssertEqual(read(0x40, 400), good, "a later complete answer was not taken")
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
        XCTAssertEqual(SecureFocus.defaultIgnoredExes, ["windowsterminal.exe", "conhost.exe", "openconsole.exe",
                                                        "prosper.exe"])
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

    /// #2598 (QA q1583 n5): a keyword typed into Prosper's own popup edit (Prosper.exe in front, a plain edit field)
    /// is not expanded, by the shipped list, whatever the path's case.
    func testKeywordInProsperExeDoesNotExpand() {
        let rig = Rig()
        rig.reading.exeName = "notepad.exe"
        XCTAssertEqual(rig.type(";st").last, true, "the rig expands in a plain field")
        rig.reading.exeName = "prosper.exe"
        XCTAssertEqual(rig.type(";st").last, false, "expanded in Prosper's own popup")
        XCTAssertTrue(WindowsSnippetPreferences().ignoresApp(#"C:\Program Files\Prosper\Prosper.exe"#))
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

    /// Runs `handoff.decide` on another thread, in the hook thread's role. With `runWork` the main-queue work it posts
    /// is run here, on the main thread, as the main queue would; without, the work is left posted (a busy main queue).
    private func decideOffMain(_ handoff: HookHandoff, _ event: SnippetKeyEvent, posted: PostedWork,
                               runWork: Bool) throws -> HookHandoff.Decision {
        let box = DecisionBox()
        DispatchQueue.global().async { box.set(handoff.decide(event)) }
        let deadline = Date().addingTimeInterval(5)
        if runWork {
            while posted.count == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
            posted.runAll()
        }
        while box.value == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        return try XCTUnwrap(box.value, "decide did not return within 5 s")
    }
}

/// The handoff's `post` seam in tests: keeps the work until `runAll`, which runs it in order on the calling thread.
final class PostedWork: @unchecked Sendable {
    private let lock = NSLock()
    private var work: [@Sendable () -> Void] = []

    func add(_ item: @escaping @Sendable () -> Void) {
        lock.lock()
        work.append(item)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return work.count
    }

    func runAll() {
        lock.lock()
        let items = work
        work = []
        lock.unlock()
        for item in items { item() }
    }
}

/// One decision handed back from another thread.
final class DecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: HookHandoff.Decision?

    func set(_ decision: HookHandoff.Decision) {
        lock.lock()
        stored = decision
        lock.unlock()
    }

    var value: HookHandoff.Decision? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// A duration handed back from another thread.
final class ElapsedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TimeInterval?

    func set(_ seconds: TimeInterval) {
        lock.lock()
        stored = seconds
        lock.unlock()
    }

    var value: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// #2599: the keyboard's `scheduleAfter` seam in tests: keeps each delay and its work until `runAll`.
@MainActor
final class DelayedWork {
    private(set) var delays: [TimeInterval] = []
    private var work: [@MainActor @Sendable () -> Void] = []

    func add(_ delay: TimeInterval, _ item: @escaping @MainActor @Sendable () -> Void) {
        delays.append(delay)
        work.append(item)
    }

    func runAll() {
        let items = work
        work = []
        for item in items { item() }
    }
}

/// #2599: a fake clipboard for the long paste (no real clipboard is touched). `content` is what is on it; every
/// `write` moves the sequence number and starts a new `formats` entry, which `setData` fills with the names that set.
final class FakeSnippetClipboard: ClipboardSource, ClipboardFormatListing {
    var content: ClipboardContent?
    /// #2603 n1: formats listed after the content's own and the markers (a rich clip's RTF, an image's CF_DIB).
    var extraFormats: [ClipboardFormatEntry] = []
    /// #2603 n1: the listing fails (EnumClipboardFormats with a last error).
    var listFails = false
    private(set) var formatLists = 0
    /// #2603 n2: CF_UNICODETEXT's GlobalSize when set; else the text's UTF-16 size with its NUL.
    var textBytesOverride: Int?
    /// #2603 n2: CF_UNICODETEXT decodes (`text(maxUnits:)` calls).
    private(set) var textDecodes = 0
    var sequence = 100
    /// Names whose setData fails.
    var failing: Set<String> = []
    /// How many of the next opens fail.
    var refusals = 0
    /// How many of the next writes fail (after emptying the clipboard, as EmptyClipboard would).
    var failWrites = 0
    private(set) var writes: [ClipboardContent] = []
    private(set) var formats: [[String]] = []
    private(set) var opens = 0
    private(set) var closes = 0
    private(set) var pauses = 0

    init(content: ClipboardContent?) {
        self.content = content
    }

    func sequenceNumber() -> Int { sequence }
    func addListener() -> Bool { true }
    func removeListener() {}

    func open() -> Bool {
        if refusals > 0 {
            refusals -= 1
            return false
        }
        opens += 1
        return true
    }

    func close() { closes += 1 }
    /// D2: the registered formats present, their DWORDs, and the owner exe.
    var markers: Set<String> = []
    var dwords: [String: UInt32] = [:]
    var owner: String?
    /// D2: content reads (CF_HDROP, CF_UNICODETEXT size or text); a concealed clip must see none.
    private(set) var dataReads = 0

    func hasFormat(named name: String) -> Bool { markers.contains(name) }
    func dword(named name: String) -> UInt32? { dwords[name] }
    func ownerExeName() -> String? { owner }

    func files() -> [String] {
        dataReads += 1
        if case let .files(paths)? = content { return paths }
        return []
    }

    func textByteCount() -> Int? {
        dataReads += 1
        if case let .text(text)? = content { return textBytesOverride ?? (text.utf16.count + 1) * 2 }
        return nil
    }

    func text(maxUnits: Int) -> String? {
        dataReads += 1
        textDecodes += 1
        guard case let .text(text)? = content else { return nil }
        return String(decoding: Array(text.utf16.prefix(maxUnits)), as: UTF16.self)
    }

    func write(_ content: ClipboardContent) -> Bool {
        writes.append(content)
        formats.append([])
        sequence += 1
        if failWrites > 0 {
            failWrites -= 1
            self.content = nil
            return false
        }
        self.content = content
        return true
    }

    func setData(named name: String, bytes: [UInt8]) -> Bool {
        guard !failing.contains(name) else { return false }
        if !formats.isEmpty { formats[formats.count - 1].append(name) }
        return true
    }

    func pause(milliseconds: Int) { pauses += 1 }

    /// #2603 n1: what EnumClipboardFormats would list: plain text as CF_UNICODETEXT with the three formats Windows
    /// synthesizes from it, a file list as CF_HDROP, then the marker formats by name, then `extraFormats`.
    func formatsPresent() -> [ClipboardFormatEntry]? {
        formatLists += 1
        guard !listFails else { return nil }
        var listed: [ClipboardFormatEntry] = []
        switch content {
        case .text?: listed = [.number(13), .number(1), .number(16), .number(7)]
        case .files?: listed = [.number(15)]
        case .image?: listed = [.registered(ClipboardImages.pngFormatName), .number(8)]
        case nil: break
        }
        return listed + markers.sorted().map(ClipboardFormatEntry.registered) + extraFormats
    }
}

/// Which step ran, in order, whether on the main thread, and on which thread.
final class ThreadRecord: @unchecked Sendable {
    private struct Entry {
        var name: String
        var onMain: Bool
        var thread: ObjectIdentifier
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func mark(_ name: String) {
        let entry = Entry(name: name, onMain: Thread.isMainThread, thread: ObjectIdentifier(Thread.current))
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    private var snapshot: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var names: [String] { snapshot.map(\.name) }

    func onMain(_ name: String) -> Bool? { snapshot.first { $0.name == name }?.onMain }

    func sameThread(_ first: String, _ second: String) -> Bool {
        let all = snapshot
        guard let a = all.first(where: { $0.name == first }), let b = all.first(where: { $0.name == second }) else {
            return false
        }
        return a.thread == b.thread
    }
}

extension SnippetExpansionTests.Rig {
    var expanderBuffer: String { router.expander.buffer }
}
