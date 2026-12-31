// #3436: whose signature is on a file that somebody names by its path. Nobody has mapped or started that file, so where the
// path leads is found out first, one folder after another, and nothing is looked at in a place where macOS asks the person.

import Darwin
import Foundation

public enum FileSignatureFault: Sendable, Equatable {
    case notAbsolute, missing, refused, tooManyLinks, notAFile, onANetwork
    /// macOS could ask the person, or the folder holds what is private.
    case guarded
}

public enum FileSignature: Sendable, Equatable {
    /// `path`: where the links led.
    case given(path: String, ProcessSignatureDetails)
    case not(FileSignatureFault)
}

/// It waits for the disk and reads the whole file: never called on the main thread. As it stands it reads nothing.
public struct FileSignatureReader: Sendable {
    enum Place: Equatable { case missing, refused, folder, link(String), file(disk: UInt32), other }

    /// One place itself, not what a link there leads to.
    var look: @Sendable (_ path: String) -> Place = { _ in .missing }
    var remoteDisks: @Sendable () -> Set<UInt32> = { [] }
    /// A regular file that can be opened for reading, with no link on the way.
    var canRead: @Sendable (_ path: String) -> Bool = { _ in false }
    var details: @Sendable (_ path: String) -> ProcessSignatureDetails = { _ in ProcessSignatureDetails(.notRead("")) }
    static let mostLinks = 32
    public init() {}

    public static let live: FileSignatureReader = {
        var reader = FileSignatureReader()
        reader.look = livePlace
        reader.remoteDisks = ProcessLibraryFiles.liveRemoteDisks
        reader.canRead = { path in
            let number = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard number >= 0 else { return false }
            defer { close(number) }
            var now = stat()
            return fstat(number, &now) == 0 && now.st_mode & S_IFMT == S_IFREG
        }
        reader.details = { ProcessSignature.details($0, asksNotarised: true) }
        return reader
    }()

    public func read(_ path: String) -> FileSignature {
        let real: String, disk: UInt32
        switch follow(path) {
        case .failure(let fault): return .not(fault.why)
        case .success(let found):
            guard case .file(let on) = found.place else { return .not(.notAFile) }
            (real, disk) = (found.path, on)
        }
        if remoteDisks().contains(disk) { return .not(.onANetwork) }
        // For the main program of a bundle macOS reads these too, and would follow a link that one of them is.
        if let folder = ProcessBundle.folder(around: real) {
            let sealed = ["Contents/_CodeSignature/CodeResources", "Contents/_CodeSignature/CodeDirectory", "Contents/CodeResources", "_CodeSignature/CodeResources"]
            for one in ProcessBundle.lists(in: folder) + sealed.map({ folder + "/" + $0 }) {
                if case .failure(let fault) = follow(one), fault.why == .guarded { return .not(.guarded) }
            }
        }
        guard canRead(real) else { return .not(.refused) }
        return .given(path: real, details(real))
    }

    struct Failure: Error { let why: FileSignatureFault }

    /// Each folder of the path is checked before it is looked at, also those that a link leads to.
    func follow(_ path: String) -> Result<(path: String, place: Place), Failure> {
        func not(_ why: FileSignatureFault) -> Result<(path: String, place: Place), Failure> { .failure(Failure(why: why)) }
        guard path.hasPrefix("/"), path.utf8.count < Int(MAXPATHLEN), !path.utf8.contains(0) else { return not(.notAbsolute) }
        guard !Self.isGuarded(path) else { return not(.guarded) }
        var left = Array(path.split(separator: "/").map(String.init).reversed()), done: [String] = [], links = 0, last = Place.folder
        while let part = left.popLast() {
            if part == "." { continue }
            if part == ".." {
                _ = done.popLast()
                last = .folder
                continue
            }
            guard last == .folder else { return not(.missing) }     // below a file there is nothing
            let here = "/" + (done + [part]).joined(separator: "/")
            guard here.utf8.count < Int(MAXPATHLEN) else { return not(.tooManyLinks) }
            guard !Self.isGuarded(here) else { return not(.guarded) }
            last = look(here)
            switch last {
            case .missing: return not(.missing)
            case .refused: return not(.refused)
            case .link(let target):
                links += 1
                guard links <= Self.mostLinks, !target.isEmpty else { return not(.tooManyLinks) }
                if target.hasPrefix("/") { done = [] }
                left += target.split(separator: "/").map(String.init).reversed()
                last = .folder
            case .folder, .file, .other: done.append(part)
            }
        }
        return .success(("/" + done.joined(separator: "/"), last))
    }

    /// More than `ProcessBundle.isGuarded`: somebody else chose this path, so it can be written in any case ("/users/…/documents"
    /// is the same folder), and of a home's Library only the places where programs are.
    package static func isGuarded(_ path: String) -> Bool {
        if ProcessBundle.isGuarded(path) { return true }
        var parts = path.split(separator: "/").map { asTheDisk(String($0)) }
        if parts.starts(with: ["system", "volumes", "data"]) { parts.removeFirst(3) }
        guard let first = parts.first else { return false }
        // "/dev/fd/3" is a file that Prosper itself has open.
        if first.hasPrefix(".") || ["volumes", "network", "net", "home", "dev"].contains(first) { return true }
        guard first == "users", parts.count > 2 else { return false }
        if ["desktop", "documents", "downloads", "pictures", "movies", "music", ".trash"].contains(parts[2]) { return true }
        guard parts[2] == "library", parts.count > 3 else { return false }
        guard ["application support", "developer", "python", "pnpm", "android"].contains(parts[3]) else { return true }
        guard parts[3] == "application support", parts.count > 4 else { return false }
        return parts[4].hasPrefix("com.apple.")
            || ["addressbook", "callhistorydb", "callhistorytransactions", "clouddocs", "fileprovider", "knowledge", "mobilesync"].contains(parts[4])
    }

    /// Names that are one to the disk are one here: "\u{17F}" is an "s", and a letter in any case. Rather too many than too few.
    private static func asTheDisk(_ name: String) -> String {
        let seen = String(String.UnicodeScalarView(name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }))
        return seen.precomposedStringWithCompatibilityMapping.uppercased().lowercased().precomposedStringWithCompatibilityMapping
    }

    @Sendable private static func livePlace(_ path: String) -> Place {
        var now = stat()
        guard lstat(path, &now) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .refused }
        switch now.st_mode & S_IFMT {
        case S_IFDIR: return .folder
        case S_IFREG: return .file(disk: UInt32(bitPattern: now.st_dev))
        case S_IFLNK:
            var target = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            let count = readlink(path, &target, target.count)
            return count > 0 ? .link(String(decoding: target.prefix(count), as: UTF8.self)) : .refused
        default: return .other
        }
    }
}
