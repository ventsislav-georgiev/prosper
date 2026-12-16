import AppKit
import ProsperTerminal
import GhosttyTerminal
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1952: hovering a command block ("! cmd" / "$ cmd") in a live local pane shows a Copy pill on the pane's right edge.
/// The pointer is handed to commandHover directly (no event posted), the host is never in a window (windowShown seam),
/// the pasteboard is a private named one (never NSPasteboard.general), the settle item is kept and performed by hand.
@MainActor
final class XrayCommandPillTests: XCTestCase {
    typealias V = XrayGridMarksView
    static let lines = [
        "  Run this:",
        "",
        "  ! gcloud sql backups create --instance=canary --project=example",   // #2347: 65 columns, wraps at 80
        "    --description=probe",
        "",
        "plain prose here",
        "$ ls -la",
        "next",
        "⏺ ! echo hi",
        "",
        "  !nospace",
        "",
        "  ! ",
    ]

    /// Red if a "! " or "$ " head is missed, its wrapped rows are not joined as one line, the "! "/"$ " stays, a prose,
    /// blank or out-of-range row gives a block, a column-0 head takes the next row, or a Claude Code marker hides the head.
    func testTheBlockRule() {
        let l = Self.lines, cmd = "gcloud sql backups create --instance=canary --project=example --description=probe"
        XCTAssertEqual(V.commandBlock(l, at: 2, cols: 80), .init(row: 2, text: cmd, last: 3, col: 2))
        XCTAssertEqual(V.commandBlock(l, at: 3, cols: 80), .init(row: 2, text: cmd, last: 3, col: 2), "a continuation row finds its head")
        XCTAssertEqual(V.commandBlock(l, at: 6, cols: 80), .init(row: 6, text: "ls -la", last: 6, col: 0))
        XCTAssertEqual(V.commandBlock(l, at: 8, cols: 80), .init(row: 8, text: "echo hi", last: 8, col: 2))
        for row in [0, 1, 4, 5, 7, 9, 10, 11, 12, -1, 13] {
            XCTAssertTrue(V.commandBlock(l, at: row, cols: 80) == nil, "row \(row)")
        }
    }

    /// Red if a token Claude Code split at a full row gets a space, or a trailing " \" keeps its backslash.
    func testTheJoinRule() {
        // the head row fills 20 columns: the URL was split mid-way
        XCTAssertEqual(V.commandBlock(["  ! https://ex.com/a", "  /b/c"], at: 1, cols: 20), .init(row: 0, text: "https://ex.com/a/b/c", last: 1, col: 2))
        // #2347: at 80 columns the same head row is short: "/b/c" would have fit after it, so it is no wrap
        XCTAssertEqual(V.commandBlock(["  ! https://ex.com/a", "  /b/c"], at: 0, cols: 80), .init(row: 0, text: "https://ex.com/a", last: 0, col: 2))
        XCTAssertTrue(V.commandBlock(["  ! https://ex.com/a", "  /b/c"], at: 1, cols: 80) == nil)
        XCTAssertEqual(V.commandBlock(["  $ make \\", "    all"], at: 0, cols: 80), .init(row: 0, text: "make all", last: 1, col: 2))
    }

    /// #2347: red if a row indented under a head joins it while the row above it did not reach the wrap edge (the
    /// operator's Run sent "... owner/repo 2."), or if a head row that reached the edge stops taking its next row.
    func testOnlyARealWrapJoins() {
        let list = ["  1.", "  ! gh workflow disable release.yml -R owner/repo", "  2.", "  ! echo yes | sh push.sh --no-refresh", "  3."]
        XCTAssertEqual(V.commandBlock(list, at: 1, cols: 160), .init(row: 1, text: "gh workflow disable release.yml -R owner/repo", last: 1, col: 2))
        XCTAssertEqual(V.commandBlock(list, at: 3, cols: 160), .init(row: 3, text: "echo yes | sh push.sh --no-refresh", last: 3, col: 2))
        for row in [0, 2, 4] { XCTAssertTrue(V.commandBlock(list, at: row, cols: 160) == nil, "row \(row)") }
        // a short head, then prose at the same indent: the head alone
        let prose = ["  ! make test", "  This runs the whole suite and takes a few minutes."]
        XCTAssertEqual(V.commandBlock(prose, at: 0, cols: 80), .init(row: 0, text: "make test", last: 0, col: 2))
        XCTAssertTrue(V.commandBlock(prose, at: 1, cols: 80) == nil)
        // a head row that reached the edge (40 columns; "--region=eu" would not fit in 45) takes its next row
        let wrap = ["  ! gcloud run deploy api --project=demo", "  --region=eu"]
        XCTAssertEqual(V.commandBlock(wrap, at: 1, cols: 45), .init(row: 0, text: "gcloud run deploy api --project=demo --region=eu", last: 1, col: 2))
        // the edge itself (#2354: the box is cols less Claude Code's 1-column margin): at 53 columns " --region=eu" would
        // just have fit (no wrap), at 52 it would not
        XCTAssertEqual(V.commandBlock(wrap, at: 0, cols: 53), .init(row: 0, text: "gcloud run deploy api --project=demo", last: 0, col: 2))
        XCTAssertEqual(V.commandBlock(wrap, at: 0, cols: 52)?.last, 1)
        // no grid width known: no row counts as a wrap
        XCTAssertEqual(V.commandBlock(wrap, at: 0, cols: 0)?.last, 0)
    }

    /// #2354: two "!" commands Claude Code v2.1.332 itself wrapped at 107 columns, then its ⎿ output block, as
    /// ProsperApp ctl sessions.screen read them (rows copied as captured; "\u{A0}" is the no-break space after ⎿). The
    /// first was typed with a leading space ("!  echo"), the second plain ("! echo"): a column-0 head, continuation rows
    /// indented 2, every row ending 1 to 9 columns short of 107 at a word break.
    static let capture = [
        "!  echo wrap-capture-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike",
        "  november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three four",
        "  five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen",
        "  nineteen twenty twentyone twentytwo twentythree twentyfour twentyfive twentysix twentyseven twentyeight",
        "  twentynine thirty end-of-line",
        "  ⎿ \u{A0}wrap-capture-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike",
        "     november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three",
        "     four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen",
        "     nineteen twenty twentyone twentytwo twentythree twentyfour twentyfive twentysix twentyseven",
        "     twentyeight twentynine thirty end-of-line",
        "",
        "! echo wrap-clean-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike",
        "  november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three four",
        "  five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen",
        "  end-of-line",
        "  ⎿ \u{A0}wrap-clean-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november",
        "     oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three four five",
        "     six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen",
        "     end-of-line",
        "",
    ]
    static let captureCols = 107
    static let captured = "echo wrap-capture-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike "
        + "november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three four five six "
        + "seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone "
        + "twentytwo twentythree twentyfour twentyfive twentysix twentyseven twentyeight twentynine thirty end-of-line"
    static let capturedClean = "echo wrap-clean-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima "
        + "mike november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three four five "
        + "six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen end-of-line"

    /// #2354: red if a row of a command Claude Code wrapped is left out (a column-0 head taking no continuation, or the
    /// box read as the full 107 columns: the 98-column row before "nineteen" ends 9 short), or if any ⎿ output row
    /// joins the command or reads as a block of its own.
    func testTheCapturedWrapJoinsWhole() {
        let c = Self.capture, cols = Self.captureCols
        XCTAssertEqual(c.count, 20)
        for row in 0...4 {
            XCTAssertEqual(V.commandBlock(c, at: row, cols: cols), .init(row: 0, text: Self.captured, last: 4, col: 0), "row \(row)")
        }
        for row in 11...14 {
            XCTAssertEqual(V.commandBlock(c, at: row, cols: cols), .init(row: 11, text: Self.capturedClean, last: 14, col: 0), "row \(row)")
        }
        for row in [5, 6, 7, 8, 9, 10, 15, 16, 17, 18, 19] {
            XCTAssertTrue(V.commandBlock(c, at: row, cols: cols) == nil, "row \(row)")
        }
    }

    /// #2354: the box measured from the capture is cols - 1. Red if a real line break joins (a next word that would have
    /// ended at column 106 fits: a multi-line command's own newline), if the capture's own edge (ending at 107) stops
    /// joining, if a column-0 row (shell output) joins a column-0 head, if the ⎿ block joins under a row that filled the
    /// box, or if a token split at the box's end gets a space (and one split at a short row gets none).
    func testTheWrapBoxIsColsLessTheMargin() {
        let c = Self.capture, cols = Self.captureCols
        XCTAssertEqual(V.wrapMargin, 1)
        XCTAssertEqual(c[2].count, 98)
        XCTAssertEqual(V.commandBlock([c[0], c[1], c[2], "  sixteen"], at: 0, cols: cols)?.last, 2, "a line break, not a wrap")
        XCTAssertTrue(V.commandBlock([c[0], c[1], c[2], "  sixteen"], at: 3, cols: cols) == nil)
        XCTAssertEqual(V.commandBlock([c[0], c[1], c[2], "  nineteen"], at: 0, cols: cols)?.last, 3)
        XCTAssertEqual(c[12].count, cols - 1)
        XCTAssertEqual(V.commandBlock([c[11], c[12], "five six"], at: 0, cols: cols)?.last, 1, "column 0: not a continuation")
        XCTAssertEqual(V.commandBlock([c[11], c[12], c[15]], at: 0, cols: cols)?.last, 1, "⎿ never joins")
        XCTAssertTrue(V.commandBlock([c[11], c[12], c[15]], at: 2, cols: cols) == nil)
        XCTAssertEqual(V.commandBlock(["! https://ex.com/abc", "  /d/e"], at: 1, cols: 21), .init(row: 0, text: "https://ex.com/abc/d/e", last: 1, col: 0))
        XCTAssertEqual(V.commandBlock(["! https://ex.com/abc", "  /d/e"], at: 1, cols: 22)?.text, "https://ex.com/abc /d/e")

        // The screen join alone (no transcript line matches) cannot tell a wrapped command from prose under it: a "! cmd"
        // line in Claude's prose (105 columns) with prose rows under it, at the operator's ~108-column pane (estimated
        // from the report's screenshot). Each next first token would not have fit (110, 109, 110 > 107), so geometry
        // reads all four rows as one wrapped command; the parent (box 108) joined them too. At 110 columns the parent
        // left the head alone (110 > 110 is false) and the measured box (109) joins it: the one-column cost. This row
        // pins that fallback; the transcript's line narrows it to the head row (#2393, CommandSources.resolve, pinned in
        // CommandSourceTests.testTheOperatorsCaseTakesTheLineOnly).
        let prose = [
            "  ! cd /Users/example/.todos/proj-1/work/42200/dns/terraform-stack-eu && make apply PROJECT=dns LAYER=dns",
            "  Once the two new DNS names resolve, I will confirm that the api image with the new plugin is now on",
            "  running in every environment. Then I will put the plugin and the outbound name changes back (landing",
            "  #26060) and watch the rollout. The other two workers are still running now.",
        ]
        XCTAssertEqual(prose.first?.count, 105)
        XCTAssertEqual(V.commandBlock(prose, at: 0, cols: 108)?.last, 3, "the screen join alone: the transcript narrows it")
    }

    /// #2401: red if a column-0 "$ " head in a plain shell takes an indented output row as its continuation because the
    /// head row filled the wrap box (at cols - 1 or at cols), or if Claude Code's own column-0 "! cmd" echo in the same
    /// geometry (the capture's shape: continuation indented 2) stops joining.
    func testAColumn0ShellPromptTakesNoIndentedOutput() {
        let cmd = "grep -rn --include=*.swift 'commandBlock' app/Sources app/Tests docs/notes.md", cols = 80
        let output = "  app/Sources/ProsperApp/AgentWindow/XrayGridMarks.swift:449: commandBlock"
        for head in ["$ " + cmd, "$ " + cmd + "/"] {
            XCTAssertGreaterThanOrEqual(head.count, cols - V.wrapMargin, "the head row fills the box")
            let rows = [head, output, "$ "]
            XCTAssertEqual(V.commandBlock(rows, at: 0, cols: cols)?.last, 0, head)
            XCTAssertTrue(V.commandBlock(rows, at: 1, cols: cols) == nil, "output is no command")
            // the same rows as Claude Code's "! cmd" echo: a wrap
            let echo = ["!" + head.dropFirst(), output]
            XCTAssertEqual(V.commandBlock(echo, at: 1, cols: cols)?.last, 1, head)
        }
        // an indented "$ " head (Claude's prose) still takes its wrap; the captured column-0 "!" echo still joins whole
        XCTAssertEqual(V.commandBlock(["  $ " + cmd.prefix(74), "  --color=never"], at: 0, cols: cols)?.last, 1)
        XCTAssertEqual(V.commandBlock(Self.capture, at: 3, cols: Self.captureCols)?.last, 4)
    }

    /// #2354: red if Copy or Run on any row of the captured wrap takes less than the whole one-line command, or a click on
    /// its ⎿ output copies anything.
    func testRunAndCopyTakeTheCapturedWrapWhole() throws {
        let r = try rig(Self.capture), m = r.marks
        r.v.gridMetrics = TerminalGridMetrics(columns: UInt16(Self.captureCols), rows: 24, widthPixels: 1712, heightPixels: 816,
                                              cellWidthPixels: 16, cellHeightPixels: 34)
        let pb = NSPasteboard(name: .init("eu.illegible.prosper.test.2354.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        r.v.pasteboard = { pb }
        var sent: [String] = []
        r.t.runOff = { _ in nil }
        r.t.run = { _, text, tell in sent.append(text); tell(AgentWindowText.ran) }
        m.commandHover(Self.at(row: 3))
        m.copyCommand()
        XCTAssertEqual(pb.string(forType: .string), Self.captured)
        m.runCommand()
        XCTAssertEqual(sent.last, Self.captured)
        m.hideCommand()
        m.commandHover(Self.at(row: 14))
        m.copyCommand()
        XCTAssertEqual(pb.string(forType: .string), Self.capturedClean)
        m.runCommand()
        XCTAssertEqual(sent.last, Self.capturedClean)
        XCTAssertEqual(sent.count, 2)
        m.hideCommand()
        pb.clearContents()
        m.commandHover(Self.at(row: 7))
        m.copyCommand()
        XCTAssertTrue(pb.string(forType: .string) == nil, "the ⎿ block is no command")
    }

    @MainActor
    final class Rig {
        let t: AgentTerminalController
        let v: AgentTerminalHostView
        var items: [DispatchWorkItem] = []
        init(t: AgentTerminalController, v: AgentTerminalHostView) { (self.t, self.v) = (t, v) }
        var marks: XrayGridMarksView { v.marks }
        func settle() { for i in items where !i.isCancelled { i.perform() } }
    }

    /// A live local terminal (never in a window), cells 8 x 17 points through the cellAt seam, the grid settled.
    func rig(_ viewport: [String] = XrayCommandPillTests.lines) throws -> Rig {   // Gate B plays no part
        let t = AgentTerminalController()
        let v = AgentTerminalHostView.make(frame: NSRect(x: 0, y: 0, width: 648, height: 410))
        let r = Rig(t: t, v: v)
        t.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        t.makeScreen = { AgentTerminalTests.FakeScreen($0) }
        v.owner = t
        t.view = v
        v.gridMetrics = TerminalGridMetrics(columns: 80, rows: 24, widthPixels: 1280, heightPixels: 816, cellWidthPixels: 16, cellHeightPixels: 34)
        v.viewportText = { viewport.joined(separator: "\n") }
        v.cellAt = { p in (Int(p.x / 8), Int(p.y / 17)) }
        v.marks.windowShown = { _ in true }
        v.marks.after = { [weak r] _, item in r?.items.append(item) }
        t.attach(AgentSessionKey(dir: "/Users/example/dch", name: "api"))
        t.gridChanged(cols: 80, rows: 24)
        t.gridChanged(cols: 80, rows: 24, generation: t.generation)
        XCTAssertEqual(t.phase, .live)
        r.settle()
        XCTAssertTrue(v.marks.settle == nil)
        return r
    }

    static func at(row: Int) -> CGPoint { CGPoint(x: 40, y: CGFloat(row) * 17 + 5) }

    /// Red if the pill is missing on a command row, sits off the head row or off the right edge, shows on prose, reads the
    /// viewport per move, or lacks its tooltip and label. #2040: a shown pill stays on prose and when the pointer leaves.
    func testHoverShowsThePillOnTheHeadRowAtTheRightEdge() throws {
        let r = try rig(), m = r.marks
        m.commandHover(Self.at(row: 3))
        XCTAssertEqual(m.hoveredCommand?.row, 2)
        XCTAssertFalse(m.pill.isHidden)
        XCTAssertEqual(m.pill.frame.midY, AgentTerminalHostView.gridOrigin.y + 2 * 17 + 8.5, accuracy: 0.01, "#1954: centred on the head row")
        XCTAssertEqual(m.pill.frame.maxX, m.bounds.width - 4, accuracy: 0.01)
        XCTAssertEqual(m.commandReads, 1)
        m.commandHover(CGPoint(x: 100, y: 3 * 17 + 9))
        XCTAssertEqual(m.commandReads, 1, "a move in the same row reads nothing")
        m.hideCommand()
        m.commandHover(Self.at(row: 5))
        XCTAssertTrue(m.pill.isHidden, "prose")
        XCTAssertTrue(m.hoveredCommand == nil)
        // #2356: the move above stays in the pill's #1954 corridor, which returns before the row check; with the pill
        // hidden there is no corridor, so this move in the same prose row is the one the per-row read rule decides.
        let reads = m.commandReads
        m.commandHover(CGPoint(x: 100, y: 5 * 17 + 9))
        XCTAssertEqual(m.commandReads, reads, "a move in the same row reads nothing, no pill shown")
        m.commandHover(Self.at(row: 2))
        XCTAssertFalse(m.pill.isHidden)
        m.commandHover(Self.at(row: 5))
        XCTAssertFalse(m.pill.isHidden, "#2040: prose after a command keeps it")
        m.commandHover(nil)
        XCTAssertFalse(m.pill.isHidden, "#2040: the pointer left: kept")
        XCTAssertEqual(m.pill.copy.toolTip, "Copy command")
        XCTAssertEqual(m.pill.copy.accessibilityLabel(), "Copy command")
    }

    /// Red if any point outside the shown pill takes a click, the pill's button does not, or a hidden pill takes one.
    /// #1953: the pill is 3 x 21 = 63 pt wide: Copy on its left half, Run on its right half, both take their clicks.
    func testHitTestIsNilOutsideThePill() throws {
        let r = try rig(), m = r.marks
        let centre = CGPoint(x: m.bounds.width - 4 - 17, y: AgentTerminalHostView.gridOrigin.y + 2 * 17 + 8)
        let left = CGPoint(x: m.bounds.width - 4 - 63 + 10, y: centre.y)
        let inHost = { (p: CGPoint) in r.v.convert(p, from: m) }
        XCTAssertTrue(m.hitTest(inHost(centre)) == nil, "hidden pill")
        m.commandHover(Self.at(row: 2))
        XCTAssertFalse(m.pill.isHidden)
        m.pill.layoutSubtreeIfNeeded()
        XCTAssertTrue(m.hitTest(inHost(centre)) === m.pill.run, "#1953: the right half is Run")
        XCTAssertTrue(r.v.hitTest(inHost(centre)) === m.pill.run, "through the terminal's own hitTest")
        XCTAssertTrue(m.hitTest(inHost(left)) === m.pill.copy, "#1953: the left half is Copy, inside the wider pill")
        XCTAssertTrue(r.v.hitTest(inHost(left)) === m.pill.copy)
        XCTAssertEqual(m.pill.copy.frame.width, m.pill.run.frame.width, accuracy: 0.01, "both the same size")
        for p in [CGPoint(x: 10, y: 10), CGPoint(x: 40, y: AgentTerminalHostView.gridOrigin.y + 2 * 17 + 8),
                  CGPoint(x: centre.x, y: centre.y + 17)] {
            XCTAssertTrue(m.hitTest(inHost(p)) == nil, "\(p)")
            XCTAssertTrue(r.v.hitTest(inHost(p)) === r.v, "\(p)")
        }
        m.hideCommand()
        XCTAssertTrue(m.hitTest(inHost(centre)) == nil, "hidden again: the overlay never keeps the click")
    }

    /// Red if Copy keeps the "! " / "$ ", writes anywhere but the host's pasteboard, shows no "Copied", or the button is
    /// not wired to it.
    func testCopyStripsThePrefixAndSaysCopied() throws {
        let r = try rig(), m = r.marks
        let pb = NSPasteboard(name: .init("eu.illegible.prosper.test.1952.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        r.v.pasteboard = { pb }
        XCTAssertTrue(m.pill.copy.target === m)
        XCTAssertEqual(m.pill.copy.action, #selector(XrayGridMarksView.copyCommand))
        m.commandHover(Self.at(row: 6))
        m.copyCommand()
        XCTAssertEqual(pb.string(forType: .string), "ls -la")
        XCTAssertEqual(r.t.notice, XrayGridMarksView.copiedText)
        m.commandHover(Self.at(row: 3))
        m.copyCommand()
        XCTAssertEqual(pb.string(forType: .string), "gcloud sql backups create --instance=canary --project=example --description=probe")
        m.hideCommand()
        pb.clearContents()
        m.commandHover(Self.at(row: 5))
        m.copyCommand()
        XCTAssertTrue(pb.string(forType: .string) == nil, "no block: nothing copied")
    }

    /// #2040: red if output that leaves the block as it was hides the pill, a move before the settle does not show it, or a
    /// resize keeps it.
    func testOutputKeepsItAndAResizeHidesIt() throws {
        let r = try rig(), m = r.marks
        m.commandHover(Self.at(row: 2))
        XCTAssertFalse(m.pill.isHidden)
        m.output()
        XCTAssertFalse(m.pill.isHidden, "#2040: the block did not change")
        m.commandHover(Self.at(row: 6))
        XCTAssertTrue(m.settle != nil)
        XCTAssertEqual(m.hoveredCommand?.row, 6, "#2040: shown before the settle")
        XCTAssertFalse(m.pill.isHidden)
        m.output(resized: true)
        XCTAssertTrue(m.pill.isHidden, "a resize")
    }

    /// A rig whose viewport is `vp` (changed by the row) and whose viewport reads are counted in `reads`.
    final class Screen {
        var vp: [String]
        var reads = 0
        init(_ vp: [String]) { self.vp = vp }
    }
    func screen(_ r: Rig, _ vp: [String] = XrayCommandPillTests.lines) -> Screen {
        let s = Screen(vp)
        r.v.viewportText = { [unowned s] in s.reads += 1; return s.vp.joined(separator: "\n") }
        return s
    }

    /// #2040: red if a drain that leaves the block's rows as they were hides the pill or moves it, or Copy then copies
    /// anything but the command.
    func testOutputThatLeavesTheBlockKeepsThePill() throws {
        let r = try rig(), m = r.marks, s = screen(r)
        let pb = NSPasteboard(name: .init("eu.illegible.prosper.test.2040.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        r.v.pasteboard = { pb }
        m.commandHover(Self.at(row: 3))
        let frame = m.pill.frame
        for i in 0..<4 {
            s.vp[7] = "status \(i)"   // a status line redraw elsewhere
            m.output()
            XCTAssertFalse(m.pill.isHidden, "drain \(i)")
            XCTAssertEqual(m.pill.frame, frame, "drain \(i)")
        }
        r.settle()
        XCTAssertFalse(m.pill.isHidden, "the settle")
        m.copyCommand()
        XCTAssertEqual(pb.string(forType: .string), "gcloud sql backups create --instance=canary --project=example --description=probe")
    }

    /// #2040: red if output that pushes the block up a row (the same text) or rewrites it keeps the pill on the old row.
    func testOutputThatMovesTheBlockHidesIt() throws {
        let r = try rig(), m = r.marks, s = screen(r)
        m.commandHover(Self.at(row: 3))
        XCTAssertFalse(m.pill.isHidden)
        s.vp = Array(Self.lines.dropFirst()) + ["new output"]
        m.output()
        XCTAssertTrue(m.pill.isHidden, "pushed up one row")
        XCTAssertTrue(m.hoveredCommand == nil)
        m.commandHover(Self.at(row: 5))
        XCTAssertEqual(m.hoveredCommand?.row, 5, "the next move reads again")
        s.vp[5] = "$ ls -l"
        m.output()
        XCTAssertTrue(m.pill.isHidden, "the text changed in place")
    }

    /// #2040: red if a move onto a row with no command (prose, blank, two rows off the corridor) hides the pill or
    /// changes the command it copies.
    func testANonCommandRowKeepsThePill() throws {
        let r = try rig(), m = r.marks
        m.commandHover(Self.at(row: 6))
        for row in [0, 1, 4, 9, 11] {
            m.commandHover(Self.at(row: row))
            XCTAssertFalse(m.pill.isHidden, "row \(row)")
            XCTAssertEqual(m.hoveredCommand?.text, "ls -la", "row \(row)")
        }
    }

    /// #2040: red if hovering another command (during output too) leaves the pill on the first, or Copy takes the old text.
    func testAnotherCommandMovesThePill() throws {
        let r = try rig(), m = r.marks
        let pb = NSPasteboard(name: .init("eu.illegible.prosper.test.2040.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        r.v.pasteboard = { pb }
        m.commandHover(Self.at(row: 2))
        let first = m.pill.frame
        m.output()   // not settled: the next command still shows
        m.commandHover(Self.at(row: 8))
        XCTAssertFalse(m.pill.isHidden)
        XCTAssertEqual(m.hoveredCommand?.row, 8)
        XCTAssertNotEqual(m.pill.frame.minY, first.minY)
        m.copyCommand()
        XCTAssertEqual(pb.string(forType: .string), "echo hi")
    }

    /// #2040: red if Run sends or Copy copies after the text under the shown row changed (between show and click), or
    /// the pill stays up after such a click.
    func testAClickAfterTheTextChangedDoesNothing() throws {
        let r = try rig(), m = r.marks, s = screen(r)
        let pb = NSPasteboard(name: .init("eu.illegible.prosper.test.2040.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        r.v.pasteboard = { pb }
        var sent: [String] = []
        r.t.runOff = { _ in nil }
        r.t.run = { _, text, tell in sent.append(text); tell(AgentWindowText.ran) }
        m.commandHover(Self.at(row: 6))
        s.vp[6] = "$ rm -rf build"
        m.runCommand()
        XCTAssertEqual(sent, [], "Run: never a command not shown")
        XCTAssertTrue(m.pill.isHidden)
        s.vp[6] = "$ ls -la"
        m.commandHover(Self.at(row: 6))
        XCTAssertFalse(m.pill.isHidden)
        s.vp[6] = "$ ls -l"
        m.copyCommand()
        XCTAssertTrue(pb.string(forType: .string) == nil, "Copy: nothing")
        XCTAssertNotEqual(r.t.notice, XrayGridMarksView.copiedText)
        XCTAssertTrue(m.pill.isHidden)
        s.vp[6] = "$ ls -la"
        m.commandHover(Self.at(row: 6))
        m.runCommand()
        XCTAssertEqual(sent, ["ls -la"], "unchanged: it runs")
    }

    /// #2040: red if a drain reads the viewport while no pill is shown (and no marks are drawn), or more than once per
    /// drain while one is.
    func testNoViewportReadPerDrainWithoutAPill() throws {
        let r = try rig(), m = r.marks, s = screen(r)
        for _ in 0..<5 { m.output() }
        XCTAssertEqual(s.reads, 0, "no pill")
        m.commandHover(Self.at(row: 2))
        XCTAssertEqual(s.reads, 1)
        for _ in 0..<3 { m.output() }
        XCTAssertEqual(s.reads, 4, "one per drain while the pill is up")
        m.hideCommand()
        for _ in 0..<3 { m.output() }
        XCTAssertEqual(s.reads, 4, "hidden again: none")
    }

    /// Red if an unfocused pane, a window not shown or a pane not live shows the pill.
    func testOnlyALiveLocalFocusedPane() throws {
        let r = try rig(), m = r.marks
        r.t.paneFocused = { false }
        m.commandHover(Self.at(row: 2))
        XCTAssertTrue(m.pill.isHidden, "unfocused")
        r.t.paneFocused = { true }
        m.windowShown = { _ in false }
        m.commandHover(Self.at(row: 2))
        XCTAssertTrue(m.pill.isHidden, "window not shown")
        m.windowShown = { _ in true }
        m.commandHover(Self.at(row: 2))
        XCTAssertFalse(m.pill.isHidden)
        r.t.detach()
        m.commandHover(Self.at(row: 3))
        XCTAssertTrue(m.pill.isHidden, "not live")
    }

    /// #1954: red if a move from the continuation row to the row above the head (on the way to the pill) hides it or
    /// reads the viewport, a move two rows off the block keeps it, or a move left of the block's column keeps it.
    func testTheCorridorKeepsThePillOnTheWayToIt() throws {
        let r = try rig(), m = r.marks
        m.commandHover(Self.at(row: 3))
        XCTAssertFalse(m.pill.isHidden)
        XCTAssertEqual(m.commandReads, 1)
        for p in [Self.at(row: 1), CGPoint(x: m.bounds.width - 60, y: 1 * 17 + 5), Self.at(row: 4),
                  CGPoint(x: m.bounds.width - 1, y: 4 * 17 + 5)] {
            m.commandHover(p)
            XCTAssertFalse(m.pill.isHidden, "\(p)")
            XCTAssertEqual(m.commandReads, 1, "inside the corridor: no viewport read \(p)")
        }
        m.commandHover(Self.at(row: 0))
        XCTAssertFalse(m.pill.isHidden, "#2040: two rows above the head, no command there: kept")
        XCTAssertEqual(m.commandReads, 2, "outside it: one read for the new row")
        m.commandHover(Self.at(row: 3))
        XCTAssertFalse(m.pill.isHidden)
        XCTAssertEqual(m.commandReads, 2, "#2040: the kept pill keeps its corridor, so its own row reads nothing")
        m.commandHover(Self.at(row: 5))
        XCTAssertEqual(m.commandReads, 3, "two rows below the block's last row: read")
        m.commandHover(Self.at(row: 3))
        m.commandHover(CGPoint(x: 10, y: 1 * 17 + 5))
        XCTAssertEqual(m.commandReads, 4, "left of the block's column, outside the corridor: read")
        XCTAssertEqual(m.hoveredCommand?.row, 2, "#2040: no other command there: kept")
    }

    /// QA R1954 f1: red if a corridor slack row that is another command's row keeps the first command (no read), so the
    /// pill and Copy stay on it while the pointer is on the next, in either direction, at column 0 or indented.
    func testAnAdjacentCommandIsNotSlack() throws {
        for (pair, texts) in [(["$ npm install", "$ npm test"], ["npm install", "npm test"]), (["  $ a", "  $ b"], ["a", "b"])] {
            let r = try rig(pair + ["", "prose"]), m = r.marks
            let pb = NSPasteboard(name: .init("eu.illegible.prosper.test.1954.\(UUID().uuidString)"))
            defer { pb.releaseGlobally() }
            r.v.pasteboard = { pb }
            for (row, i) in [(0, 0), (1, 1), (0, 0)] {
                m.commandHover(Self.at(row: row))
                XCTAssertFalse(m.pill.isHidden, "\(pair) row \(row)")
                XCTAssertEqual(m.hoveredCommand?.row, row, "\(pair)")
                m.copyCommand()
                XCTAssertEqual(pb.string(forType: .string), texts[i], "\(pair) row \(row)")
            }
            XCTAssertEqual(m.commandReads, 3, "each new command row reads once")
        }
    }

    /// #1954: red if the pill is one cell high, leaves the overlay's bounds, or its width does not scale with its height.
    func testThePillIsTallerThanACellAndInsideBounds() throws {
        // row 23's padded pill would end at 2 + 23 * 17 + 19 = 412, past the 410 pt overlay: it is moved up
        let r = try rig(["  ! top"] + Array(repeating: "", count: 22) + ["  $ ls"]), m = r.marks
        XCTAssertEqual(m.bounds.height, 410)
        for row in [0, 23] {
            m.commandHover(Self.at(row: row))
            XCTAssertFalse(m.pill.isHidden)
            XCTAssertEqual(m.pill.frame.height, 17 + 4, accuracy: 0.01)
            XCTAssertEqual(m.pill.frame.width, 3 * (17 + 4), accuracy: 0.01, "#1953: two buttons, each 1.5 x its height")
            XCTAssertTrue(m.bounds.contains(m.pill.frame), "\(m.pill.frame) in \(m.bounds)")
        }
    }

    /// #1954: the scroll hide (AgentTerminalHostView.scrollWheel) needs an NSEvent, so this drives the hideCommand it calls:
    /// red if the corridor outlives a hide (a move in it would then keep a hidden pill's block without a read).
    func testAHideDropsTheCorridor() throws {
        let r = try rig(), m = r.marks
        m.commandHover(Self.at(row: 3))
        m.hideCommand()
        XCTAssertTrue(m.commandCorridor.isNull)
        m.commandHover(Self.at(row: 1))
        XCTAssertTrue(m.pill.isHidden)
        XCTAssertEqual(m.commandReads, 2)
    }

    // MARK: #1953: Run

    /// Red if Run is not wired, sends anything but the hovered command (prefix stripped) to the pane's own session, or its
    /// outcome does not show in the pane; or a click with no block sends.
    func testRunSendsTheHoveredCommandToThePanesSession() throws {
        let r = try rig(), m = r.marks
        var sent: [(AgentSessionKey?, String)] = []
        r.t.runOff = { _ in nil }
        r.t.run = { key, text, tell in sent.append((key, text)); tell(AgentWindowText.ran) }
        XCTAssertTrue(m.pill.run.target === m)
        XCTAssertEqual(m.pill.run.action, #selector(XrayGridMarksView.runCommand))
        m.commandHover(Self.at(row: 3))
        m.runCommand()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.last?.0, AgentSessionKey(dir: "/Users/example/dch", name: "api"))
        XCTAssertEqual(sent.last?.1, "gcloud sql backups create --instance=canary --project=example --description=probe")
        XCTAssertEqual(r.t.notice, AgentWindowText.ran)
        m.hideCommand()
        m.commandHover(Self.at(row: 5))
        m.runCommand()
        XCTAssertEqual(sent.count, 1, "no block: nothing sent")
    }

    /// Red if Run stays on while the session cannot take it (working, blocked, unknown), its tooltip does not say why, it
    /// stays off once the session is idle again, or either button lacks its label.
    func testRunIsOffWithItsReasonUnlessIdleOrDone() throws {
        let r = try rig(), m = r.marks
        var off: String? = AgentWindowText.working
        r.t.runOff = { _ in off }
        m.commandHover(Self.at(row: 6))
        XCTAssertFalse(m.pill.run.isEnabled)
        XCTAssertEqual(m.pill.run.toolTip, "Run command: " + AgentWindowText.working)
        XCTAssertTrue(m.pill.copy.isEnabled, "Copy is never off")
        m.hideCommand()
        off = AgentWindowText.blocked
        m.commandHover(Self.at(row: 6))
        XCTAssertFalse(m.pill.run.isEnabled)
        XCTAssertEqual(m.pill.run.toolTip, "Run command: " + AgentWindowText.blocked)
        m.hideCommand()
        off = nil
        m.commandHover(Self.at(row: 6))
        XCTAssertTrue(m.pill.run.isEnabled)
        XCTAssertEqual(m.pill.run.toolTip, "Run command")
        XCTAssertEqual(m.pill.run.accessibilityLabel(), "Run command")
        XCTAssertEqual(m.pill.copy.accessibilityLabel(), "Copy command")
        XCTAssertEqual(AgentTerminalController().runOff(nil), AgentWindowText.notRunning, "unwired: off")
    }

    /// Red if a move onto the wider pill's Run half hides it or reads the viewport.
    func testTheWiderPillKeepsItselfUnderThePointer() throws {
        let r = try rig(), m = r.marks
        m.commandHover(Self.at(row: 3))
        let onRun = CGPoint(x: m.pill.frame.maxX - 5, y: m.pill.frame.midY)
        let onCopy = CGPoint(x: m.pill.frame.minX + 5, y: m.pill.frame.midY)
        for p in [onCopy, onRun] {
            m.commandHover(p)
            XCTAssertFalse(m.pill.isHidden, "\(p)")
            XCTAssertEqual(m.commandReads, 1, "\(p)")
        }
    }

    // Through the window's interaction: the composer's path, a fake dch IO (never a real dch).

    static let key = AgentWindowInteractionTests.key
    typealias Fake = AgentWindowInteractionTests.MessageFake

    func interaction(_ f: Fake) -> AgentWindowInteraction {
        let c = AgentIslandController()
        c.io = f.io
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        c.autoAllowOn = { false }
        c.after = { _, _ in }
        c.onSessions = { _ in }
        let i = AgentWindowInteraction()
        i.controller = c
        i.pause = { _ in }
        i.readQueue = { $0() }
        return i
    }

    func session(_ state: AgentState) -> AgentSession { AgentSession(key: Self.key, alias: "", activity: 1, state: state, agents: 0) }

    func until(_ what: String, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !cond(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(cond(), what)
    }

    /// Red if Run sends without the "! " prefix, through anything but one --say, with no live row, only for the followed
    /// session (R1: a side-by-side pane's own idle session runs too), or says nothing on success. #2260: a Claude row's
    /// list state (working, blocked) never turns Run off.
    func testRunSendsBangCommandToThePanesSession() {
        let f = Fake(statuses: ["idle", "working"])
        let i = interaction(f)
        var told: [String] = []
        for state in [AgentState.working, .blocked, .idle, .done] { XCTAssertNil(i.runOff(session(state)), "\(state)") }
        XCTAssertEqual(i.runOff(nil), AgentWindowText.notRunning, "no live row: off")
        i.run("ls -la", session: nil) { told.append($0) }
        XCTAssertEqual(told.last, AgentWindowText.notRunning)
        XCTAssertEqual(f.lock.withLock { f.says }, [], "nothing typed with no live row")
        // the followed (focused) session is another one: the pane's own idle session still runs
        i.follow(AgentSession(key: AgentSessionKey(dir: Self.key.dir, name: "focused"), alias: "", activity: 1, state: .idle, agents: 0))
        XCTAssertTrue(i.runOff(session(.idle)) == nil)
        i.run("ls -la", session: session(.idle)) { told.append($0) }
        until("ran") { !i.busy }
        XCTAssertEqual(f.lock.withLock { f.says }, ["! ls -la"])
        XCTAssertEqual(told.last, AgentWindowText.ran)
    }

    // #2260: Run gates on Claude's screen (an empty composer, no prompt), never on dch's busy state.

    static let draftScreen = "⏺ Done.\n\n" + AgentWindowInteractionTests.rule + "\n❯ fix the build\n" + AgentWindowInteractionTests.rule

    func runVia(_ f: Fake, _ state: AgentState = .idle, foreground: Bool? = nil) -> [String] {
        let i = interaction(f)
        var told: [String] = [], s = session(state)
        s.claudeForeground = foreground
        i.run("gh pr merge 588", session: s) { told.append($0) }
        until("answered") { !told.isEmpty }
        return told
    }

    /// (a) Red if an idle session with an empty composer does not get "! <command>" typed or says anything but Sent.
    func testRunIdleEmptyComposerSends() {
        let f = Fake(statuses: ["idle", "working"])
        XCTAssertEqual(runVia(f), [AgentWindowText.ran])
        XCTAssertEqual(f.lock.withLock { f.says }, ["! gh pr merge 588"])
    }

    /// (b) the bug: red if a session dch (or the list) reports working, with an empty composer, is refused instead of
    /// getting the command typed, or the notice claims anything but the queued wording.
    func testRunWhileWorkingWithAnEmptyComposerSends() {
        let f = Fake(statuses: ["working"])
        XCTAssertEqual(runVia(f, .working), [AgentWindowText.ranQueued])
        XCTAssertEqual(f.lock.withLock { f.says }, ["! gh pr merge 588"])
        let d = AgentWindowDriver(key: Self.key, io: Fake(statuses: ["working"]).io, pause: { _ in })
        XCTAssertEqual(d.run("! ls"), .answered(AgentWindowText.ranQueued))
    }

    /// #2311: a working Claude session as Claude Code draws it: the spinner line, and the composer's top rule labeled at
    /// its right end ("───── <title> ─", the session's title; dch's composer_find reads any rule's start).
    static func workingScreen(composer: String = "❯ ", label: String = " prosper ") -> String {
        let rule = AgentWindowInteractionTests.rule
        let top = String(repeating: "─", count: 100 - label.count - 1) + label + "─"
        return ["⏺ Bash(make test)", "  ⎿  Running…", "", "* Transfiguring… (2m 44s · ↓ 4.4k tokens)", "", top, composer, rule,
                "  ⏵⏵ accept edits on (shift+tab to cycle)"].joined(separator: "\n")
    }

    /// One line longer than the 100-column composer: dch's typed text wraps over two rows.
    static let longCommand = "/Users/example/.config/prosper/kits/io.example.agent-kit/bin/autologin --setup --profile example-profile"

    /// #2311: red if Run on a working session whose composer's top rule carries a label (the operator's case: the read
    /// found no composer and refused as unconfirmed, nothing typed) does not type the long one-line "!" command once
    /// and answer ranQueued; or the bare-rule working screen stops sending.
    func testRunWhileWorkingUnderALabeledComposerRuleTypesTheLongCommand() {
        XCTAssertGreaterThan(("! " + Self.longCommand).count, 100, "longer than the composer is wide")
        for screen in [Self.workingScreen(), Self.workingScreen(label: " plan mode  @reviewer ")] {
            XCTAssertTrue(AgentWindowDriver.composerShown(screen), screen)
            XCTAssertNil(AgentWindowDriver.refusal(screen), screen)
            let f = Fake(statuses: ["working"], screens: [screen])
            let i = interaction(f)
            var told: [String] = []
            var s = session(.working)
            s.claudeForeground = true
            i.run(Self.longCommand, session: s) { told.append($0) }
            until("answered") { !told.isEmpty }
            XCTAssertEqual(told, [AgentWindowText.ranQueued], screen)
            XCTAssertEqual(f.lock.withLock { f.says }, ["! " + Self.longCommand], "typed once, Enter by dch's --say")
            XCTAssertEqual(f.lock.withLock { f.keys }, [])
        }
        let bare = Fake(statuses: ["working"], screens: [Self.workingScreen().replacingOccurrences(
            of: String(repeating: "─", count: 90) + " prosper ─", with: AgentWindowInteractionTests.rule)])
        XCTAssertEqual(runVia(bare, .working), [AgentWindowText.ranQueued])
    }

    /// #2311: red if a labeled composer rule lets through what must still refuse: a draft in the composer (dch's draft
    /// skip), Claude's shell mode, a prompt, or a screen with no composer at all.
    func testALabeledComposerRuleKeepsEveryRefusal() {
        let draft = #"{"name":"s","result":"skipped","reason":"draft","detail":""}"#
        let f = Fake(statuses: ["working"], screens: [Self.workingScreen(composer: "❯ fix the build")], reply: draft)
        XCTAssertEqual(runVia(f, .working), [AgentWindowText.runComposerText])
        XCTAssertEqual(f.lock.withLock { f.keys }, [], "nothing after dch's skipped say")
        let shell = Fake(statuses: ["working"], screens: [Self.workingScreen(composer: "! ls")])
        XCTAssertEqual(runVia(shell, .working), [AgentWindowText.shellMode])
        let noComposer = Fake(statuses: ["working"], screens: [Self.workingScreen(composer: "  ⎿  output")])
        XCTAssertEqual(runVia(noComposer, .working), [AgentWindowText.unconfirmed])
        let prompt = Fake(statuses: ["working"], screens: [AgentWindowInteractionTests.permission()])
        XCTAssertEqual(runVia(prompt, .working), [AgentWindowText.promptShown])
        for x in [shell, noComposer, prompt] { XCTAssertEqual(x.lock.withLock { x.says }, []) }
    }

    /// (c) Red if dch's --say "draft" skip (its gate saw typed, not dim, text in the composer) says anything but
    /// runComposerText, or anything but that one --say reached the session (no key, no Enter after it).
    func testRunRefusesWhenDchSaysTheComposerHasADraft() {
        for (state, st) in [(AgentState.idle, "idle"), (.working, "working")] {
            let f = Fake(statuses: [st], screens: [Self.draftScreen],
                         reply: #"{"name":"s","result":"skipped","reason":"draft","detail":""}"#)
            XCTAssertEqual(runVia(f, state), [AgentWindowText.runComposerText], st)
            XCTAssertEqual(f.lock.withLock { f.says }, ["! gh pr merge 588"], "\(st): dch's say, the only write")
            XCTAssertEqual(f.lock.withLock { f.keys }, [], "\(st): no key after it")
        }
    }

    /// (c2) the placeholder case: red if text the plain read shows in the box (Claude Code's dim placeholder or prompt
    /// suggestion) refuses on Prosper's side instead of going to dch, whose gate said empty (ok): sent.
    func testRunSendsWhenTheReadShowsTextButDchTypesIt() {
        let placeholder = "⏺ Done.\n\n" + AgentWindowInteractionTests.rule + "\n❯ Try \"fix lint errors\"\n"
            + AgentWindowInteractionTests.rule
        let f = Fake(statuses: ["idle", "working"], screens: [placeholder])
        XCTAssertEqual(runVia(f), [AgentWindowText.ran])
        XCTAssertEqual(f.lock.withLock { f.says }, ["! gh pr merge 588"])
        XCTAssertTrue(AgentWindowDriver.composerShown(AgentWindowInteractionTests.idleScreen))
        XCTAssertTrue(AgentWindowDriver.composerShown(Self.draftScreen))
        XCTAssertFalse(AgentWindowDriver.composerShown("⏺ Done.\n! ls\n"), "no composer")
    }

    /// (c3) QA n1: red if dch's skipped/prompt (a card appeared after Prosper's read) says anything but blocked, or
    /// anything is written after the one --say.
    func testRunSaysBlockedWhenDchSkipsForAPrompt() {
        for (state, st) in [(AgentState.idle, "idle"), (.working, "working")] {
            let f = Fake(statuses: [st], screens: [Self.draftScreen],
                         reply: #"{"name":"s","result":"skipped","reason":"prompt","detail":""}"#)
            XCTAssertEqual(runVia(f, state), [AgentWindowText.blocked], st)
            XCTAssertEqual(f.lock.withLock { f.says }, ["! gh pr merge 588"], "\(st): dch's say, the only write")
            XCTAssertEqual(f.lock.withLock { f.keys }, [], "\(st): no key after it")
        }
    }

    /// (c4) Red if a "!" composer between rules (Claude's shell mode) answers anything but shellMode, or types; or a
    /// "! ls" in transcript text with no rules around it reads as shell mode.
    func testRunSaysShellModeForABangComposer() {
        let rule = AgentWindowInteractionTests.rule
        let shell = "⏺ Done.\n\n" + rule + "\n! ls\n" + rule
        let f = Fake(statuses: ["idle"], screens: [shell])
        XCTAssertEqual(runVia(f), [AgentWindowText.shellMode])
        XCTAssertEqual(f.lock.withLock { f.says }, [])
        XCTAssertEqual(f.lock.withLock { f.keys }, [])
        let g = Fake(statuses: ["idle"], screens: ["⏺ Done.\n! ls\n"])
        XCTAssertEqual(runVia(g), [AgentWindowText.unconfirmed], "no false shell mode")
        XCTAssertEqual(g.lock.withLock { g.says }, [])
    }

    /// (d) Red if a permission card, a plan approval or a question on screen does not refuse as before, or anything is typed.
    func testRunRefusesAPromptOnScreen() {
        let screens = [AgentWindowInteractionTests.permission(), AgentWindowInteractionTests.planScreen(caret: 1),
                       AgentWindowInteractionTests.singleScreen(caret: 1)]
        for screen in screens {
            let f = Fake(statuses: ["working"], screens: [screen])
            XCTAssertEqual(runVia(f, .working), [AgentWindowText.promptShown], screen)
            XCTAssertEqual(f.lock.withLock { f.says }, [], screen)
        }
    }

    /// (e) Red if an empty read (dch timed out), a dch with no mirror, or a screen with no composer types anything.
    func testRunFailsClosedOnAnEmptyOrFailedRead() {
        let f = Fake(statuses: ["idle"], screens: [""])
        XCTAssertEqual(runVia(f), [AgentWindowText.unconfirmed])
        let g = Fake(statuses: ["idle"], screens: [""])
        g.lite = true
        XCTAssertEqual(runVia(g), [AgentWindowText.noScreen])
        let h = Fake(statuses: ["idle"], screens: ["⏺ Done.\n"])
        XCTAssertEqual(runVia(h), [AgentWindowText.unconfirmed], "no composer on screen")
        for x in [f, g, h] { XCTAssertEqual(x.lock.withLock { x.says }, []) }
    }

    /// (f) Red if a session whose Claude is not in front (the list's claudeForeground false) gets anything typed.
    func testRunRefusesWhenClaudeIsNotInFront() {
        let f = Fake(statuses: ["idle"])
        XCTAssertEqual(runVia(f, .working, foreground: false), [AgentWindowText.notForeground])
        XCTAssertEqual(f.lock.withLock { f.says }, [])
        let g = Fake(statuses: ["idle"], reply: #"{"name":"s","result":"failed","reason":"not_foreground","detail":""}"#)
        XCTAssertEqual(runVia(g), [AgentWindowText.notForeground], "dch's own not_foreground")
    }

    /// Red if a command over two lines, or with a tab or a hidden character, is cleaned and sent instead of refused whole.
    func testRunRefusesAMultiLineOrHiddenCharacterCommand() {
        let f = Fake(statuses: ["idle", "working"])
        let i = interaction(f)
        var told: [String] = []
        for cmd in ["ls\nrm -rf x", "ls\r", "ls\tx", "ls\u{200B}x", "ls\u{1B}[201~", "ls\u{2028}x", "  "] {
            i.run(cmd, session: session(.idle)) { told.append($0) }
            XCTAssertEqual(told.last, AgentWindowText.runOneLine, cmd.debugDescription)
            XCTAssertFalse(i.busy)
        }
        XCTAssertEqual(f.lock.withLock { f.says }, [])
        XCTAssertEqual(AgentWindowInteraction.runText(" make all "), "! make all")
    }

    /// Red if dch's "draft" skip of a "!" text sent as a message reads as a draft in the composer instead of Claude's shell
    /// mode, or a plain message's draft notice changed. #2260: Run says its composer text (runComposerText).
    func testADraftSkipOfARunIsShellMode() {
        let draft = #"{"name":"s","result":"skipped","reason":"draft","detail":""}"#
        let f = Fake(statuses: ["idle"], reply: draft)
        let d = AgentWindowDriver(key: Self.key, io: f.io, pause: { _ in })
        XCTAssertEqual(d.send("! ls"), .failed(AgentWindowText.shellMode))
        XCTAssertEqual(d.send("hi"), .failed(AgentWindowText.draft), "a plain message keeps its draft notice")
        XCTAssertEqual(AgentWindowDriver.sayFailure(("skipped", "draft")), AgentWindowText.draft, "the card reply's mapping is unchanged")
        let g = Fake(statuses: ["idle"], reply: draft)
        let i = interaction(g)
        var told: [String] = []
        i.run("ls", session: session(.idle)) { told.append($0) }
        until("refused") { !i.busy }
        XCTAssertEqual(told, [AgentWindowText.runComposerText])
    }

    /// #1962/#1966: red if a "!" text dch took back out (detail "taken back out") says anything but shellNotRun, a "!" text it could not
    /// take back (empty detail, or "may be left there in bash mode") says anything but shellLeft, or a plain message's texts changed.
    func testAFailedRunSaysWhetherTheCommandWasLeftInClaudesInput() {
        let back = "s: the message stayed in the composer through every Enter: taken back out, bash mode left, nothing run"
        let kept = "s: the message stayed in the composer through every Enter: it may be left there in bash mode, so clear it before pressing Enter"
        let plain = ["not_submitted": AgentWindowText.notSubmitted, "not_typed": "dch didn't send it (not_typed). Open in terminal"]
        for reason in ["not_submitted", "not_typed"] {
            for (detail, want) in [(back, AgentWindowText.shellNotRun), ("", AgentWindowText.shellLeft), (kept, AgentWindowText.shellLeft)] {
                let f = Fake(statuses: ["idle"], reply: #"{"name":"s","result":"failed","reason":"\#(reason)","detail":"\#(detail)"}"#)
                let d = AgentWindowDriver(key: Self.key, io: f.io, pause: { _ in })
                XCTAssertEqual(d.send("! ls"), .failed(want), "\(reason): \(detail)")
                XCTAssertEqual(d.send("hi"), .failed(detail == back ? AgentWindowText.shellNotRun : plain[reason]!), "plain \(reason): \(detail)")
            }
            XCTAssertEqual(AgentWindowDriver.sayFailure(("failed", reason + "_back"), shell: true), AgentWindowText.shellNotRun, reason)
            XCTAssertEqual(AgentWindowDriver.sayFailure(("failed", reason + "_back"), shell: false), AgentWindowText.shellNotRun, reason)
            XCTAssertEqual(AgentWindowDriver.sayFailure(("failed", reason), shell: true), AgentWindowText.shellLeft, reason)
            XCTAssertEqual(AgentWindowDriver.sayFailure(("failed", reason), shell: false), plain[reason], reason)
        }
        let g = Fake(statuses: ["idle"], reply: #"{"name":"s","result":"failed","reason":"not_submitted","detail":""}"#)
        let i = interaction(g)
        var told: [String] = []
        i.run("ls", session: session(.idle)) { told.append($0) }
        until("refused") { !i.busy }
        XCTAssertEqual(told, [AgentWindowText.shellLeft])
    }

    /// #1966: sayReply turns the reason into *_back only for failed + not_submitted/not_typed + a detail with "taken back out".
    func testSayReplyMarksATakenBackTextOnlyFromTheDetail() {
        func reply(_ result: String, _ reason: String, _ detail: String) -> String {
            AgentWindowDriver.sayReply(#"{"name":"s","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)"}"#)?.reason ?? "nil"
        }
        let back = "taken back out, bash mode left, nothing run"
        XCTAssertEqual(reply("failed", "not_submitted", back), "not_submitted_back")
        XCTAssertEqual(reply("failed", "not_typed", back), "not_typed_back")
        XCTAssertEqual(reply("failed", "not_submitted", ""), "not_submitted")
        XCTAssertEqual(reply("failed", "not_typed", "it may be left there in bash mode, so clear it before pressing Enter"), "not_typed")
        XCTAssertEqual(reply("failed", "draft_left", back), "draft_left")
        XCTAssertEqual(reply("skipped", "not_submitted", back), "not_submitted")
        XCTAssertEqual(AgentWindowDriver.sayReply(#"{"name":"s","result":"failed","reason":"not_typed"}"#)?.reason, "not_typed", "no detail key")
    }
}
