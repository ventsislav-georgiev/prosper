// #3236: who signed the program of a service. The file is checked, as in the window of one program: a service has a program
// also while nothing of it runs, and only the file can say that a signature is missing or broken.

import Darwin
import Foundation
import os

public enum LaunchSigner: Sendable, Equatable {
    /// Its program is not there.
    case missing
    case signed(ProcessSignature)

    /// For the red rows. What could not be read is not bad.
    public var isBad: Bool {
        switch self {
        case .missing, .signed(.notSigned), .signed(.notValid): true
        case .signed: false
        }
    }
}

extension LaunchJob {
    /// The file whose signature counts: a job can name its program without the whole path, and then launchd may know it.
    public var signedPath: String? {
        [plist?.program, loaded?.program].lazy.compactMap { $0 }.first { $0.hasPrefix("/") }
    }
}

/// The signatures that were read, for as long as the files stay as they were. One for the app: a tab that is opened again has
/// them at once. A check reads the whole program from the disk: never ask on the main thread.
public final class LaunchSignerStore: Sendable {
    public static let live = LaunchSignerStore()
    public static let most = 1_024
    /// Bytes of a program: a check reads all of them.
    static let largest: off_t = 500_000_000
    static let guarded = "macOS guards this file's folder"

    private struct Key: Hashable, Sendable {
        let path: String, disk: dev_t, object: ino_t, size: off_t, modified: [Int], changed: [Int]
        /// #3381: the same of the property list of its bundle: the signature of a bundle's main program covers that too.
        let list: [Int]
        init(_ path: String, _ about: stat) {
            (self.path, disk, object, size) = (path, about.st_dev, about.st_ino, about.st_size)
            modified = [about.st_mtimespec.tv_sec, about.st_mtimespec.tv_nsec]
            changed = [about.st_ctimespec.tv_sec, about.st_ctimespec.tv_nsec]
            list = Self.list(beside: path)
        }

        /// Empty: no bundle, no list, or a link that leads out of the bundle. `program` is without links.
        private static func list(beside program: String) -> [Int] {
            var about = stat()
            guard let folder = ProcessBundle.folder(around: program),
                  let list = ProcessBundle.lists(in: folder).lazy.compactMap(ProcessBundle.real).first, list.hasPrefix(folder + "/"),
                  stat(list, &about) == 0 else { return [] }
            return [Int(clamping: about.st_size), about.st_mtimespec.tv_sec, about.st_mtimespec.tv_nsec, about.st_ctimespec.tv_sec, about.st_ctimespec.tv_nsec]
        }
    }
    private let known = OSAllocatedUnfairLock<[Key: ProcessSignature]>(initialState: [:])
    private let most: Int, read: @Sendable (_ path: String) -> ProcessSignature

    init(most: Int = LaunchSignerStore.most, read: @escaping @Sendable (String) -> ProcessSignature = ProcessSignature.read) {
        (self.most, self.read) = (most, read)
    }
    var count: Int { known.withLock { $0.count } }

    public func signer(_ path: String) -> LaunchSigner {
        // Not where macOS would ask the person first, neither by the path nor by where its links lead. #3442: a notice reads this
        // without a press, and another program wrote the path.
        guard !FileSignatureReader.isGuarded(path) else { return .signed(.notRead(Self.guarded)) }
        guard let found = realpath(path, nil) else { return Self.failed(errno) }
        let real = String(cString: found)
        free(found)
        guard !FileSignatureReader.isGuarded(real) else { return .signed(.notRead(Self.guarded)) }
        var about = stat()
        guard stat(real, &about) == 0 else { return Self.failed(errno) }
        guard about.st_mode & S_IFMT == S_IFREG else { return .signed(.notRead("it is not a file")) }
        guard about.st_size <= Self.largest else { return .signed(.notRead("it is too large")) }
        let key = Key(real, about)
        if let old = known.withLock({ $0[key] }) { return .signed(old) }
        let new = read(real)
        // It may go better the next time.
        if case .notRead = new { return .signed(new) }
        known.withLock { all in
            if all.count >= most { all = [:] }
            all[key] = new
        }
        return .signed(new)
    }

    private static func failed(_ error: Int32) -> LaunchSigner {
        error == ENOENT ? .missing : .signed(.notRead(String(cString: strerror(error))))
    }
}
