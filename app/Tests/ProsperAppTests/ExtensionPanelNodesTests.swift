@testable import ProsperExtensions
import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

// #2621: the board root and the panel node kinds. Every row is offscreen: decoding is pure, the panels get a recording
// presenter and a log recorder, presses go through PanelActions (no click is posted), links go to a recorder (no URL is
// opened), and the render rows build NSHostingViews that are never put in a window.

private struct NotFound: Error {}

/// A one-cell board holding `child`.
private func cellJSON(_ child: String) -> String {
    #"{"type":"board","cols":1,"rows":1,"cells":[{"x":0,"y":0,"child":\#(child)}]}"#
}

/// The node a one-cell board decodes `child` to.
private func node(_ child: String) throws -> PanelNode {
    guard case .board(let b)? = ExtensionPanelTree.decode(json: cellJSON(child))?.tree, let n = b.cells.first?.child
    else { throw NotFound() }
    return n
}

/// The cut line of a one-cell board holding `child` (nil: nothing was cut).
private func cutLine(_ child: String) throws -> String? {
    guard let d = ExtensionPanelTree.decode(json: cellJSON(child)) else { throw NotFound() }
    return d.cut
}

/// How many nested levels `n` has (a leaf is 1).
private func levels(_ n: PanelNode) -> Int {
    switch n {
    case .stack(let s): return 1 + (s.children.map(levels).max() ?? 0)
    case .card(let c): return 1 + (c.children.map(levels).max() ?? 0)
    case .disclosure(let d): return 1 + (d.children.map(levels).max() ?? 0)
    case .flow(let f): return 1 + (f.children.map(levels).max() ?? 0)
    default: return 1
    }
}

/// `count` stacks nested in each other, the innermost holding one text.
private func nested(_ count: Int) -> String {
    var json = #"{"type":"text","text":"leaf"}"#
    for _ in 0..<count { json = #"{"type":"stack","children":[\#(json)]}"# }
    return json
}

private func texts(_ count: Int) -> String {
    Array(repeating: #"{"type":"text","text":"t"}"#, count: count).joined(separator: ",")
}

final class ExtensionPanelNodesTests: XCTestCase {

    // MARK: Decoding

    /// One example of every kind decodes to the value it describes; the examples cover PanelNode.kinds exactly.
    func testEveryKindDecodes() throws {
        let docs = try XCTUnwrap(URL(string: "https://example.com/a"))
        let examples: [String: (String, PanelNode)] = [
            "stack": (#"{"type":"stack","axis":"horizontal","spacing":"large","children":[{"type":"divider"}]}"#,
                      .stack(PanelStack(axis: .horizontal, spacing: .large, children: [.divider]))),
            "text": (#"{"type":"text","text":"hello","markdown":true}"#, .text(PanelText(text: "hello", markdown: true))),
            "value": (#"{"type":"value","value":42,"label":"open","tone":"positive"}"#,
                      .value(PanelValue(value: "42", label: "open", tone: .positive))),
            "meta": (#"{"type":"meta","text":"2 min ago"}"#, .meta(PanelMeta(text: "2 min ago"))),
            "header": (#"{"type":"header","title":"api","subtitle":"main"}"#,
                       .header(PanelHeader(title: "api", subtitle: "main"))),
            "card": (#"{"type":"card","title":"T","emphasis":"strong","accent":"api","tone":"warning","children":[{"type":"meta","text":"m"}]}"#,
                     .card(PanelCard(title: "T", emphasis: .strong, accent: "api", tone: .warning,
                                     children: [.meta(PanelMeta(text: "m"))]))),
            "session": (#"{"type":"session","name":"api","state":"working","detail":"tests"}"#,
                        .session(PanelSession(name: "api", state: .working, detail: "tests"))),
            "badge": (#"{"type":"badge","text":"3","tone":"critical"}"#, .badge(PanelBadge(text: "3", tone: .critical))),
            "state": (#"{"type":"state","state":"blocked"}"#, .state(PanelStateNode(state: .blocked, label: nil))),
            "status": (#"{"type":"status","text":"green","tone":"positive"}"#,
                       .status(PanelStatus(text: "green", tone: .positive))),
            "link": (#"{"type":"link","title":"Docs","url":"https://example.com/a"}"#,
                     .link(PanelLink(title: "Docs", url: docs))),
            "empty": (#"{"type":"empty","title":"Nothing","text":"No sessions"}"#,
                      .empty(PanelEmpty(title: "Nothing", text: "No sessions"))),
            "divider": (#"{"type":"divider"}"#, .divider),
            "disclosure": (#"{"type":"disclosure","title":"More","expanded":true,"children":{}}"#,
                           .disclosure(PanelDisclosure(title: "More", expanded: true, children: []))),
            "gate": (#"{"type":"gate","title":"CI","stages":[{"title":"build","state":"passed"},{"title":"review"}]}"#,
                     .gate(PanelGate(title: "CI", stages: [PanelStage(title: "build", state: .passed),
                                                          PanelStage(title: "review", state: .pending)]))),
            "button": (#"{"type":"button","title":"Go","action":"refresh","value":"7","tone":"critical"}"#,
                       .button(PanelButton(title: "Go", action: "refresh", value: "7", tone: .critical))),
            "detail": (#"{"type":"detail","rows":[{"label":"Branch","value":"main"},{"label":"Count","value":3}]}"#,
                       .detail(PanelDetail(rows: [PanelRow(label: "Branch", value: "main"),
                                                  PanelRow(label: "Count", value: "3")]))),
            "flow": (#"{"type":"flow","children":[{"type":"badge","text":"a"}]}"#,
                     .flow(PanelFlow(spacing: .small, children: [.badge(PanelBadge(text: "a", tone: .neutral))]))),
        ]
        XCTAssertEqual(Set(examples.keys), Set(PanelNode.kinds))
        XCTAssertEqual(PanelNode.kinds.count, 18)
        for (kind, (json, want)) in examples {
            XCTAssertEqual(try node(json), want, kind)
        }
    }

    /// Absent optional fields take their defaults.
    func testDefaults() throws {
        XCTAssertEqual(try node(#"{"type":"stack"}"#), .stack(PanelStack(axis: .vertical, spacing: .medium, children: [])))
        XCTAssertEqual(try node(#"{"type":"text","text":"x"}"#), .text(PanelText(text: "x", markdown: false)))
        XCTAssertEqual(try node(#"{"type":"value","value":"1.2k"}"#), .value(PanelValue(value: "1.2k", label: nil, tone: .neutral)))
        XCTAssertEqual(try node(#"{"type":"value","value":2.5}"#), .value(PanelValue(value: "2.5", label: nil, tone: .neutral)))
        XCTAssertEqual(try node(#"{"type":"card"}"#),
                       .card(PanelCard(title: nil, emphasis: .normal, accent: nil, tone: .neutral, children: [])))
        XCTAssertEqual(try node(#"{"type":"session","name":"api"}"#), .session(PanelSession(name: "api", state: nil, detail: nil)))
        XCTAssertEqual(try node(#"{"type":"link","url":"http://example.com"}"#),
                       .link(PanelLink(title: "http://example.com", url: try XCTUnwrap(URL(string: "http://example.com")))))
        XCTAssertEqual(try node(#"{"type":"empty"}"#), .empty(PanelEmpty(title: nil, text: nil)))
        XCTAssertEqual(try node(#"{"type":"disclosure","title":"t"}"#),
                       .disclosure(PanelDisclosure(title: "t", expanded: false, children: [])))
        XCTAssertEqual(try node(#"{"type":"gate"}"#), .gate(PanelGate(title: nil, stages: [])))
        XCTAssertEqual(try node(#"{"type":"button","title":"Go","action":"a"}"#),
                       .button(PanelButton(title: "Go", action: "a", value: nil, tone: .neutral)))
        XCTAssertEqual(try node(#"{"type":"detail","rows":{}}"#), .detail(PanelDetail(rows: [])))
    }

    /// A board: its cells' rectangles (w and h default to 1), titles and children.
    func testBoardDecodes() throws {
        let json = #"{"type":"board","title":"Board","cols":3,"rows":2,"cells":[{"x":0,"y":0,"w":2,"h":2,"title":"Main","child":{"type":"divider"}},{"x":2,"y":0},{"x":2,"y":1,"title":"Side"}]}"#
        let decoded = try XCTUnwrap(ExtensionPanelTree.decode(json: json))
        XCTAssertTrue(decoded.cut == nil)
        XCTAssertEqual(decoded.tree, .board(BoardNode(title: "Board", cols: 3, rows: 2, cells: [
            BoardCell(x: 0, y: 0, w: 2, h: 2, title: "Main", child: .divider),
            BoardCell(x: 2, y: 0, w: 1, h: 1, title: nil, child: nil),
            BoardCell(x: 2, y: 1, w: 1, h: 1, title: "Side", child: nil),
        ])))
        let full = #"{"type":"board","cols":12,"rows":12,"cells":[{"x":11,"y":11},{"x":0,"y":0,"w":12,"h":11}]}"#
        XCTAssertTrue(ExtensionPanelTree.decode(json: full) != nil, "the largest board and edge cells fit")
    }

    /// An unknown kind, a missing or mistyped field, a bad token, and a board cell outside the grid or on another
    /// cell reject the whole tree.
    func testBadFieldsAreRejected() {
        let badNodes = [
            #"{"type":"nope"}"#, #"{"text":"no type"}"#,
            #"{"type":"stack","axis":"diagonal"}"#, #"{"type":"stack","spacing":"12"}"#, #"{"type":"stack","spacing":12}"#,
            #"{"type":"stack","children":{"type":"text","text":"a node, not a list"}}"#,
            #"{"type":"stack","children":[{"type":"text"}]}"#,
            #"{"type":"text"}"#, #"{"type":"text","text":5}"#, #"{"type":"text","text":"x","markdown":"yes"}"#,
            #"{"type":"value"}"#, #"{"type":"value","value":true}"#, #"{"type":"value","value":1,"tone":"red"}"#,
            #"{"type":"meta"}"#, #"{"type":"header"}"#,
            #"{"type":"card","emphasis":"loud"}"#, ##"{"type":"card","tone":"#ff0000"}"##,
            #"{"type":"session"}"#, #"{"type":"session","name":"api","state":"sleeping"}"#,
            #"{"type":"badge","text":"a","tone":"blue"}"#, #"{"type":"badge"}"#,
            #"{"type":"state"}"#, #"{"type":"state","state":"running"}"#,
            #"{"type":"status","text":"a","tone":"loud"}"#,
            #"{"type":"link","url":"javascript:alert(1)"}"#, #"{"type":"link","url":"file:///etc/hosts"}"#,
            #"{"type":"link","url":"ftp://example.com"}"#, #"{"type":"link","url":"mailto:a@example.com"}"#,
            #"{"type":"link","url":"https://"}"#, #"{"type":"link","url":"example.com"}"#, #"{"type":"link"}"#,
            #"{"type":"disclosure"}"#,
            #"{"type":"gate","stages":[{"title":"a","state":"skipped"}]}"#, #"{"type":"gate","stages":[{"state":"passed"}]}"#,
            #"{"type":"button","title":"Go"}"#, #"{"type":"button","title":"Go","action":""}"#, #"{"type":"button","action":"a"}"#,
            #"{"type":"detail","rows":[{"value":"v"}]}"#, #"{"type":"detail","rows":[{"label":"l"}]}"#,
            #"{"type":"flow","spacing":"huge"}"#,
        ]
        for json in badNodes {
            XCTAssertTrue(ExtensionPanelTree.decode(json: cellJSON(json)) == nil, json)
        }
        let badBoards = [
            #"{"type":"board"}"#, #"{"type":"board","cols":0,"rows":1,"cells":[]}"#,
            #"{"type":"board","cols":13,"rows":1,"cells":[]}"#, #"{"type":"board","cols":1,"rows":13,"cells":[]}"#,
            #"{"type":"board","cols":"3","rows":1,"cells":[]}"#, #"{"type":"board","cols":1,"rows":1}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":-1,"y":0}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":2,"y":0}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":0,"y":2}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":0,"y":0,"w":0}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":0,"y":0,"h":0}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":1,"y":0,"w":2}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":0,"y":1,"h":2}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":0,"y":0,"w":2},{"x":1,"y":0}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"x":0,"y":0,"h":2},{"x":0,"y":1}]}"#,
            #"{"type":"board","cols":2,"rows":2,"cells":[{"y":0}]}"#,
            #"{"type":"stack","children":[]}"#,
        ]
        for json in badBoards {
            XCTAssertTrue(ExtensionPanelTree.decode(json: json) == nil, json)
        }
    }

    /// A v1 view (a view command's tree, no budget) ignores the panel fields, even a bad one, as it ignores any
    /// unknown key; inside a panel the same fields decode.
    func testPanelFieldsOnlyInPanels() throws {
        let list = #"{"type":"list","items":[{"id":"a","title":"A","content":{"type":"badge","text":"3"}}]}"#
        let detail = #"{"type":"detail","markdown":"x","children":[{"type":"divider"},{"type":"meta","text":"m"}]}"#
        let bad = #"{"type":"list","items":[{"id":"a","title":"A","content":{"type":"nope"}}]}"#
        guard case .list(let v1) = try ExtensionViewNode.decode(json: list) else { throw NotFound() }
        XCTAssertEqual(v1.items.first?.panelNodes, [])
        guard case .detail(let v1d) = try ExtensionViewNode.decode(json: detail) else { throw NotFound() }
        XCTAssertEqual(v1d.children?.nodes ?? [], [])
        XCTAssertNoThrow(try ExtensionViewNode.decode(json: bad))
        XCTAssertNoThrow(try ExtensionViewNode.decode(json: #"{"type":"detail","markdown":"x","children":5}"#),
                         "a v1 view reads no panel field, even a mistyped one")

        guard case .view(.list(let p))? = ExtensionPanelTree.decode(json: list)?.tree else { throw NotFound() }
        XCTAssertEqual(p.items.first?.panelNodes, [.badge(PanelBadge(text: "3", tone: .neutral))])
        guard case .view(.grid(let g))? = ExtensionPanelTree.decode(
            json: #"{"type":"grid","items":[{"id":"a","title":"A","content":{"type":"divider"}}]}"#)?.tree
        else { throw NotFound() }
        XCTAssertEqual(g.items.first?.panelNodes, [.divider])
        guard case .view(.detail(let pd))? = ExtensionPanelTree.decode(json: detail)?.tree else { throw NotFound() }
        XCTAssertEqual(pd.children?.nodes, [.divider, .meta(PanelMeta(text: "m"))])
        XCTAssertTrue(ExtensionPanelTree.decode(json: bad) == nil, "inside a panel a bad node rejects the tree")
    }

    // MARK: Limits

    /// Depth 8 with the root as 1: seven nested levels under a cell fit; an eighth is dropped and logged.
    func testDepthCut() throws {
        let fits = try node(nested(6))   // 6 stacks + the text: depths 2...8
        XCTAssertEqual(levels(fits), 7)
        XCTAssertTrue(try cutLine(nested(6)) == nil)
        let deep = try node(nested(7))   // the text would be depth 9
        XCTAssertEqual(levels(deep), 7)
        XCTAssertEqual(try cutLine(nested(7)), "tree cut to the panel limits: 1 node(s) past depth 8 dropped")
        let list = #"{"type":"list","items":[{"id":"a","title":"A","content":\#(nested(7))}]}"#
        guard case .view(.list(let l))? = ExtensionPanelTree.decode(json: list)?.tree,
              let content = l.items.first?.panelNodes.first else { throw NotFound() }
        XCTAssertEqual(levels(content), 7, "a list row's node is cut at the same depth")
    }

    /// 200 nodes: the excess children are dropped; gate stages and detail rows count as nodes too.
    func testCountCut() throws {
        let full = try node(#"{"type":"stack","children":[\#(texts(199))]}"#)
        guard case .stack(let s) = full else { throw NotFound() }
        XCTAssertEqual(s.children.count, 199)
        XCTAssertTrue(try cutLine(#"{"type":"stack","children":[\#(texts(199))]}"#) == nil, "200 nodes fit")
        guard case .stack(let over) = try node(#"{"type":"stack","children":[\#(texts(250))]}"#) else { throw NotFound() }
        XCTAssertEqual(over.children.count, 199)
        XCTAssertEqual(try cutLine(#"{"type":"stack","children":[\#(texts(250))]}"#),
                       "tree cut to the panel limits: 51 node(s) past 200 dropped")
        let stages = Array(repeating: #"{"title":"s"}"#, count: 210).joined(separator: ",")
        guard case .gate(let g) = try node(#"{"type":"gate","stages":[\#(stages)]}"#) else { throw NotFound() }
        XCTAssertEqual(g.stages.count, 199)
        let rows = Array(repeating: #"{"label":"l","value":"v"}"#, count: 205).joined(separator: ",")
        guard case .detail(let d) = try node(#"{"type":"detail","rows":[\#(rows)]}"#) else { throw NotFound() }
        XCTAssertEqual(d.rows.count, 199)
    }

    /// Strings over 4,000 characters are truncated (characters, not bytes); ids over 64.
    func testStringAndIDCut() throws {
        let long = String(repeating: "a", count: 4_001)
        XCTAssertEqual(try node(#"{"type":"text","text":"\#(long)"}"#),
                       .text(PanelText(text: String(repeating: "a", count: 4_000), markdown: false)))
        XCTAssertEqual(try cutLine(#"{"type":"text","text":"\#(long)"}"#),
                       "tree cut to the panel limits: 1 string(s) cut to 4000 characters")
        let exact = String(repeating: "a", count: 4_000)
        XCTAssertTrue(try cutLine(#"{"type":"text","text":"\#(exact)"}"#) == nil)
        let wide = String(repeating: "é", count: 4_000)   // 8,000 UTF-8 bytes, 4,000 characters
        XCTAssertEqual(try node(#"{"type":"text","text":"\#(wide)"}"#), .text(PanelText(text: wide, markdown: false)))
        XCTAssertTrue(try cutLine(#"{"type":"text","text":"\#(wide)"}"#) == nil)

        let board = #"{"type":"board","title":"\#(long)","cols":1,"rows":1,"cells":[{"x":0,"y":0,"title":"\#(long)"}]}"#
        let decoded = try XCTUnwrap(ExtensionPanelTree.decode(json: board))
        guard case .board(let b) = decoded.tree else { throw NotFound() }
        XCTAssertEqual(b.title?.count, 4_000)
        XCTAssertEqual(b.cells.first?.title?.count, 4_000)
        XCTAssertEqual(decoded.cut, "tree cut to the panel limits: 2 string(s) cut to 4000 characters")

        let id = String(repeating: "i", count: 65)
        XCTAssertEqual(try node(#"{"type":"button","title":"Go","action":"\#(id)"}"#),
                       .button(PanelButton(title: "Go", action: String(repeating: "i", count: 64), value: nil, tone: .neutral)))
        XCTAssertEqual(try cutLine(#"{"type":"button","title":"Go","action":"\#(id)"}"#),
                       "tree cut to the panel limits: 1 id(s) cut to 64 characters")
        let id64 = String(repeating: "i", count: 64)
        XCTAssertTrue(try cutLine(#"{"type":"button","title":"Go","action":"\#(id64)"}"#) == nil)
    }

    /// #2648: the limits count Unicode scalars, not Characters: one grapheme carrying 200,000 combining marks
    /// (1 Character, 400,001 bytes) is cut to 4,000 scalars, and an id the same way to 64; CJK text keeps 4,000.
    func testCombiningMarkBombIsCutByScalars() throws {
        let marks = String(repeating: "\u{0301}", count: 200_000)
        let bomb = "a" + marks
        XCTAssertEqual(bomb.count, 1)
        XCTAssertEqual(bomb.utf8.count, 400_001)
        guard case .text(let t) = try node(#"{"type":"text","text":"\#(bomb)"}"#) else { throw NotFound() }
        XCTAssertEqual(t.text.unicodeScalars.count, 4_000)
        XCTAssertEqual(t.text.utf8.count, 1 + 3_999 * 2)
        XCTAssertTrue(t.text == "a" + String(repeating: "\u{0301}", count: 3_999))
        XCTAssertEqual(try cutLine(#"{"type":"text","text":"\#(bomb)"}"#),
                       "tree cut to the panel limits: 1 string(s) cut to 4000 characters")

        let idBomb = "i" + String(repeating: "\u{0301}", count: 1_000)
        guard case .button(let b) = try node(#"{"type":"button","title":"Go","action":"\#(idBomb)"}"#) else {
            throw NotFound()
        }
        XCTAssertEqual(b.action.unicodeScalars.count, 64)
        XCTAssertEqual(try cutLine(#"{"type":"button","title":"Go","action":"\#(idBomb)"}"#),
                       "tree cut to the panel limits: 1 id(s) cut to 64 characters")

        let cjk = String(repeating: "漢", count: 4_000)   // 12,000 UTF-8 bytes, 4,000 scalars
        XCTAssertEqual(try node(#"{"type":"text","text":"\#(cjk)"}"#), .text(PanelText(text: cjk, markdown: false)))
        XCTAssertTrue(try cutLine(#"{"type":"text","text":"\#(cjk)"}"#) == nil)
        guard case .text(let c) = try node(#"{"type":"text","text":"\#(cjk)字"}"#) else { throw NotFound() }
        XCTAssertTrue(c.text == cjk)

        // The error message's echo of an unknown token uses the same cut.
        XCTAssertEqual(PanelBudget.prefix(bomb, 64).unicodeScalars.count, 64)
        XCTAssertEqual(PanelBudget.prefix("ab", 64), "ab")
    }

    /// Every cut in one tree makes one line, its parts in a fixed order.
    func testOneLineForEveryCut() throws {
        let long = String(repeating: "a", count: 4_001)
        let id = String(repeating: "i", count: 65)
        let child = #"{"type":"stack","children":[\#(nested(7)),{"type":"text","text":"\#(long)"},{"type":"button","title":"b","action":"\#(id)"},\#(texts(250))]}"#
        XCTAssertEqual(try cutLine(child), "tree cut to the panel limits: 1 node(s) past depth 8 dropped, "
                       + "59 node(s) past 200 dropped, 1 string(s) cut to 4000 characters, 1 id(s) cut to 64 characters")
    }

    // MARK: Text, markdown and links

    /// Plain text stays the literal characters (no markdown, no format specifiers) unless the node asks for markdown.
    func testMarkdownIsOffUnlessAsked() throws {
        let raw = "**bold** [x](https://example.com) %@ %d"
        guard case .text(let plain) = try node(#"{"type":"text","text":"\#(raw)"}"#) else { throw NotFound() }
        XCTAssertEqual(plain.content, .plain(raw))
        guard case .text(let md) = try node(#"{"type":"text","text":"\#(raw)","markdown":true}"#) else { throw NotFound() }
        guard case .rich(let a) = md.content else { throw NotFound() }
        XCTAssertEqual(String(a.characters), "bold x %@ %d")
        XCTAssertEqual(a.runs.compactMap { $0.link }, [try XCTUnwrap(URL(string: "https://example.com"))])
    }

    /// In markdown, a link that is not http(s) loses its link; its text stays.
    func testMarkdownLinksAreHTTPOnly() throws {
        let a = PanelMarkdown.attributed("[a](javascript:alert(1)) [b](file:///etc/hosts) [c](http://example.com) [d](x-prosper://run)")
        XCTAssertEqual(String(a.characters), "a b c d")
        XCTAssertEqual(a.runs.compactMap { $0.link }, [try XCTUnwrap(URL(string: "http://example.com"))])
    }

    /// PanelLinks.allowed: http and https with a host, in any case; nothing else.
    func testLinkRejectsNonHTTP() throws {
        for good in ["https://example.com", "http://example.com/a?b=1", "HTTPS://EXAMPLE.COM"] {
            XCTAssertTrue(PanelLinks.allowed(try XCTUnwrap(URL(string: good))), good)
        }
        for bad in ["javascript:alert(1)", "file:///etc/hosts", "ftp://example.com", "mailto:a@example.com", "https://",
                    "x-prosper://run", "example.com", "data:text/html,hi"] {
            XCTAssertFalse(PanelLinks.allowed(try XCTUnwrap(URL(string: bad))), bad)
        }
        // The click path checks again: a URL that is not http(s) never reaches the opener.
        var opened: [URL] = []
        let actions = PanelActions(onAction: { _, _, _ in }, openLink: { opened.append($0) })
        actions.open(try XCTUnwrap(URL(string: "javascript:alert(1)")))
        actions.open(try XCTUnwrap(URL(string: "file:///etc/hosts")))
        XCTAssertEqual(opened, [])
        actions.open(try XCTUnwrap(URL(string: "https://example.com/docs")))
        XCTAssertEqual(opened, [try XCTUnwrap(URL(string: "https://example.com/docs"))])
    }

    /// A session's accent is stable for a name and always one of the accents.
    func testAccentIsStable() {
        let names = ["api", "api-qa", "web", "docs", "infra", "ops", "build", "deploy"]
        for n in names {
            let i = PanelLook.accentIndex(n, count: 5)
            XCTAssertTrue((0..<5).contains(i), n)
            XCTAssertEqual(i, PanelLook.accentIndex(n, count: 5), n)
        }
        XCTAssertGreaterThan(Set(names.map { PanelLook.accentIndex($0, count: 5) }).count, 1)
        XCTAssertEqual(PanelLook.accentIndex("api", count: 0), 0)
    }

    // MARK: Rendering (offscreen)

    /// A board holding every kind, and list, grid and detail roots holding nodes, lay out and draw into an offscreen
    /// bitmap; no window is made.
    @MainActor
    func testEveryKindRendersOffscreen() throws {
        let kinds = [
            #"{"type":"header","title":"api","subtitle":"main"}"#, #"{"type":"text","text":"**b** [x](https://example.com)","markdown":true}"#,
            #"{"type":"text","text":"plain"}"#, #"{"type":"value","value":42,"label":"open","tone":"positive"}"#,
            #"{"type":"meta","text":"m"}"#, #"{"type":"session","name":"api","state":"working","detail":"d"}"#,
            #"{"type":"badge","text":"3","tone":"warning"}"#, #"{"type":"state","state":"done"}"#,
            #"{"type":"status","text":"ok","tone":"positive"}"#, #"{"type":"link","title":"Docs","url":"https://example.com"}"#,
            #"{"type":"empty","title":"None","text":"nothing"}"#, #"{"type":"divider"}"#,
            #"{"type":"disclosure","title":"More","expanded":true,"children":[{"type":"meta","text":"in"}]}"#,
            #"{"type":"gate","title":"CI","stages":[{"title":"build","state":"passed"},{"title":"test","state":"active"},{"title":"ship","state":"failed"},{"title":"x"}]}"#,
            #"{"type":"button","title":"Go","action":"go","tone":"critical"}"#,
            #"{"type":"detail","rows":[{"label":"a","value":"b"}]}"#,
            #"{"type":"flow","children":[{"type":"badge","text":"a"},{"type":"badge","text":"b"}]}"#,
        ].joined(separator: ",")
        let board = #"{"type":"board","title":"Board","cols":3,"rows":2,"cells":[{"x":0,"y":0,"w":2,"h":2,"title":"All","child":{"type":"card","title":"c","emphasis":"strong","accent":"api","tone":"warning","children":[{"type":"stack","children":[\#(kinds)]}]}},{"x":2,"y":0,"child":{"type":"stack","axis":"horizontal","spacing":"small","children":[{"type":"badge","text":"h"}]}},{"x":2,"y":1}]}"#
        let roots = [
            board,
            #"{"type":"list","items":[{"id":"a","title":"A","content":{"type":"stack","children":[\#(kinds)]}}]}"#,
            #"{"type":"grid","items":[{"id":"a","title":"A","content":{"type":"badge","text":"1"}}]}"#,
            #"{"type":"detail","markdown":"x","children":[\#(kinds)]}"#,
        ]
        for json in roots {
            let tree = try XCTUnwrap(ExtensionPanelTree.decode(json: json)?.tree, json)
            let host = NSHostingView(rootView: ExtensionPanelTreeView(tree: tree, onAction: { _, _, _ in }, openLink: { _ in }))
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            XCTAssertTrue(host.window == nil)
            // A SwiftUI List has no fitting height offscreen (a v1 list too), so the list row's nodes are measured
            // on their own below.
            if case .view(.list) = tree { continue }
            XCTAssertGreaterThan(host.fittingSize.height, 0, json)
        }
        guard case .view(.list(let list))? = ExtensionPanelTree.decode(json: roots.dropFirst().first ?? "")?.tree,
              let item = list.items.first else { throw NotFound() }
        XCTAssertEqual(item.panelNodes.count, 1)
        let row = NSHostingView(rootView: PanelInlineNodes(nodes: item.panelNodes, onAction: { _, _, _ in }))
        row.frame = NSRect(x: 0, y: 0, width: 600, height: 900)
        row.layoutSubtreeIfNeeded()
        XCTAssertTrue(row.window == nil)
        XCTAssertGreaterThan(row.fittingSize.height, 0)
    }
}

// MARK: - Through the panels: the log line and panel.action

@MainActor
private final class NodePresenterRecorder: ExtensionPanelPresenting {
    var trees: [ExtensionPanelTree] = []
    func show(_ key: ExtensionPanelKey, title: String, node: ExtensionPanelTree, frame: NSRect?, activate: Bool) {
        trees.append(node)
    }
    func render(_ key: ExtensionPanelKey, node: ExtensionPanelTree) { trees.append(node) }
    func hide(_ key: ExtensionPanelKey) {}
    func isFocused(_ key: ExtensionPanelKey) -> Bool { false }
}

@MainActor
private final class NodeLines { var lines: [String] = [] }

@MainActor
final class ExtensionPanelNodesFlowTests: XCTestCase {
    private let ext = "com.test.panelnodes"
    private var key: ExtensionPanelKey { ExtensionPanelKey(extensionID: ext, viewID: "board") }

    private func make() throws -> (ExtensionPanels, NodePresenterRecorder, logs: NodeLines, events: NodeLines, clock: NodeClock) {
        let view = try JSONDecoder().decode(ViewContribution.self, from: Data(#"{"id":"board","title":"Board","kind":"panel"}"#.utf8))
        let presenter = NodePresenterRecorder(), logs = NodeLines(), events = NodeLines(), clock = NodeClock()
        let panels = ExtensionPanels(defaults: scratchDefaults("panelnodes"), now: { clock.t }, schedule: { _, _ in })
        let ext = ext
        panels.view = { e, id in e == ext && id == "board" ? view : nil }
        panels.emit = { e, event, payload in events.lines.append("\(e) \(event) \(payload)") }
        panels.log = { e, line in logs.lines.append("\(e) \(line)") }
        panels.presenter = presenter
        panels.screens = { (NSRect(x: 0, y: 0, width: 1440, height: 875), [NSRect(x: 0, y: 0, width: 1440, height: 875)]) }
        return (panels, presenter, logs, events, clock)
    }

    /// A cut tree writes one line to the extension's log and the rest is shown; a tree within the limits logs nothing.
    func testCutTreeLogsOneLineAndShowsTheRest() throws {
        let (panels, presenter, logs, _, clock) = try make()
        let long = String(repeating: "a", count: 4_001)
        let cut = cellJSON(#"{"type":"stack","children":[\#(nested(7)),{"type":"text","text":"\#(long)"}]}"#)
        XCTAssertTrue(panels.open(extensionID: ext, viewID: "board", nodeJSON: cut, activate: false) == nil)
        XCTAssertEqual(logs.lines, ["com.test.panelnodes panel board: tree cut to the panel limits: "
                                    + "1 node(s) past depth 8 dropped, 1 string(s) cut to 4000 characters"])
        guard case .board(let b)? = presenter.trees.last, case .stack(let s)? = b.cells.first?.child else { throw NotFound() }
        XCTAssertEqual(s.children.count, 2, "the rest renders")
        XCTAssertEqual(s.children.last, .text(PanelText(text: String(repeating: "a", count: 4_000), markdown: false)))

        clock.t += 1
        XCTAssertTrue(panels.update(extensionID: ext, viewID: "board", nodeJSON: cellJSON(#"{"type":"divider"}"#)) == nil)
        XCTAssertEqual(logs.lines.count, 1, "a tree within the limits logs nothing")
        clock.t += 1
        XCTAssertTrue(panels.update(extensionID: ext, viewID: "board", nodeJSON: cut) == nil)
        XCTAssertEqual(logs.lines.count, 2, "each cut tree logs its own line")
        XCTAssertEqual(panels.open(extensionID: ext, viewID: "board", nodeJSON: cellJSON(#"{"type":"nope"}"#), activate: false),
                       ExtensionPanels.badTree)
        XCTAssertEqual(logs.lines.count, 2, "a rejected tree is the call's error, not a log line")
    }

    /// A button in a board fires panel.action {view, action, value?} through the path the live presenter wires.
    func testButtonFiresPanelAction() throws {
        let (panels, presenter, _, events, _) = try make()
        let json = #"{"type":"board","cols":2,"rows":1,"cells":[{"x":0,"y":0,"child":{"type":"button","title":"Refresh","action":"refresh","value":"7"}},{"x":1,"y":0,"child":{"type":"button","title":"Stop","action":"stop"}}]}"#
        XCTAssertTrue(panels.open(extensionID: ext, viewID: "board", nodeJSON: json, activate: false) == nil)
        guard case .board(let b)? = presenter.trees.last else { throw NotFound() }
        let buttons = b.cells.compactMap { cell -> PanelButton? in
            if case .button(let btn)? = cell.child { return btn }
            return nil
        }
        XCTAssertEqual(buttons.count, 2)
        let key = key
        let actions = PanelActions(onAction: { id, value, _ in panels.action(key, id: id, value: value) }, openLink: { _ in })
        for btn in buttons { actions.press(btn) }
        XCTAssertEqual(events.lines, [
            #"com.test.panelnodes panel.action {"action":"refresh","value":"7","view":"board"}"#,
            #"com.test.panelnodes panel.action {"action":"stop","view":"board"}"#,
        ])
    }
}

@MainActor
private final class NodeClock { var t: TimeInterval = 100 }
