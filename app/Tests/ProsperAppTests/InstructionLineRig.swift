import Foundation
import InstructionCore
@testable import InstructionLines
import ProcessMemoryCore
import XCTest

/// Made-up memory: stretches of bytes, and holes everywhere else.
final class LineMemory: CodeMemory {
    struct Piece {
        var start: UInt64
        var bytes: [UInt8?]
        var processor: InstructionProcessor
        var last: UInt64 { start + UInt64(bytes.count - 1) }
    }

    var pieces: [Piece]
    /// Not here yet.
    var late: [ClosedRange<UInt64>] = []
    private(set) var asked: [ClosedRange<UInt64>] = []

    init(_ pieces: [Piece]) { self.pieces = pieces.sorted { $0.start < $1.start } }

    convenience init(_ bytes: [UInt8?], at start: UInt64 = InstructionReaderTests.start, as processor: InstructionProcessor = .arm64) {
        self.init([Piece(start: start, bytes: bytes, processor: processor)])
    }

    func area(at address: UInt64) -> CodeArea {
        if let own = pieces.first(where: { ($0.start...$0.last).contains(address) }) { return .readable(own.start...own.last, own.processor) }
        let low = pieces.last { $0.last < address }.map { $0.last + 1 } ?? 0
        let high = pieces.first { $0.start > address }.map { $0.start - 1 } ?? .max
        return .hole(low...high)
    }

    func seen(in range: ClosedRange<UInt64>) -> [SeenBytes] {
        asked.append(range)
        var out: [SeenBytes] = []
        for piece in pieces where piece.start <= range.upperBound && piece.last >= range.lowerBound {
            var run: [UInt8?] = [], from: UInt64 = 0
            func flush() {
                if !run.isEmpty { out.append(SeenBytes(start: from, bytes: run)) }
                run = []
            }
            for address in max(piece.start, range.lowerBound)...min(piece.last, range.upperBound) {
                if late.contains(where: { $0.contains(address) }) { flush(); continue }
                if run.isEmpty { from = address }
                run.append(piece.bytes[Int(address - piece.start)])
            }
            flush()
        }
        return out
    }

    func set(_ address: UInt64, _ bytes: [UInt8?]) {
        for (step, byte) in bytes.enumerated() {
            for number in pieces.indices where (pieces[number].start...pieces[number].last).contains(address + UInt64(step)) {
                pieces[number].bytes[Int(address + UInt64(step) - pieces[number].start)] = byte
            }
        }
    }
}

struct LineNames: CodeNames {
    var names: [UInt64: String] = [:]
    var functions: [ClosedRange<UInt64>] = []

    func name(near address: UInt64) -> CodeName? {
        names.keys.filter { $0 <= address && address - $0 < 0x100 }.max().map { CodeName(name: names[$0] ?? "", offset: address - $0) }
    }
    func function(at address: UInt64) -> ClosedRange<UInt64>? { functions.first { $0.contains(address) } }
    func functionStart(after address: UInt64) -> UInt64? { functions.map(\.lowerBound).filter { $0 > address }.min() }
    func functionStart(before address: UInt64) -> UInt64? { functions.map(\.lowerBound).filter { $0 < address }.max() }
}

enum LineRig {
    static let start = InstructionReaderTests.start
    static let nop: UInt32 = 0xd503_201f

    static func arm(_ words: [UInt32]) -> [UInt8] { words.flatMap { InstructionReaderTests.arm($0) } }
    static func number(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> (UInt64($0) * 8)) } }

    /// Side by side, each with its own length; where is said by the caller's line.
    static func check(_ lines: [CodeLine], file: StaticString = #filePath, line: UInt = #line) {
        for (one, next) in zip(lines, lines.dropFirst()) where one.last == .max || one.last + 1 != next.address {
            XCTFail("a gap or an overlap behind \(String(one.address, radix: 16))", file: file, line: line)
            return
        }
        for one in lines where one.kind != .hole && (one.bytes.isEmpty || one.last != one.address + (UInt64(one.bytes.count) - 1)) {
            XCTFail("the length of \(String(one.address, radix: 16))", file: file, line: line)
            return
        }
    }
}
