import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2314 (operator 2026-12-02): Answer opened the box but the keys stayed in the session's terminal. Hosted in a window
/// that is never shown: a fake terminal view holds the keys, Answer opens the box, a typed character goes through the
/// window's first responder (insertText, never a posted event).
@MainActor
final class XrayAnswerFocusTests: XCTestCase {

    /// The session's terminal stand-in: takes the keys, records what is typed into it.
    final class FakeTerminal: NSView {
        var typed = ""
        override var acceptsFirstResponder: Bool { true }
        override func insertText(_ insertString: Any) { typed += (insertString as? String) ?? "" }
    }
    struct Terminal: NSViewRepresentable {
        let view: FakeTerminal
        func makeNSView(context: Context) -> FakeTerminal { view }
        func updateNSView(_ v: FakeTerminal, context: Context) {}
    }

    override func setUp() {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
    }
    override func tearDown() { XrayPanels.probed = nil }

    func panel() -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .questions)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, XrayAnswerTests.out()))
        p.finishOpen()
        p.dch = "/fake/dch"
        p.run = { _, a, _ in a.contains("--answer") ? (0, Data(#"{"answered":true,"id":"OQ-7"}"#.utf8)) : (0, XrayAnswerTests.out()) }
        p.liveNames = { [] }
        return p
    }

    func pump(_ host: NSView, _ s: TimeInterval = 0.1) {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(s))
        host.layoutSubtreeIfNeeded()
    }

    func textViews(_ v: NSView) -> [NSView] {
        ((v is NSTextView || v is NSTextField) ? [v] : []) + v.subviews.flatMap(textViews)
    }

    /// The window, its terminal holding the keys, and the bottom pane at Questions (#2145: where the answer box is).
    func hosted(_ p: XrayPanelModel, other: FakeTerminal = FakeTerminal()) -> (NSWindow, NSView, FakeTerminal) {
        let term = FakeTerminal()
        let root = HStack(spacing: 0) {
            Terminal(view: term).frame(width: 300)
            XrayPanelView(panel: p, only: .questions).frame(width: 400)
            Terminal(view: other).frame(width: 20)
        }
        .frame(width: 720, height: 600)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        let win = AgentsNSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.contentView = host
        pump(host)
        XCTAssertTrue(win.makeFirstResponder(term))
        return (win, host, term)
    }

    func open(_ p: XrayPanelModel) {
        guard let q = p.questions?.tasks.first(where: { $0.id == "OQ-7" }) else { return XCTFail("no open row") }
        p.openAnswer(q)
    }

    func check(close: (XrayPanelModel) -> Void, _ what: String) throws {
        let p = panel()
        let (win, host, term) = hosted(p)
        defer { win.close() }
        XCTAssertTrue(win.firstResponder === term, "\(what): the terminal has the keys first")
        open(p)
        pump(host)
        let editor = try XCTUnwrap(win.firstResponder as? NSTextView, "\(what): the field has the keys, not \(String(describing: win.firstResponder))")
        XCTAssertTrue(editor.isFieldEditor || textViews(host).contains { $0 === editor }, "\(what): the answer field's editor")
        editor.insertText("x", replacementRange: editor.selectedRange())
        pump(host, 0.05)
        XCTAssertEqual(p.answerText, "x", "\(what): typed into the answer field")
        XCTAssertEqual(term.typed, "", "\(what): never into the terminal")
        XCTAssertTrue(p.answerFocused)
        close(p)
        pump(host)
        XCTAssertTrue(p.answerQuestion == nil, "\(what): the box closed")
        XCTAssertTrue(win.firstResponder === term, "\(what): the keys back in the terminal, not \(String(describing: win.firstResponder))")
    }

    /// Red at base for the way back: the field left and the window itself kept the keys (the open landed in this harness;
    /// the hand-off no longer rests on SwiftUI's focus request alone).
    func testAnswerTakesTheKeysAndEscGivesThemBack() throws {
        try check(close: { $0.cancelAnswer() }, "Esc")   // the field's Esc (XrayAnswerEditor.key) runs cancelAnswer
    }

    func testAnswerTakesTheKeysAndSendGivesThemBack() throws {
        try check(close: { p in p.answerText = "9090"; p.sendAnswer() }, "Send")
    }

    /// Keys the human moved elsewhere while the box was open stay there when it closes.
    func testKeysMovedElsewhereStay() throws {
        let p = panel(), other = FakeTerminal()
        let (win, host, term) = hosted(p, other: other)
        defer { win.close() }
        open(p)
        pump(host)
        XCTAssertTrue(win.firstResponder is NSTextView, "the field has the keys")
        XCTAssertTrue(win.makeFirstResponder(other))
        pump(host)
        p.cancelAnswer()
        pump(host)
        XCTAssertTrue(win.firstResponder === other, "not taken back to the terminal")
        XCTAssertFalse(win.firstResponder === term)
    }
}
