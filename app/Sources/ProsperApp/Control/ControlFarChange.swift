import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #3341: sessions.rename, stop, restart and focus with `host`: a session of another Mac, looked up as the reads do it
/// (ControlFar.session) and never one of this Mac. Rename, Stop and Restart are the sidebar's own (AgentRemoteActions.begin):
/// its gates, its words, its argv, and the island's one runner, which refuses a second action on a session as busy whoever
/// started the first. The set is the window's while it has a model, so its row shows the word; else `noWindow`.
/// The reply comes when the call has started, as here; how it ended is the row's to say, or a notice's where no row does.
extension ControlFar {
    /// The calls started while Agent Sessions has no model. A window opened meanwhile has a set of its own: its row shows no
    /// word of this call, but the runner still refuses another one, and the end of this one is a notice.
    static let noWindow = AgentRemoteActions()

    static let launchHere = "model and effort go only to a session on this Mac"
    static let undoTitle = "Rename not undone"

    static func notShownYet(_ label: String) -> ControlError {
        ControlError("Agent Sessions does not list \(label) yet: ask again in a moment")
    }

    /// "api on studio", as the sidebar names both; two Macs of one short name keep their whole names.
    static func label(_ title: String, _ host: String) -> String {
        let list = remotes(), all = Set(list.remoteHosts.map(\.host) + list.remoteSessions.map(\.host) + [host])
        return "\(shown(title)) on \(shown(AgentSidebar.hostNames(all)[host] ?? host))"
    }

    static func window() -> AgentWindowModel? { ControlSessions.model().flatMap { $0.closed ? nil : $0 } }

    // MARK: The commands

    /// `command` for the Mac args["host"] names. What the caller sent is checked before anything is asked of dch.
    static func change(_ command: String, _ args: [String: ControlJSON], _ changes: ControlChanges) async throws -> ControlChange {
        guard case .string(let host)? = args["host"], !host.isEmpty else { throw unknown("") }
        _ = try ControlSessions.store()
        let name = try ControlSessions.required(args, "name")
        switch command {
        case "sessions.say": return try await say(args, name, host, changes)   // #3354
        case "sessions.stop":
            let r = try await found(command, name, host)
            try send(.stop, r, changes)
            return started(r, "is stopping")
        case "sessions.restart":
            guard try ControlSessions.launch(args).args.isEmpty else { throw ControlError(launchHere) }
            let r = try await found(command, name, host)
            try send(.restart, r, changes)
            return started(r, "is restarting")
        case "sessions.rename":
            let to = try ControlSessionsEdit.newTitle(args)
            return try rename(try await found(command, name, host), to, changes)
        case "sessions.focus":
            return try focus(try await found(command, name, host))
        default: throw ControlError("\(command) takes no host")
        }
    }

    /// The session under the deadline of a read, so a late list changes nothing. The switch is read again after the wait.
    static func found(_ command: String, _ name: String, _ host: String, exactly: Bool = false) async throws -> Remote {
        final class Box { var r: Remote? }
        let box = Box()
        _ = try await within(DCHControl.readTimeout, command) {
            let r = try await session(name, on: host)
            guard !exactly || r.name == name else { throw missing(name, host) }
            box.r = r
            return .null
        }
        guard EngineSettings.current.agentControlEnabled else { throw ControlError(ControlChanges.offError) }
        guard let r = box.r else { throw missing(name, host) }
        return r
    }

    private static func started(_ r: Remote, _ verb: String, to: String? = nil, undo: (@MainActor () -> Void)? = nil) -> ControlChange {
        let l = label(r.title, r.host)
        return ControlChange(summary: to.map { "\(l) to \($0)" } ?? l, result: .string(OutsideText.shown(r.name, max: 256)), verb: verb,
                             object: l, undo: undo, session: r.name, host: r.host)
    }

    /// Starts `verb` on `r` or throws why not: the menu's refusal, then farCall's (a Mac that does not answer), then busy.
    /// `failed`: the call ended without doing it.
    private static func send(_ verb: AgentWindowVerb, _ r: Remote, alias: String? = nil, _ changes: ControlChanges,
                             failed: (@MainActor @Sendable () -> Void)? = nil) throws {
        let st = try ControlSessions.store(), list = remotes(), key = AgentSidebar.key(r)
        guard !list.speaks || list.listsNow(key) else { throw ControlError(AgentRemoteActions.goneText(key)) }
        if let why = AgentWindowControls.notRun(AgentRemoteActions.menu(r, store: st), verb) { throw ControlError(why) }
        if case .failure(let why) = st.farCall(r) { throw ControlError("Not run: " + why.words) }
        let m = window(), l = label(r.title, r.host)
        let why = (m?.farActions ?? noWindow).begin(verb, r, store: st, alias: alias, namesThere: { _ in [] }) { [open = m != nil] res, shown in
            if !open {
                noWindow.took([])   // its words are nobody's
                list.askAgain(history: true)
            }
            guard let why = notDone(res, verb, r) else { return }
            failed?()
            // Its row says it, while the person can see the window: a closed one is kept a while, its row for nobody (#3360).
            guard !open || !shown || window()?.visible != true else { return }
            let (cmd, what) = switch verb {
            case .stop: ("sessions.stop", "Stop")
            case .restart: ("sessions.restart", "Restart")
            default: ("sessions.rename", "Rename")
            }
            changes.presentFailure(command: cmd, title: "\(what) of \(l)", why: why, session: r.name, host: r.host)
        }
        if let why { throw ControlError(why) }
    }

    /// Why `verb` did not do it, or that nobody said; nil: it did. dch's words, else those of the row or of a spoken Stop.
    static func notDone(_ res: DchActionResult, _ verb: AgentWindowVerb, _ r: Remote) -> String? {
        guard verb != .rename else { return AgentRemoteActions.renameFailure(res, name: shown(r.name), host: r.host) }
        guard !AgentIsland.killedHere(res, r.name) else { return nil }
        let local: AgentIsland.Verb = verb == .restart ? .restart : .stop, last = AgentIsland.lastResult(res, r.name, local)
        if last?.result == "ok" { return nil }
        guard verb == .restart else {
            return last == nil ? SessionTalkRun.unheard(res, .stop, mac: AgentSidebar.shortHost(r.host)).text : AgentIsland.rowText(res, name: r.name, .stop)
        }
        if last == nil, res.status == 0, !res.stopped { return "\(AgentSidebar.shortHost(r.host)) did not say how it ended: look at it there" }
        return AgentRemoteActions.restartText(res, name: r.name, host: r.host)
    }

    // MARK: Rename and its undo

    private static func rename(_ listed: Remote, _ to: String, _ changes: ControlChanges) throws -> ControlChange {
        // A title sent and not yet listed is the one it has now.
        let r = window()?.farActions.shown([listed]).first ?? listed, old = OutsideText.shown(r.alias, max: AgentIsland.renameMax)
        guard AgentIsland.renameArgs(r.name, to, current: OutsideText.shown(r.alias)) != nil else {
            throw ControlError("\(label(r.title, r.host)) is already named \(to)")
        }
        try send(.rename, r, alias: to, changes)
        return started(r, "is being renamed to \(to)", to: to) {
            let refused = ControlChange.undoRefused
            Task { @MainActor in
                do {
                    var now = try await found("sessions.rename", r.name, r.host, exactly: true)
                    now.alias = to   // what this call gave it: the list can still have the one before
                    try send(.rename, now, alias: old, changes, failed: refused)
                } catch {
                    refused()
                    changes.presentFailure(command: "sessions.rename", title: undoTitle, why: (error as? ControlError)?.message ?? DCHControl.cancelled.message,
                                           session: r.name, host: r.host)
                }
            }
        }
    }

    // MARK: Focus

    /// The window shown and the row selected, never attached: only the person's click or Return does that. The local focus's
    /// guards, in its order; the session is looked up before the window is shown. A row the window does not have yet is an
    /// error: the wait for it is a person's click's (AgentRemoteOpen).
    private static func focus(_ r: Remote) throws -> ControlChange {
        guard try ControlSessions.store().shim == nil else { throw ControlError(shim) }
        let away = ControlSessions.model()?.visible != true, id = AgentSidebar.RowID.remote(host: r.host, name: r.name)
        guard let m = ControlSessions.showWindow(), m.store != nil else { throw ControlError(ControlSessions.islandOff) }
        guard m.newSession == nil else { throw ControlError(ControlSessions.formOpen) }
        guard m.remoteLists(id), m.row(id) != nil else { throw notShownYet(label(r.title, r.host)) }
        let before = m.selection
        guard !ControlSessions.retargetsKeys(m, id) else { throw ControlError(ControlSessions.keysInPane) }
        guard away || !m.pickEndsTyping(id) else { throw ControlError(ControlSessions.fieldOpen) }
        m.keepingKeys { m.select(id, arms: false) }
        let l = label(r.title, r.host)
        return ControlChange(summary: "focus \(l)", result: .string(OutsideText.shown(r.name, max: 256)), verb: "focused", object: l,
                             undo: { [weak m] in ControlSessions.focusBack(before, m) }, session: r.name, host: r.host)
    }
}
