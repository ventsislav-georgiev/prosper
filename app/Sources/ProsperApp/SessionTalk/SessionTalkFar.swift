import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #3286: a session of another Mac as the Sessions mode knows it: the row the island's list has, its Mac's name, and how
/// dch can be asked about it. It never stands among this Mac's `[AgentSession]`: whoever takes those never meets one.
struct SessionTalkFar: Equatable, Sendable {
    let row: AgentSidebar.Remote
    /// Its Mac as it is drawn (AgentSidebar.hostNames).
    let mac: String
    /// The one check of a name and a host before `--host` (AgentWindowModel.farCall), or why there is no such call.
    let call: Result<AgentWindowModel.FarCall, AgentWindowModel.FarRefusal>

    var key: AgentSessionKey { AgentSidebar.key(row) }
    var label: String { Self.label(row.title, mac) }
    /// Its Mac does not answer now: the row is an earlier one.
    var quiet: Bool { row.stale }
    /// Why nothing can be sent to it; nil when it can.
    var why: String? { if case .failure(let why) = call { why.words } else { nil } }
    /// What tells it from a later session under the same name. The list of another Mac has no conversation id and no start:
    /// a new session with the same title, agent and folder that came between two lists is NOT noticed.
    var mark: String { "\(row.agent?.rawValue ?? "")|\(row.cwd ?? "")" }

    /// The Mac is last and whole, whatever the session is called.
    static func label(_ title: String, _ mac: String) -> String {
        "\(OutsideText.shown(title, max: SessionTalkAnswer.maxText)) on \(mac)"
    }

    /// Those that can be spoken to, by the rule of SessionTalkAnswer.sessions: its Mac says that Claude or Codex runs there.
    /// `counted` false: nothing that runs now said these rows, so each is an earlier one.
    static func all(_ rows: [AgentSidebar.Remote], counted: Bool,
                    call: (AgentSidebar.Remote) -> Result<AgentWindowModel.FarCall, AgentWindowModel.FarRefusal>) -> [SessionTalkFar] {
        let names = AgentSidebar.hostNames(Set(rows.map(\.host)))
        return rows.compactMap { r in
            guard r.agent != nil, r.block == nil, !r.ended, !TerminalEditor.isEditSession(r.name) else { return nil }
            let r = counted ? r : r.asStale
            return SessionTalkFar(row: r, mac: names[r.host] ?? AgentSidebar.hostLabel(r.host), call: call(r))
        }
    }

    /// What SessionTalkPhrase.read matches: its name or title, alone or with "on" and its Mac, short or whole.
    var name: SessionTalkPhrase.Name {
        .init(key: key, name: row.name, title: row.title, macs: Array(Set([mac, AgentSidebar.shortHost(row.host), row.host])).sorted())
    }

    /// The row as an answer reads one; nil when its Mac did not say its state, now or at all. An error it reports is not in
    /// that list, so none is said.
    var session: AgentSession? {
        guard !quiet, let state = row.state else { return nil }
        return AgentSession(key: key, alias: row.title, activity: row.activity ?? 0, state: state, agents: 0, cwd: row.cwd ?? "",
                            stateReason: row.stateReason, agent: row.agent == .codex ? "codex" : "claude", questions: row.questions)
    }
}

extension SessionTalkRunner {
    static let otherMacsOffText = "Sessions of other Macs are not listed"

    /// The person's switch for other Macs' sessions is off, or the island is.
    var farOff: Bool { !hasIsland || !EngineSettings.current.agentIslandOtherMacs }

    /// A session of this Mac or another that is listed now.
    func lists(_ key: AgentSessionKey) -> Bool {
        key.remoteHost == nil ? sessions?.contains { $0.key == key } == true : far.contains { $0.key == key }
    }
}

extension SessionTalkRun {
    /// Words for a session its Mac's call said nothing of. Only a refusal says that nothing ran there; after anything else
    /// it may have arrived.
    static func unheard(_ r: DchActionResult, _ verb: AgentIsland.Verb, mac: String) -> (state: State, text: String) {
        let not = verb == .stop ? "Not stopped" : "Not sent"
        switch r.status {
        case 6 where !r.stopped: return (.notSent, "\(not): Prosper or dch on \(mac) is too old")
        case 4 where !r.stopped: return (.notSent, "\(not): \(mac) refused it")
        default:
            let silent = r.stopped || XrayFarWire.unreached(r.status)
            return (.unconfirmed, "\(mac) \(silent ? "did not answer" : "did not say how it ended"): it is not known whether it "
                + "\(verb == .stop ? "stopped" : "arrived"). Look at it there.")
        }
    }
}
