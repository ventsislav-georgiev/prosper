import Foundation
import ProcessMemoryCore

/// #3502: what one dot of the picture is. All numbers have their lowest byte first, as the Mac has them.
enum ProcessLabPictureKind: String, CaseIterable, Sendable {
    case grey, rgb565, rgba, bgra, argb, abgr, rgb10, decimal

    /// Bytes of one dot.
    var size: Int { switch self { case .grey: 1; case .rgb565: 2; default: 4 } }
    var hasAlpha: Bool { switch self { case .rgba, .bgra, .argb, .abgr, .rgb10: true; default: false } }
    var title: String {
        switch self {
        case .grey: "1 Byte, Grey"
        case .rgb565: "16 Bits, 5-6-5"
        case .rgba: "32 Bits, RGBA"
        case .bgra: "32 Bits, BGRA"
        case .argb: "32 Bits, ARGB"
        case .abgr: "32 Bits, ABGR"
        case .rgb10: "32 Bits, 10-10-10-2"
        case .decimal: "Decimal, 4 Bytes"
        }
    }
    /// Where red, green, blue and alpha stand among the four bytes.
    var order: (r: Int, g: Int, b: Int, a: Int)? {
        switch self {
        case .rgba: (0, 1, 2, 3)
        case .bgra: (2, 1, 0, 3)
        case .argb: (1, 2, 3, 0)
        case .abgr: (3, 2, 1, 0)
        default: nil
        }
    }
}

/// #3502: how bytes become colours.
struct ProcessLabPictureLook: Equatable, Sendable {
    var kind = ProcessLabPictureKind.rgba, ignoresAlpha = true
    /// A decimal of this value is black, and of that one white.
    var low = 0.0, high = 1.0
    /// What is seen through a transparent dot.
    static let ground: UInt32 = 128

    /// Red, green, blue and alpha, the first in the lowest byte. Never see-through: that is what cannot be read.
    func pixel(_ b0: UInt8, _ b1: UInt8 = 0, _ b2: UInt8 = 0, _ b3: UInt8 = 0) -> UInt32 {
        switch kind {
        case .grey: return Self.grey(UInt32(b0))
        case .rgb565:
            let all = UInt32(b0) | UInt32(b1) << 8
            return mixed((all >> 11) * 255 / 31, (all >> 5 & 63) * 255 / 63, (all & 31) * 255 / 31, 255)
        case .rgba: return mixed(UInt32(b0), UInt32(b1), UInt32(b2), UInt32(b3))
        case .bgra: return mixed(UInt32(b2), UInt32(b1), UInt32(b0), UInt32(b3))
        case .argb: return mixed(UInt32(b1), UInt32(b2), UInt32(b3), UInt32(b0))
        case .abgr: return mixed(UInt32(b3), UInt32(b2), UInt32(b1), UInt32(b0))
        case .rgb10:
            let all = Self.number(b0, b1, b2, b3)
            return mixed((all & 1_023) * 255 / 1_023, (all >> 10 & 1_023) * 255 / 1_023, (all >> 20 & 1_023) * 255 / 1_023, (all >> 30) * 85)
        case .decimal:
            let value = Double(Float(bitPattern: Self.number(b0, b1, b2, b3))), part = low == high ? (value < low ? 0 : 1) : (value - low) / (high - low)
            return Self.grey(part.isNaN ? 0 : UInt32(min(max(part, 0), 1) * 255))
        }
    }
    private static func number(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> UInt32 { UInt32(b0) | UInt32(b1) << 8 | UInt32(b2) << 16 | UInt32(b3) << 24 }
    private static func grey(_ one: UInt32) -> UInt32 { one | one << 8 | one << 16 | 255 << 24 }
    private func mixed(_ r: UInt32, _ g: UInt32, _ b: UInt32, _ a: UInt32) -> UInt32 {
        guard !ignoresAlpha, a < 255 else { return r | g << 8 | b << 16 | 255 << 24 }
        func over(_ one: UInt32) -> UInt32 { (one * a + Self.ground * (255 - a)) / 255 }
        return over(r) | over(g) << 8 | over(b) << 16 | 255 << 24
    }

    /// The line at the foot.
    func words(_ bytes: [UInt8]) -> String {
        guard bytes.count == kind.size, let first = bytes.first else { return "" }
        if let order = kind.order { return "R \(bytes[order.r])  G \(bytes[order.g])  B \(bytes[order.b])  A \(bytes[order.a])" }
        switch kind {
        case .rgb565:
            let all = UInt32(bytes[0]) | UInt32(bytes[1]) << 8
            return "R \(all >> 11)  G \(all >> 5 & 63)  B \(all & 31)"
        case .rgb10:
            let all = Self.number(bytes[0], bytes[1], bytes[2], bytes[3])
            return "R \(all & 1_023)  G \(all >> 10 & 1_023)  B \(all >> 20 & 1_023)  A \(all >> 30)"
        case .decimal: return "\(Float(bitPattern: Self.number(bytes[0], bytes[1], bytes[2], bytes[3])))"
        default: return "\(first)"
        }
    }
}

/// #3502: which byte stands where. Bytes go from left to right and from top to bottom through one region; at `origin` a row begins.
struct ProcessLabPictureLayout: Equatable, Sendable {
    static let least = 4, most = 4_096
    /// Points of one dot.
    static let zooms = [1, 2, 3, 4, 5, 6, 8, 10, 12, 16, 24, 32]

    let span: ClosedRange<UInt64>, origin: UInt64
    /// Bytes of a dot, and dots of a row.
    let size: Int, row: Int

    init(span: ClosedRange<UInt64>, origin: UInt64, size: Int, row: Int) {
        (self.span, self.origin, self.size, self.row) = (span, min(max(origin, span.lowerBound), span.upperBound), size, Self.fitted(row))
    }
    static func fitted(_ row: Int) -> Int { min(max(row, least), most) }

    var rowBytes: Int { row * size }
    /// Bytes of the region.
    var count: Int { Int(min(span.upperBound - span.lowerBound, UInt64(Int.max / 4))) + 1 }
    /// Bytes of the first row that lie before the region.
    var lead: Int { (rowBytes - Int((origin - span.lowerBound) % UInt64(rowBytes))) % rowBytes }
    /// The last one may be a part of a row.
    var rows: Int { (lead + count - 1) / rowBytes + 1 }

    /// The place of a dot, counted from the start of the region. nil: no dot of the region.
    func offset(row: Int, column: Int) -> Int? {
        guard (0..<rows).contains(row), (0..<self.row).contains(column) else { return nil }
        let at = row * rowBytes - lead + column * size
        return (0..<count).contains(at) ? at : nil
    }
    func address(row: Int, column: Int) -> UInt64? { offset(row: row, column: column).map { span.lowerBound + UInt64($0) } }
    func row(of address: UInt64) -> Int {
        let at = min(max(address, span.lowerBound), span.upperBound) - span.lowerBound
        return (Int(min(at, UInt64(count - 1))) + lead) / rowBytes
    }
    /// The first byte of the region in this row.
    func start(ofRow row: Int) -> UInt64 { span.lowerBound + UInt64(min(max(row * rowBytes - lead, 0), count - 1)) }

    /// The zoom step beside this one.
    static func zoom(_ now: Int, by steps: Int) -> Int {
        let at = zooms.lastIndex { $0 <= now } ?? 0
        return zooms[min(max(at + steps, 0), zooms.count - 1)]
    }
}

/// #3502: what to read for some rows: every row, or every n-th when all would be more than `limit`.
struct ProcessLabPicturePlan: Equatable, Sendable {
    /// Bytes of one picture.
    static let limit = 4 << 20, page: UInt64 = 4_096
    struct Piece: Equatable { let at: Int, spot: MemorySpot }

    let layout: ProcessLabPictureLayout, rows: Range<Int>, step: Int

    /// `top` and `seen`: the rows on screen. Around them: a screen more on each side, as far as the limit lets it.
    init(_ layout: ProcessLabPictureLayout, top: Int, seen: Int, isAround: Bool, limit: Int = ProcessLabPicturePlan.limit) {
        let top = min(max(top, 0), layout.rows - 1), end = min(top + max(seen, 1), layout.rows), most = max(limit / layout.rowBytes, 1)
        var step = (end - top + most - 1) / most
        // The rows that are read stay the same ones while one scrolls.
        while (end - top / step * step + step - 1) / step > most { step += 1 }
        let around = isAround && step == 1 ? min(max(seen, 1), (most - (end - top)) / 2) : 0
        (self.layout, self.step) = (layout, step)
        rows = max(top / step * step - around, 0)..<min(end + around, layout.rows)
    }

    /// Rows that are read.
    var lines: Int { (rows.count + step - 1) / step }
    var bytes: Int { lines * layout.rowBytes }

    /// Cut where pages end, so that one which cannot be read costs only itself. `at`: its place among the bytes of the picture.
    var pieces: [Piece] {
        var all: [Piece] = []
        let width = step == 1 ? bytes : layout.rowBytes
        for line in 0..<(step == 1 ? 1 : lines) {
            let start = (rows.lowerBound + line * step) * layout.rowBytes - layout.lead, end = min(start + width, layout.count)
            var at = max(start, 0)
            while at < end {
                let address = layout.span.lowerBound + UInt64(at), count = min(Int(Self.page - address % Self.page), end - at)
                all.append(Piece(at: line * width + at - start, spot: MemorySpot(address: address, count: count)))
                at += count
            }
        }
        return all
    }
}

/// #3502: the bytes of one picture, and where there are none.
struct ProcessLabPictureBytes: Equatable, Sendable {
    let plan: ProcessLabPicturePlan
    private(set) var bytes: [UInt8]
    /// In order: what cannot be read, and what lies before and behind the region.
    private(set) var holes: [Range<Int>]

    /// `values`: one for each piece of the plan.
    init(_ plan: ProcessLabPicturePlan, _ values: [[UInt8]?]) {
        self.plan = plan
        bytes = [UInt8](repeating: 0, count: plan.bytes)
        holes = []
        var at = 0
        for (piece, value) in zip(plan.pieces, values + [[UInt8]?](repeating: nil, count: max(plan.pieces.count - values.count, 0))) {
            if piece.at > at { leave(at..<piece.at) }
            at = piece.at + piece.spot.count
            if let value, value.count == piece.spot.count { bytes.replaceSubrange(piece.at..<at, with: value) } else { leave(piece.at..<at) }
        }
        if at < bytes.count { leave(at..<bytes.count) }
    }
    private mutating func leave(_ part: Range<Int>) {
        if let last = holes.last, last.upperBound == part.lowerBound { holes[holes.count - 1] = last.lowerBound..<part.upperBound } else { holes.append(part) }
    }

    /// Everything for these rows is here.
    func covers(_ other: ProcessLabPicturePlan) -> Bool {
        plan.layout == other.layout && plan.step == other.step && plan.rows.lowerBound <= other.rows.lowerBound && plan.rows.upperBound >= other.rows.upperBound
    }

    /// The same rows, with what a later reading found in some of them.
    func renewed(by new: ProcessLabPictureBytes) -> ProcessLabPictureBytes {
        guard covers(new.plan) else { return self }
        let from = (new.plan.rows.lowerBound - plan.rows.lowerBound) / plan.step * plan.layout.rowBytes, part = from..<from + new.bytes.count
        var all = self
        all.bytes.replaceSubrange(part, with: new.bytes)
        all.holes = []
        let before = holes.filter { $0.lowerBound < part.lowerBound }.map { $0.clamped(to: 0..<part.lowerBound) }
        let after = holes.filter { $0.upperBound > part.upperBound }.map { $0.clamped(to: part.upperBound..<bytes.count) }
        for hole in before + new.holes.map({ $0.lowerBound + from..<$0.upperBound + from }) + after { all.leave(hole) }
        return all
    }

    /// The row that is drawn there: with a step, one stands for those below it.
    func shown(row: Int) -> Int {
        let first = plan.rows.lowerBound
        return row < first ? row : first + (row - first) / plan.step * plan.step
    }

    enum Dot: Equatable { case value([UInt8]), hole, late }
    func dot(row: Int, column: Int) -> Dot {
        guard plan.rows.contains(row), (0..<plan.layout.row).contains(column) else { return .late }
        let size = plan.layout.size, at = (row - plan.rows.lowerBound) / plan.step * plan.layout.rowBytes + column * size
        return holes.contains { $0.overlaps(at..<at + size) } ? .hole : .value(Array(bytes[at..<at + size]))
    }

    /// One for each dot, row by row. 0: no dot.
    func pixels(_ look: ProcessLabPictureLook) -> [UInt32] {
        let size = plan.layout.size, count = bytes.count / size
        guard look.kind.size == size else { return [UInt32](repeating: 0, count: count) }
        var all = bytes.withUnsafeBufferPointer { bytes in
            [UInt32](unsafeUninitializedCapacity: count) { room, used in
                switch size {
                case 1: for one in 0..<count { room.initializeElement(at: one, to: look.pixel(bytes[one])) }
                case 2: for one in 0..<count { room.initializeElement(at: one, to: look.pixel(bytes[one * 2], bytes[one * 2 + 1])) }
                default: for one in 0..<count { room.initializeElement(at: one, to: look.pixel(bytes[one * 4], bytes[one * 4 + 1], bytes[one * 4 + 2], bytes[one * 4 + 3])) }
                }
                used = count
            }
        }
        for hole in holes { for one in hole.lowerBound / size..<(hole.upperBound + size - 1) / size { all[one] = 0 } }
        return all
    }
}

extension ByteRegions {
    /// Of the region that holds this address, or of the last one before it.
    func index(at address: UInt64) -> Int? {
        var low = 0, high = all.count
        while low < high {
            let middle = low + (high - low) / 2
            if all[middle].memory.start <= address { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? low - 1 : nil
    }
}

/// #3502: the strip at the side: the regions around the one that is seen, one below the other.
struct ProcessLabPictureStrip: Equatable {
    struct Band: Equatable { let index: Int, y: Double, height: Double }
    let bands: [Band]

    /// A large region is higher than a small one, but each has room for two lines of text.
    static func height(_ size: UInt64, scale: Double) -> Double { min(max(34 + 4 * log2(Double(max(size, 1)) / 16_384), 34), 90) * scale }

    /// `current` is in the middle, as far as there are regions on both sides of it.
    init(_ regions: ByteRegions, current: Int, height: Double, scale: Double) {
        guard regions.all.indices.contains(current), height > 0 else { bands = []; return }
        func high(_ index: Int) -> Double { Self.height(regions.all[index].memory.size, scale: scale) }
        let own = high(current)
        var first = current, last = current, above = 0.0, below = 0.0
        while first > 0, above < height { first -= 1; above += high(first) }
        while last < regions.all.count - 1, below < height { last += 1; below += high(last) }
        let all = above + own + below
        var y = all <= height ? 0 : min(max((height - own) / 2 - above, height - all), 0), bands: [Band] = []
        for index in first...last {
            let one = Band(index: index, y: y, height: high(index))
            if y < height, y + one.height > 0 { bands.append(one) }
            y += one.height
        }
        self.bands = bands
    }

    /// The address at this height, at the start of a page.
    func address(at y: Double, in regions: ByteRegions) -> UInt64? {
        guard let band = bands.first(where: { y >= $0.y && y < $0.y + $0.height }), regions.all.indices.contains(band.index) else { return nil }
        let memory = regions.all[band.index].memory, far = UInt64(Double(memory.size - 1) * min(max((y - band.y) / band.height, 0), 1))
        return memory.start + min(far, memory.size - 1) / ProcessLabPicturePlan.page * ProcessLabPicturePlan.page
    }
    /// What is seen of a region.
    static func mark(_ band: Band, _ region: MemoryRegion, _ seen: ClosedRange<UInt64>, least: Double) -> (y: Double, height: Double)? {
        guard region.size > 0, seen.upperBound >= region.start, seen.lowerBound - min(seen.lowerBound, region.start) < region.size else { return nil }
        let size = Double(region.size), from = Double(max(seen.lowerBound, region.start) - region.start) / size, to = min((Double(seen.upperBound - region.start) + 1) / size, 1)
        let height = min(max((to - from) * band.height, least), band.height)
        return (min(band.y + from * band.height, band.y + band.height - height), height)
    }
}

/// #3502: what was used last for a program. Kept as long as Prosper runs, as the programs opened before; no address.
struct ProcessLabPictureChoice: Equatable { var row = 256, kind = ProcessLabPictureKind.rgba, zoom = 2 }

@MainActor
final class ProcessLabPictureChoices {
    static let shared = ProcessLabPictureChoices(), most = 50
    private var all: [(program: String, choice: ProcessLabPictureChoice)] = []

    subscript(program: String) -> ProcessLabPictureChoice {
        get { all.first { $0.program == program }?.choice ?? ProcessLabPictureChoice() }
        set {
            all.removeAll { $0.program == program }
            all = Array((all + [(program, newValue)]).suffix(Self.most))
        }
    }
}
