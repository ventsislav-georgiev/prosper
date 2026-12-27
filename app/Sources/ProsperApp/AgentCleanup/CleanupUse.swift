import Darwin
import Foundation
import os
import ProsperDCH
import ProsperEngineKernel

/// #2908 (#2901, piece C2): the proof that something found by `CleanupFinder` is unused. IT ONLY READS, and it asks only
/// when the caller does: never on a timer, never by itself (dch holds the machine-wide questions lock while it reads).
/// A source that fails, is late or says a word not known here counts as in use. Names and paths are never logged.

// MARK: What agent sessions still need

enum CleanupUse {
    /// `--path-use` with the conversations that no session of dch holds, and `complete` false for every damaged file.
    static let needs = [1, 303, 1]
    static let quietFor: TimeInterval = 14 * 86_400

    /// Within the 14 days, the last second included. A date ahead of the clock is recent too.
    static func isRecent(_ date: Date, _ now: Date) -> Bool { now.timeIntervalSince(date) <= quietFor }

    /// dch's words: `cwd` a current folder, `shell` a background shell, `process` a program below the session, `named` in
    /// what somebody did or said, `listed` only in what a tool printed.
    enum How: String, Sendable { case cwd, shell, process, named, listed }

    /// One session and one way it is tied to a folder. The texts are from outside: show them through OutsideText.
    struct Finding: Hashable, Sendable {
        /// The folder asked about: the item, or the repository around a build folder.
        let folder: String
        let name: String
        let id: String?
        /// The subagent, when it is one's.
        let agent: String?
        /// false: ended, and it can be started again.
        let live: Bool
        let how: How
        var last: Date?
        /// Counts as in use. The rest is told, with its date, and speaks against nothing by itself.
        var blocks: Bool

        /// The same fact, to compare: a list a tool printed again has only another date (#2960).
        var fact: Finding {
            var f = self
            if how == .listed { f.last = nil }
            return f
        }
    }

    /// The conversations that worked in one folder and that no session of dch holds (#2971), taken together. `claude` or
    /// `codex` could go on with each, however old it is, and needs its folder for that.
    struct Outside: Hashable, Sendable {
        enum Agent: String, Sendable { case claude, codex }
        /// The folder asked about, as in `Finding`.
        let folder: String
        /// All of them; dch lists the 20 newest only.
        let count: Int
        /// Of the newest one.
        let agent: Agent
        let last: Date
        var blocks = true

        /// One per folder. The answer for each socket folder holds the same conversations, but for the few that a session
        /// of that socket holds: so the larger number and the newest date, never the sum.
        static func joined(_ all: [Outside]) -> [Outside] {
            all.reduce(into: []) { got, next in
                guard let i = got.firstIndex(where: { $0.folder == next.folder }) else { return got.append(next) }
                let old = got[i]
                got[i] = Outside(folder: old.folder, count: max(old.count, next.count),
                                 agent: next.last > old.last ? next.agent : old.agent, last: max(old.last, next.last),
                                 blocks: old.blocks || next.blocks)
            }
        }
    }

    /// Why there is no answer. Each one counts as in use.
    enum Unclear: Hashable, Sendable {
        case needsDch(String), notAsked, stopped, late, failed, unreadable, missing, twice, incomplete, future, contradiction
        case word(String)
        /// Process hands on a name that is not ASCII in decomposed form, and dch does not match the other form.
        case nameForm
        /// Below /System/Volumes/Data every folder has a second, shorter name. dch compares the text of a path, and which
        /// name a session used is not known.
        case dataPlace

        var words: String {
            switch self {
            case .needsDch(let v): "needs dch \(v) or newer"
            case .notAsked: "the sessions were not asked"
            case .stopped: "stopped before the answer"
            case .late: "dch was too slow"
            case .failed: "dch failed"
            case .unreadable: "dch's answer could not be read"
            case .missing: "dch gave no answer for this folder"
            case .twice: "dch answered twice for this folder"
            case .incomplete: "dch could not read everything"
            case .future: "a date lies in the future"
            case .contradiction: "dch's answer does not fit together"
            case .word(let w): "dch said something this version does not know: \(OutsideText.shown(w, max: 40))"
            case .nameForm: "dch may know this folder by another form of its name"
            case .dataPlace: "dch may know this folder without /System/Volumes/Data in front"
            }
        }
    }

    struct Answer: Equatable, Sendable {
        let findings: [Finding]
        let unclear: [Unclear]
        var outside: [Outside] = []
        var blocks: Bool { !unclear.isEmpty || findings.contains(where: \.blocks) || outside.contains(where: \.blocks) }

        static func no(_ why: Unclear) -> Answer { Answer(findings: [], unclear: [why]) }
        func and(_ other: Answer) -> Answer {
            Answer(findings: findings + other.findings, unclear: unclear + other.unclear.filter { !unclear.contains($0) },
                   outside: Outside.joined(outside + other.outside))
        }

        /// For the repository around a build folder (#2960): an ended session, and a conversation outside dch, needs its own
        /// folder to come back, not what was built beside it, so it is told only. One whose folder is the build folder is in
        /// that folder's own answer.
        var aroundABuildFolder: Answer {
            Answer(findings: findings.map { f in
                var f = f
                if f.how == .cwd, !f.live { f.blocks = false }
                return f
            }, unclear: unclear, outside: outside.map { o in
                var o = o
                o.blocks = false
                return o
            })
        }

        /// The findings to compare, each with how often it is there.
        var facts: [Finding: Int] { Dictionary(findings.map { ($0.fact, 1) }, uniquingKeysWith: +) }
        /// How many conversations each folder has, to compare. One that goes on has only another date.
        var counts: [String: Int] { Dictionary(outside.map { ($0.folder, $0.count) }, uniquingKeysWith: max) }
    }

    /// A key that is missing makes the answer unreadable; no conversations is said with an empty list and 0.
    private struct Row: Decodable {
        let path: String, use: String, by: [By], complete: Bool
        let conversations: [Conversation], conversations_total: Int
    }
    private struct By: Decodable { let name: String, id: String?, session: String, how: String, agent: String?, last: Int64? }
    private struct Conversation: Decodable { let agent: String, last: Int64 }

    /// Reads one answer of dch for the folders of that call.
    static func read(_ data: Data, for asked: [String], now: Date) -> [String: Answer] {
        guard let rows = try? JSONDecoder().decode([Row].self, from: data) else { return all(asked, .unreadable) }
        return Dictionary(asked.map { folder -> (String, Answer) in
            let own = rows.filter { $0.path.utf8.elementsEqual(folder.utf8) }
            guard let row = own.first else { return (folder, .no(.missing)) }
            return (folder, own.count > 1 ? .no(.twice) : answer(row, folder, now))
        }, uniquingKeysWith: { a, _ in a })
    }

    static func all(_ folders: [String], _ why: Unclear) -> [String: Answer] {
        Dictionary(folders.map { ($0, .no(why)) }, uniquingKeysWith: { a, _ in a })
    }

    private static func answer(_ row: Row, _ folder: String, _ now: Date) -> Answer {
        var findings: [Finding] = [], unclear: [Unclear] = []
        func no(_ why: Unclear) { if !unclear.contains(why) { unclear.append(why) } }
        for b in row.by {
            let last = b.last.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            if let last, last > now { no(.future) }
            guard let how = How(rawValue: b.how) else { no(.word(b.how)); continue }
            guard b.session == "live" || b.session == "revivable" else { no(.word(b.session)); continue }
            let live = b.session == "live"
            let blocks = switch how {
            case .cwd: true   // an ended session needs its folder to come back
            case .shell, .process: true
            case .named: live && (last.map { isRecent($0, now) } ?? true)
            case .listed: false
            }
            findings.append(Finding(folder: folder, name: b.name, id: b.id, agent: b.agent, live: live, how: how, last: last, blocks: blocks))
        }
        if !row.complete { no(.incomplete) }
        var newest: (agent: Outside.Agent, last: Date)?
        for c in row.conversations {
            let last = Date(timeIntervalSince1970: TimeInterval(c.last))
            if last > now { no(.future) }
            guard let agent = Outside.Agent(rawValue: c.agent) else { no(.word(c.agent)); continue }
            if newest.map({ last > $0.last }) ?? true { newest = (agent, last) }
        }
        let total = row.conversations_total
        if total < row.conversations.count || (total > 0 && row.conversations.isEmpty) { no(.contradiction) }
        // The word for the whole folder follows from the rows (dch's pu_print); where it does not, one of them is wrong.
        let users = row.by.filter { $0.how != "listed" }
        switch row.use {
        // These two come first in dch, so they say nothing about the conversations.
        case "live": if !users.contains(where: { $0.session == "live" }) { no(.contradiction) }
        case "revivable": if users.isEmpty || users.contains(where: { $0.session == "live" }) { no(.contradiction) }
        case "resumable": if !users.isEmpty || total < 1 { no(.contradiction) }
        case "listed": if row.by.isEmpty || !users.isEmpty || total > 0 { no(.contradiction) }
        case "none_seen": if !row.by.isEmpty || total > 0 { no(.contradiction) }
        case "unknown":
            no(.incomplete)
            if total > 0 { no(.contradiction) }
        default: no(.word(row.use))
        }
        // With a number that cannot be, the contradiction alone is told.
        let outside = total < 1 ? nil : newest.map { Outside(folder: folder, count: total, agent: $0.agent, last: $0.last) }
        return Answer(findings: findings, unclear: unclear, outside: outside.map { [$0] } ?? [])
    }
}

/// The question to dch: `dch --path-use --json --timeout <ms> <folder>...`.
struct CleanupDch: Sendable {
    enum Ran: Equatable, Sendable { case ended(Int32, Data), late, stopped }

    var binary: @Sendable () -> DchCommand.Binary? = { NSClassFromString("XCTestCase") == nil ? DchCommand.controlDch() : nil }
    /// The socket folders: dch answers for the sessions of one. Both of Prosper's count, whatever the list shows.
    var sockets: @Sendable () -> [String] = Self.ownSockets
    var milliseconds = 60_000
    /// Seconds of our own on top of dch's limit.
    var grace: TimeInterval = 10
    var run: @Sendable (_ path: String, _ args: [String], _ env: [String: String], _ limit: TimeInterval) async -> Ran = Self.start

    /// dch refuses more in one call.
    static let most = 64

    static let ownSockets: @Sendable () -> [String] = {
        let isolated = DchCommand.isolatedSocketDir, first = DchCommand.defaultSocketDir
        var st = stat()
        // dch would make the folder; where there is none, no session was ever in it.
        let none = lstat(isolated, &st) != 0 && errno == ENOENT
        return none || isolated == first ? [first] : [first, isolated]
    }

    /// One answer per folder, always. Off main; cancelling the task ends dch. One call after the other.
    func ask(_ folders: [String], now: @Sendable () -> Date) async -> [String: CleanupUse.Answer] {
        var all: [String: CleanupUse.Answer] = [:], asked: [String] = [], seen: Set<String> = []
        for f in folders where seen.insert(f).inserted {
            if !f.utf8.allSatisfy({ $0 < 0x80 }) { all[f] = .no(.nameForm) }
            else if ProcessFolders.isOnDataPlace(f) { all[f] = .no(.dataPlace) }
            else if !f.hasPrefix("/") || f == "/" { all[f] = .no(.notAsked) }   // one of these and dch refuses the whole call
            else { asked.append(f) }
        }
        guard !asked.isEmpty else { return all }
        let (binary, sockets) = (self.binary, self.sockets)
        let (dch, dirs) = await withCheckedContinuation { (c: CheckedContinuation<(DchCommand.Binary?, [String]), Never>) in
            DispatchQueue.global(qos: .utility).async {
                let b = binary()   // may run `dch --version`
                c.resume(returning: (b, b == nil ? [] : sockets()))
            }
        }
        guard let dch, DchCommand.isAtLeast(dch.version, CleanupUse.needs) else {
            let why = CleanupUse.Unclear.needsDch(DchCommand.versionString(CleanupUse.needs))
            return all.merging(CleanupUse.all(asked, why)) { a, _ in a }
        }
        var over: CleanupUse.Unclear?   // late or stopped once: the rest is not asked
        for dir in dirs {
            for i in stride(from: 0, to: asked.count, by: Self.most) {
                let part = Array(asked[i..<min(i + Self.most, asked.count)])
                if over == nil, Task.isCancelled { over = .stopped }
                let got: [String: CleanupUse.Answer]
                if let over { got = CleanupUse.all(part, over) } else {
                    let ran = await run(dch.path, ["--path-use", "--json", "--timeout", String(milliseconds)] + part,
                                        DchCommand.listEnv(dir: dir), TimeInterval(milliseconds) / 1000 + grace)
                    switch ran {
                    case _ where Task.isCancelled: over = .stopped
                    case .stopped: over = .stopped
                    case .late: over = .late
                    case .ended: break
                    }
                    if let over { got = CleanupUse.all(part, over) }
                    // The clock is read after the answer: what was said meanwhile is not in the future.
                    else if case .ended(0, let data) = ran { got = CleanupUse.read(data, for: part, now: now()) }
                    else { got = CleanupUse.all(part, .failed) }
                }
                all.merge(got) { $0.and($1) }
            }
        }
        for f in asked where all[f] == nil { all[f] = .no(.notAsked) }
        return all
    }

    /// The child of one call. It is ended by its own pid; dch starts no program of its own here.
    private final class Child: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t?, exited = false, stopped = false

        func stop() { lock.withLock { stopped = true; end() } }
        func started(_ p: pid_t) { lock.withLock { pid = p; if stopped { end() } } }
        func ended() { lock.withLock { exited = true } }
        var isStopped: Bool { lock.withLock { stopped } }
        private func end() { if let pid, !exited { DchCommand.sigkill(pid) } }
    }

    static let start: @Sendable (String, [String], [String: String], TimeInterval) async -> Ran = { path, args, env, limit in
        let child = Child()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                DispatchQueue.global(qos: .utility).async {
                    let got = DchCommand.bounded(limit) { onPid, onExit -> (Int32, Data) in
                        if child.isStopped { return (-1, Data()) }
                        let r = DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: { onPid($0); child.started($0) },
                                                            onExit: { child.ended(); onExit() },
                                                            outputLimit: (16 << 20, DchCommand.sigkill))
                        return (r.status, r.out)
                    }
                    c.resume(returning: child.isStopped ? .stopped : got.map { Ran.ended($0.0, $0.1) } ?? .late)
                }
            }
        } onCancel: {
            child.stop()
        }
    }
}

// MARK: The other sources

/// What running programs have open: #2959 answers it, through `CleanupPrograms`.
enum CleanupOpen: Equatable, Sendable {
    struct User: Hashable, Sendable {
        let pid: Int32
        /// From outside, "" when it cannot be told: show it through OutsideText.
        let program: String
        /// In words: "runs in it".
        let how: String
    }
    case free
    /// The first few, and how many there are.
    case used([User], count: Int)
    case cannotTell(String)
    /// Not known either, but it passes: new programs kept starting during the look, so a new try can have an answer.
    case keepsStarting
}

/// One pass over the programs.
struct CleanupOpened: Equatable, Sendable {
    /// A folder missing here counts as in use.
    var answers: [String: CleanupOpen] = [:]
    /// Open files of Apple's programs that this user may not see (see `ProcessFolders.Looked`).
    var passedOver = 0
}

protocol CleanupOpenFolders: Sendable {
    /// All folders in one pass.
    func look(for folders: [String]) async -> CleanupOpened
}

enum CleanupQuiet: Equatable, Sendable {
    case since(Date)
    case changed(Date)
    case cannotTell

    static func of(_ m: CleanupFinder.Measure?, now: Date) -> CleanupQuiet {
        guard let m, !m.atLeast, let last = m.lastChange else { return .cannotTell }
        return CleanupUse.isRecent(last, now) ? .changed(last) : .since(last)
    }
    var isQuiet: Bool { if case .since = self { true } else { false } }
}

/// What goes with the item (plan C4).
enum CleanupLost: Equatable, Sendable {
    /// Built files only; the next build takes longer.
    case built(CleanupBuild)
    /// Nothing that is not in git. The branch stays. `unsent`: its commits no server has, as far as this Mac knows; nil:
    /// git did not say.
    case workCopy(branch: String?, commit: String?, unsent: Int?)
}

// MARK: The verdict

/// All sources together, each with its answer. Made by `CleanupProof` alone, so nothing is offered that was not asked about.
struct CleanupVerdict: Equatable, Sendable {
    let judged: CleanupJudged
    let use: CleanupUse.Answer
    let open: CleanupOpen
    let quiet: CleanupQuiet
    let lost: CleanupLost
    /// How many open files the look at the programs passed over, to be told beside `open`. It is about this Mac, not about
    /// the item, and another number is no change.
    let passedOver: Int

    var item: CleanupItem { judged.item }
    var offered: Bool { judged.offered && !use.blocks && open == .free && quiet.isQuiet }

    enum Reason: Equatable, Sendable {
        case found(CleanupKept), session(CleanupUse.Finding), sessions(CleanupUse.Unclear), outside(CleanupUse.Outside)
        case open(CleanupOpen), quiet(CleanupQuiet)
        /// Only from `again`: the look no longer finds it, or it was stopped.
        case notFound, stopped
    }

    /// Why it is kept; empty when offered. What was kept by the finder was not asked about further.
    var why: [Reason] {
        guard item.keptSoFar.isEmpty else { return judged.kept.map(Reason.found) }
        return judged.kept.map(Reason.found) + use.unclear.map(Reason.sessions) + use.findings.filter(\.blocks).map(Reason.session)
            + use.outside.filter(\.blocks).map(Reason.outside)
            + (open == .free ? [] : [.open(open)]) + (quiet.isQuiet ? [] : [.quiet(quiet)])
    }

    enum Change: Hashable, Sendable { case folder, branch, commit, size, lastChange, lost, sessions, answer }

    /// The shown facts that are different now.
    func changes(since old: CleanupVerdict) -> [Change] {
        var all: [Change] = []
        if item.seen == nil || item.seen != old.item.seen || item.kind != old.item.kind || item.repository != old.item.repository { all.append(.folder) }
        if item.branch != old.item.branch { all.append(.branch) }
        if item.commit != old.item.commit { all.append(.commit) }
        if judged.measure?.bytes != old.judged.measure?.bytes { all.append(.size) }
        if quiet != old.quiet { all.append(.lastChange) }
        if lost != old.lost { all.append(.lost) }
        if use.facts != old.use.facts || use.counts != old.use.counts { all.append(.sessions) }
        if offered != old.offered { all.append(.answer) }
        return all
    }

    fileprivate init(_ judged: CleanupJudged, _ use: CleanupUse.Answer, _ open: CleanupOpen, _ quiet: CleanupQuiet, _ lost: CleanupLost,
                     passedOver: Int) {
        self.passedOver = passedOver
        self.judged = judged
        self.use = use
        self.open = open
        self.quiet = quiet
        self.lost = lost
    }
}

struct CleanupLooked: Equatable, Sendable {
    let verdicts: [CleanupVerdict]
    let skipped: [String: CleanupKept]
    /// Ended early: not every item is here, or not every one was asked about.
    let stopped: Bool
}

/// The answer right before somebody acts.
enum CleanupAgain: Equatable, Sendable {
    case offered(CleanupVerdict)
    /// Still nothing against it, but not what was shown: it needs a new yes.
    case changed([CleanupVerdict.Change], CleanupVerdict)
    case kept([CleanupVerdict.Reason])
}

/// Acts on nothing. Own it through `CleanupLook`: letting go ends the question and the git it is running.
struct CleanupProof: Sendable {
    var finder: CleanupFinder
    var dch = CleanupDch()
    var open: any CleanupOpenFolders = CleanupPrograms()
    var now: @Sendable () -> Date = { Date() }
    /// #2977: the dates of our own changes, out of the log. A log that cannot be read has none, nor has a test process.
    var ours: @Sendable (_ now: Date) -> CleanupOurs = { CleanupRecord.standard.read().ours(now: $0) }

    /// Everything the start folders lead to, asked about once. Nobody acts on this answer, only on that of `again`, so dch,
    /// which can be slow, is asked beside the programs and the files (#3081). `tell` hears what it is doing.
    func look(_ starts: [String], tell: @escaping CleanupProgress.Tell = { _ in }) async -> CleanupLooked {
        let found = await finder.find(starts, tell: tell), items = found.items
        let steps = CleanupSteps(of: items.filter(\.keptSoFar.isEmpty).count, tell)
        async let used = sessions(items, steps)
        let seen = await see(items, atOnce: finder.atOnce, steps)
        let verdicts = Self.verdicts(seen, await used)
        return CleanupLooked(verdicts: verdicts, skipped: found.skipped, stopped: found.stopped || Task.isCancelled)
    }

    /// One item, anew. `starts`: the folders of the sessions as they are now, those that led to the item among them. The
    /// slow question comes first, so the answers of git, of the programs and of the files are the fresh ones (plan C6):
    /// nothing runs beside it here.
    func again(_ shown: CleanupVerdict, starts: [String]) async -> CleanupAgain {
        let path = shown.item.path
        let used = await sessions([shown.item])
        let found = await finder.find(starts, only: path)
        guard !found.stopped, !Task.isCancelled else { return .kept([.stopped]) }
        guard let item = found.items.first(where: { $0.path.utf8.elementsEqual(path.utf8) }) else { return .kept([.notFound]) }
        let verdict = Self.verdicts(await see([item], atOnce: 1), used).first
        guard let verdict, !Task.isCancelled else { return .kept([.stopped]) }
        guard verdict.offered else { return .kept(verdict.why) }
        let changes = verdict.changes(since: shown)
        return changes.isEmpty ? .offered(verdict) : .changed(changes, verdict)
    }

    /// dch counts what is in a folder, not what is around it. A build folder belongs to the repository around it, so that
    /// one is asked about too. nil: no repository is there any more.
    static func folders(of item: CleanupItem) -> [String]? {
        guard case .build = item.kind else { return [item.path] }
        return CleanupFinder.holder((item.path as NSString).deletingLastPathComponent).map { [item.path, $0] }
    }

    private func sessions(_ items: [CleanupItem], _ steps: CleanupSteps? = nil) async -> [String: CleanupUse.Answer] {
        let used = await dch.ask(items.filter(\.keptSoFar.isEmpty).flatMap { Self.folders(of: $0) ?? [] }, now: now)
        steps?.sessionsKnown()
        return used
    }

    /// Every source but dch, for one item.
    private struct Seen: Sendable {
        let judged: CleanupJudged, open: CleanupOpen, quiet: CleanupQuiet, lost: CleanupLost, passedOver: Int
    }

    /// The programs first, then the items, each with git and then its walk; the answers in the order of `items`.
    private func see(_ items: [CleanupItem], atOnce: Int, _ steps: CleanupSteps? = nil) async -> [Seen] {
        let clear = items.filter(\.keptSoFar.isEmpty)
        let opened = clear.isEmpty || Task.isCancelled ? CleanupOpened() : await open.look(for: clear.map(\.path))
        steps?.programsSeen()
        let ours = clear.isEmpty ? CleanupOurs() : self.ours(now())   // read once for all of them
        let see: @Sendable (CleanupItem) async -> Seen = { item in
            let lost = await self.lost(item)
            let judged = await CleanupFinder.judge(item, ours: ours)   // the walk, so the last change is the last thing read
            return Seen(judged: judged, open: opened.answers[item.path] ?? .cannotTell("no answer about open files"),
                        quiet: CleanupQuiet.of(judged.measure, now: now()), lost: lost, passedOver: opened.passedOver)
        }
        var measured = await CleanupFew.each(clear, atOnce: atOnce, done: { steps?.measured($0) }, see)[...]
        var all: [Seen] = []
        for item in items {
            // One that is kept already takes no git and no walk.
            if item.keptSoFar.isEmpty { if let one = measured.popFirst() { all.append(one) } } else { all.append(await see(item)) }
        }
        return all
    }

    /// With dch's answers, which may have come after everything else.
    private static func verdicts(_ seen: [Seen], _ used: [String: CleanupUse.Answer]) -> [CleanupVerdict] {
        seen.map { one in
            let item = one.judged.item
            let asked = item.keptSoFar.isEmpty ? folders(of: item) ?? [] : []
            let answers = asked.map { used[$0] ?? .no(.notAsked) }
            // The first is the item itself; only a build folder has a second, the repository around it.
            let use = answers.first.map { first in answers.dropFirst().reduce(first) { $0.and($1.aroundABuildFolder) } } ?? .no(.notAsked)
            return CleanupVerdict(one.judged, use, one.open, one.quiet, one.lost, passedOver: one.passedOver)
        }
    }

    private func lost(_ item: CleanupItem) async -> CleanupLost {
        if case .build(let b) = item.kind { return .built(b) }
        var unsent: Int?
        if item.keptSoFar.isEmpty, let git = finder.git, let commit = item.commit.flatMap(CleanupCommit.init),
           case .ok(let d) = await git.ask(.unsent(commit), in: item.path) {
            unsent = Int(String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        return .workCopy(branch: item.branch, commit: item.commit, unsent: unsent)
    }
}
