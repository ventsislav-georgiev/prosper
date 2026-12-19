import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngineKernel

// #2736 (docs/prosper-as-library.md section 3 step 13, the ctl plan's phase 2): DCH's ctl commands are defined here,
// once, and served by two ports. Prosper's `standard()` registers them with AppDCHControlPort (PA:Control/), which
// wraps the app's code paths one for one, so Prosper's replies do not change; a host registers them through
// `Engine.registerControlCommands(into:)`, whose port reads the engine's started DCH (OQ-257: a host never
// re-implements Prosper's commands). Phase 2 moves the reads: sessions.list, sessions.get, sessions.transcript and the
// four X-ray reads. Everything here is `package` until phase 6 (#2740) opens it.

/// What DCH's ctl handlers read, filled by the engine (`EngineDCHControlPort`) or by the app (`AppDCHControlPort`).
package protocol DCHControlPort: Sendable {
    /// sessions.list's answer.
    @MainActor func list() throws -> ControlJSON
    /// sessions.get's answer for `args` (name).
    @MainActor func get(_ args: [String: ControlJSON]) throws -> ControlJSON
    /// sessions.transcript's answer for `args` (name, since, limit, timeout).
    @MainActor func transcript(_ args: [String: ControlJSON]) async throws -> ControlJSON
    /// One X-ray read (`command`: one of DCHControl.xrayReads) for `args` (session or cwd, timeout, since).
    @MainActor func xray(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON
}

package enum DCHControl {
    /// The four X-ray reads, in registration order.
    package static let xrayReads = ["xray.chapters", "xray.tasks", "xray.memory", "xray.recap"]
    /// Every name `register` owns (EngineControlTests and the PA:Control source guard read it).
    package static let names = ["sessions.list", "sessions.get", "sessions.transcript"] + xrayReads

    /// A command of a listed component run before start() or after stop().
    package static func notStarted(_ component: EngineComponent) -> ControlError { ControlError("\(component.rawValue) is not started") }

    /// DCH's commands, each once, through `port`.
    package static func register(_ r: inout ControlRegistry, port: any DCHControlPort) {
        r.register(ControlCommand(name: "sessions.list",
                                  summary: "List live agent sessions: name, title, state, agent, cwd, pane, action.",
                                  args: [:], mutates: false) { _, _ in try port.list() })
        registerXrayReads(&r, port: port)
        registerSessionsRead(&r, port: port)
    }

    /// #1860: was ControlRegistry.registerXrayReads (PA:Control/ControlXrayReads.swift).
    package static func registerXrayReads(_ r: inout ControlRegistry, port: any DCHControlPort) {
        let target: [String: ControlArg] = [
            "session": ControlArg(type: "string", summary: "a live session's dch name or title (or give cwd)"),
            "cwd": ControlArg(type: "string", summary: "a project folder a live session works in (or give session)"),
            "timeout": ControlArg(type: "number", summary: "seconds to wait for dch, 1 to 60, default 20"),
        ]
        // reply(to:) awaits runAsync; the synchronous run is never called for these (as registerXray's)
        let awaits: @MainActor @Sendable (ControlRegistry, [String: ControlJSON]) throws -> ControlJSON = { _, _ in
            throw ControlError("this command awaits dch: send it through the control channel")
        }
        func add(_ name: String, _ summary: String, _ extra: [String: ControlArg] = [:]) {
            r.register(ControlCommand(name: name, summary: summary, args: target.merging(extra) { $1 },
                                      mutates: false, run: awaits, runAsync: { _, args in try await port.xray(name, args) }))
        }
        add("xray.chapters", "A session's X-ray chapters (its prompts, newest 20: title, response snippet, tools), as the drawer's Prompts tab.")
        add("xray.tasks", "A session's X-ray task list (in progress, pending, done: first 20), as the drawer's Tasks tab.")
        add("xray.memory", "A session's memories and instruction files (first 20; a body is a snippet), as the drawer's Memory tab.")
        add("xray.recap", "What began in a session since a time (its new prompts and ticket/PR refs), as the 'since you were last here' strip. dch 1.113.0+.",
            ["since": ControlArg(type: "number", summary: "epoch seconds, 0 to 10000000000; default 24 hours ago")])
    }

    /// #1840: sessions.get and sessions.transcript, were in ControlRegistry.registerSessionsRead
    /// (PA:Control/ControlSessionsRead.swift; sessions.wait and sessions.screen stay there until phase 3).
    package static func registerSessionsRead(_ r: inout ControlRegistry, port: any DCHControlPort) {
        let name = ControlArg(type: "string", required: true, summary: "the session's dch name or shown title")
        // reply(to:) awaits runAsync; the synchronous run is never called for these (as registerXray's)
        let awaits: @MainActor @Sendable (ControlRegistry, [String: ControlJSON]) throws -> ControlJSON = { _, _ in
            throw ControlError("this command awaits its answer: send it through the control channel")
        }
        func timeout(_ d: Double) -> ControlArg { ControlArg(type: "number", summary: "seconds, 1 to 60, default \(Int(d))") }
        r.register(ControlCommand(name: "sessions.get",
                                  summary: "One session's full row: sessions.list's fields plus status, activity, model, pty, PRs (from the transcript, prs_source \"transcript\", when dch has none on record), shells (pid, command, monitor).",
                                  args: ["name": name], mutates: false) { _, a in try port.get(a) })
        r.register(ControlCommand(
            name: "sessions.transcript",
            summary: "A Claude Code session's transcript entries.",
            args: ["name": name,
                   "since": ControlArg(type: "number", summary: "byte offset: an earlier reply's next; the last entries when absent"),
                   "limit": ControlArg(type: "number", summary: "entries, 50 when absent (1-200)"),
                   "timeout": timeout(readTimeout)],
            mutates: false, run: awaits, runAsync: { _, a in try await port.transcript(a) }))
    }

    // MARK: - Shared by both ports (moved from PA:Control, text unchanged)

    /// #1809 (was ControlSessions.session): a live local session by its dch name (exact), else by its shown title (case
    /// folded). Two matches: ambiguous.
    package static func session(_ name: String, in sessions: [AgentSession]) throws -> AgentSession {
        var hits = sessions.filter { $0.name == name }
        if hits.isEmpty { hits = sessions.filter { $0.title.lowercased() == name.lowercased() } }
        guard hits.count < 2 else { throw ControlError("\(hits.count) sessions are named \(name): rename one first") }
        guard let s = hits.first else { throw ControlError("no live session named \(name) (sessions.list lists them)") }
        return s
    }

    /// #1809 (was ControlSessions.list's body): {"sessions": [{name, title, state, agent, cwd, pane, action}]} in the
    /// given order; `pane` the 0-based pane index that shows the session (the app's window; nil: none), `action` the
    /// store's running action (nil: none). `agent` dch's --ls-json `agent` (#1996): "claude", "codex", or null when
    /// neither runs; from an older dch that sends none, "claude" when dch maps a Claude Code session, else dch's harness
    /// title, else null.
    package static func listJSON(_ sessions: [AgentSession], pane paneOf: (AgentSession) -> Int?,
                                 action actionOf: (AgentSession) -> String?) -> ControlJSON {
        .object(["sessions": .array(sessions.map { s -> ControlJSON in
            let pane = paneOf(s)
            let agent: String? = if let a = s.agent { a.isEmpty ? nil : a }
                else { s.claudeSessionID?.isEmpty == false ? "claude" : (s.harness.isEmpty ? nil : s.harness) }
            return .object([
                "name": .string(s.name), "title": .string(s.title), "state": .string(s.state.label),
                "agent": agent.map { .string($0) } ?? .null, "cwd": s.cwd.isEmpty ? .null : .string(s.cwd),
                "pane": pane.map { .number(Double($0 + 1)) } ?? .null,
                "action": actionOf(s).map { .string($0) } ?? .null,
            ])
        })])
    }

    /// dch's state as one word: "needs-you", "working", "done", "idle".
    package static func word(_ s: AgentState) -> String {
        switch s {
        case .blocked: "needs-you"
        case .working: "working"
        case .done: "done"
        case .idle: "idle"
        }
    }

    /// #1840 (was ControlSessionsRead.row's body): sessions.list's row for `s` (`listed`: sessions.list's answer over
    /// `sessions`) plus everything else the row knows: alias, status word, last output, subagents, dch version, model
    /// and effort, pty, open PRs and merged count, running shells, whether a transcript is mapped.
    package static func getJSON(_ s: AgentSession, sessions: [AgentSession], listed: ControlJSON,
                                transcriptPRs: (_ path: String) -> [URL]) -> ControlJSON {
        var o: [String: ControlJSON] = [:]
        if case .object(let l) = listed, case .array(let rows)? = l["sessions"],
           let i = sessions.firstIndex(where: { $0.key == s.key }), i < rows.count, case .object(let r) = rows[i] { o = r }
        let iso = ISO8601DateFormatter()
        o["name"] = .string(s.name)
        o["title"] = .string(s.title)
        o["alias"] = .string(s.alias)
        o["status"] = .string(word(s.state))
        o["activity"] = s.activity > 0 ? .string(iso.string(from: Date(timeIntervalSince1970: s.activity))) : .null
        o["subagents"] = .number(Double(s.agents))
        o["dch_version"] = s.version.isEmpty ? .null : .string(s.version)
        o["model"] = s.model.map { .string($0) } ?? .null
        o["effort"] = s.effort.map { .string($0) } ?? .null
        o["pty"] = s.pty.map { .object(["cols": .number(Double($0.cols)), "rows": .number(Double($0.rows)),
                                        "clients": .number(Double($0.clients))]) } ?? .null
        // #2699: dch sent no `prs` object (hasPRs false: it does not know): the links in the transcript's last 256 KiB,
        // marked prs_source "transcript". A known list, an empty one included, is dch's answer and stays as is.
        var open = s.meta?.openPRs ?? []
        if s.meta?.hasPRs != true, let path = s.transcriptPath, !path.isEmpty {
            let found = transcriptPRs(path)
            if !found.isEmpty {
                open = found.map(PRLinks.pr)
                o["prs_source"] = .string("transcript")
            }
        }
        o["prs"] = .array(open.map { p in
            .object(["label": p.label.map { .string($0) } ?? .null, "title": .string(String(p.title.prefix(200))),
                     "url": p.pullURL.map { .string($0.absoluteString) } ?? .null])
        })
        o["merged"] = s.meta?.merged.map { .number(Double($0)) } ?? .null
        o["shells"] = .array(s.shells.map { .object(["pid": .number(Double($0.pid)), "command": .string($0.command), "monitor": .bool($0.monitor)]) })
        o["transcript"] = .bool(s.transcriptPath?.isEmpty == false)
        return .object(o)
    }

    // MARK: sessions.transcript (moved from ControlSessionsRead)

    package static let defaultLimit = 50, maxLimit = 200
    /// Per reply: an agent reads a bounded answer whatever the transcript holds.
    package static let transcriptMaxChars = 200_000
    /// The tail opens on this last page; a `since` read reads at most `transcriptChunk` from there.
    package static let transcriptPage: UInt64 = 256 << 10
    package static let transcriptChunk = 2 << 20
    package static let readTimeout = 10.0
    package static let maxTimeout = 60.0
    package static let badTimeout = "timeout must be from 1 to 60 seconds"
    package static let cancelled = ControlError("the read was cancelled")
    /// Transcript lines decoded (a work counter the rows read).
    package static let decoded = Count()

    package final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        package func add(_ k: Int = 1) { lock.withLock { n += k } }
        package var value: Int { lock.withLock { n } }
        package func reset() { lock.withLock { n = 0 } }
    }

    /// A whole number in `range` from a JSON number, `fallback` when absent. Checked before Int(): finite, integral, in range.
    package static func whole(_ args: [String: ControlJSON], _ key: String, _ range: ClosedRange<Int>, fallback: Int) throws -> Int {
        guard case .number(let n)? = args[key] else { return fallback }
        guard n.isFinite, n.rounded() == n, n >= Double(range.lowerBound), n <= Double(range.upperBound) else {
            throw ControlError("argument '\(key)' must be a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return Int(n)
    }

    /// `timeout` in seconds, 1...60 (ControlXray's range and message), `fallback` when absent.
    package static func seconds(_ args: [String: ControlJSON], fallback: Double) throws -> Double {
        guard case .number(let t)? = args["timeout"] else { return fallback }
        guard t.isFinite, t >= 1, t <= maxTimeout else { throw ControlError(badTimeout) }
        return t
    }

    /// A deadline: `work` under `seconds`, `late`'s error when it runs out first.
    package typealias Within = @MainActor (_ seconds: Double, _ late: String,
                                           _ work: @escaping @MainActor @Sendable () async -> Result<ControlJSON, ControlError>) async throws -> ControlJSON

    /// The mapped Claude Code transcript's entries: with no `since` the last `limit` of its last page, else the first
    /// `limit` from byte offset `since` (a `next` from an earlier reply). {"entries": [{at, kind, text}], "next"}.
    @MainActor
    package static func transcript(_ s: AgentSession, _ args: [String: ControlJSON], within: Within) async throws -> ControlJSON {
        let limit = try whole(args, "limit", 1...maxLimit, fallback: defaultLimit)
        // 2^53: the largest offset a JSON number holds exactly.
        let since = args["since"] == nil ? nil : UInt64(try whole(args, "since", 0...(1 << 53), fallback: 0))
        let wait = try seconds(args, fallback: readTimeout)
        guard let path = s.transcriptPath, !path.isEmpty else {
            // #2001: dch's `agent` says Codex (an older dch that sends none keeps the text below).
            if s.agent == "codex" { throw ControlError("\(s.title) is a Codex session: it has no Claude transcript; use xray.chapters") }
            throw ControlError("\(s.title) has no transcript Prosper can read (not a Claude Code session dch mapped)")
        }
        return try await within(wait, "sessions.transcript: the transcript was not read within \(Int(wait.rounded(.up))) s (timeout)") {
            await offMain { readTranscript(path: path, since: since, limit: limit) }
        }
    }

    /// `read` on a detached task; cancelling the caller cancels it (a group's cancelAll never reaches a detached task).
    package static func offMain(_ read: @escaping @Sendable () -> Result<ControlJSON, ControlError>) async -> Result<ControlJSON, ControlError> {
        let t = Task.detached(priority: .userInitiated) { read() }
        return await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
    }

    /// Off main. Bounded: the tail reads one page (plus at most one whole last line), a `since` read one chunk. A
    /// cancelled task reads nothing and stops decoding at the next line. #2727: the tail is TranscriptReader's (one
    /// tail loop, shared with the engine's `entries(session:tail:)`); a `since` read is this file's.
    package static func readTranscript(path: String, since: UInt64?, limit: Int) -> Result<ControlJSON, ControlError> {
        guard !Task.isCancelled else { return .failure(cancelled) }
        let missing = ControlError("the transcript cannot be read")
        guard let since else {
            switch TranscriptReader.readPage(path: path, tail: limit, isCancelled: { Task.isCancelled }, onDecode: { decoded.add() }) {
            case .missing: return .failure(missing)
            case .cancelled: return .failure(cancelled)
            case .page(let entries, let next):
                return .success(.object(["entries": .array(entries.map(entryJSON)), "next": .number(Double(next))]))
            }
        }
        var tail = TranscriptTail(path: path, pageBytes: transcriptPage)
        tail.chunkBytes = transcriptChunk
        tail.maxLine = transcriptChunk
        var sb = stat()
        guard stat(path, &sb) == 0 else { return .failure(missing) }
        let size = UInt64(max(0, sb.st_size))
        guard since <= size else { return .failure(ControlError("since is past the transcript's end (\(size) bytes)")) }
        var b = LineBuffer(at: since, maxLine: transcriptChunk)
        guard let d = tail.read(since..<min(size, since + UInt64(transcriptChunk))) else { return .failure(missing) }
        let lines = b.feed(d, at: since)
        // shortcut: a line longer than one chunk is stepped over by bytes; its rest decodes as one unreadable entry.
        var end = lines.isEmpty && d.count == transcriptChunk ? since + UInt64(d.count) : since
        var picked: [[ControlJSON]] = []
        var count = 0, chars = 0
        for l in lines {
            guard count < limit, chars < transcriptMaxChars else { break }
            guard !Task.isCancelled else { return .failure(cancelled) }
            decoded.add()
            let e = TranscriptReader.entries(l).map(entryJSON)   // #2727: the engine's line decoder, one for tail and since
            picked.append(e)
            count += e.count
            for case .object(let o) in e { if case .string(let t)? = o["text"] { chars += t.count } }
            end = l.range.upperBound + 1
        }
        return .success(.object(["entries": .array(Array(picked.joined())), "next": .number(Double(end))]))
    }

    /// One entry as {at, kind, text?, error?}.
    package static func entryJSON(_ e: TranscriptEntry) -> ControlJSON {
        var o: [String: ControlJSON] = ["at": .number(Double(e.at)), "kind": .string(e.kind)]
        if let text = e.text { o["text"] = .string(text) }
        if e.error { o["error"] = .bool(true) }
        return .object(o)
    }

    // MARK: - The engine's deadline

    /// The engine port's deadline: `work`'s answer, or `late` once `seconds` pass first. Both are children of one
    /// group; the loser is cancelled there (the transcript read is a detached task that offMain cancels).
    @MainActor
    package static func deadline(_ seconds: Double, _ late: String,
                                 _ work: @escaping @MainActor @Sendable () async -> Result<ControlJSON, ControlError>) async throws -> ControlJSON {
        let first = await withTaskGroup(of: Result<ControlJSON, ControlError>?.self) { g in
            g.addTask { await work() }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
            let r = await g.next() ?? nil
            g.cancelAll()
            return r
        }
        guard let first else { throw ControlError(late) }
        return try first.get()
    }
}

/// #2736: what an Engine's DCH commands read: the session feed the engine published (nil before start() and after
/// stop()). Under a lock, so the engine's actor sets it with no hop to main (a hop would wait on a main thread that
/// start()'s pool build can hold while a stop() runs) and a handler on main reads it without hopping to the engine.
package final class EngineControlState: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SessionFeed?
    /// The engine's stop count at the last stop: a start() that began before it never publishes (#2710's rule).
    private var closedAt = 0

    package init() {}

    package var feed: SessionFeed? { lock.withLock { current } }

    /// start(): `stops` is the engine's stop count when that start began.
    package func publish(_ feed: SessionFeed, stops: Int) {
        lock.withLock {
            guard stops >= closedAt else { return }
            current = feed
        }
    }

    /// stop(): `stops` is the engine's stop count after this stop.
    package func close(stops: Int) {
        lock.withLock {
            closedAt = stops
            current = nil
        }
    }
}

/// #2736 (OQ-257): the Engine-backed port a host's registry uses. Reads the feed on each call; a command before
/// start() or after stop() answers "dch is not started".
package struct EngineDCHControlPort: DCHControlPort {
    package let state: EngineControlState

    package init(state: EngineControlState) { self.state = state }

    @MainActor private func sessions() throws -> [AgentSession] {
        guard let feed = state.feed else { throw DCHControl.notStarted(.dch) }
        return feed.sessions
    }

    /// A host has no Agent Sessions window and no island actions: `pane` and `action` are null.
    @MainActor package func list() throws -> ControlJSON {
        DCHControl.listJSON(try sessions(), pane: { _ in nil }, action: { _ in nil })
    }

    @MainActor package func get(_ args: [String: ControlJSON]) throws -> ControlJSON {
        let all = try sessions()
        let s = try DCHControl.session(try Self.name(args), in: all)
        return DCHControl.getJSON(s, sessions: all, listed: try list(), transcriptPRs: { PRLinks.inTranscript(path: $0) })
    }

    @MainActor package func transcript(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let s = try DCHControl.session(try Self.name(args), in: try sessions())
        return try await DCHControl.transcript(s, args, within: DCHControl.deadline)
    }

    /// The X-ray parsers (chapters, memory, recap) and the target resolver are still Prosper's (PA:AgentWindow); until
    /// they move to ProsperDCH an engine refuses these reads by name once DCH is started.
    @MainActor package func xray(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        _ = try sessions()
        throw ControlError("\(command) is not in the engine yet: its reader is still Prosper's")
    }

    /// `name`, trimmed; empty is refused (ControlSessions.required's text).
    private static func name(_ args: [String: ControlJSON]) throws -> String {
        guard case .string(let s)? = args["name"] else { throw ControlError("argument 'name' is empty") }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw ControlError("argument 'name' is empty") }
        return t
    }
}
