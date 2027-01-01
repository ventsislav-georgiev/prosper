import Foundation
import InstructionCore
import ProcessMemoryCore

/// The library a place is looked for in, as it is now: only its own code, the sections with instructions of `__TEXT`.
public struct CodeLibrary: Equatable, Sendable, PointerMapPrivate {
    public let library: PlaceLibrary
    public let build: UUID?
    /// Nil for one whose code is not read here.
    public let processor: InstructionProcessor?
    /// Where its first byte lies.
    public let start: UInt64
    /// By address; no two share a byte.
    public let code: [Range<UInt64>]

    public init(library: PlaceLibrary, build: UUID?, processor: InstructionProcessor?, start: UInt64, code: [Range<UInt64>]) {
        (self.library, self.build, self.processor, self.start) = (library, build, processor, start)
        var own: [Range<UInt64>] = []
        // A file may name a piece twice: a place in it would count as two.
        for one in code.sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = own.last, one.lowerBound < last.upperBound {
                own[own.count - 1] = last.lowerBound..<max(last.upperBound, one.upperBound)
            } else if !one.isEmpty {
                own.append(one)
            }
        }
        self.code = own
    }

    public init(_ module: ProgramModule, as library: PlaceLibrary) {
        let processor: InstructionProcessor? = switch module.processor {
        case .arm64: .arm64
        case .arm64e: .arm64e
        case .x86_64: .x86_64
        case .other, nil: nil
        }
        let code = module.segments.filter { $0.name == "__TEXT" }.flatMap(\.sections).filter(\.isCode).compactMap { section -> Range<UInt64>? in
            let (end, isOver) = section.address.addingReportingOverflow(section.size)
            return isOver ? nil : section.address..<end
        }
        self.init(library: library, build: module.buildID, processor: processor, start: module.header, code: code)
    }

    func section(at address: UInt64) -> Range<UInt64>? { code.first { $0.contains(address) } }
}

/// Goes through all code of a library once, piece by piece.
struct CodeWalk {
    enum Stop: Error { case stopped, unread }

    static let piece = 1 << 20

    let library: CodeLibrary
    let memory: any ImageSource
    let isStopped: () -> Bool
    /// From 0 to 1.
    let progress: (Double) -> Void

    /// `body` gets a piece with up to `before` and `after` bytes more of the same section on its sides, the part of it in which
    /// a hit may begin, and the address of its first byte. So each hit lies whole in one piece and begins in one only.
    /// It gives back whether to go on.
    func pieces(before: Int, after: Int, _ body: (UnsafeRawBufferPointer, Range<Int>, UInt64) -> Bool) throws(Stop) {
        let all = library.code.reduce(0.0) { $0 + Double($1.upperBound - $1.lowerBound) }
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: before + Self.piece + after, alignment: 16)
        defer { room.deallocate() }
        var done = 0.0
        for section in library.code {
            var at = section.lowerBound
            while at < section.upperBound {
                if isStopped() { throw .stopped }
                let end = at + min(UInt64(Self.piece), section.upperBound - at)
                let from = at - min(UInt64(before), at - section.lowerBound), to = end + min(UInt64(after), section.upperBound - end)
                let bytes = UnsafeMutableRawBufferPointer(rebasing: room[..<Int(to - from)])
                guard (try? memory.read(from, into: bytes)) == bytes.count else { throw .unread }
                let isMore = body(UnsafeRawBufferPointer(bytes), Int(at - from)..<Int(end - from), from)
                done += Double(end - at)
                progress(done / all)
                if !isMore { return }
                at = end
            }
        }
    }
}
