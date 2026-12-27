import Darwin
import Foundation

/// #3125: the files of the pictures of one block. The folder is only this person's; each use of it checks that anew and then works
/// from the open folder, so nothing is written or deleted through a link. A file has a number for its name. Nothing is logged.
struct AppPictureFolder {
    typealias Write = @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    static let most = 5
    private let folder: URL, owner: uid_t, write: Write
    private var last = 0, kept: [Int] = []

    /// `owner` and `write` are other ones only in tests.
    init(_ folder: URL, owner: uid_t = geteuid(), write: @escaping Write = { Darwin.write($0, $1, $2) }) { (self.folder, self.owner, self.write) = (folder, owner, write) }

    /// Makes it when it is not there, and deletes what an earlier run left.
    mutating func prepare() throws(AppPictureFailure) {
        guard folder.path.hasPrefix("/"), mkdir(folder.path, 0o700) == 0 || errno == EEXIST else { throw .folder }
        guard wipe() else { throw .folder }
    }

    /// nil: it is a link or no folder, another person's, or others may look into it.
    private func open() -> Int32? {
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)   // URL.path has no slash at its end, which would follow a link
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else { close(fd); return nil }
        return fd
    }

    /// The whole file or none. Then only the last five stay.
    mutating func save(_ data: Data) throws(AppPictureFailure) -> URL {
        guard let fd = open() else { throw .folder }
        defer { close(fd) }
        last += 1
        let part = "picture-\(last).part", name = Self.name(last)
        let file = openat(fd, part, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw .notSaved }
        let isWhole = fchmod(file, 0o600) == 0 && put(data, into: file)
        guard close(file) == 0, isWhole, renameat(fd, part, fd, name) == 0 else {
            unlinkat(fd, part, 0)
            throw .notSaved
        }
        kept.append(last)
        while kept.count > Self.most, let old = kept.first, Self.delete(Self.name(old), in: fd) { kept.removeFirst() }   // one that stays is tried again next time
        return folder.appendingPathComponent(name, isDirectory: false)
    }

    private func put(_ data: Data, into file: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var rest = bytes[...]
            while !rest.isEmpty {
                guard let start = UnsafeRawBufferPointer(rebasing: rest).baseAddress else { return false }
                let count = write(file, start, rest.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0, count <= rest.count else { return false }
                rest = rest.dropFirst(count)
            }
            return true
        }
    }

    /// The one that was just saved is not wanted any more.
    mutating func dropLast() {
        guard let fd = open() else { return }   // nothing is deleted there; the next start refuses the folder too
        defer { close(fd) }
        if kept.last == last, Self.delete(Self.name(last), in: fd) { kept.removeLast() }
    }

    /// Deletes all pictures in it, also those of an earlier run, and nothing else. False: one is left, or nobody can tell.
    mutating func wipe() -> Bool {
        guard let fd = open() else { return false }
        defer { close(fd) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
        kept = []
        return names.filter { $0.wholeMatch(of: /picture-[0-9]+\.(png|part)/) != nil }.map { Self.delete($0, in: fd) }.allSatisfy { $0 }
    }

    private static func name(_ number: Int) -> String { "picture-\(number).png" }
    private static func delete(_ name: String, in fd: Int32) -> Bool { unlinkat(fd, name, 0) == 0 || errno == ENOENT }
}
