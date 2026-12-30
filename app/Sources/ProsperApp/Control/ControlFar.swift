import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #3287: the reading commands with `host`: a session of another Mac, by a name remote.list gives. Nothing here looks at a
/// session of this Mac, and without `host` nothing here is reached. What another Mac says is outside text: it leaves cleaned
/// and capped, and none of it is logged. A question or a permission prompt is told by the state word alone.
/// On demand only: the list somebody reads now, else one bounded call; a wait follows the list for as long as it runs.
@MainActor
enum ControlFar {
    typealias Remote = AgentSidebar.Remote

    // MARK: Seams

    /// The one list of the other Macs (#3284).
    static var remotes: @MainActor () -> AgentRemoteSessions = { ControlSessions.model()?.remotes ?? .shared }
    /// One bounded dch run, ended with its call; none under XCTest.
    static var run: @Sendable (_ dch: String, _ args: [String], _ max: Int) async -> (status: Int32, out: Data) = { dch, args, max in
        guard NSClassFromString("XCTestCase") == nil else { return (-1, Data()) }
        let env = DchCommand.listEnv(dir: DchCommand.defaultSocketDir)
        return await DCHControl.cancellableRun(XrayChild()) { child in
            XrayReader.runBounded(child, dch, args, env, outputLimit: max)
        }
    }
    /// How long a wait gives a Mac that has not answered since it began.
    static var hold: @Sendable () async -> Void = { await DCHControl.sleep(AgentRemoteSessions.remoteHoldFor) }

    // MARK: Words

    static let shim = "sessions of another Mac are \(AgentIsland.shimRefusal)"
    static let cwdHere = "cwd names a folder of this Mac: give session with host"
    static let hint = " (another Mac may have it: remote.list shows the other Macs)"
    static let listFailed = "the list of other Macs could not be read: ask again"
    static let waitNeeds = "sessions.wait for another Mac needs dch \(DchCommand.versionString(AgentRemoteSessions.remoteFollowDch))"
    static let maxList = 4 << 20

    static func shown(_ s: String) -> String { OutsideText.shown(s, max: 64) }
    static func unknown(_ host: String) -> ControlError { ControlError("no other Mac is known as \"\(shown(host))\" (remote.list lists them)") }
    static func silent(_ host: String) -> ControlError { ControlError("\(shown(host)) does not answer now: what runs there is not known") }
    static func missing(_ name: String, _ host: String) -> ControlError {
        ControlError("no live session named \(shown(name)) on \(shown(host)) (sessions.list with host lists them)")
    }
    static func colon(_ name: String, _ host: String) -> ControlError {
        ControlError("\(shown(name)) on \(shown(host)) cannot be read from here: \(AgentRemoteActions.colonReason)")
    }

    /// dch's exits for a verb run on another Mac (its README, "Control verbs"), but for 0.
    static func failure(_ status: Int32, _ host: String, _ what: String) -> ControlError {
        switch status {
        case 4: ControlError("\(shown(host)) refused to give \(what)")
        case 6: ControlError("the dch on \(shown(host)) is too old to give \(what)")
        case 7: ControlError("\(shown(host)) cannot be reached")
        case -1: ControlError("\(shown(host)) did not answer in time")
        case DchCommand.overCap: ControlError(DCHControl.tooLarge)
        default: ControlError("\(shown(host)) could not give \(what)")
        }
    }

    // MARK: The list

    struct Known {
        var list: AgentRemoteList
        /// Somebody reads it all the time; false: read once, for this reply.
        var live: Bool

        func rows(_ host: String) -> [Remote] { list.rows.filter { $0.host == host } }
        /// nil: nobody says.
        func stale(_ host: String) -> Bool? {
            if let h = list.hosts?.first(where: { $0.host == host }) { return h.stale }
            let mine = rows(host)
            return mine.isEmpty ? nil : mine.allSatisfy(\.stale)
        }
    }

    /// The dch that calls other Macs.
    static func dch() throws -> DchCommand.Binary {
        let st = try ControlSessions.store()
        guard st.shim == nil else { throw ControlError(shim) }
        let gate = DchCommand.gate(st.controlDch, masters: [], minimum: AgentRemoteActions.minimum)
        guard gate.refusal == nil, let dch = st.controlDch else { throw ControlError("another Mac " + (gate.refusal ?? "needs dch")) }
        return dch
    }

    /// The list a reader keeps now; nil: what is kept can be hours old.
    static func kept(_ r: AgentRemoteSessions) -> Known? {
        r.speaks ? Known(list: AgentRemoteList(rows: r.remoteSessions, hosts: r.remoteHosts), live: true) : nil
    }

    static func known() async throws -> Known {
        if let k = kept(remotes()) { return k }
        let dch = try dch()
        let hosts = DchCommand.isAtLeast(dch.version, AgentRemoteSessions.remoteHostsDch) ? [AgentRemoteSessions.remoteHostsArg] : []
        let r = await run(dch.path, ["--ls-json", "--remote"] + hosts, maxList)
        guard r.status == 0, let list = AgentRemoteList.parse(r.out) else { throw ControlError(listFailed) }
        return Known(list: list, live: false)
    }

    /// The sessions of `host`, which must be a name dch already gave. A list read once gives a Mac 0.3 s; one that was
    /// slower is asked by itself.
    static func sessions(_ host: String) async throws -> (rows: [Remote], stale: Bool) {
        let k = try await known(), mine = k.rows(host)
        guard k.list.hosts?.contains(where: { $0.host == host }) == true || !mine.isEmpty
                || remotes().remoteHistory.contains(where: { $0.host == host }) else { throw unknown(host) }
        if k.stale(host) == false { return (mine, false) }
        guard !k.live else {
            guard !mine.isEmpty else { throw silent(host) }
            return (mine, true)
        }
        let r = await run(try dch().path, ["--host", host, "--ls-json"], maxList)
        if r.status == 0, let rows = own(r.out, host) { return (rows, false) }
        guard !mine.isEmpty, r.status != 4 else { throw failure(r.status, host, "its sessions") }
        return (mine, true)
    }

    /// `dch --host H --ls-json`: that Mac's own rows, which name no host and list the shells one by one. nil: not a list.
    static func own(_ data: Data, _ host: String) -> [Remote]? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        let named = rows.map { row -> [String: Any] in
            var o = row
            (o["host"], o["stale"]) = (host, nil)
            if let list = o["shells"] as? [Any] { o["shells"] = list.count }
            if o["activity"] == nil { o["activity"] = o["activity_epoch"] }
            return o
        }
        return (try? JSONSerialization.data(withJSONObject: named)).flatMap { AgentRemoteList.parse($0)?.rows }
    }

    /// The session `name` of `host`: by its name there, else by its shown title, as a local one is looked up.
    static func session(_ name: String, on host: String) async throws -> Remote {
        let rows = try await sessions(host).rows
        var hits = rows.filter { $0.name == name }
        if hits.isEmpty { hits = rows.filter { OutsideText.shown($0.title).lowercased() == name.lowercased() } }
        guard hits.count < 2 else { throw ControlError("\(hits.count) sessions on \(shown(host)) are named \(shown(name)): use the name, not the title") }
        guard let r = hits.first else { throw missing(name, host) }
        return r
    }

    /// `find`'s session of this Mac. Its refusal says one thing more when only another Mac's list, as kept, has the name.
    static func here<T>(_ name: String?, in st: AgentIslandStore, _ find: () throws -> T) throws -> T {
        do { return try find() } catch let e as ControlError {
            guard let name, !st.sessions.contains(where: { $0.name == name || $0.title.lowercased() == name.lowercased() }),
                  remotes().remoteSessions.contains(where: { r in
                      r.name == name || "\(r.host):\(r.name)" == name || OutsideText.shown(r.title).lowercased() == name.lowercased()
                  }) else { throw e }
            throw ControlError(e.message + hint, code: e.code)
        }
    }

    // MARK: The commands

    /// `command` for the Mac args["host"] names.
    static func answer(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        guard case .string(let host)? = args["host"], !host.isEmpty else { throw unknown("") }
        _ = try dch()
        let xray = command.hasPrefix("xray.")
        guard !xray || args["cwd"] == nil else { throw ControlError(cwdHere) }
        let name = command == "sessions.list" ? "" : try ControlSessions.required(args, xray ? "session" : "name")
        let read = DCHControl.readTimeout
        switch command {
        case "sessions.list":
            return try await within(read, command) { listJSON(host, try await sessions(host)) }
        case "sessions.get":
            return try await within(read, command) { getJSON(try await session(name, on: host)) }
        case "sessions.wait":
            let state = ControlSessions.string(args, "state") ?? "idle", changed = args["changed"] == .bool(true)
            let limit = try ControlSessionsRead.seconds(args, fallback: DCHControl.waitTimeout)
            return try await within(limit, command, late: DCHControl.waitLate(state, limit)) {
                try await wait(try await session(name, on: host), state, changed: changed)
            }
        case "sessions.screen":
            let lines = try ControlSessionsRead.whole(args, "lines", 1...DCHControl.maxLines, fallback: DCHControl.defaultLines)
            return try await within(try ControlSessionsRead.seconds(args, fallback: read), command) {
                try await screen(try await session(name, on: host), lines: lines)
            }
        case "sessions.transcript":
            let limit = try ControlSessionsRead.whole(args, "limit", 1...DCHControl.maxLimit, fallback: DCHControl.defaultLimit)
            let since = args["since"] == nil ? nil : try ControlSessionsRead.whole(args, "since", 0...(1 << 53), fallback: 0)
            _ = try ControlXray.gated()
            return try await within(try ControlSessionsRead.seconds(args, fallback: read), command) {
                try await transcript(try target(try await session(name, on: host)), since: since, limit: limit)
            }
        case _ where xray:
            _ = try ControlXray.gated()
            return try await within(try ControlXray.timeout(args), command) {
                let t = try target(try await session(name, on: host)), port = AppDCHControlPort()
                return try await ControlXray.far.withValue(t) {
                    switch command {
                    case "xray.search": try await port.search(args)
                    case "xray.ref": try await port.ref(args)
                    default: try await port.xray(command, args)
                    }
                }
            }
        default: throw ControlError("\(command) takes no host")
        }
    }

    /// The whole of one command, its look at the list included, under one deadline.
    static func within(_ seconds: Double, _ command: String, late: String? = nil,
                       _ work: @escaping @MainActor @Sendable () async throws -> ControlJSON) async throws -> ControlJSON {
        try await ControlSessionsRead.within(seconds, command, late: late ?? ControlXray.timedOut(command, seconds), settles: false) {
            do { return .success(try await work()) } catch { return .failure(error as? ControlError ?? DCHControl.cancelled) }
        }
    }

    /// The X-ray of `r`, or why there is none.
    static func target(_ r: Remote) throws -> XrayTarget {
        guard !r.name.contains(":") else { throw colon(r.name, r.host) }
        guard let t = XrayTarget(host: r.host, name: r.name) else { throw missing(r.name, r.host) }
        if let why = XrayPanels.namesakeRefusal(t) { throw ControlError(why) }
        return t
    }

    // MARK: sessions.list and sessions.get

    static func text(_ s: String?, _ max: Int = 160) -> ControlJSON {
        s.map { OutsideText.shown($0, max: max) }.flatMap { $0.isEmpty ? nil : .string($0) } ?? .null
    }
    static func number(_ n: Int?) -> ControlJSON { n.map { .number(Double($0)) } ?? .null }

    /// The local list's names for what the row knows; null: not known. A stale row's counts were of then.
    static func item(_ r: Remote) -> [String: ControlJSON] {
        let agent: ControlJSON = switch r.agent {
        case .claude: .string("claude")
        case .codex: .string("codex")
        case nil: .null
        }
        let group: ControlJSON = switch r.group {
        case .notSaid: .null
        case .ungrouped: .string("")
        case .named(let name): .string(OutsideText.shown(name))
        }
        return ["name": .string(r.name), "title": .string(OutsideText.shown(r.title)), "state": r.state.map { .string($0.label) } ?? .null,
                "agent": agent, "cwd": text(r.cwd, 1024), "group": group, "stale": .bool(r.stale),
                "subagents": number(r.stale ? nil : r.agents), "shells": number(r.stale ? nil : r.shells)]
    }

    static func listJSON(_ host: String, _ s: (rows: [Remote], stale: Bool)) -> ControlJSON {
        .object(["host": .string(host), "stale": .bool(s.stale), "sessions": .array(s.rows.map { .object(item($0)) })])
    }

    static func getJSON(_ r: Remote) -> ControlJSON {
        var o = item(r)
        o["host"] = .string(r.host)
        o["alias"] = .string(OutsideText.shown(r.alias))
        o["status"] = r.state.map { .string(DCHControl.word($0)) } ?? .null
        o["activity"] = r.activity.map { .string(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: $0))) } ?? .null
        o["model"] = text(r.model)
        o["effort"] = text(r.effort)
        o["prs"] = r.meta?.hasPRs == true ? .array((r.meta?.openPRs ?? []).map { p in
            .object(["label": text(p.label), "title": .string(OutsideText.shown(p.title, max: 200)),
                     "url": p.pullURL.map { .string($0.absoluteString) } ?? .null])
        }) : .null
        o["merged"] = number(r.meta?.merged)
        return .object(o)
    }

    // MARK: sessions.wait

    static func wait(_ first: Remote, _ state: String, changed: Bool) async throws -> ControlJSON {
        let (found, cont) = AsyncStream.makeStream(of: Result<ControlJSON, ControlError>.self, bufferingPolicy: .bufferingOldest(1))
        let list = remotes()
        let judge = ControlFarWait(list, first, state, changed: changed) { cont.yield($0); cont.finish() }
        let leave = list.follow { judge.look() }
        defer { leave() }
        judge.look()
        let hold = Self.hold, late = Task { @MainActor in
            await hold()
            if !Task.isCancelled { judge.held() }
        }
        defer { late.cancel() }
        for await v in found { return try v.get() }
        throw DCHControl.cancelled
    }

    // MARK: sessions.screen

    static func screen(_ r: Remote, lines: Int) async throws -> ControlJSON {
        guard !r.name.contains(":") else { throw colon(r.name, r.host) }
        let a = await run(try dch().path, ["--host", r.host, "--read", r.name], DCHControl.screenMaxChars * 4)
        guard a.status == 0 else { throw failure(a.status, r.host, "that screen") }
        let out = a.out, name = r.name
        let json = try await Task.detached(priority: .userInitiated) {
            DCHControl.screenText(Data(clean(String(decoding: out, as: UTF8.self)).utf8), name: name, lines: lines)
        }.value.get()
        guard case .object(var o) = json else { return json }
        o["host"] = .string(r.host)
        return .object(o)
    }

    /// Text of several lines without what cannot be seen.
    nonisolated static func clean(_ s: String) -> String {
        var work = OutsideText.Work()
        return OutsideText.clean(s.replacingOccurrences(of: "\t", with: " "), newlines: true, work: &work)
    }

    // MARK: sessions.transcript

    static func transcript(_ t: XrayTarget, since: Int?, limit: Int) async throws -> ControlJSON {
        let r = await XrayPanels.shared.requests.run(for: t, cold: XrayPanels.run)(
            try ControlXray.gated(), t.chaptersArgs(dch: XrayPanels.hostVersion), t.env)
        let out = r.out
        let read = r.status == 0 ? await Task.detached(priority: .userInitiated) { entries(out, since: since, limit: limit) }.value : nil
        let json = try read?.get()
        return try DCHControl.readAnswer(r.status, json, failed: DCHControl.noChapters,
                                         unreached: ControlXray.unreached(r.status, remote: true)).get()
    }

    /// The prompts and last answers of X-ray's chapters as a transcript's entries, whole prompts at a time: the last
    /// `limit`, or the first from the prompt at `since` on. `next` is the first prompt left out, else the newest one, which
    /// so comes again with its answer as it is then. nil: not an answer.
    nonisolated static func entries(_ data: Data, since: Int?, limit: Int) -> Result<ControlJSON, ControlError>? {
        guard data.count <= XrayChapters.maxBytes, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              o["schema"] as? Int == 1, let list = o["chapters"] as? [Any] else { return nil }
        let all = list.suffix(XrayChapters.maxRows).compactMap { v -> (at: Int, entries: [ControlJSON], chars: Int)? in
            guard let c = v as? [String: Any], let offset = DchListRow.wholeNumber(c["offset"]) else { return nil }
            let at = DchListRow.wholeNumber(c["at"]).map { ControlJSON.number(Double($0)) } ?? .null
            var out: [ControlJSON] = [], chars = 0
            func add(_ kind: String, _ text: Any?) {
                guard let text = text as? String else { return }
                let t = String(clean(String(text.unicodeScalars.prefix(ControlSessionsRead.entryChars))))
                chars += t.count
                out.append(.object(["at": at, "kind": .string(kind), "text": .string(t)]))
            }
            let auto = XrayChapters.isTrue(c["auto"])
            let kind = switch c["kind"] as? String {
            case "compact": "compaction"
            case "command": "command"
            default: auto ? "notice" : "user"
            }
            add(kind, (auto ? c["summary"] : nil) ?? c["title"])
            add("assistant", c["response"])
            return (offset, out, chars)
        }
        let newest = all.last?.at ?? 0
        if let since, since > newest { return .failure(ControlError("since is past that session's newest prompt (\(newest))")) }
        let from = since.map { s in all.filter { $0.at >= s } } ?? all.reversed()
        var taken: [[ControlJSON]] = [], count = 0, chars = 0, next = newest
        for c in from {
            guard taken.isEmpty || count + c.entries.count <= limit && chars + c.chars <= DCHControl.transcriptMaxChars else {
                if since != nil { next = c.at }
                break
            }
            taken.append(c.entries)
            (count, chars) = (count + c.entries.count, chars + c.chars)
        }
        if since == nil { taken.reverse() }
        return .success(.object(["entries": .array(Array(taken.joined())), "next": .number(Double(next))]))
    }
}

/// #3287: what each list says to one sessions.wait. A Mac that did not answer says nothing of its sessions: one that has
/// answered since the wait began and stops is an error, never "ended".
@MainActor
final class ControlFarWait {
    private let list: AgentRemoteSessions, first: AgentSidebar.Remote, state: String, changed: Bool
    private let done: (Result<ControlJSON, ControlError>) -> Void
    private var answered = false

    init(_ list: AgentRemoteSessions, _ first: AgentSidebar.Remote, _ state: String, changed: Bool,
         done: @escaping (Result<ControlJSON, ControlError>) -> Void) {
        (self.list, self.first, self.state, self.changed, self.done) = (list, first, state, changed, done)
    }

    func look() {
        // A dch that cannot follow lists only when a window asks.
        if list.remoteFollows == false { return done(.failure(ControlError(ControlFar.waitNeeds))) }
        guard list.speaks else { return }
        guard list.answers(first.host) == true else {
            if answered { done(.failure(ControlFar.silent(first.host))) }
            return
        }
        answered = true
        guard let now = list.remoteSessions.first(where: { $0.host == first.host && $0.name == first.name }) else {
            return DCHControl.verdict(nil, state).map { done(.success($0)) } ?? ()
        }
        guard now.state != nil, !changed || moved(now) else { return }
        if let v = DCHControl.verdict(AgentRemoteActions.standIn(now), state) { done(.success(v)) }
    }

    /// The time to answer is over.
    func held() { if !answered { done(.failure(ControlFar.silent(first.host))) } }

    private func moved(_ now: AgentSidebar.Remote) -> Bool {
        if let was = first.state, was != now.state { return true }
        guard let was = first.activity, let at = now.activity else { return false }
        return was != at
    }
}
