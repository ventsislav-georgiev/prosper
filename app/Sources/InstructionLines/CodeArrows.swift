import Foundation
import InstructionCore

/// A line drawn beside the page, from a jump to where it goes.
public struct CodeArrow: Equatable, Sendable {
    public enum Kind: Sendable { case always, conditional, call }
    public enum End: Equatable, Sendable {
        /// The number of the line in the page.
        case line(Int)
        /// It leaves the page on this side.
        case above, below
    }

    public let from: Int
    public let to: End
    public let kind: Kind
    /// 0 is the one nearest to the text.
    public let lane: Int
    /// There were more than lanes: it lies over another one in the last lane.
    public let isCrowded: Bool

    public var isUp: Bool {
        switch to {
        case .line(let line): line < from
        case .above: true
        case .below: false
        }
    }

    /// In the order of the lines they start from. The shortest take the nearest lanes, so one inside another never crosses it.
    public static func arrows(_ lines: [CodeLine], lanes: Int = CodeLimits.lanes) -> [CodeArrow] {
        struct Way { var from: Int, to: End, kind: Kind, low: Int, high: Int }
        guard let first = lines.first, let last = lines.last else { return [] }
        let lanes = min(max(lanes, 1), CodeLimits.lanes)
        var ways: [Way] = []
        for (from, line) in lines.enumerated() {
            guard let target = line.target, case .instruction(let what) = line.kind else { continue }
            let kind: Kind
            switch what {
            case .jump: kind = .always
            case .conditionalJump: kind = .conditional
            case .call: kind = .call
            default: continue
            }
            if target < first.address {
                ways.append(Way(from: from, to: .above, kind: kind, low: 0, high: from))
            } else if target > last.last {
                ways.append(Way(from: from, to: .below, kind: kind, low: from, high: lines.count - 1))
            } else {
                let to = number(holding: target, lines)
                ways.append(Way(from: from, to: .line(to), kind: kind, low: min(from, to), high: max(from, to)))
            }
        }
        var taken = [[Bool]](repeating: Array(repeating: false, count: lines.count), count: lanes), out: [CodeArrow] = []
        for way in ways.sorted(by: { ($0.high - $0.low, $0.from) < ($1.high - $1.low, $1.from) }) {
            let free = taken.firstIndex { !$0[way.low...way.high].contains(true) }, lane = free ?? lanes - 1
            for line in way.low...way.high { taken[lane][line] = true }
            out.append(CodeArrow(from: way.from, to: way.to, kind: way.kind, lane: lane, isCrowded: free == nil))
        }
        return out.sorted { $0.from < $1.from }
    }

    /// The last line that begins at or before the address, which is one of the page.
    private static func number(holding address: UInt64, _ lines: [CodeLine]) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].address <= address { low = middle + 1 } else { high = middle }
        }
        return max(low - 1, 0)
    }
}
