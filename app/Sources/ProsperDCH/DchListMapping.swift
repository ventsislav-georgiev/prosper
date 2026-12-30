// #2708 (engine step 9b1): dch's session list rows as AgentSession, the plain fields only. The library default of the
// poller's list and follow-line seams for a host engine (EngineDCHDefaults.install), and the base Prosper.app's
// AgentIsland.sessions(...) decorates (transcript mapping, model and effort, known counts, extension feeds, Text Viewer
// edit sessions): those decorations stay ProsperApp's.

import Foundation
import ProsperEngineKernel

/// One dir's dch list as sessions: the `--ls-json` read (`-lj` for an old dch), a follow line's parse and the row
/// mapping. Any thread; no state.
package enum DchListMapping {
    /// One row of `dir` as a session: the fields the row itself carries, nothing read from elsewhere (no transcript
    /// path or session id, no foreground (the app sets the row's), no pty size, no model or effort, no count kept from an earlier list).
    package static func session(_ row: DchListRow, dir: String) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: dir, name: row.name), alias: row.alias,
                     activity: TimeInterval(row.activityEpoch), state: AgentState(dch: row.state), agents: row.agents,
                     meta: row.meta, version: row.version, metaEpoch: row.metaEpoch, autoAllowed: row.autoAllowed,
                     cwd: row.cwd, harness: row.harness, wireState: row.state, subagents: row.subagents,
                     viewing: row.viewing, relaunch: row.relaunch, prompt: row.prompt, block: row.block,
                     stateReason: row.stateReason, programStatus: row.programStatus, usage: row.usage,
                     shells: row.shells ?? [], agent: row.agent, group: row.group,
                     groupManual: row.groupManual, questions: row.questions, schedules: row.schedules)
    }

    /// One dir's rows: `--ls-json`, else `-lj` (an old dch, or an empty or bad JSON answer). `json` is the `--ls-json`
    /// bytes (empty after a timed-out one). nil when the `-lj` call timed out too: the caller keeps the dir's rows.
    package static func fetch(dir: String, run: (_ args: [String], _ env: [String: String]) -> Data?)
        -> (rows: [DchListRow], json: Data)? {
        let env = DchCommand.listEnv(dir: dir)
        let json = run(["--ls-json"], env) ?? Data()
        let rows = DchCommand.parseListJSON(json)
        guard rows.isEmpty else { return (rows, json) }
        guard let tsv = run(["-lj"], env) else { return nil }
        return (DchCommand.parseListTSV(String(decoding: tsv, as: UTF8.self)), json)
    }

    /// One `dch --ls-json --follow` line's rows; nil when the line is no JSON array (a cut or bad line). Only an empty
    /// parse is checked again: a full list is parsed once, as a poll's is.
    package static func followRows(_ line: Data) -> [DchListRow]? {
        let rows = DchCommand.parseListJSON(line)
        if rows.isEmpty, !((try? JSONSerialization.jsonObject(with: line)) is [Any]) { return nil }
        return rows
    }

    /// `previous`'s rows of `dir`, marked not fresh: what a dir whose list timed out keeps (#486).
    package static func kept(_ previous: [AgentSession], dir: String) -> [AgentSession] {
        previous.filter { $0.key.dir == dir }.map { var s = $0; s.fresh = false; return s }
    }

    /// The library list (a host engine's `AgentIslandPoller.listSessions`): every dir through `run` (dch's
    /// `DchCommand.runIsland`, so the binary `DchCommand.dchPath` names), each row mapped by `session`.
    package static func listed(dirs: [String], keeping previous: [AgentSession],
                               run: (_ args: [String], _ env: [String: String]) -> Data? = { DchCommand.runIsland(args: $0, env: $1) })
        -> [AgentSession] {
        dirs.flatMap { dir -> [AgentSession] in
            guard let got = fetch(dir: dir, run: run) else { return kept(previous, dir: dir) }
            return got.rows.map { session($0, dir: dir) }
        }
    }

    /// The library follow-line parse (a host engine's `AgentIslandPoller.parseFollowLine`): nil for a bad line (the
    /// poller keeps the dir's rows).
    package static func followed(_ line: Data, dir: String) -> [AgentSession]? {
        followRows(line).map { rows in rows.map { session($0, dir: dir) } }
    }
}
