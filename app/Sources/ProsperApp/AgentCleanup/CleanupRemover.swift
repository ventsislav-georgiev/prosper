import Darwin
import Foundation
import os

/// What became of one approved item.
enum CleanupOutcome: Equatable, Sendable {
    /// Nothing was touched.
    case refused(CleanupRefused)
    /// Nothing was touched: it is not what was shown. The new facts need a new yes.
    case changed([CleanupVerdict.Change], CleanupVerdict)
    /// Nothing was touched: something speaks against it now.
    case kept([CleanupVerdict.Reason])
    /// The log has its start. `noEnd`: why the log's second line is missing, so there it reads "not finished".
    case ended(CleanupEnd, noEnd: String?)
}

enum CleanupRefused: Equatable, Sendable {
    /// What was shown was itself no offer.
    case notOffered
    /// Another removal is under way. This one is not kept for later.
    case busy
    /// Cancelled in time.
    case stopped
    case cannotTell(String)
    /// The log could not be written.
    case noLog(String)
}

/// By a look at the disk, never by what the act said of itself.
enum CleanupEnd: Equatable, Sendable {
    /// The work copy is gone. `note`: what git complained about all the same.
    case removed(note: String?)
    /// The build folder is in the Trash, at this path.
    case trashed(at: String)
    /// It is there as before.
    case left(String)
    /// It is there, but not as before: a part may be gone, or git no longer knows it.
    case half(String)
    /// It is not there any more, and it is not known where it is; or the place cannot be read. `at`: what the Trash said.
    case cannotTell(String, at: String?)

    /// As the log has it.
    var written: (result: String, note: String?, trash: String?) {
        switch self {
        case .removed(let note): ("removed", note, nil)
        case .trashed(let at): ("trashed", nil, at)
        case .left(let why): ("left", why, nil)
        case .half(let why): ("half", why, nil)
        case .cannotTell(let why, let at): ("cannotTell", why, at)
        }
    }
}

/// #2910 (#2901, piece C4): takes ONE approved item away and writes down what it did. A build folder goes to the Trash; a
/// work copy is taken away by git, for good. There is no second way for either, and every doubt means it stays.
/// CleanupModel alone calls it (#2967). The order of the steps is the safety of it: do not change it.
struct CleanupRemover: Sendable {
    var proof = CleanupModel.proof()
    var record = CleanupRecord.standard
    /// Where it went. Prosper never empties the Trash.
    var trash: @Sendable (URL) throws -> URL? = Self.toTheTrash
    /// nil: git said it was done. Else what it said.
    var gitRemove: @Sendable (CleanupWrite, CleanupGit) async -> String? = Self.byGit
    /// The name of the file system a folder is on. nil: no answer.
    var diskType: @Sendable (String) -> String? = Self.typeOfDisk

    private struct NotInATest: LocalizedError { var errorDescription: String? { "a test process has no Trash" } }

    static let toTheTrash: @Sendable (URL) throws -> URL? = { url in
        guard NSClassFromString("XCTestCase") == nil else { throw NotInATest() }
        var went: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &went)
        return went as URL?
    }

    static let byGit: @Sendable (CleanupWrite, CleanupGit) async -> String? = { write, git in
        guard NSClassFromString("XCTestCase") == nil else { return "a test process has no git that removes" }
        return await write.run(git)
    }

    static let typeOfDisk: @Sendable (String) -> String? = { path in
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// One removal at a time in the whole program.
    private static let busy = OSAllocatedUnfairLock(initialState: false)

    private enum Act { case trash, git(CleanupWrite, CleanupGit) }
    private enum Checked { case no(CleanupOutcome), go(CleanupVerdict, Act) }

    /// `shown`: what the person said yes to. `starts`: the folders of the sessions as they are now. Cancelling the task is
    /// obeyed until the log's first line; from there it runs to its end, also when the caller has let go.
    /// `begins` (#2978): called once, after the last look at a cancel and before that line, and never when nothing is taken
    /// away because of a check. Nobody waits for it: time between the last check and the act would weaken the check.
    func remove(shown: CleanupVerdict, starts: [String], begins: @escaping @Sendable () -> Void = {}) async -> CleanupOutcome {
        guard shown.offered else { return .refused(.notOffered) }
        guard Self.busy.withLock({ busy in
            if busy { return false }
            busy = true
            return true
        }) else { return .refused(.busy) }
        switch await check(shown, starts) {
        case .no(let outcome):
            Self.busy.withLock { $0 = false }
            return outcome
        case .go(let verdict, let act):
            // Detached: a cancel of the caller does not reach it.
            return await Task.detached(priority: .userInitiated) {
                let outcome = await self.act(verdict, act, begins)
                Self.busy.withLock { $0 = false }
                return outcome
            }.value
        }
    }

    /// Everything anew. Only an answer without any change goes on, and with the new verdict.
    private func check(_ shown: CleanupVerdict, _ starts: [String]) async -> Checked {
        let v: CleanupVerdict
        switch await proof.again(shown, starts: starts) {
        case .changed(let what, let new): return .no(.changed(what, new))
        case .kept(let why): return .no(.kept(why))
        case .offered(let new): v = new
        }
        var act = Act.trash
        if v.item.kind == .workCopy {
            guard let write = CleanupWrite(v.item) else {
                return .no(.refused(.cannotTell("git might take the name of this folder for another one")))
            }
            guard let reader = proof.finder.git, let git = await write.git(reader) else {
                return .no(.refused(Task.isCancelled ? .stopped : .cannotTell("git's filters could not be read")))
            }
            act = .git(write, git)
        }
        // `again` read the programs before its walk, and a walk can take long. So they are asked once more.
        let open = await proof.open.look(for: [v.item.path]).answers[v.item.path] ?? .cannotTell("no answer about open files")
        if Task.isCancelled { return .no(.refused(.stopped)) }
        guard open == .free else { return .no(.kept([.open(open)])) }
        // That look takes seconds, and git says nothing of an ignored file written meanwhile. So the walk is the last
        // question, and it is a short one.
        let last = await CleanupFinder.measure(v.item.path, ours: v.judged.ours), quiet = CleanupQuiet.of(last, now: proof.now())
        if Task.isCancelled { return .no(.refused(.stopped)) }
        guard last == v.judged.measure else { return .no(.kept([.quiet(quiet.isQuiet ? .cannotTell : quiet)])) }
        return .go(v, act)
    }

    private func act(_ v: CleanupVerdict, _ act: Act, _ begins: @Sendable () -> Void) async -> CleanupOutcome {
        let start = Self.start(v, proof.now())
        var dates: CleanupRecord.Dates?
        func end(_ e: CleanupEnd) -> CleanupRecord.Line {
            let w = e.written
            return CleanupRecord.Line(step: .end, id: start.id, time: proof.now(), result: w.result, note: w.note, trash: w.trash,
                                      around: dates)
        }
        begins()
        if let why = record.add(start) {
            _ = record.add(end(.left("the log could not be written")))   // the first line may be there all the same
            return .refused(.noLog(why))
        }
        let ended: CleanupEnd, around = Around(v.item)   // noted before the look at the item itself
        // Its names can be many, so they are read before that look too: nothing long stands between it and the act.
        let holder = v.item.kind == .workCopy ? nil : Holder(v.item, diskType)
        if let why = Self.moved(v.item, around) {
            ended = .left(why)
        } else {
            switch act {
            case .trash:
                let url = URL(fileURLWithPath: v.item.path, isDirectory: true)
                do {
                    // #2977, for the log alone: the names (above), the date, OUR MOVE, the date, the names; nothing else
                    // between the two dates. What stays unseen: a name that came AND went between them (5 to 62 ms with
                    // the real Trash), and a file replaced in that moment by one of the same name with an old date.
                    let old = holder?.date()
                    let at = try trash(url)
                    let new = holder?.date()
                    let names = holder.flatMap { Holder.names($0.path) }
                    ended = await after(v, around, at: at?.path, nil)
                    if case .trashed = ended { dates = holder?.dates(old, new, names) }
                } catch { ended = await after(v, around, at: nil, error.localizedDescription) }
            case .git(let write, let git): ended = await after(v, around, at: nil, gitRemove(write, git), git)
            }
        }
        return .ended(ended, noEnd: record.add(end(ended)))
    }

    private static func start(_ v: CleanupVerdict, _ now: Date) -> CleanupRecord.Line {
        let i = v.item
        var line = CleanupRecord.Line(step: .start, id: UUID().uuidString, time: now, path: i.path, repository: i.repository,
                                      bytes: v.judged.measure?.bytes, branch: i.branch, commit: i.commit,
                                      reasons: CleanupWords.facts(v, now: now) + [CleanupWords.lost(v.lost)])
        switch i.kind {
        case .build(let b): line.kind = b.rawValue
        case .workCopy:
            line.kind = "work copy"
            line.back = CleanupRecord.wayBack(repository: i.repository, path: i.path, branch: i.branch, commit: i.commit)
            if line.back == nil { line.noBack = "a name in it cannot be written safely in one line" }
        }
        return line
    }

    // MARK: The disk

    private enum Place { case same, gone, other(String) }

    /// Looked at by the bytes the system would hand on, so it is the very folder the act would get.
    private static func place(_ item: CleanupItem) -> Place {
        guard let seen = item.seen else { return .other("it is not known which folder was looked at") }
        var st = stat()
        let found = URL(fileURLWithPath: item.path, isDirectory: true).withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { errno = EINVAL; return -1 }
            return lstat(p, &st)
        }
        if found != 0 { return errno == ENOENT ? .gone : .other("the folder could not be read") }
        guard st.st_mode & S_IFMT == S_IFDIR else { return .other("there is something else in its place, not a folder") }
        guard st.st_dev == seen.disk, st.st_ino == seen.file else { return .other("another folder is in its place") }
        return .same
    }

    /// The folder an item is in. Neither act takes that one away (`git worktree remove`: measured, git 2.54.0), so when
    /// it is another one afterwards, somebody moved it or its disk is gone, and the item may be there with it.
    private struct Around: Equatable {
        let disk: dev_t, file: ino_t

        /// nil: there is none, or it cannot be read.
        init?(_ item: CleanupItem) {
            var st = stat()
            let found = URL(fileURLWithPath: item.path, isDirectory: true).deletingLastPathComponent()
                .withUnsafeFileSystemRepresentation { p in p.map { lstat($0, &st) } ?? -1 }
            guard found == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
            disk = st.st_dev
            file = st.st_ino
        }
    }

    /// #2977: the folder a build folder is in, read for the log and for nothing else: whatever fails here only leaves the
    /// two dates out of the line. On APFS alone: a disk with coarser dates could give a file made right after our move
    /// the very date of that move.
    private struct Holder {
        let path: String
        /// The item's own name. All names are bytes.
        let name: [UInt8]
        let names: Set<[UInt8]>

        init?(_ item: CleanupItem, _ diskType: (String) -> String?) {
            guard let slash = item.path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return nil }
            path = String(item.path[..<slash])
            name = Array(item.path.utf8[slash...].dropFirst())
            guard diskType(path) == "apfs", let names = Self.names(path) else { return nil }
            self.names = names
        }

        /// Not what is in the folders there. nil: not all of them could be read.
        static func names(_ path: String) -> Set<[UInt8]>? {
            guard let start = MemoryLayout<dirent>.offset(of: \.d_name), let folder = opendir(path) else { return nil }
            defer { closedir(folder) }
            var all: Set<[UInt8]> = []
            while true {
                errno = 0
                guard let e = readdir(folder) else { return errno == 0 ? all : nil }
                all.insert(Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(e) + start, count: Int(e.pointee.d_namlen))))
            }
        }

        func date() -> stat? {
            var st = stat()
            return lstat(path, &st) == 0 ? st : nil
        }

        /// nil: some doubt whether our move alone made the new date.
        func dates(_ old: stat?, _ new: stat?, _ left: Set<[UInt8]>?) -> CleanupRecord.Dates? {
            guard let old, let new, let left else { return nil }
            guard old.st_dev == new.st_dev, old.st_ino == new.st_ino else { return nil }
            guard names.symmetricDifference(left) == [name] else { return nil }
            let before = Self.time(old.st_mtimespec), after = Self.time(new.st_mtimespec)
            // Apart: the date was set by hand, or something else of the folder itself was changed.
            guard after == Self.time(new.st_ctimespec) else { return nil }
            guard before.lexicographicallyPrecedes(after) else { return nil }
            return .init(file: new.st_ino, before: before, after: after)
        }

        private static func time(_ t: timespec) -> [Int] { [t.tv_sec, t.tv_nsec] }
    }

    /// The last look before the act. nil: it is still the folder that was asked about.
    private static func moved(_ item: CleanupItem, _ around: Around?) -> String? {
        switch place(item) {
        case .gone: return "it is no longer there"
        case .other(let why): return why
        case .same:
            let real = CleanupFinder.realPath(item.path)
            guard real.map({ $0.utf8.elementsEqual(item.path.utf8) }) == true else { return "a link leads to it" }
            return around == nil ? "the folder around it could not be read" : nil
        }
    }

    /// What happened. `problem`: what the act said; nil when it said it was done. `git`: for a work copy, the one that acted,
    /// so its filters are blanked here too.
    private func after(_ v: CleanupVerdict, _ around: Around?, at: String?, _ problem: String?, _ git: CleanupGit? = nil) async -> CleanupEnd {
        let copy = v.item.kind == .workCopy
        switch Self.place(v.item) {
        case .other(let why): return .cannotTell(problem.map { why + "; " + $0 } ?? why, at: at)
        case .gone:
            var st = stat()
            if !copy, let at, lstat(at, &st) == 0, st.st_dev == v.item.seen?.disk, st.st_ino == v.item.seen?.file { return .trashed(at: at) }
            guard let around, Around(v.item) == around else {
                let why = "the folder around it is gone or another one, so it may still exist somewhere else"
                return .cannotTell(problem.map { why + "; " + $0 } ?? why, at: at)
            }
            return copy ? .removed(note: problem) : .cannotTell(problem ?? "it is not where the Trash said it put it", at: at)
        case .same:
            let why = problem ?? (copy ? "git said it was done, but the folder is still there"
                                       : "the Trash said it was done, but the folder is still there")
            // Taking out a file changes the date of the folder around it. When git cannot take out a file it may still
            // forget the copy (measured, git 2.54.0), and then no answer comes from there, or one about a repository
            // around it.
            let same = await CleanupFinder.measure(v.item.path, ours: v.judged.ours) == v.judged.measure
            guard let git else { return same ? .left(why) : .half(why) }
            guard case .ok(let top) = await git.ask(.topFolder, in: v.item.path), top == Data((v.item.path + "\n").utf8) else { return .half(why) }
            if same { return .left(why) }
            // git refuses on a new file before it takes anything. It was offered with tracked files only, so when none
            // of them is missing or changed, the new file alone makes the difference.
            guard case .ok(let said) = await git.ask(.status, in: v.item.path), let status = CleanupStatus.parse(said),
                  status.changed.isEmpty, !status.untracked.isEmpty else { return .half(why) }
            return .left(why)
        }
    }
}
