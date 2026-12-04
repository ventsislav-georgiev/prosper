import AppKit
import GhosttyTerminal
import XCTest
@testable import ProsperApp

/// #2393: the command pill's text and last row come from the session's transcript when one of its "! " / "$ " lines
/// matches the screen block; else the screen join. Pure rows, plus one pane row on a fake host (never in a window, no
/// event posted, the transcript a temp file).
@MainActor
final class CommandSourceTests: XCTestCase {
    typealias V = XrayGridMarksView
    typealias S = CommandSources

    static let command = "cd /Users/example/infra-repos/.todos/sec-1/work/422/dns/terraform && make apply PROJECT=dns LAYER=dns"
    /// The operator's screen (2026-12-04): the command on its own line, then a separate prose paragraph over three rows.
    static let operatorRows = [
        "  Waiting on you: the dns apply from my earlier message. The safety check blocked it for me:",
        "  ! " + command,
        "  Once the two new DNS names resolve, I'll confirm the email-service image that has the new plugin is",
        "  running in every environment. Then I'll put the plugin and the outbound name change back (re-landing",
        "  #26060) and watch the rollout. The #383 and #313 workers are still running.",
    ]
    static let operatorMessage = """
        Waiting on you: the dns apply from my earlier message. The safety check blocked it for me:
        ! \(command)
        Once the two new DNS names resolve, I'll confirm the email-service image that has the new plugin is running in \
        every environment. Then I'll put the plugin and the outbound name change back (re-landing #26060) and watch the \
        rollout. The #383 and #313 workers are still running.
        """

    /// The block as the screen join gave it in the operator's pane: the head and the three prose rows.
    static func operatorBlock() -> V.HoverCommand {
        V.HoverCommand(row: 1, text: V.joined(["    " + command] + operatorRows[2...4], cols: 107), last: 4, col: 2)
    }

    /// Red if the transcript's line does not end the command (the prose rows sent with it, the bug), or `last` keeps the
    /// prose rows (the highlight and the corridor over them).
    func testTheOperatorsCaseTakesTheLineOnly() {
        let sources = S.commands(inText: Self.operatorMessage)
        XCTAssertEqual(sources, [Self.command])
        let r = S.resolve(Self.operatorBlock(), Self.operatorRows, sources: sources)
        XCTAssertEqual(r.text, Self.command)
        XCTAssertEqual(r.last, 1, "the command's own row only")
        XCTAssertEqual(r.row, 1)
        XCTAssertEqual(r.col, 2)
    }

    /// The capture's wrapped "!" input (work/rj2354cap/screen2.txt rows 24-27, cols 107): the user's own bash input.
    static let wrapRows = [
        "! echo wrap-clean-2354 alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike",
        "  november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu one two three four",
        "  five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen",
        "  end-of-line",
    ]

    /// Red if a truly wrapped command is cut at a row although its source runs on (the source must cover the most rows).
    func testATrulyWrappedCommandStaysWhole() {
        let whole = Self.wrapRows.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ").dropFirst(2)
        let user = "<bash-input>\(whole)</bash-input>"
        let sources = S.bashInputs(user)
        XCTAssertEqual(sources, [String(whole)])
        let block = V.HoverCommand(row: 0, text: V.joined(["  " + Self.wrapRows[0].dropFirst(2)] + Self.wrapRows[1...], cols: 107), last: 3, col: 0)
        let r = S.resolve(block, Self.wrapRows, sources: ["echo wrap-clean-2354 alpha"] + sources)
        XCTAssertEqual(r.text, String(whole))
        XCTAssertEqual(r.last, 3)
    }

    /// Red if no transcript, or no line that matches, changes the screen join (today's behaviour is the fallback), or a
    /// source that does not cover the head row, runs past the screen or ends inside a word is taken.
    func testNoMatchKeepsTheScreenJoin() {
        let block = Self.operatorBlock()
        XCTAssertEqual(S.resolve(block, Self.operatorRows, sources: []), block)
        XCTAssertEqual(S.resolve(block, Self.operatorRows, sources: ["make apply PROJECT=dns"]), block, "another command")
        XCTAssertEqual(S.resolve(block, Self.operatorRows, sources: ["cd"]), block, "short of the head row")
        XCTAssertEqual(S.resolve(block, Self.operatorRows, sources: [Self.command + " && make plan"]), block, "past the screen")
        XCTAssertEqual(S.resolve(block, Self.operatorRows, sources: [Self.command + " On"]), block, "inside a word")
        XCTAssertEqual(S.resolve(block, Self.operatorRows, sources: [Self.command.replacingOccurrences(of: "&& make", with: "&&make")]),
                       block, "a space the row does not show")
    }

    /// Red if a backtick the renderer dropped breaks the match, or Run would send a backtick the screen did not show.
    func testABacktickedSourceMatchesTheUntickedScreen() {
        let rows = ["  ! make deploy ENV=qa NAME=api", "  Then check the rollout."]
        let block = V.HoverCommand(row: 0, text: "make deploy ENV=qa NAME=api Then check the rollout.", last: 1, col: 2)
        for message in ["! `make deploy ENV=qa NAME=api`\nThen check the rollout.", "- `! make deploy ENV=qa NAME=api`",
                        "> ! make `deploy` ENV=qa `NAME=api`"] {
            let sources = S.commands(inText: message)
            let r = S.resolve(block, rows, sources: sources)
            XCTAssertEqual(r.text, "make deploy ENV=qa NAME=api", message)
            XCTAssertEqual(r.last, 0, message)
            XCTAssertFalse(r.text.contains("`"), message)
        }
        // a screen that shows them keeps them
        let ticked = V.HoverCommand(row: 0, text: "echo `date`", last: 0, col: 2)
        XCTAssertEqual(S.resolve(ticked, ["  ! echo `date`"], sources: ["echo `date`"]).text, "echo `date`")
    }

    /// One assistant text entry, one user entry, as Claude Code writes them.
    static func entry(assistant text: String) throws -> String {
        let o: [String: Any] = ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": text]]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self)
    }
    static func entry(user text: String) throws -> String {
        let o: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
        return String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self)
    }

    func writeTranscript(_ lines: [String]) throws -> String {
        let url = tempDir("cmdsrc").appendingPathComponent("t.jsonl")
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url)
        return url.path
    }

    /// Red if the read loses the newest-first order (two commands that both match: the older one is taken), skips the
    /// user's own "!" inputs, or reads a subagent's text.
    func testTwoMatchingCommandsInDifferentMessagesResolveToTheNewest() throws {
        let path = try writeTranscript([
            try Self.entry(assistant: "Run:\n! echo abcdef"),
            try Self.entry(user: "<bash-input>ls -la</bash-input>"),
            #"{"type":"assistant","isSidechain":true,"agentId":"a1","message":{"role":"assistant","content":[{"type":"text","text":"! echo sidechain"}]}}"#,
            try Self.entry(assistant: "Then:\n! echo abc def\nand done."),
        ])
        let sources = S.read(path)
        XCTAssertEqual(sources, ["echo abc def", "ls -la", "echo abcdef"])
        // both fit these rows (a wrap may stand for a space or none): the newest wins
        let rows = ["  ! echo abc", "  def"]
        let block = V.HoverCommand(row: 0, text: "echo abc def", last: 1, col: 2)
        let r = S.resolve(block, rows, sources: sources)
        XCTAssertEqual(r.text, "echo abc def")
        XCTAssertEqual(r.last, 1)
        XCTAssertEqual(S.resolve(block, rows, sources: sources.reversed()).text, "echo abcdef", "the order decides")
        XCTAssertEqual(S.commands(inText: "$ make \\\n  all\n1. ! not a head"), ["make all", "not a head"])
    }

    /// Red if the pane never reads its session's transcript, reads it per move, or keeps the screen join after the read
    /// landed (Copy would write the prose rows); a hover on the prose under the command shows no pill.
    func testThePaneTakesTheCommandFromItsTranscript() throws {
        let cmd = "make deploy ENV=qa REGION=eu-west-1 --name=api-service-example-x --force"
        let rows = ["  ! " + cmd, "  Then I'll check the rollout once the new pods settle and report back.", ""]
        XCTAssertGreaterThan(rows[0].count + 5, 80, "the screen join takes the prose row at 80 columns")
        let path = try writeTranscript([try Self.entry(assistant: "! \(cmd)\nThen I'll check the rollout once the new pods settle and report back.")])
        let t = AgentTerminalController()
        let v = AgentTerminalHostView(frame: NSRect(x: 0, y: 0, width: 648, height: 410))
        t.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        t.makeScreen = { AgentTerminalTests.FakeScreen($0) }
        v.owner = t
        t.view = v
        v.gridMetrics = TerminalGridMetrics(columns: 80, rows: 24, widthPixels: 1280, heightPixels: 816, cellWidthPixels: 16, cellHeightPixels: 34)
        v.viewportText = { rows.joined(separator: "\n") }
        v.cellAt = { p in (Int(p.x / 8), Int(p.y / 17)) }
        var asked: [AgentSessionKey?] = []
        t.transcriptPath = { asked.append($0); return path }
        let m = v.marks
        m.windowShown = { _ in true }
        m.after = { _, _ in }
        m.commandSources.offMain = { $0() }
        t.attach(AgentSessionKey(dir: "/Users/example/dch", name: "api"))
        t.gridChanged(cols: 80, rows: 24)
        t.gridChanged(cols: 80, rows: 24, generation: t.generation)
        XCTAssertEqual(t.phase, .live)
        m.commandHover(CGPoint(x: 40, y: 5))
        XCTAssertEqual(asked.last??.name, "api")
        let deadline = Date().addingTimeInterval(5)
        while m.commandSources.reads == 0, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(m.commandSources.reads, 1)
        XCTAssertEqual(m.hoveredCommand?.text, cmd)
        XCTAssertEqual(m.hoveredCommand?.last, 0)
        XCTAssertFalse(m.pill.isHidden)
        // the same file unchanged: no second read
        m.hideCommand()
        m.commandHover(CGPoint(x: 40, y: 5))
        let again = Date().addingTimeInterval(0.2)
        while Date() < again { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(m.commandSources.reads, 1)
        XCTAssertEqual(m.hoveredCommand?.text, cmd, "resolved at once from the kept commands")
        // the prose row under it: no pill of its own
        m.hideCommand()
        m.commandHover(CGPoint(x: 40, y: 17 + 5))
        XCTAssertTrue(m.pill.isHidden)
        XCTAssertTrue(m.hoveredCommand == nil)
    }
}
