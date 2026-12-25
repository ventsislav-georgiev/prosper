import Darwin
import Foundation
import ProsperEngineKernel

/// #2910 (plan C7): what the cleanup took away, in a file of its own: one JSON line per step, only ever added to. Its
/// length has no limit; a person approved each entry.
struct CleanupRecord: Sendable {
    /// nil: a test process, where there is none.
    let file: URL?
    /// Puts what was written on the disk itself. F_FULLFSYNC, not fsync: on macOS fsync leaves it in the drive's own
    /// memory, and after a power cut a folder could be gone with no line about it.
    var sync: @Sendable (Int32) -> Bool = { fcntl($0, F_FULLFSYNC) == 0 }

    static var standard: CleanupRecord {
        CleanupRecord(file: NSClassFromString("XCTestCase") == nil
            ? EngineHost.current.storageRoot.appendingPathComponent("cleanup.jsonl") : nil)
    }

    enum Step: String, Codable, Sendable { case start, end }

    struct Line: Codable, Equatable, Sendable {
        let step: Step
        /// The same in the start and the end of one removal.
        let id: String
        let time: Date
        // Of a start:
        var path: String?
        /// "work copy", or the name of the build folder.
        var kind: String?
        var repository: String?
        var bytes: Int64?
        var branch: String?
        var commit: String?
        /// What the person was shown.
        var reasons: [String]?
        /// The shell line that makes a work copy again.
        var back: String?
        /// Why there is no such line.
        var noBack: String?
        // Of an end:
        var result: String?
        var note: String?
        /// Where it is in the Trash.
        var trash: String?
        /// Of a build folder that went to the Trash (#2977). nil: there was some doubt, or an older Prosper wrote the line.
        var around: Dates?
    }

    /// The date of the folder that held the item, right before and right after our own move: [seconds, nanoseconds].
    struct Dates: Codable, Equatable, Sendable {
        /// That folder's inode.
        let file: UInt64
        let before: [Int], after: [Int]
    }

    /// One removal as it is read back.
    struct Entry: Equatable, Sendable {
        let start: Line
        var end: Line?
        /// A start without an end: Prosper went away during it, or it is still going on.
        var finished: Bool { end != nil }
    }

    struct Read: Equatable, Sendable {
        /// Newest first.
        var entries: [Entry] = []
        /// Lines that make no sense here. They stay in the file.
        var passedOver = 0
        /// The file is there and could not be read.
        var failed: String?
    }

    // MARK: Writing

    /// nil: the line is on the disk. Else why not; a part of it may be there, and the next line starts on its own.
    func add(_ line: Line) -> String? {
        guard let file else { return "a test process has no log" }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(line) else { return "the line could not be made" }
        data.append(10)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(file.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return "the log could not be opened: " + String(cString: strerror(errno)) }
        defer { close(fd) }
        guard let st = Self.ours(fd) else { return "the log is not a file of this user" }
        if st.st_mode & 0o777 != 0o600, fchmod(fd, 0o600) != 0 { return "the log could not be made private" }
        // A line cut short by a power cut must not take the next one with it.
        var last: UInt8 = 10
        if st.st_size > 0, pread(fd, &last, 1, st.st_size - 1) != 1 { return "the log could not be read" }
        if last != 10 { data.insert(10, at: 0) }
        let wrote = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard wrote == data.count else { return "the log could not be written" }
        return sync(fd) ? nil : "the log could not be put on the disk"
    }

    /// A regular file that belongs to the person.
    private static func ours(_ fd: Int32) -> stat? {
        var st = stat()
        return fstat(fd, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_uid == geteuid() ? st : nil
    }

    // MARK: Reading

    func read() -> Read {
        guard let file else { return Read() }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? Read() : Read(failed: String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard Self.ours(fd) != nil else { return Read(failed: "it is not a file of this user") }
        do { return Self.parse(try handle.readToEnd() ?? Data()) } catch { return Read(failed: "it could not be read") }
    }

    /// A line that is broken or foreign, a second start, an end with no start or a second one: passed over and counted.
    static func parse(_ data: Data) -> Read {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var read = Read(), at: [String: Int] = [:]
        for raw in data.split(separator: 10) {
            guard let line = try? decoder.decode(Line.self, from: raw) else { read.passedOver += 1; continue }
            switch line.step {
            case .start where at[line.id] == nil && line.path != nil:
                at[line.id] = read.entries.count
                read.entries.append(Entry(start: line))
            case .end:
                if let i = at[line.id], read.entries[i].end == nil { read.entries[i].end = line } else { read.passedOver += 1 }
            case .start: read.passedOver += 1
            }
        }
        read.entries.reverse()
        return read
    }

    // MARK: The way back

    /// The shell line that makes a work copy again. nil: a name in it cannot be written safely in one line.
    static func wayBack(repository: String, path: String, branch: String?, commit: String?) -> String? {
        guard repository.hasPrefix("/"), path.hasPrefix("/"), let git = quoted(repository), let place = quoted(path) else { return nil }
        let add = "git -C \(git) worktree add "
        if let branch {
            // git reads "-" and "-x" as something else, and by its full name it would leave the branch.
            guard !branch.isEmpty, !branch.hasPrefix("-"), !branch.hasPrefix("refs/"), let name = quoted(branch) else { return nil }
            return add + "-- \(place) \(name)"
        }
        guard let id = commit.flatMap(CleanupCommit.init), !id.isZero else { return nil }
        return add + "--detach -- \(place) \(id.hex)"
    }

    /// Between single quotes no sign has a meaning for the shell; a quote itself is put outside of them. nil: a line end
    /// or another sign that is not seen, or one that stands for a byte that could not be read.
    static func quoted(_ name: String) -> String? {
        for s in name.unicodeScalars {
            switch s.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned, .privateUse: return nil
            default: if s == "\u{FFFD}" { return nil }
            }
        }
        return "'" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// #2977: the folders that a build folder of ours went out of, with their dates before and after. `CleanupRecord.Read.ours`
/// makes it. Whatever does not fit exactly means only that the folder counts with the date it has.
struct CleanupOurs: Equatable, Sendable {
    struct Time: Comparable, Sendable {
        let s: Int, ns: Int

        init(_ t: timespec) { s = t.tv_sec; ns = t.tv_nsec }
        /// nil: that is no date. The numbers come from a file.
        init?(_ t: [Int]) {
            guard t.count == 2, let s = t.first, let ns = t.last, (0..<1_000_000_000).contains(ns) else { return nil }
            self.s = s
            self.ns = ns
        }
        static func < (a: Time, b: Time) -> Bool { (a.s, a.ns) < (b.s, b.ns) }
        /// Not exact, for the comparison with a clock.
        var date: Date { Date(timeIntervalSince1970: Double(s) + Double(ns) / 1e9) }
    }

    struct Pair: Equatable, Sendable {
        let path: [UInt8]
        /// Always the older one, so whoever goes from pair to pair comes to an end.
        let before: Time, after: Time
    }

    /// By the inode of the folder.
    fileprivate(set) var pairs: [UInt64: [Pair]] = [:]

    /// The seconds of the date a folder counts with. `st`: as lstat has it. It is the one before our own move only while
    /// nothing at all happened to the folder since: a date that was put back leaves another ctime.
    func date(_ path: UnsafePointer<CChar>, _ st: stat) -> Int {
        var t = Time(st.st_mtimespec)
        guard let all = pairs[st.st_ino], t == Time(st.st_ctimespec) else { return t.s }
        let bytes = UnsafeRawBufferPointer(start: path, count: strlen(path))
        let here = all.filter { $0.path.elementsEqual(bytes) }
        // A second build folder went after the first: its "before" is the "after" of the first.
        while let older = here.filter({ $0.after == t }).map(\.before).max() { t = older }
        return t.s
    }
}

extension CleanupRecord.Read {
    /// The pairs of dates that can be believed. `now`: a date ahead of it is none of ours.
    func ours(now: Date) -> CleanupOurs {
        var ours = CleanupOurs()
        for e in entries {
            guard let end = e.end, end.result == "trashed", let around = end.around,
                  CleanupBuild(rawValue: e.start.kind ?? "") != nil,
                  let path = e.start.path, path.hasPrefix("/"), let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")),
                  let before = CleanupOurs.Time(around.before), let after = CleanupOurs.Time(around.after), before < after,
                  after.date <= now else { continue }
            // The log has whole seconds.
            guard after.date >= e.start.time.addingTimeInterval(-1), after.date <= end.time.addingTimeInterval(1) else { continue }
            ours.pairs[around.file, default: []].append(.init(path: Array(path.utf8[..<slash]), before: before, after: after))
        }
        return ours
    }
}
