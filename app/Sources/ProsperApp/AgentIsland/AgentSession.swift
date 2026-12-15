// Agent Island (#474): the session model (#2642: moved out of AgentIslandModel.swift, no UI). AgentState.color
// (SwiftUI) stays in AgentIslandModel.swift for slice 2c.

import Foundation

/// dch's agent state, declared in urgency order: the collapsed island shows the
/// first one present, the list sorts by it.
enum AgentState: Int, Comparable, CaseIterable {
    case blocked, working, done, idle

    /// `--ls-json` state. Empty (dch before 1.4, the `-lj` fallback) or anything
    /// unknown reads as idle: there is no signal that an agent is doing anything.
    init(dch: String) {
        switch dch {
        case "blocked": self = .blocked
        case "working": self = .working
        case "done": self = .done
        default: self = .idle
        }
    }

    static func < (a: AgentState, b: AgentState) -> Bool { a.rawValue < b.rawValue }

    /// Static glyphs: the standing rule is no animation, so working never cycles.
    var glyph: String {
        switch self {
        case .blocked: "!"
        case .working: "✳"
        case .done, .idle: "●"
        }
    }

    var label: String {
        switch self {
        case .blocked: "Needs input"
        case .working: "Working"
        case .done: "Done"
        case .idle: "Idle"
        }
    }
}

/// One session is (socket dir, on-disk name): under "All sessions" the same name
/// can live in the default and the isolated dir at once.
struct AgentSessionKey: Hashable {
    let dir: String
    let name: String
}

/// #896: a local session's pty size and attached client count, as dch's `--ls-json` gives them.
struct AgentSessionPty: Equatable {
    let cols: Int
    let rows: Int
    let clients: Int
}

struct AgentSession: Equatable, Identifiable {
    let key: AgentSessionKey
    var alias: String
    /// Last pty output, seconds since 1970. Refreshed every tick from the stat'd
    /// `.sock.act` mtime, so the age ticks without a dch fork.
    var activity: TimeInterval
    let state: AgentState
    let agents: Int
    /// #506: dch 1.22's `meta` (open PRs, task counts); nil from older dch or none set.
    var meta: DchSessionMeta? = nil
    /// #578: its master's dch version, "" when too old to say (the control gate).
    var version: String = ""
    /// #765: dch's `meta_epoch`, kept so the phone's list served from here matches a fork's.
    var metaEpoch: Int = 0
    /// #792: dch's `auto_allowed`, the prompt its master answered last; nil when none.
    var autoAllowed: DchAutoAllowed? = nil
    /// #797: dch 1.30's `claude_session_id` and `transcript_path`, the Agents window's only
    /// session ↔ transcript mapping (design rule 6); nil from older dch or no confident match.
    var claudeSessionID: String? = nil
    var transcriptPath: String? = nil
    /// #1135: dch 1.63's `claude_foreground` for that Claude: false while it is suspended or in the background
    /// (a shell reads what is typed); nil when dch does not say (no Claude, an older client).
    var claudeForeground: Bool? = nil
    /// #935/#1133/#1135: Always allow's test of a row: fresh, naming one Claude Code, and not out of front (nil: today's rule).
    var claudeReading: Bool { fresh && claudeSessionID?.isEmpty == false && claudeForeground != false }
    /// #877: dch 1.52's `cwd`, carried for Remote Terminal's list (DchWatchHub.cache); "" when unknown.
    var cwd: String = ""
    /// #1133 (QA #849 INFO-3): false on a row kept from an earlier list because both list forms failed
    /// (#486); Always allow answers fresh rows only. Never sent to the phone.
    var fresh = true
    /// #1198: model id and effort word of the session's last answer, read from its transcript
    /// (AgentModelEffort); nil for Codex, shell and History rows and when the transcript holds none.
    var model: String? = nil
    var effort: String? = nil
    /// The transcript size `model`/`effort` were read at (the cache key with the path); nil = never read.
    var modelReadSize: UInt64? = nil
    /// #1267: consecutive list answers with no transcript mapping that kept the last model, effort and slot (display
    /// only: transcriptPath and claudeSessionID stay nil); 0 = not carried. At most `AgentModelEffort.carryAnswers`.
    var modelCarried = 0
    /// #1210: dch's harness title (DchListRow.harness), "" when none. Only the Sidekicks split matches it;
    /// `title` never reads it (an empty alias already holds it, as dch's label does).
    var harness: String = ""
    /// QA #606 INFO-1b: the state word dch printed ("" when it gave none), for Remote Terminal's cached list so
    /// an unknown state is absent from the row as a fork's is. nil: built here, the cache words `state`.
    var wireState: String? = nil
    /// #896: dch's `cols`/`rows`/`clients` (AgentTranscriptMapping.ptySizes); nil when dch leaves them out.
    var pty: AgentSessionPty? = nil
    /// #2146: DchListRow.subagents, every state; nil when dch did not say (the X-ray Agents tab says it does not know).
    var subagents: [DchSubagent]? = nil
    /// #2222: DchListRow.viewing, the view Claude Code's main screen shows (an agentId or "main"); nil when dch did not
    /// say (the X-ray Agents tab then goes by Prosper's own last switch).
    var viewing: String? = nil
    /// #1558: dch 1.101's `shells` (DchListRow.shells), newest first; [] when dch leaves the key out or runs none.
    var shells: [DchShell] = []
    /// #1996: dch 1.182's `agent` (DchListRow.agent): "claude", "codex", "" (dch says neither), nil (dch did not say).
    /// "" and nil differ for runsCodex: "" is an answer (no record read), nil falls back to the record's argv.
    var agent: String? = nil
    /// #2062: DchListRow.group / groupManual: dch's effective group ("" none) and the manual one ("" none: Automatic);
    /// nil from a dch before 1.196 (the pattern places the row, and the row has no Move to group).
    var group: String? = nil
    var groupManual: String? = nil
    /// #2138: DchListRow.questions, the open questions count; nil when dch did not say (the phone gets no key).
    var questions: Int? = nil
    /// #2159: DchListRow.schedules, for the phone's cached list only (no Mac UI); nil when dch did not say.
    var schedules: Int? = nil

    var id: AgentSessionKey { key }
    var name: String { key.name }
    var title: String { alias.isEmpty ? key.name : alias }
}

