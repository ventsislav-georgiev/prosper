import XCTest
@testable import ProsperCore

/// Content typing for the clipboard store (Raycast-parity: link / email / color detection).
/// #2560: the record's backward-compatible decode and title rows moved with ClipboardItem to
/// ProsperCore (ClipboardItemTests). #2562: this class moved with ClipboardStore; the link and email
/// rows run through NSDataDetector on the Mac and through `plainLinkKind` elsewhere (its own rows below).
@MainActor
final class ClipboardClassificationTests: XCTestCase {

    func testClassifyLinks() {
        XCTAssertEqual(ClipboardStore.classify("https://example.com"), .link)
        XCTAssertEqual(ClipboardStore.classify("http://a.b/c?d=1#x"), .link)
        XCTAssertEqual(ClipboardStore.classify("  https://example.com  "), .link) // trimmed
        XCTAssertEqual(ClipboardStore.classify("example.com"), .link)
    }

    func testClassifyEmail() {
        XCTAssertEqual(ClipboardStore.classify("user@example.com"), .email)
        XCTAssertEqual(ClipboardStore.classify("first.last+tag@sub.domain.io"), .email)
    }

    func testClassifyColor() {
        XCTAssertEqual(ClipboardStore.classify("#fff"), .color)
        XCTAssertEqual(ClipboardStore.classify("#ff0000"), .color)
        XCTAssertEqual(ClipboardStore.classify("#11223344"), .color)
        XCTAssertEqual(ClipboardStore.classify("#abcd"), .color)
        XCTAssertEqual(ClipboardStore.classify("rgb(255,0,0)"), .color)
        XCTAssertEqual(ClipboardStore.classify("rgba(0,0,0,0.5)"), .color)
        XCTAssertEqual(ClipboardStore.classify("hsl(120, 50%, 50%)"), .color)
    }

    func testClassifyPlainText() {
        XCTAssertEqual(ClipboardStore.classify("hello world"), .text)
        XCTAssertEqual(ClipboardStore.classify(""), .text)
        XCTAssertEqual(ClipboardStore.classify("see https://x.com here"), .text) // not full-span
        XCTAssertEqual(ClipboardStore.classify("#zzz"), .text)                   // not hex
        XCTAssertEqual(ClipboardStore.classify("#ff00f"), .text)                 // wrong hex length (5)
    }

    func testIsColorRejectsBadInput() {
        XCTAssertFalse(ClipboardStore.isColor("#12"))
        XCTAssertFalse(ClipboardStore.isColor("#1234567"))
        XCTAssertFalse(ClipboardStore.isColor("rgb(1,2,3"))   // unclosed
        XCTAssertFalse(ClipboardStore.isColor("notacolor"))
    }

    /// #2562: the off-Darwin link / email answer, run here on every platform: the same verdicts as the rows above
    /// for links, emails and plain text, and nil (plain text) for what is not one.
    func testPlainLinkKindAnswersTheRowsAbove() {
        for s in ["https://example.com", "http://a.b/c?d=1#x", "example.com", "www.example.org/path"] {
            XCTAssertEqual(ClipboardStore.plainLinkKind(s), .link, s)
        }
        for s in ["user@example.com", "first.last+tag@sub.domain.io", "mailto:user@example.com"] {
            XCTAssertEqual(ClipboardStore.plainLinkKind(s), .email, s)
        }
        for s in ["", "hello world", "see https://x.com here", "https://x.com here", "example.com/a b", "#zzz", "plain",
                  "1.5", "mailto:", "user@host", "a@b.c"] {
            XCTAssertTrue(ClipboardStore.plainLinkKind(s) == nil, s)
        }
    }

    /// #2564: a bare dotted word ending in a file extension is a file name, not a host: plain text. A `www.` prefix
    /// or a path after the host still makes it a link (example.sh is a real ccTLD that the extension list holds);
    /// scheme URLs, multi-label hosts and emails are unchanged.
    func testPlainLinkKindReadsFileNamesAsText() {
        for s in ["file.txt", "readme.md", "Package.swift", "NOTES.TXT", "config.yaml", "photo.jpeg", "app.exe"] {
            XCTAssertTrue(ClipboardStore.plainLinkKind(s) == nil, s)
        }
        for s in ["https://example.com", "www.example.com", "example.com/path", "example.co.uk",
                  "www.example.sh", "example.sh/install", "example.sh?x=1", "https://example.sh"] {
            XCTAssertEqual(ClipboardStore.plainLinkKind(s), .link, s)
        }
        for s in ["user@example.com", "first.last@sub.example.co.uk"] {
            XCTAssertEqual(ClipboardStore.plainLinkKind(s), .email, s)
        }
    }
}
