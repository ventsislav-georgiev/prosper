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
    /// #2737: sessions.wait's answer for `args` (name, state, changed, timeout).
    @MainActor func wait(_ args: [String: ControlJSON]) async throws -> ControlJSON
    /// #2737: sessions.screen's answer for `args` (name, lines, timeout).
    @MainActor func screen(_ args: [String: ControlJSON]) async throws -> ControlJSON
    /// #2737: xray.search's answer for `args` (session or cwd, query, scope, timeout).
    @MainActor func search(_ args: [String: ControlJSON]) async throws -> ControlJSON
    /// #2737: xray.ref's answer for `args` (session or cwd, path, line, fast, timeout).
    @MainActor func ref(_ args: [String: ControlJSON]) async throws -> ControlJSON
    /// #3287: the answer of `command`, one of these reads, for the Mac args["host"] names. Never a session of this Mac.
    @MainActor func far(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON
    /// #3341: the change of `command` (sessions.rename, stop, restart; #3354: say) for the Mac args["host"] names. Never a session of this Mac.
    @MainActor func farChange(_ command: String, _ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange
    // #2738 (DCHControlSessions.swift): the session lifecycle and talk commands. `registry` is the calling registry
    // (Prosper's port reads its change log for a failure notice that lands after the reply).
    /// sessions.new's change for `args` (agent, name, cwd, prompt, host, images); awaited, so a port runs dch off main.
    @MainActor func new(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange
    /// sessions.stop's change for `args` (name); awaited, as new.
    @MainActor func stop(_ args: [String: ControlJSON]) async throws -> ControlChange
    /// sessions.restart's change for `args` (name).
    @MainActor func restart(_ args: [String: ControlJSON]) throws -> ControlChange
    /// sessions.history's answer.
    @MainActor func history() throws -> ControlJSON
    /// sessions.say's change for `args` (name, text), once delivered or unknown.
    @MainActor func say(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange
    /// sessions.interrupt's change for `args` (name).
    @MainActor func interrupt(_ args: [String: ControlJSON], _ registry: ControlRegistry) throws -> ControlChange
    /// sessions.prompt's answer for `args` (name).
    @MainActor func prompt(_ args: [String: ControlJSON]) throws -> ControlJSON
    // #2758 (DCHControlSessions.registerEdits): the edit commands.
    /// sessions.rename's change for `args` (name, to); awaited, so a port runs dch off main.
    @MainActor func rename(_ args: [String: ControlJSON]) async throws -> ControlChange
    /// sessions.model's (`model` true) or sessions.effort's change for `args` (name, model or effort).
    @MainActor func switchSession(_ args: [String: ControlJSON], model: Bool) throws -> ControlChange
    /// history.pin's (`pinned` true) or history.unpin's change for `args` (id).
    @MainActor func pin(_ args: [String: ControlJSON], pinned: Bool) throws -> ControlChange
}

package extension DCHControlPort {
    /// A host that keeps no list of other Macs reads none of their sessions.
    @MainActor func far(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        throw ControlError("sessions of another Mac are not read here: leave out host")
    }

    /// Nor does it change one.
    @MainActor func farChange(_ command: String, _ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange {
        throw ControlError("sessions of another Mac are not changed here: leave out host")
    }
}

package enum DCHControl {
    /// #3287: "host" of every read here.
    package static let host = ControlArg(type: "string", summary: "another Mac, exactly as remote.list names it; this Mac when absent")

    /// A read of this Mac, or with a host the port's `far` and nothing of this Mac.
    @MainActor
    private static func ask(_ port: any DCHControlPort, _ name: String, _ args: [String: ControlJSON],
                            _ here: @MainActor () async throws -> ControlJSON) async throws -> ControlJSON {
        if args["host"] != nil { return try await port.far(name, args) }
        return try await here()
    }

    /// The four X-ray reads, in registration order.
    package static let xrayReads = ["xray.chapters", "xray.tasks", "xray.memory", "xray.recap"]
    /// Every name `register` owns (EngineControlTests and the PA:Control source guard read it).
    package static let names = ["sessions.list", "sessions.get", "sessions.transcript"] + xrayReads
        + ["sessions.wait", "sessions.screen", "xray.search", "xray.ref"]   // #2737

    /// A command of a listed component run before start() or after stop().
    package static func notStarted(_ component: EngineComponent) -> ControlError { ControlError("\(component.rawValue) is not started") }

    /// DCH's commands, each once, through `port`.
    package static func register(_ r: inout ControlRegistry, port: any DCHControlPort) {
        r.register(ControlCommand(name: "sessions.list",
                                  summary: "List live agent sessions: name, title, state, agent, cwd, pane, action. With host, another Mac's: {host, stale, sessions}, each with group (\"\" is none), stale, and subagents and shells as counts, without pane and action; null is not known.",
                                  args: ["host": host], mutates: false,
                                  run: { _, _ in try port.list() },
                                  runAsync: { _, a in try await ask(port, "sessions.list", a) { try port.list() } }))
        registerXrayReads(&r, port: port)
        registerSessionsRead(&r, port: port)
        registerXray(&r, port: port)
        DCHControlSessions.register(&r, port: port)   // #2738: new, stop, restart, history, say, interrupt, prompt; #2758: the edits
    }

    /// #1860: was ControlRegistry.registerXrayReads (PA:Control/ControlXrayReads.swift).
    package static func registerXrayReads(_ r: inout ControlRegistry, port: any DCHControlPort) {
        let target: [String: ControlArg] = [
            "session": ControlArg(type: "string", summary: "a live session's dch name or title (or give cwd)"),
            "cwd": ControlArg(type: "string", summary: "a project folder of this Mac a live session works in (or give session)"),
            "timeout": ControlArg(type: "number", summary: "seconds to wait for dch, 1 to 60, default 20"),
            "host": host,
        ]
        // reply(to:) awaits runAsync; the synchronous run is never called for these (as registerXray's)
        let awaits: @MainActor @Sendable (ControlRegistry, [String: ControlJSON]) throws -> ControlJSON = { _, _ in
            throw ControlError("this command awaits dch: send it through the control channel")
        }
        func add(_ name: String, _ summary: String, _ extra: [String: ControlArg] = [:]) {
            r.register(ControlCommand(name: name, summary: summary, args: target.merging(extra) { $1 },
                                      mutates: false, run: awaits, runAsync: { _, args in try await ask(port, name, args) { try await port.xray(name, args) } }))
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
                                  summary: "One session's full row: sessions.list's fields plus status, activity, model, pty, PRs (from the transcript, prs_source \"transcript\", when dch has none on record), shells (pid, command, monitor). With host, what another Mac says of it: null is not known, shells is a count.",
                                  args: ["name": name, "host": host], mutates: false,
                                  run: { _, a in try port.get(a) },
                                  runAsync: { _, a in try await ask(port, "sessions.get", a) { try port.get(a) } }))
        r.register(ControlCommand(
            name: "sessions.transcript",
            summary: "A Claude Code session's transcript entries. With host, from another Mac's X-ray: only the first line of each prompt or command and the last answer to it (kinds user, assistant, command, notice, compaction; no tool calls, results or thinking), and the newest prompt comes again after next, with its answer as it is then.",
            args: ["name": name, "host": host,
                   "since": ControlArg(type: "number", summary: "byte offset: an earlier reply's next; the last entries when absent"),
                   "limit": ControlArg(type: "number", summary: "entries, 50 when absent (1-200)"),
                   "timeout": timeout(readTimeout)],
            mutates: false, run: awaits, runAsync: { _, a in try await ask(port, "sessions.transcript", a) { try await port.transcript(a) } }))
        // #2737: sessions.wait and sessions.screen, moved from ControlRegistry.registerSessionsRead (text unchanged).
        r.register(ControlCommand(
            name: "sessions.wait",
            summary: "Wait until a session is idle, needs you, or ended: {reached, state}, {ended} when it ended first, an error on timeout. Pass changed:true right after sessions.say, or a still-idle session answers at once. With host, an error when that Mac stops answering, never ended.",
            args: ["name": name, "host": host,
                   "state": ControlArg(type: "string", allowed: DCHControl.states, summary: "idle when absent"),
                   "changed": ControlArg(type: "boolean", summary: "true: ignore the current state, answer only after a later change"),
                   "timeout": timeout(DCHControl.waitTimeout)],
            mutates: false, run: awaits, runAsync: { _, a in try await ask(port, "sessions.wait", a) { try await port.wait(a) } }))
        r.register(ControlCommand(
            name: "sessions.screen",
            summary: "A session's visible terminal screen as text.",
            args: ["name": name, "host": host, "lines": ControlArg(type: "number", summary: "last lines, 60 when absent (1-500)"),
                   "timeout": timeout(DCHControl.readTimeout)],
            mutates: false, run: awaits, runAsync: { _, a in try await ask(port, "sessions.screen", a) { try await port.screen(a) } }))
    }

    /// #1834 (#2737): xray.search and xray.ref, were ControlRegistry.registerXray (PA:Control/ControlXray.swift).
    package static func registerXray(_ r: inout ControlRegistry, port: any DCHControlPort) {
        let target: [String: ControlArg] = [
            "session": ControlArg(type: "string", summary: "a live session's dch name or title (or give cwd)"),
            "cwd": ControlArg(type: "string", summary: "a project folder of this Mac a live session works in (or give session)"),
            "timeout": ControlArg(type: "number", summary: "seconds to wait for dch, 1 to 60, default 20"),
            "host": host,
        ]
        // reply(to:) awaits runAsync; the synchronous run is never called for these
        let awaits: @MainActor @Sendable (ControlRegistry, [String: ControlJSON]) throws -> ControlJSON = { _, _ in
            throw ControlError("this command awaits dch: send it through the control channel")
        }
        r.register(ControlCommand(
            name: "xray.search",
            summary: "Search a session's X-ray history (its project's other sessions too on dch 1.110.0+), as the X-ray drawer does.",
            args: target.merging([
                "query": ControlArg(type: "string", required: true, summary: "2 to 200 bytes, no control character"),
                "scope": ControlArg(type: "string", allowed: ["project", "session"], summary: "default project"),
            ]) { $1 },
            mutates: false, run: awaits, runAsync: { _, args in try await ask(port, "xray.search", args) { try await port.search(args) } }))
        r.register(ControlCommand(
            name: "xray.ref",
            summary: "What a session and its project said about a ref (a file path, issue, term): definitions and mentions, as the X-ray ref card shows them.",
            args: target.merging([
                "path": ControlArg(type: "string", required: true, summary: "the ref, e.g. a file path"),
                "line": ControlArg(type: "number", summary: "a line in that file, from 1"),
                "fast": ControlArg(type: "boolean", summary: "true: the quick light answer when there is one (\"light\": true)"),
            ]) { $1 },
            mutates: false, run: awaits, runAsync: { _, args in try await ask(port, "xray.ref", args) { try await port.ref(args) } }))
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
    /// #2743: `read` is the transcript read (readTranscript); the app passes its seam, so a row can stall it.
    package static func transcript(_ s: AgentSession, _ args: [String: ControlJSON], within: Within,
                                   read: @escaping TranscriptRead = DCHControl.readTranscript(path:since:limit:)) async throws -> ControlJSON {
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
            await offMain { read(path, since, limit) }
        }
    }

    /// One transcript read (readTranscript's shape): the file at `path`, from `since` or its tail, at most `limit` entries.
    package typealias TranscriptRead = @Sendable (_ path: String, _ since: UInt64?, _ limit: Int) -> Result<ControlJSON, ControlError>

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

    // MARK: sessions.wait and sessions.screen (#2737, moved from ControlSessionsRead, text unchanged)

    package static let states = ["idle", "needs-you", "ended"]
    package static let waitTimeout = 30.0
    package static let defaultLines = 60, maxLines = 500
    package static let screenMaxChars = 64 << 10

    /// sessions.wait's timeout error.
    package static func waitLate(_ state: String, _ limit: Double) -> String {
        "sessions.wait: the session was not \(state) within \(Int(limit.rounded(.up))) s (timeout); ask again"
    }

    /// Whether `state` holds for the session now (`s` nil: no longer listed): {"reached": true, "state"} or
    /// {"ended": true} (it ended before `state`); nil: keep waiting. "idle" is idle or done, "needs-you" blocked.
    package static func verdict(_ s: AgentSession?, _ state: String) -> ControlJSON? {
        guard let s else {
            return state == "ended" ? .object(["reached": .bool(true), "state": .string("ended")]) : .object(["ended": .bool(true)])
        }
        let reached = switch state {
        case "needs-you": s.state == .blocked
        case "ended": false
        default: s.state == .idle || s.state == .done
        }
        return reached ? .object(["reached": .bool(true), "state": .string(word(s.state))]) : nil
    }

    /// #2743: the name sessions.screen reads (`dch --read <name>`), both ports: XrayReader.target's rule, so an empty
    /// name or one dch would read as a flag ("-x") is refused before any dch run, as the X-ray reads refuse it.
    package static func screenName(_ s: AgentSession) throws -> String {
        guard let name = XrayReader.target(SessionRow(s)) else { throw ControlError("\(s.name) has no screen dch can read (dch reads its name as a flag)") }
        return name
    }

    /// The session's screen (`data`: dch's `--read` output; nil: it did not answer) as its last `lines` lines.
    package static func screenText(_ data: Data?, name: String, lines: Int) -> Result<ControlJSON, ControlError> {
        guard let data else { return .failure(ControlError("could not read \(name)'s screen: dch did not answer")) }
        guard !data.isEmpty else { return .failure(ControlError("\(name) has no screen mirror (dch lite or too old)")) }
        var rows = String(decoding: data.prefix(screenMaxChars * 4), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
        while let last = rows.last, last.allSatisfy({ $0 == " " || $0 == "\r" }) { rows.removeLast() }
        let shown = rows.suffix(lines)
        var text = shown.joined(separator: "\n")
        if text.count > screenMaxChars { text = String(text.suffix(screenMaxChars)) }
        return .success(.object(["name": .string(name), "lines": .number(Double(shown.count)), "text": .string(text)]))
    }

    // MARK: xray.search and xray.ref (#2737, moved from ControlXray, text unchanged)

    package static let oneTarget = "give exactly one of session or cwd"
    package static let xrayTimeout = 20.0
    /// Caps on the reply: list rows and groups (each string is already capped by its parse or below).
    package static let maxRows = 20
    package static let maxGroups = 8
    package static let snippetCap = 240

    package static func noSession(in cwd: String) -> String { "no live session works in \(cwd) (sessions.list lists them)" }
    package static func timedOut(_ cmd: String, _ s: Double) -> String {
        "\(cmd): dch did not answer within \(Int(s.rounded(.up))) s (timeout); ask again or pass a larger timeout"
    }

    /// `key`'s string, trimmed; nil when absent or empty (ControlSessions.string's rule).
    package static func string(_ args: [String: ControlJSON], _ key: String) -> String? {
        guard case .string(let s)? = args[key] else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The session an X-ray command names: by `session` (name or title) or by `cwd`, exactly one of them.
    package static func xrayTarget(_ args: [String: ControlJSON], in sessions: [AgentSession]) throws -> AgentSession {
        let name = string(args, "session"), cwd = string(args, "cwd")
        guard (name == nil) != (cwd == nil) else { throw ControlError(oneTarget) }
        return try name.map { try session($0, in: sessions) } ?? working(in: cwd ?? "", sessions)
    }

    /// A live session whose cwd is `folder` (first in the given order), else one working below it.
    /// shortcut: the first such session; with scope "project" (the default) any one answers for the whole project.
    package static func working(in folder: String, _ sessions: [AgentSession]) throws -> AgentSession {
        func std(_ p: String) -> String { p.isEmpty ? "" : (p as NSString).standardizingPath }
        let f = std(folder)
        let s = sessions.first { std($0.cwd) == f } ?? sessions.first { f != "/" && std($0.cwd).hasPrefix(f + "/") }
        guard let s, !f.isEmpty else { throw ControlError(noSession(in: folder)) }
        return s
    }

    /// XrayPanelModel.unreached without a panel: exit 4 or 7, or a remote read's -1 (timed out dialling).
    package static func unreached(_ status: Int32, remote: Bool) -> Bool { status == 4 || status == 7 || status == -1 && remote }

    /// takeSearch's reading of an answer (`json`: exit 0's, nil when it did not parse).
    package static func searchAnswer(_ status: Int32, _ json: ControlJSON?, unreached: Bool) -> Result<ControlJSON, ControlError> {
        if unreached { return .failure(ControlError("host unreachable")) }
        switch status {
        case 1: return .failure(ControlError(XraySearch.cannotSearch))
        case 6: return .failure(ControlError(XraySearch.refused))
        case DchCommand.overCap: return .failure(ControlError(XraySearch.tooLarge))
        default: return json.map { .success($0) } ?? .failure(ControlError("The search failed"))
        }
    }

    package static func searchJSON(_ s: XraySearch, scope: String) -> ControlJSON {
        func clean(_ t: String, _ max: Int) -> ControlJSON { .string(OutsideText.shown(t, max: max)) }
        func hit(_ h: XraySearch.Hit) -> ControlJSON {
            var o: [String: ControlJSON] = ["who": clean(h.who, XraySearch.wordCap),
                                            "snippet": clean(XraySearch.withoutLeadingEllipsis(h.snippet), snippetCap),
                                            "answer": .bool(h.answer)]
            if let t = h.tool { o["tool"] = clean(t, 40) }
            if let at = h.at { o["at"] = .number(at.timeIntervalSince1970) }
            return .object(o)
        }
        let groups = s.others.prefix(maxGroups).map { g -> ControlJSON in
            .object(["session": clean(g.session, 64), "hits": .array(g.hits.prefix(maxRows).map(hit)),
                     "more": .bool(g.more || g.hits.count > maxRows)])
        }
        var o: [String: ControlJSON] = [
            "scope": .string(scope), "hits": .array(s.hits.prefix(maxRows).map(hit)),
            "sessions": .array(groups), "more": .bool(s.more || s.hits.count > maxRows || s.others.count > maxGroups),
            "partial": .bool(s.partial),
        ]
        if let why = s.why { o["why"] = clean(why, XraySearch.wordCap) }
        return .object(o)
    }

    // MARK: - The engine's dch runs (#2737)

    /// One dch run of the engine port: dch at `path` with `args` in socket dir `dir`, `stdin` its whole stdin.
    /// (status, stdout); -1 never ran or timed out, DchCommand.overCap over the byte cap.
    package typealias Run = @Sendable (_ path: String, _ args: [String], _ dir: String, _ stdin: Data?) async -> (status: Int32, out: Data)

    /// The engine's run: XrayReader.run (ProsperDCH's bounded, capped cold run, as XrayPanels.runBounded runs one) on a
    /// global queue. Never a real dch under XCTest: (-1, no data); rows put a fake. #2743: cancellable (cancellableRun):
    /// the deadline's cancel SIGTERMs the dch, as XrayPanels.run's does, instead of leaving it to remoteTimeout.
    package static let coldRun: Run = { path, args, dir, stdin in
        guard NSClassFromString("XCTestCase") == nil else { return (-1, Data()) }
        return await cancellableRun(XrayChild()) { child in XrayReader.run(path, args, dir: dir, stdin: stdin, child: child) }
    }

    /// #2743: `body`'s blocking run on a global queue with `child` for its dch; cancelling the caller cancels `child`
    /// (a SIGTERM to the dch once it started, at its start when it had not). Lifted from coldRun so a row drives it
    /// with a recorder child and a fake body.
    package static func cancellableRun(_ child: XrayChild,
                                       _ body: @escaping @Sendable (XrayChild) -> (status: Int32, out: Data)) async -> (status: Int32, out: Data) {
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: body(child)) }
            }
        } onCancel: { child.cancel() }
    }

    /// The engine's dch version: DchCommand.probedVersion (cached per binary and mtime). Under XCTest nil, never a probe.
    package static let probedVersion: @Sendable (String) -> [Int]? = { path in
        NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion(path) : nil
    }

    // MARK: - The engine's deadline

    /// The engine port's deadline: `work`'s answer, or `late` once `seconds` pass first (race).
    @MainActor
    package static func deadline(_ seconds: Double, _ late: String,
                                 _ work: @escaping @MainActor @Sendable () async -> Result<ControlJSON, ControlError>) async throws -> ControlJSON {
        guard let first = await race(seconds, sleep: sleep, work) else { throw ControlError(late) }
        return try first.get()
    }

    /// The deadline's one-shot wait (no poll).
    package static let sleep: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    /// #2743: `work`'s answer, or nil once `sleep(seconds)` returns first: both deadlines (this port's and the app's
    /// ControlXray.within). Each runs in its own task and the first to answer resumes the caller; the loser is
    /// cancelled and NOT awaited, so a read stuck in one syscall (a blocked read(2), a semaphore) cannot hold the reply
    /// past its timeout. The cancelled work may run on until that call returns (its dch gets SIGTERM through
    /// XrayChild; a file read ends at its own pace). Cancelling the caller cancels both.
    @MainActor
    package static func race(_ seconds: Double, sleep: @escaping @Sendable (Double) async -> Void,
                             _ work: @escaping @MainActor @Sendable () async -> Result<ControlJSON, ControlError>) async -> Result<ControlJSON, ControlError>? {
        let first = FirstAnswer()
        let task = Task { @MainActor in first.offer(await work()) }
        let timer = Task { await sleep(seconds); first.offer(nil) }
        let r = await withTaskCancellationHandler {
            await withCheckedContinuation { first.wait($0) }
        } onCancel: { task.cancel(); timer.cancel() }
        task.cancel()
        timer.cancel()
        return r
    }
}

/// #2743: race's one answer: the first offer wins and resumes the one waiter (offered before or after it waits); every
/// later offer is dropped.
private final class FirstAnswer: @unchecked Sendable {
    typealias Answer = Result<ControlJSON, ControlError>?
    private let lock = NSLock()
    private var taken = false, ready = false
    private var answer: Answer = nil
    private var waiter: CheckedContinuation<Answer, Never>?

    func offer(_ a: Answer) {
        let w: CheckedContinuation<Answer, Never>? = lock.withLock {
            guard !taken else { return nil }
            taken = true
            if let w = waiter { waiter = nil; return w }
            (ready, answer) = (true, a)
            return nil
        }
        w?.resume(returning: a)
    }

    func wait(_ c: CheckedContinuation<Answer, Never>) {
        let (now, a): (Bool, Answer) = lock.withLock {
            if ready { return (true, answer) }
            waiter = c
            return (false, nil)
        }
        if now { c.resume(returning: a) }
    }
}

/// #2736: what an Engine's DCH commands read: the session feed the engine published (nil before start() and after
/// stop()). Under a lock, so the engine's actor sets it with no hop to main (a hop would wait on a main thread that
/// start()'s pool build can hold while a stop() runs) and a handler on main reads it without hopping to the engine.
package final class EngineControlState: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SessionFeed?
    /// #2737: the started backend's dch path (host.tools.dch), published with the feed.
    private var path = "dch"
    /// #2738: the started engine's SessionActions (its dch, socket dir and env contributors), published with the feed.
    private var acts: SessionActions?
    /// The engine's stop count at the last stop: a start() that began before it never publishes (#2710's rule).
    private var closedAt = 0

    package init() {}

    package var feed: SessionFeed? { lock.withLock { current } }

    /// #2738: what the session commands run (sessions.new, stop, say); nil before start() and after stop().
    package var actions: SessionActions? { lock.withLock { acts } }

    /// #2737: the dch the engine's X-ray and screen reads run ("dch" until a start() published one).
    package var dchPath: String { lock.withLock { path } }

    /// start(): `stops` is the engine's stop count when that start began; `dch` the started backend's path.
    /// #2738: `actions` the started engine's SessionActions.
    package func publish(_ feed: SessionFeed, stops: Int, dch: String? = nil, actions: SessionActions? = nil) {
        lock.withLock {
            guard stops >= closedAt else { return }
            current = feed
            if let dch { path = dch }
            acts = actions
        }
    }

    /// stop(): `stops` is the engine's stop count after this stop.
    package func close(stops: Int) {
        lock.withLock {
            closedAt = stops
            current = nil
            acts = nil
        }
    }
}

/// #2736 (OQ-257): the Engine-backed port a host's registry uses. Reads the feed on each call; a command before
/// start() or after stop() answers "dch is not started".
package struct EngineDCHControlPort: DCHControlPort {
    package let state: EngineControlState
    /// #2737: the engine's dch runs (xray.search, sessions.screen) and its dch version; rows put fakes.
    package let run: DCHControl.Run
    package let version: @Sendable (_ path: String) -> [Int]?
    /// #2756: the clock xray.recap's default `since` reads (24 h before it); rows fix it.
    package let now: @Sendable () -> Date
    /// #2756: an X-ray read's argv, no-answer text and parse (DCHControl.xrayForm); rows wrap the parse.
    package let form: @Sendable (_ command: String, _ t: XrayTarget, _ since: Date, _ version: [Int]?) -> DCHControl.XrayForm?
    /// #2757: xray.ref's runs (they carry refCall's env) and the GitHub lookups setting it reads (D6: the kernel's
    /// EngineSettings, the host's store); rows put fakes.
    package let refRun: DCHControl.RefRun
    package let lookups: @MainActor @Sendable () -> Bool

    package init(state: EngineControlState, run: @escaping DCHControl.Run = DCHControl.coldRun,
                 version: @escaping @Sendable (_ path: String) -> [Int]? = DCHControl.probedVersion,
                 now: @escaping @Sendable () -> Date = { Date() },
                 form: @escaping @Sendable (_ command: String, _ t: XrayTarget, _ since: Date, _ version: [Int]?) -> DCHControl.XrayForm? = { DCHControl.xrayForm($0, $1, since: $2, dch: $3) },
                 refRun: @escaping DCHControl.RefRun = DCHControl.coldRefRun,
                 lookups: @escaping @MainActor @Sendable () -> Bool = { EngineSettings.current.xrayGithubLookups }) {
        (self.state, self.run, self.version, self.now, self.form) = (state, run, version, now, form)
        (self.refRun, self.lookups) = (refRun, lookups)
    }

    /// #3298: the run of a read that names `name`: for a session of this Mac with ":" in its name the env says so (DchHere),
    /// and refRun is the run that carries an env (the same bounds and cap); every other read is `run`.
    private func reader(_ name: String, here: Bool) -> DCHControl.Run {
        guard here, DchHere.needs([name]) else { return run }
        let run = refRun
        return { path, args, dir, stdin in await run(path, args, DchHere.env(DchCommand.listEnv(dir: dir), names: [name]), stdin) }
    }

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

    /// #2756: the four X-ray reads over the port's run, answered as the app's ControlXrayReads answers them (one form,
    /// shaper and exit reading: DCHControl+XrayReads.swift). The target (a "-x" name refused before any run), `since`
    /// and `timeout` are read first; under the deadline the probed version passes recap's 1.113.0 check, then the
    /// X-ray gate (XrayTabs, the app's refusal text), and one cold dch run (D9: no warm runner) in the target's socket
    /// dir (the default one for a remote "host:name") is parsed off main.
    @MainActor package func xray(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let s = try DCHControl.xrayTarget(args, in: try sessions())
        guard let t = XrayTarget.of(key: s.key) else { throw ControlError("\(s.name) has no X-ray (dch reads its name as a flag)") }
        let recap = command == "xray.recap"
        let since = try recap ? DCHControl.sinceDate(args, now: now) : Date(timeIntervalSince1970: 0)
        let wait = try DCHControl.seconds(args, fallback: DCHControl.xrayTimeout)
        guard DCHControl.xrayReads.contains(command) else { throw ControlError("unknown X-ray read \(command)") }
        let run = reader(t.session, here: t.host == nil), probe = self.version, path = state.dchPath, shape = self.form
        let dir = t.dir ?? DchCommand.defaultSocketDir, remote = t.dir == nil
        return try await DCHControl.deadline(wait, DCHControl.timedOut(command, wait)) {
            let version = await Task.detached(priority: .userInitiated) { probe(path) }.value
            // the app's order: recap's own minimum first (ControlXrayReads.recap), then the X-ray gate (ControlXray.reader)
            if recap, !XrayRecap.supported(version) { return .failure(ControlError(DCHControl.recapNeeds)) }
            if let why = XrayTabs.gate(version.map { DchCommand.Binary(path: path, version: $0) }).refusal { return .failure(ControlError(why)) }
            // #3281: the argv is built with the version the probe gave
            guard let form = shape(command, t, since, version) else { return .failure(ControlError("unknown X-ray read \(command)")) }
            let r = await run(path, form.argv, dir, nil)
            let out = r.out, parse = form.parse
            let json = r.status == 0 ? await Task.detached(priority: .userInitiated) { parse(out) }.value : nil
            return DCHControl.readAnswer(r.status, json, failed: form.failed, unreached: DCHControl.unreached(r.status, remote: remote))
        }
    }

    /// #2737: the session found by name once, then followed by its key over the feed's landed lists (`rows`: the
    /// current list first, then each one) until `state` holds, it ends, or the timeout passes. The feed's stop ends the
    /// stream: "dch is not started".
    @MainActor package func wait(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        guard let feed = state.feed else { throw DCHControl.notStarted(.dch) }
        let first = try DCHControl.session(try Self.name(args), in: feed.sessions)
        let key = first.key
        let want = DCHControl.string(args, "state") ?? "idle"
        let changed = args["changed"] == .bool(true)
        let limit = try DCHControl.seconds(args, fallback: DCHControl.waitTimeout)
        let control = self.state
        return try await DCHControl.deadline(limit, DCHControl.waitLate(want, limit)) {
            for await _ in feed.rows {
                let me = feed.sessions.first(where: { $0.key == key })
                // changed: only the target's own (state, activity) moving counts; gone = ended.
                if changed, let me, me.state == first.state, me.activity == first.activity { continue }
                if let v = DCHControl.verdict(me, want) { return .success(v) }
            }
            return .failure(control.feed == nil ? DCHControl.notStarted(.dch) : DCHControl.cancelled)
        }
    }

    /// #2737: `dch --read <name>` in the session's socket dir over the port's run, under the deadline.
    @MainActor package func screen(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let s = try DCHControl.session(try Self.name(args), in: try sessions())
        let name = try DCHControl.screenName(s)   // #2743: a flag-like name is refused before any run
        let lines = try DCHControl.whole(args, "lines", 1...DCHControl.maxLines, fallback: DCHControl.defaultLines)
        let limit = try DCHControl.seconds(args, fallback: DCHControl.readTimeout)
        let run = reader(name, here: s.key.remoteHost == nil), path = state.dchPath, key = s.key
        return try await DCHControl.deadline(limit, DCHControl.timedOut("sessions.screen", limit)) {
            let r = await run(path, ["--read", name], key.dir, nil)
            return DCHControl.screenText(r.status == -1 || r.status == DchCommand.overCap ? nil : r.out, name: key.name, lines: lines)
        }
    }

    /// #2737: XrayReader.search's read (`--xray NAME --search - [--scope project] --json`, the text on stdin) over the
    /// port's run, answered as the app's ControlXray.search answers (searchJSON, searchAnswer). `--scope project` on dch
    /// 1.110.0+ unless scope is "session"; below 1.84.0 (or an unknown version) it is refused.
    @MainActor package func search(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let s = try DCHControl.xrayTarget(args, in: try sessions())
        guard let name = XrayReader.target(SessionRow(s)) else { throw ControlError("\(s.name) has no X-ray (dch reads its name as a flag)") }
        guard case .string(let query)? = args["query"], XrayReader.queryOK(query) else { throw ControlError(XraySearch.badQuery) }
        let wait = try DCHControl.seconds(args, fallback: DCHControl.xrayTimeout)
        let run = reader(name, here: s.key.remoteHost == nil), probe = self.version, path = state.dchPath, dir = s.key.dir
        let sessionOnly = args["scope"] == .string("session")
        return try await DCHControl.deadline(wait, DCHControl.timedOut("xray.search", wait)) {
            let version = await Task.detached(priority: .userInitiated) { probe(path) }.value
            guard let version, DchCommand.isAtLeast(version, XrayReader.searchMinimumDch) else {
                return .failure(ControlError("needs dch \(DchCommand.versionString(XrayReader.searchMinimumDch))"))
            }
            let scoped = !sessionOnly && XraySearch.scoped(version), scope = scoped ? "project" : "session"
            let a = ["--xray", name, "--search", "-"] + (scoped ? ["--scope", "project"] : []) + ["--json"]
            let r = await run(path, a, dir, Data((query + "\n").utf8))
            let out = r.out
            let json = r.status == 0 ? await Task.detached(priority: .userInitiated) {
                XraySearch.parse(out).map { DCHControl.searchJSON($0, scope: scope) }
            }.value : nil
            return DCHControl.searchAnswer(r.status, json, unreached: DCHControl.unreached(r.status, remote: false))
        }
    }

    /// #2757: the ref card's read, answered as the app's ControlXray.ref answers (refJSON, refAnswer). Before any run:
    /// the target (a "-x" name refused), the text (`path` plus a whole `line` from 1, XrayReader.refOK, no leading "-")
    /// and `timeout`. Under the deadline: the probed version passes the X-ray gate and picks stdin or argv (viaStdin),
    /// and a stdin over dch's 256 bytes is refused with no run; refCall applies the lookups setting. `fast` (D4) on a
    /// local session: the light read first (budget 250), whose exit-0 answer is the reply; otherwise the full read,
    /// once more plain on exit 1 when --no-github was added (#1623). No window ref cache (D4). Parsed off main.
    @MainActor package func ref(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let s = try DCHControl.xrayTarget(args, in: try sessions())
        guard let t = XrayTarget.of(key: s.key) else { throw ControlError("\(s.name) has no X-ray (dch reads its name as a flag)") }
        guard case .string(let path)? = args["path"] else { throw ControlError(DCHControl.badRef) }
        var line: Int?
        if case .number(let n)? = args["line"] {
            guard n.isFinite, n >= 1, n <= Double(Int32.max), n == n.rounded() else { throw ControlError(DCHControl.badLine) }
            line = Int(n)   // checked above: a whole number in Int32's range
        }
        let text = line.map { path + ":\($0)" } ?? path
        guard XrayReader.refOK(text), !text.hasPrefix("-") else { throw ControlError(DCHControl.badRef) }
        let wait = try DCHControl.seconds(args, fallback: DCHControl.xrayTimeout)
        let fast = args["fast"] == .bool(true), lookups = self.lookups()
        let run = self.refRun, probe = self.version, dch = state.dchPath, remote = t.dir == nil
        return try await DCHControl.deadline(wait, DCHControl.timedOut("xray.ref", wait)) {
            let version = await Task.detached(priority: .userInitiated) { probe(dch) }.value
            if let why = XrayTabs.gate(version.map { DchCommand.Binary(path: dch, version: $0) }).refusal { return .failure(ControlError(why)) }
            let (arg, input) = t.viaStdin(text, version: version)
            if DCHControl.refOverStdin(input) { return .failure(ControlError(XrayRefStream.Texts.tooLong)) }
            func parse(_ out: Data) async -> XrayRefStream {
                await Task.detached(priority: .userInitiated) { XrayRefStream.parse(out) }.value
            }
            if fast, !remote {   // D4: the light read first, local only (as the pin's)
                let light = t.refCall(t.lightArgs(arg, budget: DCHControl.lightBudget, dch: version), version: version, lookups: lookups)
                let l = await run(dch, light.args, light.env, input)
                if l.status == 0, !Task.isCancelled {
                    let ls = await parse(l.out)
                    return .success(DCHControl.refJSON(ls, light: true, more: true))
                }
            }
            let plain = t.refArgs(arg, dch: version)
            let (a, env, flagged) = t.refCall(plain, version: version, lookups: lookups)
            var r = await run(dch, a, env, input)
            if flagged, r.status == 1, !Task.isCancelled { r = await run(dch, plain, env, input) }   // #1623, as runRef
            var json: ControlJSON?
            if r.status == 0, !Task.isCancelled {
                let rs = await parse(r.out)
                json = DCHControl.refJSON(rs, light: false, more: false)
            }
            return DCHControl.refAnswer(r.status, json, remote: remote, unreached: DCHControl.unreached(r.status, remote: remote))
        }
    }

    /// `name`, trimmed; empty is refused (ControlSessions.required's text).
    private static func name(_ args: [String: ControlJSON]) throws -> String {
        guard case .string(let s)? = args["name"] else { throw ControlError("argument 'name' is empty") }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw ControlError("argument 'name' is empty") }
        return t
    }
}
