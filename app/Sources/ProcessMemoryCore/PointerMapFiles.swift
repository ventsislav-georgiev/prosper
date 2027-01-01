import Foundation

/// The system calls a test replaces. Each answers as the system's own does.
struct PointerMapCalls: Sendable {
    var file = FileCalls()
    /// On the disk itself. Where a disk knows no F_FULLFSYNC, fsync has to do.
    var sync: @Sendable (Int32) -> Bool = { fcntl($0, F_FULLFSYNC) == 0 || fsync($0) == 0 }
    var rename: @Sendable (String, String) -> Int32 = { Foundation.rename($0, $1) }
    var clone: @Sendable (Int32, String) -> Int32 = { fclonefileat($0, AT_FDCWD, $1, 0) }
    var free: @Sendable (URL) -> UInt64 = { OldValueFile.freeSpace(of: $0) }
}

/// The names of files that are only there in passing. A crash can leave one behind; the next writer takes it away.
enum PointerMapPassing {
    static let writing = "passing-", opening = "opening-"

    static func name(_ prefix: String, beside file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(prefix + UUID().uuidString)
    }

    /// For a folder of Process Lab's own, never for one a person chose: made when it is missing, for this person only, left
    /// out of backups, swept.
    static func prepare(_ folder: URL, now: Date = Date()) throws(PointerMapFault) {
        do { try OldValueFile.prepare(folder) } catch { throw PointerMapFault(error) }
        // One that was there already may be open to others.
        guard chmod(folder.path, 0o700) == 0 else { throw .folder }
        sweep(folder, now: now)
    }

    /// Takes away what a crash left: only our names, only this person's files, only what nobody holds and nobody has
    /// touched for a minute.
    static func sweep(_ folder: URL, now: Date = Date()) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let prefix = [writing, opening].first(where: name.hasPrefix),
                  UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let path = folder.appendingPathComponent(name).path
            let held = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
            guard held >= 0 else { continue }
            defer { close(held) }
            var info = stat()
            guard fstat(held, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  Double(info.st_ctimespec.tv_sec) < now.timeIntervalSince1970 - 60 else { continue }
            unlink(path)
        }
    }

    static let persons = ".prosper-"

    /// #3608: takes away what a crash left in a folder that a person chose: only names of exactly `persons` and a UUID, only this
    /// person's regular files with one link that nobody has changed for a day, never `keep`. The folder is opened once and never
    /// named again. It looks at `most` names, goes into no folder, and whatever fails is left as it is.
    static func sweepPersons(_ folder: URL, keep: String, now: Date = Date(), most: Int = 10_000) {
        guard let list = opendir(folder.path) else { return }
        defer { closedir(list) }
        let opened = dirfd(list)
        var seen = 0
        while seen < most, let entry = readdir(list) {
            seen += 1
            let raw = Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!, count: Int(entry.pointee.d_namlen)))   // in place: a record is shorter than the field
            let name = String(decoding: raw, as: UTF8.self), id = String(name.dropFirst(persons.count))
            // The bytes too: a name that is no UTF-8 would be decoded to another one.
            guard name.hasPrefix(persons), UUID(uuidString: id)?.uuidString == id, name.utf8.elementsEqual(raw), name != keep else { continue }
            var info = stat()
            guard fstatat(opened, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_nlink == 1,
                  Double(info.st_mtimespec.tv_sec) < now.timeIntervalSince1970 - 86_400 else { continue }
            _ = unlinkat(opened, name, 0)
        }
    }
}

/// The new map until it has its name. Goes away with this object unless it was given the name.
final class PointerMapPassingFile {
    let url: URL
    private let descriptor: Int32
    private let calls: PointerMapCalls
    private let isPersons: Bool
    private var isNamed = false

    /// - Parameter isPersons: a file in a folder that a person chose. It belongs into backups, and not every disk a
    ///   person has knows locks: what an earlier crash left there goes by its age, once this one is open.
    /// - Parameter isMarked: false: one that will be a person's, written in a folder of our own: that is in no backup, and a mark would go along.
    init(beside file: URL, calls: PointerMapCalls, isPersons: Bool = false, isMarked: Bool = true) throws(PointerMapFault) {
        url = PointerMapPassing.name(isPersons ? PointerMapPassing.persons : PointerMapPassing.writing, beside: file)
        self.calls = calls
        self.isPersons = isPersons
        let lock = isPersons ? 0 : O_EXLOCK | O_NONBLOCK
        // The lock tells `sweep` that somebody is at work.
        descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | lock, 0o600)
        guard descriptor >= 0 else { throw PointerMapFault(OldValueFault(step: .create, code: errno)) }
        if isPersons { PointerMapPassing.sweepPersons(file.deletingLastPathComponent(), keep: url.lastPathComponent) }
        if isPersons || !isMarked { return }
        var place = url, values = URLResourceValues()
        values.isExcludedFromBackup = true
        // Before the first byte. Without it the file would land in a backup, so it is not written.
        do { try place.setResourceValues(values) } catch { throw .cannotWrite }
    }

    deinit {
        guard descriptor >= 0 else { return }
        if !isNamed { unlink(url.path) }
        close(descriptor)
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: UInt64) throws(PointerMapFault) {
        guard let offset = off_t(exactly: offset) else { throw .tooLarge }
        var done = 0
        while done < bytes.count, let from = bytes.baseAddress {
            let count = calls.file.write(descriptor, from + done, bytes.count - done, offset + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw PointerMapFault(OldValueFault(step: .write, code: count < 0 ? errno : ENOSPC)) }
            done += count
        }
    }

    func write(_ bytes: [UInt8], at offset: UInt64) throws(PointerMapFault) {
        try bytes.withUnsafeBytes { bytes in
            Result { () throws(PointerMapFault) in try write(bytes, at: offset) }
        }.get()
    }

    /// Gives the new file what a person gave the one it replaces: its tags and its other marks, and who may read and write it.
    /// Where the disk or the system refuses, the new one stays for this person only: less is lost than with no file at all.
    func takeOver(from old: URL) {
        let from = open(old.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard from >= 0 else { return }
        defer { close(from) }
        var info = stat(), own = stat()
        guard fstat(from, &info) == 0, info.st_mode & S_IFMT == S_IFREG, fstat(descriptor, &own) == 0 else { return }
        _ = fcopyfile(from, descriptor, nil, copyfile_flags_t(COPYFILE_XATTR))
        // Without its list of who may not, the rights alone would open it to more people.
        guard fcopyfile(from, descriptor, nil, copyfile_flags_t(COPYFILE_ACL)) == 0 else { return }
        var rights = info.st_mode & 0o777
        // The rights of a group are not for another group.
        if own.st_gid != info.st_gid, fchown(descriptor, uid_t.max, info.st_gid) != 0 { rights &= ~0o070 }
        _ = fchmod(descriptor, rights)
    }

    func sync() throws(PointerMapFault) {
        errno = 0
        guard calls.sync(descriptor) || isPersons && [ENOTSUP, EINVAL].contains(errno) else {
            throw PointerMapFault(OldValueFault(step: .write, code: errno))
        }
    }

    /// One step: the old file is there until the new one is.
    func name(_ file: URL) throws(PointerMapFault) {
        guard calls.rename(url.path, file.path) == 0 else {
            throw PointerMapFault(OldValueFault(step: .write, code: errno))
        }
        isNamed = true
    }
}

/// A file mapped into memory that nobody can change or cut.
///
/// A mapped page behind the end of a file that was cut ends the program that touches it (SIGBUS), and there is no way to
/// ask first. A lock does not help: macOS locks are advice, and other programs do not ask. Reads instead of a mapping
/// would be safe, but the search asks millions of times, and each question is some twenty reads. So the file is cloned:
/// that takes no time and no room, and the clone's name goes away before it is used, so only this object has it. Where a
/// disk has no clones, the bytes are copied into such a nameless file.
final class PointerMapMapping: @unchecked Sendable {
    let bytes: UnsafeRawBufferPointer
    /// Whose bytes these are, when they are not its own.
    private let owner: PointerMapMapping?

    init(sharing owner: PointerMapMapping) { (bytes, self.owner) = (owner.bytes, owner) }

    init(_ file: URL, calls: PointerMapCalls) throws(PointerMapFault) {
        // Not waiting at a pipe that has this name.
        let original = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard original >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw .missing
            case ELOOP: throw .notAMap
            default: throw .cannotRead
            }
        }
        defer { close(original) }
        guard try Self.length(of: original) > 0 else { throw .notAMap }

        let clone = Self.clone(original, beside: file, calls: calls)
        defer { if let clone { close(clone) } }
        // The copy keeps its file open until it is mapped.
        let copy = clone == nil ? try Self.copy(original, beside: file, calls: calls) : nil
        guard let descriptor = clone ?? copy?.descriptor else { throw .cannotRead }
        let length = try Self.length(of: descriptor)
        guard length > 0 else { throw .notAMap }
        guard let start = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0), start != MAP_FAILED else {
            throw .cannotRead
        }
        (bytes, owner) = (UnsafeRawBufferPointer(start: start, count: length), nil)
    }

    deinit {
        if owner == nil { munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress), bytes.count) }
    }

    private static func length(of descriptor: Int32) throws(PointerMapFault) -> Int {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw .cannotRead }
        guard info.st_mode & S_IFMT == S_IFREG, let length = Int(exactly: info.st_size) else { throw .notAMap }
        return length
    }

    /// Nil: this disk has no clones, or the clone could not be made nameless.
    private static func clone(_ original: Int32, beside file: URL, calls: PointerMapCalls) -> Int32? {
        let path = PointerMapPassing.name(PointerMapPassing.opening, beside: file).path
        guard calls.clone(original, path) == 0 else { return nil }
        let opened = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if unlink(path) != 0 {
            // A file locked in the Finder has a locked clone.
            chflags(path, 0)
            guard unlink(path) == 0 else {
                if opened >= 0 { close(opened) }
                return nil
            }
        }
        return opened >= 0 ? opened : nil
    }

    private static func copy(_ original: Int32, beside file: URL,
                             calls: PointerMapCalls) throws(PointerMapFault) -> OldValueFile {
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { room.deallocate() }
        do throws(OldValueFault) {
            let copy = try OldValueFile(folder: file.deletingLastPathComponent(), calls: calls.file)
            var at: off_t = 0
            while true {
                let count = calls.file.read(original, room.baseAddress!, room.count, at)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw OldValueFault(step: .read, code: errno) }
                guard count > 0 else { return copy }
                try copy.write(UnsafeRawBufferPointer(rebasing: room[..<count]), at: at)
                at += off_t(count)
            }
        } catch {
            throw PointerMapFault(error) == .diskFull ? .diskFull : .cannotRead
        }
    }
}
