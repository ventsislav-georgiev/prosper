import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #3283: Rename, Stop and End of a session of another Mac: `dch --host H` before a local session's own arguments, the
/// results in the local words, and which session runs which one now. One set per window model; the calls run on the
/// island's shared runner under AgentSidebar.key(r) ("@" + host), which no session of this Mac has.
@MainActor
final class AgentRemoteActions {
    typealias Remote = AgentSidebar.Remote
    enum Verb: Hashable, Sendable {
        case stop, end, rename, pin, unpin, restart, move, switchTo
        /// It waits for the agent to pause: the long limit, and an End cuts through it.
        var pauses: Bool { self == .stop || self == .restart }
    }

    /// The first dch that takes these verbs with --host (README "Control verbs"; the other Mac's dch says no itself).
    nonisolated static let minimum = [1, 41, 0]
    /// On top of the local limit, as `remoteReviveBound` is dch's own 600 s and this.
    nonisolated static let linkSlack: TimeInterval = 60
    /// dch takes "a:b" after --host as a second host's name and refuses it.
    nonisolated static let colonReason = "its name has \":\""

    nonisolated static func bound(_ v: Verb) -> TimeInterval {
        (v.pauses ? DchActionRunner.restartBound : DchActionRunner.bound) + linkSlack
    }

    /// false: busy, nothing ran. None under XCTest. `line` and `done` run on the runner's thread.
    var start: (_ key: AgentSessionKey, _ dch: String, _ args: [String], _ verb: Verb, _ line: @escaping @Sendable (String) -> Void,
                _ done: @escaping @Sendable (DchActionResult) -> Void) -> Bool = { key, dch, args, verb, line, done in
        NSClassFromString("XCTestCase") == nil
            && DchActionRunner.shared.start(key, path: dch, args: args, bound: AgentRemoteActions.bound(verb),
                                            yields: verb.pauses, kill: verb == .end,
                                            env: { AgentIsland.listEnv(dir: DchCommand.defaultSocketDir) }, onLine: line, done: done)
    }
    /// #3345: a switch asks dch several times (AgentRemoteSwitch) under one hold on the session. Seams.
    var macs = XrayFarMacs.shared
    var runner = DchActionRunner.shared
    var offMain: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }
    var switchClock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var switchSleep: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// A word changed; `ended`: with it a call of `key` ended.
    var changed: (_ key: AgentSessionKey, _ ended: Bool) -> Void = { _, _ in }

    /// #3289: a pin (true) or unpin of a live session went through: its list does not say it.
    var pinned: (_ key: AgentSessionKey, _ on: Bool) -> Void = { _, _ in }

    /// Counts every change of what a row shows (the sidebar's build reads it).
    private(set) var version = 0
    /// What each session says of its action, while it runs and after.
    private(set) var words: [AgentSessionKey: String] = [:] { didSet { if words != oldValue { version += 1 } } }
    /// The aliases sent and not yet in the list, over the one it still has.
    private var sent: [AgentSessionKey: AgentIsland.SentAlias] = [:] { didSet { version += 1 } }
    /// #3290: the moves sent and not yet in the list, and what `moved` held before the running one.
    private var moved: [AgentSessionKey: Moved] = [:] { didSet { version += 1 } }
    private var undoMove: [AgentSessionKey: Moved] = [:]
    /// Seconds that only grow (tests set it).
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// The Stop's or Restart's own words while an End is over it (the island's killedRows).
    private var under: [AgentSessionKey: String] = [:]
    /// The call that runs, by a number of its own: an answer with another one changes nothing.
    private var running: [AgentSessionKey: [Verb: Int]] = [:]
    /// What `sent` held before the running rename.
    private var undo: [AgentSessionKey: AgentIsland.SentAlias] = [:]
    private var turn = 0

    // MARK: The calls

    typealias Ended = @MainActor @Sendable (_ res: DchActionResult, _ shown: Bool) -> Void

    /// False: another action runs there and nothing ran. An End cuts through a Stop or a Restart, as locally.
    /// `to`: where a move puts it, shown at once.
    /// #3341: `then`: its end, once; `shown` false: this set shows nothing of it, for its window is closed.
    func run(_ verb: Verb, _ r: Remote, dch: String, args: [String], says: String?, alias: String? = nil, to: Place? = nil,
             then: Ended? = nil) -> Bool {
        let key = AgentSidebar.key(r), now = running[key] ?? [:]
        guard verb == .end ? now.keys.allSatisfy(\.pauses) : now.isEmpty else { return false }
        turn += 1
        let mine = turn, name = r.name
        let started = start(key, dch, ["--host", r.host] + args, verb, { [weak self] line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.line(line, key, verb, mine) } }
        }, { [weak self] res in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let shown = self?.ended(res, key, verb, mine, name: name) ?? false
                    then?(res, shown)
                }
            }
        })
        guard started else { return false }
        running[key, default: [:]][verb] = mine
        under[key] = verb == .end && !now.isEmpty ? words[key] ?? "" : nil
        if let alias {
            undo[key] = sent[key]
            let was = sent[key]?.was ?? r.alias
            sent[key] = alias == was ? nil : AgentIsland.SentAlias(alias: alias, was: was)
        }
        if let to {
            undoMove[key] = moved[key]
            moved[key] = Moved(to: to, was: moved[key].map { $0.was + [$0.to] } ?? [Place(r)])
        }
        if let says { words[key] = says }
        changed(key, false)
        return true
    }

    /// #3345: an action of more than one call takes the session, alone; its number, nil when another one has it.
    func began(_ verb: Verb, _ key: AgentSessionKey, says: String) -> Int? {
        guard running[key]?.isEmpty != false, !runner.isBusy(key) else { return nil }
        turn += 1
        running[key] = [verb: turn]
        words[key] = says
        changed(key, false)
        return turn
    }

    /// It ended; false: nobody waits for it any more.
    func finished(_ verb: Verb, _ key: AgentSessionKey, _ mine: Int) -> Bool {
        guard running[key]?[verb] == mine else { return false }
        running[key] = nil
        words[key] = nil
        changed(key, true)
        return true
    }

    /// A phase of the running call ("Pausing…"); dch writes the other Mac's lines as they come.
    private func line(_ line: String, _ key: AgentSessionKey, _ verb: Verb, _ mine: Int) {
        guard running[key]?[verb] == mine, let o = AgentIsland.jsonLine(line), o.name == key.name,
              let t = AgentIsland.phaseText(o) else { return }
        say(t, key, verb)
        changed(key, false)
    }

    /// False: a call of a closed window, nothing changed.
    private func ended(_ res: DchActionResult, _ key: AgentSessionKey, _ verb: Verb, _ mine: Int, name: String) -> Bool {
        guard running[key]?[verb] == mine else { return false }
        running[key]?[verb] = nil
        if running[key]?.isEmpty == true { running[key] = nil }
        switch verb {
        case .switchTo: break   // #3345: `finished`
        case .stop: say(OutsideText.shown(AgentIsland.rowText(res, name: name, .stop)), key, verb)
        case .restart: say(OutsideText.shown(Self.restartText(res, name: name, host: String(key.dir.dropFirst()))), key, verb)
        case .move:
            if let why = Self.moveFailure(res, host: String(key.dir.dropFirst())) {
                moved[key] = undoMove[key]
                words[key] = OutsideText.shown(why)
            } else {
                moved[key]?.until = clock() + Self.moveSettle
                if words[key].map(Self.isMoveWord) == true { words[key] = nil }
            }
        case .end:
            let text = OutsideText.shown(AgentIsland.killText(res)), held = under.removeValue(forKey: key) ?? ""
            if AgentIsland.killed(res) || AgentIsland.killGone(res) {
                words[key] = text
            } else {   // the island's killRow: a Stop's result held back shows first
                words[key] = held.isEmpty || AgentIsland.runningTexts.contains(held) ? text : "\(held); \(text)"
            }
        case .rename:
            if let why = Self.renameFailure(res, name: name, host: String(key.dir.dropFirst())) {
                sent[key] = undo[key]
                words[key] = OutsideText.shown(why)
            } else if words[key].map(Self.isRenameWord) == true {
                words[key] = nil
            }
        case .pin, .unpin:   // #3289: only a failure has a word, as here
            let local: AgentIsland.Verb = verb == .pin ? .pin : .unpin
            if let why = AgentIsland.editFailure(res, name: name, local) {
                words[key] = OutsideText.shown(why)
            } else {
                pinned(key, verb == .pin)
                if ["Pin ", "Unpin "].contains(where: { words[key]?.hasPrefix($0) == true }) { words[key] = nil }
            }
        }
        changed(key, true)
        return true
    }

    private func say(_ text: String, _ key: AgentSessionKey, _ verb: Verb) {
        if verb.pauses, under[key] != nil { under[key] = text } else { words[key] = text }
    }

    // MARK: The list

    /// `list` with the aliases and moves sent and not yet in it.
    func shown(_ list: [Remote]) -> [Remote] {
        sent.isEmpty && moved.isEmpty ? list : list.map { r in
            let key = AgentSidebar.key(r)
            var r = r
            if let a = sent[key], r.alias == a.was { r.alias = a.alias }
            if let m = moved[key], m.was.contains(Place(r)) { (r.group, r.manual) = (m.to.group, m.to.manual) }
            return r
        }
    }

    /// A list came: an alias or a place it says anew wins; a session it leaves out takes its words along, so a later one of that name
    /// starts clean. What still runs keeps them.
    func took(_ list: [Remote]) {
        guard !(words.isEmpty && sent.isEmpty && under.isEmpty && moved.isEmpty) else { return }
        let aliases = Dictionary(list.map { (AgentSidebar.key($0), $0.alias) }, uniquingKeysWith: { a, _ in a })
        func keeps(_ k: AgentSessionKey) -> Bool { aliases[k] != nil || running[k] != nil }
        if !words.keys.allSatisfy(keeps) { words = words.filter { keeps($0.key) } }
        under = under.filter { keeps($0.key) }
        let left = sent.filter { k, a in aliases[k].map { $0 == a.was } ?? (running[k] != nil) }
        if left.count != sent.count { sent = left }
        guard !moved.isEmpty else { return }
        let places = Dictionary(list.map { (AgentSidebar.key($0), Place($0)) }, uniquingKeysWith: { a, _ in a }), t = clock()
        let still = moved.filter { k, m in
            places[k].map { m.was.contains($0) && (m.until.map { t < $0 } ?? true) } ?? (running[k] != nil)
        }
        if still.count != moved.count { moved = still }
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

    /// The local header's items that work there: Open in terminal, Rename, Restart (#3290), Stop, End and Pin in
    /// History (#3289). The rest is left out, not shown off.
    static func menu(_ r: Remote, store: AgentIslandStore?) -> [AgentWindowMenuEntry] {
        guard let store else { return [.open(enabled: true)] }
        let why = r.name.contains(":") ? colonReason : store.shim != nil ? AgentIsland.shimRefusal
            : DchCommand.gate(store.controlDch, masters: [], minimum: minimum).refusal
        let whyRestart = moveOff(r, store: store)   // #3290: the newer of the two limits, the same reasons
        var out: [AgentWindowMenuEntry] = []
        for e in AgentWindowControls.sessionMenu(standIn(r), store: store, ended: false) {
            switch e {
            case let .item(title, on, verb) where [.rename, .restart, .stop, .kill, .pin].contains(verb):
                let off = verb == .restart ? whyRestart : why
                let plain = title.hasSuffix("\u{2026}") ? String(title.dropLast()) : title
                out.append(on && off != nil ? .item(AgentIsland.label(plain, needs: off), enabled: false, verb: verb) : e)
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
        AgentWindowControls.question(v, standIn(r, title: "\(OutsideText.shown(r.title)) on \(mac)"), ifOlder: true)
    }

    /// What its row says while a call runs; nil: its state. Ended words are the notice line's.
    nonisolated static func rowWords(_ words: String?) -> String? {
        words == AgentIsland.killingText || words == switchingText ? words : AgentWindowControls.lock(words)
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
        refusalText(.remote(host: r.host, name: r.name)) ?? farWords(r)
    }

    /// The words of its action, else why its first prompt did not arrive (#3293).
    func farWords(_ r: AgentSidebar.Remote) -> String? {
        let key = AgentSidebar.key(r)
        return farActions.words[key] ?? farDrafts[key]?.why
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
        return farActions.begin(verb, r, store: store, alias: alias, namesThere: namesThere)
    }

    /// A word of an action changed; `ended`: its call is over, so the list is asked at once and a busy refusal goes.
    func farChanged(_ key: AgentSessionKey, ended: Bool) {
        guard !closed else { return }
        if ended {
            if let r = refusal, r.id == Self.liveRow(key),
               [AgentIsland.stopBusyText, AgentIsland.killBusyText, AgentIsland.renameBusyText, AgentRemoteActions.busyText(.pin),
                AgentRemoteActions.busyText(.unpin), AgentIsland.restartBusyText, AgentIsland.groupSetBusyText, AgentWindowText.busy].contains(r.text) { refusal = nil }
            remotes.askAgain(history: true)
        }
        objectWillChange.send()   // the notice line, also when no row changes
        refresh()
    }
}

extension AgentRemoteActions {
    /// `verb` on `r`, a row its Mac lists now, through the checks and the argv of the menu; nil: it started, else why not.
    /// #3341: the sidebar's and sessions.rename, stop and restart alike.
    func begin(_ verb: AgentWindowVerb, _ r: Remote, store: AgentIslandStore, alias: String? = nil,
               namesThere: (String) -> Set<String>, then: Ended? = nil) -> String? {
        if let why = AgentWindowControls.notRun(AgentRemoteActions.menu(r, store: store), verb) { return why }
        guard AgentSidebar.remoteOK(r.host), AgentSidebar.remoteOK(r.name), AgentIsland.passable(r.name),
              let dch = store.controlDch?.path else { return "Not run: " + AgentWindowControls.unavailable }
        let call: (verb: AgentRemoteActions.Verb, args: [String]?, says: String?, busy: String)
        switch verb {
        case .restart:   // #3290: without -f, --model or --effort: a dch there takes this form alone
            call = (.restart, AgentIsland.restartArgs(r.name, force: false), AgentIsland.restartingText, AgentIsland.restartBusyText)
        case .stop: call = (.stop, AgentIsland.stopArgs([r.name]), AgentIsland.stoppingText, AgentIsland.stopBusyText)
        case .kill: call = (.end, AgentIsland.killArgs(r.name), AgentIsland.killingText, AgentIsland.killBusyText)
        case .rename:
            call = (.rename, alias.flatMap { AgentIsland.renameArgs(r.name, $0, current: OutsideText.shown(r.alias)) }, nil,
                    AgentIsland.renameBusyText)
        case .pin:   // #3289: the record of the running session alone, never each one of its name
            let on = !store.livePinned(AgentSidebar.key(r))
            guard !namesThere(r.host).contains(r.name + ".json") else { return "Not run: " + AgentIsland.ambiguousText }
            call = (on ? .pin : .unpin, AgentIsland.pinArgs([r.name + ".json"], pin: on), nil, AgentRemoteActions.busyText(on ? .pin : .unpin))
        default: return "Not run: " + AgentWindowControls.unavailable
        }
        guard let args = call.args else { return "Not run: " + AgentWindowControls.unavailable }
        return run(call.verb, r, dch: dch, args: args, says: call.says, alias: verb == .rename ? args.last : nil, then: then) ? nil : call.busy
    }
}

// MARK: - #3289: a History record of another Mac

extension AgentRemoteActions {
    /// Pin, Unpin and Remove as the runner gets them.
    struct RecordCall: Equatable {
        let dch: String
        let args: [String]
        let verb: AgentIsland.Verb
    }

    struct Refused: Error, Equatable { let text: String }

    nonisolated static func busyText(_ v: AgentIsland.Verb) -> String { "\(v.rawValue) not run: another job is running" }

    nonisolated static func staleText(_ r: DchHistoryRecord) -> String {
        "Not run: \(AgentSidebar.shortHost(String(r.key.dir.dropFirst()))) does not answer now, so its History is an earlier one"
    }

    /// The limit of a call on a record (`remoteVerb`): a pin or a removal waits for no agent.
    nonisolated static func recordBound(_ args: [String]) -> TimeInterval {
        args.count > 2 && ["--pin", "--unpin", "--forget"].contains(args[2]) ? DchActionRunner.bound + linkSlack
            : AgentWindowModel.remoteReviveBound
    }

    /// `<file>.json`, this one record: a bare name is each record of it, and the session that runs by it. nil: dch has no
    /// such word for it (no file said, or `taken`, the names there, has it as a session's name too).
    nonisolated static func recordFile(_ r: DchHistoryRecord, taken: Set<String>) -> String? {
        let file = r.file + ".json"
        return r.file.isEmpty || !AgentIsland.passable(file) || taken.contains(file) ? nil : file
    }

    /// The name dch says the session came back under, also when only its message was not sent (a failed line). nil: it says
    /// none; the record's own name is no guess, another session may run by it.
    nonisolated static func resumedName(_ res: DchActionResult) -> String? {
        res.json.last(where: { $0.isFinal })?.revivedAs.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The local items (`entries`), Pin and Remove off with the reason where dch cannot run them there.
    static func historyMenu(_ entries: [AgentWindowMenuEntry], _ r: DchHistoryRecord, store: AgentIslandStore) -> [AgentWindowMenuEntry] {
        let why = r.file.contains(":") ? colonReason : store.shim != nil ? AgentIsland.shimRefusal
            : DchCommand.gate(store.controlDch, masters: [], minimum: minimum).refusal
        guard let why else { return entries }
        return entries.map { e in
            guard case let .item(title, true, verb) = e, verb == .pin || verb == .remove else { return e }
            let plain = title.hasSuffix("\u{2026}") ? String(title.dropLast()) : title
            return .item(AgentIsland.label(plain, needs: why), enabled: false, verb: verb)
        }
    }

    /// The local question for this one record, the Mac named after the title.
    static func removeQuestion(_ r: DchHistoryRecord, mac: String) -> String {
        var r = r
        r.alias = "\(OutsideText.shown(r.title)) on \(mac)"
        if let id = r.agent?.sessionID { r.agent?.sessionID = OutsideText.shown(id) }
        if let id = r.codex?.threadID { r.codex?.threadID = OutsideText.shown(id) }
        return AgentWindowControls.removeQuestion(r)
    }
}

extension AgentWindowModel {
    /// The names of the sessions and records of `host`.
    func namesThere(_ host: String) -> Set<String> {
        Set(remoteSessions.filter { $0.host == host }.map(\.name) + remoteHistory.filter { $0.host == host }.map(\.record.name))
    }

    /// `r` as its Mac's History has it now; nil: it went, or another one took its file.
    func farRecordNow(_ r: DchHistoryRecord) -> AgentSidebar.RemoteRecord? {
        guard !closed, Self.isRemote(r) else { return nil }
        return remoteHistory.first { $0.record.id == r.id && $0.record.lastSeen == r.lastSeen && $0.record.started == r.started }
    }

    /// The dch call for Pin, Unpin or Remove of `r`, everything checked anew.
    func recordCall(_ verb: AgentWindowVerb, _ r: DchHistoryRecord) -> Result<AgentRemoteActions.RecordCall, AgentRemoteActions.Refused> {
        func no(_ why: String) -> Result<AgentRemoteActions.RecordCall, AgentRemoteActions.Refused> { .failure(.init(text: why)) }
        let host = String(r.key.dir.dropFirst())
        // The file of the name itself is the running session's once one runs by that name.
        guard let now = farRecordNow(r), now.record.isAside || !remoteLists(.remote(host: host, name: r.name)) else {
            return no(AgentRemoteActions.goneText(r.key))
        }
        guard !now.stale else { return no(AgentRemoteActions.staleText(r)) }
        guard let store else { return no("Not run: " + AgentWindowControls.unavailable) }
        if let why = AgentWindowControls.notRun(AgentWindowControls.historyMenu(now.record, store: store), verb,
                                                absent: AgentWindowControls.historyOff(verb, now.record, store: store)) { return no(why) }
        guard let file = AgentRemoteActions.recordFile(now.record, taken: namesThere(host)) else {
            return no("Not run: " + (r.file.isEmpty ? AgentWindowControls.unavailable : AgentIsland.ambiguousText))
        }
        // By what the menu said: a pin made meanwhile is not taken back by a click on Pin.
        let local: AgentIsland.Verb = verb == .remove ? .remove : r.pinned ? .unpin : .pin
        guard AgentSidebar.remoteOK(host), let dch = store.controlDch?.path,
              let args = verb == .remove ? AgentIsland.forgetArgs([file]) : AgentIsland.pinArgs([file], pin: local == .pin) else {
            return no("Not run: " + AgentWindowControls.unavailable)
        }
        return .success(.init(dch: dch, args: ["--host", host] + args, verb: local))
    }
}
