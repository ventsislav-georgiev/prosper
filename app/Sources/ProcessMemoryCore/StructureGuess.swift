import Foundation

/// #3404: one object, as it was read from the start of the guess on.
public struct StructureSample: Equatable, Sendable {
    public var address: UInt64
    /// From the start of the guess on. Shorter than the guess: the rest could not be read.
    public var bytes: [UInt8]
    /// Places in `bytes` that could not be read. Whatever stands there is not looked at.
    public var missing: [Range<Int>]

    public init(address: UInt64, bytes: [UInt8], missing: [Range<Int>] = []) {
        (self.address, self.bytes, self.missing) = (address, bytes, missing)
    }
}

public struct StructureGuessLimits: Equatable, Sendable {
    /// Bytes looked at in each object.
    public var length = 65_536
    public var objects = 64

    public init() {}
}

/// Why nothing was guessed.
public enum StructureGuessRefusal: Error, Equatable, Sendable {
    case noObject
    case tooManyObjects(limit: Int)
    /// 1 to the limit.
    case length(limit: Int)
    /// The bytes would lie outside of what an offset can say.
    case outside
}

/// A field that may lie there, with the reason.
public struct StructureGuess: Equatable, Sendable {
    public enum Reason: CaseIterable, Sendable {
        /// The number leads somewhere that can be read.
        case readable
        /// The number lies where programs have their memory; nobody could say whether it can be read there.
        case address
        case letters, decimal
        /// A whole number near zero.
        case small
        case number
        case zero
        /// The objects do not agree.
        case mixed
        /// Too few bytes for a number: before the first even place, at the end, or between fields.
        case rest
        case unreadable
    }

    public enum Certainty: Int, CaseIterable, Sendable { case unsure, likely, sure }

    public let field: StructureField
    public let reason: Reason
    public let certainty: Certainty
    /// Objects with something there.
    public let filled: Int
    /// Objects with nothing but 0 there.
    public let empty: Int
    /// All objects that were looked at.
    public let objects: Int

    /// Fields for the whole of `start..<start + length`, in order and without overlaps, except where `taken` says that
    /// there is a field already.
    ///
    /// `readable` is asked once at most, with every number once, and answers with those that lead somewhere readable;
    /// signing bits are taken off before. Nil, for the closure or its answer: not known.
    public static func guess(from start: Int64, length: Int, in samples: [StructureSample], taken: [Range<Int64>] = [],
                             limits: StructureGuessLimits = StructureGuessLimits(),
                             readable: (([UInt64]) -> Set<UInt64>?)? = nil) throws(StructureGuessRefusal) -> [StructureGuess] {
        guard !samples.isEmpty else { throw .noObject }
        guard samples.count <= limits.objects else { throw .tooManyObjects(limit: limits.objects) }
        guard length >= 1, length <= limits.length else { throw .length(limit: limits.length) }
        // The last byte still needs an offset of its own.
        guard !start.addingReportingOverflow(Int64(length) - 1).overflow else { throw .outside }

        // Where the objects themselves lie decides what an even place is; if they do not agree, the offset does.
        let places = Set(samples.map { ($0.address &+ UInt64(bitPattern: start)) & 7 })
        let shift = Int(places.count == 1 ? places.first ?? 0 : UInt64(bitPattern: start) & 7)
        // Every even place becomes one of the memory here too. Eight bytes more behind each object, so that a number may
        // be loaded at every place.
        let pad = shift & 3, stride = (pad + length + 11) & ~3
        var data = [UInt32](repeating: 0, count: stride / 4 * samples.count), gone = data
        for (at, sample) in samples.enumerated() {
            let row = at * stride + pad, count = min(length, sample.bytes.count)
            data.withUnsafeMutableBytes { data in
                UnsafeMutableRawBufferPointer(rebasing: data[row..<row + count]).copyBytes(from: sample.bytes[..<count])
            }
            for range in [count..<length] + sample.missing {
                let part = range.clamped(to: 0..<length)
                // What stands in a missing piece is never looked at, also not as the end of a text.
                fill(&data, row + part.lowerBound..<row + part.upperBound, 0)
                fill(&gone, row + part.lowerBound..<row + part.upperBound, 1)
            }
        }
        var used = [UInt32](repeating: 0, count: stride / 4)
        for range in taken {
            let last = start + Int64(length - 1)
            guard !range.isEmpty, range.lowerBound <= last, range.upperBound > start else { continue }
            let low = Int(max(range.lowerBound, start) - start), high = Int(min(range.upperBound - 1, last) - start)
            fill(&used, pad + low..<pad + high + 1, 1)
        }
        return data.withUnsafeBufferPointer { data in
            gone.withUnsafeBufferPointer { gone in
                used.withUnsafeBufferPointer { used in
                    guard let data = StructureBytes(data, pad), let gone = StructureBytes(gone, pad),
                          let used = StructureBytes(used, pad) else { return [] }
                    var guesser = StructureGuesser(data: data, gone: gone, used: used, stride: stride, length: length,
                                                   objects: samples.count, start: start, shift: shift)
                    guesser.findPointers(readable)
                    guesser.run()
                    return guesser.found
                }
            }
        }
    }

    private static func fill(_ store: inout [UInt32], _ range: Range<Int>, _ value: Int32) {
        store.withUnsafeMutableBytes { bytes in
            guard !range.isEmpty, let start = UnsafeMutableRawBufferPointer(rebasing: bytes[range]).baseAddress else { return }
            memset(start, value, range.count)
        }
    }
}

/// Bytes that are read as numbers of 4 at even places. Plain steps through memory, as a guess looks at each place of each
/// object several times. Little end first, like every program of the Mac.
private struct StructureBytes {
    private let words: UnsafePointer<UInt32>
    private let raw: UnsafeRawPointer
    private let pad: Int

    init?(_ store: UnsafeBufferPointer<UInt32>, _ pad: Int) {
        guard let start = store.baseAddress else { return nil }
        (words, raw, self.pad) = (start, UnsafeRawPointer(start), pad)
    }

    subscript(at: Int) -> UInt8 { raw.load(fromByteOffset: at + pad, as: UInt8.self) }
    /// Even places only.
    func four(_ at: Int) -> UInt32 { words[(at + pad) >> 2] }
    func eight(_ at: Int) -> UInt64 {
        let place = (at + pad) >> 2
        return UInt64(words[place]) | UInt64(words[place + 1]) << 32
    }
    func isEven(_ at: Int) -> Bool { (at + pad) & 3 == 0 }
    /// Places of 2.
    func two(_ at: Int) -> UInt16 { UInt16(truncatingIfNeeded: words[(at + pad) >> 2] >> ((at + pad) & 2 == 0 ? 0 : 16)) }
}

/// What makes a number look like something.
enum StructurePlausible {
    /// Sizes, angles, seconds, shares and places on a map lie here. Below it are leftovers of sums (and every small whole
    /// number read as a decimal), above it mostly whole numbers and letters.
    static let floats: ClosedRange<Float> = 0.001...1_000_000
    /// Further up than a float: doubles also hold times, up to milliseconds since 1970.
    static let doubles: ClosedRange<Double> = 0.001...10_000_000_000_000
    static let small = 1_000_000

    /// Programs of the Mac keep the first 4 GiB empty, and their addresses have 47 bits.
    static let addressMask: UInt64 = 0x7FFF_FFFF_FFFF
    static let firstAddress: UInt64 = 0x1_0000_0000
    /// Bit 55 chooses between a program and the system; signing leaves it alone.
    static let systemBit: UInt64 = 1 << 55

    static func isFloat(_ bits: UInt32) -> Bool { floats.contains(Float(bitPattern: bits).magnitude) }
    static func isDouble(_ bits: UInt64) -> Bool { doubles.contains(Double(bitPattern: bits).magnitude) }

    /// Worth a question. Programs made for other systems do use the first 4 GiB, the first 64 KiB nobody.
    static func isAsked(_ value: UInt64) -> Bool { value & systemBit == 0 && value & addressMask >= 0x1_0000 }

    /// Without an answer: no signing bits, and not two small numbers side by side.
    static func isAddress(_ value: UInt64) -> Bool {
        value >= firstAddress && value <= addressMask && UInt32(truncatingIfNeeded: value) >= 0x1_0000
    }

    /// Digits behind the point, 4 for more than three.
    static func digits(_ value: Double) -> Int {
        var scaled = value
        for count in 0..<4 {
            if scaled == scaled.rounded() { return count }
            scaled *= 10
        }
        return 4
    }

    /// Eight signs from blank to tilde at once.
    static func areLetters(_ word: UInt64) -> Bool {
        let high: UInt64 = 0x8080_8080_8080_8080
        guard word & high == 0 else { return false }
        // Every byte is below 128, so no sum carries into the next one.
        return (word + 0x6060_6060_6060_6060) & high == high && (word + 0x0101_0101_0101_0101) & high == 0
    }
}

private struct StructureGuesser {
    struct Tally {
        var filled = 0
        var empty = 0
    }

    /// The letters found last in one object. Every place inside ends at the same end, so nothing is read twice.
    struct Run {
        var start = 0
        var end = 0
    }

    let data, gone, used: StructureBytes
    let stride, length, objects: Int
    let start: Int64
    /// Of the first byte behind a multiple of 8.
    let shift: Int

    private(set) var found: [StructureGuess] = []
    private var pointers: [(at: Int, tally: Tally)] = []
    private var nextPointer = 0
    /// The answer; nil: not known.
    private var leads: Set<UInt64>?
    private var runs: [Run], wideRuns: [Run]
    /// No field of the structure lies between here and there.
    private var freeEnd = 0

    init(data: StructureBytes, gone: StructureBytes, used: StructureBytes, stride: Int, length: Int,
         objects: Int, start: Int64, shift: Int) {
        (self.data, self.gone, self.used) = (data, gone, used)
        (self.stride, self.length, self.objects, self.start, self.shift) = (stride, length, objects, start, shift)
        runs = Array(repeating: Run(), count: objects)
        wideRuns = runs
    }

    // MARK: Looking at one place in all objects

    private func isFree8(_ at: Int) -> Bool { at + 8 <= length && used.eight(at) == 0 }

    /// Nil when one object with something there fails the test. Objects with a missing piece there have no vote.
    private func every8(_ at: Int, _ test: (UInt64) -> Bool) -> Tally? {
        var tally = Tally(), place = at
        for _ in 0..<objects {
            if gone.eight(place) == 0 {
                let value = data.eight(place)
                if value == 0 { tally.empty += 1 } else if test(value) { tally.filled += 1 } else { return nil }
            }
            place += stride
        }
        return tally
    }

    private func every4(_ at: Int, _ test: (UInt32) -> Bool) -> Tally? {
        var tally = Tally(), place = at
        for _ in 0..<objects {
            if gone.four(place) == 0 {
                let value = data.four(place)
                if value == 0 { tally.empty += 1 } else if test(value) { tally.filled += 1 } else { return nil }
            }
            place += stride
        }
        return tally
    }

    // MARK: Pointers

    /// Goes over all places once and asks once. Multiples of 8 come first; between them a pointer needs a clean number.
    mutating func findPointers(_ readable: (([UInt64]) -> Set<UInt64>?)?) {
        guard let readable else { return }
        var last: UInt64 = 0
        var numbers: [UInt64] = [], seen: Set<UInt64> = [], even: [(at: Int, tally: Tally)] = [], odd = even
        var at = (4 - shift & 3) & 3
        while at + 8 <= length {
            defer { at += 4 }
            guard isFree8(at) else { continue }
            let isEven = (shift + at) & 7 == 0
            // A small number beside a pointer in another object is no pointer, but it tells that the two do not agree.
            guard let tally = every8(at, { value in
                isEven ? value < 0x1_0000 || StructurePlausible.isAsked(value) : StructurePlausible.isAddress(value)
            }), tally.filled > 0 else { continue }
            var isAsked = false
            for object in 0..<objects where gone.eight(object * stride + at) == 0 {
                let value = data.eight(object * stride + at)
                guard StructurePlausible.isAsked(value) else { continue }
                isAsked = true
                let number = value & StructurePlausible.addressMask
                // Often the same in one object after the other.
                if number == last { continue }
                last = number
                if seen.insert(number).inserted { numbers.append(number) }
            }
            guard isAsked else { continue }
            if isEven { even.append((at, tally)) } else { odd.append((at, tally)) }
        }
        guard !numbers.isEmpty else { leads = []; return }
        guard let answer = readable(numbers) else { return }
        leads = answer
        pointers = even.filter { every8($0.at, isLeading) != nil }
        let taken = Set(pointers.map(\.at))
        for place in odd where !taken.contains(place.at - 4) && !taken.contains(place.at + 4) {
            // Two of these cannot follow each other 4 bytes apart either.
            if let last = pointers.last, last.at + 4 == place.at { continue }
            if every8(place.at, isLeading) != nil { pointers.append(place) }
        }
        pointers.sort { $0.at < $1.at }
    }

    private func isLeading(_ value: UInt64) -> Bool {
        StructurePlausible.isAsked(value) && leads?.contains(value & StructurePlausible.addressMask) == true
    }

    // MARK: One pass

    mutating func run() {
        var at = 0
        while at < length {
            if used[at] != 0 { at += 1; continue }
            while nextPointer < pointers.count, pointers[nextPointer].at < at { nextPointer += 1 }
            at = next(at)
        }
    }

    /// Adds what lies at `at` and gives the place behind it.
    private mutating func next(_ at: Int) -> Int {
        guard (shift + at) & 3 == 0, at + 4 <= length, used.four(at) == 0 else { return rest(at) }
        let pointer = nextPointer < pointers.count ? pointers[nextPointer] : nil
        if let pointer, pointer.at == at {
            return add(.pointer(nil), at, .readable, .sure, pointer.tally)
        }
        if at >= freeEnd {
            freeEnd = at
            while freeEnd < length, used[freeEnd] == 0 { freeEnd += 1 }
        }
        let end = min(freeEnd, pointer?.at ?? length)
        if let behind = text(at, end) ?? wideText(at, end) { return behind }
        if (shift + at) & 7 == 0, at + 8 <= end, let behind = eight(at) { return behind }
        return four(at)
    }

    /// Up to the next multiple of 4, the end or a field.
    private mutating func rest(_ at: Int) -> Int {
        var end = at + 1
        while end < length, (shift + end) & 3 != 0, used[end] == 0 { end += 1 }
        var tally = Tally()
        for object in 0..<objects {
            let row = object * stride
            guard !(at..<end).contains(where: { gone[row + $0] != 0 }) else { continue }
            if (at..<end).contains(where: { data[row + $0] != 0 }) { tally.filled += 1 } else { tally.empty += 1 }
        }
        if tally.filled + tally.empty == 0 { return add(.bytes(end - at), at, .unreadable, .unsure, tally) }
        return add(end - at == 1 ? .value(.uint8) : .bytes(end - at), at, .rest, .unsure, tally)
    }

    private mutating func eight(_ at: Int) -> Int? {
        // Nil when any object has something there.
        if let zero = every8(at, { _ in false }) {
            return zero.empty == 0 ? nil : add(.bytes(8), at, .zero, .unsure, zero)
        }
        if leads == nil, let tally = every8(at, StructurePlausible.isAddress) {
            return add(.pointer(nil), at, .address, tally.filled > 1 ? .likely : .unsure, tally)
        }
        if isMixedWithPointers(at) {
            return add(.value(.uint64), at, .mixed, .unsure, every8(at) { _ in true } ?? Tally(), show: .hex)
        }
        // Below zero the upper half is full of ones; as two numbers of 4 it would tell nothing.
        var isBelowZero = false
        if let tally = every8(at, { value in
            let whole = Int64(bitPattern: value)
            if whole < 0 { isBelowZero = true }
            return whole.magnitude <= StructurePlausible.small
        }), isBelowZero {
            return add(.value(.int64), at, .small, tally.filled > 1 ? .sure : .likely, tally)
        }
        guard let tally = every8(at, StructurePlausible.isDouble) else { return nil }
        guard let isCertain = isDoubleNotTwoFloats(at) else { return nil }
        return add(.value(.double), at, .decimal, decimalCertainty(tally, isRound: isCertain), tally)
    }

    /// An address in one object, and in another a number that is none.
    private func isMixedWithPointers(_ at: Int) -> Bool {
        var leading = false, other = false
        for object in 0..<objects where gone.eight(object * stride + at) == 0 {
            let value = data.eight(object * stride + at)
            if value == 0 { continue }
            if leads == nil ? StructurePlausible.isAddress(value) : isLeading(value) {
                leading = true
            } else if leads != nil || value < StructurePlausible.firstAddress {
                other = true
            }
        }
        return leading && other
    }

    /// The upper half of a usual double is a usual float too. Nil: two floats. False: it could be both.
    private func isDoubleNotTwoFloats(_ at: Int) -> Bool? {
        func isHalf(_ bits: UInt32) -> Bool { bits & 0x7FFF_FFFF == 0 || StructurePlausible.isFloat(bits) }
        guard every8(at, { isHalf(UInt32(truncatingIfNeeded: $0)) && isHalf(UInt32(truncatingIfNeeded: $0 >> 32)) }) != nil else {
            return true
        }
        // The lower half of a double is 0 or anything at all, seldom a usual float.
        guard every8(at, { UInt32(truncatingIfNeeded: $0) == 0 }) != nil else { return nil }
        // Only the upper half is filled: what people type has few digits behind the point.
        var digits = 0, halfDigits = 0, highest = 0.0
        _ = every8(at) { value in
            let whole = Double(bitPattern: value)
            digits = max(digits, StructurePlausible.digits(whole))
            halfDigits = max(halfDigits, StructurePlausible.digits(Double(Float(bitPattern: UInt32(truncatingIfNeeded: value >> 32)))))
            highest = max(highest, whole.magnitude)
            return true
        }
        if digits != halfDigits { return digits < halfDigits ? true : nil }
        return digits == 4 || highest > 100_000 || isBehindFloat(at) ? nil : false
    }

    private func isBehindFloat(_ at: Int) -> Bool {
        guard let last = found.last?.field, last.type == .value(.float) else { return false }
        return last.offset + 4 == start + Int64(at)
    }

    private func decimalCertainty(_ tally: Tally, isRound: Bool) -> StructureGuess.Certainty {
        // One chance number in eight looks like a float, three at the same place hardly ever.
        tally.filled > 2 ? .sure : tally.filled > 1 || isRound ? .likely : .unsure
    }

    private mutating func four(_ at: Int) -> Int {
        guard let all = every4(at, { _ in true }), all.filled > 0 else {
            let zero = every4(at) { _ in true } ?? Tally()
            if zero.empty == 0 { return add(.bytes(4), at, .unreadable, .unsure, zero) }
            return add(.value(.int32), at, .zero, .unsure, zero)
        }
        // A zero may carry a sign, but does not make a decimal by itself.
        var decimals = 0, digits = 0, isDecimal = true
        _ = every4(at) { bits in
            guard StructurePlausible.isFloat(bits) else {
                if bits != 0x8000_0000 { isDecimal = false }
                return true
            }
            decimals += 1
            digits = max(digits, StructurePlausible.digits(Double(Float(bitPattern: bits))))
            return true
        }
        if isDecimal, decimals > 0 { return add(.value(.float), at, .decimal, decimalCertainty(all, isRound: digits < 4), all) }

        // Rows of shorter numbers: every one filled and small, which one number of 4 bytes hardly ever shows.
        if every4(at, { $0 & 0xE0E0_E0E0 == 0 && ($0 &+ 0x7F7F_7F7F) & 0x8080_8080 == 0x8080_8080 }) != nil {
            for step in 0..<4 { _ = add(.value(.uint8), at + step, .small, .unsure, all) }
            return at + 4
        }
        if every4(at, { value in (1...1_000).contains(value & 0xFFFF) && (1...1_000).contains(value >> 16) }) != nil {
            for step in 0..<2 { _ = add(.value(.int16), at + step * 2, .small, .unsure, all) }
            return at + 4
        }
        if every4(at, { Int32(bitPattern: $0).magnitude <= StructurePlausible.small }) != nil {
            return add(.value(.int32), at, .small, all.filled > 1 ? .sure : .likely, all)
        }
        let isHigh = every4(at) { $0 < 0x8000_0000 || Int32(bitPattern: $0).magnitude <= StructurePlausible.small } == nil
        return add(.value(isHigh ? .uint32 : .int32), at, decimals > 0 ? .mixed : .number, .unsure, all,
                   show: isHigh ? .hex : .usual)
    }

    // MARK: Texts

    /// From `at` on, in every object that has something there; at least one has four letters or more.
    private mutating func text(_ at: Int, _ end: Int) -> Int? {
        fit(at, end, unit: 1) { guesser, object in guesser.textEnd(object, at) }
    }

    private mutating func wideText(_ at: Int, _ end: Int) -> Int? {
        fit(at, end, unit: 2) { guesser, object in guesser.wideEnd(object, at) }
    }

    private mutating func fit(_ at: Int, _ end: Int, unit: Int, _ letters: (inout Self, Int) -> Int) -> Int? {
        var tally = Tally(), longest = 0, reach = at
        for object in 0..<objects {
            let row = object * stride
            guard gone.four(row + at) == 0 else { continue }
            if data.four(row + at) == 0 { tally.empty += 1; continue }
            let full = letters(&self, object), stop = min(full, end - (end - at) % unit)
            let count = (stop - at) / unit
            guard count > 0 else { return nil }
            // It ends with a 0, or where nobody can look any further. Anything else needs more letters to be believed.
            let isCut = stop + unit > length || (0..<unit).contains { gone[row + stop + $0] != 0 }
            let isEnded = !isCut && stop + unit <= end && (0..<unit).allSatisfy { data[row + stop + $0] == 0 }
            guard isEnded || count >= (isCut ? 4 : 8) else { return nil }
            if count >= 4 {
                guard isMostlyWords(row + at, min(count, 8), unit) else { return nil }
                // Not known where numbers lead: an address can have four letters and a 0 in its lower bytes.
                if leads == nil, at + 8 <= end, stop < at + 8, StructurePlausible.isAddress(data.eight(row + at)),
                   (stop..<at + 8).contains(where: { data[row + $0] != 0 }) { return nil }
            }
            tally.filled += 1
            longest = max(longest, count)
            reach = max(reach, isEnded ? stop + unit : stop)
        }
        guard longest >= 4 else { return nil }
        // Zeros up to the next multiple of 4 belong to it.
        let even = min(end, reach + (4 - (shift + reach) & 3) & 3)
        if even > reach, (even - at) % unit == 0, (0..<objects).allSatisfy({ object in
            (reach..<even).allSatisfy { data[object * stride + $0] == 0 }
        }) { reach = even }
        let certainty: StructureGuess.Certainty = longest >= 8 || tally.filled > 1 ? .sure : .likely
        return add(unit == 1 ? .text(reach - at) : .wideText(reach - at), at, .letters, certainty, tally)
    }

    /// Half of the first signs are letters, digits or blanks, or no plain ASCII.
    private func isMostlyWords(_ place: Int, _ count: Int, _ unit: Int) -> Bool {
        var words = 0
        for step in 0..<count {
            let sign = data[place + step * unit]
            let isWide = unit == 2 && data[place + step * unit + 1] != 0
            switch sign {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x20, 0x80...: words += 1
            default: if isWide { words += 1 }
            }
        }
        return words * 2 >= count
    }

    /// Behind the last sign of the UTF-8 text at `at`; `at` when there is none.
    private mutating func textEnd(_ object: Int, _ at: Int) -> Int {
        let row = object * stride
        // Not from the middle of a sign.
        guard data[row + at] & 0xC0 != 0x80 else { return at }
        if runs[object].start <= at, at < runs[object].end { return runs[object].end }
        var end = at
        while end < length {
            if end + 8 <= length, data.isEven(row + end), gone.eight(row + end) == 0,
               StructurePlausible.areLetters(data.eight(row + end)) {
                end += 8
                continue
            }
            let size = signSize(row + end, end > at)
            guard size > 0, end + size <= length, !(0..<size).contains(where: { gone[row + end + $0] != 0 }) else { break }
            end += size
        }
        runs[object] = Run(start: at, end: end)
        return end
    }

    /// Bytes of the sign there, 0 for none. The eight bytes behind the end are zeros, so it never reaches too far.
    private func signSize(_ place: Int, _ isInside: Bool) -> Int {
        let lead = data[place], second = data[place + 1]
        func isMore(_ step: Int) -> Bool { data[place + step] & 0xC0 == 0x80 }
        switch lead {
        case 0x20...0x7E: return 1
        case 0x09, 0x0A, 0x0D: return isInside ? 1 : 0
        // Two bytes from C2 A0 on: before that are control signs.
        case 0xC2: return second >= 0xA0 && isMore(1) ? 2 : 0
        case 0xC3...0xDF: return isMore(1) ? 2 : 0
        case 0xE0...0xEF:
            guard isMore(1), isMore(2), lead != 0xE0 || second >= 0xA0, lead != 0xED || second < 0xA0 else { return 0 }
            return 3
        case 0xF0...0xF4:
            guard isMore(1), isMore(2), isMore(3), lead != 0xF0 || second >= 0x90, lead != 0xF4 || second < 0x90 else { return 0 }
            return 4
        default: return 0
        }
    }

    /// The same for two bytes a sign. The first four must be of western alphabets: beyond them every number is some sign.
    private mutating func wideEnd(_ object: Int, _ at: Int) -> Int {
        let row = object * stride
        let run = wideRuns[object]
        guard isWestern(data.two(row + at)) else { return at }
        if run.start <= at, at < run.end, (at - run.start) & 1 == 0 { return run.end }
        var end = at
        while end + 2 <= length, gone.two(row + end) == 0 {
            let sign = data.two(row + end)
            if isWestern(sign) { end += 2; continue }
            guard end - at >= 8 else { break }
            switch sign {
            case 0x09, 0x0A, 0x0D, 0x250...0xD7FF, 0xE000...0xFFFD: end += 2
            case 0xD800...0xDBFF:
                guard end + 4 <= length, gone.two(row + end + 2) == 0,
                      (0xDC00...0xDFFF).contains(data.two(row + end + 2)) else { return keep(object, at, end) }
                end += 4
            default: return keep(object, at, end)
            }
        }
        return keep(object, at, end)
    }

    private mutating func keep(_ object: Int, _ at: Int, _ end: Int) -> Int {
        wideRuns[object] = Run(start: at, end: end)
        return end
    }

    private func isWestern(_ sign: UInt16) -> Bool { (0x20...0x7E).contains(sign) || (0xA0...0x24F).contains(sign) }

    // MARK: Adding

    /// Bytes that tell nothing become one row with those before them.
    private mutating func add(_ type: StructureType, _ at: Int, _ reason: StructureGuess.Reason,
                              _ certainty: StructureGuess.Certainty, _ tally: Tally, show: KeptShow = .usual) -> Int {
        // Inside the length, and the last byte of that has an offset.
        let offset = start + Int64(at)
        func made(_ type: StructureType, _ offset: Int64) -> StructureGuess {
            StructureGuess(field: StructureField(offset: offset, type: type, show: show), reason: reason, certainty: certainty,
                           filled: tally.filled, empty: tally.empty, objects: objects)
        }
        if case .bytes(let count) = type, let last = found.last, case .bytes(let before) = last.field.type,
           last.reason == reason, last.filled == tally.filled, last.empty == tally.empty,
           Int(last.field.offset - start) + before == at {
            found[found.count - 1] = made(.bytes(before + count), last.field.offset)
        } else {
            found.append(made(type, offset))
        }
        return at + type.size
    }
}
