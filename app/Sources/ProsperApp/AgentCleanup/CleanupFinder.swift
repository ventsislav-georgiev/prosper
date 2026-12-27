import Darwin
import Foundation
import os

/// #2907 (#2901, piece C1): looks for what agents left behind: git work copies and two kinds of build folders. IT ONLY
/// READS, and it proves nothing about use: "offered" means "nothing seen here speaks against it", never "unused" (that is
/// piece C2). Only `CleanupFinder.judge` says "offered". The caller hands in the start folders; nothing here asks the sessions, and no folder is walked
/// to find a repository.

/// Why something is left out, or why a start folder was not searched.
enum CleanupKept: Hashable, Sendable {
    case gitMissing, notARepository, gone, unreadableName
    /// A source failed, was too slow or made no sense. Counts as in use.
    case cannotTell(String)
    case homeOrAbove, privateFolder(String), cloud, networkDisk, removableDisk
    case link, mountPoint, otherDisk, diskInside(String)
    case mainCopy, startFolder, prosper
    case locked(String), notMutual, halfDone(String), noCommit, commitsOnNoBranch
    /// So many commits are named by nothing but the log of this copy, which goes with it.
    case commitsInLogOnly(Int)
    /// Refs only this copy has (refs/worktree and the like).
    case ownRefs(CleanupNames)
    /// core.worktree: git's answers here are about that other folder.
    case answersFor(String)
    case holdsRepository(String), holdsItem(String), submodules(CleanupNames)
    case changed(CleanupNames), untracked(CleanupNames), ignored(CleanupNames), hidden(CleanupNames)
    case marksMissing([String]), notIgnored, trackedInside, insideBuildFolder
    /// More packages than are looked at; the build folders of the rest are not listed.
    case tooManyManifests(Int)
}

/// The first few names and how many there are.
struct CleanupNames: Hashable, Sendable {
    let first: [String], count: Int
    init?(_ all: [String]) {
        guard !all.isEmpty else { return nil }
        first = Array(all.prefix(20))
        count = all.count
    }
}

/// What a path was when it was looked at; piece C4 compares it again just before it acts.
struct CleanupSeen: Hashable, Sendable {
    let real: String
    let disk: Int32
    let file: UInt64
}

struct CleanupItem: Equatable, Sendable {
    enum Kind: Hashable, Sendable { case workCopy, build(CleanupBuild) }
    let kind: Kind
    let path: String
    /// The repository's common git folder.
    let repository: String
    var seen: CleanupSeen?
    var branch: String?
    var commit: String?
    /// Empty is no answer yet: git does not name every repository or unreadable folder inside. `judge` has the last word.
    var keptSoFar: [CleanupKept] = []
}

/// An item with its finished measure, made by `CleanupFinder.judge` alone, so nothing is offered that was not walked.
/// Use: show `CleanupFound.items` at once, with their reasons so far and the size still open; then `judge` them one by
/// one, off main, and put each answer in its row. Only a row whose answer says `offered` gets a way to act.
struct CleanupJudged: Equatable, Sendable {
    let item: CleanupItem
    /// nil: it was kept before, so it was not walked.
    let measure: CleanupFinder.Measure?
    let kept: [CleanupKept]
    /// What the measure was made with; a later one is only the same with these.
    let ours: CleanupOurs
    var offered: Bool { kept.isEmpty }

    fileprivate init(_ item: CleanupItem, _ measure: CleanupFinder.Measure?, _ kept: [CleanupKept], _ ours: CleanupOurs) {
        self.ours = ours
        self.item = item
        self.measure = measure
        self.kept = kept
    }
}

struct CleanupFound: Equatable, Sendable {
    var items: [CleanupItem] = []
    /// Start folders that were not searched, each with its reason.
    var skipped: [String: CleanupKept] = [:]
    /// Ended early: what is here is right, but it is not all.
    var stopped = false
}

/// What the finder asks of the disks; a fake in tests.
struct CleanupDisk: Sendable {
    var place: @Sendable (String) -> CleanupKept?
    var mounts: @Sendable () -> [String]?

    static let real = CleanupDisk(place: { path in
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return .cannotTell("the disk did not answer") }
        guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return .networkDisk }   // before the URL asks more of it
        let url = URL(fileURLWithPath: path)
        guard let v = try? url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey,
                                                        .isUbiquitousItemKey])
        else { return .cannotTell("the disk did not answer") }
        if v.volumeIsRemovable == true || v.volumeIsEjectable == true || v.volumeIsInternal == false { return .removableDisk }
        return v.isUbiquitousItem == true ? .cloud : nil
    }, mounts: {
        let n = getfsstat(nil, 0, MNT_NOWAIT)
        guard n > 0, n < 10_000 else { return nil }
        let room = Int(n) + 16
        var all = Array(repeating: statfs(), count: room)
        let got = getfsstat(&all, Int32(room * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard got > 0, Int(got) <= room else { return nil }
        return all.prefix(Int(got)).map { fs in
            withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    })
}

struct CleanupFinder: Sendable {
    var git: CleanupGit?
    var home = NSHomeDirectory()
    var own = [Bundle.main.bundlePath]
    var disk = CleanupDisk.real
    /// So many work copies are asked about at once, each with one git after the other.
    var atOnce = CleanupFew.atOnce

    // MARK: Paths

    /// `child` is `parent` or inside it. Case, accents and the data volume's own place are folded: on a disk that keeps
    /// them apart this can only leave out too much.
    static func isIn(_ child: String, _ parent: String) -> Bool {
        ProcessFolders.isIn(ProcessFolders.folded(child), ProcessFolders.folded(parent))
    }

    static func realPath(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    private static func info(_ path: String) -> stat? {
        var st = stat()
        return lstat(path, &st) == 0 ? st : nil
    }

    private static func isFile(_ path: String) -> Bool { info(path).map { $0.st_mode & S_IFMT == S_IFREG } ?? false }

    /// The places that are never searched and never offered (plan C1), by name first, so none of them is touched.
    func never(_ path: String) -> CleanupKept? {
        for h in Set([home, Self.realPath(home) ?? home]) {
            if Self.isIn(h, path) { return .homeOrAbove }
            for d in ["Library", ".claude", ".codex", ".config"] where Self.isIn(path, h + "/" + d) { return .privateFolder(d) }
        }
        return disk.place(path)
    }

    /// The nearest folder at or above `path` that has a `.git`. Looks at names only, so no git runs outside a repository.
    static func holder(_ path: String) -> String? {
        var p = path
        while true {
            if info((p == "/" ? "" : p) + "/.git") != nil { return p }
            if p == "/" { return nil }
            p = (p as NSString).deletingLastPathComponent
        }
    }

    // MARK: The look

    private struct Repository: Sendable {
        let common: String
        let git: CleanupGit
        var copies: [CleanupCopy]
        /// Top folders to look into for build folders: the start's own, then every copy git lists.
        var tops: [String]
    }

    /// `only`: look at this one path alone. Every start is still read, so what the others say about it is known.
    /// `tell` hears how far it is.
    func find(_ starts: [String], only: String? = nil, tell: @escaping CleanupProgress.Tell = { _ in }) async -> CleanupFound {
        tell(.starts)
        var found = CleanupFound()
        guard let git else {
            for s in starts { found.skipped[s] = .gitMissing }
            return found
        }
        var repositories: [Repository] = [], reals: [String] = [], holders: Set<String> = []
        for start in starts where found.skipped[start] == nil {
            if Task.isCancelled { found.stopped = true; return found }
            guard start.hasPrefix("/") else { found.skipped[start] = .cannotTell("not a full path"); continue }
            if let why = never(start) {
                // A folder that is gone cannot say which disk it was on: gone is the better answer.
                if case .cannotTell = why, Self.info(start) == nil { found.skipped[start] = .gone } else { found.skipped[start] = why }
                continue
            }
            guard let real = Self.realPath(start) else { found.skipped[start] = .gone; continue }
            if let why = never(real) { found.skipped[start] = why; continue }
            reals.append(real)
            guard let holder = Self.holder(real) else { found.skipped[start] = .notARepository; continue }
            guard holders.insert(holder).inserted else { continue }
            let why = await open(real, git, &repositories)
            if let why, !Task.isCancelled { found.skipped[start] = why }
        }
        if Task.isCancelled { found.stopped = true; return found }

        // Most of a look is git, started many times for each copy, and no copy's answer needs another's: a few at a time
        // (#3081). First every build folder, because a copy says which of them it holds. For one path nothing runs beside.
        let all = repositories, folders = reals, known = all.flatMap { $0.copies.compactMap(\.path) }
        let atOnce = only == nil ? self.atOnce : 1
        var looked: Set<String> = [], tops: [(at: Int, top: String)] = [], copies: [(at: Int, copy: Int)] = []
        for (at, r) in all.enumerated() {
            for top in r.tops where looked.insert(top).inserted && only.map({ Self.isIn($0, top) }) ?? true { tops.append((at, top)) }
            for (i, c) in r.copies.enumerated() where only.map({ o in c.path.map { Self.same($0, o) } ?? false }) ?? true { copies.append((at, i)) }
        }
        let topCount = tops.count, copyCount = copies.count
        if topCount > 0 { tell(.builds(0, of: topCount)) }
        let built = await CleanupFew.each(tops, atOnce: atOnce, done: { tell(.builds($0, of: topCount)) }) { one in
            await builds(in: one.top, all[one.at], folders, known)
        }
        // Per repository, by top folder. nil in `built`: stopped, and what was looked at by half is no answer.
        var byTop = Array(repeating: [String: Built](), count: all.count)
        for (one, b) in zip(tops, built) { if let b { byTop[one.at][one.top] = b } else { found.stopped = true } }
        var checked: [CleanupItem?] = []
        if !found.stopped {
            let builds = byTop
            if copyCount > 0 { tell(.copies(0, of: copyCount)) }
            checked = await CleanupFew.each(copies, atOnce: atOnce, done: { tell(.copies($0, of: copyCount)) }) { one in
                if Task.isCancelled { return nil }
                let r = all[one.at], c = r.copies[one.copy], b = c.path.flatMap { builds[one.at][$0] }
                var item = await look(c, main: one.copy == 0, r, folders, known, clear: b?.clear ?? [])
                if let note = b?.note, !item.keptSoFar.contains(note) { item.keptSoFar.append(note) }
                return Task.isCancelled ? nil : item
            }
            if checked.contains(where: { $0 == nil }) { found.stopped = true }
        }
        for at in all.indices {
            for one in tops where one.at == at { found.items += byTop[at][one.top]?.items ?? [] }
            for (one, item) in zip(copies, checked) where one.at == at { if let item { found.items.append(item) } }
        }
        return found
    }

    /// What was found of build folders in one top folder.
    private struct Built: Sendable {
        var items: [CleanupItem] = []
        /// Those with nothing against them so far, below the top.
        var clear: [String] = []
        /// Why not every package in it was looked at.
        var note: CleanupKept?
    }

    /// nil: stopped.
    private func builds(in top: String, _ r: Repository, _ starts: [String], _ known: [String]) async -> Built? {
        if Task.isCancelled { return nil }
        guard Self.realPath(top).map({ Self.same($0, top) }) == true, never(top) == nil,
              top == r.tops.first || entry(of: top, r) != nil || Self.isMain(top, r) else { return Built() }
        let (places, note) = await self.places(in: top, r)
        if Task.isCancelled { return nil }
        let items = await look(places, in: top, r, starts, known)
        if Task.isCancelled { return nil }
        return Built(items: items, clear: items.filter(\.keptSoFar.isEmpty).map { String($0.path.dropFirst(top.count + 1)) }, note: note)
    }

    static let mostManifests = 200

    /// The top itself, then beside every manifest git tracks. No folder is walked. The second value says what is missing.
    private func places(in top: String, _ r: Repository) async -> ([CleanupPlace], CleanupKept?) {
        if let why = await elsewhere(top, r) { return ([], why) }
        guard case .ok(let d) = await r.git.ask(.manifests, in: top), let all = CleanupPlace.parse(d)
        else { return (CleanupPlace.top, .cannotTell("the list of packages could not be read by git")) }
        var seen = Set(CleanupPlace.top)   // a conflict lists one file up to three times
        let below = all.prefix(Self.mostManifests).filter { seen.insert($0).inserted }
        return (CleanupPlace.top + below, all.count > Self.mostManifests ? .tooManyManifests(all.count) : nil)
    }

    /// nil: git, run in this top folder, answers about this folder. A copy's own core.worktree can send it to another.
    private func elsewhere(_ top: String, _ r: Repository) async -> CleanupKept? {
        guard case .ok(let d) = await r.git.ask(.topFolder, in: top), d.last == 10,
              let s = String(bytes: d.dropLast(), encoding: .utf8), let real = Self.realPath(s)
        else { return .cannotTell("git did not say which folder it answers for") }
        return Self.same(real, top) ? nil : .answersFor(real)
    }

    /// Adds the repository around `real`, or says why it cannot be searched.
    private func open(_ real: String, _ git: CleanupGit, _ all: inout [Repository]) async -> CleanupKept? {
        func line(_ read: CleanupRead) async -> Result<String, CleanupNo> {
            switch await git.ask(read, in: real) {
            case .failed(let why): return .failure(CleanupNo(why: .cannotTell(why)))
            case .no: return .failure(CleanupNo(why: .cannotTell("git gave no answer")))
            case .ok(let d):
                // One line end is git's own; a name may hold more of them.
                guard d.last == 10, let s = String(bytes: d.dropLast(), encoding: .utf8), s.hasPrefix("/")
                else { return .failure(CleanupNo(why: .cannotTell("git gave no path"))) }
                return .success(s)
            }
        }
        let top: String, common: String
        switch await line(.topFolder) { case .success(let s): top = s; case .failure(let n): return n.why }
        if let why = never(top) { return why }
        switch await line(.commonFolder) { case .success(let s): common = Self.realPath(s) ?? s; case .failure(let n): return n.why }
        if let i = all.firstIndex(where: { Self.same($0.common, common) }) {
            if !all[i].tops.contains(top) { all[i].tops.append(top) }
            return nil
        }
        guard case .ok(let d) = await git.ask(.workCopies, in: real), let copies = CleanupCopy.parse(d)
        else { return .cannotTell("git's list of work copies could not be read") }
        var tops = [top]
        for c in copies where !c.bare { if let p = c.path, !tops.contains(p) { tops.append(p) } }
        all.append(Repository(common: common, git: git, copies: copies, tops: tops))
        return nil
    }

    private struct CleanupNo: Error { let why: CleanupKept }

    private static func isMain(_ top: String, _ r: Repository) -> Bool {
        realPath(top + "/.git").map { same($0, r.common) } ?? false
    }

    /// git's own folder for a work copy, when the copy's `.git` file and that folder point at each other; else nil.
    private func entry(of copy: String, _ r: Repository) -> String? {
        func text(_ path: String) -> String? {
            guard let st = Self.info(path), st.st_mode & S_IFMT == S_IFREG, st.st_size < 65_536,
                  let d = FileManager.default.contents(atPath: path), let s = String(bytes: d, encoding: .utf8) else { return nil }
            return s.hasSuffix("\n") ? String(s.dropLast()) : s
        }
        func full(_ p: String, from folder: String) -> String? { Self.realPath(p.hasPrefix("/") ? p : folder + "/" + p) }
        guard let there = text(copy + "/.git"), there.hasPrefix("gitdir: "),
              let admin = full(String(there.dropFirst(8)), from: copy),
              Self.same((admin as NSString).deletingLastPathComponent, r.common + "/worktrees"),
              let back = text(admin + "/gitdir"), let file = full(back, from: admin),
              Self.same(file, copy + "/.git") else { return nil }
        return admin
    }

    /// What can be said about a folder from its path and disk alone, for both kinds. The flag: go no further.
    private func place(_ path: String, _ r: Repository, _ starts: [String], _ known: [String])
        -> (seen: CleanupSeen?, kept: [CleanupKept], end: Bool) {
        if let st = Self.info(path) {
            guard st.st_mode & S_IFMT != S_IFLNK else { return (nil, [.link], true) }
            guard st.st_mode & S_IFMT == S_IFDIR else { return (nil, [.cannotTell("not a folder")], true) }
        } else {
            return (nil, [errno == ENOENT || errno == ENOTDIR ? .gone : .cannotTell("the folder could not be read")], true)
        }
        if let why = never(path) { return (nil, [why], true) }
        guard let real = Self.realPath(path), let st = Self.info(real) else { return (nil, [.cannotTell("the folder could not be read")], true) }
        let seen = CleanupSeen(real: real, disk: st.st_dev, file: st.st_ino)
        guard Self.same(real, path) else { return (seen, [.link], true) }
        var kept: [CleanupKept] = []
        if let mounts = disk.mounts() {
            if mounts.contains(where: { Self.same($0, path) }) { kept.append(.mountPoint) }
            if let m = mounts.first(where: { Self.isIn($0, path) && !Self.same($0, path) }) { kept.append(.diskInside(m)) }
        } else { kept.append(.cannotTell("the list of disks could not be read")) }
        if Self.info(r.common)?.st_dev != st.st_dev { kept.append(.otherDisk) }
        if own.contains(where: { Self.isIn($0, path) || Self.isIn(path, $0) }) { kept.append(.prosper) }
        if starts.contains(where: { Self.isIn($0, path) }) { kept.append(.startFolder) }
        if let other = known.first(where: { Self.isIn($0, path) && !Self.same($0, path) }) { kept.append(.holdsRepository(other)) }
        return (seen, kept, false)
    }

    /// The last word on an item: the folder is still the one the answers are about.
    private static func settled(_ item: CleanupItem) -> CleanupItem {
        guard let seen = item.seen, let st = info(item.path), st.st_dev == seen.disk, st.st_ino == seen.file else {
            var i = item
            i.keptSoFar.append(.cannotTell("it changed during the look"))
            return i
        }
        return item
    }

    /// So many folders go into one question that its arguments stay far below what the system lets a program have.
    static let mostAsked = 100

    /// The build folders of one work copy, in the order of `places`. Each is first looked at on disk; then git is asked
    /// about all that are left together, because every start of it takes its time. A stopped look has a part of them.
    private func look(_ places: [CleanupPlace], in top: String, _ r: Repository, _ starts: [String], _ known: [String]) async -> [CleanupItem] {
        var items: [CleanupItem] = [], plain: [(at: Int, inside: CleanupInside)] = [], questions: [[(at: Int, inside: CleanupInside)]] = []
        for p in places {
            if Task.isCancelled { return items }
            guard let (item, ask) = look(p, in: top, r, starts, known) else { continue }
            if let ask, ask.isPlain { plain.append((items.count, ask)) } else if let ask { questions.append([(items.count, ask)]) }
            items.append(item)
        }
        questions += stride(from: 0, to: plain.count, by: Self.mostAsked).map { Array(plain[$0..<min($0 + Self.mostAsked, plain.count)]) }
        for q in questions {
            let folders = q.map(\.inside), unread = CleanupKept.cannotTell("git's answer about the build folders could not be read")
            func add(_ why: CleanupKept, _ to: (CleanupInside) -> Bool = { _ in true }) {
                for (at, inside) in q where to(inside) { items[at].keptSoFar.append(why) }
            }
            switch await r.git.ask(.ignored(folders), in: top) {
            case .ok(let d):
                // About one folder the exit was the answer, and nothing is printed.
                if folders.count > 1 {
                    if let yes = CleanupInside.ignored(d, of: folders) { add(.notIgnored) { !yes.contains($0) } } else { add(unread) }
                }
            case .no: add(.notIgnored)
            case .failed(let why): add(.cannotTell(why))
            }
            switch await r.git.ask(.tracked(folders), in: top) {
            case .ok(let d):
                if let yes = CleanupInside.tracked(d, of: folders) { add(.trackedInside) { yes.contains($0) } } else { add(unread) }
            case .no: add(.cannotTell("git gave no answer"))
            case .failed(let why): add(.cannotTell(why))
            }
            for (at, _) in q { items[at] = Self.settled(items[at]) }
        }
        return items
    }

    /// What the disk alone says about one place. `ask`: nothing ended the look here, so git is to be asked about this folder.
    /// nil: there is no such folder, so nothing to answer for.
    private func look(_ at: CleanupPlace, in top: String, _ r: Repository, _ starts: [String], _ known: [String])
        -> (item: CleanupItem, ask: CleanupInside?)? {
        let b = at.build
        guard let folder = at.folder, let inside = CleanupInside(folder.isEmpty ? b.rawValue : folder + "/" + b.rawValue) else {
            return (CleanupItem(kind: .build(b), path: top + "/" + at.shown + "/" + b.rawValue, repository: r.common,
                                keptSoFar: [.unreadableName]), nil)
        }
        let path = top + "/" + inside.path, beside = (path as NSString).deletingLastPathComponent
        if Self.info(path) == nil, errno == ENOENT || errno == ENOTDIR { return nil }
        var item = CleanupItem(kind: .build(b), path: path, repository: r.common)
        let p = place(path, r, starts, known)
        item.seen = p.seen
        item.keptSoFar = p.kept
        if p.end { return (item, nil) }
        if folder.split(separator: "/").contains(where: { CleanupBuild(rawValue: String($0)) != nil }) {
            item.keptSoFar.append(.insideBuildFolder)
            return (item, nil)
        }
        let missing = ([beside + "/" + b.manifest] + b.marks.map { path + "/" + $0 }).filter { !Self.isFile($0) }
        guard missing.isEmpty else {
            item.keptSoFar.append(.marksMissing(missing.map { ($0 as NSString).lastPathComponent }))
            return (item, nil)
        }
        // Process passes the path on in decomposed form. Where git's list has the other form (core.precomposeUnicode decides
        // what git makes of it), git answers "ignored, nothing tracked" for a folder that holds tracked files.
        guard inside.path.utf8.allSatisfy({ $0 < 0x80 }) else {
            item.keptSoFar.append(.cannotTell("git may know this folder by another form of its name"))
            return (item, nil)
        }
        return (item, inside)
    }

    /// Work git has begun here and not ended, by the files it keeps meanwhile. `git worktree`'s own check misses these.
    static let halfDone = ["index.lock", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply",
                           "BISECT_LOG", "sequencer"]

    /// Nothing there, or a folder that can be read and is empty.
    private static func holdsNothing(_ path: String) -> Bool {
        if info(path) == nil { return errno == ENOENT || errno == ENOTDIR }
        return (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true
    }

    private func look(_ c: CleanupCopy, main: Bool, _ r: Repository, _ starts: [String], _ known: [String],
                      clear: [String]) async -> CleanupItem {
        var item = CleanupItem(kind: .workCopy, path: c.path ?? c.shown, repository: r.common, branch: c.branch, commit: c.commit?.hex)
        guard let path = c.path else { item.keptSoFar = [.unreadableName]; return item }
        if main || c.bare {
            item.seen = Self.realPath(path).flatMap { real in
                Self.info(real).map { CleanupSeen(real: real, disk: $0.st_dev, file: $0.st_ino) }
            }
            item.keptSoFar = [.mainCopy]
            return item
        }
        let p = place(path, r, starts, known)
        item.seen = p.seen
        item.keptSoFar = p.kept
        if let why = c.locked { item.keptSoFar.append(.locked(why)) }
        if p.end { return item }
        guard let admin = entry(of: path, r) else { item.keptSoFar.append(.notMutual); return item }
        item.keptSoFar += Self.halfDone.filter { Self.info(admin + "/" + $0) != nil }.map(CleanupKept.halfDone)

        if let why = await elsewhere(path, r) { item.keptSoFar.append(why); return item }

        if let commit = c.commit, !commit.isZero {
            if c.branch == nil {
                switch await r.git.ask(.holding(commit), in: path) {
                case .ok(let d): if d.isEmpty { item.keptSoFar.append(.commitsOnNoBranch) }
                case .no: item.keptSoFar.append(.cannotTell("git gave no answer"))
                case .failed(let why): item.keptSoFar.append(.cannotTell(why))
                }
            }
        } else { item.keptSoFar.append(.noCommit) }
        if let why = await left(admin, c, in: path, r) { item.keptSoFar.append(why) }
        if case .ok(let d) = await r.git.ask(.ownRefs, in: path) {
            if let n = CleanupNames(d.split(separator: 10).map { String(decoding: $0, as: UTF8.self) }) { item.keptSoFar.append(.ownRefs(n)) }
        } else { item.keptSoFar.append(.cannotTell("the refs of the work copy could not be read")) }

        guard case .ok(let d) = await r.git.ask(.files, in: path), let files = CleanupFiles.parse(d) else {
            item.keptSoFar.append(.cannotTell("git's list of files could not be read"))
            return item
        }
        if let n = CleanupNames(files.hidden) { item.keptSoFar.append(.hidden(n)) }
        // A filled submodule is a repository of its own with its own settings; status would run git inside it. In the folder
        // of one that is not filled, status passes over every file.
        let filled = files.submodules.filter { !Self.holdsNothing(path + "/" + $0) }
        if let n = CleanupNames(filled.isEmpty && Self.info(admin + "/modules") != nil ? ["modules"] : filled) {
            item.keptSoFar.append(.submodules(n))
            return Self.settled(item)
        }
        // Asked here, for this copy: config.worktree and includeIf give each copy filters of its own.
        let quiet: CleanupGit? = switch await r.git.ask(.filters, in: path) {
        case .ok(let names): r.git.withoutFilters(names)
        case .no: r.git
        case .failed: nil
        }
        guard let quiet else {
            item.keptSoFar.append(.cannotTell("git's filters could not be read"))
            return item
        }
        guard case .ok(let s) = await quiet.ask(.status, in: path), let status = CleanupStatus.parse(s) else {
            item.keptSoFar.append(.cannotTell("git's status could not be read"))
            return item
        }
        for n in status.untracked + status.ignored where n.hasSuffix("/") && Self.info(path + "/" + n + ".git") != nil {
            let inner = CleanupKept.holdsRepository(path + "/" + n.dropLast())
            if !item.keptSoFar.contains(inner) { item.keptSoFar.append(inner) }
        }
        item.keptSoFar += clear.map { .holdsItem(path + "/" + $0) }
        if let n = CleanupNames(status.changed) { item.keptSoFar.append(.changed(n)) }
        if let n = CleanupNames(status.untracked) { item.keptSoFar.append(.untracked(n)) }
        let left = status.ignored.filter { n in !clear.contains { n == $0 || n.hasPrefix($0 + "/") } }
        if let n = CleanupNames(left) { item.keptSoFar.append(.ignored(n)) }
        return Self.settled(item)
    }

    static let mostCommits = 4000

    /// Commits this copy made while on no branch and then left: only its own HEAD log names them. Held means: a branch
    /// or tag leads there, the copy stands there (`.commitsOnNoBranch` answers for that), or the log of a branch this
    /// copy was on names it (an amend).
    private func left(_ admin: String, _ c: CleanupCopy, in path: String, _ r: Repository) async -> CleanupKept? {
        func log(_ file: String) -> CleanupLog? {
            guard let st = Self.info(file), st.st_mode & S_IFMT == S_IFREG, st.st_size < 8 << 20 else { return nil }
            return FileManager.default.contents(atPath: file).flatMap(CleanupLog.parse)
        }
        // git keeps none when told so (core.logAllRefUpdates), or keeps it in another form (reftable).
        guard let own = log(admin + "/logs/HEAD") else { return .cannotTell("the log of the work copy could not be read") }
        var held: Set<CleanupCommit> = []
        for name in own.branches.union([c.branch].compactMap { $0 }) {
            guard let inside = CleanupInside(name) else { continue }
            let file = r.common + "/logs/refs/heads/" + inside.path
            guard Self.isFile(file) else { continue }   // a commit id, or a branch that is gone with its log
            guard let l = log(file) else { return .cannotTell("the log of a branch could not be read") }
            held.formUnion(l.commits)
        }
        let here = c.commit.flatMap { $0.isZero ? nil : $0 }.map { [$0] } ?? []
        let ids = Set(own.commits).subtracting(held).subtracting(here)
        // Most often the first question settles it; the second also sets aside what leads to a commit in a branch log.
        for others in [here, here + held] {
            if ids.isEmpty { return nil }
            guard ids.count + others.count <= Self.mostCommits else { return .cannotTell("too many commits to ask about") }
            guard case .ok(let d) = await r.git.ask(.unheld(ids.sorted { $0.hex < $1.hex }, held: others), in: path),
                  let n = Int(String(decoding: d, as: UTF8.self).trimmingCharacters(in: .newlines)), n >= 0
            else { return .cannotTell("git could not say which commits are held") }
            if n == 0 { return nil }
            if others.count == here.count + held.count { return .commitsInLogOnly(n) }
        }
        return nil
    }

    // MARK: The answer

    /// The one place that can say "offered". It walks the item itself, so no other folder's measure can stand in for it.
    /// Cancelled: kept. It takes as long as the walk. `ours` reaches the measure and nothing else here.
    static func judge(_ item: CleanupItem, ours: CleanupOurs = CleanupOurs()) async -> CleanupJudged {
        guard item.keptSoFar.isEmpty else { return CleanupJudged(item, nil, item.keptSoFar, ours) }
        let m = await measure(item.path, ours: ours)
        var kept = settled(item).keptSoFar
        if let r = m.repository { kept.append(.holdsRepository(r)) }
        if let d = m.disk { kept.append(.diskInside(d)) }
        if m.atLeast { kept.append(.cannotTell("not every file could be looked at")) }
        return CleanupJudged(item, m, kept, ours)
    }

    // MARK: Size and last change

    struct Measure: Equatable, Sendable {
        var bytes: Int64 = 0
        var lastChange: Date?
        /// Stopped, or a part could not be read: the numbers are "at least".
        var atLeast = false
        /// A repository inside, other than the package checkouts SwiftPM keeps in its own build folder.
        var repository: String?
        /// Another disk inside. It is not entered.
        var disk: String?
        /// `lastChange` is older than the newest date in there, because that one is of our own change (#2977).
        var passedOurs = false
    }

    /// Adds up the space on disk under `path`. Follows no link, enters no other disk, counts a file with several names
    /// once. Off main; cancelling the task ends it at the next file with what it has. `ours`: folders that count with
    /// their date before our own change.
    static func measure(_ path: String, ours: CleanupOurs = CleanupOurs()) async -> Measure {
        let stop = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                DispatchQueue.global(qos: .utility).async {
                    c.resume(returning: add(path, ours: ours) { stop.withLock { $0 } })
                }
            }
        } onCancel: {
            stop.withLock { $0 = true }
        }
    }

    /// Where SwiftPM keeps the packages it fetched, below its build folder, one folder for each; the second is the one of
    /// its index build. A repository that is such a place itself is none of its packages.
    private static let packages = ["/checkouts", "/index-build/checkouts"]

    /// The walk itself; `stopped` is asked before each file.
    static func add(_ path: String, ours: CleanupOurs = CleanupOurs(), stopped: () -> Bool) -> Measure {
        var m = Measure()
        guard let first = strdup(path) else { m.atLeast = true; return m }
        defer { free(first) }
        var roots: [UnsafeMutablePointer<CChar>?] = [first, nil]
        guard let walk = fts_open(&roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { m.atLeast = true; return m }
        defer { fts_close(walk) }
        // A work copy has a `.git` of its own at its top; a build folder has none.
        let ownLevel: Int16 = CleanupBuild.allCases.contains { path.hasSuffix("/" + $0.rawValue) } ? 0 : 1
        var twice: Set<UInt64> = [], disk: dev_t?, newest = 0, newestSeen = 0
        while true {
            if stopped() { m.atLeast = true; break }
            errno = 0
            guard let e = fts_read(walk) else { if errno != 0 { m.atLeast = true }; break }
            let kind = Int32(e.pointee.fts_info)
            if kind == FTS_DP { continue }
            guard kind != FTS_DNR, kind != FTS_ERR, kind != FTS_NS, let st = e.pointee.fts_statp?.pointee else { m.atLeast = true; continue }
            if disk == nil { disk = st.st_dev }
            guard st.st_dev == disk else {
                if m.disk == nil { m.disk = String(cString: e.pointee.fts_path) }
                m.atLeast = true
                continue
            }
            // git takes .GIT for one too, and says nothing of it.
            if e.pointee.fts_level > ownLevel, m.repository == nil, e.pointee.fts_namelen == 4 {
                let p = String(cString: e.pointee.fts_path), folder = String(p.dropLast(5))
                if p.lowercased().hasSuffix("/.git"),
                   !path.hasSuffix("/" + CleanupBuild.swiftPM.rawValue) || !packages.contains(where: { folder.hasPrefix(path + $0 + "/") }) {
                    m.repository = folder
                }
            }
            newest = max(newest, kind == FTS_D ? ours.date(e.pointee.fts_path, st) : st.st_mtimespec.tv_sec)
            newestSeen = max(newestSeen, st.st_mtimespec.tv_sec)
            if kind != FTS_D, st.st_nlink > 1, !twice.insert(st.st_ino).inserted { continue }
            let (part, tooBig) = Int64(st.st_blocks).multipliedReportingOverflow(by: 512)
            let (sum, over) = m.bytes.addingReportingOverflow(part)
            if tooBig || over { m.atLeast = true } else { m.bytes = sum }
        }
        if newest > 0 { m.lastChange = Date(timeIntervalSince1970: TimeInterval(newest)) }
        m.passedOurs = newest < newestSeen
        return m
    }
}

/// One look or one measuring, owned: letting go of it ends the work and the git it is running.
final class CleanupLook<Value: Sendable>: Sendable {
    private let task: Task<Value, Never>
    init(_ work: @escaping @Sendable () async -> Value) { task = Task.detached(priority: .userInitiated, operation: work) }
    deinit { task.cancel() }
    func cancel() { task.cancel() }
    var value: Value { get async { await task.value } }
}
