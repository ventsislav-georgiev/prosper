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
        // Not waiting at a pipe that has this name.
        let file = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw errno == ENOENT || errno == ENOTDIR ? .missing : .cannotRead }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw .cannotRead }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        let tooLarge = SavedListFault.content(KeptFileFault(spot: .file, reason: .tooLarge(limit: limits.bytes)))
        guard info.st_size <= limits.bytes else { throw tooLarge }
        var bytes: [UInt8] = [], piece = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = piece.withUnsafeMutableBytes { Foundation.read(file, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .cannotRead }
            if count == 0 { break }
            guard bytes.count + count <= limits.bytes else { throw tooLarge }
            bytes += piece.prefix(count)
        }
        do { return try KeptFile(reading: bytes, limits: limits) } catch { throw .content(error) }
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
