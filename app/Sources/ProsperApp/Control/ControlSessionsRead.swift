import Combine
import ProsperControl
import ProsperDCH
import ProsperEngine
import Foundation

/// #1840: watch a session over the control channel: sessions.get (one full row), sessions.wait (awaits the store's next
/// change until a state holds), sessions.screen and sessions.transcript (one awaited read off main each). The awaited
/// ones run under a deadline (ControlXray.within, #1834's runAsync); the loser is cancelled and a cancelled read stops.
/// Nothing runs between calls: no observer outlives a wait, no poll.
@MainActor
enum ControlSessionsRead {
    /// `dch --read <name>` in the session's own socket dir (AgentPromptIO.live's read), under the island's timeout and an
    /// output cap; a cancel SIGTERMs it (XrayPanels.run's way). nil: it timed out or never ran. Never a real dch under
    /// XCTest: rows put a fake.
    static var readScreen: @Sendable (_ key: AgentSessionKey) async -> Data? = { key in await boundedRead(key) }

    /// readScreen's read: `dch --read <name>` plus `extra` (#2671: sessions.read's `--recent N`), bounded as above.
    /// nil: it timed out, went over the cap, or never ran (always under XCTest). A dch shim's `read NAME` takes no extra
    /// words: it answers its screen.
    nonisolated static func boundedRead(_ key: AgentSessionKey, extra: [String] = [], outputLimit: Int = screenMaxChars * 4) async -> Data? {
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        // #2494: a dch shim's `read NAME` (its "screen" text); else dch's `--read`, unchanged.
        let shim = SessionBackends.shim
        let path = shim?.path ?? DchCommand.dchPath, env = AgentIsland.listEnv(dir: key.dir), child = XrayChild()
        let args = shim == nil ? ["--read", key.name] + extra : ["read", key.name]
        let r = await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async {
                    c.resume(returning: XrayPanels.runBounded(child, path, args, env,
                                                              timeout: DchCommand.islandTimeout, outputLimit: outputLimit))
                }
            }
        } onCancel: { child.cancel() }
        guard r.status != -1, r.status != XrayPanels.overCap else { return nil }
        guard shim != nil else { return r.out }
        return ((try? JSONSerialization.jsonObject(with: r.out)) as? [String: Any])?["screen"].flatMap { $0 as? String }.map { Data($0.utf8) }
    }

    /// #2699: sessions.get's PR links from a transcript when dch has none on record (PRLinks.inTranscript: one read of
    /// the last 256 KiB per call, nothing between calls). Rows put a recorder; they save and restore it.
    static var transcriptPRs: (_ path: String) -> [URL] = { PRLinks.inTranscript(path: $0) }

    nonisolated static let states = ["idle", "needs-you", "ended"]
    nonisolated static let defaultLines = 60, maxLines = 500
    nonisolated static let screenMaxChars = 64 << 10
    // #2736: the transcript read is DCHControl's (ProsperEngine/Control); these names read its values.
    nonisolated static let defaultLimit = DCHControl.defaultLimit, maxLimit = DCHControl.maxLimit
    /// Per entry and per reply: an agent reads a bounded answer whatever the transcript holds.
    nonisolated static let entryChars = 2_000, transcriptMaxChars = DCHControl.transcriptMaxChars
    /// The tail opens on this last page; a `since` read reads at most `transcriptChunk` from there.
    nonisolated static let transcriptPage: UInt64 = DCHControl.transcriptPage
    nonisolated static let transcriptChunk = DCHControl.transcriptChunk
    nonisolated static let readTimeout = DCHControl.readTimeout, waitTimeout = 30.0
    nonisolated static let cancelled = DCHControl.cancelled

    /// Work counters the rows read: store changes a wait looked at, transcript lines decoded.
    private(set) static var waitChecks = 0
    nonisolated static let decoded = DCHControl.decoded

    /// Rows: zero the counters.
    static func resetCounts() {
        waitChecks = 0
        decoded.reset()
    }

    /// A whole number in `range` from a JSON number, `fallback` when absent. Checked before Int(): finite, integral, in range.
    /// #2736: DCHControl.whole (shared with the engine's port).
    nonisolated static func whole(_ args: [String: ControlJSON], _ key: String, _ range: ClosedRange<Int>, fallback: Int) throws -> Int {
        try DCHControl.whole(args, key, range, fallback: fallback)
    }

    /// `timeout` in seconds, 1...60 (ControlXray's range and message), `fallback` when absent. #2736: DCHControl.seconds.
    static func seconds(_ args: [String: ControlJSON], fallback: Double) throws -> Double {
        try DCHControl.seconds(args, fallback: fallback)
    }

    /// ControlXray.within with this command's own timeout message (within's names dch).
    static func within(_ seconds: Double, _ cmd: String, late: String,
                       _ work: @escaping @MainActor @Sendable () async -> Result<ControlJSON, ControlError>) async throws -> ControlJSON {
        do { return try await ControlXray.within(seconds, cmd, work) } catch let e as ControlError where e.message == ControlXray.timedOut(cmd, seconds) {
            throw ControlError(late)
        }
    }

    // MARK: - sessions.get

    /// dch's state as one word: "needs-you", "working", "done", "idle".
    nonisolated static func word(_ s: AgentState) -> String { DCHControl.word(s) }

    /// sessions.list's row for `s` plus everything else the row knows: alias, status word, last output, subagents, dch
    /// version, model and effort, pty, open PRs and merged count, running shells, whether a transcript is mapped.
    /// #2736: DCHControl.getJSON (shared with the engine's port) over the store's sessions and this app's list.
    static func row(_ s: AgentSession, in st: AgentIslandStore) throws -> ControlJSON {
        DCHControl.getJSON(s, sessions: st.sessions, listed: try ControlSessions.list(), transcriptPRs: transcriptPRs)
    }

    static func get(_ args: [String: ControlJSON]) throws -> ControlJSON {
        let st = try ControlSessions.store()
        return try row(try ControlSessions.session(try ControlSessions.required(args, "name"), in: st), in: st)
    }

    // MARK: - sessions.wait

    /// Whether `state` holds for the session now (`s` nil: no longer listed): {"reached": true, "state"} or
    /// {"ended": true} (it ended before `state`); nil: keep waiting. "idle" is idle or done, "needs-you" blocked.
    nonisolated static func verdict(_ s: AgentSession?, _ state: String) -> ControlJSON? {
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

    /// The session is found by name once (an unknown or ambiguous name is refused at once), then followed by its key
    /// through the store's own publisher: the current list first, then each change, until `state` holds, it ends, or
    /// `timeout` (1-60 s, default 30) passes. `changed: true` judges only once the session's own state or activity moves. The subscription lives only as long as the call.
    static func wait(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let st = try ControlSessions.store()
        let first = try ControlSessions.session(try ControlSessions.required(args, "name"), in: st)
        let key = first.key
        let state = ControlSessions.string(args, "state") ?? "idle"
        let changed = args["changed"] == .bool(true)
        let limit = try seconds(args, fallback: waitTimeout)
        let late = "sessions.wait: the session was not \(state) within \(Int(limit.rounded(.up))) s (timeout); ask again"
        return try await within(limit, "sessions.wait", late: late) {
            let (found, cont) = AsyncStream.makeStream(of: ControlJSON.self, bufferingPolicy: .bufferingNewest(1))
            // @Published sends on willSet with the new value (as AgentWindowModel's sink): the value is used as given.
            let sub = st.$sessions.sink { list in
                MainActor.assumeIsolated {
                    waitChecks += 1
                    let me = list.first(where: { $0.key == key })
                    // changed: only the target's own (state, activity) moving counts, not another session's publish; gone = ended.
                    if changed, let me, me.state == first.state, me.activity == first.activity { return }
                    if let v = verdict(me, state) { cont.yield(v); cont.finish() }
                }
            }
            defer { sub.cancel() }
            for await v in found { return .success(v) }
            return .failure(cancelled)
        }
    }

    // MARK: - sessions.screen

    /// The session's visible screen as plain text (dch's mirror): the last `lines` non-trailing-blank lines.
    static func screen(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let st = try ControlSessions.store(), s = try ControlSessions.session(try ControlSessions.required(args, "name"), in: st)
        let lines = try whole(args, "lines", 1...maxLines, fallback: defaultLines)
        let limit = try seconds(args, fallback: readTimeout)
        let read = readScreen, key = s.key
        return try await within(limit, "sessions.screen", late: ControlXray.timedOut("sessions.screen", limit)) {
            screenText(await read(key), name: key.name, lines: lines)
        }
    }

    nonisolated static func screenText(_ data: Data?, name: String, lines: Int) -> Result<ControlJSON, ControlError> {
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

    // MARK: - sessions.transcript

    /// The mapped Claude Code transcript's entries: with no `since` the last `limit` of its last page, else the first
    /// `limit` from byte offset `since` (a `next` from an earlier reply). {"entries": [{at, kind, text}], "next"}.
    static func transcript(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let st = try ControlSessions.store(), s = try ControlSessions.session(try ControlSessions.required(args, "name"), in: st)
        // #2736: the read is DCHControl.transcript (shared with the engine's port), under this file's deadline.
        return try await DCHControl.transcript(s, args) { wait, late, work in
            try await within(wait, "sessions.transcript", late: late, work)
        }
    }

    /// `read` on a detached task; cancelling the caller cancels it. #2736: DCHControl.offMain.
    nonisolated static func offMain(_ read: @escaping @Sendable () -> Result<ControlJSON, ControlError>) async -> Result<ControlJSON, ControlError> {
        await DCHControl.offMain(read)
    }

    /// #2736: DCHControl.readTranscript (off main, bounded).
    nonisolated static func readTranscript(path: String, since: UInt64?, limit: Int) -> Result<ControlJSON, ControlError> {
        DCHControl.readTranscript(path: path, since: since, limit: limit)
    }

    /// One entry as {at, kind, text?, error?}. #2736: DCHControl.entryJSON.
    nonisolated static func entryJSON(_ e: TranscriptEntry) -> ControlJSON { DCHControl.entryJSON(e) }

    nonisolated static func describe(_ item: DecodedEntry.Item) -> (kind: String, text: String?, error: Bool)? {
        TranscriptReader.describe(item)   // #2726: moved to ProsperDCH, shared with TranscriptReader.entries
    }
}

extension ControlRegistry {
    /// #1840: wired in ControlRegistry.standard().
    static func registerSessionsRead(_ r: inout ControlRegistry) {
        let name = ControlArg(type: "string", required: true, summary: "the session's dch name or shown title")
        // reply(to:) awaits runAsync; the synchronous run is never called for these (as registerXray's)
        let awaits: @MainActor @Sendable (ControlRegistry, [String: ControlJSON]) throws -> ControlJSON = { _, _ in
            throw ControlError("this command awaits its answer: send it through the control channel")
        }
        func timeout(_ d: Double) -> ControlArg { ControlArg(type: "number", summary: "seconds, 1 to 60, default \(Int(d))") }
        r.register(ControlCommand(
            name: "sessions.wait",
            summary: "Wait until a session is idle, needs you, or ended: {reached, state}, {ended} when it ended first, an error on timeout. Pass changed:true right after sessions.say, or a still-idle session answers at once.",
            args: ["name": name,
                   "state": ControlArg(type: "string", allowed: ControlSessionsRead.states, summary: "idle when absent"),
                   "changed": ControlArg(type: "boolean", summary: "true: ignore the current state, answer only after a later change"),
                   "timeout": timeout(ControlSessionsRead.waitTimeout)],
            mutates: false, run: awaits, runAsync: { _, a in try await ControlSessionsRead.wait(a) }))
        r.register(ControlCommand(
            name: "sessions.screen",
            summary: "A session's visible terminal screen as text.",
            args: ["name": name, "lines": ControlArg(type: "number", summary: "last lines, 60 when absent (1-500)"),
                   "timeout": timeout(ControlSessionsRead.readTimeout)],
            mutates: false, run: awaits, runAsync: { _, a in try await ControlSessionsRead.screen(a) }))
    }
}
