import Darwin
import Foundation
import os
import ProsperEngineKernel

// #1561 (Phase H, X-R b): the warm `dch --xray host:name --requests --json` connection (dch README v1.99.0:1278-1323,
// dch.1 :2567). A remote pane's --json, --ref, --chapter and --clear reads go to the host as NDJSON requests on one
// child, one at a time, instead of one dch per read. --tasks, --memory and the follow stay cold spawns: dch takes
// only the request forms there. #1611: --search (with --scope) is one since dch 1.110.0 (#501), sent warm from there on.
// #2388 (dch #847, 1.274.0; README v1.277.0:1522-1565): a LOCAL target's read forms go to one resident
// `dch --xray --requests --json` reader per window and socket dir (XrayLocalReader): no session in the dial, the session
// is argv[0] of each ask, up to 8 asks at once, answers out of order (routed by req). Below 1.274.0, a failed dial, a
// ready line that is not local:true, an ask refused or lost: the cold one-shot, as before.

// #2695 (docs/prosper-as-library.md section 3 step 5, phase 5c3): the readers are ProsperDCH's: the child port, the
// warm line, the local reader, the product's child over pipes and the request forms. XrayRequests (the window's
// router: XrayTarget, XrayPanels.probed, the Agents window's hide and close) stays in ProsperApp and forwards.

/// #2695: what an X-ray read shares with the panel that asks it, ProsperDCH's so the readers need no ProsperApp type.
package enum XrayReads {
    /// The most stdout one X-ray read keeps (16 MiB): XrayChapters.maxBytes and XrayPanels.maxReadBytes, the same value
    /// (XrayReadersTargetTests pins it). Past it a read is DchCommand.overCap.
    package static let maxBytes = 16 << 20
    /// #2519: bound true around a read that serves a tab's first fill (XrayPanels.firstFill is this one TaskLocal): its
    /// ask ("xray.ask.<kind>") is timed. Every other read is not.
    package static let firstFill = TaskLocal<Bool>(wrappedValue: false)
    /// #2870: bound true around a read that fills a tab the person is looking at: its ask is the first of those waiting
    /// for the local reader (XrayLocalReader.rank).
    package static let shown = TaskLocal<Bool>(wrappedValue: false)
    /// #2870: this read is the first fill of a tab on screen: a person waits for it.
    package static var urgent: Bool { firstFill.get() && shown.get() }
    /// #2870: what a person waits for reads at .userInitiated (a busy Mac keeps .utility threads back, and on its slow
    /// cores); everything else, every poll, at .utility.
    package static func qos(_ urgent: Bool) -> DispatchQoS.QoSClass { urgent ? .userInitiated : .utility }
}

/// The window's spawn of a `--requests` child (XrayRequestSpawn); nil: it did not start.
package typealias XrayRequestSpawn = @Sendable (_ path: String, _ args: [String], _ env: [String: String]) -> (any XrayRequestChild)?

/// The `--requests` child: one NDJSON line out, one line in. The product's is XrayRequestProcess; rows put a fake.
package protocol XrayRequestChild: AnyObject, Sendable {
    /// One line to dch's stdin (the newline included). After closeInput: dropped.
    func write(_ line: Data)
    /// The next stdout line, newline stripped; nil at the end of output.
    func nextLine() async -> Data?
    /// End of stdin: dch closes the connection and exits 0; a request running then ends `"why":"cancel"`.
    func closeInput()
    /// A dial that never answered: the child is ended.
    func terminate()
    /// #2870: a person waits for its next lines (XrayReads.urgent), or no longer: their reading is raised, or not.
    func raise(_ on: Bool)
}

extension XrayRequestChild {
    package func raise(_ on: Bool) {}
}

/// The request forms: what a warm line or the local reader takes (XrayRequests forwards each).
package enum XrayRequestForms {
    /// #2388: the local dch that takes `--xray --requests --json` with no session (dch #847).
    package static let localDch = [1, 274, 0]
    /// #2391 (dch #886, 1.280.0): the local dch whose reader puts "kept_ms" on a kept answer's end line, so one without
    /// it is fresh (an older dch never sends the key: below this, every answer may be kept, as before).
    package static let keptDch = [1, 280, 0]

    /// dch's request forms (README v1.99.0:1287-1289): the flags after `--xray <name>`, for --json alone, --ref,
    /// --chapter and --clear; nil for anything else (it runs cold).
    /// #1611 (README v1.110.0:1299-1302): with `search` (the local dch is 1.110.0+), `--search <text> [--scope <s>] --json` too.
    /// #1625 (README v1.113.0:1304): with `since` (the local dch is 1.113.0+), `--since <time> --json` too.
    package static func form(_ args: [String], name: String, search: Bool = false, since: Bool = false) -> [String]? {
        // #3281: either beginning of the argv (XrayTarget.head)
        guard let s = XrayTarget.split(args), s.name == name else { return nil }
        let rest = s.rest
        switch rest.first {
        case "--json": return rest == ["--json"] ? rest : nil
        case "--ref", "--chapter", "--clear": return rest
        case "--search":
            guard search, rest.last == "--json", rest.count == 3 || (rest.count == 5 && rest.dropFirst(2).first == "--scope") else { return nil }
            return rest
        case "--since": return since && rest.count == 3 && rest.last == "--json" ? rest : nil
        default: return nil
        }
    }

    /// #2388: the local reader's ask forms (README v1.277.0:1527-1532): what follows `dch --xray`, the session first,
    /// for the snapshot (`<n> --json` alone) and --tasks, --memory, --schedules, --questions, --ref, --search, --since,
    /// --chapter, --prompts, --refs ending in --json; nil (cold) for anything else (--follow, --clear, --answer, ...).
    /// `stdin` (XrayTarget.viaStdin's "-" form): the text goes in place of the "-" right after the flag (an ask is not in
    /// ps), only as one line not starting with "-"; else nil (cold, with its stdin, as before).
    package static let localForms: Set<String> = ["--tasks", "--memory", "--schedules", "--questions", "--ref", "--search",
                                                      "--since", "--chapter", "--prompts", "--refs"]
    package static func localForm(_ args: [String], name: String, stdin: Data? = nil) -> [String]? {
        guard args.count >= 3, args.first == "--xray", args.dropFirst().first == name, args.last == "--json" else { return nil }
        var rest = Array(args.dropFirst())   // the session, then the flags
        guard let flag = rest.dropFirst().first else { return nil }
        if flag == "--json" { return rest.count == 2 && stdin == nil ? rest : nil }
        guard localForms.contains(flag),
              !rest.dropFirst().contains(where: { ["--follow", "--clear", "--answer", "--requests"].contains($0) }) else { return nil }
        guard let stdin else { return rest }
        guard rest.count >= 4, rest[2] == "-", rest.filter({ $0 == "-" }).count == 1,
              let s = String(data: stdin, encoding: .utf8), s.hasSuffix("\n") else { return nil }
        let text = String(s.dropLast())
        guard !text.isEmpty, !text.hasPrefix("-"), !text.contains(where: \.isNewline) else { return nil }
        rest[2] = text
        return rest
    }

    /// #2519: an ask's perf op, "xray.ask.<kind>" (written to its end line routed back), by its form's flag: the one after
    /// the session (local reader) or the first (a remote line). `--json` alone is the chapters snapshot (chaptersArgs);
    /// the other kinds as the forms name them; anything else "xray.ask.other".
    package static func askOp(_ flag: String?) -> StaticString {
        switch flag {
        case "--json": return "xray.ask.chapters"
        case "--tasks": return "xray.ask.tasks"
        case "--memory": return "xray.ask.memory"
        case "--questions": return "xray.ask.questions"
        case "--schedules": return "xray.ask.schedules"
        case "--ref": return "xray.ask.ref"
        case "--search": return "xray.ask.search"
        case "--since": return "xray.ask.since"
        case "--chapter": return "xray.ask.chapter"
        case "--prompts": return "xray.ask.prompts"
        case "--refs": return "xray.ask.refs"
        case "--clear": return "xray.ask.clear"
        default: return "xray.ask.other"
        }
    }
}

/// One target's connection: requests one at a time (dch answers a second one `busy`), each with a fresh N.
package actor XrayRequestLine {
    let name: String
    private let spawn: XrayRequestSpawn
    private var child: (any XrayRequestChild)?
    private var dialled: [String]?   // #3281: `child`'s head
    private var n: Int32 = 0
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Each start that failed (dch's ready-line exit, 6 / 7 / 4; -1: no process or no line): that request ran cold.
    private(set) var startFailures: [Int32] = []
    /// A request with no end line by then gets {"cancel":N} (DchCommand.remoteTimeout, as a cold read is bounded).
    let timeout: TimeInterval

    package init(name: String, spawn: @escaping XrayRequestSpawn, timeout: TimeInterval = DchCommand.remoteTimeout) {
        (self.name, self.spawn, self.timeout) = (name, spawn, timeout)
    }

    /// One request (`argv`: the flags after `--xray <name>`). nil: run it cold (the dial failed, or dch said busy).
    /// #3281: `head`: the beginning of that argv (XrayTarget.head; nil: `--xray <name>`), which the dial is made with.
    package func request(_ path: String, _ argv: [String], _ env: [String: String], head: [String]? = nil) async -> (status: Int32, out: Data)? {
        let turn = busy && XrayReads.firstFill.get() ? Perf.begin("xray.ask.turn") : nil   // #2870: as XrayLocalReader's
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { return (-1, Data()) }
        if let turn { Perf.end("xray.ask.turn", turn) }
        guard let child = await dial(path, env, head ?? ["--xray", name]) else { return Task.isCancelled ? (-1, Data()) : nil }
        n = n == Int32.max ? 1 : n + 1   // dch takes 1...2147483647
        let id = n
        guard let req = Self.line(["req": Int(id), "argv": argv]) else { return nil }
        let op = XrayRequestForms.askOp(argv.first)   // #2519: written to its end line, a first fill's only
        let sp = XrayReads.firstFill.get() ? Perf.begin(op) : nil
        child.raise(XrayReads.urgent)   // #2870: up to its end line
        defer { child.raise(false) }
        child.write(req)
        let ns = UInt64(max(0, timeout) * 1e9)
        let watchdog = Task { try? await Task.sleep(nanoseconds: ns); if !Task.isCancelled { child.write(Self.cancel(id)) } }
        defer { watchdog.cancel() }
        return await withTaskCancellationHandler { await answer(child, id, op, sp) } onCancel: { child.write(Self.cancel(id)) }
    }

    /// Stdin EOF: dch exits 0; the next request dials again.
    package func close() {
        child?.closeInput()
        child = nil
    }

    /// #3281: a child dialled with another head (this Mac's dch became newer) may hold this Mac's namesake: it is closed,
    /// never asked again.
    private func dial(_ path: String, _ env: [String: String], _ head: [String]) async -> (any XrayRequestChild)? {
        if dialled != head { close() }
        if let child { return child }
        let sp = Perf.begin("xray.reader.start")   // #2519
        guard let c = spawn(path, head + ["--requests", "--json"], env) else {
            startFailures.append(-1)
            return nil
        }
        if XrayReads.urgent { c.raise(true) }   // #2870
        let ns = UInt64(max(0, timeout) * 1e9)   // a dial that hangs is ended, as a cold read's timeout
        let watchdog = Task { try? await Task.sleep(nanoseconds: ns); if !Task.isCancelled { c.terminate() } }
        let first = await withTaskCancellationHandler { await c.nextLine() } onCancel: { c.terminate() }
        watchdog.cancel()
        if first != nil { Perf.end("xray.reader.start", sp) }   // #2519: the spawn to its first line (none: no op)
        let o = first.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        guard o?["ready"] is [String: Any] else {   // {"schema":1,"exit":E,...}: 6 no xray, 7 unreachable, 4 refused
            startFailures.append((o?["exit"] as? Int).map { Int32(clamping: $0) } ?? -1)
            c.closeInput()
            c.terminate()
            return nil
        }
        (child, dialled) = (c, head)
        return c
    }

    /// Request `id`'s lines up to its end line; other requests' lines (a late one, `"req":null`) are skipped.
    /// #2519: `op` (begun at a first fill's write; nil: not timed) ends at that end line; a request with none (dch went
    /// away) records nothing.
    private func answer(_ child: any XrayRequestChild, _ id: Int32, _ name: StaticString, _ op: PerfOp?) async -> (status: Int32, out: Data)? {
        var out = Data(), over = false
        while let raw = await child.nextLine() {
            guard let o = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                  (o["req"] as? Int) == Int(id) else { continue }
            if let l = o["line"] {
                guard !over else { continue }
                let bytes = (l as? String).map { Data($0.utf8) }
                    ?? (JSONSerialization.isValidJSONObject(l) ? try? JSONSerialization.data(withJSONObject: l) : nil) ?? Data()
                // the read's byte cap, checked before the append (XrayReads.maxBytes, as runBounded's outputLimit)
                if bytes.count >= XrayReads.maxBytes - out.count {
                    over = true
                    child.write(Self.cancel(id))
                    continue
                }
                out.append(bytes)
                out.append(0x0A)
            } else if o.keys.contains("exit") {
                if let op { Perf.end(name, op) }
                return Self.status(exit: o["exit"] as? Int ?? -1, why: o["why"] as? String, over: over, out: out)
            }
        }
        if self.child === child { self.child = nil }   // dch went away (or a line past maxLine): the next request dials again
        child.closeInput()
        child.terminate()
        return (-1, Data())
    }

    /// The end line to today's statuses: `cap` (or Prosper's own cap) -> DchCommand.overCap; `cancel` and `timeout`
    /// -> -1 (a cancelled or timed-out read); `lost` -> 7 (host unreachable); `busy` -> nil (run cold); else the
    /// host's exit (null 0..., `refused` 1, 4, 6; `refused` 2 -> nil, cold).
    static func status(exit e: Int, why: String?, over: Bool, out: Data) -> (status: Int32, out: Data)? {
        if over || why == "cap" { return (DchCommand.overCap, Data()) }
        switch why {
        case "busy": return nil
        case "cancel", "timeout": return (-1, Data())
        case "lost": return (7, Data())
        case "refused" where e == 2: return nil   // R1611-b: dch's own refusal of this form (differs from the probed one): run cold
        default: return (Int32(clamping: e), out)
        }
    }

    static func cancel(_ id: Int32) -> Data { Data("{\"cancel\":\(id)}\n".utf8) }

    static func line(_ o: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(o), var d = try? JSONSerialization.data(withJSONObject: o) else { return nil }
        d.append(0x0A)
        return d
    }

    private func acquire() async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }   // busy passes to the next
    }
}

/// #2388: the window's local reader (`dch --xray --requests --json`, no session): asks at once, up to maxAsks, each
/// with a fresh N; one pump reads stdout and hands each line to its ask by `req` (answers come out of ask order).
/// #2870: dch's local reader takes no cancel (dch.c xr_requests_local): an ask given up here still runs there, in one of
/// its 8 places, and a 9th line waits unread in its stdin. So an ask keeps its slot until dch ends it (or `timeout`):
/// the asks past 8 wait here, where one given up is dropped unsent and a shown tab's goes first.
package actor XrayLocalReader {
    /// dch runs 8 asks at once (past that its stdin waits): the 9th waits here instead.
    static let maxAsks = 8
    /// dch's ask line cap (README v1.277.0:1534): a longer one would be refused; it runs cold without the round trip.
    static let maxAsk = 64 << 10
    private let spawn: XrayRequestSpawn
    private var child: (any XrayRequestChild)?
    private var dialing: Task<(any XrayRequestChild)?, Never>?
    /// A dial that failed (no process, no ready line, not local:true): every ask runs cold until the next hide or close.
    private(set) var failed = false
    private(set) var dials = 0
    /// close() bumps it: a dial that resumes into a newer one was closed meanwhile (a hide or close during the dial).
    private(set) var generation = 0
    /// #2389 (QA v1210 n1): asks that joined a dial already in flight (rows wait on it instead of sleeping).
    private(set) var joined = 0
    private var n: Int32 = 0
    package typealias Answer = (status: Int32, out: Data, kept: Bool)
    private struct Ask {
        let child: ObjectIdentifier
        var out = Data(), over = false
        /// nil (#2870): given up (cancelled); it holds its slot until dch ends it.
        var done: CheckedContinuation<Answer?, Never>?
        /// #2519: "xray.ask.<kind>", begun at a first fill's write (nil: not timed), ended at its end line (route); a
        /// timeout, cancel or loss: none.
        let name: StaticString
        var op: PerfOp?
        /// #2870: a shown tab's first fill (XrayReads.urgent): the reader reads raised until it ends or is given up.
        let urgent: Bool
        /// #2870: ends the ask, and frees its slot, at `timeout`; it outlives a cancel.
        let watchdog: Task<Void, Never>
    }
    private var asks: [Int32: Ask] = [:]
    private var running = 0
    /// #2870: an ask waiting for a slot; `go` false: it was cancelled first.
    private struct Waiter { let id: Int, rank: Int, go: CheckedContinuation<Bool, Never> }
    private var waiting: [Waiter] = []
    private var waiters = 0
    /// #2870: the asks waiting for a slot now (rows).
    var waitingCount: Int { waiting.count }
    /// An ask with no end line by then reads as a cold read's timeout (-1); its late lines are dropped.
    let timeout: TimeInterval

    package init(spawn: @escaping XrayRequestSpawn, timeout: TimeInterval = DchCommand.remoteTimeout) {
        (self.spawn, self.timeout) = (spawn, timeout)
    }

    /// One ask (`argv`: what follows `dch --xray`, the session first). nil: run it cold (no reader, refused, lost).
    /// #2391: `kept`: its end line carried "kept_ms" (dch answered from its cache); false for -1 (a timeout, a cancel).
    package func ask(_ path: String, _ argv: [String], _ env: [String: String]) async -> Answer? {
        guard !failed else { return nil }
        let flag = argv.dropFirst().first, timed = XrayReads.firstFill.get()   // #2519: the flag after the session
        // #2870: "xray.ask.turn": a first fill's wait for a slot, only when it waits (its "xray.ask.<kind>" begins at the write)
        let turn = timed && running >= Self.maxAsks ? Perf.begin("xray.ask.turn") : nil
        guard await acquire(Self.rank(flag, shown: XrayReads.shown.get(), first: timed)) else { return (-1, Data(), false) }
        var sent = false
        defer { if !sent { release() } }   // #2870: once sent, its slot goes with its end (finish)
        guard !Task.isCancelled else { return (-1, Data(), false) }
        if let turn { Perf.end("xray.ask.turn", turn) }
        let g = generation
        guard let c = await dial(path, env) else { return Task.isCancelled || generation != g ? (-1, Data(), false) : nil }
        guard !Task.isCancelled else { return (-1, Data(), false) }   // #2870: given up during the dial: never sent
        n = n == Int32.max ? 1 : n + 1   // dch takes 1...2147483647
        let id = n
        guard let line = XrayRequestLine.line(["req": Int(id), "argv": argv]), line.count <= Self.maxAsk else { return nil }
        let ns = UInt64(max(0, timeout) * 1e9)
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            if !Task.isCancelled { await self?.finish(id, (-1, Data(), false)) }
        }
        sent = true
        let name = XrayRequestForms.askOp(flag), urgent = XrayReads.urgent
        return await withTaskCancellationHandler {
            await withCheckedContinuation { k in
                asks[id] = Ask(child: ObjectIdentifier(c), done: k, name: name, op: timed ? Perf.begin(name) : nil, urgent: urgent, watchdog: watchdog)
                raise()
                c.write(line)
            }
        } onCancel: { Task { [weak self] in await self?.giveUp(id) } }
    }

    /// #2870: the ask's caller gets -1 now; dch goes on with it, so its slot stays taken until its end line, its
    /// reader's end or `timeout` (finish). On a reader already closed (a hide, then the panel's cancel) it frees it now.
    private func giveUp(_ id: Int32) {
        guard let a = asks[id], let done = a.done else { return }
        guard let child, ObjectIdentifier(child) == a.child else { return finish(id, (-1, Data(), false)) }
        asks[id]?.done = nil
        asks[id]?.op = nil   // a cancelled ask records nothing
        asks[id]?.out = Data()
        raise()
        done.resume(returning: (-1, Data(), false))
    }

    /// #2870: the reader's lines are read raised while a shown tab's first fill waits for one (one pump reads for all asks).
    private func raise() {
        guard let child else { return }
        let mine = ObjectIdentifier(child)
        child.raise(asks.values.contains { $0.urgent && $0.done != nil && $0.child == mine })
    }

    /// #2870: who goes first when a slot frees: a shown tab's ask, then every other first fill and whatever a person
    /// asked for (a ref, a search, a chapter), then the repeat polls.
    static func rank(_ flag: String?, shown: Bool, first: Bool) -> Int {
        if shown { return 2 }
        return first || !["--json", "--tasks", "--memory", "--questions", "--schedules"].contains(flag ?? "") ? 1 : 0
    }

    /// Stdin EOF: dch answers the asks running, then exits 0; the next ask dials again (a failed dial is forgotten).
    /// A dial in flight is closed too: it ends its fresh reader when it resumes (see dial) and its asks answer -1.
    package func close() {
        generation += 1
        child?.closeInput()
        child = nil
        dialing = nil
        failed = false
        for (id, a) in asks where a.done == nil { finish(id, nil) }   // #2870: the next reader has its own 8 places
    }

    private func dial(_ path: String, _ env: [String: String]) async -> (any XrayRequestChild)? {
        if let child { return child }
        let g = generation
        let t: Task<(any XrayRequestChild)?, Never>
        if let dialing { t = dialing; joined += 1 } else {
            let spawn = spawn, timeout = timeout, urgent = XrayReads.urgent
            // #2870: a shown tab's first fill waits for this start: its ready line is read raised (raise() below ends it)
            let start: XrayRequestSpawn = { let c = spawn($0, $1, $2); if urgent { c?.raise(true) }; return c }
            t = Task { await Self.open(start, path, env, timeout) }
            dialing = t
        }
        let c = await t.value
        guard generation == g else {   // closed during the dial: the fresh reader ends, no pump, no child
            c?.closeInput()
            c?.terminate()
            return nil
        }
        guard dialing == t else { return child }   // another ask that shared this dial already took it
        dialing = nil
        dials += 1
        guard let c else { failed = true; return nil }
        child = c
        raise()
        Task { [weak self] in
            while let raw = await c.nextLine() { await self?.route(raw) }
            await self?.lost(c)
        }
        return c
    }

    /// The dial: dch's ready line must be {"schema":1,"ready":{"local":true}} (an older dch's ready or exit line: nil).
    nonisolated static func open(_ spawn: XrayRequestSpawn, _ path: String, _ env: [String: String],
                                 _ timeout: TimeInterval) async -> (any XrayRequestChild)? {
        let start = Perf.begin("xray.reader.start")   // #2519: the spawn to its first line (none: no op)
        guard let c = spawn(path, ["--xray", "--requests", "--json"], env) else { return nil }
        let ns = UInt64(max(0, timeout) * 1e9)   // a dial that hangs is ended, as a cold read's timeout
        let watchdog = Task { try? await Task.sleep(nanoseconds: ns); if !Task.isCancelled { c.terminate() } }
        let first = await c.nextLine()
        watchdog.cancel()
        if first != nil { Perf.end("xray.reader.start", start) }
        let o = first.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        guard ((o?["ready"] as? [String: Any])?["local"] as? Bool) == true else {
            c.closeInput()
            c.terminate()
            return nil
        }
        return c
    }

    /// One stdout line to its ask: `line` appended under the read's byte cap, `exit` ends it; stderr, other or unknown
    /// N (a late answer, `"req":null`) and a line that is not one JSON object are dropped.
    private func route(_ raw: Data) {
        guard let o = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let r = o["req"] as? Int, r >= 1, r <= Int(Int32.max) else { return }   // checked before Int32()
        let id = Int32(r)
        guard var a = asks[id] else { return }
        if let l = o["line"] {
            guard !a.over, a.done != nil else { return }   // #2870: a given-up ask's lines are dropped
            let bytes = (l as? String).map { Data($0.utf8) }
                ?? (JSONSerialization.isValidJSONObject(l) ? try? JSONSerialization.data(withJSONObject: l) : nil) ?? Data()
            // the read's byte cap, checked before the append (XrayReads.maxBytes, as runBounded's outputLimit)
            if bytes.count >= XrayReads.maxBytes - a.out.count { a.over = true } else {
                a.out.append(bytes)
                a.out.append(0x0A)
            }
            asks[id] = a
        } else if o.keys.contains("exit") {
            if let op = a.op { Perf.end(a.name, op) }   // #2519: its end line is in
            finish(id, Self.status(exit: o["exit"] as? Int ?? -1, why: o["why"] as? String, kept: o.keys.contains("kept_ms"),
                                   over: a.over, out: a.out))
        }
    }

    /// The end line to today's statuses: over the cap (Prosper's or dch's `cap`) -> overCap; `cancel` and `timeout` ->
    /// -1; `refused` (dch's own refusal of the ask), `lost` and `busy` -> nil (cold, once); else the one-shot's exit.
    /// #2391 (dch #886, README v1.280.0): `kept`, the end line's "kept_ms" key (any value), goes up with the answer only.
    static func status(exit e: Int, why: String?, kept: Bool = false, over: Bool, out: Data) -> Answer? {
        if over || why == "cap" { return (DchCommand.overCap, Data(), kept) }
        switch why {
        case "refused", "lost", "busy": return nil
        case "cancel", "timeout": return (-1, Data(), kept)
        default: return (Int32(clamping: e), out, kept)
        }
    }

    private func finish(_ id: Int32, _ r: Answer?) {
        guard let a = asks.removeValue(forKey: id) else { return }
        a.watchdog.cancel()
        raise()
        a.done?.resume(returning: r)
        release()   // #2870: a sent ask's slot, once: here
    }

    /// The reader's stdout ended (dch went away, or a line past maxLine): its asks still out run cold; the next dials.
    private func lost(_ c: any XrayRequestChild) {
        if child === c { child = nil }
        c.closeInput()
        c.terminate()
        let mine = ObjectIdentifier(c)
        for (id, a) in asks where a.child == mine { finish(id, nil) }
    }

    /// false (#2870): cancelled while it waited, so it holds no slot.
    private func acquire(_ rank: Int) async -> Bool {
        if running < Self.maxAsks { running += 1; return true }
        waiters &+= 1   // an id only: wrapping is harmless
        let id = waiters
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append(Waiter(id: id, rank: rank, go: $0)) }
        } onCancel: { Task { [weak self] in await self?.leave(id) } }
    }

    /// #2870: a cancelled ask leaves the line (nothing to do when its slot came first: `ask` sees the cancel).
    private func leave(_ id: Int) {
        guard let k = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: k).go.resume(returning: false)
    }

    /// The slot passes to the next: #2870: the highest rank, the oldest of it.
    private func release() {
        guard let top = waiting.map(\.rank).max(), let k = waiting.firstIndex(where: { $0.rank == top }) else { running -= 1; return }
        waiting.remove(at: k).go.resume(returning: true)
    }
}

/// The product's child: dch with stdin and stdout pipes, stderr dropped (each request's stderr comes in its lines).
package final class XrayRequestProcess: XrayRequestChild, @unchecked Sendable {
    private let p: Process?, input: Pipe, output: Pipe, lock = NSLock()
    /// #2552: what terminate does when there is no process (rows: the fake dch's stdout ends, as dch's would).
    private let ended: (@Sendable () -> Void)?
    private var closed = false
    private var buf = Data(), scanned = 0
    /// One wrapped line at most: dch's 8 MiB line cap, or a 2.67 MiB string line escaped (6 bytes a byte at worst).
    static let maxLine = 20 << 20
    /// #2552: one read of dch's stdout at most.
    static let chunkSize = 1 << 16

    /// #2552: the child over its pipes (`input`: dch's stdin, `output`: its stdout). The product's has its process; rows
    /// build one over two Pipes with no process, the test playing dch on the other ends.
    init(input: Pipe, output: Pipe, process: Process? = nil, ended: (@Sendable () -> Void)? = nil) {
        (self.input, self.output, self.p, self.ended) = (input, output, process, ended)
    }

    package static func start(_ path: String, _ args: [String], _ env: [String: String]) -> XrayRequestProcess? {
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = env
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        return XrayRequestProcess(input: input, output: output, process: p)
    }

    package func write(_ line: Data) {
        lock.withLock {
            guard !closed else { return }
            try? input.fileHandleForWriting.write(contentsOf: line)   // SIGPIPE is ignored app-wide (AppDelegate)
        }
    }

    package func closeInput() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            try? input.fileHandleForWriting.close()
        }
    }

    package func terminate() {
        guard let p else { ended?(); return }
        if p.isRunning { p.terminate() }
    }

    package func nextLine() async -> Data? {
        await withCheckedContinuation { c in
            let up = priority.withLockUnchecked { $0.on }
            DispatchQueue.global(qos: XrayReads.qos(up)).async {
                self.priority.withLockUnchecked { $0.enter(raised: up) }
                let l = self.readLine()
                self.priority.withLockUnchecked { $0.leave() }
                c.resume(returning: l)
            }
        }
    }

    /// #2870: the reads' priority. A poll's read may stand in the pipe at .utility when a person's ask is written: that
    /// thread is raised where it stands (a QoS override), so its wake-up does not wait behind the Mac's other work.
    /// Its own lock: `lock` is held through a write that dch may leave standing.
    /// shortcut: a thread that began raised stays so until its line; only an ask given up leaves one waiting.
    package func raise(_ on: Bool) { priority.withLockUnchecked { $0.set(on) } }

    private let priority = OSAllocatedUnfairLock(uncheckedState: Priority())
    /// The thread in nextLine now (rows read its priority).
    var reader: pthread_t? { priority.withLockUnchecked { $0.thread } }

    private struct Priority {
        private(set) var on = false
        private(set) var thread: pthread_t?
        private var held: pthread_override_t?

        mutating func set(_ on: Bool) {
            self.on = on
            if on { lift() } else { drop() }
        }
        /// The reading thread: `raised`: its queue's QoS is .userInitiated already.
        mutating func enter(raised: Bool) {
            thread = pthread_self()
            if on, !raised { lift() }
        }
        /// Before the thread goes back to its pool: an override never outlives its line.
        mutating func leave() { drop(); thread = nil }
        private mutating func lift() {
            guard let thread, held == nil else { return }
            held = pthread_override_qos_class_start_np(thread, QOS_CLASS_USER_INITIATED, 0)
        }
        private mutating func drop() {
            if let held { pthread_override_qos_class_end_np(held) }
            held = nil
        }
    }

    /// Called by one reader at a time (XrayRequestLine holds its lock around every request).
    private func readLine() -> Data? {
        while true {
            if let i = buf[(buf.startIndex + scanned)...].firstIndex(of: 0x0A) {
                let l = Data(buf[..<i])
                buf = Data(buf[(i + 1)...])
                scanned = 0
                return l
            }
            scanned = buf.count
            guard buf.count <= Self.maxLine,
                  case let d = Self.chunk(output.fileHandleForReading.fileDescriptor), !d.isEmpty else { return nil }
            buf.append(d)
        }
    }

    /// #2552: what the pipe holds now, up to chunkSize, waiting only while it is empty; empty at its end or on an error.
    /// Not FileHandle.read(upToCount:): on a pipe that one returns only with the whole count or at EOF, so dch's ready
    /// line (36 bytes, written at once: dch.c xr_requests_local, remote.c rq_ready) sat unread until the dial's
    /// watchdog ended dch, DchCommand.remoteTimeout (10 s) later, and every reader then ran cold.
    static func chunk(_ fd: Int32) -> Data {
        var b = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let k = b.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if k > 0 { return Data(b.prefix(k)) }
            guard k < 0, errno == EINTR else { return Data() }
        }
    }
}
