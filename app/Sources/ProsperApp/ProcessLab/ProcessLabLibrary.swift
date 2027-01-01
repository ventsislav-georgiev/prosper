import Darwin
import Foundation
import ImageUsesCore
import ProcessMemoryCore
import StatsCore

/// #3485: a file of the disk, read piece by piece. Not mapped: a file that another program cuts short would end ours.
final class ProcessLabDiskFile: ImageSource {
    private let number: Int32

    /// nil: not there, no plain file, or where macOS would ask the person first (then the library is read in the program). It does not
    /// wait for a pipe that somebody put at this path.
    init?(_ path: String, isGuarded: (String) -> Bool = FileSignatureReader.isGuarded) {
        guard path.hasPrefix("/"), !isGuarded(path), let whole = realpath(path, nil) else { return nil }
        defer { free(whole) }
        let real = String(cString: whole)
        guard !isGuarded(real) else { return nil }
        // No link is left in `real`; one that somebody puts there now is not followed.
        let number = Darwin.open(real, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard number >= 0 else { return nil }
        var about = stat()
        guard fstat(number, &about) == 0, about.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(number)
            return nil
        }
        self.number = number
    }
    deinit { Darwin.close(number) }

    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        guard let start = buffer.baseAddress, let from = off_t(exactly: offset) else { return 0 }
        var done = 0
        while done < buffer.count {
            let (at, isOver) = from.addingReportingOverflow(off_t(done))
            guard !isOver else { break }
            let count = pread(number, start + done, buffer.count - done, at)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            done += count
        }
        return done
    }
}

/// Asks for a whole block when one text is wanted: the texts of a library stand one behind the other. For one thread.
final class ProcessLabReadAhead: ImageSource, @unchecked Sendable {
    static let block = 256 << 10
    private let source: any ImageSource
    private var from: UInt64 = 0, held: [UInt8] = []

    init(_ source: any ImageSource) { self.source = source }

    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        guard buffer.count <= Self.block else { return try source.read(offset, into: buffer) }
        if let count = give(offset, buffer) { return count }
        var fresh = [UInt8](repeating: 0, count: Self.block), got = 0, isGone = false
        fresh.withUnsafeMutableBytes {
            do throws(ReadFault) { got = min(max(try source.read(offset, into: $0), 0), $0.count) } catch { isGone = error == .targetGone }
        }
        if isGone { throw .targetGone }
        fresh.removeLast(fresh.count - got)
        (from, held) = (offset, fresh)
        if let count = give(offset, buffer) { return count }
        return try source.read(offset, into: buffer)
    }

    /// nil: not all of it is held.
    private func give(_ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) -> Int? {
        guard offset >= from, offset - from <= UInt64(held.count) else { return nil }
        let start = Int(offset - from)
        guard held.count - start >= buffer.count else { return nil }
        held.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<start + buffer.count])) }
        return buffer.count
    }
}

/// The letters of all texts of a library, cleaned, and how many places use each.
struct ProcessLabLetters: Sendable, PointerMapPrivate {
    /// Bytes of letters that one library may have here. What is over it has no letters.
    static let mostBytes = 128 << 20
    /// Of one text.
    static let mostOfOne = 1_024

    private var letters: [UInt8] = [], ends: [UInt32] = []
    private(set) var counts: [UInt32] = []
    /// Texts whose letters could not be read, or had no room.
    private(set) var isAll = true

    var count: Int { ends.count }
    var bytes: Int { letters.count + ends.count * 8 }

    subscript(_ number: Int) -> String {
        guard ends.indices.contains(number) else { return "" }
        let from = number == 0 ? 0 : Int(ends[number - 1])
        return String(decoding: letters[from..<Int(ends[number])], as: UTF8.self)
    }

    /// nil: no longer wanted.
    static func read(_ uses: ImageUses, _ head: ImageHead, from source: any ImageSource, _ part: ImagePart?, isWanted: () -> Bool, progress: (Int, Int) -> Void) -> Self? {
        var all = Self()
        let ahead = ProcessLabReadAhead(source)
        all.ends.reserveCapacity(uses.textCount)
        all.counts.reserveCapacity(uses.textCount)
        var next: Int? = 0
        while let from = next {
            let page = uses.texts(from: from, limit: 500)
            for text in page.rows {
                guard isWanted() else { return nil }
                var one = all.letters.count < mostBytes ? ImageUses.shown(text, of: head, from: ahead, part: part, most: mostOfOne) : nil
                if one == nil { all.isAll = false }
                if one != nil, text.length > mostOfOne { one?.append("\u{2026}") }
                all.letters += Array((one ?? "").utf8)
                all.ends.append(UInt32(clamping: all.letters.count))        // a text is short, so this is far under 2^32
                all.counts.append(UInt32(clamping: ProcessLabUsers(text.range, in: uses).count))
            }
            progress(all.count, uses.textCount)
            next = page.next
        }
        return all
    }
}

/// All that use a place: what names it, and where that is a constant string or a selector's slot, what uses that one.
struct ProcessLabUsers: Sendable {
    /// Constant strings and slots of one text that are followed.
    static let mostHolders = 1_000
    let uses: ImageUses
    private let parts: [(range: Range<UInt64>, first: Int, count: Int)]
    let count: Int

    init(_ range: Range<UInt64>, in uses: ImageUses) {
        self.uses = uses
        var parts: [(range: Range<UInt64>, first: Int, count: Int)] = [], count = 0, seen: Set<UInt64> = []
        func add(_ range: Range<UInt64>) {
            let own = uses.count(of: range)
            parts.append((range, count, own))
            count += own
        }
        add(range)
        if count > 0 {
            for holder in uses.users(of: range, limit: Self.mostHolders).rows.compactMap(\.holder) where seen.insert(holder.lowerBound).inserted { add(holder) }
        }
        (self.parts, self.count) = (parts, count)
    }

    func rows(_ places: Range<Int>) -> [ImageUse] {
        let wanted = places.clamped(to: 0..<count)
        var result: [ImageUse] = []
        for part in parts {
            let own = wanted.clamped(to: part.first..<part.first + part.count)
            guard !own.isEmpty else { continue }
            result += uses.users(of: part.range, from: own.lowerBound - part.first, limit: own.count).rows
        }
        return result
    }

    /// The first one that is in a function.
    var firstFunction: Range<UInt64>? { rows(0..<min(count, 200)).lazy.compactMap(\.function).first }
}

enum ProcessLabUsesFault: Error, Equatable {
    case stopped, gone
    case image(ImageFault), uses(ImageUsesFault)

    var words: String {
        switch self {
        case .stopped: "Stopped."
        case .gone: ImageWords.fault(.targetGone)
        case .image(let fault): ImageWords.fault(fault)
        case .uses(let fault): fault.words
        }
    }
}

/// How far it is. Told from several threads.
struct ProcessLabUsesProgress: Equatable, Sendable {
    enum Stage: Int, Sendable { case code, places, letters }
    var stage = Stage.code, percent = 0

    init(_ stage: Stage = .code, _ done: UInt64 = 0, of total: UInt64 = 0) {
        self.stage = stage
        percent = total == 0 ? 0 : Int(min(Double(done) / Double(total), 1) * 100)
    }
    var words: String {
        switch stage {
        case .code: "Looking through the code: \(percent)%"
        case .places, .letters: "Looking through the texts: \(percent)%"
        }
    }
    func isBehind(_ other: Self) -> Bool { (stage.rawValue, percent) <= (other.stage.rawValue, other.percent) }
}

/// One library, looked through: who uses what, and its texts. Never changes; any thread may ask. Its addresses are those of the
/// file or of the program it was read from; `shift` leads to those of a loaded one.
struct ProcessLabLibrary: Sendable, PointerMapPrivate {
    /// The build id, or without one the place in the program.
    enum Key: Hashable, Sendable {
        case build(UUID), place(ProgramModule.ID)
        init(_ module: ProgramModule) { self = module.buildID.map { .build($0) } ?? .place(module.id) }
    }
    typealias Open = @Sendable (String) -> (any ImageSource)?

    let key: Key, uses: ImageUses, letters: ProcessLabLetters, base: UInt64, isFromDisk: Bool
    var bytes: Int { uses.bytes + letters.bytes }

    static func base(_ head: ImageHead?) -> UInt64 { head?.segments.first { $0.name == "__TEXT" }?.address ?? 0 }
    /// To be added to an address of this one.
    func shift(to module: ProgramModule) -> UInt64 { Self.base(module.head) &- base }

    /// How much there is to look through.
    static func size(_ module: ProgramModule) -> UInt64 {
        module.segments.filter { $0.name != "__LINKEDIT" && $0.fileSize > 0 }.reduce(0) {
            let (sum, isOver) = $0.addingReportingOverflow($1.size)
            return isOver ? .max : sum
        }
    }

    /// The part of the file on the disk that is the loaded library: the same build id. nil: there is none, or it says other than the
    /// memory of the program, as an encrypted one does.
    static func part(_ file: any ImageSource, _ module: ProgramModule) -> (part: ImagePart, head: ImageHead)? {
        guard let id = module.buildID, let parts = try? ImagePart.all(file) else { return nil }
        for part in parts where part.processor == module.processor {
            guard let head = try? ImageHead(file: file, part: part), head.buildID == id else { continue }
            return head.segments.contains(where: \.isEncrypted) ? nil : (part, head)
        }
        return nil
    }

    static func read(_ module: ProgramModule, _ names: ProgramNames, open: Open, isWanted: @escaping @Sendable () -> Bool,
                     progress: @escaping @Sendable (ProcessLabUsesProgress) -> Void) -> Result<Self, ProcessLabUsesFault> {
        guard let head = module.head else { return .failure(.image(module.fault ?? .unreadable)) }
        let near = max(1, min(ProcessInfo.processInfo.activeProcessorCount / 2, 8))
        let tell: @Sendable (ImageUsesProgress) -> Void = { progress(ProcessLabUsesProgress($0.stage == .code ? .code : .places, $0.done, of: $0.total)) }
        let source: any ImageSource, own: ImageHead, part: ImagePart?, uses: ImageUses
        do {
            if !module.isInSharedCache, let file = open(module.path), let found = Self.part(file, module) {
                let table = try ImageTable(found.head, from: file, isWanted: isWanted)
                (source, own, part) = (file, found.head, found.part)
                uses = try ImageUses(file: file, part: found.part, table: table, settings: .init(threads: near), isWanted: isWanted, progress: tell)
            } else {
                let there = names.bytes(of: module)
                let table = try there.table ?? ImageTable(head, from: there.source, isWanted: isWanted)
                (source, own, part) = (there.source, table.head, nil)
                // The memory tool answers one question at a time.
                uses = try ImageUses(memory: there.source, table: table, settings: .init(threads: there.isOurs ? near : 1), isWanted: isWanted, progress: tell)
            }
        } catch let fault as ImageUsesFault {
            return .failure(.uses(fault))
        } catch let fault as ImageFault {
            return .failure(fault == .stopped ? .stopped : fault == .targetGone ? .gone : .image(fault))
        } catch { return .failure(.image(.unreadable)) }
        if uses.gaps.contains(.targetGone) { return .failure(.gone) }
        guard !uses.gaps.contains(.stopped), isWanted(),
              let letters = ProcessLabLetters.read(uses, own, from: source, part, isWanted: isWanted, progress: { progress(ProcessLabUsesProgress(.letters, UInt64($0), of: UInt64($1))) })
        else { return .failure(.stopped) }
        return .success(Self(key: Key(module), uses: uses, letters: letters, base: base(own), isFromDisk: part != nil))
    }

    // MARK: what a place is

    /// The number of the text that the address is in; an address of this library.
    func text(at address: UInt64) -> Int? {
        guard let text = uses.text(at: address) else { return nil }
        var low = 0, high = letters.count
        while low < high {
            let middle = low + (high - low) / 2
            if (uses.texts(from: middle, limit: 1).rows.first?.address ?? .max) < text.address { low = middle + 1 } else { high = middle }
        }
        return low < letters.count ? low : nil
    }

    /// The text of a constant string or a selector's slot that begins here.
    func held(at address: UInt64) -> Int? {
        let (end, isOver) = address.addingReportingOverflow(32)
        guard !isOver else { return nil }
        for use in uses.uses(in: address..<end, limit: 8).rows where use.holder?.lowerBound == address {
            if let text = text(at: use.target) { return text }
        }
        return nil
    }

    /// What stands under the table: all that was not looked at.
    var gapWords: String? {
        let all = uses.gaps.words + (letters.isAll ? [] : ["Some texts could not be read, or were too many to be kept."])
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
}
