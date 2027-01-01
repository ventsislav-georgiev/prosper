import Foundation

// #3546: where the scripts of the person lie: one plain text file each, in one folder of the lab, for this person alone.

/// Why a file was not read, saved, renamed or deleted; nothing was changed then.
enum ProcessLabScriptsFault: Error, Equatable {
    case tooLong, notText, isLink, isThere
    /// It is not the file any more that was read or saved here.
    case other(isGone: Bool)
    /// In macOS's words.
    case disk(String)

    var words: String {
        switch self {
        case .tooLong: "It is longer than 1 MB, and a script can be at most 1 MB long."
        case .notText: "The file is not a plain text (UTF-8)."
        case .isLink: "The folder of the scripts is a link or no folder, so nothing is read from it or saved into it."
        case .isThere: "There is a script with this name already."
        case .other(let isGone): isGone ? "Its file is gone." : "Its file was changed outside of this window."
        case .disk(let why): "macOS says: \(why)."
        }
    }
}

extension ProcessLabSavedStamp {
    init(_ info: stat) { (node, size, seconds, nanoseconds) = (info.st_ino, info.st_size, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec) }
}

/// Every act opens the folder itself, follows no link there, and names its files from it: what is put in the folder's place
/// meanwhile is not written to.
struct ProcessLabScriptsFolder: Sendable {
    typealias Put = @Sendable (_ file: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int
    static let ending = ".lua", longestName = 200

    let url: URL
    /// A seam: a disk that is full in the middle.
    var put: Put = { Darwin.write($0, $1, $2) }
    /// A seam: a volume that tells "a" and "A" apart.
    var move: @Sendable (_ folder: Int32, _ file: String, _ new: String, _ flags: UInt32) -> Int32 = { renameatx_np($0, $1, $0, $2, $3) }

    /// `Prosper/Process Lab/Scripts` in the person's Application Support.
    static func live() -> ProcessLabScriptsFolder? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map { ProcessLabScriptsFolder(url: $0.appendingPathComponent("Prosper/Process Lab/Scripts", isDirectory: true)) }
    }

    // MARK: names

    /// `text` as a file can be called, without the ending: one part of a path, seen in the Finder, and never empty.
    static func name(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(4_096) {
            switch scalar.properties.generalCategory {
            case _ where scalar == "/" || scalar == ":" || scalar == "\\": scalars.append("-")
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: scalars.append(" ")
            case .surrogate, .unassigned, .privateUse: continue
            // Those that join an emoji stay; those that turn the direction or are not seen go.
            case .format where scalar != "\u{200D}": continue
            default: scalars.append(scalar)
            }
        }
        let clean = String(scalars).precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
        let name = cut(String(clean.drop { $0 == "." || $0 == " " }), longestName)
        return name.isEmpty ? "Script" : name
    }

    /// At most so many bytes, and no half sign.
    private static func cut(_ text: String, _ most: Int) -> String {
        var out = "", bytes = 0
        for sign in text {
            bytes += String(sign).utf8.count
            guard bytes <= most else { break }
            out.append(sign)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// The disk of a Mac takes two names that differ only in case, or in how an accent is written, for one.
    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    /// `name`, or with the first number behind it that makes it differ from all of `others`.
    static func free(_ name: String, among others: [String]) -> String {
        let base = Self.name(name), taken = Set(others.map(key))
        guard taken.contains(key(base)) else { return base }
        var number = 2
        while true {
            let next = cut(base, longestName - 12) + " \(number)"
            if !taken.contains(key(next)) { return next }
            number += 1
        }
    }

    // MARK: acts

    /// The names of the scripts, in order. A folder that is not there yet has none, and is not made.
    func names() throws(ProcessLabScriptsFault) -> [String] {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return [] }
        let folder = try open()
        defer { close(folder) }
        let all: [String]
        do { all = try FileManager.default.contentsOfDirectory(atPath: url.path) } catch { throw .disk(error.localizedDescription) }
        return all.filter { file in
            var info = stat()
            return file.hasSuffix(Self.ending) && !file.hasPrefix(".") && file != Self.ending
                && fstatat(folder, file, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
        }
        .map { String($0.dropLast(Self.ending.count)) }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// nil: nothing is there.
    func stamp(_ name: String) -> ProcessLabSavedStamp? {
        guard let folder = try? open() else { return nil }
        defer { close(folder) }
        return Self.stamp(folder, name + Self.ending)
    }

    func read(_ name: String) throws(ProcessLabScriptsFault) -> (text: String, stamp: ProcessLabSavedStamp) {
        let folder = try open()
        defer { close(folder) }
        let file = openat(folder, name + Self.ending, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? .other(isGone: true) : .disk(Self.reason()) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw .disk(Self.reason()) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .disk(Self.reason(EINVAL)) }
        let most = ProcessLabScriptLimits().text
        guard info.st_size <= most else { throw .tooLong }
        var bytes = [UInt8](repeating: 0, count: most + 1), count = 0
        while count < bytes.count {
            let free = bytes.count - count
            let n = bytes.withUnsafeMutableBytes { all in all.baseAddress.map { Darwin.read(file, $0 + count, free) } ?? 0 }
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { throw .disk(Self.reason()) }
            if n == 0 { break }
            count += n
        }
        guard count <= most else { throw .tooLong }     // it grew meanwhile
        let text = String(decoding: bytes.prefix(count), as: UTF8.self)
        guard text.utf8.elementsEqual(bytes.prefix(count)) else { throw .notText }
        return (text, ProcessLabSavedStamp(info))
    }

    /// Whole or not at all: a file beside it, for the person alone, then put in its place. `old`: as it was read or saved last;
    /// nil: it is new, and nothing of that name may be there.
    func write(_ text: String, _ name: String, over old: ProcessLabSavedStamp?) throws(ProcessLabScriptsFault) -> ProcessLabSavedStamp {
        let bytes = Array(text.utf8)
        guard bytes.count <= ProcessLabScriptLimits().text else { throw .tooLong }
        let folder = try open(), target = name + Self.ending, fresh = ".\(UUID().uuidString).prosper"
        defer { close(folder) }
        try Self.check(folder, target, old)
        let file = openat(folder, fresh, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw .disk(Self.reason()) }
        var why: String?, info = stat()
        bytes.withUnsafeBytes { all in
            guard let start = all.baseAddress else { return }
            var done = 0
            while done < all.count {
                let n = put(file, start + done, all.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { why = Self.reason(n < 0 ? errno : EIO); return }
                done += n
            }
        }
        // Not every kind of volume knows fsync.
        if why == nil, fsync(file) != 0, errno != ENOTSUP, errno != EINVAL { why = Self.reason() }
        if why == nil, fstat(file, &info) != 0 { why = Self.reason() }
        if close(file) != 0, why == nil { why = Self.reason() }
        if let why {
            unlinkat(folder, fresh, 0)
            throw .disk(why)
        }
        guard renameatx_np(folder, fresh, folder, target, old == nil ? UInt32(RENAME_EXCL) : 0) == 0 else {
            let code = errno
            unlinkat(folder, fresh, 0)
            throw code == EEXIST ? .isThere : .disk(Self.reason(code))
        }
        return ProcessLabSavedStamp(info)
    }

    func rename(_ name: String, to new: String) throws(ProcessLabScriptsFault) {
        let folder = try open()
        defer { close(folder) }
        // Also when only the case differs: most volumes take that for the same file and rename it, the others may have both.
        guard move(folder, name + Self.ending, new + Self.ending, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? .isThere : errno == ENOENT ? .other(isGone: true) : .disk(Self.reason())
        }
    }

    /// Only the file that was read or saved here.
    func remove(_ name: String, _ old: ProcessLabSavedStamp) throws(ProcessLabScriptsFault) {
        let folder = try open()
        defer { close(folder) }
        try Self.check(folder, name + Self.ending, old)
        guard unlinkat(folder, name + Self.ending, 0) == 0 else { throw .disk(Self.reason()) }
    }

    // MARK: the folder

    private func open() throws(ProcessLabScriptsFault) -> Int32 {
        do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) } catch { throw .disk(error.localizedDescription) }
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw .disk(Self.reason()) }
        let folder = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw errno == ELOOP || errno == ENOTDIR ? .isLink : .disk(Self.reason()) }
        var info = stat(), why: String?
        if fstat(folder, &info) != 0 || info.st_mode & 0o077 != 0 && fchmod(folder, 0o700) != 0 { why = Self.reason() }
        if let why {
            close(folder)
            throw .disk(why)
        }
        return folder
    }

    private static func check(_ folder: Int32, _ file: String, _ old: ProcessLabSavedStamp?) throws(ProcessLabScriptsFault) {
        let now = stamp(folder, file)
        if let old {
            guard let now else { throw .other(isGone: true) }
            if now != old { throw .other(isGone: false) }
        } else if now != nil { throw .isThere }
    }

    private static func stamp(_ folder: Int32, _ file: String) -> ProcessLabSavedStamp? {
        var info = stat()
        return fstatat(folder, file, &info, AT_SYMLINK_NOFOLLOW) == 0 ? ProcessLabSavedStamp(info) : nil
    }

    private static func reason(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }
}
