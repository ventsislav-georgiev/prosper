// #3148: the background jobs of launchd: what their property lists say, and which of them run. Only looking.
//
// What runs comes from SMCopyAllJobDictionaries: no child process, both domains in about 2 ms each on macOS 27 (launchctl
// list takes 80). It is deprecated, so it is looked up by its name: a macOS without it says "not told" and Prosper still starts.

import Darwin
import Foundation
import os

public enum LaunchDomain: Sendable, Hashable, CaseIterable { case user, system }

/// A folder that launchd takes property lists from.
public struct LaunchFolder: Sendable, Equatable {
    public enum Place: Sendable, CaseIterable { case own, agents, daemons, appleAgents, appleDaemons }
    public let path: String, place: Place
    public init(_ path: String, _ place: Place) { (self.path, self.place) = (path, place) }

    /// `home`: of the person whose agents these are.
    public static func usual(home: String) -> [LaunchFolder] {
        [LaunchFolder(home + "/Library/LaunchAgents", .own), LaunchFolder("/Library/LaunchAgents", .agents), LaunchFolder("/Library/LaunchDaemons", .daemons),
         LaunchFolder("/System/Library/LaunchAgents", .appleAgents), LaunchFolder("/System/Library/LaunchDaemons", .appleDaemons)]
    }
}

extension LaunchFolder.Place {
    public var domain: LaunchDomain { self == .daemons || self == .appleDaemons ? .system : .user }
    /// Nobody but Apple can write there.
    public var isApple: Bool { self == .appleAgents || self == .appleDaemons }
}

/// #3155: one condition of KeepAlive. `isWanted`: true or false in the file.
public enum LaunchKeepRule: Sendable, Equatable {
    case successfulExit(Bool), crashed(Bool), network(Bool), path(String, Bool), otherJob(String, Bool), afterFirstNeed(Bool)
    /// A key that Prosper does not know.
    case other(String)

    static func all(_ rules: [String: Any]) -> [LaunchKeepRule] {
        func each(_ value: Any?, _ make: (String, Bool) -> LaunchKeepRule) -> [LaunchKeepRule]? {
            (value as? [String: Any])?.sorted { $0.key < $1.key }.compactMap { name, value in (value as? Bool).map { make(name, $0) } }
        }
        return Array(rules.sorted { $0.key < $1.key }.flatMap { key, value -> [LaunchKeepRule] in
            let flag = value as? Bool, other = [LaunchKeepRule.other(key)]
            switch key {
            case "SuccessfulExit": return flag.map { [.successfulExit($0)] } ?? other
            case "Crashed": return flag.map { [.crashed($0)] } ?? other
            case "NetworkState": return flag.map { [.network($0)] } ?? other
            case "AfterInitialDemand": return flag.map { [.afterFirstNeed($0)] } ?? other
            case "PathState": return each(value) { .path($0, $1) } ?? other
            case "OtherJobEnabled": return each(value) { .otherJob($0, $1) } ?? other
            default: return other
            }
        }.prefix(LaunchPlist.mostWakes))
    }
}

/// #3155: one time of StartCalendarInterval, as it is written. What is nil fits always.
public struct LaunchTime: Sendable, Equatable {
    public internal(set) var month: Int?, day: Int?, weekday: Int?, hour: Int?, minute: Int?
    init(_ all: [String: Any]) {
        func number(_ key: String) -> Int? { all[key] as? Int }
        (month, day, weekday, hour, minute) = (number("Month"), number("Day"), number("Weekday"), number("Hour"), number("Minute"))
    }
}

/// What one property list says. The texts are a foreign program's. Of EnvironmentVariables only the names are taken: the
/// values can be secrets.
public struct LaunchPlist: Sendable, Equatable {
    public enum Problem: Sendable, Equatable { case unreadable, notDictionary, tooLarge, link, noLabel }
    public enum KeepAlive: Sendable, Equatable { case no, always, sometimes(afterStart: Bool) }

    public static let largest = 1 << 20, mostArguments = 256, mostWakes = 64
    public let path: String, place: LaunchFolder.Place
    /// Without ".plist".
    public let file: String
    public internal(set) var problem: Problem?
    public internal(set) var label: String?
    public internal(set) var program: String?
    public internal(set) var arguments: [String] = []
    public internal(set) var user: String?
    public internal(set) var runsAtLoad = false, keepAlive = KeepAlive.no
    public internal(set) var interval: Int?, throttle: Int?
    /// How many times of the calendar.
    public internal(set) var times = 0
    public internal(set) var watched: [String] = [], queues: [String] = [], sockets: [String] = [], machNames: [String] = []
    public internal(set) var hasEvents = false
    // #3155: for the window of one service.
    /// `program` is written as a path inside the app that registered the job.
    public internal(set) var isInBundle = false
    /// How many the file has; `arguments` has the first of them.
    public internal(set) var argumentCount = 0
    public internal(set) var rules: [LaunchKeepRule] = [], calendar: [LaunchTime] = [], startsOnMount = false
    /// Names only.
    public internal(set) var variables: [String] = []
    /// Only what it is without a word of launchctl enable or disable.
    public internal(set) var isDisabled = false
    public internal(set) var date: Date?
    /// The program's file is not there. false too where Prosper does not look.
    public internal(set) var isProgramMissing = false

    init(path: String, place: LaunchFolder.Place) {
        (self.path, self.place) = (path, place)
        file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    mutating func take(_ all: [String: Any]) {
        func text(_ key: String) -> String? { (all[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func names(_ value: Any?) -> [String] {
            let found = (value as? [String: Any])?.keys.sorted() ?? (value as? [Any])?.compactMap { $0 as? String } ?? (value as? String).map { [$0] } ?? []
            return Array(found.prefix(Self.mostWakes))
        }
        label = text("Label")
        if label == nil { problem = .noLabel }
        arguments = Array((all["ProgramArguments"] as? [Any] ?? []).lazy.compactMap { $0 as? String }.prefix(Self.mostArguments))
        program = text("Program") ?? arguments.first.flatMap { $0.isEmpty ? nil : $0 } ?? text("BundleProgram")
        user = text("UserName")
        runsAtLoad = all["RunAtLoad"] as? Bool ?? false
        if let rules = all["KeepAlive"] as? [String: Any] {
            keepAlive = .sometimes(afterStart: rules["SuccessfulExit"] != nil)      // launchd.plist(5): it implies RunAtLoad
        } else if all["KeepAlive"] as? Bool == true {
            keepAlive = .always
        }
        interval = (all["StartInterval"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        throttle = all["ThrottleInterval"] as? Int
        times = (all["StartCalendarInterval"] as? [Any])?.count ?? (all["StartCalendarInterval"] is [String: Any] ? 1 : 0)
        (watched, queues) = (names(all["WatchPaths"]), names(all["QueueDirectories"]))
        (sockets, machNames) = (names(all["Sockets"]), names(all["MachServices"]))
        hasEvents = (all["LaunchEvents"] as? [String: Any])?.isEmpty == false
        isDisabled = all["Disabled"] as? Bool ?? false
        isInBundle = text("Program") == nil && arguments.first?.isEmpty != false && program != nil
        argumentCount = (all["ProgramArguments"] as? [Any])?.count ?? 0
        rules = (all["KeepAlive"] as? [String: Any]).map(LaunchKeepRule.all) ?? []
        let times = (all["StartCalendarInterval"] as? [Any]) ?? (all["StartCalendarInterval"] as? [String: Any]).map { [$0] } ?? []
        calendar = times.lazy.compactMap { $0 as? [String: Any] }.prefix(Self.mostWakes).map(LaunchTime.init)
        startsOnMount = all["StartOnMount"] as? Bool ?? false
        variables = names((all["EnvironmentVariables"] as? [String: Any]))
    }

    /// A link is followed only in Apple's folders, which nobody else can write; elsewhere it may lead anywhere.
    static func read(_ path: String, _ place: LaunchFolder.Place) -> LaunchPlist {
        var one = LaunchPlist(path: path, place: place)
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (place.isApple ? 0 : O_NOFOLLOW))
        guard fd >= 0 else {
            one.problem = errno == ELOOP ? .link : .unreadable
            return one
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var about = stat()
        guard fstat(fd, &about) == 0, about.st_mode & S_IFMT == S_IFREG else {
            one.problem = .unreadable
            return one
        }
        one.date = Date(timeIntervalSince1970: TimeInterval(about.st_mtimespec.tv_sec))
        guard about.st_size <= off_t(largest) else {
            one.problem = .tooLarge
            return one
        }
        guard let data = try? file.read(upToCount: largest + 1) ?? Data() else {
            one.problem = .unreadable
            return one
        }
        guard data.count <= largest else {          // it grew meanwhile
            one.problem = .tooLarge
            return one
        }
        guard let value = try? PropertyListSerialization.propertyList(from: data, format: nil) else {
            one.problem = .unreadable
            return one
        }
        guard let all = value as? [String: Any] else {
            one.problem = .notDictionary
            return one
        }
        one.take(all)
        // Not where macOS would ask the person first.
        if let program = one.program, program.hasPrefix("/"), !ProcessBundle.isGuarded(program) {
            one.isProgramMissing = lstat(program, &about) != 0 && errno == ENOENT
        }
        return one
    }
}

/// A job as launchd has it now.
public struct LaunchLoaded: Sendable, Equatable {
    public let label: String
    public internal(set) var pid: Int32?
    /// As wait(2) gives it.
    public internal(set) var status: Int32?
    public internal(set) var program: String?
    public internal(set) var arguments: [String] = []
    /// false: it is kept running.
    public internal(set) var isOnDemand: Bool?

    init(label: String, pid: Int32? = nil, status: Int32? = nil, program: String? = nil, arguments: [String] = [], isOnDemand: Bool? = nil) {
        (self.label, self.pid, self.status, self.program, self.arguments, self.isOnDemand) = (label, pid, status, program, arguments, isOnDemand)
    }

    init?(_ all: [String: Any]) {
        guard let label = all["Label"] as? String, !label.isEmpty else { return nil }
        self.init(label: label, pid: (all["PID"] as? NSNumber)?.int32Value, status: (all["LastExitStatus"] as? NSNumber)?.int32Value, program: all["Program"] as? String,
                  arguments: Array((all["ProgramArguments"] as? [Any] ?? []).lazy.compactMap { $0 as? String }.prefix(LaunchPlist.mostArguments)),
                  isOnDemand: all["OnDemand"] as? Bool)
        if let pid, pid <= 0 { self.pid = nil }
    }
}

/// How the last run ended.
public enum LaunchExit: Sendable, Equatable {
    case code(Int32), signal(Int32)
    /// WIFSIGNALED and WEXITSTATUS, which Swift does not have.
    public init(status: Int32) { self = status & 0x7F == 0 ? .code(status >> 8 & 0xFF) : .signal(status & 0x7F) }
}

public struct LaunchJob: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable { case running(Int32), stopped, notLoaded, notTold }
    public enum Start: Sendable, Equatable { case always, atStart, schedule, onDemand, disabled, notTold }

    public let id: String, label: String, domain: LaunchDomain
    public let plist: LaunchPlist?, loaded: LaunchLoaded?
    public let state: State
    /// nil: not told.
    public let isDisabled: Bool?
    /// Another file with this label for the same domain; launchd has loaded one of them.
    public internal(set) var twin: String?
    /// #3149: `isDisabled` is from an older answer, of then: macOS did not tell it since.
    public internal(set) var disabledRead: Date?

    public var program: String? { plist?.program ?? loaded?.program }
    public var arguments: [String] { plist.map { $0.arguments.isEmpty ? loaded?.arguments ?? [] : $0.arguments } ?? loaded?.arguments ?? [] }
    public var exit: LaunchExit? { loaded?.status.map(LaunchExit.init) }

    /// By the folder that only Apple can write. A label alone proves nothing: anybody can call a job com.apple.something, and
    /// let a shell of macOS run it.
    public var isApple: Bool {
        if let plist { return plist.place.isApple }
        guard label.hasPrefix("com.apple."), let program = loaded?.program else { return false }
        return ["/System/", "/usr/libexec/", "/usr/sbin/"].contains { program.hasPrefix($0) } && !program.contains("/../")
    }

    public var start: Start {
        if isDisabled == true { return .disabled }
        guard let plist, plist.problem == nil || plist.problem == .noLabel else {
            return loaded?.isOnDemand == false ? .always : .notTold
        }
        if isDisabled == nil, plist.isDisabled { return .notTold }
        switch plist.keepAlive {
        case .always: return .always
        case .sometimes(afterStart: true): return .atStart
        default: break
        }
        if plist.runsAtLoad { return .atStart }
        return plist.interval != nil || plist.times > 0 ? .schedule : .onDemand
    }
}

/// Where the jobs come from. A test gives its own folders and answers.
public struct LaunchJobSource: Sendable {
    var folders: [LaunchFolder]
    /// All jobs that launchd has loaded. nil: not told.
    var loaded: @Sendable (LaunchDomain) -> [LaunchLoaded]?
    /// What was enabled and disabled by hand, by label; it counts more than the property list. nil: not told.
    var disabled: @Sendable (LaunchDomain) async -> [String: Bool]?

    public init(folders: [LaunchFolder], loaded: @escaping @Sendable (LaunchDomain) -> [LaunchLoaded]?,
                disabled: @escaping @Sendable (LaunchDomain) async -> [String: Bool]?) {
        (self.folders, self.loaded, self.disabled) = (folders, loaded, disabled)
    }

    /// This Mac. `disabledText`: the answer of `launchctl print-disabled` for the domain, or nil.
    public static func live(home: String, disabledText: @escaping @Sendable (LaunchDomain) async -> String?) -> LaunchJobSource {
        LaunchJobSource(folders: LaunchFolder.usual(home: home), loaded: copyLoaded) { await disabledText($0).flatMap(overrides) }
    }

    /// Lines as "com.example.job" => disabled; older ones say true for it. nil: it is no such answer.
    static func overrides(_ text: String) -> [String: Bool]? {
        guard text.contains("disabled services") else { return nil }
        var all: [String: Bool] = [:]
        for line in text.split(separator: "\n") {
            guard let arrow = line.range(of: "\" => ", options: .backwards), let first = line.firstIndex(of: "\""), first < arrow.lowerBound else { continue }
            let label = String(line[line.index(after: first)..<arrow.lowerBound])
            switch line[arrow.upperBound...].trimmingCharacters(in: .whitespaces) {
            case "disabled", "true": all[label] = true
            case "enabled", "false": all[label] = false
            default: break
            }
        }
        return all
    }

    static func copyLoaded(_ domain: LaunchDomain) -> [LaunchLoaded]? {
        guard let library = dlopen("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement", RTLD_LAZY),
              let call = dlsym(library, "SMCopyAllJobDictionaries"),
              let name = dlsym(library, domain == .user ? "kSMDomainUserLaunchd" : "kSMDomainSystemLaunchd") else { return nil }
        typealias Copy = @convention(c) (CFString) -> Unmanaged<CFArray>?
        guard let found = unsafeBitCast(call, to: Copy.self)(name.load(as: CFString.self))?.takeRetainedValue() else { return nil }
        return (found as NSArray).compactMap { ($0 as? [String: Any]).flatMap(LaunchLoaded.init) }
    }
}

/// #3155: what came of looking at one job.
public enum LaunchLook: Sendable, Equatable {
    case there(LaunchJob)
    /// It has no file any more, and launchd does not know it.
    case gone
    /// Not in time, or launchd did not answer.
    case notTold
}

public struct LaunchReading: Sendable, Equatable {
    public internal(set) var jobs: [LaunchJob] = []
    /// The domains whose running jobs macOS did not tell.
    public internal(set) var untold: Set<LaunchDomain> = []
    /// Folders that are there and cannot be read.
    public internal(set) var unread: [String] = []
    /// Open apps, which launchd has as jobs too; the tab Processes has them.
    public internal(set) var apps = 0
    /// Nothing at all was told.
    public var isRefused: Bool { jobs.isEmpty && (untold.count == LaunchDomain.allCases.count || !unread.isEmpty) }
    public init() {}
}

/// One call at a time, given up after a limit. A stuck one keeps one thread, and is not asked again until it comes back.
final class LaunchCall<Value: Sendable>: Sendable {
    private let queue: DispatchQueue
    private let isOut = OSAllocatedUnfairLock(initialState: false)
    init(_ name: String) { queue = DispatchQueue(label: "eu.illegible.prosper.launch-\(name)", qos: .utility) }

    /// nil: it was not done in time, or an earlier one is still not.
    func ask(_ limit: Duration, _ call: @escaping @Sendable () -> Value) async -> Value? {
        guard isOut.withLock({ is_ in defer { is_ = true }; return !is_ }) else { return nil }
        let (answers, giving) = AsyncStream.makeStream(of: Value?.self, bufferingPolicy: .bufferingOldest(1))
        queue.async { [isOut] in
            let value = call()
            isOut.withLock { $0 = false }
            giving.yield(value)
            giving.finish()
        }
        let watch = Task {
            try? await Task.sleep(for: limit)
            giving.finish()
        }
        defer { watch.cancel() }
        for await answer in answers { return answer }
        return nil
    }
}

/// Reads the property lists when they may have changed, and what runs each time.
public actor LaunchJobReader {
    private struct Files: Sendable { let plists: [LaunchPlist], unread: [String], stamps: [String] }

    static let mostFiles = 5_000
    private let source: LaunchJobSource, limit: Duration
    private let files = LaunchCall<Files>("files"), running = LaunchCall<[LaunchDomain: [LaunchLoaded]]>("jobs"), dates = LaunchCall<[String]>("dates")
    private var known: Files?
    private var disabled: [LaunchDomain: [String: Bool]] = [:]
    /// #3149: when each of them was told; and the domains that did not tell it the last time, whose old answer stays.
    private var toldAt: [LaunchDomain: Date] = [:], missed: Set<LaunchDomain> = []
    /// #3149: for one job, beside the readings: neither has to wait for the other.
    private let looks = LaunchCall<Look>("look")
    private struct Look: Sendable { let plist: LaunchPlist?, loaded: [LaunchLoaded]? }
    nonisolated var folders: [LaunchFolder] { source.folders }
    private var last: LaunchReading?
    /// The last answer of each domain: with none now, its jobs stay in the list, and what they do is not told.
    private var before: [LaunchDomain: [LaunchLoaded]] = [:]
    /// For the tests: how often the folders were read.
    private(set) var filesRead = 0

    public init(_ source: LaunchJobSource, limit: Duration = .seconds(5)) { (self.source, self.limit) = (source, limit) }

    /// `isFull`: the property lists too, whatever the dates of their folders are. `isSame`: as the reading before.
    public func read(isFull: Bool) async -> (reading: LaunchReading, isSame: Bool) {
        let folders = source.folders, loaded = source.loaded
        var isDue = isFull || known == nil
        if !isDue, let now = await dates.ask(limit, { Self.stamps(folders) }) { isDue = now != known?.stamps }
        if isDue {
            // A stuck disk: what was known stays.
            if let new = await files.ask(limit, { Self.files(folders) }) { (known, filesRead) = (new, filesRead + 1) }
            for domain in LaunchDomain.allCases { hear(await source.disabled(domain), domain) }
        }
        let now = await running.ask(limit) {
            var all: [LaunchDomain: [LaunchLoaded]] = [:]
            for domain in LaunchDomain.allCases { all[domain] = loaded(domain) }
            return all
        } ?? [:]
        let reading = Self.joined(known?.plists ?? [], now, disabled, unread: known?.unread ?? folders.map(\.path), before: before, old: toldAt.filter { missed.contains($0.key) })
        before.merge(now) { $1 }
        defer { last = reading }
        return (reading, reading == last)
    }

    /// launchctl was refused, late or cut: what it said before still counts, with its date.
    private func hear(_ words: [String: Bool]?, _ domain: LaunchDomain) {
        guard let words else { return _ = missed.insert(domain) }
        (disabled[domain], toldAt[domain]) = (words, Date())
        missed.remove(domain)
    }

    /// #3149: the one job as it is this moment, with its property list read again; no reading of the list hears of it. nil: not
    /// told in time. `withDisabled`: whether it is disabled is asked too, and not told where there is no answer now.
    func now(_ asked: LaunchJob, withDisabled: Bool) async -> LaunchJob? {
        let loaded = source.loaded, domain = asked.domain, old = asked.plist, label = asked.label
        guard let seen = await looks.ask(limit, { Look(plist: old.map { LaunchPlist.read($0.path, $0.place) }, loaded: loaded(domain)?.filter { $0.label == label }) }) else { return nil }
        var words = disabled[domain]
        if withDisabled {
            words = await source.disabled(domain)
            hear(words, domain)
        }
        let all = Self.joined(seen.plist.map { [$0] } ?? [], seen.loaded.map { [domain: $0] } ?? [:], words.map { [domain: $0] } ?? [:]).jobs
        if let one = all.first(where: { $0.plist?.path == old?.path }) { return one }
        return LaunchJob(id: asked.id, label: label, domain: domain, plist: nil, loaded: nil, state: seen.loaded == nil ? .notTold : .notLoaded, isDisabled: words?[label], twin: nil)
    }

    /// #3155: as `now`, for the window of one service: its file may be gone, and launchd may still have the job.
    public func look(at asked: LaunchJob) async -> LaunchLook {
        let loaded = source.loaded, domain = asked.domain, old = asked.plist, label = asked.label
        let seen = await looks.ask(limit) { () -> Look in
            var about = stat(), plist: LaunchPlist?
            if let old, lstat(old.path, &about) == 0 || errno != ENOENT && errno != ENOTDIR { plist = LaunchPlist.read(old.path, old.place) }
            // The file may have another label by now.
            let label = plist.map { $0.label ?? $0.file } ?? label
            return Look(plist: plist, loaded: loaded(domain)?.filter { $0.label == label })
        }
        guard let seen else { return .notTold }
        if seen.plist == nil {
            guard let jobs = seen.loaded else { return .notTold }
            if jobs.isEmpty { return .gone }
        }
        hear(await source.disabled(domain), domain)
        let all = Self.joined(seen.plist.map { [$0] } ?? [], seen.loaded.map { [domain: $0] } ?? [:], disabled, old: toldAt.filter { missed.contains($0.key) }).jobs
        guard var one = all.first(where: { $0.plist?.path == seen.plist?.path }) else { return .notTold }
        one.twin = asked.twin           // the other files were not read
        return .there(one)
    }

    private static func stamps(_ folders: [LaunchFolder]) -> [String] {
        folders.map { folder in
            var about = stat()
            return stat(folder.path, &about) == 0 ? "\(about.st_ino) \(about.st_mtimespec.tv_sec) \(about.st_mtimespec.tv_nsec)" : ""
        }
    }

    /// The dates come first: a file that is put there meanwhile is read the next time.
    private static func files(_ folders: [LaunchFolder]) -> Files {
        let stamps = stamps(folders)
        var all: [LaunchPlist] = [], unread: [String] = []
        for (folder, stamp) in zip(folders, stamps) where !stamp.isEmpty {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
                unread.append(folder.path)
                continue
            }
            all += names.filter { $0.hasSuffix(".plist") && !$0.hasPrefix(".") }.sorted().prefix(mostFiles).map { name in
                autoreleasepool { LaunchPlist.read(folder.path + "/" + name, folder.place) }
            }
        }
        return Files(plists: all, unread: unread, stamps: stamps)
    }

    static func joined(_ plists: [LaunchPlist], _ loaded: [LaunchDomain: [LaunchLoaded]], _ disabled: [LaunchDomain: [String: Bool]], unread: [String] = [],
                       before: [LaunchDomain: [LaunchLoaded]] = [:], old: [LaunchDomain: Date] = [:]) -> LaunchReading {
        struct Key: Hashable { let domain: LaunchDomain, label: String }
        var now: [Key: LaunchLoaded] = [:], paths: [Key: [String]] = [:]
        for (domain, jobs) in loaded { for job in jobs { now[Key(domain: domain, label: job.label)] = job } }
        func key(_ plist: LaunchPlist) -> Key { Key(domain: plist.place.domain, label: plist.label ?? plist.file) }
        for plist in plists { paths[key(plist), default: []].append(plist.path) }

        func job(_ id: String, _ key: Key, _ plist: LaunchPlist?, was: LaunchLoaded? = nil) -> LaunchJob {
            let one = now[key], isTold = loaded[key.domain] != nil, words = disabled[key.domain]
            let isKnown = plist.map { $0.problem == nil || $0.problem == .noLabel } ?? false
            return LaunchJob(id: id, label: key.label, domain: key.domain, plist: plist, loaded: one ?? was,
                             state: one.map { $0.pid.map { .running($0) } ?? .stopped } ?? (isTold ? .notLoaded : .notTold),
                             // What was said by hand, else the property list where it can be read.
                             isDisabled: words.flatMap { $0[key.label] ?? (isKnown ? plist?.isDisabled : one == nil ? nil : false) },
                             twin: paths[key]?.first { $0 != plist?.path }, disabledRead: words == nil ? nil : old[key.domain])
        }
        var reading = LaunchReading()
        reading.unread = unread
        reading.untold = Set(LaunchDomain.allCases.filter { loaded[$0] == nil })
        reading.jobs = plists.map { job($0.path, key($0), $0) }
        for domain in LaunchDomain.allCases {
            var seen = Set<String>()
            let old = loaded[domain] == nil ? (before[domain] ?? []).map { LaunchLoaded(label: $0.label, program: $0.program, arguments: $0.arguments) } : nil
            for one in loaded[domain] ?? old ?? [] where seen.insert(one.label).inserted {
                let key = Key(domain: domain, label: one.label)
                guard paths[key] == nil else { continue }
                if domain == .user, one.label.hasPrefix("application.") { reading.apps += 1 } else { reading.jobs.append(job("\(domain) \(one.label)", key, nil, was: one)) }
            }
        }
        return reading
    }
}
