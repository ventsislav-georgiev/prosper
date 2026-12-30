// Agent Island (#474): the session model (#2642: moved out of AgentIslandModel.swift, no UI). AgentState.color
// (SwiftUI) stays in AgentIslandModel.swift for slice 2c. #2689: in ProsperDCH, `package` access; Sendable spelled out
// (a package type gets no implicit Sendable, which the internal one had).

import Foundation

/// dch's agent state, declared in urgency order: the collapsed island shows the
/// first one present, the list sorts by it.
/// #2704: public (SessionRow.state); `init(dch:)`, `glyph` and `label` stay `package`.
public enum AgentState: Int, Comparable, CaseIterable, Sendable {
    case blocked, working, done, idle

    /// `--ls-json` state. Empty (dch before 1.4, the `-lj` fallback) or anything
    /// unknown reads as idle: there is no signal that an agent is doing anything.
    package init(dch: String) {
        switch dch {
        case "blocked": self = .blocked
        case "working": self = .working
        case "done": self = .done
        default: self = .idle
        }
    }

    public static func < (a: AgentState, b: AgentState) -> Bool { a.rawValue < b.rawValue }

    /// Static glyphs: the standing rule is no animation, so working never cycles.
    package var glyph: String {
        switch self {
        case .blocked: "!"
        case .working: "✳"
        case .done, .idle: "●"
        }
    }

    package var label: String {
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
package struct AgentSessionKey: Hashable, Sendable {
    package let dir: String
    package let name: String

    package init(dir: String, name: String) { (self.dir, self.name) = (dir, name) }

    /// The host of a remote key (its host behind "@" in the dir slot, never an absolute path); nil for a local one.
    /// #2755: moved from AgentTerminalSpawn.remoteHost (ProsperTerminal), which forwards.
    package var remoteHost: String? { dir.hasPrefix("@") ? String(dir.dropFirst()) : nil }
}

/// #896: a local session's pty size and attached client count, as dch's `--ls-json` gives them.
package struct AgentSessionPty: Equatable, Sendable {
    package let cols: Int
    package let rows: Int
    package let clients: Int

    package init(cols: Int, rows: Int, clients: Int) { (self.cols, self.rows, self.clients) = (cols, rows, clients) }
}

/// #2799: the model and effort a transcript read found, each with its line's time in whole epoch seconds (nil: the line had
/// no readable `timestamp`, so the value keeps winning over the status line's). #2805: `effortModel` is the model in force at
/// the line the effort came from, which a later `/model` line does not change; nil when there is no effort or the read did
/// not see that model.
package struct AgentTranscriptSaid: Equatable, Sendable {
    package var model: String?
    package var effort: String?
    package var modelAt: Int?
    package var effortAt: Int?
    package var effortModel: String?

    package init(model: String?, effort: String?, modelAt: Int? = nil, effortAt: Int? = nil, effortModel: String? = nil) {
        (self.model, self.effort, self.modelAt, self.effortAt, self.effortModel) = (model, effort, modelAt, effortAt, effortModel)
    }
}

package struct AgentSession: Equatable, Identifiable, Sendable {
    package let key: AgentSessionKey
    package var alias: String
    /// Last pty output, seconds since 1970. Refreshed every tick from the stat'd
    /// `.sock.act` mtime, so the age ticks without a dch fork.
    package var activity: TimeInterval
    package var state: AgentState
    package let agents: Int
    /// #506: dch 1.22's `meta` (open PRs, task counts); nil from older dch or none set.
    package var meta: DchSessionMeta? = nil
    /// #578: its master's dch version, "" when too old to say (the control gate).
    package var version: String = ""
    /// #765: dch's `meta_epoch`, kept so the phone's list served from here matches a fork's.
    package var metaEpoch: Int = 0
    /// #792: dch's `auto_allowed`, the prompt its master answered last; nil when none.
    package var autoAllowed: DchAutoAllowed? = nil
    /// #797: dch 1.30's `claude_session_id` and `transcript_path`, the Agents window's only
    /// session ↔ transcript mapping (design rule 6); nil from older dch or no confident match.
    package var claudeSessionID: String? = nil
    package var transcriptPath: String? = nil
    /// #1135: dch 1.63's `claude_foreground` for that Claude: false while it is suspended or in the background
    /// (a shell reads what is typed); nil when dch does not say (no Claude, an older client).
    package var claudeForeground: Bool? = nil
    /// #935/#1133/#1135: Always allow's test of a row: fresh, naming one Claude Code, and not out of front (nil: today's rule).
    /// #2802: and not on a startup question (`prompt`): those are the person's, whatever the screen parses as.
    package var claudeReading: Bool { prompt == nil && fresh && claudeSessionID?.isEmpty == false && claudeForeground != false }
    /// #877: dch 1.52's `cwd`, carried for Remote Terminal's list (DchWatchHub.cache); "" when unknown.
    package var cwd: String = ""
    /// #1133 (QA #849 INFO-3): false on a row kept from an earlier list because both list forms failed
    /// (#486); Always allow answers fresh rows only. Never sent to the phone.
    package var fresh = true
    /// #1198: model id and effort word the row shows: the transcript's (`said`) or, when newer, the status line's
    /// (`meta.claude`, #2799), worked out from both on every list answer (AgentModelEffort.shown); nil for Codex, shell
    /// and History rows and when neither is known.
    package var model: String? = nil
    package var effort: String? = nil
    /// #2799: what the transcript alone said, with each line's time; nil when nothing was read. The list path carries this
    /// over an unchanged file, never the shown values. Not in the init: a rebuilt row must not pass a shown value off as it.
    package var said: AgentTranscriptSaid? = nil
    /// The transcript size `said` was read at (the cache key with the path); nil = never read.
    package var modelReadSize: UInt64? = nil
    /// #1267: consecutive list answers with no transcript mapping that kept the last model, effort and slot (display
    /// only: transcriptPath and claudeSessionID stay nil); 0 = not carried. At most `AgentModelEffort.carryAnswers`.
    package var modelCarried = 0
    /// #1210: dch's harness title (DchListRow.harness), "" when none. Only the Sidekicks split matches it;
    /// `title` never reads it (an empty alias already holds it, as dch's label does).
    package var harness: String = ""
    /// QA #606 INFO-1b: the state word dch printed ("" when it gave none), for Remote Terminal's cached list so
    /// an unknown state is absent from the row as a fork's is. nil: built here, the cache words `state`.
    package var wireState: String? = nil
    /// #896: dch's `cols`/`rows`/`clients` (AgentTranscriptMapping.ptySizes); nil when dch leaves them out.
    package var pty: AgentSessionPty? = nil
    /// #2146: DchListRow.subagents, every state; nil when dch did not say (the X-ray Agents tab says it does not know).
    package var subagents: [DchSubagent]? = nil
    /// #2222: DchListRow.viewing, the view Claude Code's main screen shows (an agentId or "main"); nil when dch did not
    /// say (the X-ray Agents tab then goes by Prosper's own last switch).
    package var viewing: String? = nil
    /// #1558: dch 1.101's `shells` (DchListRow.shells), newest first; [] when dch leaves the key out or runs none.
    package var shells: [DchShell] = []
    /// #1996: dch 1.182's `agent` (DchListRow.agent): "claude", "codex", "" (dch says neither), nil (dch did not say).
    /// "" and nil differ for runsCodex: "" is an answer (no record read), nil falls back to the record's argv.
    package var agent: String? = nil
    /// #2062: DchListRow.group / groupManual: dch's effective group ("" none) and the manual one ("" none: Automatic);
    /// nil from a dch before 1.196 (the pattern places the row, and the row has no Move to group).
    package var group: String? = nil
    package var groupManual: String? = nil
    /// #2138: DchListRow.questions, the open questions count; nil when dch did not say (the phone gets no key).
    package var questions: Int? = nil
    /// #2159: DchListRow.schedules, for the phone's cached list only (no Mac UI); nil when dch did not say.
    package var schedules: Int? = nil
    /// #2802: DchListRow.relaunch and .prompt; nil when dch did not say, and for a Text Viewer edit session.
    package var relaunch: DchListRow.Relaunch? = nil
    package var prompt: DchListRow.Prompt? = nil
    /// #2790: DchListRow.block; nil for an ordinary session and for a Text Viewer edit session. #3188: the phone's list
    /// says it (DchFrame.listPayload).
    package var block: DchListRow.Block? = nil
    /// #2866: DchListRow.stateReason and .programStatus; nil when dch did not say, and for a Text Viewer edit session. No list
    /// draws them: AgentIsland.onlyActivityMoved leaves them out, so the store and the sidebar rows may hold older ones than
    /// the last list (the controller's `deferred` has the newest). Never in a log or in ctl's answers. #3342: the reason is in
    /// the list Remote Terminal serves (DchFrame.listPayload); the report is not.
    package var stateReason: String? = nil
    package var programStatus: DchListRow.ProgramStatus? = nil
    /// #3227: DchListRow.usage, for the agents map alone; nil when dch did not say, and for a Text Viewer edit session. As
    /// `stateReason` it is no list change, and never on the phone's wire, in a log or in ctl's answers.
    package var usage: DchListRow.Usage? = nil
    /// #2802: a relaunched Claude or Codex still coming up. dch reads one as working; any other program keeps its usual
    /// state and may say `relaunching` for good, so the word alone is not enough.
    package var restarting: Bool { relaunch == .relaunching && state == .working }

    /// #2689: the memberwise init, spelled out so ProsperApp (another module) builds a session as before.
    package init(key: AgentSessionKey, alias: String, activity: TimeInterval, state: AgentState, agents: Int,
                 meta: DchSessionMeta? = nil, version: String = "", metaEpoch: Int = 0, autoAllowed: DchAutoAllowed? = nil,
                 claudeSessionID: String? = nil, transcriptPath: String? = nil, claudeForeground: Bool? = nil, cwd: String = "",
                 fresh: Bool = true, model: String? = nil, effort: String? = nil, modelReadSize: UInt64? = nil,
                 modelCarried: Int = 0, harness: String = "", wireState: String? = nil, pty: AgentSessionPty? = nil,
                 subagents: [DchSubagent]? = nil, viewing: String? = nil, relaunch: DchListRow.Relaunch? = nil,
                 prompt: DchListRow.Prompt? = nil, block: DchListRow.Block? = nil, stateReason: String? = nil,
                 programStatus: DchListRow.ProgramStatus? = nil, usage: DchListRow.Usage? = nil, shells: [DchShell] = [],
                 agent: String? = nil,
                 group: String? = nil, groupManual: String? = nil, questions: Int? = nil, schedules: Int? = nil) {
        (self.key, self.alias, self.activity, self.state, self.agents) = (key, alias, activity, state, agents)
        (self.meta, self.version, self.metaEpoch, self.autoAllowed) = (meta, version, metaEpoch, autoAllowed)
        (self.claudeSessionID, self.transcriptPath, self.claudeForeground, self.cwd) = (claudeSessionID, transcriptPath, claudeForeground, cwd)
        (self.fresh, self.model, self.effort, self.modelReadSize, self.modelCarried) = (fresh, model, effort, modelReadSize, modelCarried)
        (self.harness, self.wireState, self.pty, self.subagents, self.viewing) = (harness, wireState, pty, subagents, viewing)
        (self.shells, self.agent, self.group, self.groupManual) = (shells, agent, group, groupManual)
        (self.questions, self.schedules) = (questions, schedules)
        (self.relaunch, self.prompt, self.block) = (relaunch, prompt, block)
        (self.stateReason, self.programStatus, self.usage) = (stateReason, programStatus, usage)
    }

    package var id: AgentSessionKey { key }
    package var name: String { key.name }
    package var title: String { alias.isEmpty ? key.name : alias }
}

