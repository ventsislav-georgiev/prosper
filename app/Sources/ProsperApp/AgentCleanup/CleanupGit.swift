import Darwin
import Foundation
import ProsperEngineKernel

/// #2907 (#2901, piece C1): git for the cleanup after agents. IT ONLY READS: what git may be asked is the closed list
/// `CleanupRead`, whose argument lists are fixed here, so nothing else can be run. Two kinds of value from outside
/// reach an argument: commit ids, checked to be hex, and paths below the folder git runs in, passed as plain text and
/// only when they are ASCII (`CleanupFinder` checks): Process hands on every other name in decomposed form.
enum CleanupRead: Hashable, Sendable {
    case topFolder, commonFolder, workCopies, filters, status, files, manifests, ownRefs
    case tracked([CleanupInside]), ignored([CleanupInside])
    case holding(CleanupCommit)
    case unheld([CleanupCommit], held: [CleanupCommit])
    case unsent(CleanupCommit)

    var arguments: [String] {
        switch self {
        case .topFolder: ["rev-parse", "--show-toplevel"]
        case .commonFolder: ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        case .workCopies: ["worktree", "list", "--porcelain", "-z"]
        case .filters: ["config", "-z", "--name-only", "--get-regexp", "^filter\\."]
        // Untracked files and submodules are asked for by option: a setting of the repository can hide both.
        case .status: ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching",
                       "--ignore-submodules=none", "--no-renames"]
        case .files: ["ls-files", "-z", "-v", "-s"]
        case .manifests: ["ls-files", "-z", "--"] + CleanupBuild.allCases.map { ":(glob)**/" + $0.manifest }
        // The refs git keeps for one work copy alone; they go with it.
        case .ownRefs: ["for-each-ref", "--format=%(refname)", "refs/worktree", "refs/bisect", "refs/rewritten"]
        // git may have Target/x where the disk says target/. "literal" lets *, ?, [ and a ":" in a name mean themselves
        // (measured, git 2.54.0); --literal-pathspecs would take the whole word in front for a part of the name.
        case .tracked(let ps): ["ls-files", "-z", "--"] + ps.map { ":(literal,icase)" + $0.path }
        // check-ignore ends with 128 when told --literal-pathspecs. It matches no pattern in a path, and after "./" no
        // sign at the start of a name has a meaning. About one folder the exit says it all (-q takes no second one);
        // about several it prints those that are ignored, so they must be plain names (`CleanupInside.isPlain`).
        case .ignored(let ps): ["check-ignore"] + (ps.count == 1 ? ["-q"] : []) + ["--"] + ps.map { "./" + $0.path }
        case .holding(let c): ["for-each-ref", "--count=1", "--format=%(refname)", "--contains", c.hex,
                               "refs/heads", "refs/tags"]
        // How many commits only `ids` lead to. An id git no longer has is passed over.
        case .unheld(let ids, let held): ["rev-list", "--count", "--ignore-missing"] + ids.map(\.hex)
            + ["--not", "--branches", "--tags"] + held.map(\.hex)
        // How many commits up to here no server had, as far as the last fetch or push tells.
        case .unsent(let c): ["rev-list", "--count", c.hex, "--not", "--remotes"]
        }
    }

    /// Exit 1 is an answer ("none", "not ignored") for these two and a failure for the rest.
    var oneMeansNo: Bool {
        switch self {
        case .filters, .ignored: true
        default: false
        }
    }

    /// These two end with 0 also when they passed over a folder or a ref they could not read; only a warning says so.
    var warningMeansFailed: Bool { self == .status || self == .ownRefs }
}

/// A commit id as git printed it: 40 or 64 hex digits, so it can never read as an option.
struct CleanupCommit: Hashable, Sendable {
    let hex: String
    init?(_ s: String) {
        guard [40, 64].contains(s.utf8.count), s.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        hex = s
    }
    /// A branch with no commit yet.
    var isZero: Bool { hex.utf8.allSatisfy { $0 == 48 } }
}

/// The build folders the first version knows, with what proves each one (plan C2).
enum CleanupBuild: String, CaseIterable, Sendable {
    case swiftPM = ".build", cargo = "target"
    var manifest: String { self == .swiftPM ? "Package.swift" : "Cargo.toml" }
    var marks: [String] { self == .swiftPM ? ["workspace-state.json"] : ["CACHEDIR.TAG", ".rustc_info.json"] }
}

struct CleanupGit: Sendable {
    enum Answer: Equatable, Sendable {
        case ok(Data)
        case no
        /// "Cannot tell": too slow, stopped, too much, a failure. Never read as "nothing there".
        case failed(String)
    }

    let tool: String
    var limit: TimeInterval = 10
    var cap = 64 << 20
    /// Added to the fixed environment; tests shut out the person's git settings with it.
    var extra: [String: String] = [:]
    /// Settings laid over the repository's own, for this run only.
    var settings: [(String, String)] = Self.quiet

    /// No hook, no file monitor: either is a program the repository names. The other three undo settings that make
    /// status pass over a file: one whose name differs only in case, one changed with its size and time kept.
    static let quiet = [("core.hooksPath", "/dev/null"), ("core.fsmonitor", "false"), ("core.ignoreCase", "false"),
                        ("core.trustctime", "true"), ("core.checkStat", "default")]

    init(tool: String, limit: TimeInterval = 10, extra: [String: String] = [:]) {
        self.tool = tool
        self.limit = limit
        self.extra = extra
    }

    /// The real git inside the developer tools, found by looking at files only. /usr/bin/git is never run: without the
    /// tools it is a stub that opens an install window. nil: "git is not installed".
    static func find(link: (String) -> String? = readLink, runs: (String) -> Bool = isProgram) -> String? {
        let chosen = ["/var/select/developer_dir", "/var/db/xcode_select_link"].compactMap(link).filter { $0.hasPrefix("/") }
        return (chosen + ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"])
            .map { $0 + "/usr/bin/git" }.first(where: runs)
    }

    static func readLink(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }

    static func isProgram(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }

    /// The filters a repository or the person set up (Git LFS is one) are programs `status` would start, and they can
    /// store files. This copy of the runner has them blanked; a file only a filter can compare then reads as changed.
    /// nil: a name is not ASCII, so it cannot be handed back to git and its program would start. Process passes the
    /// environment on in decomposed form, git does not compose it again, and the setting would name another filter.
    func withoutFilters(_ names: Data) -> CleanupGit? {
        var g = self
        for raw in names.split(separator: 0) {
            guard raw.allSatisfy({ $0 < 0x80 }) else { return nil }
            let key = String(decoding: raw, as: UTF8.self)
            if key.hasSuffix(".required") { g.settings.append((key, "false")) }
            else { g.settings.append((key, "")) }
        }
        return g
    }

    var environment: [String: String] {
        var e = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "LANG": "C",
                 "GIT_OPTIONAL_LOCKS": "0",       // status leaves the index file as it is
                 "GIT_NO_LAZY_FETCH": "1",        // a partial clone asks no server
                 "GIT_ALLOW_PROTOCOL": "",        // the same for a git too old to know the line above: no way out is allowed
                 "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/false", "SSH_ASKPASS": "/usr/bin/false",
                 "GIT_PAGER": "cat", "PAGER": "cat"]
        e.merge(extra) { $1 }
        e["GIT_CONFIG_COUNT"] = String(settings.count)
        for (i, s) in settings.enumerated() {
            e["GIT_CONFIG_KEY_\(i)"] = s.0
            e["GIT_CONFIG_VALUE_\(i)"] = s.1
        }
        return e
    }

    /// Runs one read in `folder`. Cancelling the task ends git; when this returns, its process group is gone.
    func ask(_ read: CleanupRead, in folder: String) async -> Answer {
        let job = Job()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async {
                    c.resume(returning: job.execute(self, read, in: folder))   // the one resume site
                }
            }
        } onCancel: {
            job.stop()
        }
    }

    /// As ProcessRun.Job (ProsperEngineKernel), which cannot serve here: it hands back text (a path need not be UTF-8),
    /// shares two places with the extensions and stops at 1 MB.
    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t = 0
        private var stopped = false

        /// A cancel or the limit: the group goes once, or the start does not happen.
        func stop() {
            let pid: pid_t = lock.withLock {
                defer { stopped = true }
                return stopped ? 0 : self.pid
            }
            if pid > 0 { ProcessGroups.killGroup(pid, grace: 1) }
        }

        func execute(_ git: CleanupGit, _ read: CleanupRead, in folder: String) -> Answer {
            let p = Process(), out = Pipe(), err = Pipe()
            p.executableURL = URL(fileURLWithPath: git.tool)
            p.arguments = read.arguments
            p.environment = git.environment
            p.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
            p.standardInput = FileHandle.nullDevice
            p.standardError = err
            p.standardOutput = out
            lock.lock()
            guard !stopped else { lock.unlock(); return .failed("stopped") }
            do { try p.run() } catch { lock.unlock(); return .failed("git did not start") }
            let group = p.processIdentifier
            pid = group
            ProcessGroups.livePGIDs.withLock { $0[group] = ProcessGroups.startTime(group) ?? 0 }
            lock.unlock()

            let end = Date().addingTimeInterval(git.limit)
            var late = false, tooMuch = false, warned = false
            var data = Data(), got = 0
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            // Both are emptied as they fill, so git never waits for a reader. Of the warnings only the fact is kept.
            var ends = [out, err].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
            while !tooMuch, ends.contains(where: { $0.fd >= 0 }) {
                let now = Date()
                if !late, now >= end { late = true; stop() }
                if now >= end.addingTimeInterval(ProcessRun.killSlack) { break }
                let exited = !p.isRunning   // before the poll: an empty pipe after it is final
                let ready = poll(&ends, nfds_t(ends.count), exited ? 0 : 50)
                if ready < 0 { if errno == EINTR { continue }; break }
                if ready == 0 { if exited { break }; continue }
                for i in ends.indices where ends[i].fd >= 0 && ends[i].revents != 0 {
                    let n = Darwin.read(ends[i].fd, &buf, buf.count)
                    if n < 0, errno == EINTR || errno == EAGAIN { continue }
                    if n <= 0 { ends[i].fd = -1; continue }   // at its end; poll passes over it
                    if n > git.cap - got { tooMuch = true; stop(); break }
                    got += n
                    if i == 0 { data.append(contentsOf: buf[0..<n]) } else { warned = true }
                }
            }
            for pipe in [out, err] { try? pipe.fileHandleForReading.close() }
            // An early end of the output is not the end of git: it has the rest of its time to finish.
            while p.isRunning, !late, !tooMuch {
                if Date() >= end { late = true; stop() } else { usleep(5_000) }
            }
            if p.isRunning { stop() }
            // Only isRunning is asked, here as above: a thread that waits for the exit is not always woken. The end is the
            // time the group kill needs.
            let last = Date().addingTimeInterval(ProcessRun.killSlack)
            while p.isRunning, Date() < last { usleep(5_000) }
            let wasStopped = lock.withLock { () -> Bool in
                defer { pid = 0; stopped = true }   // reaped: a late cancel must not signal a used-again pid
                return stopped
            }
            if !wasStopped {
                if ProcessGroups.sendSignal(-group, 0) == 0 { ProcessGroups.killGroup(group, grace: 1) }
                else { ProcessGroups.livePGIDs.withLock { $0[group] = nil } }
            }
            for _ in 0..<220 where ProcessGroups.sendSignal(-group, 0) == 0 { usleep(10_000) }   // a probe, no signal

            if tooMuch { return .failed("git said too much") }
            if late { return .failed("git was too slow") }
            if wasStopped { return .failed("stopped") }
            // How it ended may be asked only of a program that did.
            guard !p.isRunning, p.terminationReason == .exit else { return .failed("git was ended") }
            if p.terminationStatus == 0 { return warned && read.warningMeansFailed ? .failed("git gave a warning") : .ok(data) }
            if p.terminationStatus == 1, read.oneMeansNo { return .no }
            return .failed("git ended with \(p.terminationStatus)")
        }
    }
}

/// One entry of `git worktree list --porcelain -z`.
struct CleanupCopy: Equatable, Sendable {
    /// nil: the path is not UTF-8, so it cannot be named safely.
    var path: String?
    var shown = ""
    var commit: CleanupCommit?
    var branch: String?
    var detached = false, bare = false
    var locked: String?

    /// nil when the text is not whole: every entry ends with an empty field, so a list cut short is seen.
    static func parse(_ d: Data) -> [CleanupCopy]? {
        guard d.count >= 2, d.suffix(2).allSatisfy({ $0 == 0 }) else { return nil }
        var all: [CleanupCopy] = [], open: CleanupCopy?
        for raw in d.dropLast().split(separator: 0, omittingEmptySubsequences: false) {
            let field = String(decoding: raw, as: UTF8.self)
            func value(_ key: String) -> String? { field.hasPrefix(key + " ") ? String(field.dropFirst(key.count + 1)) : nil }
            if raw.isEmpty {
                guard let c = open else { return nil }
                all.append(c)
                open = nil
            } else if raw.starts(with: Data("worktree ".utf8)) {
                guard open == nil else { return nil }
                let bytes = raw.dropFirst(9)
                open = CleanupCopy(path: String(bytes: bytes, encoding: .utf8), shown: String(decoding: bytes, as: UTF8.self))
            } else if open == nil { return nil }
            else if let v = value("HEAD") { open?.commit = CleanupCommit(v) }
            else if let v = value("branch") { open?.branch = v.hasPrefix("refs/heads/") ? String(v.dropFirst(11)) : v }
            else if field == "detached" { open?.detached = true }
            else if field == "bare" { open?.bare = true }
            else if field == "locked" { open?.locked = "" }
            else if let v = value("locked") { open?.locked = v }
        }
        return open == nil && !all.isEmpty ? all : nil
    }
}

/// `git status --porcelain=v1 -z`, sorted into the three answers.
struct CleanupStatus: Equatable, Sendable {
    var changed: [String] = [], untracked: [String] = [], ignored: [String] = []

    static func parse(_ d: Data) -> CleanupStatus? {
        guard d.isEmpty || d.last == 0 else { return nil }
        var s = CleanupStatus()
        for raw in d.split(separator: 0) {
            guard raw.count > 3 else { return nil }
            let name = String(decoding: raw.dropFirst(3), as: UTF8.self)
            switch String(decoding: raw.prefix(2), as: UTF8.self) {
            case "??": s.untracked.append(name)
            case "!!": s.ignored.append(name)
            default: s.changed.append(name)
            }
        }
        return s
    }
}

/// `git ls-files -z -v -s`: files git was told not to look at, and submodules.
struct CleanupFiles: Equatable, Sendable {
    var hidden: [String] = [], submodules: [String] = []

    static func parse(_ d: Data) -> CleanupFiles? {
        guard d.isEmpty || d.last == 0 else { return nil }
        var f = CleanupFiles()
        for raw in d.split(separator: 0) {
            guard let tag = raw.first, let tab = raw.firstIndex(of: 9) else { return nil }
            // Small letter: assume-unchanged. S: skip-worktree (a sparse checkout sets it too).
            let hides = (97...122).contains(tag) || tag == 83
            let link = raw.dropFirst(2).starts(with: Data("160000 ".utf8))
            guard hides || link else { continue }
            let name = String(decoding: raw[raw.index(after: tab)...], as: UTF8.self)
            if hides { f.hidden.append(name) }
            if link { f.submodules.append(name) }
        }
        return f
    }
}

/// A path below the folder git runs in, as git or this file named it: not absolute, no way up.
struct CleanupInside: Hashable, Sendable {
    let path: String
    init?(_ p: String) {
        let parts = p.utf8.split(separator: 47, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard !p.utf8.contains(0), parts.allSatisfy({ !["", ".", ".."].contains($0) }) else { return nil }
        path = p
    }

    /// check-ignore prints such a name as it is; any other it may put in quotes.
    var isPlain: Bool {
        path.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || " ._-/+".utf8.contains($0)
        }
    }

    /// The answer to `.ignored` about several folders: those it names. nil: it is not whole, or names one not asked for.
    static func ignored(_ d: Data, of asked: [CleanupInside]) -> Set<CleanupInside>? {
        guard d.last == 10 else { return nil }   // when none is ignored git ends with 1
        var all: Set<CleanupInside> = []
        for line in d.dropLast().split(separator: 10, omittingEmptySubsequences: false) {
            guard line.starts(with: "./".utf8),
                  let one = asked.first(where: { $0.path.utf8.elementsEqual(line.dropFirst(2)) }) else { return nil }
            all.insert(one)
        }
        return all
    }

    /// The answer to `.tracked`: the folders that hold a file it names, or are one. nil: as above. Bytes are compared: in
    /// text an accent at the start of a file's name joins the "/" before it. A to Z are folded, as git folds them when it
    /// is asked; on a disk that tells the cases apart one file can so keep two folders.
    static func tracked(_ d: Data, of asked: [CleanupInside]) -> Set<CleanupInside>? {
        guard d.isEmpty || d.last == 0 else { return nil }
        let folders = asked.map { folded($0.path) + [47] }
        var all: Set<CleanupInside> = []
        for name in d.split(separator: 0) {
            let file = folded(name)
            let its = folders.indices.filter { file.starts(with: folders[$0]) || file.elementsEqual(folders[$0].dropLast()) }
            guard !its.isEmpty else { return nil }
            all.formUnion(its.map { asked[$0] })
        }
        return all
    }

    private static func folded(_ s: String) -> [UInt8] { folded(Data(s.utf8)) }
    private static func folded(_ b: Data) -> [UInt8] { b.map { (65...90).contains($0) ? $0 + 32 : $0 } }
}

/// A place where a build folder may be: beside a manifest git tracks, or at the top.
struct CleanupPlace: Hashable, Sendable {
    let build: CleanupBuild
    /// Below the copy's top; empty for the top itself. nil: not UTF-8, so it cannot be named safely.
    let folder: String?
    let shown: String

    static let top = CleanupBuild.allCases.map { CleanupPlace(build: $0, folder: "", shown: "") }

    /// The answer to `.manifests`; nil when it is not whole.
    static func parse(_ d: Data) -> [CleanupPlace]? {
        guard d.isEmpty || d.last == 0 else { return nil }
        var all: [CleanupPlace] = []
        for raw in d.split(separator: 0) {
            let slash = raw.lastIndex(of: 47)
            let name = raw[(slash.map { raw.index(after: $0) } ?? raw.startIndex)...], folder = raw[..<(slash ?? raw.startIndex)]
            guard let b = CleanupBuild.allCases.first(where: { name.elementsEqual($0.manifest.utf8) }) else { return nil }
            all.append(CleanupPlace(build: b, folder: String(bytes: folder, encoding: .utf8), shown: String(decoding: folder, as: UTF8.self)))
        }
        return all
    }
}

/// A log git keeps for HEAD or a branch: the commits it names, oldest first.
struct CleanupLog: Equatable, Sendable {
    var commits: [CleanupCommit] = []
    /// Branches HEAD was on, by the log's own words.
    var branches: Set<String> = []

    /// nil: a line makes no sense, or the text is not whole. The steps of a rebase that finished are left out: they are
    /// drafts of commits the branch then got, and the branch's log has the ones from before. Those of a rebase given up
    /// or still open stay in, and so does what a person did at one of its stops: that commit may have been dropped.
    static func parse(_ d: Data) -> CleanupLog? {
        guard d.isEmpty || d.last == 10 else { return nil }
        var log = CleanupLog(), rebase: [CleanupCommit]?
        for line in d.dropLast().split(separator: 10, omittingEmptySubsequences: false) where !d.isEmpty {
            let parts = line.split(separator: 9, maxSplits: 1, omittingEmptySubsequences: false)
            let ids = parts[0].split(separator: 32, maxSplits: 2, omittingEmptySubsequences: false)
            guard ids.count == 3, let old = CleanupCommit(String(decoding: ids[0], as: UTF8.self)),
                  let new = CleanupCommit(String(decoding: ids[1], as: UTF8.self)) else { return nil }
            let text = parts.count > 1 ? String(decoding: parts[1], as: UTF8.self) : ""
            let act = text.components(separatedBy: ": ")[0], step = act.contains("rebase ")   // "pull --rebase (start)" too
            if text.hasPrefix("checkout: moving from ") {
                log.branches.formUnion(text.dropFirst(22).components(separatedBy: " to "))
            }
            if log.commits.isEmpty, rebase == nil { log.commits.append(old) }
            if step, act.hasSuffix("(finish)") {
                rebase = nil
            } else if step, act.hasSuffix("(start)") {
                log.commits += rebase ?? []
                rebase = []
            } else if step, act.hasSuffix("(abort)") {
                log.commits += rebase ?? []
                rebase = nil
            }
            if rebase != nil, step { rebase?.append(new) } else { log.commits.append(new) }
        }
        log.commits = (log.commits + (rebase ?? [])).filter { !$0.isZero }
        return log
    }
}
