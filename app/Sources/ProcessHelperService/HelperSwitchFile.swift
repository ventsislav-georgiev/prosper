import Darwin
import Foundation
import ProcessHelperCore

/// #3200: writes the file `HelperSwitch` reads. "On" only after an administrator's yes (#3310). One at a time:
/// two would share the temporary name.
package enum HelperSwitchFile {
    /// 0, or the errno of what failed; then the old file, if there was one, is still whole. "Off" that cannot be written removes
    /// the file (#3322), which is 0 too.
    /// - Parameters:
    ///   - owner: who has to own the folder and the file; the helper runs as that user.
    ///   - put: for tests.
    package static func write(_ setting: HelperSwitch, folder: String = HelperSwitch.systemFolder, owner: uid_t = 0,
                              put: (Int32, UnsafeRawPointer, Int) -> Int = Darwin.write) -> Int32 {
        let isNew = mkdir(folder, 0o755) == 0
        guard isNew || errno == EEXIST else { return errno }
        let place = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard place >= 0 else { return errno }
        defer { close(place) }
        // The umask may have taken rights away from the one just made.
        guard !isNew || fchmod(place, 0o755) == 0 else { return errno }
        // One that is there and not safe is refused, never repaired: whoever made it may have left more than an owner and a
        // mode on it (an ACL).
        guard HelperSwitch.isSafe(place, S_IFDIR, owner) else { return EPERM }

        let failure = replace(place, setting, put)
        // #3322: a missing file is off, and a full disk seldom refuses to remove one. Never for "on". unlinkat removes a link, not
        // what it points to, and no folder.
        guard failure != 0, setting == .off else { return failure }
        return unlinkat(place, HelperSwitch.name, 0) == 0 || errno == ENOENT ? 0 : failure
    }

    private static func replace(_ place: Int32, _ setting: HelperSwitch, _ put: (Int32, UnsafeRawPointer, Int) -> Int) -> Int32 {
        let temporary = HelperSwitch.name + ".new"
        guard unlinkat(place, temporary, 0) == 0 || errno == ENOENT else { return errno }
        let file = openat(place, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return errno }
        let failure = fill(file, text(setting), put)
        close(file)
        guard failure == 0, renameat(place, temporary, place, HelperSwitch.name) == 0 else {
            let why = failure == 0 ? errno : failure
            unlinkat(place, temporary, 0)
            return why
        }
        return 0
    }

    private static func fill(_ file: Int32, _ text: [UInt8], _ put: (Int32, UnsafeRawPointer, Int) -> Int) -> Int32 {
        errno = 0
        guard put(file, text, text.count) == text.count else { return errno == 0 ? ENOSPC : errno }
        return fsync(file) == 0 ? 0 : errno
    }

    private static func text(_ setting: HelperSwitch) -> [UInt8] {
        let (user, reads): (uid_t, Bool) = switch setting {
        case .on(let user): (user, true)
        case .off: (0, false)
        }
        return Array(#"{"format":\#(HelperSwitch.format),"user":\#(user),"reads":\#(reads)}"#.utf8)
    }
}
