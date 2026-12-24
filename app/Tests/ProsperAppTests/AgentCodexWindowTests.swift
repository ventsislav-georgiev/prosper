import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2002: the window and island name Codex on a Codex row (dch's `agent`): the row marker, the Stop/Restart confirms,
/// the conversation pane's reason, the composer notices and the recent folders. A Claude row and a shell row keep
/// today's words.
final class AgentCodexWindowTests: XCTestCase {
    static let key = AgentSessionKey(dir: "/tmp/dch-test", name: "api")

    func session(_ agent: String?, claudeID: String? = nil, state: AgentState = .idle) -> AgentSession {
        var s = AgentSession(key: Self.key, alias: "", activity: 1, state: state, agents: 0)
        s.agent = agent
        s.claudeSessionID = claudeID
        return s
    }

    /// Gap 3: a Codex row carries the Codex marker, a Claude row the Claude marker, a shell row none; a row without
    /// `agent` (an older dch) is Claude by its session id, else none. The island's row and both labels read the name.
    /// Red at base: Row has no agentKind.
    @MainActor
    func testRowsCarryTheirAgentsMarker() {
        let codex = AgentSidebar.row(session("codex"), details: .all, now: 2)
        XCTAssertEqual(codex.agentKind, .codex)
        XCTAssertEqual(AgentSidebar.row(session("claude"), details: .all, now: 2).agentKind, .claude)
        XCTAssertTrue(AgentSidebar.row(session(""), details: .all, now: 2).agentKind == nil, "a shell: no marker")
        XCTAssertEqual(AgentSidebar.row(session(nil, claudeID: "0b7c2f3e"), details: .all, now: 2).agentKind, .claude)
        XCTAssertTrue(AgentSidebar.row(session(nil), details: .all, now: 2).agentKind == nil, "an older dch, no Claude id")
        // #2150 (operator 2026-11-29: "no need to indicate that via separate icon"): the state glyph tells them apart.
        XCTAssertNotEqual(AgentGlyph.mark(.idle, kind: .codex), AgentGlyph.mark(.idle, kind: .claude))
        XCTAssertEqual(AgentIslandRow.sidebarRow(session("codex"), show: .all, now: 2, notice: "Attach command copied").agentKind,
                       .codex, "the island's row with a notice keeps the marker")
        XCTAssertTrue(AgentSidebarRowView(row: codex, selected: false).accessibilityWords.contains("Codex"))
        XCTAssertTrue(AgentIslandRow.accessibilityLabel(session("claude"), now: 2, show: .all).contains("Claude Code"))
        XCTAssertFalse(AgentIslandRow.accessibilityLabel(session(""), now: 2, show: .all).contains("Claude Code"))
    }

    /// Gap 5: Stop and Restart name Codex and warn that a daemon-attached Codex is skipped; Claude and a shell keep
    /// today's text. Red at base: the Codex row says "Claude Code".
    func testStopAndRestartNameTheRunningAgent() {
        let claude = "Restart api? Claude Code is paused, then relaunched on the same conversation. This can take minutes."
        XCTAssertEqual(AgentWindowControls.question(.restart, session("claude")), claude)
        XCTAssertEqual(AgentWindowControls.question(.restart, session("")), claude, "a shell keeps today's text")
        XCTAssertEqual(AgentWindowControls.question(.restart, session("codex")),
                       "Restart api? Codex is paused, then relaunched on the same conversation. This can take minutes."
                       + AgentWindowControls.codexDaemonSentence)
        XCTAssertEqual(AgentWindowControls.question(.stop, session("claude")),
                       "Stop api? Claude Code is paused and the session ends. Resume it later from History.")
        XCTAssertEqual(AgentWindowControls.question(.stop, session("codex", state: .blocked)),
                       "Stop api? Codex is paused and the session ends. Resume it later from History."
                       + AgentWindowControls.codexDaemonSentence + AgentWindowControls.blockedSentence)
    }

    /// #2029 (QA R2002 n1): the daemon sentence names both ways a Codex is skipped.
    func testDaemonSentenceNamesRemote() {
        XCTAssertEqual(AgentWindowControls.codexDaemonSentence,
                       " A Codex attached to its daemon (started without --no-daemon, or with --remote) is skipped and keeps running.")
    }

    /// #2029 (QA R2002 n2): act()'s notice for a failure the driver does not name itself (dch's skipped draft) is in
    /// Codex's words on a Codex row and Claude's on a Claude row, through the window's click path on a fake IO.
    /// Red under a mutant that forces act()'s `codex:` false.
    @MainActor
    func testActNoticeNamesCodexOnACodexRow() {
        let w = AgentWindowInteractionTests()
        // A draft on screen with no hint under the composer: the Interrupt's refusal is the plain draft one.
        let screen = ["\u{23FA} Done.", "", AgentWindowInteractionTests.rule, "\u{276F} 1. fix the build", "  2. then run the tests",
                      AgentWindowInteractionTests.rule].joined(separator: "\n")
        for (agent, want) in [("codex", "Codex's input already holds a draft. Open in terminal"), ("claude", AgentWindowText.draft)] {
            let f = AgentWindowInteractionTests.MessageFake(statuses: ["working"], screens: [screen])
            let i = w.interaction(w.controller(f.io, autoAllow: false))
            let s = session(agent, state: .working)
            i.follow(s)
            i.interrupt()
            w.until("refused") { !i.busy }
            XCTAssertEqual(i.notice, want, agent)
            XCTAssertEqual(f.lock.withLock { f.keys }, [], agent)
        }
    }

    /// Gap 6: a Codex session's pane says why there is no transcript and points at X-ray. Red at base: the source has
    /// no `codex` and the pane says "No transcript matched this session".
    func testCodexPaneSaysItHasNoTranscriptView() {
        let codex = AgentSidebar.source(session("codex"))
        XCTAssertTrue(codex.codex)
        XCTAssertFalse(AgentSidebar.source(session("claude")).codex)
        func mode(_ s: AgentTranscriptSource) -> AgentWindowMode {
            AgentTranscriptModel.mode(source: s, hasView: false, nullSince: Date(timeIntervalSince1970: 0), missing: false,
                                      live: TierCounts(), lastGrowth: nil, toolPending: false, now: Date(timeIntervalSince1970: 100))
        }
        var c = codex
        c.dchVersion = "1.30.0"
        XCTAssertEqual(mode(c), .terminalFirst("Codex sessions have no transcript view here; open X-ray for its chapters"))
        c.codex = false
        XCTAssertEqual(mode(c), .terminalFirst("No transcript matched this session"))
    }

    /// Gap 7: the composer's notices name Codex on a Codex row and keep Claude's words elsewhere. Red at base: no
    /// AgentWindowText.named.
    @MainActor
    func testComposerNoticesNameCodex() {
        XCTAssertEqual(AgentWindowText.named(AgentWindowText.working, codex: true),
                       "Codex is working. Send when it's done, or interrupt it")
        XCTAssertEqual(AgentWindowText.named(AgentWindowText.working, codex: false), AgentWindowText.working)
        XCTAssertEqual(AgentWindowText.named(AgentWindowText.notWorking, codex: true),
                       "Codex isn't working, so there's nothing to interrupt")
        XCTAssertEqual(AgentWindowText.named(AgentWindowText.blocked, codex: true), AgentWindowText.blocked, "agent-neutral")
        for t in [AgentWindowText.draft, AgentWindowText.shellMode, AgentWindowText.notSubmitted, AgentWindowText.shellNotRun,
                  AgentWindowText.shellLeft, AgentWindowText.draftLeft] {
            XCTAssertFalse(AgentWindowText.named(t, codex: true).contains("Claude"), t)
        }
        // The window's Run pill: a working Codex row says Codex.
        let i = AgentWindowInteraction()
        XCTAssertEqual(i.runOff(session("codex", state: .working)), "Codex is working. Send when it's done, or interrupt it")
        XCTAssertNil(i.runOff(session("claude", state: .working)), "#2260: a Claude row's Run reads its screen, not its state")
    }

    /// Gap 9: a folder used only with Codex is a recent folder. Red at base: `r.agent != nil` skips the Codex record.
    func testRecentFoldersIncludeCodexRecords() {
        var cx = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "cx"), cwd: "/Users/example/codex-only")
        cx.codex = .init(threadID: "019a0000-0000-7000-8000-000000000001", home: "/Users/example/.codex")
        let plain = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "sh"), cwd: "/Users/example/shell")
        XCTAssertEqual(AgentIsland.recentFolders([cx, plain], exists: { _ in true }), ["/Users/example/codex-only"])
    }
}
