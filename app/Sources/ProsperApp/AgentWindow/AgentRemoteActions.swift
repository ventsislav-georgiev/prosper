import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #3283: Rename, Stop and End of a session of another Mac: `dch --host H` before a local session's own arguments, the
/// results in the local words, and which session runs which one now. One set per window model; the calls run on the
/// island's shared runner under AgentSidebar.key(r) ("@" + host), which no session of this Mac has.
@MainActor
final class AgentRemoteActions {
    typealias Remote = AgentSidebar.Remote
    enum Verb: Hashable, Sendable { case stop, end, rename }

    /// The first dch that takes these verbs with --host (README "Control verbs"; the other Mac's dch says no itself).
    nonisolated static let minimum = [1, 41, 0]
    /// On top of the local limit, as `remoteReviveBound` is dch's own 600 s and this.
    nonisolated static let linkSlack: TimeInterval = 60
    /// dch takes "a:b" after --host as a second host's name and refuses it.
    static let colonReason = "its name has \":\""

    nonisolated static func bound(_ v: Verb) -> TimeInterval {
        (v == .stop ? DchActionRunner.restartBound : DchActionRunner.bound) + linkSlack
    }

    /// false: busy, nothing ran. None under XCTest. `line` and `done` run on the runner's thread.
    var start: (_ key: AgentSessionKey, _ dch: String, _ args: [String], _ verb: Verb, _ line: @escaping @Sendable (String) -> Void,
                _ done: @escaping @Sendable (DchActionResult) -> Void) -> Bool = { key, dch, args, verb, line, done in
        NSClassFromString("XCTestCase") == nil
            && DchActionRunner.shared.start(key, path: dch, args: args, bound: AgentRemoteActions.bound(verb),
                                            yields: verb == .stop, kill: verb == .end,
                                            env: { AgentIsland.listEnv(dir: DchCommand.defaultSocketDir) }, onLine: line, done: done)
    }
    /// A word changed; `ended`: with it a call of `key` ended.
    var changed: (_ key: AgentSessionKey, _ ended: Bool) -> Void = { _, _ in }

    /// Counts every change of what a row shows (the sidebar's build reads it).
    private(set) var version = 0
    /// What each session says of its action, while it runs and after.
    private(set) var words: [AgentSessionKey: String] = [:] { didSet { if words != oldValue { version += 1 } } }
    /// The aliases sent and not yet in the list, over the one it still has.
    private var sent: [AgentSessionKey: AgentIsland.SentAlias] = [:] { didSet { version += 1 } }
    /// The Stop's own words while an End is over it (the island's killedRows).
    private var under: [AgentSessionKey: String] = [:]
    /// The call that runs, by a number of its own: an answer with another one changes nothing.
    private var running: [AgentSessionKey: [Verb: Int]] = [:]
    /// What `sent` held before the running rename.
    private var undo: [AgentSessionKey: AgentIsland.SentAlias] = [:]
    private var turn = 0

    // MARK: The calls

    /// False: another action runs there and nothing ran. An End cuts through a Stop, as locally.
    func run(_ verb: Verb, _ r: Remote, dch: String, args: [String], says: String?, alias: String? = nil) -> Bool {
        let key = AgentSidebar.key(r), now = running[key] ?? [:]
        guard verb == .end ? now.keys.allSatisfy({ $0 == .stop }) : now.isEmpty else { return false }
        turn += 1
        let mine = turn, name = r.name
        let started = start(key, dch, ["--host", r.host] + args, verb, { [weak self] line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.line(line, key, verb, mine) } }
        }, { [weak self] res in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(res, key, verb, mine, name: name) } }
        })
        guard started else { return false }
        running[key, default: [:]][verb] = mine
        under[key] = verb == .end && now[.stop] != nil ? words[key] ?? "" : nil
        if let alias {
            undo[key] = sent[key]
            let was = sent[key]?.was ?? r.alias
            sent[key] = alias == was ? nil : AgentIsland.SentAlias(alias: alias, was: was)
        }
        if let says { words[key] = says }
        changed(key, false)
        return true
    }

    /// A phase of the running call ("Pausing…"); dch writes the other Mac's lines as they come.
    private func line(_ line: String, _ key: AgentSessionKey, _ verb: Verb, _ mine: Int) {
        guard running[key]?[verb] == mine, let o = AgentIsland.jsonLine(line), o.name == key.name,
              let t = AgentIsland.phaseText(o) else { return }
        say(t, key, verb)
        changed(key, false)
    }

    private func ended(_ res: DchActionResult, _ key: AgentSessionKey, _ verb: Verb, _ mine: Int, name: String) {
        guard running[key]?[verb] == mine else { return }
        running[key]?[verb] = nil
        if running[key]?.isEmpty == true { running[key] = nil }
        switch verb {
        case .stop: say(OutsideText.shown(AgentIsland.rowText(res, name: name, .stop)), key, verb)
        case .end:
            let text = OutsideText.shown(AgentIsland.killText(res)), held = under.removeValue(forKey: key) ?? ""
            if AgentIsland.killed(res) || AgentIsland.killGone(res) {
                words[key] = text
            } else {   // the island's killRow: a Stop's result held back shows first
                words[key] = held.isEmpty || AgentIsland.runningTexts.contains(held) ? text : "\(held); \(text)"
            }
        case .rename:
            if let why = AgentIsland.renameFailure(res, name: name) {
                sent[key] = undo[key]
                words[key] = OutsideText.shown(why)
            } else if words[key]?.hasPrefix("Couldn't rename ") == true {
                words[key] = nil
            }
        }
        changed(key, true)
    }

    private func say(_ text: String, _ key: AgentSessionKey, _ verb: Verb) {
        if verb == .stop, under[key] != nil { under[key] = text } else { words[key] = text }
    }

    // MARK: The list

    /// `list` with the aliases sent and not yet in it.
    func shown(_ list: [Remote]) -> [Remote] {
        sent.isEmpty ? list : list.map { r in
            guard let a = sent[AgentSidebar.key(r)], r.alias == a.was else { return r }
            var r = r
            r.alias = a.alias
            return r
        }
    }

    /// A list came: an alias it says anew wins; a session it leaves out takes its words along, so a later one of that name
    /// starts clean. What still runs keeps them.
    func took(_ list: [Remote]) {
        guard !(words.isEmpty && sent.isEmpty && under.isEmpty) else { return }
        let aliases = Dictionary(list.map { (AgentSidebar.key($0), $0.alias) }, uniquingKeysWith: { a, _ in a })
        func keeps(_ k: AgentSessionKey) -> Bool { aliases[k] != nil || running[k] != nil }
        if !words.keys.allSatisfy(keeps) { words = words.filter { keeps($0.key) } }
        under = under.filter { keeps($0.key) }
        let left = sent.filter { k, a in aliases[k].map { $0 == a.was } ?? (running[k] != nil) }
        if left.count != sent.count { sent = left }
    }

    /// The window closed: every answer still to come changes nothing.
    func close() { running = [:] }

    // MARK: The menu and the question, from the local ones

    /// `r` as the local menu, gates and question read a session. Its version: the other Mac's dch is not known here and
    /// refuses by itself.
    static func standIn(_ r: Remote, title: String? = nil) -> AgentSession {
        AgentSession(key: AgentSidebar.key(r), alias: title ?? OutsideText.shown(r.title), activity: r.activity ?? 0,
                     state: r.state ?? .idle, agents: 0, version: DchCommand.versionString(minimum), cwd: r.cwd ?? "",
                     agent: r.agent == .codex ? "codex" : "")
    }

    /// The local header's items that work there: Open in terminal, Rename, Stop, End. The rest is left out, not shown off.
    static func menu(_ r: Remote, store: AgentIslandStore?) -> [AgentWindowMenuEntry] {
        guard let store else { return [.open(enabled: true)] }
        let why = r.name.contains(":") ? colonReason : store.shim != nil ? AgentIsland.shimRefusal
            : DchCommand.gate(store.controlDch, masters: [], minimum: minimum).refusal
        var out: [AgentWindowMenuEntry] = []
        for e in AgentWindowControls.sessionMenu(standIn(r), store: store, ended: false) {
            switch e {
            case let .item(title, on, verb) where [.rename, .stop, .kill].contains(verb):
                let plain = title.hasSuffix("\u{2026}") ? String(title.dropLast()) : title
                out.append(on && why != nil ? .item(AgentIsland.label(plain, needs: why), enabled: false, verb: verb) : e)
            case .item: break
            case .open: out.append(.open(enabled: store.shim == nil))   // a shim has no --host
            case .divider: if out.last != .divider { out.append(e) }
            default: out.append(e)
            }
        }
        if out.last == .divider { out.removeLast() }
        return out
    }

    /// The local question, the Mac named after the title.
    static func question(_ v: AgentWindowVerb, _ r: Remote, mac: String) -> String {
        AgentWindowControls.question(v, standIn(r, title: "\(OutsideText.shown(r.title)) on \(mac)"))
    }

    /// What its row says while a call runs; nil: its state. Ended words are the notice line's.
    nonisolated static func rowWords(_ words: String?) -> String? {
        words == AgentIsland.killingText ? words : AgentWindowControls.lock(words)
    }

    nonisolated static func goneText(_ key: AgentSessionKey) -> String {
        "Not run: \(OutsideText.shown(key.name)) is no longer listed on \(AgentSidebar.shortHost(String(key.dir.dropFirst())))"
    }
}

extension AgentWindowModel {
    nonisolated static func isFar(_ key: AgentSessionKey) -> Bool { key.dir.hasPrefix("@") }

    nonisolated static func liveRow(_ key: AgentSessionKey) -> AgentSidebar.RowID {
        isFar(key) ? .remote(host: String(key.dir.dropFirst()), name: key.name) : .live(key)
    }

    /// The session as its Mac lists it now, by host and name; nil: gone, or nobody asks for the list.
    func farNow(_ key: AgentSessionKey) -> AgentSidebar.Remote? {
        guard !closed, Self.isFar(key), remotes.listsNow(key) else { return nil }
        return remoteSessions.first { AgentSidebar.key($0) == key }
    }

    /// The asked session of another Mac as it is now.
    var confirmingFar: AgentSidebar.Remote? { confirming.flatMap { $0.verb == .remove ? nil : farNow($0.key) } }

    /// What the notice line over its terminal says: a refusal, else the action's words.
    func farNotice(_ r: AgentSidebar.Remote) -> String? {
        refusalText(.remote(host: r.host, name: r.name)) ?? farActions.words[AgentSidebar.key(r)]
    }

    /// Open in terminal: the local way (AgentIslandController.jump), with the other Mac's attach.
    func openFar(_ r: AgentSidebar.Remote) {
        guard store?.shim == nil, let now = farNow(AgentSidebar.key(r)) else { return }
        openSession(AgentRemoteActions.standIn(now))
    }

    /// Runs `verb` on `r`, checked anew; nil: it started, else why not.
    func runFar(_ verb: AgentWindowVerb, _ r: AgentSidebar.Remote, alias: String? = nil) -> String? {
        let gone = AgentRemoteActions.goneText(AgentSidebar.key(r))
        guard let store, farNow(AgentSidebar.key(r)) != nil else { return gone }
        if let why = AgentWindowControls.notRun(AgentRemoteActions.menu(r, store: store), verb) { return why }
        guard AgentSidebar.remoteOK(r.host), AgentSidebar.remoteOK(r.name), AgentIsland.passable(r.name),
              let dch = store.controlDch?.path else { return "Not run: " + AgentWindowControls.unavailable }
        let call: (verb: AgentRemoteActions.Verb, args: [String]?, says: String?, busy: String)
        switch verb {
        case .stop: call = (.stop, AgentIsland.stopArgs([r.name]), AgentIsland.stoppingText, AgentIsland.stopBusyText)
        case .kill: call = (.end, AgentIsland.killArgs(r.name), AgentIsland.killingText, AgentIsland.killBusyText)
        case .rename:
            call = (.rename, alias.flatMap { AgentIsland.renameArgs(r.name, $0, current: OutsideText.shown(r.alias)) }, nil,
                    AgentIsland.renameBusyText)
        default: return "Not run: " + AgentWindowControls.unavailable
        }
        guard let args = call.args else { return "Not run: " + AgentWindowControls.unavailable }
        return farActions.run(call.verb, r, dch: dch, args: args, says: call.says, alias: verb == .rename ? args.last : nil) ? nil : call.busy
    }

    /// A word of an action changed; `ended`: its call is over, so the list is asked at once and a busy refusal goes.
    func farChanged(_ key: AgentSessionKey, ended: Bool) {
        guard !closed else { return }
        if ended {
            if let r = refusal, r.id == Self.liveRow(key),
               [AgentIsland.stopBusyText, AgentIsland.killBusyText, AgentIsland.renameBusyText].contains(r.text) { refusal = nil }
            remotes.askAgain(history: true)
        }
        objectWillChange.send()   // the notice line, also when no row changes
        refresh()
    }
}
