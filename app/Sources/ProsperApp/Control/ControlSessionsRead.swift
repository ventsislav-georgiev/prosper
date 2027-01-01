import Combine
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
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
        let path = shim?.path ?? DchCommand.dchPath, child = XrayChild()
        let (args, env) = readCall(key, extra: extra, shimmed: shim != nil)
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
        return (JSONDepth.object(r.out) as? [String: Any])?["screen"].flatMap { $0 as? String }.map { Data($0.utf8) }
    }

    /// boundedRead's argv and env. #3298: a name with ":" stays on this Mac (DchHere).
    nonisolated static func readCall(_ key: AgentSessionKey, extra: [String], shimmed: Bool) -> (args: [String], env: [String: String]) {
        let args = shimmed ? ["read", key.name] : ["--read", key.name] + extra
        return (args, DchHere.env(AgentIsland.listEnv(dir: key.dir), dir: key.dir, args: args))
    }

    /// #2699: sessions.get's PR links from a transcript when dch has none on record (PRLinks.inTranscript: one read of
    /// the last 256 KiB per call, nothing between calls). Rows put a recorder; they save and restore it.
    static var transcriptPRs: (_ path: String) -> [URL] = { PRLinks.inTranscript(path: $0) }
    /// #2743: sessions.transcript's read (DCHControl.readTranscript, off main). Rows stall it to reach the deadline;
    /// they save and restore it.
    static var transcriptRead: DCHControl.TranscriptRead = { DCHControl.readTranscript(path: $0, since: $1, limit: $2) }

    // #2737: sessions.wait's and sessions.screen's values are DCHControl's (ProsperEngine/Control); these names read them.
    nonisolated static let states = DCHControl.states
    nonisolated static let defaultLines = DCHControl.defaultLines, maxLines = DCHControl.maxLines
    nonisolated static let screenMaxChars = DCHControl.screenMaxChars
    // #2736: the transcript read is DCHControl's (ProsperEngine/Control); these names read its values.
    nonisolated static let defaultLimit = DCHControl.defaultLimit, maxLimit = DCHControl.maxLimit
    /// Per entry and per reply: an agent reads a bounded answer whatever the transcript holds.
    nonisolated static let entryChars = 2_000, transcriptMaxChars = DCHControl.transcriptMaxChars
    /// The tail opens on this last page; a `since` read reads at most `transcriptChunk` from there.
    nonisolated static let transcriptPage: UInt64 = DCHControl.transcriptPage
    nonisolated static let transcriptChunk = DCHControl.transcriptChunk
    nonisolated static let readTimeout = DCHControl.readTimeout, waitTimeout = DCHControl.waitTimeout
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
    static func within(_ seconds: Double, _ cmd: String, late: String, settles: Bool = true,
                       _ work: @escaping @MainActor @Sendable () async -> Result<ControlJSON, ControlError>) async throws -> ControlJSON {
        do { return try await ControlXray.within(seconds, cmd, settles: settles, work) } catch let e as ControlError where e.message == ControlXray.timedOut(cmd, seconds) {
            throw ControlError(late)
        }
    }

    /// The session of this Mac that args["name"] names (#3287: ControlFar.here).
    static func named(_ args: [String: ControlJSON], in st: AgentIslandStore) throws -> AgentSession {
        let name = try ControlSessions.required(args, "name")
        return try ControlFar.here(name, in: st) { try ControlSessions.session(name, in: st) }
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
        return try row(try named(args, in: st), in: st)
    }

    // MARK: - sessions.wait

    /// Whether `state` holds for the session now (`s` nil: no longer listed): {"reached": true, "state"} or
    /// {"ended": true} (it ended before `state`); nil: keep waiting. "idle" is idle or done, "needs-you" blocked.
    /// #2737: DCHControl.verdict (shared with the engine's port).
    nonisolated static func verdict(_ s: AgentSession?, _ state: String) -> ControlJSON? { DCHControl.verdict(s, state) }

    /// The session is found by name once (an unknown or ambiguous name is refused at once), then followed by its key
    /// through the store's own publisher: the current list first, then each change, until `state` holds, it ends, or
    /// `timeout` (1-60 s, default 30) passes. `changed: true` judges only once the session's own state or activity moves. The subscription lives only as long as the call.
    static func wait(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let st = try ControlSessions.store()
        let first = try named(args, in: st)
        let key = first.key
        let state = ControlSessions.string(args, "state") ?? "idle"
        let changed = args["changed"] == .bool(true)
        let limit = try seconds(args, fallback: waitTimeout)
        let late = DCHControl.waitLate(state, limit)
        return try await within(limit, "sessions.wait", late: late, settles: false) {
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
        let st = try ControlSessions.store(), s = try named(args, in: st)
        _ = try DCHControl.screenName(s)   // #2743: a flag-like name is refused before any read (the engine's check)
        let lines = try whole(args, "lines", 1...maxLines, fallback: defaultLines)
        let limit = try seconds(args, fallback: readTimeout)
        let read = readScreen, key = s.key
        return try await within(limit, "sessions.screen", late: ControlXray.timedOut("sessions.screen", limit), settles: false) {
            screenText(await read(key), name: key.name, lines: lines)
        }
    }

    /// #2737: DCHControl.screenText (shared with the engine's port).
    nonisolated static func screenText(_ data: Data?, name: String, lines: Int) -> Result<ControlJSON, ControlError> {
        DCHControl.screenText(data, name: name, lines: lines)
    }

    // MARK: - sessions.transcript

    /// The mapped Claude Code transcript's entries: with no `since` the last `limit` of its last page, else the first
    /// `limit` from byte offset `since` (a `next` from an earlier reply). {"entries": [{at, kind, text}], "next"}.
    static func transcript(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let st = try ControlSessions.store(), s = try named(args, in: st)
        // #2736: the read is DCHControl.transcript (shared with the engine's port), under this file's deadline.
        return try await DCHControl.transcript(s, args, within: { wait, late, work in
            try await within(wait, "sessions.transcript", late: late, settles: false, work)
        }, read: transcriptRead)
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
