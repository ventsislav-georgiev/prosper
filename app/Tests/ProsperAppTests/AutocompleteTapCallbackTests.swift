import ProsperSnippets
import AppKit
import XCTest

@testable import ProsperApp
import ProsperCore

/// #2361: the key tap's callback returns its swallow decision without waiting on a
/// cross-process AX read. Drives `handle` (what the tap callback calls) with a slow
/// fake caret reader and a capturing `afterTap`; the captured work is never run, so
/// nothing here reads AX, posts an event or touches the frontmost app.
@MainActor
final class AutocompleteTapCallbackTests: XCTestCase {
    private static let kTab: Int64 = 48
    private static let kRightArrow: Int64 = 124
    private static let kBacktick: Int64 = 50
    private static let kPeriod: Int64 = 47

    private var savedReader: (@MainActor () -> CaretContext?)!
    private var savedAfterTap: (@MainActor (@escaping @MainActor @Sendable () -> Void) -> Void)!
    private var savedEnabled = false
    private var hops: [@MainActor @Sendable () -> Void] = []
    private var reads = 0

    override func setUp() async throws {
        useSnippetsSeams()   // #2702: the expander reads the app's snippet switches and tap queue through ProsperSnippets' seams
        savedReader = AutocompleteEngine.caretReader
        savedAfterTap = AutocompleteEngine.afterTap
        savedEnabled = Preferences.autocompleteEnabled
        Preferences.autocompleteEnabled = true
        hops = []
        reads = 0
        // The fake a busy app looks like: 200 ms per read.
        AutocompleteEngine.caretReader = { [unowned self] in
            self.reads += 1
            Thread.sleep(forTimeInterval: 0.2)
            return nil
        }
        AutocompleteEngine.afterTap = { [unowned self] work in self.hops.append(work) }
    }

    override func tearDown() async throws {
        AutocompleteEngine.caretReader = savedReader
        AutocompleteEngine.afterTap = savedAfterTap
        Preferences.autocompleteEnabled = savedEnabled
        hops = []
    }

    /// One keyDown through `handle`, timed. Returns (swallowed, milliseconds).
    private func press(_ engine: AutocompleteEngine, _ keyCode: Int64,
                       option: Bool = false, control: Bool = false) -> (Bool, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let swallow = engine.handle(
            type: .keyDown, keyCode: keyCode, optionHeld: option, controlHeld: control,
            commandHeld: false, shiftHeld: false, fnHeld: false, typed: "")
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return (swallow, ms)
    }

    /// Before #2361 Ctrl+` ran refreshSuggestion inside the callback: one caret read,
    /// so this call took >= 200 ms with this reader. Now it returns at once.
    func testRetriggerReturnsBeforeASlowCaretRead() {
        let engine = AutocompleteEngine()
        let (swallow, ms) = press(engine, Self.kBacktick, control: true)
        XCTAssertTrue(swallow, "Ctrl+` is still swallowed")
        XCTAssertLessThan(ms, 50, "tap callback waited on the caret read: \(ms) ms")
        XCTAssertEqual(reads, 0, "no AX read inside the callback")
        XCTAssertEqual(hops.count, 1, "the refresh runs after the callback")
    }

    /// Ctrl+` and ⌥. pressed again before the queued refresh ran ask once.
    func testRetriggerPressesCoalesceIntoOneHop() {
        let engine = AutocompleteEngine()
        XCTAssertTrue(press(engine, Self.kBacktick, control: true).0)
        XCTAssertTrue(press(engine, Self.kPeriod, option: true).0, "⌥. is still swallowed")
        XCTAssertTrue(press(engine, Self.kBacktick, control: true).0)
        XCTAssertEqual(hops.count, 1)
        XCTAssertEqual(reads, 0)
    }

    /// → with a live ghost: swallowed at once, the accept (AX re-read + insertion)
    /// queued, the ghost untouched until that work runs.
    func testAcceptKeySwallowsAndDefersTheAccept() {
        let engine = AutocompleteEngine()
        engine.currentSuggestion = " world"
        let (swallow, ms) = press(engine, Self.kRightArrow)
        XCTAssertTrue(swallow, "→ over a ghost is still swallowed")
        XCTAssertLessThan(ms, 50, "tap callback waited: \(ms) ms")
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(hops.count, 1)
        XCTAssertTrue(engine.currentSuggestion == " world", "the accept did not run inside the callback")
    }

    /// The pass-through accept-key branches are unchanged: ⌥Tab over a ghost and →
    /// with no ghost reach the app and queue no accept: only the panel hides (#2514), one per key.
    func testAcceptKeysWithoutAnAcceptStillPassThrough() {
        let engine = AutocompleteEngine()
        engine.currentSuggestion = " world"
        XCTAssertFalse(press(engine, Self.kTab, option: true).0, "⌥Tab delivers a literal Tab")
        XCTAssertTrue(engine.currentSuggestion == nil, "⌥Tab hides the ghost")
        XCTAssertFalse(press(engine, Self.kRightArrow).0, "→ with no ghost moves the caret")
        XCTAssertEqual(hops.count, 2, "one queued panel hide per key, no accept")
        XCTAssertEqual(engine.panelHidePasses, 0)
        runHops()
        XCTAssertEqual(engine.panelHidePasses, 2, "the queued work was the two hides")
        XCTAssertTrue(engine.currentSuggestion == nil)
        XCTAssertEqual(reads, 0)
    }

    /// The production hop runs the work after the caller returned, not inline.
    func testLiveAfterTapRunsTheWorkAfterTheCallerReturns() {
        final class Flag: @unchecked Sendable { var ran = false }
        let flag = Flag()
        let done = expectation(description: "hop ran")
        savedAfterTap {
            flag.ran = true
            done.fulfill()
        }
        XCTAssertFalse(flag.ran, "afterTap ran the work inside the callback")
        wait(for: [done], timeout: 5)
        XCTAssertTrue(flag.ran)
    }

    /// The caret reads that remain on main are bounded: every read on the focused
    /// field carries a short AX messaging timeout instead of the system default.
    func testCaretReadsCarryAShortMessagingTimeout() throws {
        XCTAssertGreaterThan(AXCaret.messagingTimeout, 0, "0 restores the system default (seconds)")
        XCTAssertLessThanOrEqual(AXCaret.messagingTimeout, 0.5)
        let src = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Autocomplete/AXCaret.swift")
        let text = try String(contentsOf: src, encoding: .utf8)
        let copy = "guard let focused = copyElement(systemWide, kAXFocusedUIElementAttribute) else {\n            return nil\n        }\n"
        let set = "AXUIElementSetMessagingTimeout(focused, messagingTimeout)"
        guard let copyAt = text.range(of: copy), let setAt = text.range(of: set) else {
            return XCTFail("the focused-element read or its timeout is gone")
        }
        // Set right after the element is copied, before any read on it.
        let between = text[copyAt.upperBound..<setAt.lowerBound]
        XCTAssertFalse(between.contains("copy"), "a read on the field runs before the timeout is set")
        XCTAssertEqual(text.components(separatedBy: set).count - 1, 1)
        // #2370: the system-wide read is bounded too, and before the focused-element copy.
        let wide = "AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)"
        XCTAssertEqual(text.components(separatedBy: wide).count - 1, 1)
        guard let wideAt = text.range(of: wide) else { return XCTFail("the system-wide timeout is gone") }
        XCTAssertTrue(wideAt.upperBound <= copyAt.lowerBound, "the system-wide timeout comes after the focused-element copy")
    }

    // MARK: - #2514: the callback decides; panel hides, app opens and the Text Replacements read run after it

    /// The floored steps of tap.key, in callback order.
    static let tapSteps: Set<String> = ["tap.key.hyper", "tap.key.front", "tap.key.rules", "tap.key.snippet"]

    /// The op names written to `perf` that start with "tap.key.", in order.
    private func tapOpNames(_ perf: PerfStore) -> [String] {
        perf.flush()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: perf.dir.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }.sorted()
        return files.flatMap { f -> [String] in
            let text = (try? String(contentsOf: perf.dir.appending(path: f), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                guard o?["type"] as? String == "op", let n = o?["op"] as? String, n.hasPrefix("tap.key.") else { return nil }
                return n
            }
        }
    }

    private func runHops() {
        let work = hops
        hops = []
        for w in work { w() }
    }

    /// The parts that stay in the callback (they decide the swallow) are floored steps of their own, recorded in the
    /// callback's order, so the next perf tick names the slow one.
    func testTapStepsAreFlooredAndRecordedInCallbackOrder() {
        XCTAssertTrue(Self.tapSteps.isSubset(of: PerfRecorder.flooredOps))
        XCTAssertEqual(PerfRecorder.flooredOps.filter { $0.hasPrefix("tap.key.") }, Self.tapSteps)
        XCTAssertTrue(Self.tapSteps.allSatisfy(PerfDiagnostics.isOpName))
        let perf = PerfStore(dir: tempDir())
        PerfRecorder.sink = perf
        PerfRecorder.floorForTests = 0
        defer { PerfRecorder.sink = nil; PerfRecorder.floorForTests = nil }
        let engine = AutocompleteEngine()
        XCTAssertEqual(AutocompleteEngine.hyperPrePass(type: .keyDown, keyCode: 0, flags: [], isRepeat: false), .pass)
        _ = press(engine, 0)
        XCTAssertEqual(tapOpNames(perf), ["tap.key.hyper", "tap.key.front", "tap.key.rules", "tap.key.snippet"])
    }

    /// Esc over a ghost: the ghost state is gone when the callback returns (the next key decides against it), the
    /// panels' orderOut runs only after it.
    func testEscClearsTheGhostAtOnceAndHidesThePanelsAfterTheCallback() {
        let engine = AutocompleteEngine()
        engine.currentSuggestion = " world"
        XCTAssertFalse(press(engine, 53).0, "Esc still reaches the app")
        XCTAssertTrue(engine.currentSuggestion == nil, "the ghost state is cleared inside the callback")
        XCTAssertEqual(engine.panelHidePasses, 0, "a panel was hidden inside the callback")
        XCTAssertGreaterThan(hops.count, 0)
        runHops()
        XCTAssertGreaterThan(engine.panelHidePasses, 0, "the queued hide ran")
    }

    /// A click through the tap queues the hides; the same click outside the tap (no callback) hides at once.
    func testClickInTheTapHidesThePanelsAfterTheCallback() {
        let saved = Preferences.dismissOverlaysOnClick
        Preferences.dismissOverlaysOnClick = true
        defer { Preferences.dismissOverlaysOnClick = saved }
        let engine = AutocompleteEngine()
        engine.currentSuggestion = " world"
        engine.handleMouseDownInTap()
        XCTAssertTrue(engine.currentSuggestion == nil)
        XCTAssertEqual(engine.panelHidePasses, 0, "a panel was hidden inside the callback")
        runHops()
        XCTAssertGreaterThan(engine.panelHidePasses, 0)
        let other = AutocompleteEngine()
        other.handleMouseDown()
        XCTAssertGreaterThan(other.panelHidePasses, 0, "outside the tap the hide stays synchronous")
        XCTAssertEqual(hops.count, 0)
    }

    /// A `launch` key rule: the key is swallowed in the callback, the app opens after it (keyboard and media rules).
    func testLaunchRuleSwallowsAndOpensTheAppAfterTheCallback() {
        final class Opened: @unchecked Sendable { var apps: [String] = [] }
        let opened = Opened()
        let savedLauncher = AutocompleteEngine.appLauncher
        AutocompleteEngine.appLauncher = { opened.apps.append($0) }
        let rules = ExtensionKeyRules.shared
        rules.removeRules(extensionID: "t2514")
        rules.setRules(extensionID: "t2514", json:
            #"[{ "from": "alt+1", "launch": "/Applications/Example.app" }, { "from": "media:PLAY", "launch": "/Applications/Other.app" }]"#)
        defer {
            rules.removeRules(extensionID: "t2514")
            AutocompleteEngine.appLauncher = savedLauncher
        }
        let engine = AutocompleteEngine()
        guard let chord = KeyChord(spec: "alt+1") else { return XCTFail("alt+1 does not parse") }
        XCTAssertTrue(press(engine, chord.keyCode, option: true).0, "the rule still swallows the key")
        XCTAssertTrue(engine.handleMedia(code: 16), "the media rule still swallows PLAY")
        XCTAssertEqual(opened.apps, [], "an app was opened inside the callback")
        runHops()
        XCTAssertEqual(opened.apps, ["/Applications/Example.app", "/Applications/Other.app"])
    }

    /// The 30 s Text Replacements re-read (NSSpellChecker XPC) is queued by a typed key, never made inside the
    /// callback; inside the window nothing is queued; once the queued work ran the new keyword is live.
    func testSnippetKeyQueuesTheStaleTextReplacementsRead() {
        final class State: @unchecked Sendable {
            var clock = Date(timeIntervalSince1970: 2_000_000)
            var dict = ["zq2514a": "A"]
            var reads = 0
        }
        let s = State()
        let savedRead = TextReplacements.read, savedNow = TextReplacements.now
        let keys = ["snippetsEnabled", "snippetsAutoExpand", "snippetsTextReplacements"]
        let savedPrefs = keys.map { Preferences.defaults.object(forKey: $0) }
        let expander = SnippetExpander.shared
        let savedExecute = expander.execute, savedPrompt = expander.prompt, savedSecure = expander.secureInputActive
        TextReplacements.now = { s.clock }
        TextReplacements.read = { s.reads += 1; return s.dict }
        Preferences.snippetsEnabled = true
        Preferences.snippetsAutoExpand = true
        Preferences.snippetsTextReplacements = true
        expander.execute = { _, _, _ in }          // never posts a key event
        expander.prompt = { _, _, _ in }           // never shows a panel
        expander.secureInputActive = { false }     // never reads the Mac's secure input state
        defer {
            TextReplacements.read = { [:] }
            TextReplacements.refresh()
            TextReplacements.read = savedRead
            TextReplacements.now = savedNow
            for (k, v) in zip(keys, savedPrefs) { Preferences.defaults.set(v, forKey: k) }
            expander.execute = savedExecute
            expander.prompt = savedPrompt
            expander.secureInputActive = savedSecure
        }
        func triggers() -> Set<String> { Set(expander.cachedKeywords.map(\.trigger)) }
        func type(_ keyCode: Int64, _ typed: String) -> Bool {
            expander.handle(keyCode: keyCode, typed: typed, controlHeld: false, optionHeld: false,
                            commandHeld: false, bundleId: nil)
        }
        TextReplacements.refresh()
        expander.refreshKeywordsIfNeeded()
        XCTAssertTrue(triggers().contains("zq2514a"))
        s.dict["zq2514b"] = "B"
        s.reads = 0
        _ = type(123, "")                          // ← clears the trigger buffer
        s.clock += TextReplacements.staleAfter - 1
        XCTAssertFalse(type(12, "q"))
        XCTAssertEqual(s.reads, 0)
        XCTAssertEqual(hops.count, 0, "inside the window nothing is queued")
        s.clock += 1
        XCTAssertFalse(type(12, "q"))
        XCTAssertEqual(s.reads, 0, "the stale read ran inside the callback")
        XCTAssertEqual(hops.count, 1, "the stale read is queued after the callback")
        XCTAssertFalse(triggers().contains("zq2514b"))
        runHops()
        XCTAssertGreaterThan(s.reads, 0)
        XCTAssertTrue(triggers().contains("zq2514b"), "the queued read rebuilt the keywords")
    }

    /// #2554: the first key after a snippet change (here a Text Replacements change another path read, which bumps
    /// the token like a snippet edit or a phone sync does) rebuilds the keywords inside the callback from what was
    /// read so far, without the NSSpellChecker re-read it used to make there; that re-read is queued after it, and a
    /// change it finds is live once the queued work ran.
    func testSnippetChangeRebuildsInTheCallbackAndQueuesTheTextReplacementsRead() {
        final class State: @unchecked Sendable {
            var clock = Date(timeIntervalSince1970: 3_000_000)
            var dict = ["zq2554a": "A"]
            var reads = 0
        }
        let s = State()
        let savedRead = TextReplacements.read, savedNow = TextReplacements.now
        let keys = ["snippetsEnabled", "snippetsAutoExpand", "snippetsTextReplacements"]
        let savedPrefs = keys.map { Preferences.defaults.object(forKey: $0) }
        let expander = SnippetExpander.shared
        let savedExecute = expander.execute, savedPrompt = expander.prompt, savedSecure = expander.secureInputActive
        TextReplacements.now = { s.clock }
        TextReplacements.read = { s.reads += 1; return s.dict }
        Preferences.snippetsEnabled = true
        Preferences.snippetsAutoExpand = true
        Preferences.snippetsTextReplacements = true
        expander.execute = { _, _, _ in }          // never posts a key event
        expander.prompt = { _, _, _ in }           // never shows a panel
        expander.secureInputActive = { false }     // never reads the Mac's secure input state
        defer {
            TextReplacements.read = { [:] }
            TextReplacements.refresh()
            TextReplacements.read = savedRead
            TextReplacements.now = savedNow
            for (k, v) in zip(keys, savedPrefs) { Preferences.defaults.set(v, forKey: k) }
            expander.execute = savedExecute
            expander.prompt = savedPrompt
            expander.secureInputActive = savedSecure
        }
        func triggers() -> Set<String> { Set(expander.cachedKeywords.map(\.trigger)) }
        func type(_ keyCode: Int64, _ typed: String) -> Bool {
            expander.handle(keyCode: keyCode, typed: typed, controlHeld: false, optionHeld: false,
                            commandHeld: false, bundleId: nil)
        }
        TextReplacements.refresh()
        expander.refreshKeywordsIfNeeded()
        XCTAssertTrue(triggers().contains("zq2554a"))
        _ = type(123, "")                          // ← clears the trigger buffer
        XCTAssertEqual(hops.count, 0, "in sync: nothing is queued")

        // Another path (an app activation) reads a new replacement: the token moves, the keywords have not.
        s.dict["zq2554b"] = "B"
        TextReplacements.refresh()
        XCTAssertFalse(triggers().contains("zq2554b"))
        s.reads = 0
        XCTAssertFalse(type(12, "q"))
        XCTAssertEqual(s.reads, 0, "the token-change rebuild re-read Text Replacements inside the callback")
        XCTAssertTrue(triggers().contains("zq2554b"), "this key matches against the rebuilt keywords")
        XCTAssertEqual(hops.count, 1, "the re-read is queued after the callback")
        XCTAssertFalse(type(12, "q"))
        XCTAssertEqual(hops.count, 1, "rebuilt and fresh: the next key queues nothing")

        s.dict["zq2554c"] = "C"
        runHops()
        XCTAssertEqual(s.reads, 1, "the queued work read Text Replacements once")
        XCTAssertTrue(triggers().contains("zq2554c"), "a change the queued read found is live at once")
        XCTAssertFalse(type(12, "q"))
        XCTAssertEqual(hops.count, 0, "the queued read left the keywords in sync")
    }
}
