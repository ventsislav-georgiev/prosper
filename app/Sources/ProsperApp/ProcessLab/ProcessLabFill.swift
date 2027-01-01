import Foundation
import ProcessMemoryCore

/// #3532: one range of the opened program, filled with the same few bytes again and again.
@MainActor
final class ProcessLabFill: ProcessLabLargeWrite {
    static let title = "Fill Memory\u{2026}", hint = "Writes the same bytes again and again into a range of the program"

    @Published var from = "" { didSet { if from != oldValue { refresh() } } }
    /// The last byte belongs to it.
    @Published var to = "" { didSet { if to != oldValue { refresh() } } }
    /// What with.
    @Published var with = "00" { didSet { if with != oldValue { refresh() } } }
    @Published var isText = false { didSet { if isText != oldValue { refresh() } } }
    @Published private(set) var refused: String?
    private(set) var range: ClosedRange<UInt64>?, pattern: [UInt8] = []
    /// Bytes of a page of this Mac.
    var page = UInt64(getpagesize())

    func begin(_ range: ClosedRange<UInt64>) {
        (from, to) = (ProcessLabFiles.hex(range.lowerBound), ProcessLabFiles.hex(range.upperBound))
        begin()
    }

    override var wrong: String? { refused }

    override func refresh() {
        guard phase == .form else { return }
        (range, pattern, refused) = (nil, [], nil)
        defer { if range == nil { compare([]) } }
        let low: UInt64, high: UInt64
        do { (low, high) = (try address(from, "From").get(), try address(to, "To").get()) } catch { return refused = error.words }
        guard low <= high else { return refused = "To is before From." }
        guard let bytes = typed() else { return }
        guard let regions else { return }
        if let why = Self.refusal(low...high, regions, crosses: false) { return refused = why }
        (range, pattern) = (low...high, bytes)
        compare([ProcessLabTarget(id: 0, range: low...high, new: .again(bytes))])
    }

    private func typed() -> [UInt8]? {
        if isText {
            guard with.utf8.count <= SeenBytes.limit else { refused = "This text is too long."; return nil }
            guard !with.isEmpty else { refused = "Type a text to fill with."; return nil }
            return Array(with.utf8)
        }
        do throws(BytePasteFault) {
            let all = try ByteCopy.bytes(hex: with), bytes = all.compactMap { $0 }
            guard bytes.count == all.count else { refused = "Each byte needs two digits from 0 to 9 and A to F."; return nil }
            return bytes
        } catch {
            refused = switch error {
            case .empty: "Type at least one byte to fill with."
            case .word(let place): "Word \(number(UInt64(place))) is no byte. A byte is two digits from 0 to 9 and A to F."
            case .tooLong: "These are too many bytes."
            }
            return nil
        }
    }

    /// Of the whole range. It lies in one region, so it is counted.
    var count: UInt64 { range.map { $0.upperBound - $0.lowerBound + 1 } ?? 0 }

    /// The last repeat does not fit whole.
    var cut: String? {
        guard range != nil, !pattern.isEmpty else { return nil }
        let size = UInt64(pattern.count), rest = count % size
        if rest == 0 { return nil }
        return count < size ? "Only the first \(number(rest)) of these \(number(size)) bytes \(rest == 1 ? "fits" : "fit")." : "The last repeat is cut: \(number(rest)) of its \(number(size)) bytes \(rest == 1 ? "fits" : "fit")."
    }
    /// More than a page: how much it is, and where.
    var large: String? {
        guard let range, count > page, let region = regions?.region(at: range.lowerBound) else { return nil }
        let row = ProcessLabRegionList.of([region], isWhole: true, nil).rows.first
        return "This fills \(number(count)) bytes (\(size(count))) of the region \(row?.kind ?? ""), \(ProcessLabFiles.hex(region.memory.start)) to \(ProcessLabFiles.hex(ProcessLabRegion.last(region.memory.start, region.memory.size)))."
    }
    var heldWords: String? { range.flatMap { held($0) } }

    var sum: String {
        if !isOpen { return Self.gone }
        if let why = refused ?? fault ?? found[0]?.wrong { return why }
        if regions == nil { return "Reading\u{2026}" }
        if isTooMuch { return tooMuch }
        if isWaiting { return Self.waits }
        if !isCompared { return "Comparing: \(size(looked)) of \(size(count))" }
        return differs == 0 ? Self.same : "Will be written: \(bytes(differs)) that differ\(differs == 1 ? "s" : "") from what lies there now."
    }

    override func start() { write(.filled) }
}

extension ProcessLabFill {
    static func live(_ range: ClosedRange<UInt64>, _ lab: ProcessLabModel) -> ProcessLabFill {
        let model = ProcessLabFill(lab.session, hand: lab.hand, libraries: { [weak lab] in lab?.libraries }, source: { $0.byteSource.map(ProcessLabBytesSource.init) })
        model.announce = { ProcessListSaver.shared.announce($0) }
        model.begin(range)
        return model
    }
}
