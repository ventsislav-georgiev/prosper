import Foundation
import InstructionCore
import InstructionLines
import ProcessMemoryCore

/// #3481: for which processor the code at an address is, by the file it belongs to.
struct ProcessLabCodeKinds {
    enum Kind: Equatable { case known(InstructionProcessor), loading, untold }

    let modules: ProgramModules?
    /// The list of files cannot be read: nothing is known of any address, and nothing more comes.
    let isUnreadable: Bool
    /// Where segments begin, in order.
    private let starts: [UInt64]

    init(_ modules: ProgramModules? = nil, isUnreadable: Bool = false) {
        (self.modules, self.isUnreadable) = (modules, isUnreadable)
        starts = (modules?.all ?? []).flatMap { one in one.segments.filter { $0.name != "__PAGEZERO" && $0.size > 0 }.map(\.address) }.sorted()
    }

    /// `region`: the one that holds the address. The room between two files in one region goes with them.
    func kind(at address: UInt64, in region: ClosedRange<UInt64>) -> Kind {
        guard let modules else { return isUnreadable ? .untold : .loading }
        if let own = modules.module(at: address) ?? modules.module(at: region.lowerBound) ?? firstStart(in: region).flatMap({ modules.module(at: $0) }) {
            return Self.kind(own.processor)
        }
        // An ARM program holds ARM code alone. One for Intel may run translated, and then has code of both.
        switch modules.main?.processor {
        case .arm64: return .known(.arm64)
        case .arm64e: return .known(.arm64e)
        default: return .untold
        }
    }

    private func firstStart(in region: ClosedRange<UInt64>) -> UInt64? {
        var low = 0, high = starts.count
        while low < high {
            let middle = low + (high - low) / 2
            if starts[middle] < region.lowerBound { low = middle + 1 } else { high = middle }
        }
        return low < starts.count && starts[low] <= region.upperBound ? starts[low] : nil
    }

    private static func kind(_ processor: ImageProcessor?) -> Kind {
        switch processor {
        case .arm64: .known(.arm64)
        case .arm64e: .known(.arm64e)
        case .x86_64: .known(.x86_64)
        case .other, nil: .untold
        }
    }
}

/// #3481: what is known of the program's memory, in small pieces. It reads nothing: it notes what it was asked for and does not have.
final class ProcessLabCodeMemory: CodeMemory {
    /// Bytes of a piece. No page is smaller, so a piece can be read whole or not at all.
    static let piece = 256

    var regions: ByteRegions?
    var kinds = ProcessLabCodeKinds()
    private var pieces: [UInt64: SeenBytes] = [:]
    /// Numbers of the pieces asked for since `begin`: those that are here, and those that are not.
    private(set) var used: Set<UInt64> = [], missing: Set<UInt64> = []

    init() {}
    /// Its own copy: what it reads more stays with it.
    init(_ other: ProcessLabCodeMemory) { (regions, kinds, pieces) = (other.regions, other.kinds, other.pieces) }

    func begin() { (used, missing) = ([], []) }
    /// Lets go of what the last page did not need.
    func dropUnused() { pieces = pieces.filter { used.contains($0.key) } }

    static func spot(_ number: UInt64) -> MemorySpot { MemorySpot(address: number * UInt64(piece), count: piece) }

    /// True: something is there that was not there before, or it is other bytes.
    func take(_ numbers: [UInt64], _ values: [[UInt8]?]) -> Bool {
        var isNew = false
        for (number, value) in zip(numbers, values) {
            let start = number * UInt64(Self.piece)
            let new = value.flatMap { $0.count == Self.piece ? SeenBytes(start: start, bytes: $0.map(Optional.some)) : nil }
                ?? SeenBytes(start: start, bytes: [UInt8?](repeating: nil, count: Self.piece))
            guard pieces[number] != new else { continue }
            pieces[number] = new
            isNew = true
        }
        return isNew
    }

    /// The region of an address that can be read.
    func region(at address: UInt64) -> ClosedRange<UInt64>? {
        guard let one = regions?.region(at: address), one.protection & 1 != 0 else { return nil }
        return one.memory.start...one.memory.start + (one.memory.size - 1)
    }
    /// The processor is not known and will not be.
    func isUntold(_ address: UInt64) -> Bool { region(at: address).map { kinds.kind(at: address, in: $0) == .untold } ?? false }

    func area(at address: UInt64) -> CodeArea {
        guard let regions else { return .loading }
        if let own = region(at: address) {
            // Untold: no line may be made of it. The window says so in its place.
            guard case .known(let processor) = kinds.kind(at: address, in: own) else { return .loading }
            return .readable(own, processor)
        }
        if let shut = regions.region(at: address) { return .hole(shut.memory.start...shut.memory.start + (shut.memory.size - 1)) }
        var low = 0, high = regions.all.count
        while low < high {
            let middle = low + (high - low) / 2
            if regions.all[middle].memory.start <= address { low = middle + 1 } else { high = middle }
        }
        // Behind the last one of a list that is not whole nothing is known.
        if low == regions.all.count, !regions.isWhole { return .loading }
        let from = low > 0 ? regions.all[low - 1].memory.start + regions.all[low - 1].memory.size : 0
        return .hole(from...(low < regions.all.count ? regions.all[low].memory.start - 1 : .max))
    }

    func seen(in range: ClosedRange<UInt64>) -> [SeenBytes] {
        let size = UInt64(Self.piece)
        return (range.lowerBound / size...range.upperBound / size).compactMap { number in
            guard let piece = pieces[number] else {
                missing.insert(number)
                return nil
            }
            used.insert(number)
            return piece
        }
    }
}

/// #3481: the names of the program at one moment, and the person's own ones before them.
struct ProcessLabCodeNames: CodeNames {
    let view: ProgramNamesView?, own: OwnNames

    func name(near address: UInt64) -> CodeName? {
        if own.count > 0, let id = own.names(at: address).first, let name = own[id]?.name, !name.isEmpty { return CodeName(name: name) }
        return view?.names(of: [address]).value.first?.near.map { CodeName(name: $0.name.name, offset: $0.offset) }
    }
    func function(at address: UInt64) -> ClosedRange<UInt64>? {
        guard let found = view?.function(at: address).value, found.upTo > 0 else { return nil }
        let (last, isOver) = found.start.addingReportingOverflow(found.upTo - 1)
        return isOver ? nil : found.start...last
    }
    func functionStart(after address: UInt64) -> UInt64? { view?.function(after: address).value?.start }
    func functionStart(before address: UInt64) -> UInt64? {
        // From the middle of a function its own start comes first.
        if let own = function(at: address), own.lowerBound < address { return own.lowerBound }
        return view?.function(before: address).value?.start
    }

    /// For drawing: a name that stands exactly there.
    func title(at address: UInt64) -> String? {
        guard let found = name(near: address), found.offset == 0, !found.name.isEmpty else { return nil }
        return ImageReadable.shown(ImageReadable.text(found.name))
    }

    /// #3504: the note of the own name of exactly this address, cleaned; its lines stay lines. One whose library has another build now
    /// has no address, so it stands nowhere here.
    func note(at address: UInt64) -> String? {
        guard own.count > 0, let id = own.noteID(at: address), let note = own[id]?.note, !OwnName.isBlank(note) else { return nil }
        return OwnNamesWords.note(note)
    }
    /// All of it in one line.
    static func inOneLine(_ note: String) -> String { note.split(separator: "\n").joined(separator: " ") }
}
