import Foundation
import InstructionCore
import ProcessMemoryCore

/// Why a place cannot be kept at all.
public enum CodePlaceRefusal: Error, CaseIterable, Sendable {
    /// Nothing tells this version of the library from another one.
    case noBuild
    case otherProcessor
    /// Not in the library's own code.
    case notCode
    /// No instruction begins here.
    case noInstruction
    case unread, stopped
}

/// Where a kept place is now.
public enum CodeFound: Equatable, Sendable {
    /// The only place it can be.
    case found(UInt64)
    /// The same version of the library, but something else stands at the place.
    case changed(UInt64)
    case none
    /// The first ones and how many there are; `isMore`: it was not counted to the end. None of them is taken.
    case several([UInt64], count: Int, isMore: Bool)
    /// Another version, and the place was kept without a pattern.
    case noPattern(CodePatternLack)
    case otherProcessor
    /// A place in what could not be read may be another one, so none is told.
    case unread
    case stopped
}

/// Keeps a place in code and finds it again. It reads the bytes of one library and writes nothing. It works where it is called:
/// not on the main thread.
public enum CodePlaceSearch {
    /// So many places are told.
    public static let placesTold = 20
    /// So far they are counted.
    public static let placesCounted = 10_000

    // MARK: Keep

    public static func keep(_ address: UInt64, in library: CodeLibrary, memory: any ImageSource, isStopped: @escaping () -> Bool = { false },
                            progress: @escaping (Double) -> Void = { _ in }) throws(CodePlaceRefusal) -> CodePlace {
        guard let build = library.build else { throw .noBuild }
        guard let processor = library.processor else { throw .otherProcessor }
        guard address >= library.start, let section = library.section(at: address) else { throw .notCode }
        let (before, own, after) = try around(address, section, processor, memory)
        var sides: (left: Int, right: Int)?, lack = CodePatternLack.severalPlaces
        do throws(CodeWalk.Stop) {
            sides = try shortest(before, own, after, at: address, processor,
                                 CodeWalk(library: library, memory: memory, isStopped: isStopped, progress: progress))
        } catch {
            guard error == .unread else { throw .stopped }
            lack = .unread
        }
        var pattern = Result<CodePattern, CodePatternLack>.failure(lack)
        if let sides {
            let run = before.suffix(sides.left) + [own] + after.prefix(sides.right)
            guard let made = CodePattern(run.flatMap(\.bytes), mask: run.flatMap(\.mask), offset: size(before.suffix(sides.left)),
                                         own: own.bytes, as: processor) else { throw .noInstruction }
            pattern = .success(made)
        }
        guard let place = CodePlace(library: library.library, build: build, processor: processor, distance: address - library.start,
                                    bytes: own.bytes, pattern: pattern) else { throw .noInstruction }
        return place
    }

    private typealias Piece = CodeAddressParts.Piece

    private static func size(_ all: some Sequence<Piece>) -> Int { all.reduce(0) { $0 + $1.bytes.count } }

    /// The instruction and its neighbours in the same section, as far as they can be read.
    private static func around(_ address: UInt64, _ section: Range<UInt64>, _ processor: InstructionProcessor,
                               _ memory: any ImageSource) throws(CodePlaceRefusal) -> (before: [Piece], own: Piece, after: [Piece]) {
        let isIntel = processor == .x86_64, most = CodePattern.neighbours
        if !isIntel, address % 4 != 0 { throw .noInstruction }
        // Intel code read from any byte on finds its instructions after a few; those are not among the ones needed.
        let back = isIntel ? most * CodeLimits.longest + 256 : most * 4
        let on = (most + 1) * (isIntel ? CodeLimits.longest : 4)
        var from = address - min(UInt64(back), address - section.lowerBound)
        if !isIntel { from += (4 - from % 4) % 4 }
        let to = address + min(UInt64(on), section.upperBound - address)
        var bytes = [UInt8](repeating: 0, count: Int(to - from))
        guard bytes.withUnsafeMutableBytes({ try? memory.read(from, into: $0) }) == bytes.count else { throw .unread }
        let here = Int(address - from)
        func read(_ part: Range<Int>) throws(CodePlaceRefusal) -> [Instruction] {
            do throws(InstructionRefusal) {
                return try InstructionReader.read(Array(bytes[part]), at: from + UInt64(part.lowerBound), as: processor)
            } catch { throw .unread }
        }
        var before: [Piece] = [], rest: ArraySlice<Piece?>
        if isIntel {
            rest = try read(here..<bytes.count).map(CodeAddressParts.intel)[...]
            // At the start of the section it is known where the first one begins. Else each way to read up to the place has to say the same.
            var ways: [[Piece]] = []
            for skip in 0..<(from == section.lowerBound ? 1 : min(CodeLimits.longest, here)) {
                let all = try read(skip..<bytes.count)
                guard let own = all.firstIndex(where: { $0.address == address }) else { continue }
                ways.append(all[..<own].suffix(most).reversed().map(CodeAddressParts.intel).prefix { $0 != nil }.compactMap { $0 })
            }
            for number in 0..<most {
                let told = ways.compactMap { number < $0.count ? $0[number] : nil }
                guard let one = told.first, told.allSatisfy({ $0 == one }) else { break }
                before.insert(one, at: 0)
            }
        } else {
            let all = CodeAddressParts.arm(try read(0..<bytes.count)), own = here / 4
            guard all.indices.contains(own) else { throw .noInstruction }
            before = all[..<own].reversed().prefix { $0 != nil }.compactMap { $0 }.reversed()
            rest = all[own...]
        }
        guard let first = rest.first, let own = first else { throw .noInstruction }
        return (before, own, Array(rest.dropFirst().prefix(most).prefix { $0 != nil }.compactMap { $0 }))
    }

    /// How many neighbours on each side make it the only one, `CodePattern.fewest` instructions at least, with as few bytes as can be; nil
    /// when not even all do.
    /// One way through the code is enough: each other place of the instruction alone tells how far its neighbours are the same.
    private static func shortest(_ before: [Piece], _ own: Piece, _ after: [Piece], at address: UInt64, _ processor: InstructionProcessor,
                                 _ walk: CodeWalk) throws(CodeWalk.Stop) -> (left: Int, right: Int)? {
        /// For each number of same neighbours before: the most behind at any other place; -1 when there is none.
        var most = [Int](repeating: -1, count: before.count + 1)
        let pattern = ScanPattern(ways: [zip(own.bytes, own.mask).map { $0 & $1 }], masks: own.mask, cuts: [])
        func isSame(_ piece: Piece, _ bytes: UnsafeRawBufferPointer, _ at: Int) -> Bool {
            guard at >= 0, at + piece.bytes.count <= bytes.count else { return false }
            for byte in piece.bytes.indices where (bytes[at + byte] ^ piece.bytes[byte]) & piece.mask[byte] != 0 { return false }
            return true
        }
        try walk.pieces(before: size(before), after: own.bytes.count + size(after)) { bytes, part, from in
            pattern.find(in: bytes, part.lowerBound..<bytes.count, starts: part.upperBound) { hit in
                let place = from + UInt64(hit)
                guard place != address, processor == .x86_64 || place % 4 == 0 else { return }
                var left = 0, right = 0, at = hit
                while left < before.count, isSame(before[before.count - 1 - left], bytes, at - before[before.count - 1 - left].bytes.count) {
                    at -= before[before.count - 1 - left].bytes.count
                    left += 1
                }
                at = hit + own.bytes.count
                while right < after.count, isSame(after[right], bytes, at) {
                    at += after[right].bytes.count
                    right += 1
                }
                most[left] = max(most[left], right)
            }
            return most[before.count] < after.count             // else one is the same in all
        }
        for left in most.indices.dropLast().reversed() { most[left] = max(most[left], most[left + 1]) }
        var best: (left: Int, right: Int)?, length = Int.max
        // All there are when they are fewer.
        let least = min(CodePattern.fewest - 1, before.count + after.count)
        for left in most.indices where max(most[left] + 1, least - left) <= after.count {
            let right = max(most[left] + 1, least - left), bytes = size(before.suffix(left)) + size(after.prefix(right))
            if bytes < length { (best, length) = ((left, right), bytes) }
        }
        return best
    }

    // MARK: Find

    public static func find(_ place: CodePlace, in library: CodeLibrary, memory: any ImageSource, isStopped: @escaping () -> Bool = { false },
                            progress: @escaping (Double) -> Void = { _ in }) -> CodeFound {
        guard library.processor == place.processor else { return .otherProcessor }
        if library.build == place.build { return same(place, library, memory) }
        let pattern: CodePattern
        switch place.pattern {
        case .success(let own): pattern = own
        case .failure(let lack): return .noPattern(lack)
        }
        let scan = pattern.scan, step: UInt64 = place.processor == .x86_64 ? 1 : 4
        var told: [UInt64] = [], count = 0
        do throws(CodeWalk.Stop) {
            let walk = CodeWalk(library: library, memory: memory, isStopped: isStopped, progress: progress)
            try walk.pieces(before: 0, after: scan.count - 1) { bytes, part, from in
                scan.find(in: bytes, part.lowerBound..<bytes.count, starts: part.upperBound) { hit in
                    let start = from + UInt64(hit)
                    guard start % step == 0 else { return }
                    count += 1
                    if told.count < placesTold { told.append(start + UInt64(pattern.offset)) }
                }
                return count <= placesCounted
            }
        } catch { return error == .stopped ? .stopped : .unread }
        guard let first = told.first else { return .none }
        return count == 1 ? .found(first) : .several(told, count: min(count, placesCounted), isMore: count > placesCounted)
    }

    /// In the version it was kept in a place has not moved.
    private static func same(_ place: CodePlace, _ library: CodeLibrary, _ memory: any ImageSource) -> CodeFound {
        let (address, isOver) = library.start.addingReportingOverflow(place.distance), count = place.bytes.count
        guard !isOver, let section = library.section(at: address), section.upperBound - address >= UInt64(count) else { return .none }
        var bytes = [UInt8](repeating: 0, count: count)
        guard bytes.withUnsafeMutableBytes({ try? memory.read(address, into: $0) }) == count else { return .unread }
        return bytes == place.bytes ? .found(address) : .changed(address)
    }
}
