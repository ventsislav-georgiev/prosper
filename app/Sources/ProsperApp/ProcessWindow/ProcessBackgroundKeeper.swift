import Combine
import Foundation
import ProsperEngineKernel
import StatsCore

/// #3168: the programs that the person wants in the background each time they start.
struct ProcessBackgroundRules: Equatable, Sendable {
    private var general = Set<ProcessNote.Key>()
    /// By path: only of these programs are the arguments read.
    private var exact: [ProcessNote.Key: Set<ProcessNote.Key>] = [:]

    init(_ notes: ProcessNotes = ProcessNotes()) {
        for note in notes.all where note.isAlwaysInBackground {
            if note.key.arguments == nil { general.insert(note.key) } else { exact[.init(path: note.key.path), default: []].insert(note.key) }
        }
    }
    var isEmpty: Bool { general.isEmpty && exact.isEmpty }

    /// `arguments`: nil: not known, and then no rule with arguments holds.
    func holds(_ path: String, _ arguments: () -> [String]?) -> Bool {
        let key = ProcessNote.Key(path: path)
        if general.contains(key) { return true }
        guard let exact = exact[key], let arguments = arguments() else { return false }
        return exact.contains(.init(path: path, arguments: arguments))
    }
}

/// All that the keeper asks of macOS.
struct ProcessBackgroundCalls: Sendable {
    var watch: ProcessStartCalls
    var user: UInt32 = geteuid()
    var start: @Sendable (pid_t) -> UInt64?
    var owner: @Sendable (pid_t) -> UInt32?
    var path: @Sendable (pid_t) -> String?
    var arguments: @Sendable (pid_t) -> [String]?
    /// Every process: only when a rule is changed.
    var table: @Sendable () -> [ProcessStanding]?
    var isInBackground: @Sendable (pid_t) -> Bool?
    /// Why no rule may be for this process.
    var refusal: @Sendable (_ pid: pid_t, _ path: String?) -> String?
    var set: @Sendable (_ on: Bool, _ pid: pid_t, _ start: UInt64) -> String?

    static let live = ProcessBackgroundCalls(
        watch: .live, start: { KillProcessSupport.startTime($0) }, owner: { KillProcessSupport.processOwner($0) },
        path: ProcessStanding.path, arguments: ProcessStanding.arguments, table: ProcessStanding.table,
        isInBackground: { KillProcessSupport.isInBackground($0) },
        refusal: { pid, path in
            KillProcessSupport.ruleRefusal(pid: pid, path: path, responsible: { LiveProcessFacts.responsiblePID(of: $0) },
                                           isOfMacOS: ProcessRowTraits.isOfMacOS, isOfProsper: isOfProsper)
        },
        set: { KillProcessSupport.setBackground($0, pid: $1, expectedStart: $2, responsible: { LiveProcessFacts.responsiblePID(of: $0) }) })

    @Sendable static func isOfProsper(_ path: String) -> Bool {
        path.contains("/Prosper.app/") || path.hasPrefix(Bundle.main.bundlePath + "/")
    }
}

/// The part off the main thread. Each set is made under the lock, after a last look at the rules and at what the person did by
/// hand: once `end` has returned, nothing is set any more. A path or an argument goes into no log.
final class ProcessBackgroundWork: @unchecked Sendable {
    private struct Process: Hashable { let pid: pid_t, start: UInt64 }
    private struct Hand { let isOn: Bool, edition: Int }
    /// More than this are looked through for ended ones.
    static let mostHands = 256

    let calls: ProcessBackgroundCalls
    private let lock = NSLock()
    // Under `lock`.
    private var rules = ProcessBackgroundRules(), edition = 0
    /// Another one at each begin and end: what was asked for before does nothing any more.
    private var run = 0
    /// What the person chose for one process. Never on disk.
    private var hands: [Process: Hand] = [:]

    init(_ calls: ProcessBackgroundCalls) { self.calls = calls }

    func begin(_ new: ProcessBackgroundRules) -> Int {
        lock.withLock {
            (rules, edition, run) = (new, edition + 1, run + 1)
            return run
        }
    }
    func end() { lock.withLock { run += 1 } }
    /// The answer: the edition of the rules from now on.
    func change(to new: ProcessBackgroundRules) -> Int {
        lock.withLock {
            (rules, edition) = (new, edition + 1)
            return edition
        }
    }

    /// The person's own choice for one process goes before the rules, until it ends.
    func byHand(_ id: ProcessIdentity, _ isOn: Bool, _ set: () -> String?) -> String? {
        lock.withLock {
            if let why = set() { return why }
            guard let start = id.startedMicroseconds else { return nil }
            if hands.count >= Self.mostHands { hands = hands.filter { calls.start($0.key.pid) == $0.key.start } }
            hands[Process(pid: id.pid, start: start)] = Hand(isOn: isOn, edition: edition)
            return nil
        }
    }
    private func hand(_ pid: pid_t, _ start: UInt64) -> Bool? { lock.withLock { hands[Process(pid: pid, start: start)]?.isOn } }
    private func isCurrent(_ asked: Int) -> Bool { lock.withLock { run == asked } }

    /// Sets a process that a rule is for. Start time first, then the path: `set` compares the start time once more.
    func consider(_ pid: pid_t, _ asked: Int) {
        guard isCurrent(asked), let start = calls.start(pid), calls.owner(pid) == calls.user, let path = calls.path(pid) else { return }
        let arguments = Once { [calls] in calls.arguments(pid) }
        while true {
            let (rules, edition, run) = lock.withLock { (self.rules, self.edition, self.run) }
            guard run == asked, rules.holds(path, { arguments.value }), calls.refusal(pid, path) == nil else { return }
            let isDone = lock.withLock {
                guard self.run == asked else { return true }
                guard self.edition == edition else { return false }     // the rules changed meanwhile: once more by the new ones
                if hands[Process(pid: pid, start: start)]?.isOn == false || calls.isInBackground(pid) == true { return true }
                _ = calls.set(true, pid, start)                         // refused: the row shows it, and nobody tries again
                return true
            }
            if isDone { return }
        }
    }

    /// The person changed the rules. Those that have one now are set; those that have none any more come back.
    func sweep(from old: ProcessBackgroundRules, to new: ProcessBackgroundRules, edition: Int, _ asked: Int) {
        guard isCurrent(asked), let own = calls.table()?.filter({ $0.pid > 1 && $0.user == calls.user }) else { return }
        var matching = Set<pid_t>(), left: [(one: ProcessStanding, path: String)] = []
        for one in own {
            guard isCurrent(asked) else { return }
            guard let path = calls.path(one.pid) else { continue }
            let arguments = Once { [calls] in calls.arguments(one.pid) }
            let had = old.holds(path) { arguments.value }, has = new.holds(path) { arguments.value }
            if has { matching.insert(one.pid) }
            if had, !has { left.append((one, path)) }
            if has, !had {
                // The rule is the newer wish than an "off" from before it.
                let process = Process(pid: one.pid, start: one.start)
                lock.withLock { if let hand = hands[process], !hand.isOn, hand.edition < edition { hands[process] = nil } }
                consider(one.pid, asked)
            }
        }
        if !left.isEmpty { takeBack(left, own, matching, asked) }
    }

    /// With what they started, as macOS hands the state on and does not take it back. What another rule or the person put
    /// there stays, with all below it.
    private func takeBack(_ left: [(one: ProcessStanding, path: String)], _ own: [ProcessStanding], _ matching: Set<pid_t>, _ asked: Int) {
        let below = Dictionary(grouping: own, by: \.parent), by = Dictionary(own.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func stays(_ one: ProcessStanding) -> Bool { matching.contains(one.pid) || hand(one.pid, one.start) == true }
        func isBelowOneThatStays(_ one: ProcessStanding) -> Bool {
            var seen: Set<pid_t> = [one.pid], at = one
            while let up = by[at.parent], seen.insert(up.pid).inserted {
                if stays(up) { return true }
                at = up
            }
            return false
        }
        var seen = Set<pid_t>()
        for (one, path) in left {
            // Refused, it was never the rule that set it. Neither set nor taken out by hand: what is below has it from elsewhere.
            guard !stays(one), !isBelowOneThatStays(one), calls.refusal(one.pid, path) == nil,
                  hand(one.pid, one.start) == false || calls.isInBackground(one.pid) == true else { continue }
            var next = [one]
            while let one = next.popLast() {
                guard seen.insert(one.pid).inserted, !stays(one) else { continue }
                let goesOn = lock.withLock {
                    guard run == asked else { return false }
                    if hands[Process(pid: one.pid, start: one.start)]?.isOn != true, calls.isInBackground(one.pid) == true {
                        _ = calls.set(false, one.pid, one.start)
                    }
                    return true
                }
                guard goesOn else { return }
                next += below[one.pid] ?? []
            }
        }
    }

    /// Asked for at most once, and only when a rule needs it.
    private final class Once {
        private let read: () -> [String]?
        private var kept: [String]??
        init(_ read: @escaping () -> [String]?) { self.read = read }
        var value: [String]? {
            if let kept { return kept }
            let new = read()
            kept = .some(new)
            return new
        }
    }
}

/// #3168: keeps the chosen programs in the background while the Process Inspector's extension is on, its window open or not.
/// Without a rule it asks macOS nothing and holds no kqueue, timer or queue.
@MainActor
final class ProcessBackgroundKeeper: ObservableObject {
    /// After Prosper has started, in nanoseconds.
    static let launchWait: UInt64 = 1_000_000_000

    var extLive = false {
        didSet {
            guard extLive != oldValue else { return }
            if extLive { begin() } else { end() }
        }
    }
    /// Why new programs are not noticed; one line for the window.
    @Published private(set) var trouble: String?
    /// nil, as in a row's own window: it does nothing.
    private var make: (() -> (ProcessNoteStore, ProcessBackgroundCalls))?
    private var store: ProcessNoteStore?, following: AnyCancellable?
    private var work: ProcessBackgroundWork?, rules = ProcessBackgroundRules(), run = 0
    private(set) var watch: ProcessStartWatch?
    private(set) var queue: DispatchQueue?

    init(_ make: (() -> (ProcessNoteStore, ProcessBackgroundCalls))? = nil) { self.make = make }
    deinit {
        work?.end()
        watch?.stop()
    }

    /// The person's own rules and real processes.
    func goLive() {
        make = { (.live, .live) }
        ProcessActions.changeByHand = { [weak self] id, isOn, set in
            guard let self else { return set() }
            return byHand(id, isOn, set)
        }
    }

    func byHand(_ id: ProcessIdentity, _ isOn: Bool, _ set: () -> String?) -> String? {
        guard let work else { return set() }
        return work.byHand(id, isOn, set)
    }

    /// Why no rule can be set for this program, or nil.
    func refusal(_ row: ProcessRow) -> String? {
        guard let work else { return "the Process Inspector is off" }
        return work.calls.refusal(row.id.pid, row.path)
    }

    /// #3183: the same for an entry whose program need not run: only what its path says.
    static func refusal(path: String) -> String? {
        KillProcessSupport.ruleRefusal(path: path, isOfMacOS: ProcessRowTraits.isOfMacOS, isOfProsper: ProcessBackgroundCalls.isOfProsper)
    }

    private func begin() {
        guard let (store, calls) = make?() else { return }
        let work = work ?? ProcessBackgroundWork(calls)
        (self.store, self.work, rules) = (store, work, ProcessBackgroundRules(store.notes))
        run = work.begin(rules)
        following = store.changes.sink { [weak self] in self?.changed() }
        if !rules.isEmpty { startWatch(work, after: Self.launchWait) }
    }

    /// As when Prosper quits: nothing is taken back.
    private func end() {
        (following, store) = (nil, nil)
        work?.end()
        stopWatch()
        rules = ProcessBackgroundRules()
    }

    private func changed() {
        guard let store, let work else { return }
        let old = rules, new = ProcessBackgroundRules(store.notes)
        guard new != old else { return }
        rules = new
        let edition = work.change(to: new), run = run
        workQueue().async { work.sweep(from: old, to: new, edition: edition, run) }
        if new.isEmpty { stopWatch() } else if watch == nil { startWatch(work, after: 0) }
    }

    private func workQueue() -> DispatchQueue {
        if let queue { return queue }
        let new = DispatchQueue(label: "prosper.process-background", qos: .utility)
        queue = new
        return new
    }

    private func startWatch(_ work: ProcessBackgroundWork, after wait: UInt64) {
        let run = run, new = ProcessStartWatch(work.calls.watch, on: workQueue()) { work.consider($0, run) }
        let why = new.start(after: wait)
        watch = why == nil ? new : nil
        trouble = why.map { "New programs cannot be noticed now, so Always in Background does not work: \($0)." }
    }

    private func stopWatch() {
        watch?.stop()
        (watch, trouble) = (nil, nil)
    }
}
