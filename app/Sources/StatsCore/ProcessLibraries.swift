// #3131: the files that a program has in its memory: its own, libraries, and files it has mapped. What the kernel's regions
// say of them comes first; what stands in the files is read after it, by path, and only where that can neither bring up a
// question of macOS nor wait for a network.

import Darwin
import Foundation

public struct ProcessLibrary: Sendable, Equatable, Identifiable {
    public var file: MemoryRegion.File
    /// Of its lowest region, and where in the file that one begins.
    public var base: UInt64, offset: UInt64
    /// Of all its regions.
    public var size: UInt64, regions = 1
    /// The program's own file.
    public var isProgram = false
    /// The program can run something in it.
    public var canRun = false
    /// The same path with another file behind it is another row.
    public var id: String { file.object != 0 ? "\(file.disk) \(file.object)" : "\(file.disk) \(file.path)" }

    public init(_ file: MemoryRegion.File, base: UInt64, size: UInt64, offset: UInt64 = 0, isProgram: Bool = false, canRun: Bool = false) {
        (self.file, self.base, self.size, self.offset, self.isProgram, self.canRun) = (file, base, size, offset, isProgram, canRun)
    }

    /// By file, in the order of their addresses.
    static func of(_ regions: [MemoryRegion], program: String?) -> [ProcessLibrary] {
        var all: [ProcessLibrary] = [], places: [String: Int] = [:]
        for region in regions {
            guard let file = region.file else { continue }
            let one = ProcessLibrary(file, base: region.address, size: region.size, offset: region.offset, canRun: region.canRun)
            guard let place = places[one.id] else {
                places[one.id] = all.count
                all.append(one)
                continue
            }
            let (sum, isOver) = all[place].size.addingReportingOverflow(region.size)
            all[place].size = isOver ? .max : sum
            all[place].regions += 1
            all[place].canRun = all[place].canRun || region.canRun
            if region.address < all[place].base { (all[place].base, all[place].offset) = (region.address, region.offset) }
        }
        if let program, let own = all.firstIndex(where: { $0.file.path == program }) { all[own].isProgram = true }
        return all
    }
}

public struct ProcessLibraryReading: Sendable, Equatable {
    public static let most = 4_096
    public var libraries: [ProcessLibrary]
    /// More than `libraries` when the program has more than `most`.
    public var total: Int
    public var isWhole: Bool
    public var time: Double, cost: Double
    public init(_ libraries: [ProcessLibrary] = [], total: Int? = nil, isWhole: Bool = true, time: Double = 0, cost: Double = 0) {
        (self.libraries, self.total, self.isWhole, self.time, self.cost) = (libraries, total ?? libraries.count, isWhole, time, cost)
    }
    init(_ map: MemoryMapReading, program: String?, most: Int = ProcessLibraryReading.most) {
        let all = ProcessLibrary.of(map.regions, program: program)
        self.init(Array(all.prefix(most)), total: all.count, isWhole: map.isWhole, time: map.time, cost: map.cost)
    }
}

// MARK: - What stands in the file

/// The heads of a Mach-O file: one for each architecture. Each number is read only where the bytes reach.
public struct MachOFile: Sendable, Equatable {
    public struct Slice: Sendable, Equatable {
        public var offset: UInt64, size: UInt64
        public var cpu: UInt32, subtype: UInt32
        /// MH_: 2 a program, 6 a library, 7 the dynamic linker, 8 a bundle.
        public var type: UInt32
        /// Of LC_ID_DYLIB: 16 bits, 8 and 8.
        public var version: UInt32?
        public init(offset: UInt64 = 0, size: UInt64 = .max, cpu: UInt32 = 0x0100_000C, subtype: UInt32 = 0, type: UInt32 = 6, version: UInt32? = nil) {
            (self.offset, self.size, self.cpu, self.subtype, self.type, self.version) = (offset, size, cpu, subtype, type, version)
        }
        public var architecture: String {
            switch cpu {
            case 0x0100_000C: subtype & 0xFF == 2 ? "arm64e" : "arm64"
            case 0x0200_000C: "arm64_32"
            case 0x0100_0007: subtype & 0xFF == 8 ? "x86_64h" : "x86_64"
            case 12: "arm"
            case 7: "i386"
            default: "CPU \(cpu)"
            }
        }
        public var versionText: String? {
            guard let version, version != 0 else { return nil }
            let last = version & 0xFF
            return "\(version >> 16).\(version >> 8 & 0xFF)" + (last == 0 ? "" : ".\(last)")
        }
    }
    public var slices: [Slice]
    /// #3645: a part is for a processor of a Mac. Archives of programs for the graphics chip have the same form and are no libraries.
    public var isForProcessor: Bool { slices.contains { [0x0100_000C, 0x0200_000C, 0x0100_0007, 12, 7].contains($0.cpu) } }
    public var isForGraphics: Bool { !slices.isEmpty && slices.allSatisfy { $0.cpu == 0x0100_0013 } }
    public init(_ slices: [Slice]) { self.slices = slices }

    /// The one that a region beginning here in the file belongs to.
    public func slice(at offset: UInt64) -> Slice? {
        slices.first { offset >= $0.offset && offset - $0.offset < $0.size } ?? (slices.count == 1 ? slices.first : nil)
    }

    static let largestCommands = 1 << 20, mostSlices: UInt32 = 32

    /// `read` gives at most so many bytes from there, fewer at the end of the file. nil: no such file.
    static func read(_ read: (_ from: UInt64, _ count: Int) -> [UInt8]) -> MachOFile? {
        let head = read(0, 4_096)
        guard let magic = number(head, 0, isBig: true) else { return nil }
        guard magic == 0xCAFE_BABE || magic == 0xCAFE_BABF else {
            return slice(read, at: 0, size: .max).map { MachOFile([$0]) }
        }
        // A Java class begins with the same four bytes; its next number is 45 or more.
        guard let count = number(head, 4, isBig: true), count > 0, count <= mostSlices else { return nil }
        let isWide = magic == 0xCAFE_BABF, step = isWide ? 32 : 20
        var all: [Slice] = []
        for n in 0..<Int(count) {
            let at = 8 + n * step
            func wide(_ place: Int) -> UInt64? {
                guard let high = number(head, place, isBig: true), let low = number(head, place + 4, isBig: true) else { return nil }
                return UInt64(high) << 32 | UInt64(low)
            }
            guard let offset = isWide ? wide(at + 8) : number(head, at + 8, isBig: true).map(UInt64.init),
                  let size = isWide ? wide(at + 16) : number(head, at + 12, isBig: true).map(UInt64.init) else { break }
            if let one = slice(read, at: offset, size: size) { all.append(one) }
        }
        return all.isEmpty ? nil : MachOFile(all)
    }

    private static func slice(_ read: (UInt64, Int) -> [UInt8], at offset: UInt64, size: UInt64) -> Slice? {
        let head = read(offset, 32)
        guard let magic = number(head, 0), magic == 0xFEED_FACF || magic == 0xFEED_FACE,
              let cpu = number(head, 4), let subtype = number(head, 8), let type = number(head, 12),
              let count = number(head, 16), let length = number(head, 20) else { return nil }
        var slice = Slice(offset: offset, size: size, cpu: cpu, subtype: subtype, type: type)
        guard type == 6 else { return slice }           // only a library names its version
        let (start, isOver) = offset.addingReportingOverflow(magic == 0xFEED_FACF ? 32 : 28)
        guard !isOver else { return slice }
        let commands = read(start, min(Int(length), largestCommands))
        var at = 0
        for _ in 0..<count {
            guard let command = number(commands, at), let step = number(commands, at + 4), step >= 8 else { break }
            if command == 0xD {
                slice.version = step >= 24 ? number(commands, at + 16) : nil
                break
            }
            at += Int(step)                             // both under 2^33: `at` was inside the bytes
        }
        return slice
    }

    private static func number(_ bytes: [UInt8], _ at: Int, isBig: Bool = false) -> UInt32? {
        guard at >= 0, at <= bytes.count - 4 else { return nil }
        let value = bytes[at..<at + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return isBig ? value.byteSwapped : value
    }
}

/// Whether the file that was mapped still stands at its path, and why it is not looked into.
public enum ProcessLibraryPlace: Sendable, Equatable {
    case there
    /// Nothing is at the path now, or another file is.
    case gone, replaced
    /// macOS could ask the person; a network may not answer.
    case guarded, remote
    /// #3160: data in a person's folder: not asked whether it is still there.
    case personal
    case noPath
}

public struct ProcessLibraryContents: Sendable, Equatable {
    /// nil: it is no Mach-O file.
    public var code: MachOFile?
    /// #3645: `code` when it is a program or library; only such a file has a signature, a version and a processor.
    public var library: MachOFile? { code.flatMap { $0.isForProcessor ? $0 : nil } }
    /// The bundle that it is a part of; nil: not looked for.
    public var bundle: ProcessBundle?
    /// It could not be opened.
    public var isUnread: Bool
    public init(code: MachOFile? = nil, bundle: ProcessBundle? = nil, isUnread: Bool = false) {
        (self.code, self.bundle, self.isUnread) = (code, bundle, isUnread)
    }
}

/// The calls that wait for a disk. A test gives its own.
public struct ProcessLibraryFiles: Sendable {
    /// The disks behind a network, without asking them.
    public var remoteDisks: @Sendable () -> Set<UInt32> = { [] }
    public var place: @Sendable (MemoryRegion.File, _ remote: Set<UInt32>) -> ProcessLibraryPlace = { _, _ in .there }
    public var contents: @Sendable (MemoryRegion.File) -> ProcessLibraryContents = { _ in ProcessLibraryContents() }
    /// Of a file that is not opened, being only data.
    public var unopened: @Sendable (MemoryRegion.File) -> ProcessLibraryContents = { _ in ProcessLibraryContents() }
    public init() {}

    static func live(bundle: @escaping @Sendable (String) -> ProcessBundle) -> ProcessLibraryFiles {
        var files = ProcessLibraryFiles()
        files.remoteDisks = liveRemoteDisks
        files.place = livePlace
        files.contents = { file in
            guard let code = open(file, MachOFile.read) else { return ProcessLibraryContents(isUnread: true) }
            return ProcessLibraryContents(code: code, bundle: bundle(file.path))
        }
        files.unopened = { ProcessLibraryContents(bundle: bundle($0.path)) }
        return files
    }

    /// Data in a person's folder: the photos, contacts and calendars that a program has mapped are here, and macOS asks before
    /// another program opens them. Code is always mapped to run.
    /// #3160: nor are they looked at where they lie.
    public static func isPersonal(_ one: ProcessLibrary) -> Bool { !one.canRun && one.file.path.hasPrefix("/Users/") }

    /// MNT_NOWAIT: what the kernel remembers. No disk is asked.
    @Sendable static func liveRemoteDisks() -> Set<UInt32> { Set(disks().filter { !$0.isLocal }.map(\.id)) }

    static func disks() -> [(id: UInt32, isLocal: Bool)] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0, count < 10_000 else { return [] }
        var all = Array(repeating: statfs(), count: Int(count) + 8)
        let filled = getfsstat(&all, Int32(MemoryLayout<statfs>.stride * all.count), MNT_NOWAIT)
        guard filled > 0 else { return [] }
        return all.prefix(Int(filled)).map { (UInt32(bitPattern: $0.f_fsid.val.0), $0.f_flags & UInt32(MNT_LOCAL) != 0) }
    }

    @Sendable static func livePlace(_ file: MemoryRegion.File, _ remote: Set<UInt32>) -> ProcessLibraryPlace {
        guard file.isPath else { return .noPath }
        if remote.contains(file.disk) { return .remote }
        if ProcessBundle.isGuarded(file.path) { return .guarded }
        var now = stat()
        guard stat(file.path, &now) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .gone : .there }
        return isSame(file, now) ? .there : .replaced
    }

    private static func isSame(_ file: MemoryRegion.File, _ now: stat) -> Bool {
        now.st_ino == file.object && UInt32(bitPattern: now.st_dev) == file.disk
    }

    /// Never waits for the other end of a pipe, and reads no other file than the one that was mapped. nil: not opened; else what `use` made.
    /// #3306: the kernel tells a path without links, so one that has a link now is another place.
    private static func open<Value>(_ file: MemoryRegion.File, _ use: (_ read: (UInt64, Int) -> [UInt8]) -> Value) -> Value? {
        let number = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard number >= 0 else { return nil }
        defer { close(number) }
        var now = stat()
        guard fstat(number, &now) == 0, now.st_mode & S_IFMT == S_IFREG, isSame(file, now) else { return nil }
        return use { from, count in
            guard let from = off_t(exactly: from), count > 0 else { return [] }
            return [UInt8](unsafeUninitializedCapacity: count) { room, filled in filled = max(pread(number, room.baseAddress, count, from), 0) }
        }
    }
}

/// What is known of the files of one window's program. Filled beside the main thread; a file that keeps its call holds
/// nothing that was read before it.
public final class ProcessLibraryStore: @unchecked Sendable {       // everything mutable only under the lock
    public static let most = 2 * ProcessLibraryReading.most
    /// By path, size and date: a file that was written over is read again.
    private struct Key: Hashable {
        let path: String, disk: UInt32, object: UInt64, size: Int64, modified: Double, canRun: Bool
        init(_ one: ProcessLibrary) {
            (path, disk, object, size, modified, canRun) = (one.file.path, one.file.disk, one.file.object, one.file.size, one.file.modified, one.canRun)
        }
    }
    public struct Facts: Sendable {
        /// nil: not looked at yet.
        public var place: ProcessLibraryPlace?, contents: ProcessLibraryContents?, signature: ProcessSignature?
        public init(place: ProcessLibraryPlace? = nil, contents: ProcessLibraryContents? = nil, signature: ProcessSignature? = nil) {
            (self.place, self.contents, self.signature) = (place, contents, signature)
        }
        /// Only code has a signature of its own.
        public var canCheck: Bool { place == .there && contents?.library != nil && signature == nil }
    }
    private let lock = NSLock(), most: Int
    private var places: [String: ProcessLibraryPlace] = [:], contents: [Key: ProcessLibraryContents] = [:], signatures: [Key: ProcessSignature] = [:]
    public init(most: Int = ProcessLibraryStore.most) { self.most = most }

    public func facts(_ one: ProcessLibrary) -> Facts {
        let key = Key(one)
        return lock.withLock { Facts(place: places[one.id], contents: contents[key], signature: signatures[key]) }
    }

    /// One file after another: is each still there, and what stands in those that are not known.
    public func look(_ all: [ProcessLibrary], _ files: ProcessLibraryFiles, isWanted: () -> Bool) {
        let ids = Set(all.map(\.id))
        lock.withLock { places = places.filter { ids.contains($0.key) } }
        let remote = files.remoteDisks()
        for one in all {
            guard isWanted() else { return }
            let isPersonal = ProcessLibraryFiles.isPersonal(one), key = Key(one)
            // `place` asks nothing of a file without a path, on a network or in a guarded folder, and says which it is.
            let isLeft = isPersonal && one.file.isPath && !remote.contains(one.file.disk) && !ProcessBundle.isGuarded(one.file.path)
            let place = isLeft ? .personal : files.place(one.file, remote)
            let isKnown = lock.withLock {
                places[one.id] = place
                return contents[key] != nil
            }
            guard place == .there || place == .personal, !isKnown else { continue }
            let new = isPersonal ? files.unopened(one.file) : files.contents(one.file)
            lock.withLock {
                if contents.count >= most { contents = [:] }
                contents[key] = new
            }
        }
    }

    public func check(_ one: ProcessLibrary, _ read: (_ path: String) -> ProcessSignature) {
        guard facts(one).canCheck else { return }
        let new = read(one.file.path)
        lock.withLock {
            if signatures.count >= most { signatures = [:] }
            signatures[Key(one)] = new
        }
    }
}
