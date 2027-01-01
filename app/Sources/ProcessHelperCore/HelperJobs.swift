import Foundation
import ProtectedPrograms

// #3655: the jobs of the whole Mac, launchd's system domain: which one is meant, whether an administrator may be asked about it, what
// launchctl is given, and what came of it. Pure, and connected to nothing: what is read comes by HelperJobEyes, the words go nowhere.

/// What the helper may be asked to do with a job. The numbers are for the wire.
package enum HelperJobAct: UInt32, Sendable, CaseIterable {
    case start = 1, restart, stop, load, unload, switchOn, switchOff

    /// What it does to the job's program at the worst. A restart ends it by force; so does launchd after an unload, when the program
    /// takes too long.
    var asked: ActionVerdict.Action { self == .restart || self == .unload ? .forceEnd : .end }

    /// Root starts nothing by it, now or later: then it does not matter who else could have changed the file or the program.
    var onlyTakesAway: Bool { self == .stop || self == .unload || self == .switchOff }
}

/// A job as the app names it: the SHA-256 of its label as four numbers, the first bytes first. No text crosses the connection.
package struct HelperJobKey: Sendable, Hashable {
    package let first: UInt64, second: UInt64, third: UInt64, fourth: UInt64
    package init(_ first: UInt64, _ second: UInt64, _ third: UInt64, _ fourth: UInt64) {
        (self.first, self.second, self.third, self.fourth) = (first, second, third, fourth)
    }
}

/// A job that launchd has loaded.
package struct HelperJobLoaded: Sendable, Equatable {
    package var label: String
    package var pid: Int32?
    package var program: String?
    /// false: launchd keeps it running.
    package var isOnDemand: Bool?
    /// With the program's own name first, as launchd has them.
    package var arguments: [String] = []
    package init(label: String, pid: Int32? = nil, program: String? = nil, isOnDemand: Bool? = nil) {
        (self.label, self.pid, self.program, self.isOnDemand) = (label, pid, program, isOnDemand)
    }
}

/// A property list in one of the two folders that launchd takes the jobs of the whole Mac from.
package struct HelperJobFile: Sendable, Equatable {
    package enum KeepAlive: Sendable, Equatable { case no, always, sometimes }
    package var path: String
    /// The name of the file where it cannot be read.
    package var label: String
    package var program: String?
    package var arguments: [String] = []
    /// What the file itself says; launchd's own word counts more. nil: it says nothing.
    package var isOff: Bool?
    package var keepAlive = KeepAlive.no
    /// Seconds between two starts, when the file has a number of its own.
    package var throttle: Int?
    /// SHA-256 of all of it. nil: it is no property list that can be read.
    package var digest: Data?
    package init(path: String, label: String, program: String? = nil, digest: Data? = nil) {
        (self.path, self.label, self.program, self.digest) = (path, label, program, digest)
    }
}

/// What lies at a path, itself and not what a link leads to.
package struct HelperPathFacts: Sendable, Equatable {
    package enum Kind: Sendable { case file, folder, link, other, missing }
    /// Another file, or the same one changed: the time is the one that nobody can set.
    package struct Mark: Sendable, Equatable {
        package var device: Int32 = 0, inode: UInt64 = 0, size: Int64 = 0, seconds = 0, nanoseconds = 0
        package init() {}
    }
    package var kind: Kind
    package var owner: uid_t
    package var mode: mode_t
    /// A list of rights beside the mode gives somebody something, or it cannot be read.
    package var hasGrants = false
    /// The volume does not keep owners: everybody counts as the owner there.
    package var ignoresOwners = false
    package var mark = Mark()
    package init(_ kind: Kind, owner: uid_t, mode: mode_t) { (self.kind, self.owner, self.mode) = (kind, owner, mode) }
}

/// Why somebody else than root could change what lies at a path. `inFolder`: it is a folder above it.
package enum HelperPathFault: Error, Sendable, Equatable {
    case owner(inFolder: Bool), mode(inFolder: Bool), grants(inFolder: Bool), volume(inFolder: Bool), link(inFolder: Bool)
    /// Not there, no plain file, or no plain path from the top.
    case unclear

    /// From the top down: once a folder is root's alone, nobody else can change what comes next while this looks on.
    static func find(_ path: String, _ look: (String) -> HelperPathFacts?) -> Result<HelperPathFacts.Mark, HelperPathFault> {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard path.hasPrefix("/"), !path.utf8.contains(0), !parts.isEmpty, parts.allSatisfy({ !["", ".", ".."].contains($0) }) else { return .failure(.unclear) }
        var place = ""
        guard let top = look("/") else { return .failure(.unclear) }
        if let why = of(top, isLast: false) { return .failure(why) }
        for (number, part) in parts.enumerated() {
            place += "/" + part
            let isLast = number == parts.count - 1
            guard let facts = look(place) else { return .failure(.unclear) }
            if let why = of(facts, isLast: isLast) { return .failure(why) }
            if isLast { return .success(facts.mark) }
        }
        return .failure(.unclear)
    }

    private static func of(_ facts: HelperPathFacts, isLast: Bool) -> HelperPathFault? {
        if facts.kind == .link { return .link(inFolder: !isLast) }
        guard facts.kind == (isLast ? .file : .folder) else { return .unclear }
        if facts.ignoresOwners { return .volume(inFolder: !isLast) }
        if facts.owner != 0 { return .owner(inFolder: !isLast) }
        if facts.mode & 0o022 != 0 { return .mode(inFolder: !isLast) }
        return facts.hasGrants ? .grants(inFolder: !isLast) : nil
    }

    /// For HelperJobRefusal.all.
    fileprivate static let all: [HelperPathFault] = [false, true].flatMap {
        [.owner(inFolder: $0), .mode(inFolder: $0), .grants(inFolder: $0), .volume(inFolder: $0), .link(inFolder: $0)]
    } + [.unclear]

    fileprivate var words: String {
        switch self {
        case .owner(let inFolder): inFolder ? "a folder above it belongs to another user" : "it belongs to another user"
        case .mode(let inFolder): inFolder ? "others than its owner may change a folder above it" : "others than its owner may change it"
        case .grants(let inFolder): inFolder ? "a folder above it gives others more rights" : "it gives others more rights"
        case .volume: "its volume does not keep owners"
        case .link(let inFolder): inFolder ? "a folder above it is a link" : "it is a link"
        case .unclear: "it is not there, or is no plain file"
        }
    }
}

/// Why nobody is asked about a job.
package enum HelperJobRefusal: Error, Sendable, Equatable {
    package enum Part: Sendable, CaseIterable { case file, program, argument }
    /// The list or the files could not be read.
    case notTold
    case noSuchJob
    case twoJobs
    /// The label has signs that are not passed on.
    case label
    /// Apple's own, by its label or the place of its file.
    case system
    case prosper
    case program(ActionVerdict.Reason)
    /// Which program it runs is not told by a full path.
    case programNotTold
    /// Its process is another one from one moment to the next, or cannot be looked at.
    case processNotTold
    case fileUnreadable
    case changeable(Part, HelperPathFault)
    case noFile, isLoaded, notLoaded, runs, runsNot, isOff
    /// #3688: another maker's job can run a shell of macOS: whose it is, the program does not tell.
    case programOfMacOS

    package var sentence: String {
        switch self {
        case .notTold: "macOS did not tell which jobs there are."
        case .noSuchJob: "There is no such job any more."
        case .twoJobs: "Two jobs have this label, so Prosper leaves both alone."
        case .label: "Its label has signs that Prosper does not pass on."
        case .system: "This job is a part of macOS, so Prosper leaves it alone."
        case .prosper: "This is a part of Prosper, and Prosper does not do this to itself."
        case .program(let why): why.sentence
        case .programNotTold: "Prosper could not find out which program this job runs, so it leaves it alone."
        case .processNotTold: "Prosper could not check the process of this job, so it leaves it alone."
        case .fileUnreadable: "The property list of this job cannot be read, so Prosper leaves it alone."
        case .changeable(.file, let why): "Not only an administrator could have changed the property list of this job: \(why.words)."
        case .changeable(.program, let why): "Not only an administrator could have changed the program of this job: \(why.words)."
        case .changeable(.argument, let why): "Not only an administrator could have changed a file that this job is started with: \(why.words)."
        case .noFile: "This job has no property list in the folders of macOS, so it cannot be loaded."
        case .isLoaded: "This job is loaded already."
        case .notLoaded: "This job is not loaded. Load it first."
        case .runs: "This job runs already."
        case .runsNot: "This job does not run."
        case .isOff: "This job is switched off. Switch it on first."
        case .programOfMacOS: "This job runs a program of macOS, so Prosper cannot tell whose job it is and leaves it alone."
        }
    }
}

extension HelperJobRefusal {
    /// #3679: for the wire: the place in this list, from 1 on. What can grow stands at the end. Another list needs a higher ProcessHelper.version.
    package static let all: [HelperJobRefusal] = [.notTold, .noSuchJob, .twoJobs, .label, .system, .prosper, .programNotTold, .processNotTold, .fileUnreadable,
                                                  .noFile, .isLoaded, .notLoaded, .runs, .runsNot, .isOff, .programOfMacOS]
        + Part.allCases.flatMap { part in HelperPathFault.all.map { .changeable(part, $0) } } + ActionVerdict.Reason.allCases.map { .program($0) }

    /// 0: it is not in the list.
    package var number: Int32 { Self.all.firstIndex(of: self).map { Int32($0) + 1 } ?? 0 }
    package init?(number: Int32) {
        guard number > 0, Int(number) <= Self.all.count else { return nil }
        self = Self.all[Int(number) - 1]
    }
}

/// What the helper finds out about jobs itself, anew at each call.
package struct HelperJobEyes {
    /// Processes, and which makers protect this Mac.
    package var programs: HelperEyes
    /// Of a program's file, by its signature. nil: not to be had.
    package var file: (_ path: String) -> ProgramFacts?
    /// HelperJobsLive.loaded. nil: not told.
    package var loaded: () -> [HelperJobLoaded]?
    /// HelperJobsLive.files. nil: not told.
    package var files: () -> [HelperJobFile]?
    /// Whether the job is switched off, by launchd's own word and then by its file. nil: not told.
    package var isOff: (_ label: String) -> Bool?
    /// HelperJobsLive.facts. nil: not to be seen; nothing there is `missing`.
    package var path: (String) -> HelperPathFacts?

    package init(programs: HelperEyes, file: @escaping (String) -> ProgramFacts?, loaded: @escaping () -> [HelperJobLoaded]?,
                 files: @escaping () -> [HelperJobFile]?, isOff: @escaping (String) -> Bool?, path: @escaping (String) -> HelperPathFacts?) {
        (self.programs, self.file, self.loaded, self.files, self.isOff, self.path) = (programs, file, loaded, files, isOff, path)
    }
}

/// What the list says after an act. Never how launchctl ended.
package enum HelperJobOutcome: Int32, Sendable, CaseIterable {
    case runs = 1
    /// Loaded, without a process.
    case loaded
    case notLoaded
    case anotherProcess
    /// The process from before is still there.
    case sameProcess
    /// launchd keeps the job running: it ended, and starts again by itself.
    case startsAgain
    case isOn, isOff
    /// Not known yet: launchctl was cut off, or macOS does not tell. Never a failure.
    case notKnownYet
}

/// One job that may be asked about, as it was then. Made by `find` alone.
package struct HelperJobAsk: Sendable, Equatable {
    /// All that has to be the same when the yes is used.
    struct Seen: Sendable, Equatable {
        /// Of an argument: a log grows between the question and the yes. Only root could put another text in it: the whole path is judged again.
        struct Place: Sendable, Equatable { let device: Int32, inode: UInt64 }
        var label: String, file: HelperJobFile?, fileMark: HelperPathFacts.Mark? = nil
        var programs: [String] = [], marks: [HelperPathFacts.Mark?] = [], codes: [Data?] = []
        /// Root reads or runs these files too. nil: no file is there.
        var arguments: [String: Place?] = [:]
        var isLoaded: Bool, keepAlive: HelperJobFile.KeepAlive
        var process: ProcessRef?
    }

    package let act: HelperJobAct
    let key: HelperJobKey, seen: Seen
    fileprivate init(_ act: HelperJobAct, _ key: HelperJobKey, _ seen: Seen) { (self.act, self.key, self.seen) = (act, key, seen) }

    /// For the log: a number is all that it gets of a job. 0: it does not run.
    package var pid: Int32 { seen.process?.pid ?? 0 }

    // MARK: finding

    /// The job with this key in the helper's own list, and whether an administrator may be asked. `digest`: HelperJobKey.init(label:).
    package static func find(_ key: HelperJobKey, _ act: HelperJobAct, _ eyes: HelperJobEyes,
                             digest: (String) -> HelperJobKey) -> Result<HelperJobAsk, HelperJobRefusal> {
        do throws(HelperJobRefusal) { return .success(HelperJobAsk(act, key, try look(key, act, eyes, digest))) } catch { return .failure(error) }
    }

    private static func look(_ key: HelperJobKey, _ act: HelperJobAct, _ eyes: HelperJobEyes,
                             _ digest: (String) -> HelperJobKey) throws(HelperJobRefusal) -> Seen {
        guard let allLoaded = eyes.loaded(), let allFiles = eyes.files() else { throw .notTold }
        let jobs = allLoaded.filter { digest($0.label) == key }, files = allFiles.filter { digest($0.label) == key }
        guard jobs.count <= 1, files.count <= 1 else { throw .twoJobs }
        let job = jobs.first, file = files.first
        guard let label = job?.label ?? file?.label else { throw .noSuchJob }
        guard isPlain(label) else { throw .label }
        let small = label.lowercased()
        if small.hasPrefix("com.apple.") || file?.path.hasPrefix("/System/") == true { throw .system }
        if small == ours || small.hasPrefix(ours + ".") { throw .prosper }

        var seen = Seen(label: label, file: file, isLoaded: job != nil,
                        keepAlive: file?.digest != nil ? file?.keepAlive ?? .no : job?.isOnDemand == false ? .always : .no)
        if let file {
            guard file.digest != nil else { throw .fileUnreadable }
            seen.fileMark = try mark(file.path, .file, act, eyes)
        }
        // What launchd has loaded can be older than the file: both programs count.
        if let job { seen.programs.append(try full(job.program)) }
        if let file {
            let program = try full(file.program)
            if !seen.programs.contains(program) { seen.programs.append(program) }
        }
        let teams = eyes.programs.teams()
        for program in seen.programs {
            // No process yet: a number that is neither 0, 1 nor the helper's.
            let facts: ProgramFacts
            if act.onlyTakesAway, act == .stop || job?.pid == nil, eyes.path(program)?.kind == .missing {
                // Removed, and its job is left. Only the path is there to judge: one of macOS' places is refused all the same. A stop
                // has a process, which is judged below.
                facts = removed(program)
            } else {
                guard let read = eyes.file(program) else { throw .program(.unreadable) }
                facts = read
            }
            try judge(facts, pid: .max, act, eyes, teams)
            seen.marks.append(try mark(program, .program, act, eyes))
            seen.codes.append(facts.codeHash)
        }
        if !act.onlyTakesAway {
            for argument in (job?.arguments ?? []) + (file?.arguments ?? [])
            where argument.hasPrefix("/") && !seen.programs.contains(argument) && !seen.arguments.keys.contains(argument) {
                let path = real(argument, eyes)
                // Nothing is there, or no file: then one that appears after the yes makes it another job.
                if let facts = eyes.path(path), ![.file, .link].contains(facts.kind) { seen.arguments.updateValue(nil, forKey: argument); continue }
                seen.arguments.updateValue(try mark(path, .argument, act, eyes).map { Seen.Place(device: $0.device, inode: $0.inode) }, forKey: argument)
            }
        }
        if let pid = job?.pid {
            // The process can be another program than the file: one starts the other.
            guard case .found(let ref) = eyes.programs.look(pid) else { throw .processNotTold }
            let (result, facts) = ref.read(ours: eyes.programs.ours, eyes.programs.look) { eyes.programs.facts(ref) }
            if result == .notAllowed { throw pid == eyes.programs.ours ? .prosper : .program(.core) }
            guard result == .done, let facts else { throw .processNotTold }
            try judge(facts, pid: pid, act, eyes, teams)
            seen.process = ref
        }
        try fits(act, seen, eyes)
        return seen
    }

    /// Two links at the top come with macOS, and ordinary jobs name their settings and logs by them. No other link is followed, here or further down.
    private static func real(_ argument: String, _ eyes: HelperJobEyes) -> String {
        let top = argument.dropFirst().prefix { $0 != "/" }
        guard top == "etc" || top == "var", let link = eyes.path("/" + top), link.kind == .link, link.owner == 0 else { return argument }
        return "/private" + argument
    }

    /// What has to be the same after the yes. nil: nothing is there, or it cannot be seen; only where the act just takes away.
    private static func mark(_ path: String, _ part: HelperJobRefusal.Part, _ act: HelperJobAct, _ eyes: HelperJobEyes) throws(HelperJobRefusal) -> HelperPathFacts.Mark? {
        switch HelperPathFault.find(path, eyes.path) {
        case .success(let mark): return mark
        case .failure(let why):
            guard act.onlyTakesAway else { throw .changeable(part, why) }
            return eyes.path(path).flatMap { $0.kind == .missing ? nil : $0.mark }
        }
    }

    private static func removed(_ program: String) -> ProgramFacts {
        var facts = ProgramFacts(ourTeam: nil, person: 0, session: .none)
        (facts.signature, facts.path) = (.unsigned, program)
        return facts
    }

    private static func full(_ program: String?) throws(HelperJobRefusal) -> String {
        guard let program, program.hasPrefix("/") else { throw .programNotTold }
        return program
    }

    private static func judge(_ facts: ProgramFacts, pid: Int32, _ act: HelperJobAct, _ eyes: HelperJobEyes, _ teams: Set<String>?) throws(HelperJobRefusal) {
        switch ActionVerdict.of(facts, pid: pid, ours: eyes.programs.ours, action: act.asked, extensionTeams: teams) {
        // Some of macOS' programs may be ended; its jobs are left alone all the same.
        case .may: if facts.isPlatform { throw .programOfMacOS }
        case .never(.system), .never(.systemEndOnly): throw .programOfMacOS
        case .never(.prosper): throw .prosper
        case .never(let why): throw .program(why)
        }
    }

    /// Whether the act has anything to do.
    private static func fits(_ act: HelperJobAct, _ seen: Seen, _ eyes: HelperJobEyes) throws(HelperJobRefusal) {
        switch act {
        case .switchOn, .switchOff: return
        case .load:
            if seen.file == nil { throw .noFile }
            if seen.isLoaded { throw .isLoaded }
            if eyes.isOff(seen.label) == true { throw .isOff }
        case .unload: if !seen.isLoaded { throw .notLoaded }
        case .start:
            if !seen.isLoaded { throw .notLoaded }
            if seen.process != nil { throw .runs }
        case .stop, .restart:
            if !seen.isLoaded { throw .notLoaded }
            if seen.process == nil { throw .runsNot }
        }
    }

    private static let ours = "eu.illegible.prosper", longest = 255

    /// Letters, digits, ".", "-" and "_", and no "-" first: nothing that launchctl takes for a switch or for another target, and
    /// nothing that turns or hides the text of the dialog.
    static func isPlain(_ label: String) -> Bool {
        let bytes = label.utf8
        guard bytes.count <= longest, let first = bytes.first, first != UInt8(ascii: "-") else { return false }
        func isWord(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
        return bytes.contains(where: isWord) && bytes.allSatisfy { isWord($0) || [UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_")].contains($0) }
    }

    // MARK: the dialog

    /// The label stands there whole: two that begin the same are two. The program's name is cleaned, and cut as HelperPrompt does it.
    package var text: String {
        let head = switch act {
        case .start: "Prosper wants to start this job of the whole Mac:"
        case .restart: "Prosper wants to end this job of the whole Mac at once, without saving, and start it again:"
        case .stop: "Prosper wants to stop this job of the whole Mac:"
        case .load: "Prosper wants to load this job of the whole Mac:"
        case .unload: "Prosper wants to stop and unload this job of the whole Mac:"
        case .switchOn: "Prosper wants to switch on this job of the whole Mac:"
        case .switchOff: "Prosper wants to switch off this job of the whole Mac:"
        }
        let names = seen.programs.map { Self.short(HelperPrompt.name($0)) }.filter { !$0.isEmpty }
        return ([head, seen.label] + names.map { "Program: \($0)" }).joined(separator: "\n")
    }

    private static func short(_ name: String) -> String {
        let signs = name.unicodeScalars
        return signs.count <= HelperPrompt.most ? name : String(String.UnicodeScalarView(signs.prefix(HelperPrompt.most - 1))) + "…"
    }

    // MARK: the act

    package static let tool = "/bin/launchctl"

    /// For right before the act, after the yes: the program to start and its arguments, with no shell. nil: the job is not as it was
    /// when the person was asked, or may not be touched any more; that is `gone`, and nothing is done.
    package func words(_ eyes: HelperJobEyes, digest: (String) -> HelperJobKey) -> [String]? {
        guard case .success(let now) = Self.find(key, act, eyes, digest: digest), now == self else { return nil }
        let target = "system/" + seen.label
        switch act {
        case .start: return [Self.tool, "kickstart", target]
        case .restart: return [Self.tool, "kickstart", "-k", target]
        case .stop: return [Self.tool, "kill", "SIGTERM", target]
        case .load: return seen.file.map { [Self.tool, "bootstrap", "system", $0.path] }
        case .unload: return [Self.tool, "bootout", target]
        case .switchOn: return [Self.tool, "enable", target]
        case .switchOff: return [Self.tool, "disable", target]
        }
    }

    // MARK: what came of it

    /// Nanoseconds to look for. launchd starts a job once in 10 s, or as its file says, so a start takes longer than that; before an
    /// unload it gives the program 20 s to end.
    package var patience: UInt64 {
        let seconds = switch act {
        case .start, .restart, .stop: min(max(seen.file?.throttle ?? 10, 10), 60) + 5
        case .unload: 25
        case .load, .switchOn, .switchOff: 5
        }
        return UInt64(seconds) * 1_000_000_000
    }

    /// Reads the list once. nil: not there yet, look again in a moment.
    /// - Parameters:
    ///   - since: when launchctl was started, by the clock of `now`.
    ///   - hasEnded: launchctl ended by itself, however it did. false: it still runs, or was cut off.
    package func outcome(_ eyes: HelperJobEyes, since: UInt64, now: UInt64, hasEnded: Bool) -> HelperJobOutcome? {
        let isOver = !HelperQuestions.isInTime(since: since, now: now, patience: patience)
        let (said, isReached) = state(eyes)
        if isReached { return said }
        guard isOver else { return nil }
        return hasEnded ? said : .notKnownYet
    }

    /// What the list says now, and whether that is what was asked for.
    private func state(_ eyes: HelperJobEyes) -> (HelperJobOutcome, isReached: Bool) {
        if act == .switchOn || act == .switchOff {
            guard let isOff = eyes.isOff(seen.label) else { return (.notKnownYet, false) }
            return (isOff ? .isOff : .isOn, isOff == (act == .switchOff))
        }
        guard let all = eyes.loaded() else { return (.notKnownYet, false) }
        guard let job = all.first(where: { $0.label == seen.label }) else { return (.notLoaded, act == .unload || act == .stop) }
        guard let pid = job.pid else {
            // One that is kept under some conditions only: whether it starts again shows within the time.
            if act == .stop, seen.keepAlive != .no { return seen.keepAlive == .always ? (.startsAgain, true) : (.loaded, false) }
            return (.loaded, act == .load || act == .stop)
        }
        guard let old = seen.process else { return (.runs, act == .start || act == .load) }
        // The number alone could be a new program's.
        guard case .found(let ref) = eyes.programs.look(pid) else { return (.notKnownYet, false) }
        // An exec keeps the unique id: then it is still the one from before.
        if ref.pid == old.pid, ref.uniqueID == old.uniqueID { return (.sameProcess, false) }
        return act == .stop ? (.startsAgain, true) : (.anotherProcess, act == .restart)
    }
}
