import Foundation
import ProsperDCH
import ProsperEngineKernel
import SwiftUI

// #3291: X-ray's Agents and Shells of a session of another Mac: listed, the text of an open row, Stop and the switch of its
// view, all over `dch --host H`. Asked only while one of the two tabs is in sight. A path in that Mac's answer names a file
// THERE: every one is dropped where the answer is decoded (XrayFarWire.row), so nothing here can open this Mac's.

// MARK: What is sent and read

enum XrayFarWire {
    /// The first dch of this Mac with `--host H --ls-json`, with the two actions, and with --tail.
    static let listMinimum = [1, 306, 0], actMinimum = [1, 307, 0], tailMinimum = [1, 310, 0]
    /// dch sends the last 64 KiB; as JSON one byte is six at most, and its envelope.
    static let tailBytes = 6 * (64 << 10) + 4096

    /// dch's rule for an id: 1 to 63 of A-Za-z0-9._- and no leading "-". "main" is the session's own view, never an id.
    static func idOK(_ id: String) -> Bool {
        (1...63).contains(id.utf8.count) && id != "main" && id.utf8.first != 0x2d && id.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) || [0x2d, 0x2e, 0x5f].contains($0)
        }
    }

    /// What one list said of one session.
    struct Row: Equatable, Sendable {
        /// Under the far key (AgentSidebar.key), with what the two tabs draw and nothing else: no path of its Mac.
        let session: AgentSession
        /// false: its dch says nothing of shells, so none listed is not "none".
        let shells: Bool
    }

    enum Problem: Equatable, Sendable { case silent, unreadable, large, old, gone }

    /// 4 and 7: not reached, or cut off; -1: no answer in time.
    static func unreached(_ status: Int32) -> Bool { [4, 7, -1].contains(status) }

    /// The one row of `target` in a whole list, or why there is none. Nothing of another session is kept.
    static func row(_ status: Int32, _ out: Data, of target: XrayTarget) -> Result<Row, ProblemError> {
        if unreached(status) { return .failure(.init(.silent)) }
        if status == 6 { return .failure(.init(.old)) }
        if status == DchCommand.overCap { return .failure(.init(.large)) }
        guard status == 0, let host = target.host, let rows = DchListMapping.followRows(out) else { return .failure(.init(.unreadable)) }
        guard let r = rows.first(where: { $0.name == target.session }) else { return .failure(.init(.gone)) }
        let all = DchListMapping.session(r, dir: "@" + host)
        let shells = all.shells.map { var sh = $0; sh.output = nil; return sh }
        // Its activity moves with each output: left out, so no redraw for it.
        let s = AgentSession(key: all.key, alias: "", activity: 0, state: all.state, agents: 0, version: all.version,
                             subagents: all.subagents, viewing: all.viewing, shells: shells, agent: all.agent)
        return .success(Row(session: s, shells: r.shells != nil))
    }

    struct ProblemError: Error, Equatable, Sendable {
        let problem: Problem
        init(_ p: Problem) { problem = p }
    }

    /// One `--tail … --json` answer.
    enum Tail: Equatable, Sendable { case text(String, cut: Bool), none, silent, old }

    static func tail(_ status: Int32, _ out: Data) -> Tail {
        if unreached(status) { return .silent }
        if status == 6 { return .old }
        guard let o = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any], DchSubagent.jsonBool(o["ok"]) == true,
              let text = o["text"] as? String else { return .none }
        return .text(text, cut: DchSubagent.jsonBool(o["cut"]) ?? false)
    }
}

// MARK: The calls

/// The reads of the other Macs' lists and tails: one at a time for each Mac, in the order asked, whoever asks. Two that ask
/// the same while it waits get the one answer.
@MainActor
final class XrayFarMacs {
    /// A variable for rows alone.
    static var shared = XrayFarMacs()
    /// Off the main thread: what an answer says; what it returns runs on the main one.
    typealias Reader = @Sendable (_ status: Int32, _ out: Data) -> @MainActor @Sendable () -> Void
    typealias Run = @Sendable (_ child: XrayChild, _ dch: String, _ args: [String], _ timeout: TimeInterval, _ max: Int) -> (status: Int32, out: Data)

    nonisolated static let process: Run = { child, dch, args, timeout, max in
        guard !child.isCancelled else { return (-1, Data()) }
        return XrayReader.runBounded(child, dch, args, DchCommand.listEnv(dir: DchCommand.defaultSocketDir), timeout: timeout, outputLimit: max)
    }
    /// None under XCTest.
    var run: Run = { child, dch, args, timeout, max in
        NSClassFromString("XCTestCase") == nil ? XrayFarMacs.process(child, dch, args, timeout, max) : (-1, Data())
    }
    /// #3285: `process`, with the standard error after what it printed: there dch says that a text was dropped.
    nonisolated static let processWithErrors: Run = { child, dch, args, timeout, max in
        let env = DchCommand.listEnv(dir: DchCommand.defaultSocketDir)
        return DchCommand.bounded(timeout) { onPid, onExit in
            let r = DchCommand.runCapturingBoth(args: args, env: env, path: dch, onPid: onPid, onExit: onExit,
                                                outputLimit: (max, DchCommand.sigkill))
            return (r.status, r.out + Data(r.err.utf8))
        } ?? (-1, Data())
    }
    /// None under XCTest.
    var runWithErrors: Run = { child, dch, args, timeout, max in
        NSClassFromString("XCTestCase") == nil ? XrayFarMacs.processWithErrors(child, dch, args, timeout, max) : (-1, Data())
    }
    /// Runs a read off the main thread and what it returns on it; rows hold it back.
    var offMain: (_ work: @escaping @Sendable () -> @MainActor @Sendable () -> Void) -> Void = { work in
        DispatchQueue.global(qos: .utility).async {
            let done = work()
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }
    /// One wait; its `stop` ends it. Rows fire it themselves.
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> XrayFarWait = { s, go in
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(s), tolerance: .seconds(s / 10))
            if !Task.isCancelled { go() }
        }
        return XrayFarWait { task.cancel() }
    }

    /// A place in the line; `cancel`: its reader is never told, and a call nobody waits for any more is ended.
    final class Ticket {
        fileprivate weak var job: Job?
        fileprivate weak var macs: XrayFarMacs?
        fileprivate init(_ job: Job, _ macs: XrayFarMacs) { (self.job, self.macs) = (job, macs) }
        @MainActor func cancel() {
            guard let job else { return }
            job.readers[ObjectIdentifier(self)] = nil
            if job.readers.isEmpty { macs?.drop(job) }
        }
    }

    /// Touched on the main thread alone; `child` locks for itself.
    fileprivate final class Job: @unchecked Sendable {
        let dch: String, args: [String], max: Int, limit: TimeInterval, child = XrayChild()
        var readers: [ObjectIdentifier: Reader] = [:]
        init(_ dch: String, _ args: [String], _ max: Int, _ limit: TimeInterval) {
            (self.dch, self.args, self.max, self.limit) = (dch, args, max, limit)
        }
    }
    private var waiting: [String: [Job]] = [:]
    private var running: [String: Job] = [:]

    /// `limit`: how long the call may take once it runs (#3340: a file's read has its own).
    func ask(_ host: String, dch: String, _ verb: [String], max: Int, limit: TimeInterval = DchCommand.remoteTimeout,
             _ read: @escaping Reader) -> Ticket {
        let args = ["--host", host] + verb
        let job = waiting[host]?.first { $0.dch == dch && $0.args == args } ?? {
            let j = Job(dch, args, max, limit)
            waiting[host, default: []].append(j)
            return j
        }()
        let t = Ticket(job, self)
        job.readers[ObjectIdentifier(t)] = read
        next(host)
        return t
    }

    private func drop(_ job: Job) {
        for (h, jobs) in waiting where jobs.contains(where: { $0 === job }) { waiting[h] = jobs.filter { $0 !== job } }
        job.child.cancel()   // its place is free only once it ended
    }

    private func next(_ host: String) {
        guard running[host] == nil, let job = waiting[host]?.first else { return }
        waiting[host]?.removeFirst()
        if waiting[host]?.isEmpty == true { waiting[host] = nil }
        running[host] = job
        let readers = job.readers, run = run
        let (dch, args, max, limit, child) = (job.dch, job.args, job.max, job.limit, job.child)
        offMain { [weak self] in
            let r = run(child, dch, args, limit, max)
            let said = child.isCancelled ? [:] : readers.mapValues { $0(r.status, r.out) }
            return {
                self?.running[host] = nil
                for (id, tell) in said where job.readers[id] != nil { tell() }
                self?.next(host)
            }
        }
    }

    /// An action: at once, beside a read; never ended half way by anything but its limit.
    /// `errors`: what it said on its standard error is in `out` too.
    func act(dch: String, _ args: [String], timeout: TimeInterval, max: Int = 64 << 10, errors: Bool = false) async -> (status: Int32, out: Data) {
        let run = errors ? runWithErrors : run
        return await Task.detached(priority: .utility) { run(XrayChild(), dch, args, timeout, max) }.value
    }
}

/// A wait that can be stopped.
@MainActor final class XrayFarWait {
    private let end: () -> Void
    init(_ end: @escaping () -> Void) { self.end = end }
    func stop() { end() }
}

// MARK: One panel's list

/// What the two tabs draw.
struct XrayFarShown: Equatable {
    /// Why there are no rows, in words; `what`: "Subagents" or "Shells".
    enum Why: Equatable {
        case silent, unreadable, gone, old, oldHere(String), shim, unsaid
        func words(_ what: String) -> String {
            switch self {
            case .silent: "\(what) are not known: that Mac does not answer."
            case .unreadable: "\(what) are not known: that Mac's answer could not be read."
            case .gone: "\(what) are not known: that Mac no longer lists this session."
            case .old: "Update Prosper or dch on that Mac to see them here."
            case .oldHere(let needs): "\(what) of another Mac are not known here: this Mac \(needs)."
            case .shim: "\(what) of another Mac are \(AgentIsland.shimRefusal)."
            case .unsaid: "\(what) are not reported for this session."
            }
        }
    }
    var session: AgentSession?
    var why = Why.unsaid
    /// What was, not what is: no ink of now and nothing to press.
    var quiet = false
    var acts = false
    var loading = false
}

/// The Agents and Shells of one panel's session on its Mac: asked while a tab of theirs is in sight (`show`, `hide`), at a
/// list of the window with other counts, and `every` seconds after the last answer.
@MainActor
final class XrayFarList: ObservableObject {
    static let every: TimeInterval = 10
    let target: XrayTarget
    @Published private(set) var row: XrayFarWire.Row?
    @Published private(set) var problem: XrayFarWire.Problem?
    /// The dch there has no --tail: said once, not asked again in this panel.
    @Published var tailOld = false
    /// It asks now, or will by itself. Published, so the view looks again once it can.
    @Published private(set) var on = false
    private(set) weak var window: AgentWindowModel?
    var macs = XrayFarMacs.shared
    private var views = 0, seen: [Int?] = [], again = false
    private var ticket: XrayFarMacs.Ticket?, wait: XrayFarWait?

    init(_ target: XrayTarget) { self.target = target }

    /// What makes it ask, as the window's last publish has it.
    struct Look: Equatable { let can: Bool, on: Bool, counts: [Int?] }
    func look(_ m: AgentWindowModel) -> Look {
        let r = m.farNow(target)
        return Look(can: can(m), on: on, counts: [r?.agents, r?.shells])
    }

    /// Refused for good in this panel: a dch too old there, or an answer too large to read.
    private var refused: Bool { problem == .old || problem == .large }
    private func can(_ m: AgentWindowModel) -> Bool {
        guard m.visible, !refused, let r = m.farNow(target), !r.stale else { return false }
        return here(m, XrayFarWire.listMinimum) == nil
    }
    /// Why this Mac's dch cannot ask another.
    private func here(_ m: AgentWindowModel, _ minimum: [Int]) -> XrayFarShown.Why? {
        if m.store?.shim != nil || m.backendShim() != nil { return .shim }
        return DchCommand.gate(m.store?.controlDch, masters: [], minimum: minimum).refusal.map { .oldHere($0) }
    }

    func show(_ m: AgentWindowModel) {
        views += 1
        guard views == 1 else { return }
        window = m
        looked(look(m))
    }

    func hide() {
        views -= 1
        guard views == 0 else { return }
        rest()
        (row, seen) = (nil, [])
        if !refused { problem = nil }
    }

    func looked(_ l: Look) {
        guard views > 0 else { return }
        guard l.can else { return rest() }
        let news = !on || l.counts != seen
        seen = l.counts
        if news { ask() }
    }

    /// The window was shown or hidden.
    func turned() { if let m = window { looked(look(m)) } }

    /// The texts of the open rows, which rest and wake with the list.
    let tails = NSHashTable<XrayFarTail>.weakObjects()

    /// Nothing runs and nothing waits.
    private func rest() {
        ticket?.cancel(); wait?.stop()
        (ticket, wait, again) = (nil, nil, false)
        for t in tails.allObjects { t.pause() }
        if on { on = false }
    }

    /// Asks now; while a call is out, once more after it.
    func ask() {
        guard views > 0 else { return }
        guard ticket == nil else { again = true; return }
        guard let m = window, can(m), let host = target.host, let dch = m.store?.controlDch?.path else { return rest() }
        wait?.stop()
        wait = nil
        let target = target
        ticket = macs.ask(host, dch: dch, ["--ls-json"], max: XrayPanels.maxReadBytes) { [weak self] status, out in
            let r = XrayFarWire.row(status, out, of: target)
            return { self?.took(r) }
        }
        if !on {
            on = true
            for t in tails.allObjects { t.ask() }
        }
    }

    private func took(_ r: Result<XrayFarWire.Row, XrayFarWire.ProblemError>) {
        ticket = nil
        switch r {
        case .success(let new):
            if row != new { row = new }
            if problem != nil { problem = nil }
        case .failure(let e):
            if problem != e.problem { problem = e.problem }
            if [.gone, .old, .large].contains(e.problem), row != nil { row = nil }
        }
        if refused { return rest() }
        if again { again = false; return ask() }
        wait = macs.after(Self.every) { [weak self] in self?.ask() }
    }

    // MARK: Drawn

    func shown(_ m: AgentWindowModel, _ tab: XrayBottomTab) -> XrayFarShown {
        var s = XrayFarShown()
        guard let r = m.farNow(target) else { s.why = .gone; return s }
        if let why = here(m, XrayFarWire.listMinimum) { s.why = why; return s }
        s.quiet = r.stale || problem != nil
        guard let row else {
            switch problem {
            case nil: (s.why, s.loading) = (.silent, !r.stale)
            case .silent: s.why = .silent
            case .unreadable, .large: s.why = .unreadable
            case .old: s.why = .old
            case .gone: s.why = .gone
            }
            return s
        }
        guard tab == .shells ? row.shells : row.session.subagents != nil else { return s }
        let none = tab == .shells ? row.session.shells.isEmpty : row.session.subagents?.contains(where: \.live) != true
        if s.quiet, none { s.why = .silent; return s }   // "none" is said of now alone
        s.session = row.session
        s.acts = !s.quiet && here(m, XrayFarWire.actMinimum) == nil && AgentWindowModel.farName(target.session) == nil
        return s
    }

    /// The tab's number: its rows once they are read, else what the window's own list says of the session.
    func count(_ m: AgentWindowModel, _ tab: XrayBottomTab) -> Int? {
        if let s = shown(m, tab).session { return XrayBottomTitles.count(tab, s) }
        guard let r = m.farNow(target), !r.stale, row == nil else { return nil }
        return tab == .shells ? r.shells : r.agents
    }

    /// The words for a press on what the last answer no longer lists; nil: it does, or the session itself is not listed.
    func gone(shell id: String) -> String? {
        guard window?.farNow(target) != nil else { return nil }   // the model says so
        return row?.session.shells.contains { $0.id == id } == true ? nil : AgentWindowModel.stopShellWords["no_shell"]
    }
    func gone(agent id: String?) -> String? {
        guard window?.farNow(target) != nil else { return nil }
        guard let s = row?.session else { return AgentWindowModel.stopShellWords["no_session"] }
        return id == nil || s.subagents?.contains { $0.id == id && $0.live } == true ? nil : "the agent already ended"
    }
}

/// The two tabs of a session of another Mac.
struct XrayFarSession: View {
    @ObservedObject var model: AgentWindowModel
    @ObservedObject var list: XrayFarList
    let tab: XrayBottomTab

    var body: some View {
        let s = list.shown(model, tab), now = model.now()
        ZStack {
            if s.loading { ProsperLoadingPane(text: XrayPanelModel.reading, xray: true) }
            else if tab == .shells { XrayBottomShells(far: s, now: now).equatable() }
            else { XrayBottomAgents(far: s, now: now).equatable() }
        }
        .onAppear { list.show(model) }
        .onDisappear { list.hide() }
        .onChange(of: list.look(model)) { _, l in list.looked(l) }
    }
}

/// The two tabs' titles, with a local one's number and words.
struct XrayFarSessionTitle<Content: View>: View {
    @ObservedObject var model: AgentWindowModel
    @ObservedObject var list: XrayFarList
    let tab: XrayBottomTab
    @ViewBuilder let content: (String, String, Bool) -> Content

    var body: some View {
        let _ = XrayBottomTitles.probe?(tab.rawValue)
        let n = list.count(model, tab), loading = n == nil && list.on && list.shown(model, tab).loading
        content(XrayBottomTitles.title(tab, count: n), XrayBottomTitles.spoken(tab, count: n, loading: loading), loading)
    }
}

extension XrayBottomLine {
    /// What was: quiet, and nothing to press or open.
    var still: XrayBottomLine {
        var l = quieted
        (l.shell, l.agent) = (nil, nil)
        return l
    }
}

extension XrayBottomAgents {
    init(far s: XrayFarShown, now: TimeInterval) {
        let l = XrayBottomAgents(s.session, now: now)
        lines = l.lines?.map { line in
            if s.quiet { return line.still }
            var line = line
            if !s.acts || line.agent?.id.map(XrayFarWire.idOK) == false { line.agent = nil }
            return line
        }
        (finished, main, mainSlot) = (l.finished, s.acts ? l.main : nil, l.mainSlot)
        unknownText = s.why.words("Subagents")
    }
}

extension XrayBottomShells {
    init(far s: XrayFarShown, now: TimeInterval) {
        lines = XrayBottomShells(s.session, now: now).lines?.map { line in
            if s.quiet { return line.still }
            var line = line
            line.shell = line.shell.map { sh in
                XrayShellRef(key: sh.key, id: sh.id.flatMap { XrayFarWire.idOK($0) ? $0 : nil }, output: nil, command: sh.command, stops: s.acts)
            }
            return line
        }
        unknownText = s.why.words("Shells")
    }
}

// MARK: The text of an open row

/// An open row's text, asked when it opens and `every` seconds after each answer while it is open and its list may ask.
@MainActor
final class XrayFarTail: ObservableObject {
    static let every: TimeInterval = 5
    static let silent = "That Mac does not answer", old = "Update Prosper or dch on that Mac to see its output here"
    /// nil: the first answer is on its way.
    @Published private(set) var text: String?
    let id: String?, agent: Bool
    private weak var list: XrayFarList?
    private var lines: [String]?, open = false
    private var ticket: XrayFarMacs.Ticket?, wait: XrayFarWait?

    init(_ list: XrayFarList?, id: String?, agent: Bool) { (self.list, self.id, self.agent) = (list, id, agent) }

    func start() {
        open = true
        list?.tails.add(self)
        ask()
    }
    func stop() {
        open = false
        list?.tails.remove(self)
        pause()
    }
    func pause() {
        ticket?.cancel(); wait?.stop()
        (ticket, wait) = (nil, nil)
    }

    func ask() {
        guard open, ticket == nil else { return }
        wait?.stop()
        wait = nil
        guard let list, let id, XrayFarWire.idOK(id), let m = list.window else { return put(XrayShellTail.unavailable) }
        guard !list.tailOld else { return put(Self.old) }
        guard list.on else { return }   // the list wakes it
        guard case .success(let c) = m.farCall(list.target, minimum: XrayFarWire.tailMinimum) else { return put(XrayShellTail.unavailable) }
        let agent = agent
        ticket = list.macs.ask(c.host, dch: c.dch, ["--tail", c.name, agent ? "--agent" : "--shell", id, "--json"],
                               max: XrayFarWire.tailBytes) { [weak self] status, out in
            let t = XrayFarWire.tail(status, out)
            var shown: String?, read: XrayAgentTail.Tail?
            if case let .text(s, cut) = t {
                if agent { read = XrayAgentTail.of((Array(s.utf8), cut)) } else { shown = XrayShellTail.text(Array(s.utf8.suffix(XrayShellTail.maxBytes))) }
            }
            return { [shown, read] in self?.took(t, shown, read) }
        }
    }

    private func took(_ t: XrayFarWire.Tail, _ shown: String?, _ read: XrayAgentTail.Tail?) {
        ticket = nil
        switch t {
        case .text:
            if agent {
                lines = XrayAgentTail.shown(read, before: lines)
                put(lines.map { $0.isEmpty ? XrayAgentTail.empty : $0.joined(separator: "\n") } ?? XrayShellTail.unavailable)
            } else {
                put(shown.map { $0.isEmpty ? XrayShellTail.empty : $0 } ?? XrayShellTail.unavailable)
            }
        case .none: put(XrayShellTail.unavailable)
        case .silent: if text == nil { put(Self.silent) }   // what was read stays
        case .old:
            list?.tailOld = true
            return put(Self.old)
        }
        guard let macs = list?.macs else { return }
        wait = macs.after(Self.every) { [weak self] in self?.ask() }
    }

    private func put(_ s: String) { if text != s { text = s } }
    /// Words about it, not its text.
    var plain: Bool { [XrayShellTail.unavailable, Self.silent, Self.old].contains(text) }
}

struct XrayFarText: View {
    @StateObject private var m: XrayFarTail
    init(_ open: XrayBottomOpener?, id: String?, agent: Bool) {
        _m = StateObject(wrappedValue: XrayFarTail(open?.panel?.farList, id: id, agent: agent))
    }

    var body: some View {
        Group {
            if let text = m.text {
                if m.plain {
                    Text(verbatim: text).font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary)
                } else {
                    Text(verbatim: text).font(.system(size: sz(XrayText.small), design: .monospaced)).foregroundStyle(XrayInk.textPrimary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                XrayLoadingLine(text: XrayPanelModel.reading)
            }
        }
        .onAppear { m.start() }
        .onDisappear { m.stop() }
    }
}

// MARK: Stop, and the switch of its view

extension AgentWindowModel {
    struct FarCall: Equatable { let dch: String, host: String, name: String }
    struct FarRefusal: Error, Equatable { let words: String }

    nonisolated static let farOld = "Prosper or dch on that Mac is too old", farSilence = "That Mac did not answer: it may have been done"

    /// Why no verb can name session `name` of another Mac.
    nonisolated static func farName(_ name: String) -> String? {
        if name.utf8.contains(0x3a) { return AgentRemoteActions.colonReason }
        return AgentSidebar.remoteOK(name) && AgentIsland.passable(name) ? nil : "not a session dch can name"
    }

    /// `t` as its Mac lists it now, and the dch that asks it: the session of that Mac alone.
    func farCall(_ t: XrayTarget?, minimum: [Int]) -> Result<FarCall, FarRefusal> {
        Self.farCall(farNow(t), shim: backendShim() != nil || store?.shim != nil, dch: store?.controlDch, minimum: minimum)
    }

    /// #3285: the same for a caller with no window (the island): `r` as its Mac lists it now, nil when it does not.
    static func farCall(_ r: AgentSidebar.Remote?, shim: Bool, dch: DchCommand.Binary?, minimum: [Int]) -> Result<FarCall, FarRefusal> {
        func no(_ s: String) -> Result<FarCall, FarRefusal> { .failure(FarRefusal(words: s)) }
        guard !shim else { return no(AgentIsland.shimRefusal) }
        guard let r else { return no(stopShellWords["no_session"] ?? "") }
        guard !r.stale else { return no("that Mac does not answer") }
        if let why = farName(r.name) { return no(why) }
        guard AgentSidebar.remoteOK(r.host) else { return no("not a session dch can name") }
        switch DchCommand.gate(dch, masters: [], minimum: minimum) {
        case .refused(let why): return no(why)
        case .ok(let path): return .success(FarCall(dch: path, host: r.host, name: r.name))
        }
    }

    /// stopShell of a session of another Mac.
    func farStopShell(_ key: AgentSessionKey, id: String) async -> String? {
        guard XrayFarWire.idOK(id) else { return "not a shell dch can name" }
        switch farCall(XrayTarget.of(key: key), minimum: XrayFarWire.actMinimum) {
        case .failure(let why): return why.words
        case .success(let c):
            let r = await XrayFarMacs.shared.act(dch: c.dch, ["--host", c.host, "--stop-shell", c.name, id, "--json"],
                                                 timeout: Self.stopShellTimeout + AgentRemoteActions.linkSlack)
            if XrayFarWire.unreached(r.status) { return Self.stopShellNoAnswer }   // XrayShellStop.far has its words
            return r.status == 6 ? Self.farOld : Self.stopShellReason(r.out)
        }
    }

    /// viewAgent of a session of another Mac.
    func farViewAgent(_ key: AgentSessionKey, id: String?) async -> XrayAgentView {
        if let id { guard XrayFarWire.idOK(id) else { return .refused("not an agent dch can name") } }
        switch farCall(XrayTarget.of(key: key), minimum: XrayFarWire.actMinimum) {
        case .failure(let why): return .refused(why.words)
        case .success(let c):
            let target = id ?? "main"
            let r = await XrayFarMacs.shared.act(dch: c.dch, ["--host", c.host, "--view-agent", c.name, target, "--json"],
                                                 timeout: Self.viewAgentTimeout + AgentRemoteActions.linkSlack)
            if XrayFarWire.unreached(r.status) { return .unanswered }
            return r.status == 6 ? .refused(Self.farOld) : Self.viewAgentResult(r.out, target: target)
        }
    }
}
