import Foundation
import InstructionCore
import ProcessMemoryCore

/// What lies around an address.
public enum CodeArea: Equatable, Sendable {
    /// Readable memory, code or data, and the processor its code is for. A program that is translated holds areas of both.
    case readable(ClosedRange<UInt64>, InstructionProcessor)
    /// Nothing can be read here: the whole stretch, up to its readable neighbours.
    case hole(ClosedRange<UInt64>)
    case loading
}

/// Memory as the lines see it. Neither call waits: what is not here yet is `.loading` or left out, and the page is asked for
/// again when it has come.
public protocol CodeMemory {
    func area(at address: UInt64) -> CodeArea
    /// What is known of the range, in any number of pieces. A `nil` byte is a hole; a byte in no piece is still loading.
    /// Never asked for more than `CodeLimits.bytesAtOnce`.
    func seen(in range: ClosedRange<UInt64>) -> [SeenBytes]
}

/// A name and how far behind it an address is. The name as it stands in the file: a stranger's text.
public struct CodeName: Equatable, Sendable, PointerMapPrivate {
    public let name: String
    public let offset: UInt64

    public init(name: String, offset: UInt64 = 0) { (self.name, self.offset) = (name, offset) }
}

/// The names of the program. Without them nothing is guessed.
public protocol CodeNames {
    /// The nearest name at or before the address that may still speak for it.
    func name(near address: UInt64) -> CodeName?
    /// The function an address lies in: its first and its last byte.
    func function(at address: UInt64) -> ClosedRange<UInt64>?
    /// The start of the first function behind the address.
    func functionStart(after address: UInt64) -> UInt64?
    /// The start of the last function that begins before the address.
    func functionStart(before address: UInt64) -> UInt64?
}

public enum CodeLimits {
    /// Asked of the memory in one call.
    public static let bytesAtOnce = 65_536
    public static let linesPerPage = 500
    /// Characters of a hint, and of one name in it.
    public static let hint = 160
    public static let name = 96
    /// Bytes that are looked at for a text in memory.
    public static let textBytes = 96
    /// Lines that keep their place while the view moves about.
    public static let linesKept = 4_096
    /// So far back reading begins on Intel where no start is known.
    public static let wayBack = 1_024
    public static let lanes = 8
    public static let linesCopied = 20_000
    /// The longest instruction of Intel.
    static let longest = 15
}

/// The function steps of the keys.
public enum CodeFunctions {
    public static func function(at address: UInt64, names: (any CodeNames)?) -> ClosedRange<UInt64>? {
        guard let found = names?.function(at: address), found.contains(address) else { return nil }
        return found
    }

    public static func next(after address: UInt64, names: (any CodeNames)?) -> UInt64? {
        guard let found = names?.functionStart(after: address), found > address else { return nil }
        return found
    }

    /// From the middle of a function to its start, from its start to the one before.
    public static func previous(before address: UInt64, names: (any CodeNames)?) -> UInt64? {
        guard let found = names?.functionStart(before: address), found < address else { return nil }
        return found
    }
}

/// The questions of one page to the memory.
struct CodeEye {
    enum Few: Equatable { case bytes([UInt8]), hole, loading }
    enum End { case more, border, loading }
    /// Readable bytes side by side. `end` is what stopped them on the side they were looked for.
    struct Run {
        var start: UInt64
        var bytes: [UInt8]
        var end: End
        var last: UInt64 { start + UInt64(bytes.count - 1) }
    }

    let memory: any CodeMemory
    let names: (any CodeNames)?

    /// Never one that does not hold the address, whatever the memory says.
    func area(_ address: UInt64) -> CodeArea {
        let area = memory.area(at: address)
        switch area {
        case .readable(let range, _), .hole(let range): return range.contains(address) ? area : .hole(address...address)
        case .loading: return .loading
        }
    }

    /// `count` addresses from `address` on, fewer at the end of all addresses.
    static func range(_ address: UInt64, _ count: Int) -> ClosedRange<UInt64> {
        let more = UInt64(min(max(count, 1), CodeLimits.bytesAtOnce) - 1)
        return address...address + min(more, .max - address)
    }

    func look(_ range: ClosedRange<UInt64>) -> [SeenBytes.Byte] {
        let count = Int(min(range.upperBound - range.lowerBound, UInt64(CodeLimits.bytesAtOnce - 1))) + 1
        var out = [SeenBytes.Byte](repeating: .late, count: count)
        for piece in memory.seen(in: range) where !piece.bytes.isEmpty {
            let last = piece.start + UInt64(piece.bytes.count - 1)
            guard piece.start <= range.upperBound, last >= range.lowerBound else { continue }
            let from = max(piece.start, range.lowerBound), to = min(last, range.lowerBound + UInt64(count - 1))
            guard from <= to else { continue }
            let source = Int(from - piece.start), target = Int(from - range.lowerBound)
            for step in 0...Int(to - from) { out[target + step] = piece.bytes[source + step].map(SeenBytes.Byte.value) ?? .hole }
        }
        return out
    }

    /// Readable bytes from the address on, inside of `area`.
    func run(from address: UInt64, most: Int, in area: ClosedRange<UInt64>) -> Run {
        // The line behind the last one of an area is asked for too.
        guard area.contains(address) else { return Run(start: address, bytes: [], end: .border) }
        let wanted = Self.range(address, most), range = address...min(wanted.upperBound, area.upperBound)
        var run = Run(start: address, bytes: [], end: range.upperBound == area.upperBound ? .border : .more)
        for byte in look(range) {
            guard case .value(let value) = byte else {
                run.end = byte == .hole ? .border : .loading
                break
            }
            run.bytes.append(value)
        }
        return run
    }

    /// Readable bytes up to and with the address.
    func run(upTo address: UInt64, most: Int, in area: ClosedRange<UInt64>) -> Run {
        guard area.contains(address) else { return Run(start: address, bytes: [], end: .border) }
        let more = UInt64(min(max(most, 1), CodeLimits.bytesAtOnce) - 1)
        let low = max(address - min(more, address), area.lowerBound)
        var run = Run(start: address, bytes: [], end: low == area.lowerBound ? .border : .more)
        for byte in look(low...address).reversed() {
            guard case .value(let value) = byte else {
                run.end = byte == .hole ? .border : .loading
                break
            }
            run.bytes.append(value)
        }
        run.bytes.reverse()
        if !run.bytes.isEmpty { run.start = address - UInt64(run.bytes.count - 1) }
        return run
    }

    /// The unreadable stretch around an address of a readable area. It is cut at each multiple of `bytesAtOnce`, so that it is
    /// the same from wherever it is looked at.
    func hole(at address: UInt64, in area: ClosedRange<UInt64>) -> ClosedRange<UInt64> {
        let block = UInt64(CodeLimits.bytesAtOnce), start = address - address % block
        let low = max(start, area.lowerBound), high = min(start + (block - 1), area.upperBound)
        let bytes = look(low...high), at = Int(address - low)
        guard bytes.indices.contains(at) else { return address...address }
        var from = at, to = at
        while from > 0, bytes[from - 1] == .hole { from -= 1 }
        while to + 1 < bytes.count, bytes[to + 1] == .hole { to += 1 }
        return low + UInt64(from)...low + UInt64(to)
    }

    /// A few bytes for a hint: all of them or none.
    func few(_ address: UInt64, _ count: Int) -> Few {
        guard count > 0, UInt64(count - 1) <= .max - address else { return .hole }
        var out: [UInt8] = []
        for byte in look(Self.range(address, count)) {
            switch byte {
            case .value(let value): out.append(value)
            case .hole: return .hole
            case .late: return .loading
            }
        }
        return .bytes(out)
    }

    static func number(_ bytes: [UInt8]) -> UInt64 { bytes.prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
}
