import AppKit
import XCTest

@testable import ProsperApp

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
    /// with no ghost reach the app and queue nothing.
    func testAcceptKeysWithoutAnAcceptStillPassThrough() {
        let engine = AutocompleteEngine()
        engine.currentSuggestion = " world"
        XCTAssertFalse(press(engine, Self.kTab, option: true).0, "⌥Tab delivers a literal Tab")
        XCTAssertTrue(engine.currentSuggestion == nil, "⌥Tab hides the ghost")
        XCTAssertFalse(press(engine, Self.kRightArrow).0, "→ with no ghost moves the caret")
        XCTAssertEqual(hops.count, 0)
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
}
