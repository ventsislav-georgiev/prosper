import Foundation

/// #3385: what a scan looks for: a number of one type, a text, or bytes with gaps.
public enum ScanSubject: Equatable, Hashable, Sendable {
    case number(ValueType)
    case text, bytes
    /// #3435: a number as each of the types at once.
    case allNumbers
    case bits
    /// Several values near each other.
    case together

    public var isNumber: Bool { if case .number = self { true } else { false } }
}

/// How a text lies in memory. A hit of a text says which.
public enum TextForm: String, CaseIterable, Sendable {
    case utf8
    /// The low byte first, as programs of this Mac keep it.
    case utf16

    func bytes(_ scalar: Unicode.Scalar) -> [UInt8] {
        switch self {
        case .utf8: Array(UTF8.encode(scalar)!)
        case .utf16: UTF16.encode(scalar)!.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
        }
    }

    /// Broken parts come as U+FFFD.
    func text(_ bytes: [UInt8]) -> String {
        switch self {
        case .utf8: String(decoding: bytes, as: UTF8.self)
        case .utf16:
            String(decoding: stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 },
                   as: UTF16.self)
        }
    }
}

/// Why a typed text or byte pattern cannot be looked for.
public enum PatternRefusal: Error, Equatable, Sendable {
    case empty
    /// Longer than `ScanPattern.longestText` characters or `ScanPattern.longestBytes` bytes.
    case tooLong(limit: Int)
    /// This character stands for no half of a byte. The first character is number 1.
    case notHex(Character, at: Int)
    /// This character stands for no bit.
    case notBit(Character, at: Int)
    /// Only one half of a byte stands here.
    case halfByte(at: Int)
    /// It would be found everywhere.
    case onlyGaps
}

/// A row of bytes to find: fixed ones, halves, gaps, and letters that may be large or small.
package struct ScanPattern: Equatable, Sendable {
    static let longestText = 256
    static let longestBytes = 256
    /// The longest text, with four bytes for each character in either form.
    static let mostBytes = 1024

    package let count: Int
    /// One or more ways to write it, `count` bytes each, one behind the other. Bits outside of `masks` are 0.
    private let ways: [UInt8]
    /// Which bits of each byte count.
    private let masks: [UInt8]
    /// Where each character starts, and the end: each one may follow another way. Empty when there is one way.
    private let cuts: [Int]
    private let isWhole: Bool
    private let anchor: Anchor

    /// The byte that is looked for first.
    private enum Anchor: Equatable, Sendable {
        case byte(at: Int, UInt8)
        case either(at: Int, UInt8, UInt8)
        case half(at: Int, mask: UInt8, UInt8)
        /// No place of it has only one or two forms: each place is compared.
        case none
    }

    package init(ways: [[UInt8]], masks: [UInt8], cuts: [Int]) {
        count = masks.count
        self.masks = masks
        self.ways = Array(ways.joined())
        self.cuts = ways.count > 1 ? cuts : []
        isWhole = masks.allSatisfy { $0 == 0xFF }
        var best = Anchor.none, cost = Int.max
        for at in masks.indices {
            let bytes = Set(ways.map { $0[at] }).sorted()
            let next: Anchor, price: Int
            switch (masks[at], bytes.count) {
            case (0xFF, 1): (next, price) = (.byte(at: at, bytes[0]), Self.commonness(bytes[0]))
            case (0xFF, 2):
                (next, price) = (.either(at: at, bytes[0], bytes[1]), Self.commonness(bytes[0]) + Self.commonness(bytes[1]))
            // Only when nothing whole is there.
            case (1..., 1): (next, price) = (.half(at: at, mask: masks[at], bytes[0]), 1000)
            default: continue
            }
            if price < cost { (best, cost) = (next, price) }
        }
        anchor = best
    }

    /// A rough guess of how often a byte is met in the memory of a program; higher is more often.
    private static func commonness(_ byte: UInt8) -> Int {
        switch byte {
        case 0: 100
        case 0xFF: 40
        case 1...0x0F, 0x20: 20
        // e t a o i n s r, and the first bytes of letters beyond a to z.
        case 0x65, 0x74, 0x61, 0x6F, 0x69, 0x6E, 0x73, 0x72, 0xC3, 0xD0, 0xD1, 0xE2...0xE9: 10
        case 0x30...0x39, 0x61...0x7A: 6
        default: 3
        }
    }

    // MARK: Typed

    /// The text in this form. With `ignoresCase` a letter fits as typed, small or capital, wherever Unicode has one
    /// letter for the other of the same length in this form: so for Latin with accents, Greek and Cyrillic too, in every
    /// language alike. Not "ß" and "SS", not a letter with its accent as a second sign: that would need a search over
    /// texts of other lengths.
    static func text(_ text: String, _ form: TextForm, ignoresCase: Bool) throws(PatternRefusal) -> ScanPattern {
        let scalars = text.unicodeScalars
        if scalars.isEmpty { throw .empty }
        // Looks at no more than the limit, however long the text is.
        guard scalars.dropFirst(longestText).isEmpty else { throw .tooLong(limit: longestText) }
        var typed: [UInt8] = [], small: [UInt8] = [], capital: [UInt8] = [], cuts: [Int] = []
        for scalar in scalars {
            let own = form.bytes(scalar)
            func other(_ mapped: String) -> [UInt8] {
                guard let one = mapped.unicodeScalars.first, mapped.unicodeScalars.count == 1 else { return own }
                let bytes = form.bytes(one)
                return bytes.count == own.count ? bytes : own
            }
            cuts.append(typed.count)
            typed += own
            guard ignoresCase else { continue }
            small += other(scalar.properties.lowercaseMapping)
            capital += other(scalar.properties.uppercaseMapping)
        }
        cuts.append(typed.count)
        var ways = [typed]
        if ignoresCase { for way in [small, capital] where !ways.contains(way) { ways.append(way) } }
        return ScanPattern(ways: ways, masks: [UInt8](repeating: 0xFF, count: typed.count), cuts: cuts)
    }

    /// Hex with or without spaces between the bytes. "?" is any half, "??" and "*" any byte; so is a "?" that stands
    /// alone between spaces.
    static func bytes(_ text: String) throws(PatternRefusal) -> ScanPattern {
        var bytes: [UInt8] = [], masks: [UInt8] = [], place = 0
        /// The first half of a byte, and where it stands.
        var open: (value: UInt8, mask: UInt8, at: Int)?, isAlone = true
        func close() throws(PatternRefusal) {
            guard let half = open else { return }
            // Alone means: the character before it, if any, was a space or a whole byte.
            guard half.mask == 0, isAlone else { throw .halfByte(at: half.at) }
            bytes.append(0)
            masks.append(0)
            open = nil
        }
        for char in text {
            place += 1
            if char.isWhitespace {
                try close()
                isAlone = true
                continue
            }
            if bytes.count == longestBytes { throw .tooLong(limit: longestBytes) }
            if char == "*" {
                if let half = open { throw .halfByte(at: half.at) }
                bytes.append(0)
                masks.append(0)
                isAlone = false
                continue
            }
            let half: (value: UInt8, mask: UInt8)
            if char == "?" { half = (0, 0) } else {
                guard char.isASCII, let digit = char.hexDigitValue else { throw .notHex(char, at: place) }
                half = (UInt8(digit), 0xF)
            }
            if let first = open {
                bytes.append(first.value << 4 | half.value)
                masks.append(first.mask << 4 | half.mask)
                (open, isAlone) = (nil, false)
            } else {
                open = (half.value, half.mask, place)
            }
        }
        try close()
        if bytes.isEmpty { throw .empty }
        if masks.allSatisfy({ $0 == 0 }) { throw .onlyGaps }
        return ScanPattern(ways: [bytes], masks: masks, cuts: [])
    }

    /// Bytes with gaps, as `bytes` reads them.
    var hex: String {
        zip(ways, masks).map { byte, mask in
            func half(_ shift: UInt8) -> String { mask >> shift & 0xF == 0 ? "?" : String(byte >> shift & 0xF, radix: 16, uppercase: true) }
            return half(4) + half(0)
        }.joined(separator: " ")
    }

    // MARK: Finding

    /// `at` has `count` bytes.
    func fits(_ at: UnsafeRawPointer) -> Bool {
        ways.withUnsafeBufferPointer { ways in
            guard let way = ways.baseAddress else { return false }
            if cuts.isEmpty {
                if isWhole { return memcmp(at, way, count) == 0 }
                for index in 0..<count where at.load(fromByteOffset: index, as: UInt8.self) & masks[index] != way[index] { return false }
                return true
            }
            for (from, to) in zip(cuts, cuts.dropFirst()) {
                var fits = false, start = from
                while !fits, start < ways.count {
                    fits = memcmp(at + from, way + start, to - from) == 0
                    start += count
                }
                if !fits { return false }
            }
            return true
        }
    }

    /// Calls `body` with each place that starts below `starts` and lies whole in `part`, lowest first and once each.
    package func find(in bytes: UnsafeRawBufferPointer, _ part: Range<Int>, starts: Int, _ body: (Int) -> Void) {
        guard let base = bytes.baseAddress else { return }
        // Without the last place itself: up to `end`.
        let end = min(starts, part.upperBound - count + 1)
        /// The next place from `from` on whose byte number `at` is this one; `end` when there is none.
        func next(_ byte: UInt8, _ at: Int, _ from: Int) -> Int {
            guard from < end, let hit = memchr(base + at + from, Int32(byte), end - from) else { return end }
            return UnsafeRawPointer(hit) - (base + at)
        }
        switch anchor {
        case .byte(let at, let byte):
            var place = next(byte, at, part.lowerBound)
            while place < end {
                if fits(base + place) { body(place) }
                place = next(byte, at, place + 1)
            }
        case .either(let at, let one, let two):
            var a = next(one, at, part.lowerBound), b = next(two, at, part.lowerBound)
            while min(a, b) < end {
                let place = min(a, b)
                if fits(base + place) { body(place) }
                if a == place { a = next(one, at, place + 1) } else { b = next(two, at, place + 1) }
            }
        case .half(let at, let mask, let value):
            var place = part.lowerBound
            while place < end {
                if (base + at).load(fromByteOffset: place, as: UInt8.self) & mask == value, fits(base + place) { body(place) }
                place += 1
            }
        case .none:
            var place = part.lowerBound
            while place < end {
                if fits(base + place) { body(place) }
                place += 1
            }
        }
    }
}
