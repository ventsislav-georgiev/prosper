import Darwin
import Foundation
import os
import ProsperControl
import ProsperEngineKernel
import StatsCore

// #3197: procs.list, read-only: the person's own programs with their memory and the agent session each runs in. Only while
// Process Inspector is on. No command line, no environment and no working folder is in the answer.

// MARK: - Which session a program runs in

/// Over one reading of all processes. The calls to other processes are given, so rows run without any.
struct ProcessSessions: Sendable {
    struct Master: Equatable, Sendable {
        let id: ProcessIdentity
        /// nil: it did not answer, or its socket is in a folder that Prosper does not list.
        let name: String?
    }

    struct Found: Equatable, Sendable {
        /// The dch masters of the reading.
        var masters: [Master] = []
        /// For each process in a session: the place of its master, the nearest one above it, in `masters`.
        var masterOf: [ProcessIdentity: Int] = [:]
        /// What a program without a parent says about its session. A label, never a proof.
        var startedBySays: [ProcessIdentity: String] = [:]
        var withoutAnswer = 0
    }

    /// How a master is proven: as for the caller of a command.
    var calls = CallerSession.live
    var label: @Sendable (Int32) -> String? = ProcessSessionLabel.read
    /// The leader of its login session (getsid): 1 for what launchd started; -1: not told.
    var leader: @Sendable (Int32) -> Int32 = { getsid($0) }
    /// #3426: for `place` alone, of the one program at the top and of launchd.
    var startInfo: @Sendable (Int32) -> [UInt8]? = LiveProcessFacts.startInfo
    var user = getuid()
    /// For all masters together.
    var patience: TimeInterval = 1
    /// #3198: for who asks again and again. nil: everything is asked anew.
    var kept: Kept?
    private static let atOnce = 8

    fileprivate enum Answer { case noMaster, silent, unlisted, named(String) }

    /// `folders`: where the listed sessions have their sockets. `known`: the names that dch lists or knows as ended.
    func find(_ rows: [ProcessRow], folders: [String], known: Set<String>) -> Found {
        var found = Found(), places: [ProcessIdentity: Int] = [:]
        let parents = Set(rows.map(\.parentPID))
        let programs = rows.filter { $0.userID == user && $0.state != .zombie && Self.isDch($0) }
        for (row, answer) in zip(programs, answers(programs, folders)) {
            var name: String?
            switch answer {
            case .noMaster: continue
            // It ended or cannot be read. A dch without children is most often a short command, no master.
            case nil, .silent?:
                guard parents.contains(row.id.pid) else { continue }
                found.withoutAnswer += 1
            case .unlisted?: break
            case .named(let given)?: name = given
            }
            places[row.id] = found.masters.count
            found.masters.append(Master(id: row.id, name: name))
        }

        // In tree order the rows above a row are the last ones of each smaller depth.
        var above: [(depth: Int, master: Int?)] = []
        for each in ProcessTable.treeOrder(rows) {
            while let last = above.last, last.depth >= each.depth { above.removeLast() }
            let nearest = places[each.row.id] ?? above.last.flatMap(\.master)
            above.append((each.depth, nearest))
            if let nearest { found.masterOf[each.row.id] = nearest }
        }

        kept?.forget(allBut: rows)
        let names = known.union(found.masters.compactMap(\.name))
        for row in rows where row.userID == user && found.masterOf[row.id] == nil && Self.mayBeLeftOver(row) {
            guard isStill(row, parent: 1), leader(row.id.pid) > 1, let says = said(row.id, names),
                  isStill(row, parent: 1), names.contains(says) else { continue }
            found.startedBySays[row.id] = says
        }
        return found
    }

    static func isDch(_ row: ProcessRow) -> Bool { row.name == "dch" || row.path?.split(separator: "/").last == "dch" }

    /// Its parent is gone, or launchd started it: both have the parent 1. One of macOS itself is launchd's; about all others the
    /// row does not tell, `leader` does. An app that a session started itself and left running is asked too. One opened with
    /// `open` has the session's variables as well, but launchd started it: it is the person's, not a leftover (sec-1).
    static func mayBeLeftOver(_ row: ProcessRow) -> Bool {
        guard row.parentPID == 1, row.state != .zombie else { return false }
        guard let path = row.path else { return true }
        return !path.hasPrefix("/System/") && !path.hasPrefix("/usr/libexec/")
    }

    private func isStill(_ row: ProcessRow, parent: Int32? = nil) -> Bool {
        guard let now = calls.entry(row.id.pid) else { return false }
        return now.isOurs && now.seconds == row.id.startSeconds && now.microseconds == row.id.startMicroseconds && (parent ?? now.parent) == now.parent
    }

    /// One for each row; nil: none within `patience`.
    private func answers(_ rows: [ProcessRow], _ folders: [String]) -> [Answer?] {
        guard !rows.isEmpty else { return [] }
        struct State { var all: [Answer?], isOver = false }
        let state = OSAllocatedUnfairLock(initialState: State(all: Array(repeating: nil, count: rows.count)))
        let group = DispatchGroup(), queue = OperationQueue()
        queue.maxConcurrentOperationCount = Self.atOnce
        queue.qualityOfService = .userInitiated
        for (place, row) in rows.enumerated() {
            group.enter()
            queue.addOperation {
                defer { group.leave() }
                guard !state.withLock({ $0.isOver }) else { return }
                let answer = ask(row, folders)
                state.withLock { if !$0.isOver { $0.all[place] = answer } }
            }
        }
        _ = group.wait(timeout: .now() + patience)
        return state.withLock {
            $0.isOver = true
            return $0.all
        }
    }

    private func said(_ id: ProcessIdentity, _ names: Set<String>) -> String? {
        guard let kept else { return label(id.pid) }
        return kept.label(id, names) { label(id.pid) }
    }

    private func ask(_ row: ProcessRow, _ folders: [String]) -> Answer {
        guard let kept else { return askNow(row, folders) }
        return kept.answer(row.id) { askNow(row, folders) }
    }

    private func askNow(_ row: ProcessRow, _ folders: [String]) -> Answer {
        let pid = row.id.pid
        guard isStill(row), let arguments = calls.arguments(pid) else { return .silent }
        guard let path = CallerSession.masterPath(arguments) else { return .noMaster }
        let entry = CallerSession.Entry(seconds: row.id.startSeconds, microseconds: row.id.startMicroseconds, parent: row.parentPID, isOurs: true)
        switch calls.confirmed(pid, entry, path, folders) {
        case .success(let session): return .named(session.name)
        case .failure(.otherFolder): return .unlisted
        case .failure: return .silent
        }
    }
}

/// #3198: what is kept between two calls of `find`, each under pid and start time: the answer of a dch program for `time`, and
/// that a label was read, for as long as the program lives. One that has just started is asked at once, one that ended is gone.
extension ProcessSessions {
    final class Kept: Sendable {
        static let time: TimeInterval = 10
        private struct Master {
            let asked: TimeInterval
            /// nil: it has not answered yet, and is not asked a second time.
            var answer: Answer?
        }
        private struct State {
            var masters: [ProcessIdentity: Master] = [:]
            /// Not the label: it can be a refused one, which stays nowhere. A hash with the seed of this run of Prosper is
            /// enough to know the name again when dch lists it later. nil: it says nothing.
            var labels: [ProcessIdentity: Int?] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let now: @Sendable () -> TimeInterval

        init(now: @escaping @Sendable () -> TimeInterval = { NetworkReader.monotonicSeconds() }) { self.now = now }

        fileprivate func answer(_ id: ProcessIdentity, _ ask: () -> Answer) -> Answer {
            let time = now()
            let held: Answer? = state.withLock { all in
                if let old = all.masters[id] {
                    guard let answer = old.answer else { return .silent }
                    if time - old.asked < Self.time { return answer }
                }
                all.masters[id] = Master(asked: time)
                return nil
            }
            if let held { return held }
            let answer = ask()
            state.withLock { $0.masters[id]?.answer = answer }
            return answer
        }

        fileprivate func label(_ id: ProcessIdentity, _ names: Set<String>, _ read: () -> String?) -> String? {
            if let known = state.withLock({ $0.labels[id] }) {
                return known.flatMap { hash in names.first { $0.hashValue == hash } }
            }
            let hash = read().map { (text: $0, hash: $0.hashValue) }
            state.withLock { $0.labels[id] = .some(hash?.hash) }
            return hash?.text
        }

        fileprivate func forget(allBut rows: [ProcessRow]) {
            let there = Set(rows.lazy.map(\.id))
            state.withLock { all in
                all.masters = all.masters.filter { there.contains($0.key) }
                all.labels = all.labels.filter { there.contains($0.key) }
            }
        }
    }
}

// MARK: - The answer

/// What procs.list was asked for.
struct ProcessQuery: Equatable, Sendable {
    /// #3436: disk, energy and wakeups are procs.top of the plan: the same rows in another order.
    enum Sort: String, CaseIterable, Sendable {
        case memory, cpu, disk, energy, wakeups, name, pid, age
        /// It is a rate, so it needs two readings.
        var isRate: Bool { [.cpu, .disk, .energy, .wakeups].contains(self) }
    }
    static let usualLimit = 50, mostRows = 500

    var name: String?, pid: Int32?, session: String?, startedBySays = false, sort = Sort.memory, limit = ProcessQuery.usualLimit

    init() {}

    @MainActor
    init(_ args: [String: ControlJSON]) throws {
        for key in ["name", "session"] where args[key] != nil { _ = try ControlSessions.required(args, key) }
        (name, session) = (ControlSessions.string(args, "name"), ControlSessions.string(args, "session"))
        pid = try Self.whole(args, "pid", 0...Int(Int32.max)).flatMap { Int32(exactly: $0) }
        if case .bool(let only)? = args["startedBySays"] { startedBySays = only }
        if case .string(let text)? = args["sort"], let given = Sort(rawValue: text) { sort = given }
        limit = try Self.whole(args, "limit", 1...Self.mostRows) ?? Self.usualLimit
    }

    static func whole(_ args: [String: ControlJSON], _ key: String, _ range: ClosedRange<Int>) throws -> Int? {
        guard case .number(let number)? = args[key] else { return nil }
        guard let whole = Int(exactly: number), range.contains(whole) else {
            throw ControlError("argument '\(key)' must be a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return whole
    }

    /// `rows`: all processes; only those of `user` are ever in the answer.
    func answer(_ rows: [ProcessRow], _ found: ProcessSessions.Found, user: UInt32) -> (json: ControlJSON, shown: Int) {
        func master(_ row: ProcessRow) -> (place: Int, name: String)? {
            found.masterOf[row.id].flatMap { place in found.masters[place].name.map { (place, $0) } }
        }
        let matching = rows.filter { row in
            guard row.userID == user else { return false }
            if let pid, row.id.pid != pid { return false }
            if let name, row.name.range(of: name, options: .caseInsensitive) == nil { return false }
            if let session, master(row)?.name != session { return false }
            return !startedBySays || found.startedBySays[row.id] != nil
        }
        let shown = sorted(matching).prefix(limit)

        var bySession: [Int: (name: String, rows: [ProcessRow])] = [:]
        for row in matching {
            if let (place, name) = master(row) { bySession[place, default: (name, [])].rows.append(row) }
        }
        struct Sum { let name: String, count: Int, memory: Double? }
        var sums: [Sum] = bySession.values.map { Sum(name: $0.name, count: $0.rows.count, memory: Self.memory($0.rows)) }
        sums.sort { (a: Sum, b: Sum) -> Bool in
            let (first, second) = (a.memory ?? -1, b.memory ?? -1)
            if first != second { return first > second }
            return a.name == b.name ? a.count > b.count : a.name < b.name
        }
        let list: [ControlJSON] = shown.map { row -> ControlJSON in
            var o: [String: ControlJSON] = [:]
            o["pid"] = .number(Double(row.id.pid))
            o["parent"] = .number(Double(row.parentPID))
            o["started"] = .string(row.id.started.formatted(.iso8601))
            o["name"] = .string(OutsideText.shown(row.name, max: 255))
            o["path"] = Self.text(row.path.map { OutsideText.shown($0, max: 4 * Int(MAXPATHLEN)) })
            o["cpuPercent"] = Self.number(Self.percent(row))
            o["memoryBytes"] = Self.number((row.numbers?.memory).map { Double($0) })
            switch sort {
            case .disk: o["diskBytesPerSecond"] = Self.number(Self.disk(row))
            case .energy: o["watts"] = Self.number(row.rates?.power)
            case .wakeups: o["wakeupsPerSecond"] = Self.number(row.rates?.wakeups)
            default: break
            }
            o["session"] = Self.text(master(row)?.name)
            o["startedBySays"] = Self.text(found.startedBySays[row.id])
            return .object(o)
        }
        let sessions: [ControlJSON] = sums.map { sum -> ControlJSON in
            .object(["name": .string(sum.name), "processes": .number(Double(sum.count)), "memoryBytes": Self.number(sum.memory)])
        }
        var whole: [String: ControlJSON] = ["rows": .array(list), "sessions": .array(sessions)]
        whole["total"] = .number(Double(matching.count))
        whole["truncated"] = .bool(shown.count < matching.count)
        whole["memoryBytes"] = Self.number(Self.memory(matching))
        whole["mastersWithoutAnswer"] = .number(Double(found.withoutAnswer))
        return (.object(whole), shown.count)
    }

    /// Not known is null, never 0 or an empty text.
    private static func text(_ value: String?) -> ControlJSON { value.map { .string($0) } ?? .null }
    private static func number(_ value: Double?) -> ControlJSON { value.flatMap { $0.isFinite ? .number($0) : nil } ?? .null }

    /// Of those that macOS tells; nil: of none of them. No programs have 0 bytes.
    private static func memory(_ rows: [ProcessRow]) -> Double? {
        let known = rows.compactMap(\.numbers?.memory)
        guard !known.isEmpty || rows.isEmpty else { return nil }
        return known.reduce(0.0) { (sum: Double, one: UInt64) -> Double in sum + Double(one) }
    }

    /// 100: one core.
    private static func percent(_ row: ProcessRow) -> Double? { percent(row.rates?.cpu) }
    static func percent(_ cores: Double?) -> Double? {
        guard let cores, cores.isFinite else { return nil }
        return (cores * 1000).rounded() / 10
    }

    /// Read and written; nil: one of them is not told.
    private static func disk(_ row: ProcessRow) -> Double? {
        guard let read = row.rates?.diskRead, let written = row.rates?.diskWritten else { return nil }
        return read + written
    }

    /// Those without the number come last, equal ones by pid.
    private func sorted(_ rows: [ProcessRow]) -> [ProcessRow] {
        switch sort {
        case .memory: return Self.largest(rows) { row in (row.numbers?.memory).map { Double($0) } }
        case .cpu: return Self.largest(rows) { row in row.rates?.cpu }
        case .disk: return Self.largest(rows) { row in Self.disk(row) }
        case .energy: return Self.largest(rows) { row in row.rates?.power }
        case .wakeups: return Self.largest(rows) { row in row.rates?.wakeups }
        case .age: return Self.largest(rows) { row in -row.id.started.timeIntervalSince1970 }
        case .pid: return rows.sorted { (a: ProcessRow, b: ProcessRow) -> Bool in a.id.pid < b.id.pid }
        case .name:
            let named: [(row: ProcessRow, name: String)] = rows.map { ($0, $0.name.lowercased()) }
            return named.sorted { a, b -> Bool in
                a.name == b.name ? a.row.id.pid < b.row.id.pid : a.name < b.name
            }.map { $0.row }
        }
    }

    private static func largest(_ rows: [ProcessRow], _ value: (ProcessRow) -> Double?) -> [ProcessRow] {
        let valued: [(row: ProcessRow, value: Double)] = rows.map { ($0, value($0) ?? -Double.infinity) }
        return valued.sorted { a, b -> Bool in
            a.value == b.value ? a.row.id.pid < b.row.id.pid : a.value > b.value
        }.map { $0.row }
    }
}

// MARK: - The command

@MainActor
enum ControlProcesses {
    /// What a reading needs of the Mac. Rows give their own.
    struct Reader: Sendable {
        var table: @Sendable () -> ProcessTable = { ProcessTable() }
        /// Between the two readings that a rate needs: more than `ProcessTable.shortestSpan`.
        var pause: @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.5) }
        var sessions = ProcessSessions()

        /// Off the main thread. nil: macOS did not give the list.
        func run(_ query: ProcessQuery, folders: [String], known: Set<String>) -> (json: ControlJSON, shown: Int)? {
            var table = self.table()
            guard var rows = table.read() else { return nil }
            if query.sort.isRate {
                pause()
                guard let second = table.read() else { return nil }
                rows = second
            }
            return query.answer(rows, sessions.find(rows, folders: folders, known: known), user: sessions.user)
        }
    }

    static let off = "Process Inspector is off: the person can turn it on in Settings > Extensions"
    static let busy = "another reading of programs is still running: try again in a few seconds"
    nonisolated static let noList = "macOS did not give the list of programs: try again"

    static var isOn: @MainActor () -> Bool = { ProcessInspectorWindow.shared.extLive }
    /// The names of the sessions dch lists and of those it knows as ended, on this Mac.
    static var knownNames: @MainActor () -> Set<String> = {
        guard let store = try? ControlSessions.store() else { return [] }
        return Set(store.sessions.map(\.name) + store.history.filter { !AgentWindowModel.isRemote($0) }.map(\.name))
    }
    static var reader = Reader()
    /// How long a second call waits for the first.
    static var patience: Duration = .seconds(5)
    /// Only numbers go there.
    static var log: @MainActor (_ rows: Int, _ milliseconds: Int) -> Void = { rows, milliseconds in
        logger.info("procs.list: \(rows, privacy: .public) rows in \(milliseconds, privacy: .public) ms")
    }
    private static let logger = EngineHost.current.log.logger(category: "control")
    private static var isRunning = false

    static func list(_ args: [String: ControlJSON], folders: @escaping @Sendable () -> [String]) async throws -> ControlJSON {
        let query = try ProcessQuery(args), clock = ContinuousClock()
        guard isOn() else { throw ControlError(off) }
        let start = clock.now, reader = Self.reader, known = knownNames()
        guard let answer = try await one({ reader.run(query, folders: folders(), known: known) }) else { throw ControlError(noList) }
        log(answer.shown, Int((clock.now - start) / .milliseconds(1)))
        return answer.json
    }

    /// #3436: all commands about programs take turns here, off the main thread, and answer only while the extension is on.
    static func one<Value: Sendable>(_ read: @escaping @Sendable () -> Value) async throws -> Value {
        guard isOn() else { throw ControlError(off) }
        let clock = ContinuousClock(), latest = clock.now + patience
        while isRunning {
            guard clock.now < latest, !Task.isCancelled else { throw ControlError(busy, code: "busy") }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard isOn() else { throw ControlError(off) }
        isRunning = true
        defer { isRunning = false }
        let answer = await withCheckedContinuation { done in DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: read()) } }
        guard isOn() else { throw ControlError(off) }   // turned off meanwhile
        return answer
    }
}

extension ControlRegistry {
    static func registerProcesses(_ r: inout ControlRegistry) {
        r.register(ControlCommand(
            name: "procs.list",
            summary: "The person's own running programs with memory, CPU and the agent session each runs in, while Process Inspector is on: {rows: [{pid, parent, started, name, path, cpuPercent (100 is one core; only with a sort by a rate), memoryBytes, with that sort also diskBytesPerSecond, watts or wakeupsPerSecond, session, startedBySays}], total, truncated, memoryBytes and sessions [{name, processes, memoryBytes}] of all that matched, mastersWithoutAnswer}. null: macOS does not tell, or no session is known. startedBySays: the session that a program whose parent has ended says it was started in; a hint, no proof. mastersWithoutAnswer: sessions that did not answer, so their programs have session null. Two sessions in different folders can have one name.",
            args: [
                "name": ControlArg(type: "string", summary: "only programs with this in their name, any case"),
                "pid": ControlArg(type: "number", summary: "only this process"),
                "session": ControlArg(type: "string", summary: "only programs in the agent session of this name (sessions.list)"),
                "startedBySays": ControlArg(type: "boolean", summary: "true: only programs with startedBySays"),
                "sort": ControlArg(type: "string", allowed: ProcessQuery.Sort.allCases.map(\.rawValue), summary: "default memory; numbers largest first, age oldest first; cpu, disk (read and written), energy and wakeups are rates of now and take half a second longer"),
                "limit": ControlArg(type: "number", summary: "at most this many rows, after sorting; 1 to \(ProcessQuery.mostRows), default \(ProcessQuery.usualLimit)"),
            ], mutates: false,
            run: { _, _ in throw ControlError("procs.list awaits its answer: send it through the control channel") },
            runAsync: { reg, args in try await ControlProcesses.list(args, folders: reg.sessionFolders) }))
        registerProcessReads(&r)
        registerProcessActs(&r)
    }
}
