import Darwin
import Foundation
import CCPoolKeeperCore
import ProsperCore
import ProsperEngineKernel
import ProtectedPrograms
import StatsCore

/// All that the picker's list asks of macOS. None of it is called on the main thread.
struct ProcessLabCalls: Sendable {
    /// What tells of starts and ends: of everybody's programs, or of the person's own.
    var watch: @Sendable (_ all: Bool) -> ProcessStartCalls
    /// Everybody's, without those that have ended. nil: it could not be read.
    var list: @Sendable () -> [ProcessLabSeen]?
    /// The start time of the program that has this pid now, as `ProcessIdentity.startedMicroseconds`.
    var start: @Sendable (Int32) -> UInt64?
    /// The kernel's flags of the running program.
    var signing: @Sendable (Int32) -> ProcessAnswer<ProcessSigning>
    var bundleID: @Sendable (_ program: String) -> String?
    /// nil: that start of the program could not be asked about.
    var verdict: @Sendable (ProcessIdentity) async -> ProgramVerdict?
    var me = getpid(), user = geteuid()
    /// The app this is, with a slash at the end; nil outside of one.
    var home: String?

    /// This Mac.
    static func live() -> ProcessLabCalls {
        final class Table: @unchecked Sendable {        // `table` only under the lock
            private let lock = NSLock()
            private var table = ProcessTable()
            func read() -> [ProcessRow]? { lock.withLock { table.read() } }
        }
        let table = Table(), facts = LiveProcessFacts { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
        let app = Bundle.main.bundleURL
        return ProcessLabCalls(
            watch: { all in
                var calls = ProcessStartCalls.live
                if all { calls.list = { ProcessStartCalls.liveList(Int32(PROC_ALL_PIDS), 0) } }
                return calls
            },
            list: {
                table.read()?.filter { $0.state != .zombie }.map {
                    ProcessLabSeen(id: $0.id, user: $0.userID, name: $0.name, path: $0.path, isTranslated: $0.architecture == .rosetta)
                }
            },
            start: { KillProcessSupport.startTime($0) }, signing: { facts.signing($0) },
            bundleID: { facts.bundle(around: $0).identifier }, verdict: liveVerdict,
            home: app.pathExtension == "app" ? app.path + "/" : nil)
    }

    /// The signature only: its parts and installed copies are looked at by the one who opens it.
    @Sendable private static func liveVerdict(_ id: ProcessIdentity) async -> ProgramVerdict? {
        guard let started = id.startedMicroseconds, KillProcessSupport.startTime(id.pid) == started, let token = token(id.pid),
              KillProcessSupport.startTime(id.pid) == started else { return nil }
        let reader = ProgramReader(ourTeam: PortKeeper.systemOwnTeam, person: getuid(), limit: 3, looksFurther: false, installed: { _ in [] })
        return ProgramVerdict.of(await reader.facts(running: token, session: .none))
    }

    /// The audit token of the program that has this pid now. A name port says who a program is and gives no hold on it.
    private static func token(_ pid: Int32) -> Data? {
        var port = mach_port_name_t(MACH_PORT_NULL)
        guard task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let answer = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        guard answer == KERN_SUCCESS, token.val.5 == UInt32(bitPattern: pid) else { return nil }
        return withUnsafeBytes(of: token) { Data($0) }
    }
}

struct ProcessLabReading: Sendable {
    /// nil: the list could not be read.
    let programs: [ProcessLabFound]?
    /// The last `read` that was asked for before this list was taken.
    let turn: Int
}

/// The programs that run, again whenever one starts, becomes another one or ends; between that it does nothing. Started once
/// and stopped once: a hidden picker has none. Each program is asked about once.
final class ProcessLabReader: @unchecked Sendable {        // all but `watch` and `isStopped` on `queue` only
    /// Signatures that are looked at together.
    static let mostAtOnce = 4
    /// Nanoseconds between two answers while signatures are looked at.
    private static let span: UInt64 = 200_000_000

    private struct Known {
        let bundleID: String?
        var refusal: ProcessLabRefusal?
        /// Goes up when the program becomes another one: an answer about the one before does not count.
        let edition: Int
    }

    private let calls: ProcessLabCalls, isAll: Bool, give: @Sendable (ProcessLabReading) -> Void
    private let queue = DispatchQueue(label: "eu.illegible.prosper.process-lab", qos: .userInitiated)
    private let lock = NSLock()
    private var watch: ProcessStartWatch?, isStopped = false                // under `lock`

    private var known: [ProcessIdentity: Known] = [:], seen: [ProcessLabSeen] = []
    /// By the watch: another program since the last list; ended, although the list may still have it.
    private var changed = Set<Int32>(), gone = Set<Int32>()
    private var waiting: [ProcessIdentity] = [], running = 0, editions = 0
    private var isPlanned = false, isLate = false, turn = 0, given: UInt64 = 0

    /// `give` is called on the reader's queue.
    init(_ calls: ProcessLabCalls, all: Bool, give: @escaping @Sendable (ProcessLabReading) -> Void) {
        (self.calls, isAll, self.give) = (calls, all, give)
    }
    deinit { stop() }

    /// nil: the list is live, else macOS's reason why it is read only once.
    func start() -> String? {
        var watching = calls.watch(isAll)
        let events = watching.events
        watching.events = { [weak self] kqueue in
            let all = events(kqueue)
            self?.ended(all)
            return all
        }
        let watch = ProcessStartWatch(watching, on: queue) { [weak self] in self?.found($0) }
        lock.withLock { self.watch = watch }
        let why = watch.start()
        queue.async { [weak self] in self?.plan() }     // after the watch's first round, whose programs are in the same list
        return why
    }

    /// Any thread.
    func stop() {
        let watch = lock.withLock {
            isStopped = true
            defer { self.watch = nil }
            return self.watch
        }
        watch?.stop()
    }
    private var isOver: Bool { lock.withLock { isStopped } }

    /// Once more, for one who knows of a program. Any thread.
    func read(turn: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.turn = max(self.turn, turn)
            plan()
        }
    }

    private func found(_ pid: Int32) {
        gone.remove(pid)
        changed.insert(pid)
        plan()
    }
    private func ended(_ events: [ProcessStartEvent]) {
        let pids = events.filter(\.hasEnded).map(\.pid)
        guard !pids.isEmpty else { return }
        gone.formUnion(pids)
        plan()
    }

    /// All that is told in one round of the watch is one list.
    private func plan() {
        guard !isPlanned, !isOver else { return }
        isPlanned = true
        queue.async { [weak self] in self?.list() }
    }

    private func list() {
        isPlanned = false
        guard !isOver else { return }
        guard let all = calls.list() else { return give(ProcessLabReading(programs: nil, turn: turn)) }
        gone.formIntersection(all.map(\.id.pid))
        seen = all.filter { $0.id.pid > 0 && !gone.contains($0.id.pid) && (isAll || $0.user == calls.user) }
        var now: [ProcessIdentity: Known] = [:]
        now.reserveCapacity(seen.count)
        for one in seen {
            if isOver { return }
            now[one.id] = known[one.id].flatMap { changed.contains(one.id.pid) ? nil : $0 } ?? look(at: one)
        }
        changed = []
        known = now
        waiting.removeAll { now[$0] == nil }
        tell()
        next()
    }

    private func look(at one: ProcessLabSeen) -> Known {
        let refusal = ProcessLabRefusal.of(one, me: calls.me, user: calls.user, home: calls.home) { signing(of: one.id) }
        editions += 1
        // #3210: a file there is not read for a list: macOS would ask the person. The opener decides at the press.
        if let path = one.path, ProcessBundle.isGuarded(path) { return Known(bundleID: nil, refusal: refusal, edition: editions) }
        if refusal == nil, !waiting.contains(one.id) { waiting.append(one.id) }
        return Known(bundleID: one.path.flatMap(calls.bundleID), refusal: refusal ?? .looking, edition: editions)
    }

    /// The start time before and after: the flags are of this program and not of the next one with its pid.
    private func signing(of id: ProcessIdentity) -> ProcessLabRefusal.Signing {
        guard let started = id.startedMicroseconds, calls.start(id.pid) == started else { return .ended }
        let answer = calls.signing(id.pid)
        guard calls.start(id.pid) == started else { return .ended }
        return answer.value.map { .known($0) } ?? .unknown
    }

    private func tell() {
        given = DispatchTime.now().uptimeNanoseconds
        give(ProcessLabReading(programs: seen.map { ProcessLabFound(seen: $0, bundleID: known[$0.id]?.bundleID, refusal: known[$0.id]?.refusal) }, turn: turn))
    }

    // MARK: the signatures, after the list is there

    private func next() {
        while running < Self.mostAtOnce, !waiting.isEmpty {
            let id = waiting.removeFirst()
            guard let edition = known[id]?.edition else { continue }
            running += 1
            Task.detached { [weak self, calls, queue] in
                let verdict = await calls.verdict(id)
                queue.async { [weak self] in self?.judged(id, edition, verdict) }
            }
        }
    }

    private func judged(_ id: ProcessIdentity, _ edition: Int, _ verdict: ProgramVerdict?) {
        running -= 1
        guard !isOver else { return }
        if known[id]?.edition == edition { known[id]?.refusal = ProcessLabRefusal.of(verdict) }
        next()
        if running == 0 || DispatchTime.now().uptimeNanoseconds - given >= Self.span { return tell() }
        // Another signature may take its 3 seconds: this answer does not wait for it.
        guard !isLate else { return }
        isLate = true
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.span))) { [weak self] in
            guard let self else { return }
            isLate = false
            if !isOver { tell() }
        }
    }
}
