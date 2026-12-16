// Agent Island (#474): the no-fork poll gate and the poller (#2642: moved out of AgentIslandModel.swift, no UI).
// #2694 (step 5c2): moved whole into ProsperDCH; what it read from ProsperApp is the seams below (AgentIslandPoller.liveDirs,
// listSessions, parseFollowLine, pruneFeeds), which ProsperDCHWiring.install() sets at launch.

import Foundation

// MARK: - Poll gate

/// Mtimes of one session's sidecars: output (.act), a hook's reported state
/// (.state, where "done" always wins), the alias (.alias, the title) and
/// `dch --meta`'s PRs (.meta, #506).
package struct AgentSidecarStamp: Equatable {
    package var act: TimeInterval?
    package var state: TimeInterval?
    package var alias: TimeInterval?
    package var meta: TimeInterval?
    /// #768 (QA #607 INFO-2): the master's version stamp; `dch --restart` rewrites only this.
    package var ver: TimeInterval?

    /// #2694: the memberwise init, spelled out for `package` access (the same labels and nil defaults).
    package init(act: TimeInterval? = nil, state: TimeInterval? = nil, alias: TimeInterval? = nil, meta: TimeInterval? = nil,
                 ver: TimeInterval? = nil) {
        self.act = act
        self.state = state
        self.alias = alias
        self.meta = meta
        self.ver = ver
    }
}

package typealias AgentDirSnapshot = [AgentSessionKey: AgentSidecarStamp]

/// stat-only view of the socket dirs. readdir runs only when a dir's own mtime
/// moved (create/unlink: a session, a client, a new sidecar); a sidecar's
/// futimens leaves the dir alone, so the sidecars of known sessions are stat'd
/// every tick — about 4 stats per session per second, no fork.
package final class AgentDirScanner {
    private var cache: [String: (mtime: TimeInterval, names: [String])] = [:]
    /// The readdir; tests count it.
    private let readDir: (String) -> [String]

    package init(readDir: @escaping (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }) {
        self.readDir = readDir
    }

    package func scan(_ dirs: [String]) -> AgentDirSnapshot {
        var snap: AgentDirSnapshot = [:]
        for dir in dirs {
            for name in names(dir) ?? [] {
                let base = "\(dir)/\(name).sock"
                snap[AgentSessionKey(dir: dir, name: name)] = AgentSidecarStamp(
                    act: Self.mtime(base + ".act"), state: Self.mtime(base + ".state"),
                    alias: Self.mtime(base + ".alias"), meta: Self.mtime(base + ".meta"),
                    ver: Self.mtime(base + ".ver"))
            }
        }
        cache = cache.filter { dirs.contains($0.key) }
        return snap
    }

    /// #1185: each dir's session names (its .sock files) and nothing else: one stat of the dir, a readdir only
    /// when its mtime moved; no sidecar is stat'd. A dir that does not exist is absent.
    package func socks(_ dirs: [String]) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for dir in dirs { out[dir] = names(dir).map(Set.init) }
        cache = cache.filter { dirs.contains($0.key) }
        return out
    }

    /// The dir's .sock names through the cache: one stat, a readdir only when the dir's mtime moved; nil: no dir.
    private func names(_ dir: String) -> [String]? {
        // A dir that does not exist yet (isolation never used) is no sessions.
        guard let m = Self.mtime(dir) else { cache[dir] = nil; return nil }
        if cache[dir]?.mtime != m {
            let names = readDir(dir)
            cache[dir] = (m, names.filter { $0.hasSuffix(".sock") }.map { String($0.dropLast(5)) })
        }
        return cache[dir]?.names ?? []
    }

    /// #2690: DchCommand.mtime's (ProsperDCH).
    package static func mtime(_ path: String) -> TimeInterval? { DchCommand.mtime(path) }
}

/// When to fork `dch --ls-json`. Clock is wall time, the same clock as the mtimes.
/// #768: output alone (.act) is not a change: ages come from the stat. A session
/// that was not working at the last fetch and prints again forks (it turns
/// working); a working one is re-read once its output has been quiet `trailing` s
/// (a prompt that just rendered) and at dch's idle flip. Everything else (.state,
/// .alias, .meta, a session coming or going) forks as before.
package struct AgentPollGate {
    package static let floor: TimeInterval = 2       // never more often
    package static let backstop: TimeInterval = 30   // never less often while sessions exist
    package static let hiddenBackstop: TimeInterval = 60   // display asleep or screen locked
    package static let trailing: TimeInterval = 2    // re-read after a change: a blocker can be mid-render
    /// QA #607 F1: a working session that keeps printing (a spinner, subagents under a
    /// prompt) is never quiet, and dch finds a prompt on the screen with no sidecar
    /// change, so it is re-listed at least this often while it prints, hidden or not.
    /// 6 s = dch's 5 s working window + 1: a needs-you under a busy pane shows within
    /// about 6 s, at 10 forks/min per dir instead of 30 before #768.
    package static let printingCap: TimeInterval = 6
    /// dch says "working" while now - act <= 5 s (whole seconds), so a session
    /// that stops printing turns idle at floor(act) + 6 without touching a file.
    package static let idleAfter: TimeInterval = 6

    package private(set) var lastFetch: TimeInterval?
    private var seen: AgentDirSnapshot?
    private var states: [AgentSessionKey: AgentState] = [:]
    private var trailingAt: TimeInterval?

    package init() {}

    /// The snapshot with each .act reduced to whether it exists.
    private static func shape(_ snap: AgentDirSnapshot) -> AgentDirSnapshot {
        snap.mapValues { var s = $0; s.act = s.act.map { _ in 0 }; return s }
    }

    package func shouldFetch(_ snap: AgentDirSnapshot, now: TimeInterval, hidden: Bool = false) -> Bool {
        guard let last = lastFetch, let seen else { return true }
        guard now - last >= Self.floor else { return false }
        if now - last >= (hidden ? Self.hiddenBackstop : Self.backstop) { return true }
        if trailingAt.map({ now >= $0 }) == true || Self.shape(snap) != Self.shape(seen) { return true }
        for (key, stamp) in snap {
            guard let act = stamp.act else { continue }
            if act != seen[key]?.act {
                switch states[key] {
                case .done: continue                              // done always wins: output changes nothing
                case .working:   // quiet again, or printing on past the cap
                    if now >= act + Self.trailing || now - last >= Self.printingCap { return true }
                default: return true                              // idle or blocked printing: it turns working
                }
            }
            // The idle flip; one already past at the last fetch is working for another reason.
            if states[key] == .working {
                let flip = act.rounded(.down) + Self.idleAfter
                if flip > last, now >= flip { return true }
            }
        }
        return false
    }

    package mutating func didFetch(_ snap: AgentDirSnapshot, sessions: [AgentSession], now: TimeInterval) {
        let changed = seen.map { Self.shape(snap) != Self.shape($0) } ?? true
        trailingAt = changed ? now + Self.trailing : nil
        states = Dictionary(sessions.map { ($0.key, $0.state) }, uniquingKeysWith: { a, _ in a })
        seen = snap
        lastFetch = now
    }
}

/// One tick = one stat scan and, when the gate says so, one listing. Runs on
/// the controller's poll queue only (hence unchecked Sendable).
package final class AgentIslandPoller: @unchecked Sendable {
    private let now: () -> TimeInterval
    private let dirs: () -> [String]
    /// The dirs to list and the last fetched sessions (kept for a dir whose list timed out).
    private let list: ([String], [AgentSession]) -> [AgentSession]
    private let scanner = AgentDirScanner()
    private var gate = AgentPollGate()
    private var fetched: [AgentSession] = []
    private var published: [AgentSession]?
    /// #768: display asleep or screen locked (the controller's ScreenGate): the longer backstop.
    package var hidden = false
    /// QA #606 INFO-6: the dirs the last tick read; poll queue only.
    package private(set) var listedDirs: [String] = []

    // MARK: #2163 the follow stream

    /// Starts `dch --ls-json --follow` for one dir; chunks and then the exit status arrive on `queue`, in order. nil: it
    /// did not start (retried after the backoff, the poll covers the dir). None under XCTest: tests pass a fake.
    package typealias FollowStart = (_ dir: String, _ queue: DispatchQueue, _ onData: @escaping @Sendable (Data) -> Void,
                             _ onExit: @escaping @Sendable (Int32) -> Void) -> AgentRemoteFollowHandle?
    package static let followArgs = DchCommand.followArgs   // #2690: ProsperDCH's, which DchBackend reads
    /// The restart delay after an exit: 1 s, doubling to 30 s; a child that lived `followSettled` starts it over.
    package static let followFirstDelay: TimeInterval = 1, followMaxDelay: TimeInterval = 30, followSettled: TimeInterval = 30
    /// The controller's poll queue and its publish sink (the same one a tick's list goes to); nil: poll only.
    package var stream: (queue: DispatchQueue, publish: @Sendable ([AgentSession], [String]) -> Void)?
    private let followStart: FollowStart
    /// #2494: true while the session backend answers liveness and activity from `list` only (Q5).
    private let listOnly: () -> Bool
    private var listOnlyAt: TimeInterval?
    /// Which dch binary the children run (path and mtime): a change stops them and starts them again with it.
    private let followBinary: () -> String
    private let parseLine: (_ line: Data, _ dir: String, _ previous: [AgentSession]) -> [AgentSession]?
    private struct Follow {
        var handle: AgentRemoteFollowHandle?
        var gen = 0
        var lines = AgentRemoteFollowLines()
        var binary = ""
        var startedAt: TimeInterval = 0
        var retryAt: TimeInterval = 0
        var delay = AgentIslandPoller.followFirstDelay
        /// Exit 2 (dch's bad usage: a dch without --follow): polled until the binary changes.
        var unsupported = false
    }
    private var follows: [String: Follow] = [:]
    private var followGen = 0
    /// The dirs whose live child gave a whole list: the poll skips them (a forced tick still lists them).
    private var streamed: Set<String> = []
    /// After stopFollows (island off): nothing starts again.
    private var followsStopped = false
    /// Work counters (tests and the perf rows): children started, stream lines split out, lines parsed, polls (list calls).
    package private(set) var followStarts = 0, streamLines = 0, streamParses = 0, polls = 0

    // MARK: #2694 the seams ProsperApp sets (ProsperDCHWiring.installFeed, from install() at launch)

    /// AgentIsland.liveSocketDirs (the "Show sessions" pick and isolation, ProsperApp's AgentIslandSource). The default
    /// is no dir: nothing listed, no fork.
    nonisolated(unsafe) package static var liveDirs: @Sendable () -> [String] = { [] }
    /// AgentIsland.listed (rows mapped to sessions with ProsperApp's model, transcript and count readers). The default
    /// lists nothing.
    nonisolated(unsafe) package static var listSessions: @Sendable (_ dirs: [String], _ previous: [AgentSession]) -> [AgentSession] = { _, _ in [] }
    /// AgentIsland.followed (a follow line mapped as `listSessions` maps a poll). The default is nil, a bad line: the
    /// dir keeps its rows.
    nonisolated(unsafe) package static var parseFollowLine: @Sendable (_ line: Data, _ dir: String, _ previous: [AgentSession]) -> [AgentSession]? = { _, _, _ in nil }
    /// ExtensionFeedIslandRows.shared.prune (#2659: a dir no longer read leaves the extension feeds). The default does
    /// nothing.
    nonisolated(unsafe) package static var pruneFeeds: @Sendable (_ dirs: [String]) -> Void = { _ in }

    package init(now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
         dirs: @escaping () -> [String] = { AgentIslandPoller.liveDirs() },
         list: @escaping ([String], [AgentSession]) -> [AgentSession] = { AgentIslandPoller.listSessions($0, $1) },
         followStart: @escaping FollowStart = { dir, queue, onData, onExit in
             NSClassFromString("XCTestCase") != nil ? nil
                 : AgentRemoteFollowChild.start(path: DchCommand.dchPath, args: AgentIslandPoller.followArgs,
                                                env: DchCommand.listEnv(dir: dir), queue: queue, onData: onData, onExit: onExit)
         },
         followBinary: @escaping () -> String = {
             let p = DchCommand.dchPath
             return "\(p) \(AgentDirScanner.mtime(p) ?? 0)"
         },
         parseLine: @escaping (Data, String, [AgentSession]) -> [AgentSession]? = {
             AgentIslandPoller.parseFollowLine($0, $1, $2)
         },
         listOnly: @escaping () -> Bool = { !SessionBackends.current.sideChannels }) {
        self.listOnly = listOnly
        self.now = now
        self.dirs = dirs
        self.list = list
        self.followStart = followStart
        self.followBinary = followBinary
        self.parseLine = parseLine
    }

    /// The sorted sessions when they differ from the last tick's, else nil.
    /// #2105: `force` (a user's dch action, never the timer): list now past the gate (a `.group` file is no sidecar
    /// the gate stats) and return the list even when unchanged, so a local placement it does not show is undone.
    package func tick(force: Bool = false) -> [AgentSession]? {
        let dirs = dirs()
        listedDirs = dirs
        Self.pruneFeeds(dirs)   // #2659: a dir no longer read leaves the extension feeds
        if listOnly() { return listOnlyTick(dirs, force: force) }
        listOnlyAt = nil
        let snap = scanner.scan(dirs)
        let t = now()
        let live = Set(snap.keys.map(\.dir))
        syncFollows(dirs, live: live, now: t)
        if snap.isEmpty {
            // Nothing to list: no fork, and the next session to appear fetches at once.
            fetched = []
            gate = AgentPollGate()
        } else {
            // #2163: a dir its live stream lists is not polled; a forced tick (a user's action, a spawn answer) still
            // lists it once, so a new row does not wait for the stream's 2 s tick.
            let polled = dirs.filter { live.contains($0) && (force || !streamed.contains($0)) }
            let gated = snap.filter { polled.contains($0.key.dir) }
            if !polled.isEmpty, force || gate.shouldFetch(gated, now: t, hidden: hidden) {
                polls += 1
                // The streamed dirs' rows stay; with no stream this is the whole list, as before.
                fetched = list(polled, fetched) + fetched.filter { streamed.contains($0.key.dir) && !polled.contains($0.key.dir) }
                gate.didFetch(gated, sessions: fetched, now: t)
            }
        }
        return publish(snap, force: force)
    }

    /// #2494 (Q5): a backend without dch's socket dir is listed (every dir, at most every AgentPollGate.floor s; a forced
    /// tick at once), and its rows' own `activity_epoch` stands for the `.sock.act` stat. No follow child: shortcut, a
    /// shim's list-follow is not started yet; upgrade when a shim offers it (3b).
    private func listOnlyTick(_ dirs: [String], force: Bool) -> [AgentSession]? {
        let t = now()
        for dir in follows.keys { endFollow(dir) }
        if force || listOnlyAt.map({ t - $0 >= AgentPollGate.floor }) ?? true {
            polls += 1
            fetched = list(dirs, fetched)
            listOnlyAt = t
        }
        let snap = Dictionary(fetched.map { ($0.key, AgentSidecarStamp()) }, uniquingKeysWith: { a, _ in a })
        return publish(snap, force: force)
    }

    /// The published list from `fetched`: nil when it is unchanged (unless forced).
    private func publish(_ snap: AgentDirSnapshot, force: Bool = false) -> [AgentSession]? {
        // A session whose socket is gone drops at once; ages come from the stat.
        let current = Self.sorted(fetched.compactMap { s in
            guard let stamp = snap[s.key] else { return nil }
            var s = s
            if let act = stamp.act { s.activity = act.rounded(.down) }
            return s
        })
        guard force || current != published else { return nil }
        published = current
        return current
    }

    /// #2163: one child per live listed dir while shown; a dir no longer listed, or a new dch binary, stops its child
    /// by its pid (a new binary starts again at once). Hidden (display asleep, locked): none, the poll's long backstop
    /// lists instead of dch's 2 s tick.
    private func syncFollows(_ dirs: [String], live: Set<String>, now t: TimeInterval) {
        guard let stream, !followsStopped else { return }
        let binary = followBinary()
        for (dir, f) in follows where hidden || !dirs.contains(dir) || f.binary != binary { endFollow(dir) }
        guard !hidden else { return }
        for dir in dirs where live.contains(dir) {
            var f = follows[dir] ?? Follow()
            guard f.handle == nil, !f.unsupported, t >= f.retryAt else { continue }
            followGen += 1
            let gen = followGen
            f.gen = gen
            f.lines = AgentRemoteFollowLines()
            f.binary = binary
            f.startedAt = t
            follows[dir] = f
            followStarts += 1
            let handle = followStart(dir, stream.queue, { [weak self] in self?.followData($0, dir: dir, gen: gen) },
                                     { [weak self] in self?.followExited($0, dir: dir, gen: gen) })
            guard let handle else { followExited(-1, dir: dir, gen: gen); continue }   // did not start: as an exit
            follows[dir]?.handle = handle
        }
    }

    private func endFollow(_ dir: String) {
        follows[dir]?.handle?.stop()
        follows[dir] = nil
        if streamed.remove(dir) != nil { gate = AgentPollGate() }   // the poll lists it on the next tick
    }

    /// Each whole line is the dir's whole list: only the newest good line of a chunk is parsed (a burst parses once);
    /// a cut line waits for its newline and one that never comes (the child ended) is dropped, as is a bad line.
    private func followData(_ chunk: Data, dir: String, gen: Int) {
        guard var f = follows[dir], f.gen == gen, let stream else { return }
        let lines = f.lines.append(chunk)
        follows[dir] = f
        streamLines += lines.count
        for line in lines.reversed() {
            streamParses += 1
            guard let rows = parseLine(line, dir, fetched.filter { $0.key.dir == dir }) else { continue }
            streamed.insert(dir)
            fetched = fetched.filter { $0.key.dir != dir } + rows
            // A fresh scan: a socket that came or went since the tick shows in this publish.
            if let current = publish(scanner.scan(listedDirs)) { stream.publish(current, listedDirs) }
            return
        }
    }

    /// The child ended (or never started): the poll lists the dir from the next tick, and the child starts again after
    /// the backoff.
    private func followExited(_ status: Int32, dir: String, gen: Int) {
        guard var f = follows[dir], f.gen == gen else { return }
        f.handle = nil
        f.lines = AgentRemoteFollowLines()   // a line the exit cut short is dropped, never completed by a late chunk
        if streamed.remove(dir) != nil { gate = AgentPollGate() }
        let t = now()
        if status == 2 { f.unsupported = true }
        if t - f.startedAt >= Self.followSettled { f.delay = Self.followFirstDelay }
        f.retryAt = t + f.delay
        f.delay = min(f.delay * 2, Self.followMaxDelay)
        follows[dir] = f
    }

    /// Island off or rebuilt: every child stopped by its own pid; late chunks and exits are dropped.
    package func stopFollows() {
        followsStopped = true
        for dir in Array(follows.keys) { endFollow(dir) }
    }

    /// #2694: the published order, AgentIsland.sorted's `.activity` (moved here; the island's sort forwards to it):
    /// blocked, working, done, idle; newest activity first inside a group, then name and dir.
    package static func sorted(_ sessions: [AgentSession]) -> [AgentSession] {
        sessions.sorted {
            if $0.state != $1.state { return $0.state < $1.state }
            if $0.activity != $1.activity { return $0.activity > $1.activity }
            return ($0.key.name, $0.key.dir) < ($1.key.name, $1.key.dir)
        }
    }
}
