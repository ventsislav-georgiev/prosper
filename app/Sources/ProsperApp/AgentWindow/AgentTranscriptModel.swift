import Foundation
import ProsperDCH
import ProsperEngineKernel
import os

// #786 Agent window, spike A: one session's conversation model. Rules 4 (version
// banner), 5 (health → terminal-first), 6 (session ↔ transcript mapping), 9
// (bounded cost) and 11 (canary). No app wiring yet: a caller supplies
// `AgentTranscriptSource` from dch's --ls-json row (#1471: the pane is a terminal; this model feeds the header and X-ray).

/// The Claude Code versions the decoder was tested on (fixtures under
/// Tests/Fixtures/claude-code/). Above `upper`, the window shows a quiet banner.
enum ClaudeCodeCompat {
    static let lower = "2.1.223"
    static let upper = "2.1.326"
    static let newerBanner = "Newer Claude Code: some details may show simplified"

    static func parts(_ v: String) -> [Int] { DchCommand.masterVersion(v) }
    /// True when `v` is a plain version above the tested range.
    static func isNewer(_ v: String) -> Bool {
        let p = parts(v)
        return !p.isEmpty && p != parts(upper) && DchCommand.isAtLeast(p, parts(upper))
    }
    /// Version strings come from a file: digits and dots only, short, or "unknown".
    static func sanitized(_ v: String?) -> String {
        guard let v, !v.isEmpty, v.count <= 24, v.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) else {
            return "unknown"
        }
        return v
    }
}

// MARK: - Assembler: entries → blocks (pairs tools, nests sidechains, bounds memory)

struct TranscriptAssembler {
    var maxBlocks = 2_000
    var maxChildren = 300
    var maxPending = 256

    private(set) var blocks: [TranscriptBlock] = []
    /// Top-level blocks dropped for the memory bound (their tiers stay counted).
    private(set) var dropped = 0
    private(set) var droppedCounts: [String: TierCounts] = [:]
    private(set) var hiddenCounts: [String: Int] = [:]
    /// #1354: another session's message (a peer prompt): never drawn (hidden and counted as at TIP), kept only for the
    /// outline's chapters (X-ray), with an id from the same counter so it sorts among `blocks`.
    private(set) var asides: [TranscriptBlock] = []
    /// #1633: the chapters of `blocks` and `asides`, kept between polls (`refreshOutline()`, in the IO read).
    private(set) var outline = TranscriptOutline.Builder()
    /// Top-level ids changed in place since the last refresh; past `maxBlocks` of them the outline starts over.
    private var touched: Set<Int> = []
    private var touchedAll = false
    /// #923: the last few failed lines' reasons (version and reason, never content), oldest first.
    private(set) var parseErrors: [String] = []
    static let maxParseErrors = 5
    private(set) var latestVersion: String?
    /// The newest entry's working directory: the header's project line.
    private(set) var cwd: String?
    /// #802: the newest main-thread plan_mode attachment's plan file.
    private(set) var planFile: String?
    /// #821: the main thread's todo/task calls and results in file order (the chip's list).
    private(set) var todoEvents: [AgentTodos.Event] = []
    /// ponytail: the oldest events go past this; a session with thousands of list calls only.
    static let maxTodoEvents = 4_000
    /// The events, folded (redone on every list result and on paging).
    private(set) var folded = AgentTodos.Folded()
    /// Events went past the cap: the oldest are gone.
    private(set) var todosTrimmed = false
    /// The main thread's list calls: tool use id → block id (whose `listShown` the fold sets).
    private var todoCards: [String: Int] = [:]
    /// Claude Code's task store for the session (`AgentTaskStore`), set by the model's reads;
    /// nil: none readable, the transcript stands in.
    private(set) var taskStore: [AgentTodos.Item]?
    /// The store was read for this assembler; `todoSerial` counts list events added since it began.
    private(set) var storeRead = false
    private(set) var todoSerial = 0
    /// The loaded lines start at the file's first line (the model sets it from the tail).
    var fromStart = true
    private var lastVersion = "unknown"
    private(set) var nextID = 0

    private struct Pending { var block: Int; var thread: Int?; var name: String; var input: [String: Any] }
    private var pending: [String: Pending] = [:]
    private var pendingOrder: [String] = []
    /// Results whose call is on an earlier page; bounded by `maxPending` (tests read the count).
    private(set) var orphans: [String: (block: Int, thread: Int?, result: ToolResultInfo)] = [:]
    private var threads: [String: Int] = [:]
    private var agentTitles: [String: String] = [:]

    var hiddenTotal: Int { hiddenCounts.values.reduce(0, +) }
    /// #821: Default's chip. A TodoWrite list comes from the transcript; tasks from Claude Code's
    /// store when there is one, else from the transcript, with a count only when the events
    /// reach the file's start (or a TodoWrite set the list whole since).
    var todos: AgentTodos? {
        if !folded.write, let s = taskStore { return AgentTodos.chip(s) }
        return AgentTodos.chip(folded.items, partial: !(folded.known || (fromStart && !todosTrimmed)))
    }

    /// #2699: the GitHub pull links in the lines read so far (PRLinks), newest first, at most PRLinks.maxLinks. A fresh
    /// assembler (another file, a reopen, a stop) starts empty.
    private(set) var prLinks: [URL] = []

    /// #2699: the links in one line the read already holds (no read of its own), ahead of the older ones.
    mutating func notePRLinks(_ line: Data) {
        prLinks = PRLinks.merge(PRLinks.find(in: line), prLinks)
    }

    mutating func setTaskStore(_ s: [AgentTodos.Item]?) {
        storeRead = true
        guard s != taskStore else { return }
        let had = taskStore != nil
        taskStore = s
        if had != (s != nil) { markTodoCards() }
    }

    mutating func add(_ e: DecodedEntry, source: Range<UInt64>?) {
        let v = e.version.map { ClaudeCodeCompat.sanitized($0) } ?? lastVersion
        lastVersion = v
        if let c = e.cwd { cwd = c }
        if e.sidechain == nil, let f = e.planFile { planFile = f }
        if v != "unknown", latestVersion.map({ !DchCommand.isAtLeast(ClaudeCodeCompat.parts($0), ClaudeCodeCompat.parts(v)) }) ?? true {
            latestVersion = v
        }
        // An image-only prompt after a step opens its own turn: a "[image]" prompt card leads it (a turn
        // starts only at a prompt). After a prompt or image already leading, it stays that lead's image.
        let imageOnly = e.sidechain == nil && !e.items.isEmpty
            && e.items.allSatisfy({ if case .block(.image, _) = $0 { true } else { false } })
        if imageOnly, let last = blocks.last, Self.endsLead(last) {
            append(TranscriptBlock(id: take(), body: .user(Clip("[image]", cap: 16)), tier: .specific, version: v, source: source), sidechain: nil)
        }
        for item in e.items {
            switch item {
            case .hidden:
                hiddenCounts[v, default: 0] += 1
            case .block(let body, let tier):
                if TranscriptOutline.chapterOnly(body) {
                    hiddenCounts[v, default: 0] += 1
                    if e.sidechain == nil { asides.append(TranscriptBlock(id: take(), body: body, tier: tier, version: v, source: source)) }
                    continue
                }
                if case .compaction(nil, nil, let summary?) = body, mergeSummary(summary, sidechain: e.sidechain) { continue }
                if case .failed(let reason, _) = body {
                    parseErrors.append("\(v): \(reason)")
                    if parseErrors.count > Self.maxParseErrors { parseErrors.removeFirst() }
                }
                append(TranscriptBlock(id: take(), body: body, tier: tier, version: v, source: source), sidechain: e.sidechain)
            case .toolUse(let id, let name, let input):
                let op = id != nil && e.sidechain == nil ? AgentTodos.op(name: name, input: input) : nil
                if let id, let op { addTodo(.call(id, op)) }
                let (body, tier) = ToolRenderer.render(name: name, input: input, result: nil)
                let loc = append(TranscriptBlock(id: take(), body: body, tier: tier, version: v, source: source, pending: id != nil),
                                 sidechain: e.sidechain)
                if let id, op != nil { todoCards[id] = loc.block }
                guard let id else { continue }
                pending[id] = Pending(block: loc.block, thread: loc.thread, name: name, input: input)
                pendingOrder.append(id)
                // Bounds the calls still open. A dropped call keeps reading "running": nothing in
                // the file says it ended (Claude Code writes a result for every call it ends).
                if pendingOrder.count > maxPending { pending[pendingOrder.removeFirst()] = nil }
            case .toolResult(let id, let r):
                // A list call's result, or one whose call is on an earlier page (it may be one).
                if let id, pending[id].map({ AgentTodos.toolNames.contains($0.name) }) ?? true {
                    addTodo(AgentTodos.result(id, r))
                    refold()
                }
                if let id, let p = pending.removeValue(forKey: id) {
                    pendingOrder.removeAll { $0 == id }
                    let (body, tier) = ToolRenderer.render(name: p.name, input: p.input, result: r)
                    update(p.block, thread: p.thread) { $0.body = body; $0.tier = tier; $0.pending = false }
                    touch(p.thread ?? p.block)
                    if let agent = TranscriptKeys.str(r.extra as? [String: Any], "agentId") {
                        let title = TranscriptKeys.str(p.input, "description") ?? p.name
                        agentTitles[agent] = title
                        // Its sidechain usually streams in before this result: retitle the thread.
                        if let t = threads[agent], let i = index(t) { blocks[i].body = .thread(agentId: agent, title: title) }
                    }
                } else {
                    let body = ToolRenderer.generic(name: "Tool result", input: [:], result: r)
                    let loc = append(TranscriptBlock(id: take(), body: body, tier: .generic, version: v, source: source),
                                     sidechain: e.sidechain)
                    if let id { orphans[id] = (loc.block, loc.thread, r) }
                    // ponytail: evicts an arbitrary orphan past the bound; only paging uses them.
                    if orphans.count > maxPending { orphans.remove(at: orphans.startIndex) }
                }
            }
        }
    }

    /// #1633: folds what changed since the last call into `outline` (the model reads `outline.chapters`).
    mutating func refreshOutline() {
        if touchedAll { outline.restart() }
        outline.update(blocks: blocks, asides: asides, dirty: touched)
        (touched, touchedAll) = ([], false)
    }

    /// A block that is a step: not a prompt, a command, a compaction or an image.
    private static func endsLead(_ b: TranscriptBlock) -> Bool {
        switch b.body {
        case .user, .command, .compaction, .image: false
        default: true
        }
    }

    /// Per-version tier counts: live blocks, dropped blocks and hidden noise.
    func counts() -> [String: TierCounts] {
        var c = droppedCounts
        func walk(_ bs: [TranscriptBlock]) {
            for b in bs {
                if case .thread = b.body { walk(b.children); continue }
                if b.failed { c[b.version, default: .init()].failed += 1 }
                else if b.tier == .specific { c[b.version, default: .init()].specific += 1 }
                else { c[b.version, default: .init()].generic += 1 }
                if b.degraded { c[b.version, default: .init()].degraded += 1 }
            }
        }
        walk(blocks)
        for (v, n) in hiddenCounts { c[v, default: .init()].hidden += n }
        return c
    }

    /// Live blocks only, all versions: the health check's input.
    func liveCounts() -> TierCounts {
        var a = TranscriptAssembler()
        a.blocks = blocks
        return a.counts().values.reduce(TierCounts(), +)
    }

    /// #798: the newest AskUserQuestion call of the main thread still waiting on its result:
    /// the questions the Agents window cross-checks a question form on screen against.
    var pendingAsk: AgentAskInput? {
        for id in pendingOrder.reversed() {
            guard let p = pending[id], p.thread == nil, p.name == AgentAskInput.toolName else { continue }
            return AgentAskInput.parse(p.input, id: id)
        }
        return nil
    }

    /// #802: the newest ExitPlanMode call of the main thread still waiting on its result: the
    /// plan the Agents window checks a plan approval on screen against.
    var pendingPlan: AgentPlanInput? {
        for id in pendingOrder.reversed() {
            guard let p = pending[id], p.thread == nil, p.name == AgentPlanInput.toolName else { continue }
            return AgentPlanInput.parse(p.input, id: id, file: planFile)
        }
        return nil
    }

    /// The last block still waits on a tool (a long Bash, a subagent at work): a quiet
    /// file then is expected, not stale. A subagent counts while its Agent/Task call
    /// is open or one of its own steps is.
    var toolPending: Bool {
        guard let last = blocks.last else { return false }
        let isThread = if case .thread = last.body { true } else { false }
        return pending.values.contains { p in
            if p.thread == nil && p.block == last.id { return true }
            return isThread && (p.thread == last.id || (p.thread == nil && (p.name == "Agent" || p.name == "Task")))
        }
    }

    // MARK: private

    private mutating func addTodo(_ e: AgentTodos.Event) {
        todoSerial += 1
        todoEvents.append(e)
        trimTodos()
    }

    private mutating func trimTodos() {
        guard todoEvents.count > Self.maxTodoEvents else { return }
        todoEvents.removeFirst(todoEvents.count - Self.maxTodoEvents)
        todosTrimmed = true
        // ponytail: drops arbitrary cards past the bound; their blocks are long gone by then.
        while todoCards.count > Self.maxTodoEvents { todoCards.remove(at: todoCards.startIndex) }
    }

    private mutating func refold() {
        let f = AgentTodos.fold(todoEvents)
        guard f != folded else { return }
        folded = f
        markTodoCards()
    }

    /// Default shows a refused list card, and an update the fold could not place while no task
    /// store stands for it.
    private mutating func markTodoCards() {
        for (id, b) in todoCards {
            let shown = folded.refused.contains(id) || (taskStore == nil && folded.unplaced.contains(id))
            update(b, thread: nil) { if $0.listShown != shown { $0.listShown = shown } }
        }
    }

    private mutating func take() -> Int { defer { nextID += 1 }; return nextID }

    /// listShown and a thread's title are never in a chapter, so those writes do not count.
    private mutating func touch(_ id: Int) {
        guard !touchedAll else { return }
        if touched.count >= maxBlocks { (touched, touchedAll) = ([], true) } else { touched.insert(id) }
    }

    @discardableResult
    private mutating func append(_ b: TranscriptBlock, sidechain: String?) -> (block: Int, thread: Int?) {
        guard let agent = sidechain else {
            blocks.append(b)
            trim()
            return (b.id, nil)
        }
        let tid: Int
        if let t = threads[agent], index(t) != nil { tid = t } else {
            tid = take()
            threads[agent] = tid
            // Before the Agent call's result names it, the newest open Agent call is the best guess.
            let open = pendingOrder.reversed().compactMap { pending[$0] }.first { $0.name == "Agent" || $0.name == "Task" }
            let title = agentTitles[agent] ?? open.flatMap { TranscriptKeys.str($0.input, "description") } ?? "Subagent"
            blocks.append(TranscriptBlock(id: tid, body: .thread(agentId: agent, title: title),
                                          tier: .specific, version: b.version, source: nil))
            trim()
        }
        guard let ti = index(tid) else { return (b.id, nil) }
        blocks[ti].children.append(b)
        touch(tid)
        if blocks[ti].children.count > maxChildren {
            let gone = blocks[ti].children.removeFirst()
            blocks[ti].droppedChildren += 1
            account(gone)
        }
        return (b.id, tid)
    }

    private mutating func trim() {
        while blocks.count > maxBlocks {
            let gone = blocks.removeFirst()
            dropped += 1
            account(gone)
            if case .thread(let agent, _) = gone.body { threads[agent] = nil }
        }
    }

    private mutating func account(_ b: TranscriptBlock) {
        var a = TranscriptAssembler()
        a.blocks = [b]
        for (v, c) in a.counts() { droppedCounts[v] = (droppedCounts[v] ?? .init()) + c }
    }

    private mutating func mergeSummary(_ s: Clip, sidechain: String?) -> Bool {
        guard sidechain == nil, let i = blocks.indices.last,
              case .compaction(let trig, let pre, nil) = blocks[i].body else { return false }
        blocks[i].body = .compaction(trigger: trig, preTokens: pre, summary: s)
        touch(blocks[i].id)
        return true
    }

    private func index(_ id: Int) -> Int? {
        var lo = 0, hi = blocks.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if blocks[mid].id == id { return mid }
            if blocks[mid].id < id { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    private mutating func update(_ id: Int, thread: Int?, _ f: (inout TranscriptBlock) -> Void) {
        if let thread {
            guard let t = index(thread), let c = blocks[t].children.firstIndex(where: { $0.id == id }) else { return }
            f(&blocks[t].children[c])
        } else if let i = index(id) {
            f(&blocks[i])
        }
    }

    private mutating func remove(_ id: Int, thread: Int?) {
        if let thread, let t = index(thread) { blocks[t].children.removeAll { $0.id == id } }
        else if let i = index(id) { blocks.remove(at: i) }
        touch(thread ?? id)
    }
}

// MARK: - The session model

/// What a caller supplies per session (from dch --ls-json, dch ≥ 1.30.0).
struct AgentTranscriptSource: Equatable {
    let key: AgentSessionKey
    /// The serving master's dch version ("" when too old to say).
    var dchVersion: String
    /// dch's state ("working", "blocked", "done", "idle", "").
    var dchState: String
    var sessionId: String?
    var transcriptPath: String?
    /// #2002 (gap 6): the session runs Codex, which has no transcript view here (AgentSidebar.source).
    var codex = false
}

enum AgentWindowMode: Equatable {
    case conversation
    /// A brief null after /clear: the last view stays, with this hint.
    case waiting(String)
    /// The terminal is the better view; the one-line reason says why.
    case terminalFirst(String)
}

/// #797: a value handed once between the IO queue and main. The assembler and the
/// decoded entries hold JSON (`[String: Any]`), which is not Sendable; each box is
/// filled on one side and read on the other after the hop, never shared.
struct TranscriptHandoff<T>: @unchecked Sendable {
    var value: T
}

/// #2699: the transcript PR links of each running transcript model (an Agents window pane's open session), for the X-ray
/// PRs tab when dch sent no `prs` object. Written only by AgentTranscriptModel.publish when its links change (no read
/// of its own); a model gone (deallocated) or with no links has no entry.
@MainActor
final class TranscriptPRLinks: ObservableObject {
    static let shared = TranscriptPRLinks()

    private struct Entry {
        weak var owner: AnyObject?
        let key: AgentSessionKey
        let links: [URL]
    }
    @Published private var entries: [ObjectIdentifier: Entry] = [:]

    func set(_ owner: AnyObject, key: AgentSessionKey?, _ links: [URL]) {
        let id = ObjectIdentifier(owner)
        guard let key, !links.isEmpty else {
            if entries[id] != nil { entries[id] = nil }
            return
        }
        entries[id] = Entry(owner: owner, key: key, links: links)
    }

    /// The links a live model holds for `key`; nil for none.
    func links(_ key: AgentSessionKey?) -> [URL]? {
        guard let key else { return nil }
        return entries.values.first { $0.owner != nil && $0.key == key }?.links
    }
}

@MainActor
final class AgentTranscriptModel: ObservableObject {
    nonisolated static let minimumDch = [1, 30, 0]
    nonisolated static let nullGrace: TimeInterval = 30
    nonisolated static let staleAfter: TimeInterval = 180
    nonisolated static let healthMinBlocks = 12
    nonisolated static let healthThreshold = 0.5

    @Published private(set) var blocks: [TranscriptBlock] = []
    /// #904 (spec 8.1): the chapters of `blocks`; #1633: folded off main in the IO read, only what a poll changed.
    @Published private(set) var chapters: [TranscriptOutline.Chapter] = []
    @Published private(set) var mode: AgentWindowMode = .terminalFirst("No session selected")
    @Published private(set) var banner: String?
    @Published private(set) var hiddenCount = 0
    @Published private(set) var olderAvailable = false
    /// The newest entry's working directory (the window header's project line).
    @Published private(set) var cwd: String?
    /// #798: the pending AskUserQuestion's input (questions, options, multiSelect), nil when none.
    @Published private(set) var pendingAsk: AgentAskInput?
    /// #802: the pending ExitPlanMode's plan, nil when none.
    @Published private(set) var pendingPlan: AgentPlanInput?
    /// #821: the session's todo list (Default's chip), and whether the last block waits on
    /// a tool (Focused's "Working" summary).
    @Published private(set) var todos: AgentTodos?
    @Published private(set) var toolPending = false
    /// #2699: the assembler's PR links as last handed to TranscriptPRLinks.shared.
    private(set) var prLinks: [URL] = []
    /// #821: the chip's list is open. Per session, like `showAnyway`.
    @Published var todosOpen = false
    /// "Show the conversation anyway" over a terminal-first reason. Per session:
    /// #797 (c) resets it when another session is selected.
    @Published var showAnyway = false

    private(set) var source: AgentTranscriptSource?
    private(set) var running = false
    /// #831 B1 (11.2): stopped by `suspend()` with the blocks and the tail offset kept; the next `start()` catches up.
    private(set) var suspended = false
    private(set) var tail: TranscriptTail?
    private(set) var assembler = TranscriptAssembler()
    private var watch: AnyObject?
    private(set) var timer: Timer?
    private var nullSince: Date?
    private var lastGrowth: Date?
    private var missing = false

    /// #797 (a): file reads, decoding, assembly and paging run on this serial queue;
    /// every result is applied on main.
    nonisolated static let io = DispatchQueue(label: "eu.illegible.prosper.agent-transcript", qos: .userInitiated)
    /// Where that work runs. Tests that step the model synchronously run it inline.
    var offMain: (@escaping @Sendable () -> Void) -> Void = { AgentTranscriptModel.io.async(execute: $0) }
    /// Bumped whenever the tail or the assembler is replaced (open, close, stop): a
    /// result started before is dropped, never applied to another file or session.
    private(set) var generation = 0
    /// QA #626 INFO-1: what the list's view state is keyed by (block ids restart at 0 per file).
    struct ViewIdentity: Hashable { let key: AgentSessionKey?; let generation: Int }
    var viewIdentity: ViewIdentity { ViewIdentity(key: source?.key, generation: generation) }
    /// One read in flight per generation; a poll asked for meanwhile runs after it.
    private(set) var busy = false
    private var pollAgain = false

    // Seams.
    var now: () -> Date = Date.init
    var makeWatch: (String, @escaping @MainActor () -> Void) -> AnyObject? = { TranscriptWatch(path: $0, onChange: $1) }
    var pageBytes: UInt64 = 1 << 20
    var maxBlocks = 2_000
    var tickInterval: TimeInterval = 2
    /// #821 (QA #657 r3 INFO-5): a poll with new lines re-reads the task store at most this often.
    var storeRefresh: TimeInterval = 5
    private var lastStoreRead: Date?
    /// #821: where Claude Code keeps the session's tasks (tests point it at a temp dir).
    var taskStoreDirectory: (AgentTranscriptSource) -> URL? = AgentTaskStore.directory
    private(set) var watchArms = 0
    /// #1632: publish() runs; a poll that read nothing adds none. #2364: a run sends to SwiftUI only what changed.
    private(set) var publishes = 0

    var counts: [String: TierCounts] { assembler.counts() }
    var latestVersion: String? { assembler.latestVersion }
    var parseErrors: [String] { assembler.parseErrors }

    /// Rule 6: follow dch's mapping. Never guesses a path.
    func update(_ s: AgentTranscriptSource) {
        let old = source
        source = s
        // Another session: never keep (or keep polling) the previous one's transcript.
        if let old, old.key != s.key {
            close()
            nullSince = nil
            showAnyway = false
            todosOpen = false
        }
        defer { syncAsk() }
        if !Self.dchSupportsMapping(s.dchVersion) {
            close()
        } else if let path = s.transcriptPath, !path.isEmpty, s.sessionId != nil {
            nullSince = nil
            // /clear and resume rotate the id (and the file): a new conversation.
            if path != tail?.path || s.sessionId != old?.sessionId { open(path) }
        } else if nullSince == nil {
            nullSince = now()   // keep the last view for now; evaluate() decides
        }
        evaluate()
    }

    nonisolated static func dchSupportsMapping(_ v: String) -> Bool {
        let p = DchCommand.masterVersion(v)
        return !p.isEmpty && DchCommand.isAtLeast(p, minimumDch)
    }

    /// The view appeared: tail and watch. Nothing runs before this or after `stop`.
    func start() {
        guard !running else { return }
        running = true
        // #831 B1 (11.2): after `suspend()`, one catch-up poll from the kept offset, never the last-page re-read.
        if suspended { suspended = false; poll() } else if let path = tail?.path { open(path) }
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // #1632: a backstop beside the kqueue watch (staleness is minutes): let macOS coalesce the wakeup
        timer?.tolerance = tickInterval / 2
    }

    /// The view closed: stop the watch and timer and free the blocks (per-session
    /// memory is zero while closed; reopening re-reads only the last page). A read
    /// still in flight is dropped when it lands.
    func stop() {
        running = false
        suspended = false
        timer?.invalidate()
        timer = nil
        watch = nil
        if let path = tail?.path { tail = TranscriptTail(path: path, pageBytes: pageBytes) }
        assembler = fresh()
        bump()
        publish()
    }

    /// #831 B1 (11.2, 4.4 M1): the watch and the timer stop and the blocks and the tail offset stay (an Ended pane's
    /// kept blocks, a zoomed-away pane). No IO until `start()`; `stop()` frees them as before. A read in flight lands.
    func suspend() {
        guard running else { return }
        running = false
        suspended = true
        timer?.invalidate()
        timer = nil
        watch = nil
        syncAsk()   // not running: no pending ask or plan (nothing answers an ended pane)
    }

    /// #831 B1 (4.4 (b)): an Ended pane's kept model goes: stopped and forgotten (no tail, no source), so the next
    /// session under the name starts fresh even before dch maps its transcript (no `start()` on the kept tail).
    func drop() {
        stop()
        close()
        source = nil
        nullSince = nil   // as a change of session in `update(_:)`
        showAnyway = false
        todosOpen = false
        evaluate()
    }

    /// Timer / test hook: catch up on the file and re-check null grace and staleness.
    func tick() {
        guard running else { return }
        if watch == nil, let path = tail?.path { arm(path) }
        poll()
    }

    /// Reads and decodes the next chunk off main, then applies it on main.
    func poll() {
        guard running, let t = tail else { evaluate(); return }
        guard !busy else { pollAgain = true; return }
        busy = true
        let gen = generation, pageBytes = pageBytes
        let store = source.flatMap { $0.transcriptPath == t.path ? taskStoreDirectory($0) : nil }
        let due = lastStoreRead.map { now().timeIntervalSince($0) >= storeRefresh } ?? true
        let job = TranscriptHandoff(value: (t, assembler, fresh()))
        offMain { [weak self] in
            let r = Self.read(job.value.0, into: job.value.1, fresh: job.value.2, pageBytes: pageBytes, store: store, storeDue: due)
            Self.onMain { self?.finishPoll(r, gen) }
        }
    }

    struct PollResult {
        var tail: TranscriptTail
        var assembler: TranscriptAssembler
        /// nil: unchanged (two reopens in a row).
        var missing: Bool?
        var grew = false
        /// Replaced or shrunk: the watch re-arms on the new file.
        var reopened = false
        var more = false
        /// The task store was read.
        var readStore = false
    }

    /// The IO half of `poll`: no main-actor state, only the values handed in.
    nonisolated static func read(_ t0: TranscriptTail, into a0: TranscriptAssembler, fresh: TranscriptAssembler,
                                 pageBytes: UInt64, store: URL? = nil, storeDue: Bool = false) -> TranscriptHandoff<PollResult> {
        var r = PollResult(tail: t0, assembler: a0)
        var reopens = 0
        loop: while true {
            switch r.tail.poll() {
            case .missing:
                r.missing = true
                break loop
            case .reopened:
                // Rule 6: inode change or shrink → start over on the same path.
                reopens += 1
                r.reopened = true
                r.assembler = fresh
                r.tail = TranscriptTail(path: r.tail.path, pageBytes: pageBytes)
                if reopens > 1 { break loop }
            case .lines(let lines, let more):
                r.missing = false
                r.grew = !lines.isEmpty
                for l in lines {
                    r.assembler.add(TranscriptDecoder.decode(l), source: l.range)
                    // #2699: PR links from the lines this read holds, in the last PRLinks.windowBytes it reached only
                    // (an opening read starts a page back): what sessions.get reads from the file's end.
                    if case .line(let d, let range) = l, r.tail.offset <= range.upperBound
                        || r.tail.offset - range.upperBound <= UInt64(PRLinks.windowBytes) {
                        r.assembler.notePRLinks(d)
                    }
                }
                r.more = more
                break loop
            }
        }
        // #821: on the first read and when list events came in (Claude Code writes the store before
        // the result line), and on new lines at most every `storeRefresh` (tasks changed with no
        // list call in this transcript). ponytail: about 90 µs a task file, so not every tick; a
        // change while the file is quiet shows with its next lines.
        if let store, !r.assembler.storeRead || r.assembler.todoSerial != a0.todoSerial || (r.grew && storeDue) {
            r.assembler.setTaskStore(AgentTaskStore.read(store))
            r.readStore = true
        }
        r.assembler.fromStart = r.tail.earliestLoaded == 0
        r.assembler.refreshOutline()   // #1633: off main, and only what this read changed
        return TranscriptHandoff(value: r)
    }

    private func finishPoll(_ h: TranscriptHandoff<PollResult>, _ gen: Int) {
        guard gen == generation else { return }
        busy = false
        let r = h.value
        tail = r.tail
        assembler = r.assembler
        if r.reopened { watch = nil }
        if let m = r.missing { missing = m }
        if r.grew { lastGrowth = now() }
        if r.readStore { lastStoreRead = now() }
        if running, watch == nil, !missing { arm(r.tail.path) }
        // #1632: an idle tick (no lines, same file, no store read) changed no block: only the mode is re-checked,
        // so a quiet pane never re-sends its blocks and outline to SwiftUI every tick
        if r.grew || r.reopened || r.readStore { publish() } else { syncAsk(); evaluate() }
        // #1635: the canary counts what this read already decoded; it opens no file of its own
        if let v = assembler.latestVersion { TranscriptCanary.runIfNew(version: v, decoded: assembler) }
        if r.more || pollAgain {
            pollAgain = false
            poll()
        }
    }

    /// Lazy expand: the full text of a capped clip, re-read from its line off main.
    /// QA #626 INFO-1: a result landing after the session or file changed (a new
    /// generation) is dropped, never shown under another session's block.
    func fullText(_ c: Clip) async -> String? {
        guard c.capped, let r = c.source, let t = tail else { return nil }
        let run = offMain, gen = generation
        let text = await withCheckedContinuation { k in
            run { k.resume(returning: t.read(r).flatMap { TranscriptDecoder.fullText(line: $0, clip: c) }) }
        }
        return gen == generation ? text : nil
    }

    /// Runs `f` on main: inline when already there (the inline test seam), else queued.
    nonisolated static func onMain(_ f: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated { f() } }
        else { DispatchQueue.main.async { MainActor.assumeIsolated { f() } } }
    }

    // MARK: private

    private func fresh() -> TranscriptAssembler {
        var a = TranscriptAssembler()
        a.maxBlocks = maxBlocks
        return a
    }

    private func bump() {
        generation += 1
        busy = false
        pollAgain = false
    }

    private func open(_ path: String) {
        bump()
        suspended = false
        assembler = fresh()
        tail = TranscriptTail(path: path, pageBytes: pageBytes)
        missing = false
        lastGrowth = now()
        watch = nil
        publish()
        if running { poll() }
    }

    private func close() {
        bump()
        suspended = false
        tail = nil
        watch = nil
        missing = false
        assembler = fresh()
        publish()
    }

    private func arm(_ path: String) {
        guard running else { return }
        watchArms += 1
        watch = makeWatch(path) { [weak self] in self?.poll() }
    }

    private func publish() {
        let perfOp = Perf.begin("transcript.publish")   // #2359: measurement only
        defer { Perf.end("transcript.publish", perfOp) }
        publishes += 1
        // #2364 (stalls R5): every @Published write sends objectWillChange even when equal, and each send re-runs the
        // pane views that observe this model. Write only what changed, so a poll whose lines changed nothing shown
        // (hidden entries, an equal task store) sends nothing. Array == is O(1) on an unchanged buffer (the assembler
        // copies on write) and on a change of count.
        let b = assembler.blocks
        if b != blocks { blocks = b }
        // #1354: the outline also sees the asides (peer prompts) at or after the first loaded block; the view never does.
        // #1633: the read folded them in off main; an unchanged outline is the same buffer, so the compare is O(1).
        let c = assembler.outline.chapters
        if c != chapters { chapters = c }
        let h = assembler.hiddenTotal
        if h != hiddenCount { hiddenCount = h }
        let w = assembler.cwd
        if w != cwd { cwd = w }
        let t = assembler.todos
        if t != todos { todos = t }
        if t == nil, todosOpen { todosOpen = false }
        let p = assembler.toolPending
        if p != toolPending { toolPending = p }
        // #2699: the open session's transcript PR links, for the X-ray PRs tab when dch has none on record.
        let links = assembler.prLinks
        // Another session always comes through close() (a fresh, empty assembler), so the key moves only with [] links.
        if links != prLinks {
            prLinks = links
            TranscriptPRLinks.shared.set(self, key: source?.key, links)
        }
        syncAsk()
        let o = (tail?.earliestLoaded ?? 0) > 0 || assembler.dropped > 0
        if o != olderAvailable { olderAvailable = o }
        let n = assembler.latestVersion.map(ClaudeCodeCompat.isNewer) == true ? ClaudeCodeCompat.newerBanner : nil
        if n != banner { banner = n }
        evaluate()
    }

    /// The pending AskUserQuestion counts only while the current source maps to the
    /// open file: another session, a missing mapping or a stopped view has none, so a
    /// question form is never cross-checked against a question it was not asked.
    private func syncAsk() {
        let mapped = running && tail != nil && source?.transcriptPath == tail?.path
        let ask = mapped ? assembler.pendingAsk : nil, plan = mapped ? assembler.pendingPlan : nil
        if ask != pendingAsk { pendingAsk = ask }
        if plan != pendingPlan { pendingPlan = plan }
    }

    private func evaluate() {
        let m = Self.mode(source: source, hasView: tail != nil, nullSince: nullSince, missing: missing,
                          live: assembler.liveCounts(), lastGrowth: lastGrowth, toolPending: assembler.toolPending,
                          now: now())
        if m != mode { mode = m }
    }

    /// #2002 (gap 6): the reason on a Codex session, which dch maps to no transcript.
    nonisolated static let codexNoTranscript = "Codex sessions have no transcript view here; open X-ray for its chapters"

    /// Rules 5 and 6 as one pure decision.
    nonisolated static func mode(source: AgentTranscriptSource?, hasView: Bool, nullSince: Date?, missing: Bool,
                     live: TierCounts, lastGrowth: Date?, toolPending: Bool, now: Date) -> AgentWindowMode {
        guard let s = source else { return .terminalFirst("No session selected") }
        guard dchSupportsMapping(s.dchVersion) else {
            return .terminalFirst(s.dchVersion.isEmpty ? "This dch cannot name the transcript (needs 1.30.0)"
                                                      : "dch \(s.dchVersion) cannot name the transcript (needs 1.30.0)")
        }
        if let since = nullSince {
            if hasView && now.timeIntervalSince(since) < nullGrace { return .waiting("Waiting for the next turn") }
            return .terminalFirst(s.codex ? codexNoTranscript : "No transcript matched this session")
        }
        if missing { return .terminalFirst("The transcript file is missing") }
        let simplified = live.degraded + live.failed
        if live.visible >= healthMinBlocks, Double(simplified) / Double(live.visible) >= healthThreshold {
            return .terminalFirst("Most entries show simplified (\(simplified * 100 / live.visible)%): "
                                  + "this transcript format is not recognized")
        }
        if s.dchState == "working", !toolPending, let g = lastGrowth, now.timeIntervalSince(g) > staleAfter {
            return .terminalFirst("The transcript stopped updating while the agent works")
        }
        return .conversation
    }
}

// MARK: - Canary (rule 11)

/// When a new Claude Code version first shows up, log the tier counts of what the pane decoded so far
/// (numbers and the version only, never content) for QA.
/// #1635: no second pass over the file. The counts cover the loaded window (the tail's last page and any older pages
/// loaded): the version is the newest one in the file, so its lines are at the end, inside that window.
enum TranscriptCanary {
    static let log = EngineHost.current.log.logger(category: "agent-window-compat")
    /// Serial and utility: the counts walk and the log line never run on main; tests drain it with `sync`.
    static let queue = DispatchQueue(label: "eu.illegible.prosper.transcript-canary", qos: .utility)
    @MainActor private static var logged: Set<String> = []

    /// The logged line: counts for `v` (else all versions) and the tested range.
    static func line(version v: String, _ counts: [String: TierCounts]) -> String {
        let c = counts[v] ?? counts.values.reduce(TierCounts(), +)
        return "claude-code \(v)\(ClaudeCodeCompat.isNewer(v) ? " (newer than tested)" : ""): "
            + "specific=\(c.specific) generic=\(c.generic) degraded=\(c.degraded) failed=\(c.failed) hidden=\(c.hidden) "
            + "tested=\(ClaudeCodeCompat.lower)-\(ClaudeCodeCompat.upper)"
    }

    /// Once per version per process: counts `decoded` on `queue` (#797 (a): never on main) and hands the line to
    /// `emit` there. On main only the set check and a copy-on-write copy of the assembler. False when this version was
    /// already logged or is not a version.
    @MainActor @discardableResult
    static func runIfNew(version: String, decoded: TranscriptAssembler, queue: DispatchQueue = TranscriptCanary.queue,
                         emit: @escaping @Sendable (String) -> Void = { TranscriptCanary.log.notice("\($0, privacy: .public)") })
        -> Bool {
        let v = ClaudeCodeCompat.sanitized(version)
        guard v != "unknown", !logged.contains(v) else { return false }
        logged.insert(v)
        let a = TranscriptHandoff(value: decoded)
        queue.async { emit(line(version: v, a.value.counts())) }
        return true
    }

    @MainActor static func resetForTests() { logged = [] }
}
