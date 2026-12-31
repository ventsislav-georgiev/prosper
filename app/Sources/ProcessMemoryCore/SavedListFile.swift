import Foundation

/// Why a saved list was not read or not written. No path and nothing of its text.
public enum SavedListFault: Error, Equatable, Sendable {
    case missing, cannotRead, notAFile
    /// Something else than a file has this name; it is left alone.
    case link, folder
    case cannotWrite, diskFull
    case content(KeptFileFault)
}

/// #3393: a saved list on the disk, where a person said. Makes no folder.
public enum SavedListFile {
    /// Of the file's name, without the point.
    public static let ending = "prosperlab"

    /// Asks for the size first, and never takes more than the limit, should the file grow.
    public static func read(_ url: URL, limits: KeptFileLimits = KeptFileLimits()) throws(SavedListFault) -> KeptFile {
        let bytes = try Self.bytes(url, most: limits.bytes)
        do { return try KeptFile(reading: bytes, limits: limits) } catch { throw .content(error) }
    }

    /// Of a file that may be a list of another program too: which one it is, its bytes say.
    public static func bytes(_ url: URL, most: Int = KeptFileLimits().bytes, follows: Bool = true) throws(SavedListFault) -> [UInt8] {
        // Not waiting at a pipe that has this name.
        let file = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (follows ? 0 : O_NOFOLLOW))
        guard file >= 0 else { throw errno == ENOENT || errno == ENOTDIR ? .missing : .cannotRead }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw .cannotRead }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        let tooLarge = SavedListFault.content(KeptFileFault(spot: .file, reason: .tooLarge(limit: most)))
        guard info.st_size <= most else { throw tooLarge }
        var bytes: [UInt8] = [], piece = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = piece.withUnsafeMutableBytes { Foundation.read(file, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .cannotRead }
            if count == 0 { break }
            guard bytes.count + count <= most else { throw tooLarge }
            bytes += piece.prefix(count)
        }
        return bytes
    }

    /// The old file, if there is one, stays whole until the new one is on the disk. The new one takes over its tags and
    /// its rights; without an old one it is for this person only.
    public static func write(_ list: KeptFile, to url: URL, limits: KeptFileLimits = KeptFileLimits()) throws(SavedListFault) {
        try write(list, to: url, limits: limits, calls: PointerMapCalls())
    }

    static func write(_ list: KeptFile, to url: URL, limits: KeptFileLimits, calls: PointerMapCalls) throws(SavedListFault) {
        let bytes: [UInt8]
        do { bytes = try list.written(limits: limits) } catch { throw .content(error) }
        var info = stat()
        if lstat(url.path, &info) == 0 {
            // A link that comes after this is replaced, never followed: `rename` does so.
            guard info.st_mode & S_IFMT != S_IFLNK else { throw .link }
            guard info.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        }
        do throws(PointerMapFault) {
            let new = try PointerMapPassingFile(beside: url, calls: calls, isPersons: true)
            try new.write(bytes, at: 0)
            new.takeOver(from: url)
            try new.sync()
            try new.name(url)
        } catch {
            switch error {
            case .diskFull: throw .diskFull
            case .folder: throw .folder
            default: throw .cannotWrite
            }
        }
    }
}

// MARK: - The copy that Prosper keeps itself

/// #3444: a list that nobody has saved yet, in a folder of Prosper's own. Values are never in it, whatever the caller took along.
public extension SavedListFile {
    /// Always for this person alone and left out of backups. A link that has its name is replaced and never followed.
    static func keep(_ list: KeptFile, as url: URL) throws(SavedListFault) {
        var list = list
        list.values = [:]
        let bytes: [UInt8]
        do { bytes = try list.written() } catch { throw .content(error) }
        do throws(PointerMapFault) {
            try PointerMapPassing.prepare(url.deletingLastPathComponent())
            let new = try PointerMapPassingFile(beside: url, calls: PointerMapCalls())
            try new.write(bytes, at: 0)
            try new.sync()
            try new.name(url)
        } catch {
            switch error {
            case .diskFull: throw .diskFull
            case .folder: throw .folder
            default: throw .cannotWrite
            }
        }
    }

    /// Whether there is one. A link in its place is none.
    static func kept(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid()
    }

    static func readKept(_ url: URL) throws(SavedListFault) -> KeptFile {
        let bytes = try Self.bytes(url, follows: false)
        do { return try KeptFile(reading: bytes) } catch { throw .content(error) }
    }
}

public extension KeptFile {
    /// #3454: where the names should be stands something that is no list of names, as of a newer version. It goes back as it was.
    var hasOtherNames: Bool { frame.extra.fields["names"] != nil }

    /// Own names as a window has them now, in place of those of the list's own file.
    /// - Parameter keepsOther: what `hasOtherNames` says stays as long as there are no names to stand in its place.
    mutating func take(_ names: OwnNamesPart, keepsOther: Bool = false) {
        frame.names = names
        if !keepsOther || !names.isEmpty { frame.extra.fields["names"] = nil }
    }
}

public extension KeptWords {
    static func file(_ fault: SavedListFault, locale: Locale) -> String {
        switch fault {
        case .missing: "The file is no longer there."
        case .cannotRead: "The file cannot be read."
        case .notAFile: "Something else than a file has this name."
        case .link: "This name is a link to another file. Choose another name."
        case .folder: "No file can be made in this folder."
        case .cannotWrite: "The list could not be saved."
        case .diskFull: "There is not enough free space to save the list."
        case .content(let fault): file(fault, locale: locale)
        }
    }
}
