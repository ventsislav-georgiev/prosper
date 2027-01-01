import Foundation

/// The system calls a test replaces. Each answers as the system's own does.
struct PointerMapCalls: Sendable {
    var file = FileCalls()
    /// On the disk itself. Where a disk knows no F_FULLFSYNC, fsync has to do.
    var sync: @Sendable (Int32) -> Bool = { fcntl($0, F_FULLFSYNC) == 0 || fsync($0) == 0 }
    var rename: @Sendable (String, String) -> Int32 = { Foundation.rename($0, $1) }
    var clone: @Sendable (Int32, String) -> Int32 = { fclonefileat($0, AT_FDCWD, $1, 0) }
    var free: @Sendable (URL) -> UInt64 = { OldValueFile.freeSpace(of: $0) }
    /// Whose files are taken.
    var user: @Sendable () -> uid_t = { geteuid() }
    var close: @Sendable (Int32) -> Void = { _ = Foundation.close($0) }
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
///
/// #3613: the clone stays open for as long as it is mapped, to be handed on (`PointerHandedFile`). It is open for reading only, so
/// whoever gets it cannot cut it either. The copy is open for writing, so it is closed after the mapping and never handed on.
final class PointerMapMapping: @unchecked Sendable {
    let bytes: UnsafeRawBufferPointer
    /// Whose bytes these are, when they are not its own.
    private let owner: PointerMapMapping?
    /// The clone, closed once, by the mapping that made it. Nil: a copy.
    private let clone: Int32?
    private let calls: PointerMapCalls?

    /// For reading only, and good for as long as this object is there. Nil: there is none that may be handed on.
    var handed: Int32? { owner?.handed ?? clone }

    init(sharing owner: PointerMapMapping) { (bytes, self.owner, clone, calls) = (owner.bytes, owner, nil, nil) }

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
        // The copy keeps its file open until it is mapped.
        let copy = clone == nil ? try Self.copy(original, beside: file, calls: calls) : nil
        defer { withExtendedLifetime(copy) {} }
        guard let descriptor = clone ?? copy?.descriptor else { throw .cannotRead }
        do throws(PointerMapFault) { bytes = try Self.mapped(descriptor) } catch {
            if let clone { calls.close(clone) }
            throw error
        }
        (owner, self.clone, self.calls) = (nil, clone, calls)
    }

    /// #3613: an open file that somebody else gives, `size` bytes long as they say. `folder` is ours, on the same disk.
    ///
    /// Who owns `descriptor`: this call, from its first line on. It is closed in here exactly once, taken or refused, and the
    /// caller never closes it. Only a number under which nothing is open is left alone.
    init(taking descriptor: Int32, size: UInt64, limit: UInt64, in folder: URL, calls: PointerMapCalls) throws(PointerHandFault) {
        // Before anything else: a program started meanwhile must not get it.
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw .cannotRead }
        defer { calls.close(descriptor) }
        let length = try Self.look(at: descriptor, size: size, limit: limit, user: calls.user())
        do throws(PointerMapFault) { try PointerMapPassing.prepare(folder) } catch { throw .file(error) }
        // Without a clone it is refused: no copy, and the given file itself is never mapped.
        guard let clone = Self.clone(descriptor, beside: folder.appendingPathComponent("map"), calls: calls) else { throw .cannotClone }
        do throws(PointerMapFault) { bytes = try Self.mapped(clone, length) } catch {
            calls.close(clone)
            throw .file(error)
        }
        (owner, self.clone, self.calls) = (nil, clone, calls)
    }

    deinit {
        guard owner == nil else { return }
        munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress), bytes.count)
        if let clone { calls?.close(clone) }
    }

    /// What a file has to be before one byte of it is looked at. Gives its length.
    private static func look(at descriptor: Int32, size: UInt64, limit: UInt64, user: uid_t) throws(PointerHandFault) -> Int {
        var info = stat()
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fstat(descriptor, &info) == 0 else { throw .cannotRead }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        guard flags & O_ACCMODE == O_RDONLY else { throw .isWritable }
        guard info.st_uid == user else { throw .notOurs }
        guard info.st_nlink == 0 else { throw .hasName }
        guard let held = UInt64(exactly: info.st_size), let length = Int(exactly: held), held == size else { throw .otherSize }
        guard held <= limit else { throw .tooLarge }
        return length
    }

    /// `wanted`: only when it is just as long.
    private static func mapped(_ descriptor: Int32, _ wanted: Int? = nil) throws(PointerMapFault) -> UnsafeRawBufferPointer {
        let length = try length(of: descriptor)
        guard length > 0 else { throw .notAMap }
        guard wanted == nil || wanted == length else { throw .damaged }
        guard let start = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0), start != MAP_FAILED else {
            throw .cannotRead
        }
        return UnsafeRawBufferPointer(start: start, count: length)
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
