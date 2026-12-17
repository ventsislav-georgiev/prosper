// Agent Island's session feed (#2642 slice 2b: moved out of AgentIslandController, no UI): the poller and its timer
// on the poll queue, the one main hop their lists take, the local overlays (a rename's alias, a group move) and the
// list they leave. The controller observes it (`onList`) and keeps the island's own policy (the deferred list, the
// store, the cards, the panel). #2694 (step 5c2): moved whole into ProsperDCH, with the overlays it applies
// (SessionOverlays, out of AgentIslandActions.swift); rowData stays in ProsperApp (SessionBackendApp.swift), the
// extension feeds' rows being ProsperApp's.

import Foundation
import ProsperEngineKernel

/// #2360 (stalls R1): the poll queue's lists wait here for ONE main hop. Each list is the whole list (a tick's, a
/// follow line's or a forced refresh's, all sent from the one serial poll queue), so one that arrives while another
/// waits replaces it: a backlog behind a busy main thread is one apply, one store publish and one sidebar refresh, not
/// one per list, and the newest list always lands last. A replaced list's `before` still runs, ahead of the landing.
package final class AgentIslandListHop: @unchecked Sendable {
    package typealias Before = @MainActor @Sendable () -> Void
    private let lock = NSLock()
    private var waiting: (sessions: [AgentSession], dirs: [String], before: [Before])?
    private let land: @MainActor @Sendable ([AgentSession], [String]) -> Void
    package init(_ land: @escaping @MainActor @Sendable ([AgentSession], [String]) -> Void) { self.land = land }

    /// Any thread. The first list since the last landing schedules the hop; later ones only replace what it lands.
    package func send(_ sessions: [AgentSession], _ dirs: [String], before: Before? = nil) {
        lock.lock()
        let first = waiting == nil
        waiting = (sessions, dirs, (waiting?.before ?? []) + (before.map { [$0] } ?? []))
        lock.unlock()
        guard first else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } }
    }

    @MainActor private func drain() {
        lock.lock()
        let w = waiting
        waiting = nil
        lock.unlock()
        guard let w else { return }
        for b in w.before { b() }
        land(w.sessions, w.dirs)
    }
}

/// The live session list (#2642): started and stopped by its owner (AgentIslandController.reload and teardown), on
/// main. Each list the poller (a tick, a `--ls-json --follow` line, a forced refresh) hands the hop lands here once,
/// gets the overlays, becomes `sessions` and goes to `onList`, in that order, before the next list lands.
/// #2704 (step 9b): public for a host: `current` and `rows`; everything else stays `package`.
@MainActor
public final class SessionFeed {
    /// One landed list: the sessions after the overlays and the dirs the tick read.
    package typealias Observer = @MainActor (_ sessions: [AgentSession], _ dirs: [String]) -> Void

    /// The poll queue: the poller and its timer run here only (the controller's other off-main work shares it).
    nonisolated package let queue = DispatchQueue(label: "eu.illegible.prosper.agentisland", qos: .utility)
    package private(set) var timer: DispatchSourceTimer?
    /// #2360: the one main hop the poll queue's lists take to land; internal for the rows (they send through it).
    package private(set) var hop: AgentIslandListHop?
    private var poller: AgentIslandPoller?
    /// QA #606 INFO-6: the dirs the last landed list was read from (Remote Terminal's cache follows them).
    package private(set) var listedDirs: [String] = []
    /// The last landed list, overlays applied. Empty before the first list and after stop().
    package private(set) var sessions: [AgentSession] = []
    /// Called once per landed list, on main, after `sessions` and `listedDirs` are set.
    package var onList: Observer?
    /// #2105: the moves setGroup placed, until the list after dch's answer (AgentIsland.overlayMoved).
    package var movedGroups: [AgentSessionKey: SessionOverlays.MovedGroup] = [:]
    /// QA #693 INFO-3: the aliases renames set, until the poller lists them (AgentIsland.overlaySent).
    package var sentAliases: [AgentSessionKey: SessionOverlays.SentAlias] = [:]
    /// #2704: every open `rows` stream, until it ends or stop() finishes it.
    private var rowStreams: [UUID: AsyncStream<[SessionRow]>.Continuation] = [:]

    package init() {}

    /// #2704: the last landed list as a host shows it (SessionRow: no transcript path, no session id). Empty before the
    /// first list and after stop().
    public var current: [SessionRow] { sessions.map(SessionRow.init) }

    /// #2704: `current` now, then every landed list, until stop(). A slow reader gets the newest whole list (the stream
    /// keeps one). On a feed that is not running: `current` (empty) and the end.
    public var rows: AsyncStream<[SessionRow]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [SessionRow].self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(current)
        guard timer != nil else { continuation.finish(); return stream }
        let id = UUID()
        rowStreams[id] = continuation
        continuation.onTermination = { [weak self] _ in
            let feed = self
            Task { @MainActor in feed?.rowStreams[id] = nil }
        }
        return stream
    }

    /// Builds the hop, hands the poller its stream and `hidden`, and starts its timer (the first tick at once).
    /// `onTick` gets every tick's listed dirs, a list change or not (#1185, the seed scan). A second start while
    /// running does nothing.
    package func start(_ poller: AgentIslandPoller, hidden: Bool, every: TimeInterval, onTick: @escaping @Sendable ([String]) -> Void) {
        guard timer == nil else { return }
        // #2163: dch's --ls-json --follow lines reach the same landing a tick's list does (parsed on the poll queue).
        // #2360: the stream's lines and the ticks' lists share one hop (the latest whole list lands).
        let hop = AgentIslandListHop { [weak self] sessions, dirs in self?.land(sessions, dirs: dirs) }
        self.hop = hop
        let stream: @Sendable ([AgentSession], [String]) -> Void = { sessions, dirs in hop.send(sessions, dirs) }
        let q = queue
        q.async { poller.hidden = hidden; poller.stream = (q, stream) }
        self.poller = poller
        let t = Self.makePollTimer(poller, queue: queue, every: every, onTick: onTick, onSessions: stream)
        t.resume()
        timer = t
    }

    /// Stops the timer and the follow children; a list still waiting in the hop lands on `timer == nil` and is
    /// dropped there. The list and the rename overlay go too (QA #699 INFO-3); the last dirs stay readable, as the
    /// controller's did.
    package func stop() {
        timer?.cancel(); timer = nil
        if let poller { queue.async { poller.stopFollows() } }   // #2163: each follow child by its own pid
        poller = nil
        hop = nil
        sessions = []
        sentAliases = [:]
        for c in rowStreams.values { c.finish() }   // #2704: a host's `rows` ends with the feed
        rowStreams = [:]
    }

    /// #768: the poller backs off to the hidden backstop (display asleep or locked).
    package func setHidden(_ hidden: Bool) {
        if let poller { queue.async { poller.hidden = hidden } }
    }

    /// One poller tick now, not on the next second. #2105 `force` (one per user action, never on the timer): lists past
    /// the gate and always lands; `before` runs on main just before that list (not running: at once).
    package func refresh(force: Bool = false, before: (@MainActor @Sendable () -> Void)? = nil) {
        guard let poller, let hop else { before?(); return }
        queue.async {
            guard let sessions = poller.tick(force: force) else { return }
            hop.send(sessions, poller.listedDirs, before: before)   // #2360: the ticks' hop, so the newest list lands last
        }
    }

    /// The hop's landing. The island.apply op starts here (its overlay step is the feed's), the observer runs the rest.
    package func land(_ sessions: [AgentSession], dirs: [String]) {
        guard timer != nil else { return }   // a tick that raced stop()
        let perfOp = Perf.begin("island.apply")   // #2359: measurement only
        defer { Perf.end("island.apply", perfOp) }
        let overlayOp = Perf.begin("island.apply.overlay")   // #2451: each step is its own floored op
        listedDirs = dirs
        let sessions = withMoved(withSent(sessions))
        self.sessions = sessions
        Perf.end("island.apply.overlay", overlayOp)
        onList?(sessions, dirs)
        if !rowStreams.isEmpty {   // #2704: Prosper.app reads no stream, so it builds no rows
            let rows = sessions.map(SessionRow.init)
            for c in rowStreams.values { c.yield(rows) }
        }
    }

    /// #2105: a list read before dch wrote the move keeps it shown.
    private func withMoved(_ sessions: [AgentSession]) -> [AgentSession] {
        guard !movedGroups.isEmpty else { return sessions }
        let r = SessionOverlays.overlayMoved(sessions, movedGroups)
        movedGroups = r.moved
        return r.sessions
    }

    private func withSent(_ sessions: [AgentSession]) -> [AgentSession] {
        guard !sentAliases.isEmpty else { return sessions }
        let r = SessionOverlays.overlaySent(sessions, sentAliases)
        sentAliases = r.sent
        return r.sessions
    }

    /// #478: nonisolated so the handler is too. Built in a main-actor method it was inferred @MainActor
    /// (setEventHandler is not @Sendable) and its executor check trapped on the poll queue.
    /// #1185: `onTick` gets every tick's listed dirs, a list change or not (the seed scan).
    package nonisolated static func makePollTimer(_ poller: AgentIslandPoller, queue: DispatchQueue, every: TimeInterval = 1,
                                          onTick: @escaping @Sendable ([String]) -> Void = { _ in },
                                          onSessions: @escaping @Sendable ([AgentSession], [String]) -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: every, leeway: .milliseconds(250))
        t.setEventHandler {
            let changed = poller.tick()
            onTick(poller.listedDirs)
            guard let sessions = changed else { return }
            onSessions(sessions, poller.listedDirs)   // the dirs this tick read, on the poll queue
        }
        return t
    }
}

/// #2694 (step 5c2): the feed's local overlays, moved out of AgentIslandActions.swift (AgentIsland's SentAlias,
/// MovedGroup, overlaySent, overlayMoved and placed forward here).
package enum SessionOverlays {
    /// QA #693 INFO-3: an alias a rename set (`alias`) over the one it replaced (`was`).
    package struct SentAlias: Equatable {
        package let alias: String
        package let was: String

        package init(alias: String, was: String) {
            self.alias = alias
            self.was = was
        }
    }

    /// The listing with each sent alias over the one it replaced, while a list read before dch -m
    /// still shows that one. A sent alias goes once the listing shows it (the poller caught up), shows
    /// anything else (renamed since, elsewhere), or the session left.
    /// QA #699 INFO-2, two edges left as is: renamed elsewhere back to exactly `was` before the first
    /// list, the sent alias stays until the next rename; Old->A->B with a list read between the two
    /// sidecars shows A for one list, then B.
    package static func overlaySent(_ sessions: [AgentSession], _ sent: [AgentSessionKey: SentAlias])
        -> (sessions: [AgentSession], sent: [AgentSessionKey: SentAlias]) {
        var kept: [AgentSessionKey: SentAlias] = [:]
        let out = sessions.map { s in
            guard let a = sent[s.key], s.alias == a.was, a.alias != a.was else { return s }
            kept[s.key] = a
            var s = s
            s.alias = a.alias
            return s
        }
        return (out, kept)
    }

    /// #2105: a move shown before dch's list says it: the row's `group`/`groupManual` as placed (`to`) and as the list
    /// had them when the user picked (`was`).
    package struct MovedGroup {
        package let to: (group: String?, manual: String?)
        package let was: (group: String?, manual: String?)

        package init(to: (group: String?, manual: String?), was: (group: String?, manual: String?)) {
            self.to = to
            self.was = was
        }
    }

    /// #2105: the listing with each local move over a row that still lists exactly `was` (a list read before dch wrote);
    /// a row listing anything else (the move, or another place) is the list's: that move goes, as does a row that left.
    package static func overlayMoved(_ sessions: [AgentSession], _ moved: [AgentSessionKey: MovedGroup])
        -> (sessions: [AgentSession], moved: [AgentSessionKey: MovedGroup]) {
        var kept: [AgentSessionKey: MovedGroup] = [:]
        let out = sessions.map { s in
            guard let m = moved[s.key], s.group == m.was.group, s.groupManual == m.was.manual else { return s }
            kept[s.key] = m
            return placed(s, m.to)
        }
        return (out, kept)
    }

    package static func placed(_ s: AgentSession, _ at: (group: String?, manual: String?)) -> AgentSession {
        var s = s
        s.group = at.group
        s.groupManual = at.manual
        return s
    }
}
