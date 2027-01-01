import Foundation
import InstructionCore
import ProcessMemoryCore

public enum CodeFindRefusal: Error, Equatable, Sendable {
    case empty
    /// The number of the line, from 1.
    case emptyLine(Int), fitsAll(Int), tooLong(Int)
    case tooManyLines
}

/// #3525: one to eight lines of text, each for one instruction as the code window shows it: `*` any run, `?` one character, `^` and `$`
/// its start and its end. Neither case nor the number of blanks counts.
public struct CodeFindText: Sendable, PointerMapPrivate {
    public static let mostLines = 8, longest = 256

    /// One bit for each number of characters that fit so far. All of them go on at once, so a line is gone through once, whatever
    /// the signs are.
    struct Line: Sendable {
        /// For each byte, the characters it fits, `width` words each.
        private var fitting: [UInt64]
        /// The places where any run may stand.
        private var staying: [UInt64]
        private let width: Int, count: Int

        /// Nil: it would fit every instruction.
        init?(_ text: String) {
            var signs = text.unicodeScalars.map { $0.properties.isWhitespace ? " " : $0 }[...]
            while signs.first == " " { signs.removeFirst() }
            while signs.last == " " { signs.removeLast() }
            let isStart = signs.first == "^"
            if isStart { signs.removeFirst() }
            let isEnd = signs.last == "$"
            if isEnd { signs.removeLast() }
            var raw = String.UnicodeScalarView()
            raw.append(contentsOf: signs)
            let all = CodeFindText.plain(String(raw).utf8, isAsked: true), own = all.filter { $0 != 0x2A }
            guard !own.isEmpty else { return nil }
            let width = own.count / 64 + 1
            var fitting = [UInt64](repeating: 0, count: 256 * width), staying = [UInt64](repeating: 0, count: width)
            func stay(_ place: Int) { staying[place / 64] |= 1 << UInt64(place % 64) }
            var place = 0
            if !isStart { stay(0) }
            for sign in all {
                if sign == 0x2A { stay(place); continue }
                place += 1
                for byte in sign == 0x3F ? 0...255 : Int(sign)...Int(sign) { fitting[byte * width + place / 64] |= 1 << UInt64(place % 64) }
            }
            if !isEnd { stay(place) }
            (self.fitting, self.staying, self.width, count) = (fitting, staying, width, own.count)
        }

        /// `text` as `plain` makes it.
        func fits(_ text: [UInt8]) -> Bool {
            if width == 1 {
                var now: UInt64 = 1
                for byte in text { now = now << 1 & fitting[Int(byte)] | now & staying[0] }
                return now >> UInt64(count) & 1 == 1
            }
            var now = [UInt64](repeating: 0, count: width)
            now[0] = 1
            for byte in text {
                var carry: UInt64 = 0
                for word in 0..<width {
                    let old = now[word]
                    now[word] = (old << 1 | carry) & fitting[Int(byte) * width + word] | old & staying[word]
                    carry = old >> 63
                }
            }
            return now[count / 64] >> UInt64(count % 64) & 1 == 1
        }
    }

    let lines: [Line]

    public init(_ text: String) throws(CodeFindRefusal) {
        var typed = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        func isBlank(_ line: Substring) -> Bool { line.allSatisfy(\.isWhitespace) }
        while let last = typed.last, isBlank(last) { typed.removeLast() }
        while let first = typed.first, isBlank(first) { typed.removeFirst() }
        guard !typed.isEmpty else { throw .empty }
        guard typed.count <= Self.mostLines else { throw .tooManyLines }
        var lines: [Line] = []
        for (number, line) in typed.enumerated() {
            guard line.utf8.count <= Self.longest else { throw .tooLong(number + 1) }
            guard !isBlank(line) else { throw .emptyLine(number + 1) }
            guard let new = Line(String(line)) else { throw .fitsAll(number + 1) }
            lines.append(new)
        }
        self.lines = lines
    }

    /// Small letters, one blank where there are several, none at the ends, and one behind each comma as the window has it.
    static func plain(_ text: some Sequence<UInt8>, isAsked: Bool = false) -> [UInt8] {
        var out: [UInt8] = [], isBlank = false
        for byte in text {
            if byte == 0x20 || byte == 0x09 { isBlank = true; continue }
            // Any run fits the blank too; one character does not.
            let isRun = isAsked && byte == 0x2A
            if byte != 0x2C, !out.isEmpty, isBlank || out.last == 0x2C && !isRun { out.append(0x20) }
            isBlank = false
            out.append((0x41...0x5A).contains(byte) ? byte | 0x20 : byte)
        }
        return out
    }
    static func plain(_ one: Instruction) -> [UInt8] { plain((one.operands.isEmpty ? one.mnemonic : one.mnemonic + " " + one.operands).utf8) }
}

/// The instructions that were found, one behind the other. Their text is made when it is asked for.
public struct CodeFindHit: Equatable, Sendable, PointerMapPrivate {
    public let address: UInt64
    let bytes: [UInt8], lengths: [UInt8]
    /// Instructions.
    public var count: Int { lengths.count }

    init(_ found: some Collection<Instruction>) {
        address = found.first?.address ?? 0
        bytes = found.flatMap(\.bytes)
        lengths = found.map { UInt8(clamping: $0.length) }
    }

    public func lines(as processor: InstructionProcessor) -> [CodeLine] {
        var out: [CodeLine] = [], from = 0
        for length in lengths {
            let to = min(from + Int(length), bytes.count)
            out += ((try? InstructionReader.read(Array(bytes[from..<to]), at: address &+ UInt64(from), as: processor)) ?? []).map { CodeLine($0) }
            from = to
        }
        return out
    }
}

/// Goes through ranges of memory from their start to their end, piece by piece. A value, and it reads nothing itself: `next` says what
/// it needs, `take` gets it.
public struct CodeFindWalk: Sendable, PointerMapPrivate {
    /// Bytes of one piece.
    public static let piece = 49_152
    public static let most = 100_000

    public let processor: InstructionProcessor
    /// Bytes, those looked through and all.
    public private(set) var done: UInt64 = 0
    public let all: UInt64
    /// Stretches that could not be read.
    public private(set) var unread: Int
    public private(set) var count = 0
    /// There is one more than `most`; nothing more is looked for.
    public private(set) var isFull = false

    private let text: CodeFindText, ranges: [ClosedRange<UInt64>], most: Int, piece: Int
    /// The start of the first function behind an address, where names know it.
    private let function: @Sendable (UInt64) -> UInt64?
    private var place = 0, at: UInt64?
    /// The start of an instruction whose end is in the next piece, and where it stands.
    private var rest: [UInt8] = [], isInHole = false
    /// Bit n: the first n + 1 lines fit the last instructions.
    private var fitting: UInt64 = 0, last: [Instruction] = [], expected: UInt64?

    /// `ranges` in order, none over another; on Intel an instruction begins at each start. `shut`: stretches that are known to be unreadable.
    public init(_ text: CodeFindText, in ranges: [ClosedRange<UInt64>], as processor: InstructionProcessor, shut: Int = 0, most: Int = CodeFindWalk.most,
                piece: Int = CodeFindWalk.piece, function: @escaping @Sendable (UInt64) -> UInt64? = { _ in nil }) {
        (self.text, self.ranges, self.processor, unread, self.most, self.piece, self.function) = (text, ranges, processor, shut, most, min(max(piece, 1), Self.piece), function)
        all = ranges.reduce(0) { sum, one in
            let (size, isOver) = (one.upperBound - one.lowerBound).addingReportingOverflow(1)
            let (new, isMore) = sum.addingReportingOverflow(isOver ? .max : size)
            return isMore ? .max : new
        }
    }

    /// What of `wanted` lies in readable memory, and how many stretches do not. Both in order.
    public static func ranges(_ wanted: [ClosedRange<UInt64>], readable: [ClosedRange<UInt64>]) -> (ranges: [ClosedRange<UInt64>], shut: Int) {
        var out: [ClosedRange<UInt64>] = [], shut = 0, end: UInt64?
        for one in wanted.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            // Of two over each other the first one counts.
            var from = one.lowerBound
            if let end, end >= from {
                guard end < one.upperBound else { continue }
                from = end + 1
            }
            end = one.upperBound
            var open: ClosedRange<UInt64>?, next: UInt64? = from
            for area in readable where area.upperBound >= from && area.lowerBound <= one.upperBound {
                guard let here = next, area.upperBound >= here else { continue }
                let low = max(area.lowerBound, here), high = min(area.upperBound, one.upperBound)
                if low > here {
                    shut += 1
                    if let open { out.append(open) }
                    open = nil
                }
                open = (open?.lowerBound ?? low)...high
                next = high == .max ? nil : high + 1
            }
            if let open { out.append(open) }
            if let next, next <= one.upperBound { shut += 1 }
        }
        return (out, shut)
    }

    /// Nil: it is at the end.
    public var next: ClosedRange<UInt64>? {
        guard !isFull, ranges.indices.contains(place) else { return nil }
        let range = ranges[place], from = at ?? range.lowerBound
        return from...from + min(UInt64(piece - 1), range.upperBound - from)
    }

    /// All of `next`, in parts side by side; one without bytes cannot be read. Nil: `stop` said so, and the walk is of no use any more.
    public mutating func take(_ parts: [(count: Int, bytes: [UInt8]?)], stop: () -> Bool = { false }) -> [CodeFindHit]? {
        guard let range = next else { return [] }
        let end = ranges[place].upperBound
        var found: [CodeFindHit] = [], here = range.lowerBound
        for part in parts where part.count > 0 {
            guard UInt64(part.count - 1) <= range.upperBound - here else { break }
            let last = here + UInt64(part.count - 1)
            do throws(InstructionRefusal) {
                if let bytes = part.bytes, bytes.count == part.count {
                    try read(bytes, at: here, isEnd: last == end, &found, stop)
                    isInHole = false
                } else {
                    // What began before it is cut off there.
                    if !rest.isEmpty { try read([], at: here, isEnd: true, &found, stop) }
                    skip()
                }
            } catch {
                if error == .stopped { return nil }
                skip()
            }
            if isFull { return found }
            guard last < range.upperBound else { break }
            here = last + 1
        }
        done += range.upperBound - range.lowerBound + 1
        if range.upperBound == end { (place, at, rest, isInHole) = (place + 1, nil, [], false) } else { at = range.upperBound + 1 }
        return found
    }

    private mutating func skip() {
        if !isInHole { unread += 1 }
        (isInHole, rest, fitting, last, expected) = (true, [], 0, [], nil)
    }

    private mutating func read(_ new: [UInt8], at start: UInt64, isEnd: Bool, _ found: inout [CodeFindHit], _ stop: () -> Bool) throws(InstructionRefusal) {
        let bytes = rest + new, from = start - UInt64(rest.count), isIntel = processor == .x86_64
        rest = []
        var offset = !isIntel && from % 4 != 0 ? min(Int(4 - from % 4), bytes.count) : 0
        // An instruction that begins behind it may need bytes that are not here yet.
        let sure = isEnd ? bytes.count : isIntel ? bytes.count - (CodeLimits.longest - 1) : bytes.count - (bytes.count - offset) % 4
        while offset < sure {
            let address = from + UInt64(offset)
            var end = isIntel ? bytes.count : sure, isCut = isEnd
            if isIntel, let next = function(address), next > address, next - address < UInt64(end - offset) { (end, isCut) = (offset + Int(next - address), true) }
            for one in try InstructionReader.read(Array(bytes[offset..<end]), at: address, as: processor, stop: stop) {
                if !isCut, offset >= sure { break }
                offset += one.length
                look(at: one, &found)
                if isFull { return }
            }
        }
        rest = Array(bytes[min(offset, bytes.count)...])
    }

    private mutating func look(at one: Instruction, _ found: inout [CodeFindHit]) {
        if one.address != expected { (fitting, last) = (0, []) }
        expected = one.last == .max ? nil : one.last + 1
        let plain = CodeFindText.plain(one), asked = fitting << 1 | 1
        fitting = 0
        for (number, line) in text.lines.enumerated() where asked >> UInt64(number) & 1 == 1 && line.fits(plain) { fitting |= 1 << UInt64(number) }
        last.append(one)
        if last.count > text.lines.count { last.removeFirst() }
        guard fitting >> UInt64(text.lines.count - 1) & 1 == 1 else { return }
        guard count < most else { return isFull = true }
        count += 1
        found.append(CodeFindHit(last))
    }
}

public extension CodeWords {
    static func refusal(_ refusal: CodeFindRefusal) -> String {
        switch refusal {
        case .empty: "Type what to look for, as the code shows it: mov x0, *"
        case .emptyLine(let line): "Line \(line) is empty. A ? alone stands for any instruction."
        case .fitsAll(let line): "Line \(line) fits every instruction. Write more of it, or a ? alone for any instruction."
        case .tooLong(let line): "Line \(line) is too long. A line can have \(CodeFindText.longest) characters."
        case .tooManyLines: "At most \(CodeFindText.mostLines) instructions can be looked for, one in each line."
        }
    }
}
