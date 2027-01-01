import ProsperExtensions
import Darwin
import Foundation
import ProsperEngineKernel

/// #870 (spec 2.5): a computed change set. `plan` is pure; `ManagedConfig.apply(_:)` asks consent
/// and writes it. Plain value type, no isolation.
struct ManagedConfigPlan: Sendable {
    enum Operation: Sendable, Equatable {
        case apply([ManagedConfigPiece])
        /// #2101: a kit update: the owner's recorded `gone` pieces (renamed, dropped or switched off) leave first, in the same
        /// plan and sheet, so a renamed piece's old record never trips the one-slot rule or asks a second time
        case applyDropping([ManagedConfigPiece], gone: [String])
        case remove([String]?)
        case repair([String]?)
        /// A-INFO-1: repair by declared pieces, record or not
        case repairPieces([ManagedConfigPiece])
        /// #1244: Remove of every piece for an uninstall: a block with broken markers is forgotten, its file left as it is
        case uninstall
    }

    struct FileChange: Sendable {
        var url: URL
        var target: String
        var backupRel: String
        var kitDir: URL?
        var base: [UInt8]?
        var baseHash: String
        var newBytes: [UInt8]? // nil: no write
        var delete: Bool
        var mode: mode_t
        var upserts: [ManagedConfigRecord]
        var deletes: Set<String>
        var fileRecord: ManagedConfigFileRecord? // after this change; nil drops it
        var kind: ManagedConfigPiece.Kind // to re-resolve the target after consent (A-INFO-6)
        var movedFrom: String? // the records' old path: the target resolves here now
        var pieces: Set<String> // ids whose action belongs to this file
        /// #1244: a piece over broken markers is forgotten here; nothing in the file is written
        var forgets = false
        var writes: Bool { delete || newBytes != nil }
    }

    let owner: ManagedConfigOwner
    let operation: Operation
    let changes: ManagedConfigChangeSet
    let refusals: [ManagedConfigRefusal]
    let files: [FileChange]
    let stateHash: String

    var actions: [ManagedConfigPieceAction] { changes.pieces }
    var writesUserFiles: Bool { files.contains { $0.writes } }
    /// #1244: a forget over broken markers writes no user file and is still asked first
    var asks: Bool { files.contains { $0.writes || $0.forgets } }

    /// A-INFO-7/9: what a consent covers. The sheet's lines are masked, elided and trimmed, so two
    /// different writes can show the same lines; this is a digest per written file (path -> hash of the
    /// exact bytes it gets, or of the file a deletion takes). Keyed by path, so file order plays no part.
    /// Kept in memory for one apply only, never stored or logged.
    var writtenDigests: [String: String] {
        Dictionary(files.filter(\.writes).map { f in
            (f.url.path, f.delete ? "delete " + f.baseHash : f.newBytes.map(OrderedJSON.sha256) ?? "")
        }, uniquingKeysWith: { _, last in last }) // one FileChange per path (planner.order is unique)
    }

    /// #946 r2: a re-ask only because the bytes differ would show the very sheet already approved.
    static let changedUnderSheetNote = "This file changed after the sheet opened, somewhere these lines do not show "
        + "(another part of the file, a hidden value, the line endings or a byte order mark): this approval is for the file as it is now."
}

/// #870: the managed-config primitive. Writes only what it can later find and remove exactly,
/// never without consent. Each file is replaced atomically and state.json matches disk after every
/// file. A change set spanning files can stop part-way (a failed write, or a concurrent write past
/// the replans): the result then lists only the pieces whose file landed, and a later apply
/// completes the rest.
///
/// Isolation: a `Sendable` final class with only immutable stored properties and no actor
/// isolation. `plan`/`status` are synchronous and may run on any thread; `apply`/`remove`/`repair`
/// are nonisolated async and suspend only inside `consent.confirm`. File writes run synchronously
/// under one process-wide lock (spec 2.5 "one serial queue for all managed writes").
/// Callers (P2): the Lua `host.config` bridge, the uninstall hook, the status refresh (ManagedConfigHost/).
final class ManagedConfig: Sendable {
    let roots: ManagedConfigRoots
    let consent: any ManagedConfigConsent
    let writer: any ManagedConfigFileWriter
    let now: @Sendable () -> Date
    /// #1243 test seam, nil in the product: runs in commit with the temp and its open handle, after the handle's
    /// checks and before the temp's identity check and the rename, so a row can swap things there without a race.
    let beforeRename: (@Sendable (_ temp: URL, _ handle: Int32) -> Void)?
    /// #1431 test seam, nil in the product: the path of the directory the commit holds open (a nil answer: F_GETPATH).
    let pinnedDirPath: (@Sendable (_ dir: Int32) -> String?)?
    /// #2099 test seam, nil in the product: told the path of every file read, so a row can count the reads of one status.
    let onRead: (@Sendable (_ path: String) -> Void)?

    /// errata C9: re-plan at most 3 times on a concurrent write, then "file changed, retry".
    static let maxReplans = 3
    /// errata C10: the first-write backup plus the last 5 pre-write copies per file.
    static let preWriteBackupsKept = 5
    /// errata C10: backups and state are 0600 files in 0700 dirs (a settings.json backup can hold `env` secrets).
    static let privateFileMode: mode_t = 0o600
    static let privateDirMode: mode_t = 0o700
    private static let writeLock = NSLock()

    init(roots: ManagedConfigRoots, consent: any ManagedConfigConsent,
         writer: any ManagedConfigFileWriter = ManagedConfigPOSIXWriter(), now: @escaping @Sendable () -> Date = { Date() },
         beforeRename: (@Sendable (_ temp: URL, _ handle: Int32) -> Void)? = nil,
         pinnedDirPath: (@Sendable (_ dir: Int32) -> String?)? = nil, onRead: (@Sendable (_ path: String) -> Void)? = nil) {
        self.roots = roots
        self.consent = consent
        self.writer = writer
        self.now = now
        self.beforeRename = beforeRename
        self.pinnedDirPath = pinnedDirPath
        self.onRead = onRead
    }

    var stateURL: URL { roots.stateDir.appendingPathComponent("state.json") }
    /// D4: the dir #872's "Reveal backups" button opens on a user click. Never logged, never shown
    /// in a message or uploaded with diagnostics (errata C10).
    var backupsDir: URL { roots.stateDir.appendingPathComponent("backups", isDirectory: true) }
    /// errata E5 / D6: a crash between the temp write and the rename leaves this beside the target.
    static let staleTempAge: TimeInterval = 60

    // MARK: public surface

    func plan(_ pieces: [ManagedConfigPiece], owner: ManagedConfigOwner) -> ManagedConfigPlan { prepare(.apply(pieces), owner: owner) }
    /// #2101: `pieces` after the owner's recorded `gone` ids are removed (one sheet for both).
    func plan(_ pieces: [ManagedConfigPiece], owner: ManagedConfigOwner, dropping gone: [String]) -> ManagedConfigPlan {
        prepare(gone.isEmpty ? .apply(pieces) : .applyDropping(pieces, gone: gone), owner: owner)
    }
    func planRemove(owner: ManagedConfigOwner, ids: [String]? = nil) -> ManagedConfigPlan { prepare(.remove(ids), owner: owner) }
    func planRepair(owner: ManagedConfigOwner, ids: [String]? = nil) -> ManagedConfigPlan { prepare(.repair(ids), owner: owner) }

    func apply(_ pieces: [ManagedConfigPiece], owner: ManagedConfigOwner) async -> ManagedConfigResult { await apply(plan(pieces, owner: owner)) }
    /// `ids == nil` removes every piece of `owner`.
    func remove(owner: ManagedConfigOwner, ids: [String]? = nil) async -> ManagedConfigResult { await apply(planRemove(owner: owner, ids: ids)) }
    /// #1244: the uninstall's Remove (every piece): a block whose markers are broken is not refused; the sheet says the file
    /// stays as it is and the record goes, and on Remove only Prosper's record is dropped. Declining changes nothing.
    func uninstall(owner: ManagedConfigOwner) async -> ManagedConfigResult { await apply(prepare(.uninstall, owner: owner)) }
    func repair(owner: ManagedConfigOwner, ids: [String]? = nil) async -> ManagedConfigResult { await apply(planRepair(owner: owner, ids: ids)) }
    /// A-INFO-1: Repair by the owner's declared pieces, recorded or not. A block whose record was lost
    /// and whose text was edited (apply refuses it as drift, repair(owner:ids:) does not know it) is
    /// replaced by the piece's block after the sheet shows the edits, then recorded, so Remove and
    /// uninstall can take it later. Declining writes nothing.
    func repair(_ pieces: [ManagedConfigPiece], owner: ManagedConfigOwner) async -> ManagedConfigResult {
        await apply(prepare(.repairPieces(pieces), owner: owner))
    }

    /// Executes a plan: consent, then write with the concurrent-write checks (errata C9).
    func apply(_ initial: ManagedConfigPlan) async -> ManagedConfigResult {
        var plan = initial
        var consented: (changes: ManagedConfigChangeSet, digests: [String: String])?
        var replans = 0
        var landed: [ManagedConfigPieceAction] = [] // committed in an earlier round of this call
        func merged(_ actions: [ManagedConfigPieceAction]) -> [ManagedConfigPieceAction] {
            landed + actions.filter { a in !landed.contains { $0.id == a.id } }
        }
        while true {
            if !plan.refusals.isEmpty {
                return .init(status: .refused, pieces: landed, refusals: plan.refusals, message: plan.refusals.map(\.description).joined(separator: "; "))
            }
            if plan.files.isEmpty { return .init(status: landed.isEmpty ? .nothingToDo : .done, pieces: merged(plan.actions)) }
            // A-INFO-7/9: the same lines over other bytes is a change the user never saw: ask again
            let digests = plan.writtenDigests
            if plan.asks, plan.changes != consented?.changes || digests != consented?.digests {
                var sheet = plan.changes
                // the same sheet again: name each file whose bytes differ (compared above without the note)
                if let consented, consented.changes == plan.changes {
                    for i in sheet.files.indices where digests[sheet.files[i].path] != consented.digests[sheet.files[i].path] {
                        sheet.files[i].notes.append(ManagedConfigPlan.changedUnderSheetNote)
                    }
                }
                guard await consent.confirm(sheet) else {
                    // QA #743 F1: only what an earlier round landed; the planned rest was never written
                    return .init(status: .denied, pieces: landed,
                                 message: landed.isEmpty ? "cancelled: nothing was written" : "cancelled: the rest was not written")
                }
                consented = (plan.changes, digests)
            }
            switch commit(plan) {
            case .done:
                return .init(status: .done, pieces: merged(plan.actions))
            case .failed(let why, let ids):
                return .init(status: .failed, pieces: merged(plan.actions.filter { ids.contains($0.id) }), message: why)
            case .changed(let ids):
                landed = merged(plan.actions.filter { ids.contains($0.id) })
                replans += 1
                guard replans <= ManagedConfig.maxReplans else { return .init(status: .fileChanged, pieces: landed, message: "file changed, retry") }
                plan = prepare(plan.operation, owner: plan.owner)
            }
        }
    }

    // MARK: plan

    func prepare(_ operation: ManagedConfigPlan.Operation, owner: ManagedConfigOwner) -> ManagedConfigPlan {
        let stateBytes = read(stateURL)
        let action: ManagedConfigChangeSet.Action
        switch operation {
        case .apply, .applyDropping: action = .apply
        case .remove, .uninstall: action = .remove
        case .repair, .repairPieces: action = .repair
        }
        func refused(_ reason: ManagedConfigRefusalReason) -> ManagedConfigPlan {
            ManagedConfigPlan(owner: owner, operation: operation, changes: .init(action: action, owner: owner.id, files: [], pieces: []),
                              refusals: [.init(pieceID: "*", target: "*", reason: reason)], files: [], stateHash: hash(stateBytes))
        }
        guard ManagedConfigPaths.isValidID(owner.id) else { return refused(.invalidPiece("owner id must be [A-Za-z0-9._-]")) }
        var state = ManagedConfigState()
        if let stateBytes {
            guard let decoded = Self.decodeState(stateBytes) else { return refused(.stateUnreadable) }
            state = decoded
        } else if !Self.absent(stateURL) {
            return refused(.stateUnreadable) // #1240: an empty state saved over it would drop every record
        }
        var planner = ManagedConfigPlanner(roots: roots, owner: owner, now: now(), state: state)
        switch operation {
        case .apply(let pieces), .repairPieces(let pieces), .applyDropping(let pieces, _):
            let ids = pieces.map(\.id)
            if Set(ids).count != ids.count { return refused(.invalidPiece("two pieces share an id")) }
            if case .applyDropping(_, let gone) = operation {
                for r in state.records where r.owner == owner.id && gone.contains(r.piece.id) { planner.remove(r) }
            }
            let repair = if case .repairPieces = operation { true } else { false }
            for p in pieces { planner.apply(p, repair: repair) }
        case .remove(let ids), .repair(let ids):
            let mine = state.records.filter { $0.owner == owner.id }
            for id in ids ?? [] where !mine.contains(where: { $0.piece.id == id }) {
                planner.refusals.append(.init(pieceID: id, target: "*", reason: .unknownPiece))
            }
            for r in mine where ids?.contains(r.piece.id) ?? true {
                if case .remove = operation { planner.remove(r) } else { planner.apply(r.piece, repair: true) }
            }
        case .uninstall:
            planner.forgetBroken = true
            for r in state.records where r.owner == owner.id { planner.remove(r) }
        }
        planner.finish()
        // A-INFO-5: on a case-insensitive volume two case variants are one file, written twice.
        var seen: [String: String] = [:]
        for path in planner.order {
            if let first = seen[path.lowercased()], first != path {
                planner.refusals.append(.init(pieceID: "*", target: planner.works[path]?.target ?? "*",
                                              reason: .badPath("\(planner.works[first]?.target ?? first) and \(planner.works[path]?.target ?? path) differ only by case")))
            }
            seen[path.lowercased()] = seen[path.lowercased()] ?? path
        }

        var changes: [ManagedConfigPlan.FileChange] = []
        var files: [ManagedConfigChangeSet.File] = []
        for path in planner.order {
            guard let w = planner.works[path] else { continue }
            let remaining = planner.state.records.contains { $0.path == path }
            let changed = w.text != (w.base ?? [])
            let delete = w.deleteFile && w.base != nil
            let newBytes = !w.deleteFile && changed && !w.steps.isEmpty ? w.text : nil
            let old = state.files.first { $0.path == (w.movedFrom ?? path) }
            var record: ManagedConfigFileRecord?
            if remaining {
                record = old ?? .init(path: path, target: w.target, existed: w.existed, initial: w.initial)
                record?.path = path // a moved record's file entry follows it
                record?.created = w.created
            }
            let forgets = w.leftAsItIs && !delete && newBytes == nil
            guard delete || newBytes != nil || !w.upserts.isEmpty || !w.deletes.isEmpty || record != old || w.movedFrom != nil else { continue }
            changes.append(.init(url: w.url, target: w.target, backupRel: w.backupRel, kitDir: w.kitDir, base: w.base, baseHash: hash(w.base),
                                 newBytes: newBytes, delete: delete, mode: w.mode, upserts: Array(w.upserts.values),
                                 deletes: w.deletes, fileRecord: record, kind: w.kind, movedFrom: w.movedFrom,
                                 pieces: Set(planner.pieceFiles.filter { $0.value == path }.keys), forgets: forgets))
            if forgets {
                files.append(.init(target: w.target, path: path, backupDirectory: backupsDir.appendingPathComponent(w.backupRel).deletingLastPathComponent().path,
                                   lines: [], notes: w.notes, leftAsItIs: true))
            } else if delete || newBytes != nil {
                // QA #724 INFO-13: the first step starts from the file as it is (absent: nothing, never the
                // `{}` skeleton) and the last ends at what is written (a restored original, or nothing).
                // A file that appears or goes is one whole-file hunk; otherwise one hunk per splice.
                let last = w.steps.count - 1
                let lines = delete || w.base == nil
                    ? ManagedConfigDiff.lines(old: w.base ?? [], new: delete ? [] : w.text, json: w.json)
                    : w.steps.enumerated().flatMap { i, s in
                        ManagedConfigDiff.lines(old: i == 0 ? (w.base ?? []) : s.old, new: i == last ? w.text : s.new,
                                                json: w.json, hide: w.hidden[i])
                    }
                files.append(.init(target: w.target, path: path,
                                   backupDirectory: backupsDir.appendingPathComponent(w.backupRel).deletingLastPathComponent().path,
                                   lines: lines, notes: w.notes, newFile: w.base == nil, deletesFile: delete))
            }
        }
        return ManagedConfigPlan(owner: owner, operation: operation,
                                 changes: .init(action: action, owner: owner.id, displayName: owner.displayName, files: files, pieces: planner.actions,
                                                identity: changes.map { ManagedConfigChangeSet.target(path: $0.url.path, base: $0.base,
                                                                                newBytes: $0.newBytes, deletes: $0.delete, mode: $0.mode) }),
                                 refusals: planner.refusals, files: changes, stateHash: hash(stateBytes))
    }

    // MARK: commit

    /// `committed`: the ids whose file change landed (and is in state) before the stop.
    enum CommitOutcome: Equatable { case done, changed(committed: Set<String>), failed(String, committed: Set<String>) }

    private func commit(_ plan: ManagedConfigPlan) -> CommitOutcome {
        ManagedConfig.writeLock.lock()
        defer { ManagedConfig.writeLock.unlock() }
        let stateBytes = read(stateURL)
        guard hash(stateBytes, at: stateURL) == plan.stateHash else { return .changed(committed: []) }
        var state = stateBytes.flatMap(Self.decodeState) ?? ManagedConfigState()
        // Spec 2.5 step 1: every target still matches the plan before anything is written.
        // #1244: a forget too, so markers mended while the sheet was up are planned again (a real Remove, asked anew)
        for f in plan.files where (f.writes || f.forgets) && hash(read(f.url), at: f.url) != f.baseHash { return .changed(committed: []) }
        // A-INFO-6: the path shape is re-checked after consent too: a symlink that appeared or went
        // while the sheet was up is a concurrent change (replan, and the sheet again if the set differs).
        for f in plan.files where f.writes {
            guard case .success(let t) = ManagedConfigPaths.resolve(f.target, kind: f.kind, owner: plan.owner, roots: roots),
                  t.url.path == f.url.path else { return .changed(committed: []) }
        }
        var committed: Set<String> = []
        for f in plan.files {
            if let from = f.movedFrom { // the target resolves elsewhere now: its records follow it
                for i in state.records.indices where state.records[i].path == from { state.records[i].path = f.url.path }
                if state.files.contains(where: { $0.path == f.url.path }) {
                    state.files.removeAll { $0.path == from }
                } else {
                    for i in state.files.indices where state.files[i].path == from { state.files[i].path = f.url.path }
                }
            }
            var firstBackup: String?
            if f.writes {
                do {
                    if let kitDir = f.kitDir { try createKitDir(kitDir, owner: plan.owner.id) }
                    try makeDirs(f.url.deletingLastPathComponent(), mode: ManagedConfig.privateDirMode)
                    var backup: URL?
                    if let base = f.base {
                        let first = !state.files.contains { $0.path == f.url.path }
                        backup = try writeBackup(base, rel: f.backupRel, kind: first ? "orig" : "pre")
                        if first { firstBackup = backup?.path }
                    }
                    if f.delete {
                        guard hash(read(f.url), at: f.url) == f.baseHash else { if let backup { _ = unlink(backup.path) }; return .changed(committed: committed) }
                        guard unlink(f.url.path) == 0 else {
                            return .failed("removing \(f.target) failed: \(String(cString: strerror(errno)))", committed: committed)
                        }
                    } else if let bytes = f.newBytes {
                        // #1243 (N947-d): the resolve pins only a path string, so the directory is opened once here and the
                        // opens and the rename below are relative to it: a parent swapped after this point is never followed.
                        // Checked first: the target still resolves to the same path, and that path's directory is the one held.
                        let dirURL = f.url.deletingLastPathComponent()
                        // #1431 (R1243-i3): O_SEARCH needs only search permission (a 0300 folder); fsync, openat, fstatat
                        // and renameat all work on it on Darwin
                        let dir = open(dirURL.path, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), dirErrno = errno
                        defer { if dir >= 0 { _ = close(dir) } }
                        guard dir >= 0 else {
                            if let backup { _ = unlink(backup.path) }
                            throw ManagedConfigPOSIXWriter.WriteError(step: "open directory", code: dirErrno)
                        }
                        var pinned = stat(), atPath = stat()
                        guard case .success(let again) = ManagedConfigPaths.resolve(f.target, kind: f.kind, owner: plan.owner, roots: roots),
                              again.url.path == f.url.path, fstat(dir, &pinned) == 0, stat(dirURL.path, &atPath) == 0,
                              pinned.st_dev == atPath.st_dev, pinned.st_ino == atPath.st_ino else {
                            if let backup { _ = unlink(backup.path) }
                            return .changed(committed: committed)
                        }
                        // #1431 (R1243-i1): stat() above follows links, so a link put back in place by the stat passes the
                        // dev/ino compare. The held directory's own path (F_GETPATH, link free) must be the resolved folder
                        // path, normalised the way the resolve did it (it drops the /private of /var and /tmp). Never a
                        // realpath of dirURL: that follows a link still in place now.
                        guard let heldPath = pinnedDirPath?(dir) ?? Self.path(of: dir),
                              Self.samePath(Self.dropPrivatePrefix(heldPath), dirURL.path, caseSensitive: fpathconf(dir, _PC_CASE_SENSITIVE) == 1) else {
                            if let backup { _ = unlink(backup.path) }
                            throw ManagedConfigPOSIXWriter.WriteError(step: "check directory", code: EEXIST, reason: "the directory is not the one held")
                        }
                        // #1025 (c): the mode as it is now; a chmod while the sheet was up changes no byte and stays
                        var st = stat()
                        let mode = stat(f.url.path, &st) == 0 ? st.st_mode & 0o7777 : f.mode
                        let temp = try writer.writeTemp(bytes, besides: f.url, mode: mode)
                        // errata C9: re-read and compare right before rename; Claude Code writes this file too.
                        guard hash(read(f.url), at: f.url) == f.baseHash else {
                            _ = unlink(temp.path)
                            if let backup { _ = unlink(backup.path) }
                            return .changed(committed: committed)
                        }
                        // #1226 (R1025-4): a chmod since the stat above, up to the rename itself, is kept. `old` holds
                        // the file being replaced (a chmod by path lands on it until the rename), `new` the temp.
                        // #1231: O_NOFOLLOW on the temp (Prosper's own file). #947 (R1231-1): and on the old file: f.url
                        // is already the resolved path, so a link there was swapped in after the plan.
                        // #1243 (N1231-a): O_NONBLOCK on the temp too, so a FIFO in its place cannot hang the open.
                        let old = openat(dir, f.url.lastPathComponent, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW), oldErrno = errno
                        let new = openat(dir, temp.lastPathComponent, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC), newErrno = errno
                        defer { if old >= 0 { _ = close(old) }; if new >= 0 { _ = close(new) } }
                        func held(_ fd: Int32) -> mode_t? { var s = stat(); return fd >= 0 && fstat(fd, &s) == 0 ? s.st_mode & 0o7777 : nil }
                        let before = held(old) ?? mode
                        do {
                            // a link at the resolved path: left as it is, nothing replaced (fails closed, no fallback)
                            if old < 0, oldErrno == ELOOP {
                                throw ManagedConfigPOSIXWriter.WriteError(step: "open target", code: oldErrno)
                            }
                            // #1243 (N1231-a): ANY failed open of the temp fails closed under its own name (a link where our
                            // temp was, or the temp gone), never as the chmod below on a bad handle, never renamed in
                            if new < 0 {
                                throw ManagedConfigPOSIXWriter.WriteError(step: "open temp", code: newErrno)
                            }
                            var handle = stat()
                            guard fstat(new, &handle) == 0, (handle.st_mode & S_IFMT) == S_IFREG else {
                                throw ManagedConfigPOSIXWriter.WriteError(step: "open temp", code: EFTYPE, reason: "not a regular file")
                            }
                            if before != mode, fchmod(new, before) != 0 {
                                throw ManagedConfigPOSIXWriter.WriteError(step: "chmod", code: errno)
                            }
                            beforeRename?(temp, new)
                            // the name about to be renamed is still the file held open: a link, hard link or FIFO swapped in
                            // since the open fails closed and nothing is renamed
                            var named = stat()
                            guard fstatat(dir, temp.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
                                  named.st_dev == handle.st_dev, named.st_ino == handle.st_ino else {
                                throw ManagedConfigPOSIXWriter.WriteError(step: "check temp", code: EEXIST, reason: "the temp file was replaced")
                            }
                            try writer.replace(f.url, with: temp, in: dir)
                        } catch {
                            _ = unlink(temp.path)
                            if let backup { _ = unlink(backup.path) }
                            throw error
                        }
                        // a chmod in the last instant before the rename: the replaced file shows it, the new one takes it.
                        // shortcut: fchmod failing here is ignored (the bytes have landed; undoing them would lose more).
                        // #1231 (R1226-1 a): only while the new file still has its mode from the rename; a chmod on it since stays.
                        if let after = held(old), after != before, held(new) == before { _ = fchmod(new, after) }
                    }
                } catch {
                    return .failed("writing \(f.target) failed: \(error)", committed: committed)
                }
            }
            state.records.removeAll { f.deletes.contains(ManagedConfigPlanner.key($0.owner, $0.piece.id)) }
            for u in f.upserts {
                state.records.removeAll { ManagedConfigPlanner.key($0.owner, $0.piece.id) == ManagedConfigPlanner.key(u.owner, u.piece.id) }
                state.records.append(u)
            }
            let old = state.files.first { $0.path == f.url.path }
            state.files.removeAll { $0.path == f.url.path }
            if var record = f.fileRecord {
                record.firstBackup = old?.firstBackup ?? firstBackup
                state.files.append(record)
            } else if let orig = old?.firstBackup, f.writes {
                // errata C10 narrowed by D8: the first-write backup goes with the last piece only when this
                // Remove wrote the file (a fresh `pre` copy now exists); after a .forget it stays in backups/.
                _ = unlink(orig)
            }
            do { try saveState(state) } catch {
                return .failed("saving managed-config state after \(f.target) failed: \(error)", committed: committed)
            }
            committed.formUnion(f.pieces)
        }
        if plan.files.contains(where: { $0.target.hasPrefix("kitconfig:") }) { removeEmptyKitDir(owner: plan.owner, state: state) }
        return .done
    }

    /// D2: when the owner's last `kitconfig:` piece has left, the dir Prosper created goes too, but
    /// only while it holds nothing except our `.prosper-kit` marker. Any other entry keeps it.
    private func removeEmptyKitDir(owner: ManagedConfigOwner, state: ManagedConfigState) {
        guard let slug = owner.kitSlug, ManagedConfigPaths.isValidSlug(slug) else { return }
        let dir = roots.configHome.appendingPathComponent(slug, isDirectory: true)
        let real = dir.resolvingSymlinksInPath().path + "/"
        guard !state.records.contains(where: { $0.path.hasPrefix(real) || $0.path.hasPrefix(dir.path + "/") }),
              case .ours = ManagedConfigPaths.ownership(of: dir, owner: owner.id),
              Self.entries(of: dir) == [ManagedConfigPaths.kitMarkerFile] else { return }
        if unlink(dir.appendingPathComponent(ManagedConfigPaths.kitMarkerFile).path) == 0 { _ = rmdir(dir.path) }
    }

    /// #1431: the path an open descriptor names now (F_GETPATH), nil when the call fails.
    static func path(of fd: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// #1431: F_GETPATH spells /private/var, /private/tmp and /private/etc; the resolve of the folder drops the prefix.
    /// Only that prefix is mapped, a link is never followed.
    static func dropPrivatePrefix(_ path: String) -> String {
        for d in ["/private/var", "/private/tmp", "/private/etc"] where path == d || path.hasPrefix(d + "/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    /// #1431: F_GETPATH gives the on-disk spelling, the configured path keeps its own. The dev/ino compare already holds,
    /// so on a case-insensitive volume (or when fpathconf fails) case and canonically equivalent forms (NFC/NFD) match.
    static func samePath(_ held: String, _ configured: String, caseSensitive: Bool) -> Bool {
        caseSensitive ? held == configured : held.compare(configured, options: .caseInsensitive) == .orderedSame
    }

    /// Every name in `dir` by readdir: FileManager hides AppleDouble `._*` names.
    static func entries(of dir: URL) -> [String]? {
        guard let d = opendir(dir.path) else { return nil }
        defer { closedir(d) }
        var out: [String] = []
        while let e = readdir(d) {
            let name = String(decoding: UnsafeRawBufferPointer(start: UnsafeRawPointer(e) + MemoryLayout<dirent>.offset(of: \.d_name)!, count: Int(e.pointee.d_namlen)), as: UTF8.self)   // in place: a record is shorter than the field
            if name != ".", name != ".." { out.append(name) }
        }
        return out.sorted()
    }

    private func createKitDir(_ dir: URL, owner: String) throws {
        switch ManagedConfigPaths.ownership(of: dir, owner: owner) {
        case .ours: return
        case .foreign: throw ManagedConfigRefusalReason.foreignDir
        case .absent: break
        }
        try makeDirs(dir, mode: ManagedConfig.privateDirMode)
        let marker = dir.appendingPathComponent(ManagedConfigPaths.kitMarkerFile)
        try writer.replace(marker, with: try writer.writeTemp(Array((owner + "\n").utf8), besides: marker, mode: 0o644))
    }

    private func makeDirs(_ dir: URL, mode: mode_t) throws {
        guard !FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: Int(mode)])
    }

    /// `backups/<root>/<rel>.<UTC yyyyMMdd-HHmmss>-<nn>.<orig|pre>`, 0600 in 0700 dirs.
    private func writeBackup(_ bytes: [UInt8], rel: String, kind: String) throws -> URL {
        let target = backupsDir.appendingPathComponent(rel)
        let dir = target.deletingLastPathComponent()
        for d in [roots.stateDir, backupsDir] {
            try makeDirs(d, mode: ManagedConfig.privateDirMode)
            _ = chmod(d.path, ManagedConfig.privateDirMode)
        }
        try makeDirs(dir, mode: ManagedConfig.privateDirMode)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now())
        var n = 0
        var url: URL
        repeat {
            url = dir.appendingPathComponent("\(target.lastPathComponent).\(stamp)-\(String(format: "%02d", n)).\(kind)")
            n += 1
        } while FileManager.default.fileExists(atPath: url.path)
        try writer.replace(url, with: try writer.writeTemp(bytes, besides: url, mode: ManagedConfig.privateFileMode))
        if kind == "pre" {
            let prefix = target.lastPathComponent + "."
            let pres = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".pre") }.sorted()
            for name in pres.dropLast(ManagedConfig.preWriteBackupsKept) { _ = unlink(dir.appendingPathComponent(name).path) }
        }
        return url
    }

    private func saveState(_ state: ManagedConfigState) throws {
        try makeDirs(roots.stateDir, mode: ManagedConfig.privateDirMode)
        _ = chmod(roots.stateDir.path, ManagedConfig.privateDirMode)
        let data = try Self.encoder.encode(state)
        try writer.replace(stateURL, with: try writer.writeTemp(Array(data), besides: stateURL, mode: ManagedConfig.privateFileMode))
    }

    // MARK: status (spec 2.4)

    /// The owner's pieces and their drift state. `declared` are the owner's current pieces: one with
    /// no record whose marker-matched block is on disk is adopted (spec 2.5 step 4, crash between
    /// the target write and the state write); others report `notApplied`.
    /// An unreadable state.json (written by a newer Prosper, half-edited) makes status write nothing
    /// and claim no adoption; check `stateIsReadable()` to tell the user.
    func status(owner: ManagedConfigOwner, declared: [ManagedConfigPiece] = []) -> [ManagedConfigPieceStatus] {
        var state = loadState()
        let readable = stateIsReadable()
        sweepStaleTemps(beside: state)
        // #2099: each target is read once per status, not once per piece (settings.json holds several); `.some(nil)` is a cached miss
        var files: [String: [UInt8]?] = [:]
        func bytes(_ url: URL) -> [UInt8]? {
            if let b = files[url.path] { return b }
            let b = read(url)
            files[url.path] = .some(b)
            return b
        }
        var out = state.records.filter { $0.owner == owner.id }.map { r in
            // the live file: the target may have become (or stopped being) a symlink since the write
            var live = r
            if case .success(let t) = ManagedConfigPaths.resolve(r.target, kind: r.piece.kind, owner: owner, roots: roots) { live.path = t.url.path }
            return ManagedConfigPieceStatus(id: r.piece.id, state: pieceState(live, in: state, bytes: bytes), target: r.target, path: live.path)
        }
        var adopted: [ManagedConfigRecord] = []
        for p in declared where !state.records.contains(where: { $0.owner == owner.id && $0.piece.id == p.id }) {
            var s = ManagedConfigPieceStatus(id: p.id, state: .notApplied, target: p.target, path: "")
            if readable, p.kind == .block, case .success(let t) = ManagedConfigPaths.resolve(p.target, kind: .block, owner: owner, roots: roots) {
                s.path = t.url.path
                let text = bytes(t.url) ?? []
                if case .present(let b, let e) = ManagedTextBlock.find(owner: owner.id, piece: p.id, in: text) {
                    let onDisk = ManagedTextBlock.bytes(of: text, begin: b, end: e)
                    let block = p.text.flatMap { body in ManagedTextBlock.syntax(for: t.url).map {
                        ManagedTextBlock.render(owner: owner.id, piece: p.id, version: owner.version, body: body, syntax: $0)
                    } }
                    // F1 (QA #723): adopt only the byte-equal block; an edited one is drift and stays unowned.
                    // A-INFO-3, #1226: the file's bytes, not String == (NFD) nor a lossy decode (U+FFFD).
                    guard let block, onDisk.elementsEqual(block.utf8) else { s.state = .drifted; out.append(s); continue }
                    adopted.append(.init(owner: owner.id, piece: p, target: t.display, path: t.url.path, written: block,
                                         hash: OrderedJSON.sha256(onDisk), version: owner.version, appliedAt: now(),
                                         sourceDir: owner.extensionDir?.path))
                    s.state = .adopted
                }
            }
            out.append(s)
        }
        if !adopted.isEmpty {
            ManagedConfig.writeLock.lock()
            defer { ManagedConfig.writeLock.unlock() }
            guard let fresh = decodedState() else { return out } // never overwrite a state file we cannot read
            state = fresh
            for a in adopted where !state.records.contains(where: { $0.owner == a.owner && $0.piece.id == a.piece.id }) {
                state.records.append(a)
                if !state.files.contains(where: { $0.path == a.path }) {
                    state.files.append(.init(path: a.path, target: a.target, existed: true))
                }
            }
            try? saveState(state)
        }
        return out
    }

    /// errata A12: `disableAllHooks` at user scope also silences statusLine; the status page says so.
    func hooksDisabledAtUserScope() -> Bool {
        guard let bytes = read(roots.claude.appendingPathComponent("settings.json")), let doc = try? OrderedJSON(bytes: bytes),
              case .bool(true)? = doc.node(at: ["disableAllHooks"])?.value else { return false }
        return true
    }

    private func pieceState(_ r: ManagedConfigRecord, in state: ManagedConfigState, bytes read: (URL) -> [UInt8]?) -> ManagedConfigPieceState {
        let url = URL(fileURLWithPath: r.path)
        if let src = r.sourceDir, !FileManager.default.fileExists(atPath: src) { return .orphaned }
        let bytes = read(url)
        if bytes != nil, access(url.path, W_OK) != 0 { return .unwritable }
        guard let bytes else { return .missing }
        switch r.piece.kind {
        case .seed:
            return .applied
        case .block:
            switch ManagedTextBlock.find(owner: r.owner, piece: r.piece.id, in: bytes) {
            case .absent: return .missing
            case .corrupt: return .corrupt
            case .present(let b, let e):
                guard ManagedTextBlock.bytes(of: bytes, begin: b, end: e).elementsEqual(r.written.utf8) else { return .drifted } // A-INFO-3, #1226
                for line in ManagedTextBlock.bodyLines(of: r.written) where line.hasPrefix("@/") {
                    let path = String(line.dropFirst()).replacingOccurrences(of: "\\ ", with: " ")
                    if !FileManager.default.fileExists(atPath: path) { return .importMissing }
                }
                return .applied
            }
        case .json:
            guard let doc = try? OrderedJSON(bytes: bytes) else { return .corrupt }
            let node = doc.node(at: r.piece.path ?? [])
            switch r.piece.op {
            case .append?:
                guard case .array(let els)? = node?.value, els.contains(where: { OrderedJSON.hash($0.value) == r.hash }) else { return .missing }
                return .applied
            case .union?:
                guard case .array(let els)? = node?.value else { return .missing }
                let present = els.compactMap { if case .string(let s) = $0.value { return s } else { return nil } }
                return r.claimed.allSatisfy(present.containsBytes) ? .applied : .missing
            case .set?:
                guard let node else { return .missing }
                let h = OrderedJSON.hash(node.value)
                if h == r.hash { return .applied }
                if state.records.contains(where: { $0.path == r.path && $0.piece.path == r.piece.path && $0.owner != r.owner && $0.hash == h }) {
                    return .conflict
                }
                return .replaced
            case nil:
                return .corrupt
            }
        }
    }

    /// D6 (errata E5): deletes `.<name>.prosper-<UUID>` regular files beside a recorded path once they
    /// are older than `staleTempAge` (wall clock against the file's mtime), under the write lock, so a
    /// temp of a write in flight is never taken. Nothing else is ever deleted.
    private func sweepStaleTemps(beside state: ManagedConfigState) {
        let targets = Set(state.records.map(\.path) + state.files.map(\.path)).map { URL(fileURLWithPath: $0) }
        guard !targets.isEmpty else { return }
        ManagedConfig.writeLock.lock()
        defer { ManagedConfig.writeLock.unlock() }
        let cutoff = Date().addingTimeInterval(-ManagedConfig.staleTempAge).timeIntervalSince1970
        for target in targets {
            let dir = target.deletingLastPathComponent()
            let prefix = "." + target.lastPathComponent + ".prosper-"
            for name in Self.entries(of: dir) ?? [] where name.hasPrefix(prefix) {
                let tail = String(name.dropFirst(prefix.count))
                guard tail.count == 36, UUID(uuidString: tail) != nil else { continue }
                let path = dir.appendingPathComponent(name).path
                var st = stat()
                guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, Double(st.st_mtimespec.tv_sec) < cutoff else { continue }
                _ = unlink(path)
            }
        }
    }

    /// Every file a record points at: the paths the status refresh watches (never the state dir).
    func recordedPaths() -> [String] {
        let state = loadState()
        return Array(Set(state.records.map(\.path) + state.files.map(\.path))).sorted()
    }

    /// Owners with at least one record, installed or not (a vanished one reports `orphaned`).
    func ownerIDs() -> [String] { Array(Set(loadState().records.map(\.owner))).sorted() }

    // MARK: helpers

    /// False when state.json exists but does not decode: apply, remove and repair refuse, status writes nothing.
    func stateIsReadable() -> Bool { decodedState() != nil }

    /// nil: the file exists and does not decode. Absent file: an empty state.
    private func decodedState() -> ManagedConfigState? {
        guard let bytes = read(stateURL) else { return Self.absent(stateURL) ? ManagedConfigState() : nil } // #1240
        return Self.decodeState(bytes)
    }

    private func loadState() -> ManagedConfigState {
        read(stateURL).flatMap(Self.decodeState) ?? ManagedConfigState()
    }

    /// A-INFO-8: a state written by a newer Prosper (version above ours) is unreadable, so nothing
    /// re-saves it and drops the fields this build does not know.
    static func decodeState(_ bytes: [UInt8]) -> ManagedConfigState? {
        guard let state = try? decoder.decode(ManagedConfigState.self, from: Data(bytes)),
              state.version <= ManagedConfigState.currentVersion else { return nil }
        return state
    }

    private func read(_ url: URL) -> [UInt8]? {
        onRead?(url.path)
        return FileManager.default.contents(atPath: url.path).map { Array($0) }
    }
    private func hash(_ bytes: [UInt8]?) -> String { bytes.map(OrderedJSON.sha256) ?? "absent" }
    /// #1240: what is at `url` now, against a plan's hash. read() answers nil for an existing file it cannot
    /// read too: that is "unreadable", which no plan holds, so the commit answers changed and the replan refuses.
    private func hash(_ bytes: [UInt8]?, at url: URL) -> String { bytes != nil || Self.absent(url) ? hash(bytes) : "unreadable" }
    /// #1240: absent only when lstat says ENOENT; an entry that is there, or an lstat that fails otherwise, is not.
    static func absent(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) != 0 && errno == ENOENT }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
