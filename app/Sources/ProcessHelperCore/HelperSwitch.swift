import Darwin
import Foundation

/// #3199: whether the reads are on, and for whom. The helper writes the file after an administrator said yes; this reads it.
/// It counts only when nobody but its owner (root) could have made or changed it. Anything else is off.
package enum HelperSwitch: Sendable, Equatable {
    case off
    case on(user: uid_t)

    package static let systemFolder = "/Library/Application Support/Prosper"
    package static let name = "process-helper.json"
    package static let format = 1

    private struct Stored: Decodable {
        let format: Int
        let user: uid_t
        let reads: Bool
    }

    /// O_NOFOLLOW_ANY: no link in any part of the folder's path. The file is opened from the opened folder, so both checks
    /// are of the same two things that are read. O_NONBLOCK: a pipe with that name cannot hang the start.
    package static func read(folder: String = systemFolder, owner: uid_t = 0) -> HelperSwitch {
        let place = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard place >= 0 else { return .off }
        defer { close(place) }
        guard isSafe(place, S_IFDIR, owner) else { return .off }
        let file = openat(place, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return .off }
        defer { close(file) }
        guard isSafe(file, S_IFREG, owner) else { return .off }
        var bytes = [UInt8](repeating: 0, count: 512)
        let size = Darwin.read(file, &bytes, bytes.count)
        guard size > 0, size < bytes.count else { return .off }
        return parse(Data(bytes[..<size]))
    }

    package static func isSafe(_ opened: Int32, _ kind: mode_t, _ owner: uid_t) -> Bool {
        var facts = stat()
        return fstat(opened, &facts) == 0 && facts.st_mode & S_IFMT == kind && facts.st_uid == owner
            && facts.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    /// User 0 is nobody at the screen: off.
    static func parse(_ data: Data) -> HelperSwitch {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.format == format, stored.user != 0,
              stored.reads else { return .off }
        return .on(user: stored.user)
    }
}
