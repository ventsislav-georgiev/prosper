import Foundation

// #3531: a piece of a program's memory in a file.
//
//     line 1     "Prosper memory 1 00004711": the version, and the length of the head in bytes
//     head       JSON: the program, when, and the parts. Blanks at its end fill it up to its length.
//     bytes      those of each part, one after the other, and nothing behind them. What could not be read is zero.
//
// It can hold whatever the program had in its memory. Only a person asks for one, and nobody but that person can read it.

/// One stretch of memory. Where it lies and what it is called are the other program's: they are printed nowhere.
public struct SavedMemoryPart: Equatable, Sendable, PointerMapPrivate {
    public let start: UInt64
    /// One byte at least, and the last of them has an address.
    public let count: UInt64
    /// What kind of region it is. Empty: not known.
    public var region = ""
    /// As an address text, "libone.dylib+1A20"; nil: in none.
    public var library: String?
    /// VM_PROT_; nil: not known, or not the same in all of it.
    public var protection: UInt32?
    /// Counted from the first byte. In order, none over or beside another.
    public var unread: [Range<UInt64>] = []

    public init(start: UInt64, count: UInt64) { (self.start, self.count) = (start, count) }
    public init(_ range: ClosedRange<UInt64>) {
        let (count, isOver) = (range.upperBound - range.lowerBound).addingReportingOverflow(1)
        self.init(start: range.lowerBound, count: isOver ? .max : count)
    }
    /// Only for one that `SavedMemoryHead.fault` has nothing against.
    var last: UInt64 { start + (count - 1) }
}

public struct SavedMemoryHead: Equatable, Sendable, PointerMapPrivate {
    public static let version = 1
    /// Parts of one file, and bytes of all of them.
    public static let mostParts = 100, mostBytes: UInt64 = 1 << 30
    /// Bytes of the head. All holes that a file can have fit, and the longest names.
    public static let most = 16 << 20
    /// Of a name that goes in.
    static let mostText = 1_000
    static let mark = "Prosper memory ", firstLine = 26

    public var program = "", programVersion: String?, bundleID: String?
    /// Of the program's own file, as own names keep it.
    public var build: UUID?
    /// Whole seconds.
    public var made: Date
    public var parts: [SavedMemoryPart]

    public init(made: Date, parts: [SavedMemoryPart]) {
        (self.made, self.parts) = (Date(timeIntervalSince1970: made.timeIntervalSince1970.rounded(.down)), parts)
    }

    /// What may be saved: known before anything is read.
    public static func refusal(_ ranges: [ClosedRange<UInt64>]) -> SavedMemoryRefusal? {
        guard !ranges.isEmpty else { return .nothing }
        guard ranges.count <= mostParts else { return .tooMany(ranges.count) }
        var sum: UInt64 = 0
        for range in ranges {
            let (one, isOne) = (range.upperBound - range.lowerBound).addingReportingOverflow(1), (all, isAll) = sum.addingReportingOverflow(one)
            guard !isOne, !isAll else { return .tooLarge(.max) }
            sum = all
        }
        guard sum <= mostBytes else { return .tooLarge(sum) }
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        return zip(sorted, sorted.dropFirst()).contains { $0.upperBound >= $1.lowerBound } ? .overlap : nil
    }

    // MARK: writing

    /// The first line and the head, filled up to `size`. Nil: it does not fit.
    func written(size: Int) -> [UInt8]? {
        guard var out = text(), out.count <= size, size <= Self.most else { return nil }
        out += [UInt8](repeating: 0x20, count: size - out.count)
        let digits = String(size)
        return Array((Self.mark + "\(Self.version) " + String(repeating: "0", count: 8 - digits.count) + digits + "\n").utf8) + out
    }

    /// Room for the head however many holes will be found: one for every second page. Nil: too long.
    func room(page: UInt64) -> Int? {
        guard let text = text() else { return nil }
        // "3FFFF000+1000," each, by the limit of all bytes.
        let holes = parts.reduce(0) { $0 + Self.mostHoles($1.count, page: page) * 18 }
        let size = text.count + holes
        return size <= Self.most ? size : nil
    }

    /// What cannot be read costs a whole page, so no more than every second one is a hole, and the two that the range cuts.
    private static func mostHoles(_ count: UInt64, page: UInt64) -> Int { Int(min(count, mostBytes) / page / 2 + 2) }

    private func text() -> [UInt8]? {
        func cut(_ text: String) -> KeptJSON { .text(String(String.UnicodeScalarView(text.unicodeScalars.prefix(Self.mostText)))) }
        var fields: [String: KeptJSON] = ["program": cut(program), "made": .number(String(Int64(made.timeIntervalSince1970)))]
        if let programVersion { fields["programVersion"] = cut(programVersion) }
        if let bundleID { fields["bundle"] = cut(bundleID) }
        if let build { fields["build"] = .text(build.uuidString) }
        fields["parts"] = .array(parts.map { part in
            var one: [String: KeptJSON] = ["address": .text(PlaceText.hex(part.start)), "length": .number(String(part.count)), "region": cut(part.region),
                                           "unread": .text(part.unread.map { PlaceText.hex($0.lowerBound) + "+" + PlaceText.hex($0.upperBound - $0.lowerBound) }.joined(separator: ","))]
            if let library = part.library { one["library"] = cut(library) }
            if let protection = part.protection { one["protection"] = .number(String(protection)) }
            return .object(one)
        })
        return try? KeptJSONWriter.write(.object(fields), limits: Self.limits)
    }

    private static var limits: KeptFileLimits {
        var limits = KeptFileLimits()
        (limits.bytes, limits.text, limits.values) = (most, most, 10_000)
        return limits
    }

    // MARK: reading

    /// The version and the length of the head.
    static func length(_ line: [UInt8]) throws(SavedMemoryFault) -> Int {
        let mark = Array(Self.mark.utf8)
        guard line.starts(with: mark) else { throw !line.isEmpty && mark.starts(with: line) ? .cutShort : .notOurs }
        guard line.count > mark.count else { throw .cutShort }
        let words = line[mark.count...].prefix { $0 != 0x0A }.split(separator: 0x20, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        func number(_ text: String?) -> Int? { text.flatMap { text in text.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int(text) : nil } }
        guard let first = number(words.first) else { throw .damaged }
        guard first == version else { throw first > version ? .newer : .damaged }
        guard line.count >= firstLine else { throw .cutShort }
        guard line.count == firstLine, line.last == 0x0A, words.count == 2, let length = number(words.last) else { throw .damaged }
        guard length <= most else { throw .headTooLong }
        return length
    }

    /// - Parameter rest: bytes of the file behind the head.
    init(reading bytes: [UInt8], rest: UInt64) throws(SavedMemoryFault) {
        let json: KeptJSON
        do { json = try KeptJSONReader.read(bytes, limits: Self.limits) } catch { throw .damaged }
        guard case .object(let fields) = json, case .array(let items)? = fields["parts"] else { throw .damaged }
        // #3532: a file of somebody else keeps to the limits of ours too.
        guard rest <= Self.mostBytes else { throw .tooLarge }
        func text(_ value: KeptJSON?) throws(SavedMemoryFault) -> String? {
            guard let value else { return nil }
            guard case .text(let text) = value, text.unicodeScalars.count <= Self.mostText else { throw .damaged }
            return text
        }
        func number<N: FixedWidthInteger>(_ value: KeptJSON?) throws(SavedMemoryFault) -> N? {
            guard let value else { return nil }
            guard case .number(let text) = value, let number = N(text) else { throw .damaged }
            return number
        }
        guard !items.isEmpty else { throw .noBytes }
        guard items.count <= Self.mostParts else { throw .tooManyParts }
        // Of a date far away nothing is worked out but its text.
        guard let seconds: Int64 = try number(fields["made"]), (0..<100_000_000_000).contains(seconds), let program = try text(fields["program"]) else { throw .damaged }
        var parts: [SavedMemoryPart] = []
        for item in items {
            guard case .object(let one) = item, let address = try text(one["address"]).flatMap(Self.hex), let count: UInt64 = try number(one["length"]),
                  case .text(let holes)? = one["unread"] else { throw .damaged }
            var part = SavedMemoryPart(start: address, count: count)
            part.region = try text(one["region"]) ?? ""
            part.library = try text(one["library"])
            part.protection = try number(one["protection"])
            part.unread = try Self.holes(holes, in: count)
            parts.append(part)
        }
        if let fault = Self.fault(parts, rest: rest) { throw fault }
        self.init(made: Date(timeIntervalSince1970: Double(seconds)), parts: parts)
        (self.program, programVersion, bundleID) = (program, try text(fields["programVersion"]), try text(fields["bundle"]))
        if let word = try text(fields["build"]) {
            guard let build = UUID(uuidString: word) else { throw .damaged }
            self.build = build
        }
    }

    static func fault(_ parts: [SavedMemoryPart], rest: UInt64) -> SavedMemoryFault? {
        var sum: UInt64 = 0
        for part in parts {
            guard part.count > 0 else { return .noBytes }
            guard part.count <= rest else { return .longerThanFile }
            guard !part.start.addingReportingOverflow(part.count - 1).overflow else { return .pastEnd }
            let (new, isOver) = sum.addingReportingOverflow(part.count)
            guard !isOver else { return .longerThanFile }
            sum = new
        }
        let sorted = parts.sorted { $0.start < $1.start }
        if zip(sorted, sorted.dropFirst()).contains(where: { $0.last >= $1.start }) { return .overlap }
        return sum == rest ? nil : sum > rest ? .cutShort : .tooMuch
    }

    private static func hex(_ text: String) -> UInt64? {
        (1...16).contains(text.utf8.count) && text.utf8.allSatisfy { PlaceWord.isDigit(Unicode.Scalar($0), 16) } ? UInt64(text, radix: 16) : nil
    }

    private static func holes(_ text: String, in count: UInt64) throws(SavedMemoryFault) -> [Range<UInt64>] {
        var all: [Range<UInt64>] = []
        guard !text.isEmpty else { return all }
        // One word more than there may be, whatever the text is: 16 MB of it would be millions.
        let most = mostHoles(count, page: SavedMemoryWriter.page), words = text.split(separator: ",", maxSplits: most, omittingEmptySubsequences: false)
        guard words.count <= most else { throw .tooManyHoles }
        for word in words {
            let ends = word.split(separator: "+", omittingEmptySubsequences: false).map { hex(String($0)) }
            guard ends.count == 2, let start = ends[0], let size = ends[1], size > 0 else { throw .damaged }
            let (end, isOver) = start.addingReportingOverflow(size)
            guard !isOver, end <= count, all.last.map({ $0.upperBound < start }) ?? true else { throw .damaged }
            all.append(start..<end)
        }
        return all
    }
}

/// Why these addresses are not saved.
public enum SavedMemoryRefusal: Error, Equatable, Sendable {
    case nothing, overlap
    case tooMany(Int)
    case tooLarge(UInt64)
}

/// Why a file was not read, or not written. No path and nothing of its content.
public enum SavedMemoryFault: Error, Equatable, CaseIterable, Sendable {
    case missing, cannotRead, notOurs, newer, damaged
    case cutShort, tooMuch, longerThanFile, headTooLong, overlap, pastEnd, noBytes, tooManyParts, tooLarge, tooManyHoles
    case link, notAFile, folder, cannotWrite, diskFull, cancelled
}

public enum SavedMemoryWords {
    public static func fault(_ fault: SavedMemoryFault) -> String {
        switch fault {
        case .missing: "The file is no longer there."
        case .cannotRead: "The file cannot be read."
        case .notOurs: "This file is no saved memory."
        case .newer: "This file was saved by a newer version of Prosper."
        case .damaged: "The head of this file is damaged."
        case .cutShort: "The end of this file is missing."
        case .tooMuch: "This file is longer than its head says."
        case .longerThanFile: "The head of this file tells of more bytes than the file has. It may have been cut short."
        case .headTooLong: "The head of this file is too long."
        case .overlap: "Two parts of this file have the same addresses."
        case .pastEnd: "A part of this file goes past the last address there is."
        case .noBytes: "A part of this file has no bytes."
        case .tooManyParts: "This file has too many parts."
        case .tooLarge: "This file is larger than any that Prosper saves."
        case .tooManyHoles: "The head of this file names more gaps than there can be."
        case .link: "This name is a link to another file. Choose another name."
        case .notAFile: "Something else than a file has this name."
        case .folder: "No file can be made in this folder."
        case .cannotWrite: "The file could not be written."
        case .diskFull: "There is not enough free space for this file."
        case .cancelled: "This was cancelled."
        }
    }
    public static func refusal(_ refusal: SavedMemoryRefusal, locale: Locale) -> String {
        func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }
        return switch refusal {
        case .nothing: "There is nothing to save."
        case .overlap: "Two of these ranges have the same addresses."
        case .tooMany(let count): "These are \(count.formatted(.number.locale(locale))) ranges. One file takes \(SavedMemoryHead.mostParts) at most."
        case .tooLarge(.max): "This is far more than the \(size(SavedMemoryHead.mostBytes)) that one file takes."
        case .tooLarge(let sum): "This is \(size(sum)) (\(sum.formatted(.number.locale(locale))) bytes). One file takes \(size(SavedMemoryHead.mostBytes)) at most."
        }
    }
}

// MARK: - Reading a file

/// A saved file whose head was checked against its length. Its bytes are read when they are asked for.
public final class SavedMemoryFile: Sendable, PointerMapPrivate {
    public let head: SavedMemoryHead
    /// #3571: it came from elsewhere, by the mark that macOS puts on what is downloaded.
    public let isDownloaded: Bool
    private let descriptor: Int32, from: UInt64, path: String, stamp: Stamp
    private struct Stamp: Equatable, PointerMapPrivate {
        let device: dev_t, node: UInt64, size: Int64, seconds: Int, nanoseconds: Int
        init(_ info: stat) { (device, node, size, seconds, nanoseconds) = (info.st_dev, info.st_ino, info.st_size, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec) }
    }

    /// #3532: the same file still has this name, and nobody has written into it since it was opened.
    public var isAsOpened: Bool {
        var own = stat(), named = stat()
        return fstat(descriptor, &own) == 0 && stat(path, &named) == 0 && Stamp(own) == stamp && Stamp(named) == stamp
    }

    public init(_ url: URL) throws(SavedMemoryFault) {
        // Not waiting at a pipe that has this name.
        let file = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw errno == ENOENT || errno == ENOTDIR ? .missing : .cannotRead }
        do throws(SavedMemoryFault) {
            var info = stat()
            guard fstat(file, &info) == 0 else { throw .cannotRead }
            guard info.st_mode & S_IFMT == S_IFREG, let size = UInt64(exactly: info.st_size) else { throw .notAFile }
            let first = UInt64(SavedMemoryHead.firstLine), line = try Self.read(file, at: 0, Int(min(first, size)))
            let length = try SavedMemoryHead.length(line)
            guard UInt64(length) <= size - first else { throw .cutShort }
            head = try SavedMemoryHead(reading: try Self.read(file, at: first, length), rest: size - first - UInt64(length))
            from = first + UInt64(length)
            (path, stamp) = (url.path, Stamp(info))
            // Of the file that is open, not of whatever has its name by now.
            let mark = fgetxattr(file, "com.apple.quarantine", nil, 0, 0, 0)
            isDownloaded = Self.isMarked(mark, errno)
        } catch {
            close(file)
            throw error
        }
        descriptor = file
    }
    deinit { close(descriptor) }

    /// #3571: what fgetxattr said. An empty mark is one, and so is one that cannot be read.
    static func isMarked(_ size: Int, _ error: Int32) -> Bool { size >= 0 || error != ENOATTR }

    /// Bytes of one part, from so many after its start; no more than it has.
    public func bytes(part: Int, from offset: UInt64, count: Int) throws(SavedMemoryFault) -> [UInt8] {
        guard head.parts.indices.contains(part), count >= 0, offset <= head.parts[part].count else { return [] }
        let before = head.parts[..<part].reduce(from) { $0 + $1.count }      // in the file, as the head was checked
        return try Self.read(descriptor, at: before + offset, Int(min(UInt64(count), head.parts[part].count - offset)))
    }

    /// All of them, or the file was cut since.
    private static func read(_ file: Int32, at offset: UInt64, _ count: Int) throws(SavedMemoryFault) -> [UInt8] {
        guard let start = off_t(exactly: offset) else { throw .cannotRead }
        var bytes = [UInt8](repeating: 0, count: count), done = 0
        while done < count {
            let now = bytes.withUnsafeMutableBytes { pread(file, $0.baseAddress.map { $0 + done }, count - done, start + off_t(done)) }
            if now < 0, errno == EINTR { continue }
            guard now >= 0 else { throw .cannotRead }
            guard now > 0 else { throw .cutShort }
            done += now
        }
        return bytes
    }
}

// MARK: - Writing one

/// Writes one file, a piece after the other. Until `finish` nothing has its name, and a file that has that name stays whole. Dropped in
/// any way before that, nothing of it is left.
public final class SavedMemoryWriter: @unchecked Sendable, PointerMapPrivate {      // one call at a time but for `drop`
    /// What cannot be read costs so many bytes.
    public static let page: UInt64 = 4_096

    private let url: URL, calls: PointerMapCalls, isPlain: Bool, room: Int
    private let lock = NSLock()
    private var file: PointerMapPassingFile?, head: SavedMemoryHead, part = 0, done: UInt64 = 0, at: UInt64
    private enum End { case none, named, dropped }
    private var end = End.none              // under `lock`

    /// - Parameters:
    ///   - isPlain: the bytes alone, of one part.
    ///   - passing: a folder of Process Lab's own, where the file is written until it is whole, when that is on the same disk: what a crash
    ///     leaves there is swept, and nothing of who may read the chosen folder comes with it.
    public convenience init(_ head: SavedMemoryHead, to url: URL, isPlain: Bool, passing: URL? = nil) throws(SavedMemoryFault) { try self.init(head, to: url, isPlain: isPlain, passing: passing, calls: PointerMapCalls()) }

    init(_ head: SavedMemoryHead, to url: URL, isPlain: Bool, passing: URL? = nil, calls: PointerMapCalls) throws(SavedMemoryFault) {
        (self.head, self.url, self.isPlain, self.calls) = (head, url, isPlain, calls)
        guard !isPlain || head.parts.count == 1 else { throw .tooManyParts }
        guard let room = isPlain ? 0 : head.room(page: Self.page) else { throw .headTooLong }
        (self.room, at) = (room, isPlain ? 0 : UInt64(SavedMemoryHead.firstLine + room))
        let all = head.parts.reduce(UInt64(0)) { $0.addingReportingOverflow($1.count).partialValue }
        if let fault = SavedMemoryHead.fault(head.parts, rest: all) { throw fault }
        var info = stat()
        if lstat(url.path, &info) == 0 {
            // A link that comes after this is replaced, never followed: `rename` does so.
            guard info.st_mode & S_IFMT != S_IFLNK else { throw .link }
            guard info.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        }
        guard all.addingReportingOverflow(at).partialValue <= calls.free(url.deletingLastPathComponent()) else { throw .diskFull }
        // For this person alone, also when the file before it was not.
        if let passing, Self.isReady(passing, for: url.deletingLastPathComponent()),
           let own = try? PointerMapPassingFile(beside: passing.appendingPathComponent("memory"), calls: calls, isMarked: false) { file = own } else {
            do { file = try PointerMapPassingFile(beside: url, calls: calls, isPersons: true) } catch { throw Self.fault(error) }
        }
    }

    /// #3563: takes away what a crash left in such a folder, older than a minute and held by nobody. It makes no folder.
    public static func sweep(_ passing: URL) { PointerMapPassing.sweep(passing) }

    /// The name can be given in one step, and the chosen folder takes it: else that would be known only after all the work.
    private static func isReady(_ passing: URL, for folder: URL) -> Bool {
        guard (try? PointerMapPassing.prepare(passing)) != nil, access(folder.path, W_OK | X_OK) == 0 else { return false }
        var one = stat(), other = stat()
        return stat(passing.path, &one) == 0 && stat(folder.path, &other) == 0 && one.st_dev == other.st_dev
    }

    private static func fault(_ fault: PointerMapFault) -> SavedMemoryFault {
        switch fault {
        case .diskFull: .diskFull
        case .folder: .folder
        default: .cannotWrite
        }
    }

    /// The next bytes, in the order of the parts. Nil: these could not be read.
    package func add(_ bytes: [UInt8]?, count: Int) throws(SavedMemoryFault) {
        guard let file, lock.withLock({ end == .none }) else { throw .cancelled }
        guard count > 0, head.parts.indices.contains(part), UInt64(count) <= head.parts[part].count - done, bytes.map({ $0.count == count }) ?? true else { throw .cannotWrite }
        do { try file.write(bytes ?? [UInt8](repeating: 0, count: count), at: at) } catch { throw Self.fault(error) }
        let next = done + UInt64(count)
        if bytes == nil {
            if let last = head.parts[part].unread.last, last.upperBound == done { head.parts[part].unread[head.parts[part].unread.count - 1] = last.lowerBound..<next } else { head.parts[part].unread.append(done..<next) }
        }
        at += UInt64(count)
        (part, done) = next == head.parts[part].count ? (part + 1, 0) : (part, next)
    }

    /// Bytes that could not be read.
    public var unread: UInt64 { head.parts.reduce(0) { $0 + $1.unread.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } } }

    /// All bytes are there: the head before them, the disk, and then the name.
    public func finish() throws(SavedMemoryFault) {
        guard let file, lock.withLock({ end == .none }) else { throw .cancelled }
        guard part == head.parts.count else { throw .cannotWrite }
        do throws(PointerMapFault) {
            if !isPlain {
                guard let first = head.written(size: room) else { throw .tooLarge }
                try file.write(first, at: 0)
            }
            try file.sync()
        } catch { throw lock.withLock { end == .dropped } ? .cancelled : Self.fault(error) }
        let result: Result<Void, SavedMemoryFault> = lock.withLock {
            guard end == .none else { return .failure(.cancelled) }
            do throws(PointerMapFault) { try file.name(url) } catch { return .failure(Self.fault(error)) }
            end = .named
            return .success(())
        }
        try result.get()
    }

    /// Any thread, at once, also while a piece is being written. False: the file has its name already.
    @discardableResult
    public func drop() -> Bool {
        lock.withLock {
            guard end != .named else { return false }
            if end == .none, let file { _ = unlink(file.url.path) }
            end = .dropped
            return true
        }
    }
}
