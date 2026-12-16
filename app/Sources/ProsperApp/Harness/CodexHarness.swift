import Foundation
import ProsperEngineKernel
import os.log

/// `CodingHarness` backed by the OpenAI Codex `app-server` (JSON-RPC 2.0 over stdio).
///
/// Chosen as the first backend for: a single notarizable Rust binary (no runtime to
/// bundle), a native macOS Seatbelt sandbox for agent shell commands, and live
/// approval round-trips. It is pointed at Prosper's in-process `ProsperLLMServer`
/// (`wire_api = "responses"`) so all inference stays on the local MLX model.
///
/// **Protocol pinning:** the JSON-RPC method/field names live in `Wire` below and are
/// pinned to a specific Codex version. On a Codex bump, regenerate from
/// `codex app-server generate-json-schema` and diff against `Wire`. Unknown
/// notifications are ignored (forward-compatible), so a mismatch degrades to "missing
/// events", never a crash.
actor CodexHarness: CodingHarness {
    private let log = EngineHost.current.log.logger(category: "CodexHarness")

    /// Path to the `codex` executable. Bundled at `Contents/Helpers/codex` in release;
    /// falls back to a `PATH` lookup for development.
    private let executableURL: URL
    /// App-private `CODEX_HOME` — never touches the user's `~/.codex`.
    private let codexHome: URL
    /// The local OpenAI-compatible endpoint Codex calls for inference.
    private let llmBaseURL: String
    private let llmToken: String
    /// #1181: the id of the model the run LOADED; codex's config names it and sizes the context window by it.
    private let model: String

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    /// The single ordered stdout consumer (see `inboundStream`); cancelled on teardown.
    private var consumer: Task<Void, Never>?
    /// Set once by whichever teardown path runs first (`shutdown` or
    /// `handleTermination`) so the other becomes a no-op instead of re-tearing.
    private var terminated = false
    private var framer = JSONLineFramer()
    private var rpc = JSONRPC()

    /// Sendable box for JSON-RPC result dicts crossing the continuation boundary.
    private struct RPCResult: @unchecked Sendable { let dict: [String: Any] }

    /// In-flight client→server requests awaiting a response, keyed by JSON-RPC id.
    private var pending: [Int: CheckedContinuation<RPCResult, Error>] = [:]
    /// Maps an `ApprovalID` back to the server-request JSON-RPC id we must reply to,
    /// the request method (each has its own response shape, see `approvalResult`) and,
    /// for a permissions request, the requested profile a grant echoes back.
    /// `subAgent`: asked by a sub-agent of the session (#1086), declined when the session's turn ends.
    private var approvalReplies: [String: (rpcID: Any, method: String, requested: [String: Any], subAgent: Bool)] = [:]
    /// `fileChange` items from `item/started`, by item id: `item/fileChange/requestApproval`
    /// carries only the `itemId`, so the approval's diff comes from here. Cleared per turn.
    private var fileChanges: [String: [[String: Any]]] = [:]
    /// `turn/start.sandboxPolicy` per thread id. Thread start/resume only take the mode
    /// string, so the writable roots and the network toggle ride on every turn.
    private var sandboxPolicies: [String: [String: Any]] = [:]
    /// The thread the controller drives (#184): last started, resumed or prompted. codex sends
    /// other threads' frames on the same connection (a fork, a sub-agent, a thread switched away from).
    private var activeThread: String?
    /// #1086: child -> parent of every thread codex announced as spawned (`thread/started` with
    /// `source.subAgent.thread_spawn`), so a sub-agent's approval can be shown. Ids are the peer's:
    /// capped at `spawnCap` entries (later announcements are ignored and their approvals declined),
    /// first write wins, cleared with the session. #1098: only a child whose chain reaches the active
    /// thread is recorded (another root's spawns take no slot), and `thread/closed` drops a child.
    private var spawnParents: [String: String] = [:]
    static let spawnCap = 256
    /// Hops from a thread up to the active one that still count as its sub-agent.
    static let spawnHops = 16
    /// UTF-8 bytes of a peer thread id the spawn map accepts (codex ids are 36-character UUIDs).
    static let threadIDLimit = 256
    /// The turn the last Stop interrupted: its late turn/completed must not end the next turn, even before
    /// that turn is named (#1098 rider 3). shortcut: one id, a later Stop replaces it; a set would cover a
    /// stopped turn ending after two later Stops, if that is ever seen.
    /// Cleared with the session's turn state: another thread's turn may carry the same id (#1098 r2).
    private var stoppedTurn: String?
    /// The rpc id of the in-flight thread/resume: its reply moves the active thread inside `ingest`.
    private var resumeRPC: Int?
    /// A turn of the session's thread is in flight: from its turn/start request to its turn/completed.
    /// A sub-agent's request outside one is declined: the controller would show it as an idle session's card.
    private var turnRunning = false
    /// That turn's id once codex names it (its turn/started or the turn/start reply): a turn/completed
    /// naming another turn of the thread is a stopped turn's late end, not this turn's.
    private var currentTurn: String?
    /// QA #172: per command item, the end of its output held back for the item's next chunk (see `splitHeldTail`);
    /// what is still held shows at the turn end or the exit. Cleared with the turn.
    private var heldOutput: [String: String] = [:]
    /// F1 (#998): this turn's transcript notice of requests of other threads declined, and how many. A new
    /// id per prompt: one notice per turn, updated in place.
    private var foreignNotice = (id: "declined-" + UUID().uuidString, count: 0)
    /// F2 (#998): the last lines of codex's stderr, for the exit message. Bounded by `boundedTail`.
    private var stderrTail = ""
    static let stderrTailLines = 16
    static let stderrTailBytes = 4096
    /// Seconds a request waits for its reply before failing with `HarnessError.timeout`.
    private var replyTimeout: @Sendable (String) -> TimeInterval = { CodexHarness.defaultReplyTimeout(for: $0) }

    private let eventStream: AsyncStream<HarnessEvent>
    private let eventContinuation: AsyncStream<HarnessEvent>.Continuation

    /// Raw stdout bytes, in arrival order, drained by a single consumer task into
    /// `ingest`. `readabilityHandler` fires on an arbitrary queue and splits frames
    /// across reads; hopping each read onto the actor with its own `Task` let the
    /// actor reorder them under reentrancy, corrupting the JSONL framer's buffer and
    /// silently dropping frames (e.g. a server→client approval request). Funneling
    /// through one ordered stream keeps the byte order the framer depends on.
    private nonisolated let inboundStream: AsyncStream<Data>
    private nonisolated let inboundContinuation: AsyncStream<Data>.Continuation

    nonisolated let capabilities = HarnessCapabilities(
        forking: true, liveApprovals: true, ptyExec: false, images: true
    )

    nonisolated var events: AsyncStream<HarnessEvent> { eventStream }

    /// `model`: the id the load returned (AgentController passes it); the default reads the setting for other callers.
    init(executableURL: URL, codexHome: URL, llmBaseURL: String, llmToken: String, model: String = EngineSettings.current.agentModel) {
        self.executableURL = executableURL
        self.codexHome = codexHome
        self.llmBaseURL = llmBaseURL
        self.llmToken = llmToken
        self.model = model
        var cont: AsyncStream<HarnessEvent>.Continuation!
        self.eventStream = AsyncStream { cont = $0 }
        self.eventContinuation = cont
        var inCont: AsyncStream<Data>.Continuation!
        self.inboundStream = AsyncStream(bufferingPolicy: .unbounded) { inCont = $0 }
        self.inboundContinuation = inCont
    }

    // MARK: - Lifecycle

    func start() async throws {
        guard process == nil else { return }
        try writeConfig()

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = ["app-server"]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = codexHome.path
        env["PROSPER_LLM_TOKEN"] = llmToken
        proc.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr
        self.stdinHandle = stdin.fileHandleForWriting
        self.stdoutHandle = stdout.fileHandleForReading
        self.stderrHandle = stderr.fileHandleForReading

        // stdout = protocol frames. Push raw bytes into the inbound stream in arrival
        // order; a single consumer task (below) drains them into `ingest` serially.
        stdout.fileHandleForReading.readabilityHandler = { [inboundContinuation] handle in
            let data = handle.availableData
            if !data.isEmpty { inboundContinuation.yield(data) }
        }
        // The one ordered reader: `await ingest` per chunk, sequentially, so frames
        // are never reordered relative to the bytes the framer buffers.
        consumer = Task { [weak self] in
            guard let self else { return }
            for await chunk in self.inboundStream { await self.ingest(chunk) }
        }
        // stderr = logs, and a bounded tail for the exit message (F2). Decoded lossily: a chunk cut inside
        // a character still counts. shortcut: one Task per chunk, so two chunks in one instant can swap and
        // a chunk landing after the exit misses the message; an ordered stream like stdout's if that is seen.
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            let s = String(decoding: data, as: UTF8.self)
            Task { await self.logStderr(s) }
        }
        proc.terminationHandler = { [weak self] p in
            guard let self else { return }
            let signaled = p.terminationReason == .uncaughtSignal
            let pid = p.processIdentifier
            Task { await self.handleTermination(code: p.terminationStatus, signaled: signaled, pgid: pid) }
        }

        do {
            try proc.run()
        } catch {
            throw HarnessError.spawnFailed(String(describing: error))
        }
        self.process = proc
        let pid = proc.processIdentifier
        Self.livePGIDs.withLock { $0[pid] = Self.startTime(pid) ?? 0 }   // 0: already gone, matches no live pid

        // Handshake: initialize → wait for result → initialized notification. On any
        // failure tear the half-spawned process down before rethrowing — otherwise the
        // codex subprocess leaks (running, unreaped) and `process != nil` wedges retries.
        do {
            let initParams: [String: Any] = [
                "clientInfo": ["name": "prosper", "title": "Prosper", "version": Self.appVersion],
            ]
            let info = try await sendRequest(method: Wire.initialize, params: initParams)
            // `userAgent` = "<originator>/<codex version> (…)": the version actually serving the wire.
            log.notice("codex \(self.executableURL.path, privacy: .public): \(info["userAgent"] as? String ?? "no userAgent", privacy: .public)")
            try writeLine(JSONRPC.notification(method: Wire.initialized, params: [:]))
        } catch {
            await shutdown()
            throw error
        }
    }

    func shutdown() async {
        guard !terminated else { return }
        terminated = true
        for (_, cont) in pending { cont.resume(throwing: HarnessError.notStarted) }
        pending.removeAll()
        let proc = process
        process = nil
        proc?.terminationHandler = nil   // teardown owns this exit; no second entry
        cleanupIO()
        // QA #101: the group kill below reaches no one when codex does not lead its group (ESRCH): signal it alone.
        if let proc, proc.isRunning, getpgid(proc.processIdentifier) != proc.processIdentifier { proc.terminate() }
        // No waitUntilExit: Foundation reaps codex itself, and the wait parked a cooperative
        // thread for seconds past the reap; ncpu parked ones starve escalate's queue (#446).
        if let proc { Self.killGroup(proc.processIdentifier) }   // escalate unregisters the group (#377)
    }

    /// Every codex group started and not yet torn down, readable off the actor so the
    /// quit path can reach it synchronously (#361), with its leader's start time for the
    /// drain's probe (#387). Internal for ProcessGroupKillTests.
    static let livePGIDs = OSAllocatedUnfairLock(initialState: [pid_t: UInt64]())

    /// The quit path: `applicationWillTerminate` can't await `shutdown` before its
    /// `atexit { _exit(0) }`, so it takes every live codex group down inline here.
    /// ponytail: groups are killed one after another, so N stuck groups cost N × (grace + 1) s;
    /// one harness is live in practice.
    nonisolated static func killLiveGroupsBlocking(grace: TimeInterval) {
        let groups = livePGIDs.withLock { dict in defer { dict.removeAll() }; return dict }
        for (pgid, start) in groups where isOurGroup(pgid, leaderStart: start) {
            killGroup(pgid, grace: grace, blocking: true)
        }
    }

    /// The drain's probe before its first real signal: an entry can outlive its group (a
    /// harness released without shutdown never unregisters) and the id can be reused (#387).
    /// Ours: the group exists and pid `pgid` is either our leader (same start time, still
    /// leading) or gone. A gone leader is the normal case after shutdown's SIGTERM or an
    /// exit with children left (#377); the id stays reserved while a member lives.
    /// ponytail: a reused id whose new leader already died with members left passes;
    /// listing members with proc_listpids would close it.
    nonisolated static func isOurGroup(_ pgid: pid_t, leaderStart: UInt64) -> Bool {
        guard kill(-pgid, 0) == 0 else { return false }
        guard let start = startTime(pgid) else { return true }
        return start == leaderStart && getpgid(pgid) == pgid
    }

    /// A process's start time in microseconds (proc_pidinfo PROC_PIDTBSDINFO), nil once
    /// the pid is gone: a pid alone can be reused, pid plus start time cannot.
    nonisolated static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    /// Every signal killGroup/escalate send, liveness probes included, goes through
    /// here so ProcessGroupKillTests can record them without signalling anything.
    nonisolated(unsafe) static var sendSignal: @Sendable (pid_t, Int32) -> Int32 = { kill($0, $1) }

    /// codex runs as the leader of its own process group: Foundation's `Process`
    /// spawns with POSIX_SPAWN_SETPGROUP, so pgid == pid (the E2E tests assert it).
    /// Signal the group, not the pid, so the MCP servers and tools codex started go
    /// with it instead of being reparented to launchd. SIGTERM now; SIGKILL whatever
    /// is still in the group after `grace`. Detached by default so a slow exit can't
    /// block the caller; `blocking` runs the same wait inline for the two quit-path
    /// callers, BunHarness.stopHost and `killLiveGroupsBlocking` (from
    /// applicationWillTerminate), where `atexit { _exit(0) }` would end us before a
    /// detached SIGKILL fires (#327, #361). A healthy group exits in milliseconds and
    /// the wait returns early. The detached wait gets its own thread, not a GCD global
    /// queue: the kernel stops admitting global-queue work while ncpu cooperative threads
    /// are blocked, and the SIGKILL must not depend on that (#446).
    /// ponytail: a child that moves to its own group or session (`setsid` for a PTY)
    /// is out of reach; codex itself has to end those on SIGTERM.
    nonisolated static func killGroup(_ pgid: pid_t, grace: TimeInterval = 3, blocking: Bool = false) {
        guard mayKillGroup(pgid) else { return }
        _ = sendSignal(-pgid, SIGTERM)
        if blocking { escalate(pgid, grace: grace) }
        else { Thread.detachNewThread { escalate(pgid, grace: grace) } }
    }

    /// kill(-0)/kill(-1) would hit us / everything. QA #105: every caller (codex here, DchCtl, PidGuards)
    /// passes a child's pid, never a looked-up pgid, so `!= getpgrp()` does not fire for them (our group's
    /// id is our leader's pid, alive while we are); it stays as the belt for a caller that passes a pgid.
    /// A codex that does not lead its group is not signalled here at all (ESRCH): shutdown signals its pid.
    /// A pure predicate so ProcessGroupKillTests pins it without sending a signal (#327).
    nonisolated static func mayKillGroup(_ pgid: pid_t) -> Bool { pgid > 1 && pgid != getpgrp() }

    /// Wait up to `grace` for the group to empty, then SIGKILL it and wait (≤1 s) for
    /// the kill to land, so a blocking caller returns with the group gone. The group
    /// leaves `livePGIDs` only here, at the end: a quit during the grace still finds it
    /// and kills it inline instead of leaving a TERM-ignoring member behind (#377).
    /// A group SIGKILL did not empty stays registered for a later quit, behind the
    /// drain's probe (#387). A no-op for groups the quit drain already took, and for
    /// BunHarness's groups.
    private nonisolated static func escalate(_ pgid: pid_t, grace: TimeInterval) {
        var survived = false
        defer { if !survived { livePGIDs.withLock { _ = $0.removeValue(forKey: pgid) } } }
        var deadline = Date().addingTimeInterval(grace)
        while sendSignal(-pgid, 0) == 0, Date() < deadline { usleep(50_000) }
        guard sendSignal(-pgid, 0) == 0 else { return }
        _ = sendSignal(-pgid, SIGKILL)
        deadline = Date().addingTimeInterval(1)
        while sendSignal(-pgid, 0) == 0, Date() < deadline { usleep(20_000) }
        if sendSignal(-pgid, 0) == 0 {
            survived = true
            NSLog("prosper: codex group %d outlived SIGKILL by 1 s; left registered for the quit drain", pgid)
        }
    }

    /// Shared by `shutdown` and `handleTermination`: detach pipe handlers (they
    /// retain their closures and keep the dispatch sources live), close the
    /// handles, and stop the inbound consumer. Idempotent.
    private func cleanupIO() {
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdinHandle?.writeabilityHandler = nil
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
        try? stdinHandle?.close()
        stdoutHandle = nil
        stderrHandle = nil
        stdinHandle = nil
        consumer?.cancel()
        consumer = nil
        approvalReplies.removeAll()   // codex is gone; no reply can land
        fileChanges.removeAll(); heldOutput.removeAll()
        spawnParents.removeAll(); turnRunning = false; currentTurn = nil; stoppedTurn = nil
        inboundContinuation.finish()
        eventContinuation.finish()
    }

    // MARK: - Sessions / turns

    func newSession(_ opts: SessionOptions) async throws -> SessionID {
        let params: [String: Any] = [
            "cwd": opts.cwd,
            "model": opts.model,
            "approvalPolicy": opts.approvalPolicy.rawValue,
            "sandbox": Self.sandboxMode(opts.sandbox),
            "config": Self.threadConfig,
        ]
        let result = try await sendRequest(method: Wire.threadStart, params: params)
        guard let id = Self.threadID(from: result) else {
            throw HarnessError.protocolError("thread/start returned no thread id")
        }
        sandboxPolicies[id] = Self.sandboxJSON(opts.sandbox, cwd: opts.cwd)
        activeThread = id
        spawnParents.removeAll(); turnRunning = false; currentTurn = nil; stoppedTurn = nil
        let session = SessionID(raw: id)
        eventContinuation.yield(.sessionStarted(session))
        return session
    }

    func resumeSession(_ id: SessionID, options opts: SessionOptions) async throws -> SessionID {
        activeThread = id.raw   // before the request: codex sends the thread's usage right after its reply
        spawnParents.removeAll(); turnRunning = false; currentTurn = nil; stoppedTurn = nil
        let result = try await sendRequest(method: Wire.threadResume, params: [
            "threadId": id.raw,
            "approvalPolicy": opts.approvalPolicy.rawValue,
            "sandbox": Self.sandboxMode(opts.sandbox),
            "config": Self.threadConfig,
        ])
        // activeThread already moved to the answered id when ingest handled the reply (#1086 rider).
        let resumed = Self.threadID(from: result) ?? id.raw
        sandboxPolicies[resumed] = Self.sandboxJSON(opts.sandbox, cwd: opts.cwd)
        return SessionID(raw: resumed)
    }

    func forkSession(_ id: SessionID) async throws -> SessionID {
        let result = try await sendRequest(method: Wire.threadFork, params: [
            "threadId": id.raw, "config": Self.threadConfig,
        ])
        guard let forked = Self.threadID(from: result) else {
            throw HarnessError.protocolError("thread/fork returned no thread id")
        }
        sandboxPolicies[forked] = sandboxPolicies[id.raw]
        return SessionID(raw: forked)
    }

    @discardableResult
    func sendPrompt(session: SessionID, input: [PromptInput]) async throws -> TurnID {
        var params: [String: Any] = [
            "threadId": session.raw,
            "input": input.map(Self.inputJSON),
        ]
        params["sandboxPolicy"] = sandboxPolicies[session.raw]
        activeThread = session.raw   // before the request: the turn's frames can beat its reply
        turnRunning = true; currentTurn = nil; foreignNotice = ("declined-" + UUID().uuidString, 0)
        let result: [String: Any]
        do { result = try await sendRequest(method: Wire.turnStart, params: params) } catch { turnRunning = false; throw error }
        // TurnStartResponse = { turn: Turn { id, items, status } }.
        guard let id = (result["turn"] as? [String: Any])?["id"] as? String else {
            turnRunning = false
            throw HarnessError.protocolError("turn/start returned no turn id")
        }
        if turnRunning, currentTurn == nil { currentTurn = id }   // not when its turn/completed beat the reply
        let turnID = TurnID(raw: id)
        eventContinuation.yield(.turnStarted(turnID))
        return turnID
    }

    /// `turn/steer` and `turn/interrupt` are JSON-RPC requests: codex parses an id-less
    /// message as a ClientNotification (only `initialized`) and drops it.
    func steer(session: SessionID, turn: TurnID, input: [PromptInput]) async throws {
        _ = try await sendRequest(method: Wire.turnSteer, params: [
            "threadId": session.raw, "expectedTurnId": turn.raw, "input": input.map(Self.inputJSON),
        ])
    }

    /// Codex replies `{}` and then ends the turn with `turn/completed{status: interrupted}`.
    /// `turnId` is required, so with no turn there is nothing to interrupt.
    func abort(session: SessionID, turn: TurnID?) async throws {
        try await abort(session: session, turn: turn, timeout: 5)
    }

    /// Bounded so Stop can't hang on a wedged codex: throws `HarnessError.timeout` when
    /// the interrupt isn't answered within `timeout` seconds.
    func abort(session: SessionID, turn: TurnID?, timeout: TimeInterval) async throws {
        guard let turn else { return }
        // Before the request: the controller's raced Stop starts the next turn while this interrupt is unanswered.
        stoppedTurn = turn.raw
        do {
            _ = try await sendRequest(method: Wire.turnInterrupt, params: [
                "threadId": session.raw, "turnId": turn.raw,
            ], timeout: timeout)
        } catch {
            // The controller settles the turn on this throw while codex's may run on (#1086): no sub-agent
            // card on an idle session, and none left waiting.
            turnRunning = false; declineSubAgentRequests(); flushHeldOutput()
            throw error
        }
    }

    func respondToApproval(_ id: ApprovalID, decision: ApprovalDecision) async throws {
        guard let reply = approvalReplies[id.raw] else {
            throw HarnessError.protocolError("unknown approval id \(id.raw)")
        }
        try writeLine(JSONRPC.response(
            id: reply.rpcID,
            result: Self.approvalResult(method: reply.method, requested: reply.requested, decision: decision)))
        // Only after a successful write — a failed write keeps the mapping so the
        // decision can be retried instead of orphaning the codex-side request.
        approvalReplies.removeValue(forKey: id.raw)
    }

    // MARK: - I/O

    /// Default reply bound per method. Every request is answered as soon as codex has
    /// acted on it (turn/start returns once the turn is queued, not when it ends), so
    /// these only catch a wedged codex. Turn requests get more room: they can queue behind
    /// a thread's in-flight work. initialize also covers a first launch's Gatekeeper scan.
    static func defaultReplyTimeout(for method: String) -> TimeInterval {
        method.hasPrefix("turn/") ? 120 : 60
    }

    func setReplyTimeoutForTesting(_ seconds: TimeInterval) { replyTimeout = { _ in seconds } }

    /// `timeout` (seconds, default `replyTimeout` for the method) fails the request with
    /// `HarnessError.timeout`; a late reply then finds no pending entry and is dropped.
    private func sendRequest(method: String, params: [String: Any],
                             timeout: TimeInterval? = nil) async throws -> [String: Any] {
        guard process != nil, !terminated else { throw HarnessError.notStarted }
        let (id, line) = try rpc.request(method: method, params: params)
        if method == Wire.threadResume { resumeRPC = id }
        let timeout = timeout ?? replyTimeout(method)
        let result: RPCResult = try await withCheckedThrowingContinuation { cont in
            // shutdown/handleTermination drain `pending` synchronously on the actor; if
            // either ran before this closure, our continuation would be stored after the
            // drain and never resumed (hang). Re-check under actor isolation here.
            guard !terminated else { cont.resume(throwing: HarnessError.notStarted); return }
            pending[id] = cont
            do { try writeLine(line) }
            catch { pending[id] = nil; cont.resume(throwing: error); return }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.expireRequest(id)
            }
        }
        return result.dict
    }

    private func expireRequest(_ id: Int) {
        pending.removeValue(forKey: id)?.resume(throwing: HarnessError.timeout)
    }

    private func writeLine(_ data: Data) throws {
        guard let stdinHandle else { throw HarnessError.notStarted }
        do { try stdinHandle.write(contentsOf: data) }
        catch { throw HarnessError.backendError("stdin write failed: \(error)") }
    }

    private func ingest(_ data: Data) {
        guard !terminated else { return }   // late stdout after teardown — drop it
        for obj in framer.append(data) {
            guard let frame = JSONRPCFrame(obj) else {
                // Neither id nor method, or an id we can't correlate: e.g. codex's
                // `{"id": null, "error": …}` for a request it couldn't parse. Resolves
                // nothing; that request fails on its reply timeout.
                // Not re-serialized blindly: a parsed `-1e400` is -inf, and writing it raises
                // an ObjC exception that `try?` doesn't catch (QA #93 abort).
                let line = JSONSerialization.isValidJSONObject(obj)
                    ? (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
                    : Data(String(describing: obj).utf8)
                log.error("dropped a codex frame with no usable id or method: \(JSONLineFramer.preview(line), privacy: .public)")
                continue
            }
            switch frame {
            case .response(let id, let result, let error):
                guard let cont = pending.removeValue(forKey: id) else {
                    log.error("dropped a codex response for unknown request id \(id) (timed out or never sent)")
                    continue
                }
                // #1086 rider: the answered thread's frames can share the reply's stdout chunk.
                if id == resumeRPC {
                    resumeRPC = nil
                    if error == nil, let answered = result.flatMap(Self.threadID(from:)) { activeThread = answered }
                }
                if let error {
                    cont.resume(throwing: HarnessError.backendError(
                        (error["message"] as? String) ?? String(describing: error)))
                } else {
                    cont.resume(returning: RPCResult(dict: result ?? [:]))
                }
            case .serverRequest(let id, let method, let params):
                handleServerRequest(id: id, method: method, params: params)
            case .notification(let method, var params):
                if method == Wire.threadStarted { noteSpawn(params) }
                if method == Wire.threadClosed { noteClosed(params) }
                let thread = params["threadId"] as? String
                // #1086: a sub-agent's file-change item is kept so its approval card shows the diff.
                if method == Wire.itemStarted, let item = params["item"] as? [String: Any],
                   item["type"] as? String == "fileChange", let id = item["id"] as? String,
                   thread.map({ $0 == activeThread || isSubAgent($0) }) ?? true {
                    fileChanges[id] = item["changes"] as? [[String: Any]] ?? []
                }
                // #184: another thread's frame is not this session's: its text must not reach the
                // transcript, nor its turn end settle the user's turn or clear the mappings below.
                // A frame with no threadId (none of the mapped methods) passes as before.
                if let thread, thread != activeThread {
                    log.info("dropped \(method, privacy: .public) of thread \(thread, privacy: .public), not the session's")
                    continue
                }
                // QA #172: a chunk's cut-off end waits for the item's next chunk; the completed item's whole output
                // replaces the deltas, so its held end is dropped.
                if method == Wire.commandOutputDelta, let item = params["itemId"] as? String {
                    let (shown, held) = Self.splitHeldTail((heldOutput.removeValue(forKey: item) ?? "") + (params["delta"] as? String ?? ""))
                    if !held.isEmpty { heldOutput[item] = held }
                    if shown.isEmpty { continue }
                    params["delta"] = shown
                }
                if method == Wire.itemCompleted, let item = (params["item"] as? [String: Any])?["id"] as? String { heldOutput[item] = nil }
                // A turn ending orphans any approval it left unanswered (codex won't
                // re-request); drop the mappings so they can't accumulate across turns.
                // fileChanges is unbounded within a turn and cleared by the turn end
                // (accepted: one turn's patches are small, approvals are rare).
                // A sub-agent's request outlives it but loses its card (the controller drops cards at the
                // turn end): decline it, or the sub-agent waits forever (#1086).
                // #1098: only the turn a Stop gave up on ends late while a turn runs (the controller settled it
                // and ignores it too): the running turn goes on, named or not. Any other id ends the turn, as the
                // controller ends its own on it (rider 4); a missing id ends it as before.
                if method == Wire.turnStarted, turnRunning, currentTurn == nil {
                    currentTurn = (params["turn"] as? [String: Any])?["id"] as? String
                }
                if method == Wire.turnCompleted {
                    if turnRunning, let ended = (params["turn"] as? [String: Any])?["id"] as? String,
                       ended == stoppedTurn, ended != currentTurn {
                        log.info("late turn/completed of the stopped turn \(ended, privacy: .public)")
                    } else {
                        flushHeldOutput()
                        declineSubAgentRequests()
                        approvalReplies.removeAll(); fileChanges.removeAll(); turnRunning = false; currentTurn = nil
                    }
                }
                for event in Self.mapNotification(method: method, params: params) {
                    eventContinuation.yield(event)
                }
            }
        }
    }

    private func handleServerRequest(id: Any, method: String, params: [String: Any]) {
        guard let kind = Wire.approvalKind(for: method) else {
            // A request we don't serve (user input, MCP elicitation, dynamic tool call,
            // auth refresh, …): each has its own response type, so a made-up result is
            // undecodable. Answer with JSON-RPC "method not found" so codex isn't left hanging.
            try? writeLine(JSONRPC.errorResponse(
                id: id, code: -32601, message: "\(method) is not supported by this client"))
            return
        }
        // Legacy execCommandApproval/applyPatchApproval name the thread `conversationId`.
        let thread = (params["threadId"] ?? params["conversationId"]) as? String
        // #184: another thread's approval is not shown as the session's. Declined, not left
        // unanswered: codex would wait on it forever. #1086: a sub-agent the session spawned is shown, labelled.
        let foreign = thread != nil && thread != activeThread
        if let thread, foreign, !isSubAgent(thread) {
            log.info("declined \(method, privacy: .public) of thread \(thread, privacy: .public), not the session's")
            try? writeLine(JSONRPC.response(id: id, result: Self.approvalResult(method: method, requested: [:], decision: .decline)))
            // F1: the user sees it, once per turn: the params carry no label (strangers are never recorded, #1098).
            // Not for the session's own sub-agent asking after its turn ended: that thread is not another one's.
            if activeThread.flatMap({ Self.hops(from: thread, to: $0, parent: { spawnParents[$0] }) }) == nil {
                foreignNotice.count += 1
                eventContinuation.yield(.toolCallCompleted(ToolCall(id: foreignNotice.id, name: "approval", argumentsJSON: "",
                                                                    status: .failed, output: Self.foreignNoticeText(foreignNotice.count))))
            }
            return
        }
        // QA #15: the session's request of the turn a Stop gave up on, or while none of its turns runs, and any
        // request while the stopped turn is still the running one: the controller settled (or is settling) that
        // turn and would show the card on an idle session. Declined, so codex does not wait on it.
        let turn = params["turnId"] as? String
        let late = !foreign && (!turnRunning || (turn != nil && turn == stoppedTurn))
        let stopping = stoppedTurn != nil && currentTurn == stoppedTurn
        if late || stopping {
            log.info("declined \(method, privacy: .public) of a stopped or ended turn")
            try? writeLine(JSONRPC.response(id: id, result: Self.approvalResult(method: method, requested: [:], decision: .decline)))
            return
        }
        let approvalID = ApprovalID(raw: UUID().uuidString)
        approvalReplies[approvalID.raw] = (rpcID: id, method: method,
                                           requested: params["permissions"] as? [String: Any] ?? [:], subAgent: foreign)
        let session = SessionID(raw: thread ?? "")
        // Modern requests carry only `itemId` (diff comes from the item); legacy
        // `applyPatchApproval` carries `fileChanges` keyed by path: show its paths.
        let changes: [[String: Any]] = method == Wire.fileChangeApproval
            ? (params["itemId"] as? String).flatMap { fileChanges[$0] } ?? []
            : method == Wire.legacyPatchApproval
            ? ((params["fileChanges"] as? [String: Any])?.keys.sorted() ?? []).map { ["path": $0] }
            : []
        // The label is a line of its own: the peer's summary is escaped to one line, so it cannot forge this one.
        let summary = Self.approvalSummary(kind: kind, params: params, changes: changes)
        let request = ApprovalRequest(
            id: approvalID, kind: kind, session: session,
            summary: CardText.ltr(foreign ? Self.subAgentLabel + "\n" + summary : summary),
            detail: Self.approvalDetail(kind: kind, params: params, changes: changes).map(CardText.detail)
        )
        eventContinuation.yield(.approvalRequest(request))
    }

    static let subAgentLabel = "Asked by a sub-agent of this session"

    static func foreignNoticeText(_ count: Int) -> String {
        "Declined \(count) approval request\(count == 1 ? "" : "s") from another codex thread (a fork, a review "
            + "or a sub-agent this session did not start)"
    }

    /// QA #172 (#998): splits off the end a later chunk can complete: a CR with only SGR codes after it (the LF of a
    /// CRLF may come next) and an ESC sequence cut short. Over `heldOutputCap` UTF-8 bytes nothing is held: the peer's
    /// text, so the hold stays bounded. `\z`, not `$`: ICU's `$` also matches before a final newline.
    static func splitHeldTail(_ s: String) -> (shown: String, held: String) {
        guard let tail = s.range(of: #"(\r(\x{1B}\[[0-9;]*m)*)?(\x{1B}(\[[0-9;]*)?)?\z"#, options: .regularExpression),
              s.utf8.distance(from: tail.lowerBound, to: s.endIndex) <= heldOutputCap else { return (s, "") }
        return (String(s[..<tail.lowerBound]), String(s[tail.lowerBound...]))
    }
    static let heldOutputCap = 256

    /// What `splitHeldTail` still holds goes out as is (a lone CR shows escaped, as before #998).
    private func flushHeldOutput() {
        for (item, text) in heldOutput.sorted(by: { $0.key < $1.key }) {
            eventContinuation.yield(.toolCallOutput(id: item, chunk: ToolOutputChunk(text: text)))
        }
        heldOutput.removeAll()
    }

    /// Declines every shown sub-agent request: its card is gone, and codex would wait on it forever.
    private func declineSubAgentRequests() {
        for (key, reply) in approvalReplies where reply.subAgent {
            try? writeLine(JSONRPC.response(id: reply.rpcID, result: Self.approvalResult(
                method: reply.method, requested: [:], decision: .decline)))
            approvalReplies[key] = nil
        }
    }

    /// #1086: records a `thread/started` thread_spawn's parent. Forks, reviews and other sub-agent
    /// kinds carry no thread_spawn and are never recorded, so their approvals stay declined.
    private func noteSpawn(_ params: [String: Any]) {
        guard let thread = params["thread"] as? [String: Any], let id = thread["id"] as? String,
              let spawn = ((thread["source"] as? [String: Any])?["subAgent"] as? [String: Any])?["thread_spawn"] as? [String: Any],
              let parent = spawn["parent_thread_id"] as? String, parent != id,
              id.utf8.count <= Self.threadIDLimit, parent.utf8.count <= Self.threadIDLimit,
              spawnParents[id] == nil, let active = activeThread else { return }
        // #1098 (QA 835 INFO-3): a child is recorded only within `spawnHops` of the session, so another root's
        // sub-agents (never shown) take no slot. A parent that is unknown, past the hops or on a cycle: not recorded.
        let reach: Int? = parent == active ? 0 : Self.hops(from: parent, to: active, parent: { spawnParents[$0] })
        guard let reach, reach < Self.spawnHops else { return }
        guard spawnParents.count < Self.spawnCap else {
            log.error("ignored the spawn of thread \(id, privacy: .public): \(Self.spawnCap) sub-agents already known")
            return
        }
        spawnParents[id] = parent
    }

    /// #1098: a child whose thread ended (`thread/closed {threadId}`, 0.162.1 schema) leaves the map and frees its
    /// slot. If it asks again it is an unknown thread and is declined; its own children lose their chain the same way.
    private func noteClosed(_ params: [String: Any]) {
        guard let id = params["threadId"] as? String, id.utf8.count <= Self.threadIDLimit else { return }
        spawnParents[id] = nil
    }

    /// Whether a turn of the session is running and `thread`'s spawn chain reaches the active thread
    /// within `spawnHops` hops.
    private func isSubAgent(_ thread: String) -> Bool {
        guard turnRunning, let active = activeThread else { return false }
        return Self.hops(from: thread, to: active, parent: { spawnParents[$0] }) != nil
    }

    /// Hops from `thread` up its spawn chain to `active` (1: a direct child); nil at a thread with no parent,
    /// on a cycle, or past `spawnHops` hops. A loop bounded by `spawnHops` lookups whatever the peer announced.
    static func hops(from thread: String, to active: String, parent: (String) -> String?) -> Int? {
        var seen: Set<String> = [thread]
        var current = thread
        for hop in 1...spawnHops {
            guard let next = parent(current) else { return nil }
            if next == active { return hop }
            guard seen.insert(next).inserted else { return nil }
            current = next
        }
        return nil
    }

    private func logStderr(_ s: String) {
        log.debug("[codex] \(s, privacy: .public)")
        stderrTail = Self.boundedTail(stderrTail + s)
    }

    /// F2 (#998): the last `stderrTailLines` lines of `s`, then its last `stderrTailBytes` UTF-8 bytes.
    static func boundedTail(_ s: String) -> String {
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false).suffix(stderrTailLines).joined(separator: "\n")
        return String(decoding: lines.utf8.suffix(stderrTailBytes), as: UTF8.self)
    }

    /// The exit message's suffix: ": " and the tail's last non-blank line, or nothing. R998a-q1 (#1286): codex's own
    /// text, so its CSI sequences (SGR colours) go first, then it is shown as outside text: unseen scalars dropped, 200 cap.
    static func stderrSuffix(_ tail: String) -> String {
        let plain = tail.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let last = plain.split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) }
        return last.map { ": " + OutsideText.shown($0.trimmingCharacters(in: .whitespaces), max: 200) } ?? ""
    }

    /// An exit we didn't ask for (`shutdown` clears the handler first), so it is an
    /// error whatever the code: a clean exit mid-turn sends no `turn/completed` either.
    /// In-flight requests and the event stream carry the same error, which lets the
    /// controller show it once; the stream then finishes so it can drop this harness.
    private func handleTermination(code: Int32, signaled: Bool, pgid: pid_t) {
        guard !terminated else { return }
        terminated = true
        process = nil
        Self.killGroup(pgid)   // codex is gone; its children are not; escalate unregisters it (#377)
        flushHeldOutput()
        let error = HarnessError.backendError((signaled
            ? "codex app-server was killed by signal \(code)"
            : "codex app-server exited with code \(code)") + Self.stderrSuffix(stderrTail))
        for (_, cont) in pending { cont.resume(throwing: error) }
        pending.removeAll()
        eventContinuation.yield(.error(error))
        cleanupIO()
    }

    // MARK: - Config

    /// Developer-level instruction (codex `developer_instructions`, higher precedence
    /// than AGENTS.md, additive to the base prompt) that fights the local-model
    /// "narrate-then-stop" failure: small models routinely end a turn announcing an
    /// action ("let me check…") without emitting the tool call to do it, and codex
    /// correctly reports the turn complete. Industry line-1 mitigation (Copilot's
    /// "Autonomous Mode" instruction). TOML literal string (`'''`) — no escaping, no
    /// interpolation; keep the text free of `'''`.
    private static let baseInstructions = """
    Act, don't announce. When you state you are about to do something (e.g. "let me check", "I'll run", "next I will"), you MUST perform that action with a tool call in the same turn. Never end your turn on a stated-but-unperformed action — either call the tool now, or give your final answer. Execute the steps of a plan sequentially without pausing for the user between them, unless a command requires approval or the step is destructive or irreversible.
    """

    /// Base instructions plus the selected persona's prompt (F3b), wrapped as a TOML
    /// literal string (`'''`). Persona text is stripped of `'''` so it can't break out
    /// of the literal. Read at config-write time, so a persona switch needs a respawn.
    private static func developerInstructions() -> String {
        var text = baseInstructions
        let persona = AgentPersonaStore.prompt(for: EngineSettings.current.agentPersona)
            .replacingOccurrences(of: "'''", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !persona.isEmpty { text += "\n\n" + persona }
        return "'''\n" + text + "\n'''"
    }

    private func writeConfig() throws {
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try configText().write(to: codexHome.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    }

    /// The config.toml text, a value so a row reads it without starting codex (#1181).
    func configText() -> String {
        // MCP servers are appended as `[mcp_servers.*]` blocks. codex reads them at
        // app-server launch only, so they apply to the next run, not a live session.
        let mcp = MCPServer.tomlBlocks(for: EngineSettings.current.mcpServers)
        // Lifecycle hooks append as `[[hooks.<Event>]]` blocks — same launch-only read.
        let hooks = HookRule.tomlBlocks(for: EngineSettings.current.hooks)
        // Bun plugin bridge: one `nc -U <socket>` hook per event a loaded opencode plugin
        // handles (empty when the host isn't running → no blocks, no per-tool overhead).
        let bridge = HookRule.tomlBlocks(for: BunHarness.neededEvents().map {
            HookRule(event: $0, command: BunHarness.bridgeCommand())
        })
        // codex sizes an unknown slug at 272k tokens and never compacts before llama.cpp's
        // n_ctx overflows. A served `model_catalog_url` would also have to carry codex's
        // whole base prompt (#185), so only the context window is set; MLX custom models
        // have no known ceiling and keep codex's default.
        let contextWindow = AgentModelRegistry.gguf(for: model) == nil
            ? "" : "model_context_window = \(LlamaAgentEngine.contextTokens)\n"
        // Quote interpolated values (model id is registry-controlled today, but
        // TOML injection via a future settable path is a one-character mistake).
        return """
        model = \(MCPServer.q(model))
        model_provider = "prosper"
        \(contextWindow)developer_instructions = \(Self.developerInstructions())

        [model_providers.prosper]
        name = "Prosper local MLX"
        base_url = \(MCPServer.q(llmBaseURL))
        wire_api = "responses"
        env_key = "PROSPER_LLM_TOKEN"
        # Local generation: a dropped or stalled stream fails the turn in seconds
        # instead of codex's 5 reconnects / 4 request retries / 300 s idle wait.
        stream_max_retries = 0
        request_max_retries = 1
        stream_idle_timeout_ms = 120000
        """ + mcp + hooks + bridge
    }

    // MARK: - Static mapping helpers

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    private static func threadID(from result: [String: Any]) -> String? {
        (result["threadId"] as? String)
            ?? (result["thread"] as? [String: Any])?["id"] as? String
            ?? (result["id"] as? String)
    }

    static func inputJSON(_ input: PromptInput) -> [String: Any] {
        switch input {
        case .text(let t): return ["type": "text", "text": t]
        case .image(let path): return ["type": "localImage", "path": path] // codex `image` takes url/fileId; local files are `localImage`
        }
    }

    /// Request overrides for thread start/resume/fork. codex registers a non-managed hook
    /// only if `hooks.state` holds its `trusted_hash` or the session bypasses hook trust;
    /// Prosper writes no trust state, so without this every hook (user hooks and the Bun
    /// plugin bridge) is silently skipped. The hooks are authored in Prosper's Settings,
    /// which makes Prosper the vetting layer.
    /// Invariant: this trusts every hook in the ENABLED config layers. A hostile repo's `.codex`
    /// hooks still do not load only because codex 0.161.0 disables an untrusted project layer
    /// (loader_mod.rs:1090-1135) and hook discovery skips disabled layers, so Prosper must never
    /// mark a project layer trusted.
    private static var threadConfig: [String: Any] { ["bypass_hook_trust": true] }

    /// `thread/start|resume.sandbox` is a `SandboxMode` string; the full policy (writable
    /// roots, network) goes on `turn/start.sandboxPolicy` via `sandboxJSON`.
    private static func sandboxMode(_ policy: SandboxPolicy) -> String {
        switch policy {
        case .readOnly: return "read-only"
        case .workspaceWrite: return "workspace-write"
        case .dangerFullAccess: return "danger-full-access"
        }
    }

    /// `turn/start.sandboxPolicy` (codex `SandboxPolicy`, camelCase `type` tags).
    private static func sandboxJSON(_ policy: SandboxPolicy, cwd: String) -> [String: Any] {
        switch policy {
        case .readOnly:
            return ["type": "readOnly"]
        case .workspaceWrite(let net):
            // cwd is always writable; extra roots come from the Permissions allowlist (F4).
            let roots = [cwd] + EngineSettings.current.agentWritableRoots
            return ["type": "workspaceWrite", "writableRoots": roots, "networkAccess": net]
        case .dangerFullAccess:
            return ["type": "dangerFullAccess"]
        }
    }

    /// The approval reply's `result`, per request method (codex 0.162 schema):
    /// - `item/permissions/requestApproval` → `PermissionsRequestApprovalResponse
    ///   {permissions: GrantedPermissionProfile, scope: "turn" | "session"}` — a grant echoes
    ///   the requested profile, a refusal grants nothing (`{}`); there is no decision field.
    /// - `item/commandExecution/requestApproval` → `{decision}`; the amendment is the object
    ///   variant `{"acceptWithExecpolicyAmendment": {"execpolicy_amendment": [argv prefix]}}`.
    /// - `item/fileChange/requestApproval` / `applyPatchApproval` → `{decision}`, no amendment.
    /// - legacy `execCommandApproval` → `{decision: ReviewDecision}`, amendment
    ///   `{"approved_execpolicy_amendment": {"proposed_execpolicy_amendment": [...]}}`.
    private static func approvalResult(method: String, requested: [String: Any],
                                       decision: ApprovalDecision) -> [String: Any] {
        if method == Wire.permissionsApproval {
            switch decision {
            case .accept, .acceptWithAmendment: return ["permissions": requested, "scope": "turn"]
            case .acceptForSession: return ["permissions": requested, "scope": "session"]
            case .decline, .cancel: return ["permissions": [String: Any](), "scope": "turn"]
            }
        }
        let modern = method.hasPrefix("item/")
        // An empty prefix would amend nothing useful: fall through to a plain accept.
        if case .acceptWithAmendment(let prefix) = decision, !prefix.isEmpty,
           method == Wire.commandApproval || method == Wire.legacyCommandApproval {
            return ["decision": modern
                ? ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": prefix]]
                : ["approved_execpolicy_amendment": ["proposed_execpolicy_amendment": prefix]]]
        }
        return ["decision": decisionString(decision, modern: modern)]
    }

    /// Decision wire string per protocol generation (verified against
    /// `codex app-server generate-json-schema`): modern `item/*/requestApproval`
    /// responses use `CommandExecutionApprovalDecision`, legacy
    /// `execCommandApproval`/`applyPatchApproval` use `ReviewDecision`.
    private static func decisionString(_ d: ApprovalDecision, modern: Bool) -> String {
        switch d {
        case .accept: return modern ? "accept" : "approved"
        case .acceptForSession: return modern ? "acceptForSession" : "approved_for_session"
        case .decline: return modern ? "decline" : "denied"
        case .cancel: return modern ? "cancel" : "abort"
        case .acceptWithAmendment: return modern ? "accept" : "approved"   // no amendment variant (file change) — see approvalResult
        }
    }

    /// `changes`: the `FileUpdateChange`s (`{path, kind, diff}`) of the approval's
    /// `fileChange` item; empty for other kinds.
    private static func approvalSummary(kind: ApprovalRequest.Kind, params: [String: Any],
                                        changes: [[String: Any]]) -> String {
        switch kind {
        case .command:
            if let cmd = params["command"] as? [String] { return commandSummary(cmd) }
            return (params["command"] as? String).map(WireText.oneLine) ?? "Run a command"
        case .fileChange:
            let paths = changes.compactMap { $0["path"] as? String }.map(WireText.oneLine)
            return "Apply changes to \(paths.isEmpty ? "files" : paths.joined(separator: ", "))"
        case .permission:
            return (params["reason"] as? String).map(WireText.oneLine) ?? "Grant a permission"
        }
    }

    private static func approvalDetail(kind: ApprovalRequest.Kind, params: [String: Any],
                                       changes: [[String: Any]]) -> String? {
        switch kind {
        case .command: return (params["cwd"] as? String).map(WireText.oneLine)
        case .fileChange:
            let diffs = changes.map { "\(WireText.oneLine(($0["path"] as? String) ?? ""))\n\(WireText.multiLine(($0["diff"] as? String) ?? ""))" }
            return diffs.isEmpty ? nil : diffs.joined(separator: "\n")
        case .permission:
            // codex sends no `detail`; "Always" grants this whole `RequestPermissionProfile`,
            // so show its roots (legacy read/write lists plus `entries` by access) and network.
            let profile = params["permissions"] as? [String: Any] ?? [:]
            let fs = profile["fileSystem"] as? [String: Any] ?? [:]
            // A wrong-typed element shows as "?" in place: it must not hide the rest of its list.
            let strings = { (v: Any?) in (v as? [Any] ?? []).map { $0 as? String ?? "?" } }
            var roots = ["read": strings(fs["read"]), "write": strings(fs["write"])]
            for entry in (fs["entries"] as? [Any] ?? []).map({ $0 as? [String: Any] ?? [:] }) {
                let path = entry["path"] as? [String: Any] ?? [:]
                let special = path["value"] as? [String: Any]
                let kind = special?["kind"] as? String ?? "?"
                let sub = (special?["subpath"] as? String).map { "/" + $0 } ?? ""
                let label = ["root": "the whole disk", "minimal": "minimal system paths", "tmpdir": "the temp dir",
                             "slash_tmp": "/tmp", "project_roots": "project roots" + sub][kind]
                    ?? (kind == "unknown" ? (special?["path"] as? String ?? "?") + sub : "<\(kind)>\(sub)")
                let name = path["path"] as? String ?? path["pattern"] as? String ?? label
                roots[(entry["access"] as? String) ?? "?", default: []].append(name)
            }
            var lines = roots.sorted { $0.key < $1.key }.filter { !$0.value.isEmpty }
                .map { "\(WireText.oneLine($0.key.capitalized)): \($0.value.map(WireText.oneLine).joined(separator: ", "))" }
            var other = profile.filter { $0.key != "fileSystem" && $0.key != "network" }.map { ($0.key, $0.value) }
                + fs.filter { !["read", "write", "entries"].contains($0.key) }.map { ($0.key, $0.value) }
            if let on = (profile["network"] as? [String: Any])?["enabled"] as? Bool {
                lines.append("Network: \(on ? "enabled" : "disabled")")
            } else if let net = profile["network"], !(net is NSNull) { other.append(("network", net)) }
            // The reply echoes the whole profile: a key the card can't render still shows, as JSON.
            lines += other.sorted { $0.0 < $1.0 }.map { WireText.oneLine("\($0.0): \(jsonString($0.1))") }
            if let cwd = params["cwd"] as? String { lines.append("In: \(WireText.oneLine(cwd))") }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
    }

    /// #353: an argv shows each element shell-quoted, so `bash -c 'ls; x'` can't read as separate words.
    /// The argv is exec'd without a shell, so `~` is literal and shows quoted; a first word holding
    /// `=` is quoted too, or it would read as an env assignment rather than the program.
    static func commandSummary(_ argv: [String]) -> String {
        WireText.oneLine(argv.enumerated().map { i, w in
            let q = shellQuoted(w)   // q == w only for a bare word, which holds no `'`
            return i == 0 && q == w && w.contains("=") ? "'\(w)'" : q
        }.joined(separator: " "))
    }

    /// #720 (QA #535 L-3): a word that starts with `=` or holds `:=` is quoted: zsh expands
    /// `=cmd` there (at a word's start, and after `:` in an assignment's value).
    static func shellQuoted(_ word: String) -> String {
        let bare = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-+=/.,:@%")
        if !word.isEmpty && word.allSatisfy(bare.contains) && !word.hasPrefix("=") && !word.contains(":=") { return word }
        return "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Notification → zero or more `HarnessEvent`s. Empty for notifications we don't
    /// surface; a single `item/completed` carrying a multi-file patch fans out to one
    /// `.fileChange` per changed file, hence `[HarnessEvent]`.
    ///
    /// Pinned to Codex app-server protocol v1 (verified against the bundled binary's
    /// `generate-json-schema --out` output). Command/file execution arrive through the
    /// generic item lifecycle envelope (`item/started` / `item/completed`, discriminated
    /// by `item.type`), not per-type methods.
    static func mapNotification(method: String, params: [String: Any]) -> [HarnessEvent] {
        let turn = TurnID(raw: (params["turnId"] as? String) ?? "")
        switch method {
        case Wire.turnStarted:
            // TurnStartedNotification = { threadId, turn: Turn { id, … } }.
            let id = (params["turn"] as? [String: Any])?["id"] as? String
            return id.map { [.turnStarted(TurnID(raw: $0))] } ?? []

        case Wire.agentMessageDelta:
            let itemID = (params["itemId"] as? String) ?? (params["id"] as? String) ?? ""
            return [.textDelta(turn: turn, itemID: itemID, text: (params["delta"] as? String) ?? "")]

        case Wire.reasoningDelta, Wire.reasoningSummaryDelta:
            let itemID = (params["itemId"] as? String) ?? (params["id"] as? String) ?? ""
            return [.reasoningDelta(turn: turn, itemID: itemID, text: (params["delta"] as? String) ?? "")]

        case Wire.commandOutputDelta:
            let itemID = (params["itemId"] as? String) ?? (params["id"] as? String) ?? ""
            // #184: this notification has no `stream` field (only command/exec's does): stdout and
            // stderr arrive merged, and the chunk carries no stream (#998 F3).
            return [.toolCallOutput(id: itemID, chunk: ToolOutputChunk(text: (params["delta"] as? String) ?? ""))]

        case Wire.itemStarted:
            guard let item = params["item"] as? [String: Any] else { return [] }
            return itemStartedEvents(item)

        case Wire.itemCompleted:
            guard let item = params["item"] as? [String: Any] else { return [] }
            return itemCompletedEvents(turn: turn, item)

        case Wire.planUpdated:
            let steps = (params["plan"] as? [[String: Any]] ?? []).map {
                PlanStep(title: ($0["step"] as? String) ?? ($0["title"] as? String) ?? "",
                         state: planState($0["status"] as? String))
            }
            return [.planUpdated(turn: turn, steps)]

        case Wire.tokenUsage:
            // params.tokenUsage = { last, total: TokenUsageBreakdown, modelContextWindow }
            let breakdown = (params["tokenUsage"] as? [String: Any])?["total"] as? [String: Any] ?? [:]
            return [.usage(TokenUsage(
                inputTokens: (breakdown["inputTokens"] as? Int) ?? 0,
                outputTokens: (breakdown["outputTokens"] as? Int) ?? 0))]

        case Wire.turnCompleted:
            // params.turn = Turn { id, status, error? }
            let t = params["turn"] as? [String: Any] ?? [:]
            let turnID = TurnID(raw: (t["id"] as? String) ?? turn.raw)
            return [.turnCompleted(turn: turnID, turnOutcome(t["status"] as? String, turn: t))]

        default:
            return []
        }
    }

    /// `item/started` → events. Only a command execution surfaces a start card; message,
    /// reasoning, plan, and file-change items render from deltas / on completion.
    private static func itemStartedEvents(_ item: [String: Any]) -> [HarnessEvent] {
        let id = (item["id"] as? String) ?? ""
        switch item["type"] as? String {
        case "commandExecution":
            return [.toolCallStarted(ToolCall(
                id: id, name: "shell",
                argumentsJSON: jsonString(item["command"] ?? "")))]
        default:
            return []
        }
    }

    /// `item/completed` → events, discriminated by `item.type`. A file-change item
    /// fans out to one `.fileChange` per entry in `item.changes`.
    private static func itemCompletedEvents(turn: TurnID, _ item: [String: Any]) -> [HarnessEvent] {
        let id = (item["id"] as? String) ?? ""
        switch item["type"] as? String {
        case "commandExecution":
            let exit = item["exitCode"] as? Int
            let dur = item["durationMs"] as? Int
            let agg = (item["aggregatedOutput"] as? String) ?? ""
            let status = commandStatus(item["status"] as? String, exitCode: exit)
            return [.toolCallCompleted(ToolCall(
                id: id, name: "shell",
                argumentsJSON: jsonString(item["command"] ?? ""),
                status: status,
                output: commandSummary(output: agg, exitCode: exit, durationMs: dur, status: status)))]
        case "fileChange":
            let changes = item["changes"] as? [[String: Any]] ?? []
            return changes.map { change in
                .fileChange(turn: turn, FileDiff(
                    path: (change["path"] as? String) ?? "",
                    unifiedDiff: (change["diff"] as? String) ?? "",
                    change: fileChangeKind((change["kind"] as? [String: Any])?["type"] as? String)))
            }
        default:
            return []
        }
    }

    private static func fileChangeKind(_ s: String?) -> FileDiff.Change {
        switch s { case "add": return .add; case "delete": return .delete; default: return .modify }
    }
    private static func planState(_ s: String?) -> PlanStep.State {
        switch s { case "completed", "done": return .done; case "in_progress", "inProgress": return .inProgress; default: return .pending }
    }
    /// Build the tool card's body: the command's combined stdout/stderr followed by a
    /// one-line footer that always reports how it ended (exit code + duration), so a
    /// failed-but-silent command still shows *why* instead of a bare red X.
    private static func commandSummary(output: String, exitCode: Int?, durationMs: Int?,
                                       status: ToolCall.Status) -> String {
        var parts: [String] = []
        let body = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { parts.append(body) }
        var footer: String
        if let exitCode {
            footer = exitCode == 0 ? "exit 0" : "exit \(exitCode)"
        } else {
            footer = status == .failed ? "failed (no exit code — likely blocked or not started)" : "done"
        }
        if let durationMs { footer += " · \(formatDuration(durationMs))" }
        parts.append("— \(footer)")
        return parts.joined(separator: "\n")
    }

    private static func formatDuration(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000)
    }

    /// CommandExecutionStatus { inProgress, completed, failed, declined } + exit code.
    private static func commandStatus(_ s: String?, exitCode: Int?) -> ToolCall.Status {
        switch s {
        case "inProgress": return .running
        case "failed", "declined": return .failed
        case "completed": return (exitCode ?? 0) == 0 ? .succeeded : .failed
        default: return (exitCode ?? 0) == 0 ? .succeeded : .failed
        }
    }
    /// TurnStatus { completed, interrupted, failed, inProgress }; error.message on failure.
    private static func turnOutcome(_ s: String?, turn: [String: Any]) -> TurnOutcome {
        switch s {
        case "interrupted": return .aborted
        case "failed":
            let msg = (turn["error"] as? [String: Any])?["message"] as? String
            return .failed(msg ?? "turn failed")
        default: return .completed
        }
    }
    private static func jsonString(_ any: Any) -> String {
        if let s = any as? String { return s }
        // A scalar/null top level or a non-JSON value (inf) raises an ObjC exception `try?` can't catch.
        guard JSONSerialization.isValidJSONObject([any]) else { return "\(any)" }
        return (try? JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed, .sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\(any)"
    }
}

/// Codex app-server JSON-RPC method names + approval classification, centralized for
/// version pinning. Bump alongside the bundled Codex binary; regenerate from
/// `codex app-server generate-json-schema` and diff.
private enum Wire {
    static let initialize = "initialize"
    static let initialized = "initialized"

    static let threadStart = "thread/start"
    static let threadResume = "thread/resume"
    static let threadFork = "thread/fork"

    static let turnStart = "turn/start"
    static let turnSteer = "turn/steer"
    static let turnInterrupt = "turn/interrupt"

    // Notifications (ServerNotification methods, protocol v1)
    static let turnStarted = "turn/started"
    static let turnCompleted = "turn/completed"
    static let threadStarted = "thread/started"
    static let threadClosed = "thread/closed"
    static let agentMessageDelta = "item/agentMessage/delta"
    static let reasoningDelta = "item/reasoning/textDelta"
    static let reasoningSummaryDelta = "item/reasoning/summaryTextDelta"
    static let commandOutputDelta = "item/commandExecution/outputDelta"
    // Command + file execution arrive via the generic item lifecycle envelope,
    // discriminated by `item.type` (commandExecution / fileChange).
    static let itemStarted = "item/started"
    static let itemCompleted = "item/completed"
    static let planUpdated = "turn/plan/updated"
    static let tokenUsage = "thread/tokenUsage/updated"

    /// Server→client approval requests. Maps a request method to its UI kind.
    static let commandApproval = "item/commandExecution/requestApproval"
    static let fileChangeApproval = "item/fileChange/requestApproval"
    static let permissionsApproval = "item/permissions/requestApproval"
    static let legacyCommandApproval = "execCommandApproval"
    static let legacyPatchApproval = "applyPatchApproval"

    static func approvalKind(for method: String) -> ApprovalRequest.Kind? {
        switch method {
        case commandApproval, legacyCommandApproval:
            return .command
        case fileChangeApproval, legacyPatchApproval:
            return .fileChange
        case permissionsApproval:
            return .permission
        default:
            return nil
        }
    }
}
