import ProsperSnippets
import XCTest
@testable import ProsperApp
import ProsperCore

/// #2554: a typed keyword's live placeholder context reads the clipboard, a clipboard-history entry and the snippet
/// bodies only when the template asks, once each. Every read goes through the expander's seams (counted here): no
/// test reads the clipboard store, the snippet files, the pasteboard or posts a key.
@MainActor
final class SnippetLiveContextTests: XCTestCase {
    private final class Reads {
        var clipboard = 0
        var history: [Int] = []
        var bodies = 0
    }

    private func expander(_ reads: Reads) -> SnippetExpander {
        let e = SnippetExpander()
        e.readClipboard = { reads.clipboard += 1; return "CLIP" }
        e.readHistoryEntry = { n in reads.history.append(n); return "H\(n)" }
        e.readSnippetBodies = {
            reads.bodies += 1
            return { $0 == "sig" ? "SIG {clipboard:1}" : nil }
        }
        return e
    }

    private func plan(_ e: SnippetExpander, _ hit: SnippetHit) -> SnippetExpansionDecision {
        SnippetExpander.plan(buffer: "x" + hit.keyword, keywords: [(hit.keyword, hit.name)],
                             lookup: { $0 == hit.name ? hit : nil }, context: e.context(for: hit),
                             wordBoundaryMode: false)
    }

    /// The expansion path a keystroke runs (context, then plan) reads nothing for a template that uses none of them.
    /// Before #2554 building the context read the clipboard, every history entry and every snippet body up front.
    func testAPlainTemplateReadsNothing() {
        let reads = Reads()
        let e = expander(reads)
        let hit = SnippetHit(name: "Plain", keyword: ";pl", text: "Hello {cursor}there")
        _ = e.context(for: hit)
        XCTAssertEqual(reads.clipboard, 0, "the context read the clipboard up front")
        XCTAssertEqual(reads.history, [], "the context read the clipboard history up front")
        XCTAssertEqual(reads.bodies, 0, "the context loaded the snippet bodies up front")
        XCTAssertEqual(plan(e, hit), .insertPlain(name: "Plain", backspaces: 2, insertText: "Hello there", leftArrows: 5))
        XCTAssertEqual(reads.clipboard, 0)
        XCTAssertEqual(reads.history, [])
        XCTAssertEqual(reads.bodies, 0)
    }

    /// A template that asks gets the same text as before, each source read once and only the history entry it names.
    func testATemplateReadsWhatItUsesOnce() {
        let reads = Reads()
        let e = expander(reads)
        let hit = SnippetHit(name: "Clip", keyword: ";cl", text: "{clipboard} {clipboard:1} {clipboard} {snippet:sig}")
        XCTAssertEqual(plan(e, hit), .insertPlain(name: "Clip", backspaces: 2, insertText: "CLIP H1 CLIP SIG H1",
                                                  leftArrows: 0))
        XCTAssertEqual(reads.clipboard, 1, "one clipboard read per context")
        XCTAssertEqual(reads.history, [1], "only the named history entry, once")
        XCTAssertEqual(reads.bodies, 1, "the snippet bodies load once")
        XCTAssertEqual(e.context(for: hit).clipboardHistory(-1), "H-1", "the seam gets the index as asked")
    }

    /// A Text Replacement inserts literally: its context never reads anything (#733), lazily or not.
    func testALiteralHitReadsNothing() {
        let reads = Reads()
        let e = expander(reads)
        let rep = SnippetHit(name: "On my way {clipboard}", keyword: "omw", text: "On my way {clipboard}",
                             collection: TextReplacements.label, literal: true)
        XCTAssertTrue(e.context(for: rep).clipboard() == nil)
        XCTAssertEqual(reads.clipboard, 0)
    }

    /// The history read is element `n` of the old list: textual entries only, newest first, the decrypted text or
    /// else the preview; only that one entry is decrypted.
    func testHistoryEntryIsElementNOfTheTextualList() {
        func item(_ kind: ClipboardKind, _ preview: String) -> ClipboardItem {
            ClipboardItem(id: UUID(), kind: kind, createdAt: Date(timeIntervalSince1970: 0), preview: preview,
                          byteCount: 1, blobFile: nil, sourcePath: nil, fileName: nil)
        }
        let items = [item(.text, "t0"), item(.image, "img"), item(.link, "l1"), item(.file, "f"), item(.text, "t2")]
        var decrypted: [String] = []
        let text: (ClipboardItem) -> String? = { it in
            decrypted.append(it.preview)
            return it.preview == "l1" ? nil : "D:" + it.preview
        }
        XCTAssertEqual(SnippetExpander.historyEntry(0, items: items, text: text), "D:t0")
        XCTAssertEqual(SnippetExpander.historyEntry(1, items: items, text: text), "l1", "no text: the preview")
        XCTAssertEqual(SnippetExpander.historyEntry(2, items: items, text: text), "D:t2")
        XCTAssertTrue(SnippetExpander.historyEntry(3, items: items, text: text) == nil, "past the end")
        XCTAssertTrue(SnippetExpander.historyEntry(-1, items: items, text: text) == nil, "negative")
        XCTAssertEqual(decrypted, ["t0", "l1", "t2"], "one decrypt per asked entry, never an image or a file")
    }
}
