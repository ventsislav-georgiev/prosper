import CryptoKit
import Darwin
import Foundation

// #3655: what HelperJobs is given on a real Mac. Only reading: launchd's list, the property lists, and who owns what.

extension HelperJobKey {
    package init(label: String) {
        var numbers = [UInt64](repeating: 0, count: 4)
        for (place, byte) in SHA256.hash(data: Data(label.utf8)).enumerated() where place < 32 { numbers[place / 8] = numbers[place / 8] << 8 | UInt64(byte) }
        self.init(numbers[0], numbers[1], numbers[2], numbers[3])
    }
}

package enum HelperJobsLive {
    package static let folders = ["/Library/LaunchDaemons", "/System/Library/LaunchDaemons"]
    static let largest = 1 << 20, mostFiles = 5_000

    /// All jobs of the system domain. The domain is the constant that macOS exports: with a text of ours in its place macOS gives
    /// another list and no error. Deprecated, so looked up by name, as the app does it: a macOS without it says "not told".
    package static func loaded() -> [HelperJobLoaded]? {
        guard let library = dlopen("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement", RTLD_LAZY),
              let call = dlsym(library, "SMCopyAllJobDictionaries"), let domain = dlsym(library, "kSMDomainSystemLaunchd") else { return nil }
        typealias Copy = @convention(c) (CFString) -> Unmanaged<CFArray>?
        guard let found = unsafeBitCast(call, to: Copy.self)(domain.load(as: CFString.self))?.takeRetainedValue() else { return nil }
        return (found as NSArray).compactMap { ($0 as? [String: Any]).flatMap(job) }
    }

    static func job(_ all: [String: Any]) -> HelperJobLoaded? {
        guard let label = all["Label"] as? String, !label.isEmpty else { return nil }
        let pid = (all["PID"] as? NSNumber)?.int32Value
        var job = HelperJobLoaded(label: label, pid: pid.flatMap { $0 > 0 ? $0 : nil },
                                  program: all["Program"] as? String ?? (all["ProgramArguments"] as? [Any])?.first as? String, isOnDemand: all["OnDemand"] as? Bool)
        job.arguments = arguments(all)
        return job
    }

    private static func arguments(_ all: [String: Any]) -> [String] { (all["ProgramArguments"] as? [Any])?.compactMap { $0 as? String } ?? [] }

    /// Every property list in these folders. nil: one of them cannot be listed, or holds too many; then a second file of a label could
    /// stay unseen.
    package static func files(_ folders: [String] = folders) -> [HelperJobFile]? {
        var all: [HelperJobFile] = []
        for folder in folders {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder), names.count <= mostFiles else { return nil }
            all += names.filter { $0.hasSuffix(".plist") }.sorted().map { name in autoreleasepool { file(folder + "/" + name) } }
        }
        return all
    }

    /// A link is followed here, so that its job is found and can be refused for it. O_NONBLOCK: a pipe cannot hang this.
    static func file(_ path: String) -> HelperJobFile {
        let bare = HelperJobFile(path: path, label: ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        let opened = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { return bare }
        defer { close(opened) }
        var about = stat()
        guard fstat(opened, &about) == 0, about.st_mode & S_IFMT == S_IFREG, about.st_size <= off_t(largest),
              let data = try? FileHandle(fileDescriptor: opened, closeOnDealloc: false).read(upToCount: largest + 1), data.count <= largest,
              let all = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = all["Label"] as? String, !label.isEmpty else { return bare }
        var file = HelperJobFile(path: path, label: label, program: all["Program"] as? String ?? (all["ProgramArguments"] as? [Any])?.first as? String,
                                 digest: Data(SHA256.hash(data: data)))
        file.throttle = all["ThrottleInterval"] as? Int
        (file.arguments, file.isOff) = (arguments(all), all["Disabled"] as? Bool)
        if let keeps = all["KeepAlive"] as? Bool { file.keepAlive = keeps ? .always : .no } else if all["KeepAlive"] is [String: Any] { file.keepAlive = .sometimes }
        return file
    }

    package static func facts(_ path: String) -> HelperPathFacts? {
        var about = stat(), volume = statfs()
        guard lstat(path, &about) == 0 else { return errno == ENOENT || errno == ENOTDIR ? HelperPathFacts(.missing, owner: 0, mode: 0) : nil }
        let kind: HelperPathFacts.Kind = switch about.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .folder
        case S_IFLNK: .link
        default: .other
        }
        var facts = HelperPathFacts(kind, owner: about.st_uid, mode: about.st_mode & 0o7777)
        facts.mark.device = about.st_dev
        facts.mark.inode = about.st_ino
        facts.mark.size = about.st_size
        facts.mark.seconds = about.st_ctimespec.tv_sec
        facts.mark.nanoseconds = about.st_ctimespec.tv_nsec
        // A link is refused for being one; statfs would look at what it leads to.
        guard kind != .link else { return facts }
        guard statfs(path, &volume) == 0 else { return nil }
        facts.ignoresOwners = volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
        facts.hasGrants = hasGrants(path)
        return facts
    }

    /// macOS' own lists only take rights away ("everyone deny delete"). Any that gives one counts, whichever it is.
    private static func hasGrants(_ path: String) -> Bool {
        errno = 0
        guard let list = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return ![ENOENT, ENOTSUP, EOPNOTSUPP].contains(errno) }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var entry: acl_entry_t?, next = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(list, next, &entry) == 0, let one = entry {
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(one, &tag) == 0, tag == ACL_EXTENDED_DENY else { return true }
            next = ACL_NEXT_ENTRY.rawValue
        }
        return false
    }
}
