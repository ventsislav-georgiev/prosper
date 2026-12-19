import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2527 (dch #615, 1.152.0): a prompt sent while the agent was busy is folded into the running turn. dch gives it a
/// chapter of its own with `response_from`, the anchor of the chapter holding the turn's response, and repeats that
/// response on it unless its 4 MiB cap dropped the copy (#619: `response_from` always stays). The Prompts tab's card
/// shows the shared response with "Answered together with #<n>" (a link to that prompt's card), "Answered together with
/// a later prompt" when the holder is not read, never "No response yet.". dch shim fixtures as literal JSON; no dch, no
/// window shown, no key posted.
@MainActor
final class XrayFoldedPromptTests: XCTestCase {
    static let holder = "f6539f3d:1520699997"

    /// Three prompts of one turn (dch's numbers 14161-14163): the first two were folded in and point at the third, which
    /// holds the response (cut by dch: its count is its own field). `copies`: dch kept the repeated responses.
    static func json(copies: Bool, from: String = holder) -> Data {
        let copy = copies ? #","response":"Both answered (kept copy)""# : ""
        return Data(#"""
        {"schema":1,"session":"api","corpus":"claude","complete":true,"chapters":[\#
        {"anchor":"f6539f3d:1520690000","offset":1520690000,"i":14161,"title":"Why does it say unreviewed?","kind":"prompt"\#
        \#(copy),"response_offset":1520700500,"response_from":"\#(from)"},\#
        {"anchor":"f6539f3d:1520695000","offset":1520695000,"i":14162,"title":"Read the post, it is allowed","kind":"prompt"\#
        \#(copy),"response_offset":1520700500,"response_from":"\#(from)"},\#
        {"anchor":"f6539f3d:1520699997","offset":1520699997,"i":14163,"title":"And check the label","kind":"prompt",\#
        "response":"Unreviewed label: a worker\n…\nis changing it","response_cut":true,"response_cut_chars":40,\#
        "response_offset":1520700500,"tools":"Bash 2"}],"refs":[],"dropped_keys":0}
        """#.utf8)
    }

    func parsed(_ d: Data) throws -> [TranscriptOutline.Chapter] { try XCTUnwrap(XrayChapters.parse(d)) }

    // MARK: decode

    /// The cap case: the copies are gone, response_from stays; both folded prompts take the holder's response and its
    /// cut count, and name its number. Red without the decode or the resolve: no response, no number.
    func testFoldedPromptsTakeTheHoldersResponseWhenTheCopiesWereDropped() throws {
        let c = try parsed(Self.json(copies: false))
        XCTAssertEqual(c.map(\.ordinal), [14161, 14162, 14163])
        XCTAssertEqual(c.map(\.responseFrom), [Self.holder, Self.holder, nil])
        XCTAssertEqual(c.map(\.answeredWith), [14163, 14163, nil])
        XCTAssertEqual(c.map(\.response), Array(repeating: "Unreviewed label: a worker\n\u{2026}\nis changing it", count: 3))
        XCTAssertEqual(c.map(\.responseCutChars), [40, 40, 40], "the holder's cut count comes with its text")
        let first = try XCTUnwrap(c.first)
        let text = XrayChapterCard.text(first)
        XCTAssertTrue(text.contains("Answered together with #14163"), text)
        XCTAssertTrue(text.contains("Unreviewed label: a worker"), text)
        XCTAssertFalse(text.contains(XrayChapterCard.noResponse), text)
        XCTAssertTrue(XrayChapterCard.text(try XCTUnwrap(c.last)).contains("Answered together") == false, "the holder answers itself")
    }

    /// The copies kept: each folded prompt keeps its own copy and still names the holder.
    func testFoldedPromptsKeepTheirOwnCopies() throws {
        let c = try parsed(Self.json(copies: true))
        XCTAssertEqual(c.map(\.response), ["Both answered (kept copy)", "Both answered (kept copy)",
                                           "Unreviewed label: a worker\n\u{2026}\nis changing it"])
        XCTAssertTrue(c.first?.responseCutChars == nil, "a kept copy keeps its own (uncut) fields")
        XCTAssertEqual(c.map(\.answeredWith), [14163, 14163, nil])
        let text = XrayChapterCard.text(try XCTUnwrap(c.first))
        XCTAssertTrue(text.contains("Answered together with #14163\nBoth answered (kept copy)"), text)
    }

    /// The holder is not among the chapters read (outside the window, or cut), points at itself, or is no anchor:
    /// the card says a later prompt answered it, never "No response yet.".
    func testAnUnresolvedResponseFromSaysALaterPrompt() throws {
        for from in ["f6539f3d:1", "f6539f3d:1520690000"] {   // not read; the first one's own anchor
            let first = try XCTUnwrap(try parsed(Self.json(copies: false, from: from)).first)
            XCTAssertEqual(first.responseFrom, from)
            XCTAssertTrue(first.answeredWith == nil && first.response == nil, from)
            let text = XrayChapterCard.text(first)
            XCTAssertTrue(text.contains("Response\n" + XrayChapterCard.answeredLater), text)
            XCTAssertFalse(text.contains(XrayChapterCard.noResponse), text)
        }
        // only the holder's window cut it: the two folded prompts with no third chapter
        let d = Self.json(copies: false)
        let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: d) as? [String: Any])
        var cut = o
        cut["chapters"] = Array((o["chapters"] as? [Any] ?? []).dropLast())
        let c = try XCTUnwrap(XrayChapters.parse(cut))
        XCTAssertEqual(c.count, 2)
        XCTAssertTrue(c.allSatisfy { $0.answeredWith == nil && $0.responseFrom == Self.holder })
        // not an anchor dch would give (a leading space): not read at all, the chapter answers for itself
        let bad = try XCTUnwrap(try parsed(Self.json(copies: false, from: " x")).first)
        XCTAssertTrue(bad.responseFrom == nil)
        XCTAssertTrue(XrayChapterCard.text(bad).contains(XrayChapterCard.noResponse), "a plain unanswered chapter keeps the old line")
    }

    /// A folded prompt's own --chapter read ends at the later prompt: its last assistant entry is mid-turn text, never
    /// the answer; the card keeps the shared response. An ordinary chapter still takes the read's.
    func testTheReadsMidTurnTextIsNotTheFoldedPromptsAnswer() throws {
        let first = try XCTUnwrap(try parsed(Self.json(copies: false)).first)
        let full = XrayChapterRead.Full(prompt: "Why does it say unreviewed?", response: "Let me look at the label")
        XCTAssertEqual(XrayChapterCard.response(first, full), "Unreviewed label: a worker")
        var own = first
        own.responseFrom = nil
        XCTAssertEqual(XrayChapterCard.response(own, full), "Let me look at the label")
    }

    // MARK: the Prompts tab's rows and the link

    /// The tab's rows are the chapters read (no --prompts join): each row keeps dch's number and its anchor id, the
    /// folded rows resolve to the holder's row, and the card's link opens that row's card the way a click on it does
    /// (openChapterCard, pushed over this card), with its --chapter read for the holder's anchor.
    func testTheRowsJoinByAnchorAndTheLinkOpensTheHoldersCard() async throws {
        let d = Self.json(copies: false)
        let run = XrayChapterCardTests.ChapterRun()
        let cards = XrayRefPopoverTests.Cards()
        let p = XrayPanelModel(target: XrayRefRunTests.local, tab: .prompts)
        (p.dch, p.run, p.chapterAnchors, p.dchChapters) = ("/fake/dch", run.run, XrayPanelModel.anchors(d), XrayChapters.parse(d))
        final class Pushes { var n = 0 }
        let pushes = Pushes()
        p.presentRef = { cards.present($0, $1, $2) }
        p.pushRef = { pushes.n += 1; cards.present($0, $1, $2) }
        p.dismiss = { cards.close() }
        defer { cards.close() }
        XCTAssertEqual(p.prompts.ids, ["a:f6539f3d:1520699997", "a:f6539f3d:1520695000", "a:f6539f3d:1520690000"], "newest first")
        XCTAssertEqual(p.prompts.rows.map { XrayPromptRow($0).ordinal }, ["14163", "14162", "14161"])
        let rows = p.prompts.rows
        let folded = try XCTUnwrap(rows.last), held = try XCTUnwrap(rows.first)
        XCTAssertEqual(p.answerChapter(folded), held)
        XCTAssertTrue(p.answerChapter(held) == nil)
        XCTAssertTrue(p.chapterCardView(held, read: XrayChapterRead()).answer == nil, "no link on the holder")

        p.activate(folded)
        XCTAssertEqual(cards.views.count, 1)
        XCTAssertEqual(pushes.n, 0, "a row's click presents")
        await p.chapterRead?.reading?.value
        let link = try XCTUnwrap(p.chapterCardView(folded, read: XrayChapterRead()).answer, "the folded prompt's card links")
        link()
        XCTAssertEqual(cards.views.count, 2, "the holder's card")
        XCTAssertEqual(pushes.n, 1, "pushed over the folded prompt's card (#1944: Back returns)")
        XCTAssertEqual(p.chapterCard, held)
        await p.chapterRead?.reading?.value
        XCTAssertEqual(run.calls.last, ["--xray", "api", "--chapter", Self.holder, "--json"])

        // the holder not read: the line has no link
        p.dchChapters = [folded]
        XCTAssertTrue(p.chapterCardView(folded, read: XrayChapterRead()).answer == nil)
        // the card draws offscreen with the link (a hosting view never put in a window)
        let host = NSHostingView(rootView: XrayChapterCard(chapter: folded, answer: {})
            .frame(width: XrayChapterCard.size.width, height: XrayChapterCard.size.height))
        host.frame = CGRect(origin: .zero, size: XrayChapterCard.size)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }
}
