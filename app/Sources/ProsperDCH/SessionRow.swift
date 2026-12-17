// #2704 (docs/prosper-as-library.md section 2.2, step 9b): what a host shows for one live session, built from
// AgentSession. Named fields only, under the v2 feed's strip rule (docs/extension-api-v2.md section 4): no
// `transcript_path` and no `*_session_id` (they point into ~/.claude), so neither AgentSession.transcriptPath nor
// claudeSessionID is ever copied. Left out too: the island's own bookkeeping (fresh, claudeForeground, modelReadSize,
// modelCarried, wireState, metaEpoch, autoAllowed, viewing), the phone's (schedules) and the types not public yet
// (meta, subagents, shells, pty beside its client count).

/// One live session as a host shows it. Sendable; built only by the engine (SessionFeed.current and rows).
public struct SessionRow: Equatable, Sendable {
    /// The session's name in dch (its socket's file name).
    public let name: String
    /// The dch socket dir it lives in: the same name may live in two dirs at once.
    public let dir: String
    /// The alias the user gave it, "" when none.
    public let alias: String
    /// The alias, else the name.
    public let title: String
    /// dch's agent state.
    public let state: AgentState
    /// The last pty output, seconds since 1970.
    public let activity: Double
    /// Running agents dch counts in it.
    public let agents: Int
    /// Its working directory, "" when dch did not say.
    public let cwd: String
    /// dch's harness title, "" when none.
    public let harness: String
    /// "claude", "codex", "" (dch says neither), nil (dch did not say).
    public let agent: String?
    /// dch's effective group ("" none); nil from a dch before 1.196.
    public let group: String?
    /// Open questions; nil when dch did not say.
    public let questions: Int?
    /// The model id and effort word of its last answer; nil when unknown.
    public let model: String?
    public let effort: String?
    /// Attached clients; nil when dch did not say.
    public let clients: Int?
    /// Its master's dch version, "" when too old to say.
    public let version: String

    /// The row for `s`, field by field: anything not named here never reaches a host.
    package init(_ s: AgentSession) {
        (name, dir, alias, title) = (s.key.name, s.key.dir, s.alias, s.title)
        (state, activity, agents, cwd, harness) = (s.state, s.activity, s.agents, s.cwd, s.harness)
        (agent, group, questions, model, effort) = (s.agent, s.group, s.questions, s.model, s.effort)
        (clients, version) = (s.pty?.clients, s.version)
    }
}
