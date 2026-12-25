import Darwin
import Foundation
import os
import Security

/// #2959 (plan C3, row "Processes"): which of the asked folders the running programs of this user have open. IT ONLY
/// READS, and only what the kernel tells about a process: no permission is asked for, nothing is logged.
///
/// "Used" is a program whose current or root folder, an open file or a mapped file is the folder or inside of it. A
/// program that sits in a folder above it is no user.
///
/// Not seen: processes of other users and of root (`Answer.notSeen`), other Macs, a file a program closed again, a
/// thread with a current folder of its own, a socket file, and a file with several hard links that the kernel tells
/// under a name outside of the folder. Prosper's own process is looked at like any other.
///
/// "Free" needs every process of this user read in full. One that cannot be read is told by name and signing (see
/// `Unread`). Two answers about a single open file are no failure (#2960): a file that is dead or closed, and one that
/// macOS shows to nobody but its own programs, held by a program of Apple's (counted: `Looked.passedOver`).
enum ProcessFolders {
    enum How: Int, Hashable, Sendable { case folder, file, mapped }

    struct Use: Hashable, Sendable {
        let pid: pid_t
        /// The program's file name, "" when it cannot be told.
        let program: String
        let how: How
    }

    /// The first 20 and how many there are.
    struct Told<T: Hashable & Sendable>: Hashable, Sendable {
        let first: [T], count: Int
        init(_ all: [T]) { first = Array(all.prefix(20)); count = all.count }
    }

    /// A process of this user that was not read in full.
    struct Unread: Hashable, Sendable {
        enum Part: Int, Hashable, Sendable { case process, folder, files, file, mapped }
        let pid: pid_t
        let program: String
        /// The kernel runs it as a part of macOS: from its signature, not from its name or place.
        let isApple: Bool
        let part: Part
        /// The system's error number; 0: an answer that was short, full or without a path.
        let code: Int32
    }

    enum Why: Hashable, Sendable {
        /// The asked folder is gone, or its path is not a full one.
        case folder
        case processList(Int32)
        case unread(Told<Unread>)
        /// So many programs were still new after the last listing.
        case keepsStarting(Int)
        case tooSlow, cancelled
    }

    enum NotSeen: Hashable, Sendable, CaseIterable { case otherUsers, root }

    enum Answer: Hashable, Sendable {
        case used(by: Told<Use>)
        case free
        case cannotTell(Why)
        /// Holds for every answer: whose programs were not looked at.
        var notSeen: [NotSeen] { NotSeen.allCases }
    }

    /// The answers of one look.
    struct Looked: Hashable, Sendable {
        let answers: [String: Answer]
        /// Open files of Apple's programs that this user may not see, whatever the answers are. The kernel refuses them
        /// for who asks and for the file, not for the program; the finder has read all of the item as the same user, so
        /// none of them is in it.
        let passedOver: Int
        subscript(_ folder: String) -> Answer? { answers[folder] }
    }

    /// The kernel's calls, each with what it returned and its error number.
    struct Calls: Sendable {
        typealias Got = (count: Int32, code: Int32)
        var pids: @Sendable (UnsafeMutableRawBufferPointer) -> Got
        var info: @Sendable (pid_t, Int32, UInt64, UnsafeMutableRawBufferPointer) -> Got
        var fileInfo: @Sendable (pid_t, Int32, UnsafeMutableRawBufferPointer) -> Got
        var program: @Sendable (pid_t) -> String
        var isApple: @Sendable (pid_t) -> Bool

        static let live = Calls(
            pids: { b in
                errno = 0
                let n = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), b.baseAddress, Int32(clamping: b.count))
                return (n, errno)
            },
            info: { pid, flavor, arg, b in
                errno = 0
                let n = proc_pidinfo(pid, flavor, arg, b.baseAddress, Int32(clamping: b.count))
                return (n, errno)
            },
            fileInfo: { pid, fd, b in
                errno = 0
                let n = proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, b.baseAddress, Int32(clamping: b.count))
                return (n, errno)
            },
            program: { pid in
                var b = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
                let n = proc_pidpath(pid, &b, UInt32(b.count))
                guard n > 0, Int(n) <= b.count else { return "" }
                return (String(decoding: b.prefix(Int(n)), as: UTF8.self) as NSString).lastPathComponent
            },
            isApple: { pid in
                var code: SecCode?
                var info: CFDictionary?
                guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
                      let code,
                      SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self),
                                                    SecCSFlags(rawValue: kSecCSDynamicInformation), &info) == errSecSuccess,
                      let status = (info as? [CFString: Any])?[kSecCodeInfoStatus] as? NSNumber else { return false }
                return SecCodeStatus(rawValue: status.uint32Value).contains(.platform)
            })
    }

    /// One pass for all folders, off the main thread. After `limit` seconds, or when the task is cancelled, every
    /// folder reads "cannot tell"; that holds even when a call of the kernel hangs (a file on a dead network disk):
    /// its thread is left behind and ends with that call.
    static func look(for folders: [String], calls: Calls = .live, limit: TimeInterval = 10) async -> Looked {
        let run = FolderLook(folders: folders, calls: calls)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                let q = DispatchQueue.global(qos: .userInitiated)
                q.async {
                    q.async { run.work() }
                    if run.ended.wait(timeout: .now() + limit) == .timedOut { run.stop(.tooSlow) }
                    c.resume(returning: run.answers)
                }
            }
        } onCancel: {
            run.stop(.cancelled)
        }
    }

    // MARK: Paths

    /// The one way to fold a path (`CleanupFinder.isIn` uses it too); here once instead of for every pair. The data
    /// volume's own place is taken off: the kernel tells some files by that name.
    static func folded(_ path: String) -> [UInt8] {
        let b = plain(path)
        guard isOnDataPlace(b) else { return b }
        return b.count < dataPlace.count ? [47] : Array(b.dropFirst(dataPlace.count - 1))
    }

    /// The path goes through /System/Volumes/Data, so the same folder has a shorter name too.
    static func isOnDataPlace(_ path: String) -> Bool { isOnDataPlace(plain(path)) }

    private static let dataPlace = Array("/system/volumes/data/".utf8)
    private static func plain(_ path: String) -> [UInt8] { Array(path.precomposedStringWithCanonicalMapping.lowercased().utf8) }
    private static func isOnDataPlace(_ b: [UInt8]) -> Bool {
        b.starts(with: dataPlace) || b.count == dataPlace.count - 1 && dataPlace.starts(with: b)
    }

    static func isIn(_ child: [UInt8], _ parent: [UInt8]) -> Bool {
        child == parent || child.starts(with: parent.last == 47 ? parent : parent + [47])
    }
}

// MARK: - One look

private struct LookStopped: Error {}
/// A part of a process that was not told.
private struct NotTold: Error { let part: ProcessFolders.Unread.Part, code: Int32 }

private final class FolderLook: Sendable {
    typealias F = ProcessFolders

    private struct End { var answers: F.Looked?; var stopped: F.Why? }
    private struct Found {
        /// By process, so one that is read again is not counted twice.
        var passedOver: [pid_t: Int] = [:]
        var next = 0
        var read: [pid_t: UInt64] = [:]
        var uses: [Int: Set<F.Use>] = [:]
        var unread: [F.Unread] = []
    }
    private enum State { case running(UInt64), ended, missing, unknown(Int32) }

    let ended = DispatchSemaphore(value: 0)
    private let folders: [String]
    private let calls: F.Calls
    private let end = OSAllocatedUnfairLock(initialState: End())
    private let found = OSAllocatedUnfairLock(initialState: Found())

    init(folders: [String], calls: F.Calls) {
        self.folders = Array(Set(folders))
        self.calls = calls
    }

    func stop(_ why: F.Why) {
        end.withLock { if $0.answers == nil, $0.stopped == nil { $0.stopped = why } }
        ended.signal()
    }

    var answers: F.Looked {
        end.withLock { e in e.answers ?? all(.cannotTell(e.stopped ?? .cancelled)) }
    }

    private func all(_ a: F.Answer) -> F.Looked {
        F.Looked(answers: Dictionary(uniqueKeysWithValues: folders.map { ($0, a) }), passedOver: 0)
    }

    private func check() throws { if end.withLock({ $0.stopped != nil }) { throw LookStopped() } }

    func work() {
        guard let a = try? look() else { return }  // only a stop throws, and it has said why
        end.withLock { if $0.stopped == nil { $0.answers = a } }
        ended.signal()
    }

    private func look() throws -> F.Looked {
        let real = folders.map { f in f.hasPrefix("/") ? CleanupFinder.realPath(f).map(F.folded) : nil }
        guard real.contains(where: { $0 != nil }) else { return all(.cannotTell(.folder)) }
        var late = 0
        do {
            var next = try pids()
            // The first listing, then at most two more for what started meanwhile.
            for _ in 0..<3 {
                try read(next, real)
                next = try unsettled(pids())
                if next.isEmpty { break }
            }
            late = next.count
        } catch let e as NotTold {
            return all(.cannotTell(.processList(e.code)))
        }
        let f = found.withLock { $0 }
        let unread = f.unread.sorted { ($0.isApple ? 1 : 0, $0.pid, $0.part.rawValue) < ($1.isApple ? 1 : 0, $1.pid, $1.part.rawValue) }
        let answers = Dictionary(uniqueKeysWithValues: folders.enumerated().map { i, folder -> (String, F.Answer) in
            if real[i] == nil { return (folder, .cannotTell(.folder)) }
            if let u = f.uses[i] {
                return (folder, .used(by: F.Told(u.sorted { ($0.pid, $0.how.rawValue) < ($1.pid, $1.how.rawValue) })))
            }
            if !unread.isEmpty { return (folder, .cannotTell(.unread(F.Told(unread)))) }
            return (folder, late > 0 ? .cannotTell(.keepsStarting(late)) : .free)
        })
        return F.Looked(answers: answers, passedOver: f.passedOver.values.reduce(0, +))
    }

    // MARK: Processes

    private func pids() throws -> [pid_t] {
        let all: [pid_t] = try list(.process, zero: 0) { self.calls.pids($0) }
        guard !all.isEmpty else { throw NotTold(part: .process, code: 0) }
        return all.filter { $0 > 0 }
    }

    /// Those of a listing that were not read: new ones, and ones that were gone while they were read but are listed
    /// still. The same number with another start time is another process. One that ended and only waits for its parent
    /// has nothing open.
    private func unsettled(_ listed: [pid_t]) throws -> [pid_t] {
        let read = found.withLock { $0.read }
        return try listed.filter { pid -> Bool in
            try check()
            switch state(pid) {
            case .running(let start): return read[pid] != start
            case .ended: return false
            case .missing, .unknown: return read[pid] == nil
            }
        }
    }

    private func state(_ pid: pid_t) -> State {
        func ask(_ arg: UInt64) -> (proc_bsdinfo, F.Calls.Got) {
            var b = proc_bsdinfo()
            let got = withUnsafeMutableBytes(of: &b) { calls.info(pid, PROC_PIDTBSDINFO, arg, $0) }
            return (b, got)
        }
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let (b, got) = ask(0)
        if got.count == size { return .running(b.pbi_start_tvsec &* 1_000_000 &+ b.pbi_start_tvusec) }
        guard got.code == ESRCH else { return .unknown(got.code) }
        let (z, dead) = ask(1)  // 1: ended ones too
        return dead.count == size && z.pbi_status == UInt32(SZOMB) ? .ended : .missing
    }

    /// Four at a time: the mapped files of all programs one after the other take some 4 seconds.
    private func read(_ pids: [pid_t], _ real: [[UInt8]?]) throws {
        found.withLock { $0.next = 0 }
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            var known: [String: [Int]] = [:]
            while let pid = self.found.withLock({ f -> pid_t? in
                guard f.next < pids.count else { return nil }
                f.next += 1
                return pids[f.next - 1]
            }), (try? self.check()) != nil {
                try? self.read(pid, real, &known)
            }
        }
        try check()
    }

    private func read(_ pid: pid_t, _ real: [[UInt8]?], _ known: inout [String: [Int]]) throws {
        let start: UInt64
        switch state(pid) {
        case .running(let s): start = s
        case .ended, .missing: return  // the next listing says whether it is really gone
        case .unknown(let code):
            note(pid, 0, [:], [NotTold(part: .process, code: code)])
            return
        }
        var hits: [Int: Set<F.How>] = [:]
        var refused: [NotTold] = []
        func seen(_ path: String, _ how: F.How) {
            let at = known[path] ?? {
                let p = F.folded(path)
                let at = real.indices.filter { i in real[i].map { F.isIn(p, $0) } ?? false }
                known[path] = at
                return at
            }()
            for i in at { hits[i, default: []].insert(how) }
        }
        // The mapped files first: their list ends the same way for the last one and for a process that is ending; the
        // calls after it tell the two apart.
        func gone(_ part: () throws -> [NotTold]) throws -> Bool {
            do {
                let more = try part()
                refused += more
            } catch let e as NotTold {
                if e.code == ESRCH { return true }  // as above
                refused.append(e)
            }
            return false
        }
        if try gone({ try mapped(pid, seen); return [] }) { return }
        if try gone({ try files(pid, seen) }) { return }
        if try gone({ try places(pid, seen); return [] }) { return }
        note(pid, start, hits, refused)
    }

    private func note(_ pid: pid_t, _ start: UInt64, _ hits: [Int: Set<F.How>], _ refused: [NotTold]) {
        let program = hits.isEmpty && refused.isEmpty ? "" : calls.program(pid)
        let apple = refused.isEmpty ? false : calls.isApple(pid)
        // A single file only: whatever else of the process was refused keeps it unread.
        let left = refused.filter { !(apple && $0.part == .file && $0.code == EPERM) }
        let over = refused.count - left.count
        found.withLock { f in
            f.read[pid] = start
            f.passedOver[pid] = over
            for (i, hows) in hits { f.uses[i, default: []].formUnion(hows.map { F.Use(pid: pid, program: program, how: $0) }) }
            f.unread += Set(left.map { F.Unread(pid: pid, program: program, isApple: apple, part: $0.part, code: $0.code) })
        }
    }

    // MARK: One process

    private func places(_ pid: pid_t, _ seen: (String, F.How) -> Void) throws {
        let one = MemoryLayout<vnode_info_path>.size
        try room(MemoryLayout<proc_vnodepathinfo>.size) { b in
            let got = calls.info(pid, PROC_PIDVNODEPATHINFO, 0, b)
            guard Int(got.count) == b.count else { throw NotTold(part: .folder, code: got.code) }
            guard let cwd = try path(b, 0, .folder) else { throw NotTold(part: .folder, code: 0) }
            seen(cwd, .folder)
            // Without a root folder of its own a process has none here.
            if let root = try path(b, one, .folder) { seen(root, .folder) }
        }
    }

    private func files(_ pid: pid_t, _ seen: (String, F.How) -> Void) throws -> [NotTold] {
        var refused: [NotTold] = []
        let fds: [proc_fdinfo] = try list(.files, zero: proc_fdinfo()) { self.calls.info(pid, PROC_PIDLISTFDS, 0, $0) }
        try room(MemoryLayout<vnode_fdinfowithpath>.size) { b in
            for fd in fds where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                try check()
                let got = calls.fileInfo(pid, fd.proc_fd, b)
                if got.count <= 0, got.code == EBADF { continue }  // closed since the listing, or a socket now
                // The file is dead: revoked, its disk was forced off, or it was closed just now (xnu: pid_vnodeinfopath,
                // vnode_getiocount). A file that is merely deleted is told with its last path.
                if got.count <= 0, got.code == ENOENT { continue }
                if got.count <= 0, got.code == ESRCH { throw NotTold(part: .file, code: ESRCH) }
                do {
                    guard Int(got.count) == b.count, let p = try path(b, MemoryLayout<proc_fileinfo>.size, .file) else {
                        throw NotTold(part: .file, code: got.code)
                    }
                    seen(p, .file)
                } catch let e as NotTold { refused.append(e) }  // the other files are looked at all the same
            }
        }
        return refused
    }

    private func mapped(_ pid: pid_t, _ seen: (String, F.How) -> Void) throws {
        try room(MemoryLayout<proc_regionwithpathinfo>.size) { b in
            var at: UInt64 = 0, any = false
            while true {
                try check()
                let got = calls.info(pid, PROC_PIDREGIONPATHINFO, at, b)
                if got.count <= 0, got.code == EINVAL, any { return }  // none after this one
                guard Int(got.count) == b.count else { throw NotTold(part: .mapped, code: got.code) }
                any = true
                if let p = try path(b, MemoryLayout<proc_regioninfo>.size, .mapped) { seen(p, .mapped) }
                let r = b.load(as: proc_regioninfo.self)
                let (next, over) = r.pri_address.addingReportingOverflow(r.pri_size)
                guard !over, next > at else { throw NotTold(part: .mapped, code: 0) }
                at = next
            }
        }
    }

    /// The path of a `vnode_info_path` at `offset`; nil when there is no file at all. A file without a path, or with
    /// one that was cut, is refused.
    private func path(_ b: UnsafeMutableRawBufferPointer, _ offset: Int, _ part: F.Unread.Part) throws -> String? {
        let v = b.loadUnaligned(fromByteOffset: offset, as: vnode_info.self)
        let from = offset + MemoryLayout<vnode_info>.size
        let bytes = b[from..<(offset + MemoryLayout<vnode_info_path>.size)]
        guard let nul = bytes.firstIndex(of: 0) else { throw NotTold(part: part, code: 0) }
        if nul == from, v.vi_stat.vst_ino == 0, v.vi_fsid.val.0 == 0 { return nil }
        guard bytes.first == 47 else { throw NotTold(part: part, code: 0) }
        return String(decoding: bytes[from..<nul], as: UTF8.self)
    }

    // MARK: Buffers

    private func room(_ size: Int, _ body: (UnsafeMutableRawBufferPointer) throws -> Void) throws {
        let b = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
        defer { b.deallocate() }
        b.initializeMemory(as: UInt8.self, repeating: 0)
        try body(b)
    }

    /// A list of unknown length: asked for its size first, then with room to spare. A buffer that came back full may
    /// be cut, so it is asked again with twice the room.
    private func list<T>(_ part: F.Unread.Part, zero: T, _ call: (UnsafeMutableRawBufferPointer) -> F.Calls.Got) throws -> [T] {
        let one = MemoryLayout<T>.stride
        let need = call(UnsafeMutableRawBufferPointer(start: nil, count: 0))
        guard need.count > 0 else { throw NotTold(part: part, code: need.code) }
        var count = Int(need.count) / one + 32
        for _ in 0..<6 {
            try check()
            var all = [T](repeating: zero, count: count)
            let got = all.withUnsafeMutableBytes { call($0) }
            guard got.count >= 0, got.count > 0 || got.code == 0, Int(got.count) % one == 0 else {
                throw NotTold(part: part, code: got.code)
            }
            let n = Int(got.count) / one
            if n < count { return Array(all.prefix(n)) }
            count *= 2
        }
        throw NotTold(part: part, code: 0)
    }
}
