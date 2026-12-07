import AppKit
import XCTest
@testable import ProsperApp

/// #2456: a code block (and a quote) spans the column: its first line lays out on one line fragment, not one character
/// per line. Offscreen: the app's text view with no window; nothing is ordered in, made key, posted or opened.
@MainActor
final class TextViewerBlockWidthTests: XCTestCase {

    typealias R = MarkdownRenderer

    /// The shape of the report: a heading, a lead-in, a numbered list of long items with code spans, a paragraph, the fence.
    static let listParagraphFence = """
    ## Contract A — a heading with an em dash

    A lead-in paragraph:

    1. The first item is long enough to wrap over two lines in a normal window; it mentions `inline code` and keeps going with more words so that it passes two hundred characters in all.
    2. The second item is also long, with `another.span` and plenty of prose after it so that it wraps in the column of the viewer and keeps going for a while longer than one line does.
    3. A third item about stages and kinds and evidence, again long enough to wrap, again with `code` in it, and with a few more words to pass the length that matters here, and then some more words to be sure.
    4. A fourth item that is shorter but still wraps once it has said enough about nothing in particular, with a `span` near its end.
    5. A fifth item that ends the list with a long sentence that wraps over the width of a normal window and says nothing at all of interest to anyone who reads it.

    A paragraph after the list, ending with a colon, such as:

    ```text
    mapName[key] = {
      kind: "value-one",
      stage: "a" | "b" | "c" | "d-e",
      failure: { code, evidence, observedAt },
      before, after, and a few more fields to make this line longer than one hundred characters in all,
      compensation: { aAt?, bAt?, cAt?, dAt? },
      doneAt?
    }
    ```

    A paragraph after the fence with `code` spans.
    """

    /// The narrowed shape: a fence alone.
    static let fenceAlone = "```\nmapName[key] = {\n}\n```\n"

    /// The app's text view at 820 points (a 760-point column), in its scroll view, never in a window.
    private func laidOut(_ md: String) throws -> (view: TextViewerTextView, text: NSAttributedString) {
        let text = R.render(md, document: MarkdownRendererTests.document, style: MarkdownRendererTests.style, loader: { _, _, _ in nil }).text
        let (scroll, view) = TextViewerTextView.makeScrollable()
        scroll.frame = CGRect(x: 0, y: 0, width: 820, height: 560)
        view.setFrameSize(NSSize(width: 820, height: 560))
        view.show(text)
        let lm = try XCTUnwrap(view.layoutManager)
        lm.ensureLayout(for: try XCTUnwrap(view.textContainer))
        return (view, text)
    }

    /// `line`'s glyphs all sit on the line fragment of its first glyph; returns that fragment's width.
    private func assertOneFragment(_ md: String, _ line: String, _ what: String,
                                   file: StaticString = #filePath, lineNumber: UInt = #line) throws -> CGFloat {
        let (view, text) = try laidOut(md)
        let chars = (text.string as NSString).range(of: line)
        XCTAssertNotEqual(chars.location, NSNotFound, "\(what): the line is in the text", file: file, line: lineNumber)
        guard chars.location != NSNotFound else { return 0 }
        let lm = try XCTUnwrap(view.layoutManager)
        let glyphs = lm.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
        var fragment = NSRange()
        let rect = lm.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &fragment)
        XCTAssertTrue(fragment.location <= glyphs.location && NSMaxRange(glyphs) <= NSMaxRange(fragment),
                      "\(what): \"\(line)\" on one line fragment (fragment \(fragment), line \(glyphs), width \(rect.width))",
                      file: file, line: lineNumber)
        // The block stays inside the column: 100% content width plus its padding and border must not overhang it.
        if let block = (text.attribute(.paragraphStyle, at: chars.location, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.last,
           let container = view.textContainer {
            let frame = lm.boundsRect(for: block, glyphRange: glyphs)
            XCTAssertLessThanOrEqual(frame.maxX, container.size.width + 0.5,
                                     "\(what): the block (\(frame)) ends inside the \(container.size.width)-point column",
                                     file: file, line: lineNumber)
        }
        return rect.width
    }

    func testFenceAfterAListAndAParagraphKeepsItsFirstLineOnOneFragment() throws {
        let width = try assertOneFragment(Self.listParagraphFence, "mapName[key] = {", "list, paragraph, fence")
        XCTAssertGreaterThan(width, 600, "the code block spans the 760-point column less its padding")
    }

    func testFenceAloneKeepsItsFirstLineOnOneFragment() throws {
        let width = try assertOneFragment(Self.fenceAlone, "mapName[key] = {", "a fence alone")
        XCTAssertGreaterThan(width, 600, "the code block spans the column")
    }

    func testQuoteKeepsItsFirstLineOnOneFragment() throws {
        let width = try assertOneFragment("> a quoted line of several words\n", "a quoted line of several words", "a quote")
        XCTAssertGreaterThan(width, 600, "the quote spans the column")
    }

    /// A rule is drawn by its block's bottom border: the block spans the column, so the line does.
    func testRuleSpansTheColumn() throws {
        let width = try assertOneFragment("above\n\n---\n\nbelow\n", "\u{00A0}", "a rule")
        XCTAssertGreaterThan(width, 600, "the rule spans the column")
    }

    /// The cause, read from the attributed string: the code block is 100% of the width it sits in.
    func testCodeBlockIsFullWidth() throws {
        let text = R.render(Self.fenceAlone, document: MarkdownRendererTests.document, style: MarkdownRendererTests.style,
                            loader: { _, _, _ in nil }).text
        let block = (text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first
        XCTAssertEqual(block?.contentWidthValueType, .percentageValueType)
        XCTAssertEqual(block?.contentWidth, 100)
    }

    /// The same for a quote and a rule, read from the attributed string: an older macOS lays an unsized block out at full
    /// width anyway, so these rows are what tells a plain block apart there.
    func testQuoteAndRuleBlocksAreFullWidth() throws {
        for (md, line, what) in [("> a quoted line\n", "a quoted line", "quote"), ("above\n\n---\n\nbelow\n", "\u{00A0}", "rule")] {
            let text = R.render(md, document: MarkdownRendererTests.document, style: MarkdownRendererTests.style,
                                loader: { _, _, _ in nil }).text
            let at = (text.string as NSString).range(of: line).location
            XCTAssertNotEqual(at, NSNotFound, "\(what): in the text")
            guard at != NSNotFound else { continue }
            let block = (text.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.last
            XCTAssertEqual(block?.contentWidthValueType, .percentageValueType, what)
            XCTAssertEqual(block?.contentWidth, 100, what)
        }
    }
}
