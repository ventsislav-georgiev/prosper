import Foundation
import ProsperDCH

/// #3284: who reads the list of the other Macs' sessions, told after each change of it.
@MainActor
protocol AgentRemoteSessionsReader: AnyObject {
    /// Once for each list, never for one that changed nothing.
    func remoteSessionsChanged(_ change: AgentRemoteList.Change)
    /// A person waits here for a session of another Mac to be listed: the calls keep their shortest spacing.
    var awaitsRemoteRow: Bool { get }
    /// #3300: `speaks` or `remoteFollows` changed; the rows may be the same.
    func remoteSessionsRunChanged()
}

extension AgentRemoteSessionsReader {
    func remoteSessionsRunChanged() {}
}

/// #3284: the list of the other Macs' sessions, their hosts and groups, and their History: one for the app (`shared`), so
/// it outlasts the window. It runs only while somebody wants it (`want`): through one follow child, or for an older dch
/// through calls that are due when a `want` comes in.
@MainActor
final class AgentRemoteSessions {
    static let shared = AgentRemoteSessions()

    // MARK: Who reads it, who wants it

    /// All who may want the list; its order is the order they are told in.
    enum Who: CaseIterable {
        case window
        /// #3300: AgentIslandController (AgentIslandFar.swift), also while no window is open.
        case island
        /// #3287: the sessions.wait commands that run now (`follow`).
        case control

        /// Each History call runs a dch on every host: only for who draws the records.
        var readsHistory: Bool { self == .window }
    }

    private struct Seat { weak var reader: (any AgentRemoteSessionsReader)? }
    private var readers: [Who: Seat] = [:]
    private var wants: Set<Who> = []
    private var followers: [UUID: @MainActor () -> Void] = [:]

    /// `reader` is told of changes from now on; it is not kept alive. While nobody wants the list, it begins from nothing:
    /// what an earlier window left can be hours old.
    func join(_ reader: any AgentRemoteSessionsReader, as who: Who) {
        if !wanted() { forget() }
        readers[who] = Seat(reader: reader)
    }

    /// It is gone for good; a later reader in its place is left alone.
    func leave(_ reader: any AgentRemoteSessionsReader, as who: Who) {
        guard readers[who]?.reader === reader else { return }
        readers[who] = nil
        unwant(who)
        if wants.isEmpty { dropCall() }
    }

    /// `who` wants the list, from now until `unwant`: what is due starts. Said again at each of its refreshes, which is what
    /// spaces the calls.
    func want(_ who: Who) {
        wants.insert(who)
        poll()
    }

    /// The last one gone stops the child, and ends the groups unless they stay.
    func unwant(_ who: Who) {
        wants.remove(who)
        if wants.isEmpty { stopFollow() }
        if wants.isEmpty, !groupsStay { dropGroups() }
    }

    /// #3287: `tell` runs after each change of the list or of who says it, from now until what this returns is called; the list
    /// is wanted that long. What was kept stays: a window that is hidden still shows it.
    func follow(_ tell: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let id = UUID()
        followers[id] = tell
        want(.control)
        return { [weak self] in
            guard let self, self.followers.removeValue(forKey: id) != nil, self.followers.isEmpty else { return }
            self.unwant(.control)
            if self.wants.isEmpty { self.dropCall() }
        }
    }

    /// The followers now (tests).
    var followCount: Int { followers.count }

    /// A reader that went away without a word wants nothing any more.
    private func wanted() -> Bool {
        for (who, seat) in readers where seat.reader == nil {
            readers[who] = nil
            unwant(who)
        }
        return !wants.isEmpty
    }

    private func tellRun() {
        for who in Who.allCases { readers[who]?.reader?.remoteSessionsRunChanged() }
        for tell in followers.values { tell() }
    }

    private func tell(_ change: AgentRemoteList.Change) {
        guard change != .none else { return }
        for who in Who.allCases { readers[who]?.reader?.remoteSessionsChanged(change) }   // read anew: one may leave meanwhile
        for tell in followers.values { tell() }
    }

    // MARK: Seams

    /// #836 (a): the remote list's call, the island's own bounded runner (DchCommand.runIsland, its 4 s bound and kill);
    /// none under XCTest, so an unstubbed test never runs dch. Never the server's list (d).
    var remoteRun: @Sendable (_ args: [String], _ env: [String: String]) -> Data? = { args, env in
        NSClassFromString("XCTestCase") == nil ? DchCommand.runIsland(args: args, env: env) : nil
    }
    /// Where that call runs: off main in the app; under XCTest inline, so a fake's answer is in at once.
    var remoteOffMain = NSClassFromString("XCTestCase") == nil
    /// Monotonic seconds for the remote call's spacing (tests set it).
    var remoteClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// #1324 (a): the remote History call (`dch --history --json --remote`), the same bounded runner, its own seam so a
    /// fake list answers only the list; none under XCTest. It rides in the list's job (one in flight with it).
    var remoteHistoryRun: @Sendable (_ args: [String], _ env: [String: String]) -> Data? = { args, env in
        NSClassFromString("XCTestCase") == nil ? DchCommand.runIsland(args: args, env: env) : nil
    }
    /// #1555: the client's version (AgentTerminal's probe, the binary runIsland runs); nil under XCTest: the per-refresh call.
    var remoteFollowVersion: @Sendable () -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion(DchCommand.dchPath) : nil
    }
    /// #1555: starts the follow child (nil: it did not start, retried after the backoff); none under XCTest.
    var remoteFollowStart: (_ args: [String], _ env: [String: String],
                            _ onData: @escaping @Sendable (Data) -> Void,
                            _ onExit: @escaping @Sendable (Int32) -> Void) -> AgentRemoteFollowHandle? = {
        // #3190: it delivers on the reader's queue, off main.
        NSClassFromString("XCTestCase") == nil
            ? AgentRemoteFollowChild.start(path: DchCommand.dchPath, args: $0, env: $1, queue: AgentRemoteFollowReader.queue,
                                           onData: $2, onExit: $3) : nil
    }
    /// #1555: the follow child's restart delay, AgentTerminal's own `after` form.
    var remoteAfter: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
    }

    // MARK: State

    /// dch's own remote probe tick (README "Following the list": every 2 s): no more often than this.
    static let remoteEvery: TimeInterval = 2
    /// #1634: the spacing grows (doubling) while the remote answers change nothing, up to this; any change, a show or a
    /// remote action starts it over at `remoteEvery`. Never past remoteHistoryEvery, so History keeps its own spacing.
    static let remoteIdleMax: TimeInterval = 10
    /// #1634: the spacing now, `remoteEvery` up to `remoteIdleMax`.
    private(set) var remoteGap: TimeInterval = remoteEvery
    /// #836: the last good `--ls-json --remote` rows; a call that failed or timed out keeps them.
    private(set) var remoteSessions: [AgentSidebar.Remote] = []
    /// #3189: the hosts and the groups they said last, for #3191 (P3).
    private(set) var remoteHosts: [AgentRemoteList.Host] = []
    /// #3190: what stays of a host between two lists; `takeRemote` and `endHold` alone change it, the rows and the hosts.
    private var remoteFlow = AgentRemoteFlow()
    /// #3190: counts the changes of `remoteSessions` other than of its times: what a refresh compares.
    private(set) var remoteContent = 0
    private(set) var listsTaken = 0   // #3384: a list that did not come is none
    /// #3364: whose groups turn on the tabs of a Mac that never set them. `forget` leaves it: a window opened again would
    /// lose the groups until its first list. `dropGroups` ends it.
    private var grouped = AgentRemoteGrouped()
    /// #3506: the groups outlast the last one who wants the list. The island says it (`followFar`): false while "Sessions of
    /// other Macs" is off. While somebody wants the list they stay either way: the next list would bring them back.
    var groupsStay = true
    /// A listed session of another Mac is in a group, or was while that Mac is listed.
    var hasGroups: Bool { !grouped.hosts.isEmpty }
    private var remoteInFlight = false
    /// Bumped when the call under way is no longer waited for: its answer is dropped.
    private var callGen = 0
    private var remoteAt: TimeInterval?
    /// Counts remote list calls started (tests).
    private(set) var remoteCalls = 0
    /// dch's own picker reads remote history every 10 s, not every 2 s: each fetch runs a dch on every host and logs
    /// there (README.md:3289-3291 at v1.74.0).
    static let remoteHistoryEvery: TimeInterval = 10
    static let remoteHistoryArgs = ["--history", "--json", "--remote"]
    /// #1324: the last good remote History records; a call that failed or timed out keeps them.
    private(set) var remoteHistory: [AgentSidebar.RemoteRecord] = []
    private var remoteHistoryAt: TimeInterval?
    /// #1555: the client dch whose follow stream replaces the per-refresh list (README "Following the list"; dch 1.62.0).
    static let remoteFollowDch = [1, 62, 0]
    static let remoteFollowArgs = ["--ls-json", "--remote", "--follow"]
    /// #3190: the client dch that also tells the hosts and their groups when asked to.
    static let remoteHostsDch = [1, 305, 0]
    static let remoteHostsArg = "--with-hosts"
    /// #3190: how long the rows of a host stay that the first list has nothing of yet: dch gives a host 2 s, waits 2 s and
    /// tries for 2 s more, so its second answer can come at about 6 s.
    static let remoteHoldFor: TimeInterval = 7
    /// #1555: nil until the probe answered, since somebody wants the list; true: the follow child lists, false: the call.
    private(set) var remoteFollows: Bool? { didSet { if remoteFollows != oldValue { tellRun() } } }
    /// #3300: the child running now, or a call since somebody wants the list, has said the rows: they are of now. False after
    /// the last `unwant` and after a child's end, until the next one has given its first list: what is kept can be hours old.
    private(set) var speaks = false { didSet { if speaks != oldValue { tellRun() } } }
    private var followProbing = false
    private var follower: AgentRemoteFollowHandle?
    private var followWaiting = false
    /// #3190: the client version probed last; the one that refused `--with-hosts`, not asked for it again; whether the child
    /// now running was asked for it; whether that child has given no list yet.
    private var followVersion: [Int]?
    private var hostsRefusedBy: [Int]?
    private var followAsksHosts = false
    private var followFirst = false
    /// Bumped by each start and by a stop, so a late line, exit, probe or restart of an earlier child is dropped.
    private var followGen = 0
    private var followRestarts = 0
    private var followStartedAt: TimeInterval = 0
    /// Counts follow children started (tests).
    private(set) var remoteFollowStarts = 0

    /// As new, but for the counters: nobody wants it, so no child runs.
    private func forget() {
        dropCall()
        (remoteSessions, remoteHosts, remoteHistory, remoteFlow) = ([], [], [], AgentRemoteFlow())
        askAgain(history: true)
        hostsRefusedBy = nil
    }

    /// #3491: nobody shows the sessions of other Macs any more: no Mac has turned the tabs on, as at the first start. A call
    /// that nobody waits for now must not bring them back.
    private func dropGroups() {
        let had = hasGroups
        grouped = AgentRemoteGrouped()
        dropCall()
        if had { tell(.content) }
    }

    private func dropCall() {
        callGen += 1
        remoteInFlight = false
    }

    // MARK: Asked

    /// The next `want` lists at once: after a remote action, a start, or while a notice waits. `history`: the records too.
    func askAgain(history: Bool = false) {
        remoteAt = nil
        if history { remoteHistoryAt = nil }
        paceAnew()
    }

    /// #1634: a showing lists at dch's own pace again.
    func paceAnew() { remoteGap = Self.remoteEvery }

    /// #836 (a): one `dch --ls-json --remote` per `want` (the window's refresh: a store publish, the age tick, a show), at
    /// most one at a time and one per `remoteEvery`. Wanted by nobody: none.
    /// #1555: a client dch >= 1.62.0 lists through one follow child instead (startFollow); then this runs only the
    /// remote History call, at its own spacing. Until the probe answers (and for an older client): the call as before.
    private func poll() {
        guard wanted() else { return }
        probeFollow()
        let following = remoteFollows == true
        if following { startFollow() }
        guard !remoteInFlight else { return }
        let t = remoteClock()
        // #1634: the list at `remoteGap`; History, due on its own spacing, no longer waits for the list's turn.
        let list = !following && (remoteAt.map { t - $0 >= remoteGap } ?? true)
        // #1324 (a): History in the same job, at dch's own History spacing.
        let history = wants.contains(where: \.readsHistory) && (remoteHistoryAt.map { t - $0 >= Self.remoteHistoryEvery } ?? true)
        guard list || history else { return }
        // #1634: a list run at once (remoteAt nil: a remote action's, the first) never doubles: what it waits for may come next.
        let counts = list && remoteAt != nil
        if list { remoteAt = t }
        if history { remoteHistoryAt = t }
        remoteInFlight = true
        if list { remoteCalls += 1 }
        let run = remoteRun, runHistory = remoteHistoryRun, env = AgentIsland.listEnv(dir: DchCommand.defaultSocketDir)
        let historyArgs = Self.remoteHistoryArgs, gen = callGen, began = followGen
        let job: @Sendable () -> (Data?, Data?) = {
            (list ? run(["--ls-json", "--remote"], env) : nil, history ? runHistory(historyArgs, env) : nil)
        }
        guard remoteOffMain else { let r = job(); return remoteListed(r.0, history: r.1, listed: counts, began: began) }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let r = job()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.callGen else { return }
                    self.remoteListed(r.0, history: r.1, listed: counts, began: began)
                }
            }
        }
    }

    /// #836 (e): the answer replaces the remote rows whole, so a host dch no longer lists drops its rows in one refresh.
    /// A host that missed one probe is still listed by dch, "stale":true, for two minutes (its cache), so one refresh
    /// is enough and a transient miss never empties the section. nil or not an array: the rows stay (a wedged dch is
    /// not "no hosts").
    /// #1324 (a): the History answer the same way: replaced whole when it is an array, kept otherwise; an offline
    /// host's records stay, "stale", for dch's two minutes, then go with the next good answer.
    /// #1634: `listed` (a list call ran on its spacing): a change starts the spacing over, none doubles it up to
    /// remoteIdleMax, except while a reader waits for a row (the person is waiting for it).
    /// #3190: once a follow child lists, a call begun before it is the older answer and says less: its rows are not taken.
    /// #3300: `began`: the `followGen` the call began in; one from before a stop says nothing of now.
    func remoteListed(_ data: Data?, history: Data? = nil, listed: Bool = false, began: Int? = nil) {
        remoteInFlight = false
        var change = AgentRemoteList.Change.none
        if remoteFollows != true, let data, let list = AgentRemoteList.parse(data) {
            change = takeRemote(list)
            if !wants.isEmpty, (began ?? followGen) == followGen { speaks = true }   // before `tell`: one change for a reader, not two
        }
        if let history, let recs = AgentSidebar.parseRemoteHistory(history), recs != remoteHistory {
            remoteHistory = recs
            change = .content
        }
        // #3190: new times do not start the spacing over
        if change == .content || readers.values.contains(where: { $0.reader?.awaitsRemoteRow == true }) { paceAnew() } else if listed {
            remoteGap = min(remoteGap * 2, Self.remoteIdleMax)
        }
        tell(change)
    }

    // MARK: The follow child

    /// #1555: once since somebody wants the list, the client's version decides follow or call (off main in the app, inline
    /// under XCTest).
    private func probeFollow() {
        guard remoteFollows == nil, !followProbing else { return }
        let probe = remoteFollowVersion, gen = followGen
        guard remoteOffMain else { return followProbed(probe(), gen: gen) }
        followProbing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let v = probe()
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.followProbed(v, gen: gen) } }
        }
    }

    /// An unknown version is not a new one: the call, as before. A stop since the probe began drops its answer.
    private func followProbed(_ v: [Int]?, gen: Int) {
        guard gen == followGen else { return }
        followProbing = false
        followVersion = v
        remoteFollows = v.map { DchCommand.isAtLeast($0, Self.remoteFollowDch) } ?? false
        if remoteFollows == true { startFollow() }
    }

    /// #1555: one follow child while wanted: none while one runs or waits out its backoff.
    private func startFollow() {
        guard remoteFollows == true, follower == nil, !followWaiting, wanted() else { return }
        followGen += 1
        let gen = followGen
        followAsksHosts = followVersion.map { DchCommand.isAtLeast($0, Self.remoteHostsDch) && $0 != hostsRefusedBy } ?? false
        followFirst = true
        followStartedAt = remoteClock()
        remoteFollowStarts += 1
        let reader = AgentRemoteFollowReader(offMain: remoteOffMain, onList: { [weak self] in self?.followTook($0, gen: gen) },
                                             onExit: { [weak self] in self?.followExited($0, gen: gen) })
        follower = remoteFollowStart(Self.remoteFollowArgs + (followAsksHosts ? [Self.remoteHostsArg] : []),
                                     AgentIsland.listEnv(dir: DchCommand.defaultSocketDir),
                                     { reader.read($0) }, { reader.exited($0) })
        if follower == nil { followExited(-1, gen: gen) }   // it did not start: retried like an exit
    }

    /// Each complete line is the whole remote list, replaced as one call's answer is; a bad line keeps the last good rows.
    /// #3190: read off main; `gen` drops the list of an earlier child, and one that comes after the last `unwant`.
    private func followTook(_ list: AgentRemoteList, gen: Int) {
        guard gen == followGen, wanted() else { return }
        let first = followFirst
        followFirst = false
        let change = takeRemote(list, first: first)
        speaks = true   // #3300: before `tell`, as above
        if first, !remoteFlow.held.isEmpty || !grouped.waits.isEmpty {
            remoteAfter(Self.remoteHoldFor) { [weak self] in self?.endHold(gen: gen) }
        }
        tell(change)
    }

    /// #3190: a list becomes the rows and hosts shown; what that asks of the readers.
    private func takeRemote(_ list: AgentRemoteList, first: Bool = false) -> AgentRemoteList.Change {
        listsTaken += 1
        let shown = AgentRemoteList(rows: remoteSessions, hosts: remoteHosts)
        let next = remoteFlow.take(list, first: first, shown: shown)
        var change = next.change(from: shown)
        let had = hasGroups
        grouped.take(next, first: first)
        if hasGroups != had { change = .content }   // #3364: the rows can be the same after `forget`
        remoteHosts = next.hosts ?? []   // #3295: always: a new `addr` alone is no change
        guard change != .none else { return change }
        remoteSessions = next.rows
        if change == .content { remoteContent += 1 }
        return change
    }

    /// #3190: a host that has not answered by now: its rows go. The wait is of one child: after a stop or a new child it
    /// does nothing.
    private func endHold(gen: Int) {
        guard gen == followGen, !remoteFlow.held.isEmpty || !grouped.waits.isEmpty else { return }
        remoteSessions = remoteFlow.release(remoteSessions)
        grouped.release(remoteSessions)
        remoteContent += 1
        tell(.content)
    }

    /// The child ended on its own: restarted after AgentTerminal's backoff (a child that lived `reconnectSettled`
    /// starts it over; past its last step every restart waits that last step). Exit 2 is dch's bad usage: this
    /// client cannot follow, so the per-refresh call takes over until the next stop. #3190: a child asked for the hosts too is
    /// first started once more without them, at once, and this version is not asked for them again.
    private func followExited(_ status: Int32, gen: Int) {
        guard gen == followGen else { return }
        follower = nil
        speaks = false   // #3300
        guard wanted() else { return }
        if status == 2, followAsksHosts {
            hostsRefusedBy = followVersion
            return startFollow()
        }
        if status == 2 { remoteFollows = false; return poll() }
        if remoteClock() - followStartedAt >= AgentTerminalController.reconnectSettled { followRestarts = 0 }
        let steps = AgentTerminalController.reconnectBackoff
        let delay = steps[min(followRestarts, steps.count - 1)]
        followRestarts += 1
        followWaiting = true
        remoteAfter(delay) { [weak self] in
            guard let self, gen == self.followGen else { return }
            self.followWaiting = false
            self.startFollow()
        }
    }

    /// #1555: the child is stopped by its recorded pid and every late answer of it dropped; the next `want` probes again (a
    /// client updated meanwhile).
    private func stopFollow() {
        followGen += 1
        follower?.stop()
        follower = nil
        followWaiting = false
        followProbing = false
        followRestarts = 0
        remoteFollows = nil
        speaks = false
    }

    // MARK: Read

    /// The list, as kept, has the row `id`.
    func remoteLists(_ id: AgentSidebar.RowID) -> Bool {
        remoteSessions.contains { .remote(host: $0.host, name: $0.name) == id }
    }

    /// #3308: `host` answers now, so a session it does not list is gone; false: it does not answer. nil: nobody says, the
    /// bare list with no row of it.
    func answers(_ host: String) -> Bool? {
        if !remoteHosts.isEmpty { return remoteHosts.contains { $0.host == host && !$0.stale } }
        let rows = remoteSessions.filter { $0.host == host }
        return rows.isEmpty ? nil : rows.contains { !$0.stale }
    }

    /// #3282: the same while somebody wants the list; what is kept after that says nothing of now.
    func listsNow(_ key: AgentSessionKey) -> Bool { !wants.isEmpty && remoteSessions.contains { AgentSidebar.key($0) == key } }

    /// #3295: `host` as the running follow child says it now; nil when it does not list it, and while no child runs or a new
    /// one has not spoken yet (nobody wants it, the wait after an exit): the entry kept from before may name an address of old.
    func remoteHostNow(_ host: String) -> AgentRemoteList.Host? {
        guard follower != nil, !followFirst else { return nil }
        return remoteHosts.first { $0.host == host }
    }
}
