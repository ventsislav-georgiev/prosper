import AppKit
@testable import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2350 (operator 2026-12-03): a question's body as structured blocks in the answer box and the card. Pure values
/// only (the parse, the styled runs, the badges, the chip fit, the backdrop colour): no window, no event, no pasteboard.
@MainActor
final class XrayQuestionBodyTests: XCTestCase {
    typealias Block = XrayQuestionBody.Block
    typealias Run = XrayRich.Run

    func text(_ r: [Run]) -> String { r.map(\.text).joined() }
    func kinds(_ b: [Block]) -> [String] {
        b.map {
            switch $0 {
            case .paragraph: "p"
            case .labelled(let l, _): "label:" + l
            case .option(let l, let rec, _): "opt:" + l + (rec ? "*" : "")
            case .update(let h): "upd:" + h
            }
        }
    }
    func texts(_ b: [Block]) -> [String] {
        b.map {
            switch $0 {
            case .paragraph(let r), .labelled(_, let r), .option(_, _, let r): text(r)
            case .update(let h): h
            }
        }
    }
    func styles(_ b: [Block]) -> [Run] {
        b.flatMap { (b: Block) -> [Run] in
            switch b {
            case .paragraph(let r), .labelled(_, let r), .option(_, _, let r): r
            case .update: []
            }
        }
    }

    /// The real shape (OQ-237, names neutral): options inline mid-paragraph, then an Update whose "(b)" and "(a)" are
    /// mentions. Red at base: the box drew one undivided Text(verbatim:) (XrayAnswer.swift:266 at 9da9c1c9).
    static let oq237 = """
    QA checked the pushed #2341 rewrite: 0 hits for every map line except the company name, in 3 commits' emails (the PR #3 merge and the "Control notices" #4 merge). --replace-text never touches identities. (a, recommended) yes: a `--mailmap` rewrite to a noreply address (one more force-push you run, same disable/push/enable steps); (b) no: identities stay, recorded on #2341.

    Update 2026-12-03 after the operator asked "what are those 3 commits?": all three are by two outside contributors. Recommendation changes to (b): keep their identities; optionally ask them. (a) mailmap rewrite stays possible.
    """

    func testTheRealBodySplitsIntoOptionsAndAnUpdate() {
        let b = XrayQuestionBody.blocks(Self.oq237)
        XCTAssertEqual(kinds(b), ["p", "opt:a*", "opt:b", "upd:Update 2026-12-03", "p"], "read: \(texts(b))")
        XCTAssertTrue(texts(b).first?.hasSuffix("never touches identities.") == true, "the lead stays a paragraph")
        XCTAssertTrue(texts(b).dropFirst().first?.hasPrefix("yes: a --mailmap rewrite") == true)
        XCTAssertTrue(texts(b).dropFirst().first?.hasSuffix("enable steps)") == true, "the \";\" before (b) is left out")
        XCTAssertEqual(texts(b).dropFirst(2).first, "no: identities stay, recorded on #2341.")
        XCTAssertEqual(texts(b).last, #"after the operator asked "what are those 3 commits?": all three are by two outside contributors. Recommendation changes to (b): keep their identities; optionally ask them. (a) mailmap rewrite stays possible."#,
                       "inside an Update neither (b) nor (a) opens a row")
    }

    /// Every spelling: "(a)", "(b, recommended)" (any case), "a)" at a line start; after ". ", "; ", ": " or a line start.
    func testOptionRowsForEverySpelling() {
        var b = XrayQuestionBody.blocks("Pick one: (a) yes; (b, recommended) no")
        XCTAssertEqual(kinds(b), ["p", "opt:a", "opt:b*"])
        XCTAssertEqual(texts(b), ["Pick one:", "yes", "no"])
        b = XrayQuestionBody.blocks("Which?\na) first\nb) second\n  c) third")
        XCTAssertEqual(kinds(b), ["p", "opt:a", "opt:b", "opt:c"])
        XCTAssertEqual(texts(b), ["Which?", "first", "second", "third"])
        b = XrayQuestionBody.blocks("(a, Recommended) keep. (b) drop")
        XCTAssertEqual(kinds(b), ["opt:a*", "opt:b"])
        b = XrayQuestionBody.blocks("Options:\n(a) one\n\n(b) two")
        XCTAssertEqual(kinds(b), ["label:Options", "opt:a", "opt:b"], "a run spans paragraphs of the first section")
    }

    /// The rule's edges: a run starts at "a" and goes in order, needs two markers, and a marker needs a boundary.
    func testStrayMarkersStayText() {
        for s in ["Recommendation changes to (b) now.", "(b) only b", "(a) only a", "see x(a) and y(b)", "it was (a)(b) then",
                  "Mid text a) b) here", "(a,recommend) x; (b) y"] {
            let b = XrayQuestionBody.blocks(s)
            XCTAssertFalse(kinds(b).contains { $0.hasPrefix("opt:") }, "\(s): no option row, read \(kinds(b))")
            XCTAssertEqual(texts(b).joined(), s, "\(s): the text whole")
        }
        XCTAssertEqual(kinds(XrayQuestionBody.blocks("(a) x; (b) y\n\nUpdate 2026-12-03: (c) z")), ["opt:a", "opt:b", "upd:Update 2026-12-03", "p"],
                       "an Update never continues the run")
        let b = XrayQuestionBody.blocks("(a) x; (c) y; (b) z")
        XCTAssertEqual(kinds(b), ["opt:a", "opt:b"], "an out-of-order (c) stays inside (a)")
        XCTAssertEqual(texts(b), ["x; (c) y", "z"])
    }

    func testUpdateSectionsSplit() {
        let b = XrayQuestionBody.blocks("Body.\n\nUpdate 2026-12-03: more text\nsecond line\n\n## Update 2026-12-04\nagain\nUpdated 2026-12-05 stays\nUpdate 2026-1-05 stays")
        XCTAssertEqual(kinds(b), ["p", "upd:Update 2026-12-03", "p", "upd:Update 2026-12-04", "p"])
        XCTAssertEqual(texts(b), ["Body.", "Update 2026-12-03", "more text\nsecond line", "Update 2026-12-04",
                                  "again\nUpdated 2026-12-05 stays\nUpdate 2026-1-05 stays"])
        XCTAssertEqual(kinds(XrayQuestionBody.blocks("Update 2026-12-03x no")), ["p"], "a date run on into a word is no header")
    }

    func testCodeBoldQuoteAndRefRuns() {
        let r = styles(XrayQuestionBody.blocks(#"Run `todo.py get` with **care**: the operator said "what are those?" on #2341, OQ-235 and PR #3; not a#1, x-#2 or #12b. “Curly” too"#))
        func st(_ t: String) -> Run.Style? { r.first { $0.text == t }?.style }
        XCTAssertEqual(st("todo.py get"), .code)
        XCTAssertEqual(st("care"), .bold)
        XCTAssertEqual(st("\"what are those?\""), .quote, "the marks kept, the span quoted")
        XCTAssertEqual(st("“Curly”"), .quote)
        XCTAssertEqual(st("#2341"), .ref)
        XCTAssertEqual(st("OQ-235"), .ref)
        XCTAssertEqual(st("PR #3"), .ref)
        XCTAssertEqual(r.filter { $0.style.contains(.ref) }.map(\.text), ["#2341", "OQ-235", "PR #3"], "a#1, x-#2 and #12b are no refs")
        XCTAssertFalse(text(r).contains("**") || text(r).contains("`"))
        let code = styles(XrayQuestionBody.blocks("`#5 \"q\"`"))
        XCTAssertEqual(code, [Run(text: "#5 \"q\"", style: .code)], "code is never restyled")
    }

    /// Operator addendum: a bare URL is a link with a short form (never opened: XrayRich.attributed sets no .link).
    func testBareURLIsAShortLink() {
        let r = styles(XrayQuestionBody.blocks("PR https://github.com/example/solution/pull/25783 closed, see https://example.org."))
        XCTAssertEqual(r.filter { $0.style.contains(.link) }.map(\.text), ["github.com/\u{2026}/solution/pull/25783", "example.org"])
        XCTAssertTrue(text(r).hasSuffix(" closed, see example.org."), "the period stays outside the link: \(text(r))")
        XCTAssertEqual(XrayQuestionBody.short("http://example.org/a/b"), "example.org/a/b")
    }

    /// Operator addendum: lead-ins in prose become labelled rows (the OQ-700 shape).
    func testLeadInsBecomeLabelledRows() {
        let b = XrayQuestionBody.blocks("It only reduces over-masking. PR https://github.com/example/solution/pull/25783 closed, branch kept. Recommendation: drop #700 and #707 (its follow-up); keep master masking. Blocks: the next round.\nWhat it blocks: nothing else")
        XCTAssertEqual(kinds(b), ["p", "label:Recommendation", "label:Blocks", "label:What it blocks"])
        XCTAssertEqual(texts(b).dropFirst().first, "drop #700 and #707 (its follow-up); keep master masking.")
        XCTAssertEqual(texts(b).last, "nothing else")
        XCTAssertEqual(kinds(XrayQuestionBody.blocks("The blocks: none")), ["p"], "only at a boundary")
    }

    func testABodyWithNoneOfTheseIsOneParagraph() {
        let s = "Which port should the api use for the local proxy?"
        XCTAssertEqual(XrayQuestionBody.blocks(s), [.paragraph([Run(text: s)])])
    }

    func testOutsideTextIsCleanedInEveryBlock() {
        let b = XrayQuestionBody.blocks("(a) ye\u{200B}s; (b) n" + String(repeating: "\u{0301}", count: 12) + "o")
        XCTAssertEqual(texts(b).first, "yes", "an unseen scalar dropped")
        XCTAssertEqual(texts(b).last.map { $0.unicodeScalars.filter { $0 == "\u{0301}" }.count }, OutsideText.maxMarks, "marks capped")
    }

    func testTheParseIsMemoisedPerText() async {
        let s = "(a) one; (b) two " + UUID().uuidString
        let before = XrayQuestionBody.parses
        let one = await XrayQuestionBody.parse(s), two = await XrayQuestionBody.parse(s)
        XCTAssertEqual(XrayQuestionBody.parses - before, 1, "the second open parses nothing")
        XCTAssertEqual(one, two)
        XCTAssertTrue(XrayQuestionBody.cached(s) != nil)
    }

    func testBadgeLabelsAndHeaderBadges() {
        XCTAssertEqual(XrayQuestionBody.optionLabel("a", recommended: true), "option a, recommended")
        XCTAssertEqual(XrayQuestionBody.optionLabel("b", recommended: false), "option b")
        let now = Date(timeIntervalSince1970: 1_000_000)
        var t = XrayTasks.Task(id: "OQ-7", title: "t", status: .pending, label: "OPEN", blockedBy: [])
        XCTAssertEqual(XrayPanelModel.answerBadges(t, now: now), ["OPEN"])
        t.updated = now.addingTimeInterval(-300)
        t.label = "pending"
        XCTAssertEqual(XrayPanelModel.answerBadges(t, now: now), ["Pending", "5m ago"])
    }

    /// Operator addendum: a chip wider than the row is measured at the row's width (it cuts its text there).
    func testAWideChipFitsTheRow() {
        let at: (CGFloat) -> CGSize = { CGSize(width: $0, height: 20) }
        XCTAssertEqual(XrayChipFlow.fit(CGSize(width: 500, height: 20), 300, at).width, 300)
        XCTAssertEqual(XrayChipFlow.fit(CGSize(width: 100, height: 20), 300, at).width, 100)
        XCTAssertEqual(XrayChipFlow.fit(CGSize(width: 500, height: 20), .infinity, at).width, 500)
    }

    /// Operator addendum 2 (S0): the rows scroll under the box's inset; its backdrop is opaque, so none shows through.
    func testTheBoxBackdropIsOpaque() {
        let c = NSColor(XrayAnswerEditor.backdrop).usingColorSpace(.sRGB)
        XCTAssertEqual(c?.alphaComponent, 1, "opaque")
    }

    func testTheCardStructuresTheDescriptionOnly() {
        XCTAssertTrue(XrayTaskCard.structured("Description"))
        XCTAssertFalse(XrayTaskCard.structured("Note") || XrayTaskCard.structured("Title"))
    }
}
