// #3088: what does not change while a process runs one program: who signed it, its sandbox, the app responsible for it,
// its bundle. Each is asked once per process and only when a column needs it. ProcessTable stays the list and the numbers.
//
// Signing is what the kernel says about the RUNNING program (csops). No file is checked, so nothing here says that a
// signature is good.

import Darwin
import Foundation

public enum ProcessArchitecture: Sendable, Equatable {
    case apple, rosetta, intel
}

public struct ProcessSigning: Sendable, Equatable {
    public enum Signer: Sendable, Equatable { case apple, developer, adHoc, none, unknown }
    /// The kernel's status flags (CS_* in xnu's osfmk/kern/cs_blobs.h).
    public let flags: UInt32
    /// nil: it has none, or the kernel did not say (`isTeamKnown`).
    public let team: String?
    public let isTeamKnown: Bool

    public init(flags: UInt32, team: String?, isTeamKnown: Bool = true) {
        (self.flags, self.team, self.isTeamKnown) = (flags, team, isTeamKnown)
    }

    private func has(_ flag: UInt32) -> Bool { flags & flag != 0 }
    /// The kernel still holds the running program for unchanged.
    public var isValid: Bool { has(0x1) }
    public var isAdHoc: Bool { has(0x2) }
    public var allowsDebugging: Bool { has(0x4) }           // get-task-allow
    public var isHardened: Bool { has(0x1_0000) }
    /// #3145: asked for by the program, or put on it by macOS.
    public var checksLibraries: Bool { has(0x2000) || has(0x10) }
    public var isRestricted: Bool { has(0x800) }
    public var isPlatform: Bool { has(0x0400_0000) }
    public var isSigned: Bool { has(0x2000_0000) }

    /// #3232: signed, and changed since. Not the same as not signed.
    public var isBroken: Bool { isSigned && !isValid }

    public var signer: Signer {
        guard isSigned else { return .none }
        // Changed since it was signed: the kernel says no longer whose it is.
        guard isValid else { return .unknown }
        if isPlatform { return .apple }
        if isAdHoc { return .adHoc }
        return team == nil ? .unknown : .developer
    }
}

public struct ProcessResponsible: Sendable, Equatable {
    public let pid: Int32
    public let name: String?            // nil: it was not in the list when this was asked
}

public struct ProcessIDs: Sendable, Equatable {
    public let unique: UInt64           // never given out again while the Mac runs
    public let coalition: UInt64
}

/// What the property list of the innermost bundle around a program says. The texts are a foreign program's.
public struct ProcessBundle: Sendable, Equatable {
    public enum Problem: Sendable, Equatable { case noBundle, guarded, unreadable }
    public internal(set) var name: String?
    public internal(set) var version: String?
    public internal(set) var identifier: String?
    public internal(set) var problem: Problem?

    public static let largestList = 1 << 20
    private static let longestText = 256
    private static let kinds: Set<String> = ["app", "xpc", "appex", "framework", "bundle", "plugin", "service", "prefpane", "systemextension",
                                             "dext", "kext"]

    /// The innermost bundle above the program's own file.
    static func folder(around program: String) -> String? {
        var folder = (program as NSString).deletingLastPathComponent
        while folder.count > 1 {
            if kinds.contains((folder as NSString).pathExtension.lowercased()) { return folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// The innermost app above the program's own file.
    public static func app(around program: String) -> String? {
        program.range(of: ".app/", options: .backwards).map { String(program[..<$0.lowerBound]) + ".app" }
    }

    /// Folders where macOS asks the person before a program may read: a column must not bring up that question.
    public static func isGuarded(_ path: String) -> Bool {
        var parts = path.split(separator: "/")
        if parts.starts(with: ["System", "Volumes", "Data"]) { parts.removeFirst(3) }   // #3306: the same folders by their other path
        if parts.first?.hasPrefix(".") == true { return true }     // "/.nofollow/Users/…" is /Users/… too
        if parts.first == "Volumes" { return true }
        guard parts.count > 2, parts[0] == "Users" else { return false }
        if ["Desktop", "Documents", "Downloads"].contains(parts[2]) { return true }
        return parts.count > 3 && parts[2] == "Library"
            && ["Containers", "Group Containers", "Mobile Documents", "CloudStorage"].contains(parts[3])
    }

    /// `file` reads a regular file of at most so many bytes, or nil. `real`: where the links of a path lead.
    static func read(around program: String, real: (String) -> String? = Self.real, file: (_ path: String, _ limit: Int) -> Data?) -> ProcessBundle {
        guard let folder = folder(around: program) else { return ProcessBundle(problem: .noBundle) }
        guard !isGuarded(folder) else { return ProcessBundle(problem: .guarded) }
        let lists = lists(in: folder)
        // A link may lead to another place of the bundle (a framework's do), not out of it.
        guard let home = real(folder) else { return ProcessBundle(problem: .unreadable) }
        guard !isGuarded(home) else { return ProcessBundle(problem: .guarded) }     // #3306: a link in place of a folder
        guard let list = lists.lazy.compactMap(real).first, list.hasPrefix(home + "/"),
              let data = file(list, largestList), data.count <= largestList,
              let values = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return ProcessBundle(problem: .unreadable) }
        func text(_ keys: String...) -> String? {
            keys.lazy.compactMap { values[$0] as? String }.first { !$0.isEmpty }.map { String($0.prefix(longestText)) }
        }
        return ProcessBundle(name: text("CFBundleDisplayName", "CFBundleName") ?? ((folder as NSString).lastPathComponent as NSString).deletingPathExtension,
                             version: text("CFBundleShortVersionString", "CFBundleVersion"), identifier: text("CFBundleIdentifier"))
    }

    /// Where a bundle can have its property list, the usual place first.
    static func lists(in folder: String) -> [String] { ["Contents/Info.plist", "Resources/Info.plist", "Info.plist"].map { folder + "/" + $0 } }

    static func real(_ path: String) -> String? {
        guard let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        return String(cString: found)
    }
}

/// The facts of one process.
public struct ProcessFacts: Sendable, Equatable {
    public var signing = ProcessAnswer<ProcessSigning>.notAsked
    public var isSandboxed = ProcessAnswer<Bool>.notAsked
    public var responsible = ProcessAnswer<ProcessResponsible>.notAsked
    public var bundle = ProcessAnswer<ProcessBundle>.notAsked
    public var ids = ProcessAnswer<ProcessIDs>.notAsked
    public init() {}
}

/// A row holds its facts behind one reference: rows are copied many times on their way to the screen.
final class ProcessFactBox: Sendable, Equatable {
    let facts: ProcessFacts
    init(_ facts: ProcessFacts) { self.facts = facts }
    static func == (a: ProcessFactBox, b: ProcessFactBox) -> Bool { a === b || a.facts == b.facts }
}

public extension ProcessRow {
    internal(set) var facts: ProcessFacts {
        get { box?.facts ?? ProcessFacts() }
        set { box = ProcessFactBox(newValue) }
    }
}

// MARK: - The system calls

/// Called off the main thread, several at a time. An answer may come late or never.
public protocol ProcessFactReader: Sendable {
    func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning>
    func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool>
    /// The pid of the process responsible for this one.
    func responsible(_ pid: Int32) -> ProcessAnswer<Int32>
    func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs>
    func bundle(around program: String) -> ProcessBundle
    /// #3381: the clock by which a signature is old enough to be asked for again.
    var now: ContinuousClock.Instant { get }
}
public extension ProcessFactReader {
    var now: ContinuousClock.Instant { .now }
}

/// This Mac. The calls that are not in the public SDK are looked up when first used; one that is not there is `missing`.
public struct LiveProcessFacts: ProcessFactReader {
    typealias CSOps = @convention(c) @Sendable (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    typealias SandboxCheck = @convention(c) @Sendable (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
    typealias Responsible = @convention(c) @Sendable (pid_t) -> pid_t

    private static func find<Call>(_ name: String, _: Call.Type) -> Call? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, name).map { unsafeBitCast($0, to: Call.self) }
    }
    static let liveCSOps = find("csops", CSOps.self)
    static let liveSandboxCheck = find("sandbox_check", SandboxCheck.self)
    static let liveResponsible = find("responsibility_get_pid_responsible_for_pid", Responsible.self)

    var csops = liveCSOps
    var sandboxCheck = liveSandboxCheck
    var responsibleCall = liveResponsible
    private let file: @Sendable (_ path: String, _ limit: Int) -> Data?

    public init(file: @escaping @Sendable (_ path: String, _ limit: Int) -> Data?) { self.file = file }

    /// The one place that asks for it; the volume mixer uses it too. nil: refused, gone, or no such call.
    public static func responsiblePID(of pid: Int32) -> Int32? {
        liveResponsible.map { $0(pid) }.flatMap { $0 > 0 ? $0 : nil }
    }

    public func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning> {
        guard let csops else { return .missing }
        var flags: UInt32 = 0
        guard csops(pid, 0 /* CS_OPS_STATUS */, &flags, MemoryLayout<UInt32>.size) == 0 else { return .refused }
        // Eight bytes of kind and length, then the text and its 0.
        var blob = [UInt8](repeating: 0, count: 256)
        errno = 0
        let isGiven = csops(pid, 14 /* CS_OPS_TEAMID */, &blob, blob.count) == 0
        let team = isGiven ? String(decoding: blob.dropFirst(8).prefix { $0 != 0 }, as: UTF8.self) : ""
        return .given(ProcessSigning(flags: flags, team: team.isEmpty ? nil : team, isTeamKnown: isGiven || errno == ENOENT))
    }

    /// The call also says 1, with no error, of a process that has ended. So a 1 counts only while the kernel still knows it.
    public func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool> {
        guard let sandboxCheck else { return .missing }
        return switch sandboxCheck(pid, nil, 0) {
        case 0: .given(false)
        case 1: isThere(pid) ? .given(true) : .refused
        default: .refused
        }
    }

    private func isThere(_ pid: Int32) -> Bool {
        var flags: UInt32 = 0
        return csops?(pid, 0 /* CS_OPS_STATUS */, &flags, MemoryLayout<UInt32>.size) == 0
    }

    public func responsible(_ pid: Int32) -> ProcessAnswer<Int32> {
        guard let responsibleCall else { return .missing }
        let owner = responsibleCall(pid)
        return owner > 0 ? .given(owner) : .refused
    }

    /// PROC_PIDUNIQIDENTIFIERINFO, 17: 56 bytes, the unique id at 16. PROC_PIDCOALITIONINFO, 20: 40 bytes, the resource
    /// coalition first. Both are in xnu's bsd/sys/proc_info_private.h, not in the SDK; another size is not this struct.
    public func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs> {
        guard let unique = Self.uniqueID(pid), let coalition = Self.coalition(pid) else { return .refused }
        return .given(ProcessIDs(unique: unique, coalition: coalition))
    }

    /// Told of the programs of all users.
    @Sendable static func uniqueID(_ pid: Int32) -> UInt64? { number(pid, 17, size: 56, at: 16) }
    @Sendable static func coalition(_ pid: Int32) -> UInt64? { number(pid, 20, size: 40, at: 0) }

    /// #3426: PROC_PIDUNIQIDENTIFIERINFO as the kernel gave it, for who needs its pid versions; nil: an error. 56 bytes:
    /// `struct proc_uniqidentifierinfo` in bsd/sys/proc_info_private.h of xnu-11417.101.15 (macOS 15.4). At 32 `p_idversion`, the
    /// version of the program itself, a new one at each start and exec; at 36 `p_orig_ppidversion`, the one its parent had when it
    /// started it, which stays. Before macOS 15.4 there is a 0 at 36.
    @Sendable package static func startInfo(_ pid: Int32) -> [UInt8]? { info(pid, 17) }

    private static func number(_ pid: Int32, _ flavor: Int32, size: Int, at place: Int) -> UInt64? {
        guard let info = info(pid, flavor), info.count == size else { return nil }
        return info.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: place, as: UInt64.self) }
    }

    /// As long as the kernel says it is.
    private static func info(_ pid: Int32, _ flavor: Int32) -> [UInt8]? {
        var info = [UInt8](repeating: 0, count: 128)   // more than either struct, so that a longer answer shows
        let size = proc_pidinfo(pid, flavor, 0, &info, Int32(info.count))
        return size > 0 ? Array(info.prefix(Int(size))) : nil
    }

    public func bundle(around program: String) -> ProcessBundle { ProcessBundle.read(around: program, file: file) }
}

// MARK: - Once per process

/// Keeps the facts of the processes that are in the list, under pid, start time and the program they run now. They are
/// asked for inside `fill`, which waits for them no longer than `limit`; what is left is asked in the next one. So a
/// paused or closed window asks nothing.
///
/// A call that hangs keeps its thread. The next `fill` goes on past it with another one, up to `mostHung` for the
/// kernel's calls and as many for files.
///
/// #3381: a signature can break while the program runs. So those that somebody sees, or that a rule or a search hides for their signature,
/// are asked for again: each after `again`, `mostAgain` in one `fill`. The old answer stays until the new one is there.
public final class ProcessFactBook: @unchecked Sendable {       // everything mutable only under the lock
    public static let usualLimit = 0.05
    static let mostHung = 4
    static let again = Duration.seconds(30), mostAgain = 16

    private struct Entry {
        let program: Int
        var asked = ProcessReads()
        /// Its sandbox was asked for in its first 10 s. A program enters it a moment after its start (a web page's after 20 ms),
        /// so a No from then is asked again.
        var isYoungNo = false
        var box = ProcessFactBox(ProcessFacts())
        /// #3381: when its signature was last asked for, and whether an answer to a further question is on its way.
        var signed: ContinuousClock.Instant?, isAskedAgain = false
    }
    private struct Job {
        let id: ProcessIdentity, program: Int, path: String?, fact: ProcessReads
        /// When the answer is from that this one is to replace. nil: there is none.
        var old: ContinuousClock.Instant?
    }
    private enum Lane: CaseIterable { case kernel, files }

    private static let work = DispatchQueue(label: "eu.illegible.prosper.process-facts", qos: .userInitiated, attributes: .concurrent)
    private static let clock = DispatchQueue(label: "eu.illegible.prosper.process-facts-clock", qos: .userInitiated)

    private let reader: any ProcessFactReader
    private let limit: Double
    private let lock = NSLock()
    private var entries: [ProcessIdentity: Entry] = [:]
    private var busy: [Lane: Int] = [:]
    private var isClosed = false

    public init(_ reader: any ProcessFactReader, limit: Double = usualLimit) { (self.reader, self.limit) = (reader, limit) }

    /// For the test that ended ones are dropped.
    var knownCount: Int { lock.withLock { entries.count } }

    /// Nothing more is asked, and what still comes is dropped.
    public func close() {
        lock.withLock {
            isClosed = true
            entries = [:]
        }
    }

    /// The rows with what is known of them; `first`: the ones on screen, asked before the others.
    /// `hidden`: #3381: those that a rule or a search hides for their signature. nil: no signature is asked for a second time.
    public func fill(_ rows: [ProcessRow], _ reads: ProcessReads, first: Set<ProcessIdentity> = [], hidden: Set<ProcessIdentity>? = nil) async -> [ProcessRow] {
        let wanted = reads.intersection(.facts)
        let jobs = lock.withLock { plan(rows, wanted, first, hidden) }
        if !jobs.isEmpty {
            let names = wanted.contains(.responsible) ? Dictionary(rows.map { ($0.id.pid, $0.name) }, uniquingKeysWith: { a, _ in a }) : [:]
            await run(jobs, names)
        }
        return lock.withLock {
            guard !entries.isEmpty else { return rows }
            var rows = rows
            for place in rows.indices {
                guard let entry = entries[rows[place].id], entry.program == rows[place].program else { continue }
                rows[place].box = entry.box
            }
            return rows
        }
    }

    /// Forgets what is not in the list or runs another program now, and says what is still to be asked.
    private func plan(_ rows: [ProcessRow], _ wanted: ProcessReads, _ first: Set<ProcessIdentity>, _ hidden: Set<ProcessIdentity>?) -> [Lane: [Job]] {
        guard !isClosed, !(wanted.isEmpty && entries.isEmpty) else { return [:] }
        let due = hidden != nil && wanted.contains(.signing) ? reader.now - Self.again : nil
        var seen: [Job] = [], unseen: [Job] = []
        var next: [ProcessIdentity: Entry] = [:]
        next.reserveCapacity(rows.count)
        var early: [Lane: [Job]] = [:], late: [Lane: [Job]] = [:]
        for row in rows {
            let old = entries[row.id].flatMap { $0.program == row.program ? $0 : nil }
            guard old != nil || !wanted.isEmpty else { continue }
            var entry = old ?? Entry(program: row.program)
            if entry.isYoungNo, entry.box.facts.isSandboxed == .given(false) { entry.asked.remove(.sandbox) }
            if wanted.contains(.sandbox), !entry.asked.contains(.sandbox) { entry.isYoungNo = row.age.map { $0 < 10 } ?? false }
            next[row.id] = entry
            if let due, let old = entry.signed, old <= due, !entry.isAskedAgain, entry.box.facts.signing.value != nil {
                let job = Job(id: row.id, program: row.program, path: row.path, fact: .signing, old: old)
                if first.contains(row.id) { seen.append(job) } else if hidden?.contains(row.id) == true { unseen.append(job) }
            }
            // One that is just being made still is its parent's copy.
            guard row.state != .starting, !entry.asked.isSuperset(of: wanted) else { continue }
            for fact in ProcessReads.eachFact where wanted.contains(fact) && !entry.asked.contains(fact) {
                let job = Job(id: row.id, program: row.program, path: row.path, fact: fact)
                let lane = fact == .bundle ? Lane.files : .kernel
                if first.contains(row.id) { early[lane, default: []].append(job) } else { late[lane, default: []].append(job) }
            }
        }
        entries = next
        var jobs = early.merging(late) { $0 + $1 }
        let again = Self.turn(seen, unseen)
        if !again.isEmpty { jobs[.kernel, default: []] += again }          // after what is not known at all
        return jobs
    }

    /// The oldest answers first; half of the places for each kind, and what one does not need is the other's.
    private static func turn(_ seen: [Job], _ unseen: [Job]) -> [Job] {
        func oldest(_ jobs: [Job], _ count: Int) -> [Job] {
            Array(jobs.sorted { ($0.old ?? .now, $0.id.pid) < ($1.old ?? .now, $1.id.pid) }.prefix(count))
        }
        let own = min(seen.count, max(mostAgain / 2, mostAgain - unseen.count))
        return oldest(seen, own) + oldest(unseen, mostAgain - own)
    }

    private func run(_ jobs: [Lane: [Job]], _ names: [Int32: String]) async {
        let end = DispatchTime.now() + limit
        await withCheckedContinuation { waiting in
            let once = Once(waiting), all = DispatchGroup()
            for (lane, jobs) in jobs {
                Self.work.async(group: all) { self.ask(jobs, names, lane, until: end) }
            }
            all.notify(queue: Self.clock) { once.go() }
            Self.clock.asyncAfter(deadline: end) { once.go() }
        }
    }

    private final class Once: @unchecked Sendable {             // used on `clock` only
        private var waiting: CheckedContinuation<Void, Never>?
        init(_ waiting: CheckedContinuation<Void, Never>) { self.waiting = waiting }
        func go() {
            waiting?.resume()
            waiting = nil
        }
    }

    /// At least one is asked each time, so a slow Mac gets on too.
    private func ask(_ jobs: [Job], _ names: [Int32: String], _ lane: Lane, until end: DispatchTime) {
        let isFree = lock.withLock {
            guard busy[lane, default: 0] < Self.mostHung else { return false }
            busy[lane, default: 0] += 1
            return true
        }
        guard isFree else { return }
        defer { lock.withLock { busy[lane, default: 0] -= 1 } }
        var isFirst = true
        for job in jobs where isFirst || DispatchTime.now() < end {
            guard take(job) else { continue }
            isFirst = false
            let pid = job.id.pid
            switch job.fact {
            case .signing where job.old != nil: renew(job, reader.signing(pid))
            case .signing: put(job, \.signing, reader.signing(pid))
            case .sandbox: put(job, \.isSandboxed, reader.isSandboxed(pid))
            case .responsible:
                put(job, \.responsible, reader.responsible(pid).map { ProcessResponsible(pid: $0, name: names[$0]) })
            case .ids: put(job, \.ids, reader.ids(pid))
            default: put(job, \.bundle, job.path.map { .given(reader.bundle(around: $0)) } ?? .refused)
            }
        }
    }

    /// false: another `fill` has asked it, the process is gone or runs another program, or the window is closed.
    private func take(_ job: Job) -> Bool {
        lock.withLock {
            guard var entry = entries[job.id], entry.program == job.program else { return false }
            if let old = job.old {
                guard entry.signed == old, !entry.isAskedAgain else { return false }
                (entry.signed, entry.isAskedAgain) = (reader.now, true)
                entries[job.id] = entry
                return true
            }
            guard !entry.asked.contains(job.fact) else { return false }
            if job.fact == .signing { entry.signed = reader.now }
            entry.asked.formUnion(job.fact)
            var facts = entry.box.facts
            switch job.fact {
            case .signing: facts.signing = .late
            case .sandbox: facts.isSandboxed = .late
            case .responsible: facts.responsible = .late
            case .ids: facts.ids = .late
            default: facts.bundle = .late
            }
            entry.box = ProcessFactBox(facts)
            entries[job.id] = entry
            return true
        }
    }

    /// Where the kernel does not say it this time (a program that ends), what it said before stays.
    private func renew(_ job: Job, _ answer: ProcessAnswer<ProcessSigning>) {
        lock.withLock {
            guard var entry = entries[job.id], entry.program == job.program else { return }
            entry.isAskedAgain = false
            var facts = entry.box.facts
            if answer.value != nil, facts.signing != answer {
                facts.signing = answer
                entry.box = ProcessFactBox(facts)
            }
            entries[job.id] = entry
        }
    }

    private func put<Value>(_ job: Job, _ place: WritableKeyPath<ProcessFacts, ProcessAnswer<Value>>, _ answer: ProcessAnswer<Value>) {
        lock.withLock {
            guard let entry = entries[job.id], entry.program == job.program else { return }
            var facts = entry.box.facts
            facts[keyPath: place] = answer
            entries[job.id]?.box = ProcessFactBox(facts)
        }
    }
}
