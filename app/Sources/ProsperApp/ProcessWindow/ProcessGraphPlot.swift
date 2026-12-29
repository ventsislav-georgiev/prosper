import CoreGraphics
import Foundation
import StatsCore

/// #3123: one reading. A value that is nil, negative, NaN or infinite is a gap; with more series all must be there.
struct ProcessGraphSample: Equatable, Sendable {
    let time: Date
    var first: Double?, second: Double?
    /// #3142: only looked at when the graph has a third series.
    var third: Double?
    /// #3146: the same with a fourth.
    var fourth: Double?
    /// #3146: of the line around the stack, where the graph has one. The two have their own gaps.
    var whole: Double?
    /// A line of the caller for the hover text.
    var note: String?
    /// #3133: the program that used most then.
    var leader: ProcessLeader?
    /// #3180: what happened where there is no value, in a graph that marks it.
    var lost: String?
}

enum ProcessGraphScale: Equatable, Sendable {
    case fixed(Double)
    /// The highest visible value, rounded up, and never under `floor`.
    case peak(floor: Double)
}

/// #3123: where everything of a graph stands, without drawing it. y runs down, as in a flipped view. The newest sample
/// has the last two points of the width, and only the samples that fit are looked at.
struct ProcessGraphPlot: Equatable {
    static let step: CGFloat = 2
    /// Samples between two vertical lines of the grid.
    static let gridEvery = 10

    struct Point: Equatable {
        let index: Int
        /// The middle of the sample's two points.
        let x: CGFloat
        /// The line of the first series, that of the first two, of the first three, and that of the sum. The same with one series.
        let first: CGFloat, second: CGFloat, third: CGFloat, total: CGFloat
        let value: Double
    }

    let size: CGSize
    /// The value at the upper edge.
    let top: Double
    /// Samples that follow each other without a gap, oldest first.
    let runs: [[Point]]
    /// #3146: the same of the line around the stack; nil: the graph has none.
    let outline: [[Point]]?
    /// The lines that nothing stands above.
    private let tops: [[Point]]
    let columns: [CGFloat], rows: [CGFloat]
    /// The indices that are on screen.
    let visible: Range<Int>
    /// The newest of the highest, and of the lowest, points, of the line around the stack where there is one, or of two lines.
    let highest: Point?, lowest: Point?

    init(samples: [ProcessGraphSample], isStacked: Bool, hasThird: Bool = false, hasFourth: Bool = false, hasWhole: Bool = false, areLines: Bool = false,
         scale: ProcessGraphScale, newest: Int, size: CGSize, hasGrid: Bool = true) {
        let asked = size
        // 100,000 points: far more than a screen, so the grid never has more than a few thousand lines.
        let fits = asked.width > 0 && asked.height > 0 && asked.width <= 100_000 && asked.height <= 100_000
        let size = fits ? asked : .zero
        self.size = size
        let most = (size.width / Self.step).rounded(.up)
        let shown = most < CGFloat(samples.count) ? Int(most) : samples.count
        let visible = (samples.count - shown)..<samples.count
        self.visible = visible

        let values = visible.map { Self.value(samples[$0], isStacked: isStacked, hasThird: hasThird, hasFourth: hasFourth) }
        let wholes: [Value?]? = hasWhole ? visible.map { Self.whole(samples[$0]).map { (first: $0, second: $0, third: $0, total: $0) } } : nil
        let peak = (values + (wholes ?? [])).reduce(0) { max($0, $1?.total ?? 0) }
        let top = Self.top(scale, peak: peak)
        self.top = top

        // One point stays free above, so that a line at the top is not cut in half.
        func y(_ value: Double) -> CGFloat { 1 + max(0, size.height - 1) * CGFloat(1 - min(1, value / top)) }
        func joined(_ values: [Value?]) -> [[Point]] {
            var runs: [[Point]] = [], run: [Point] = []
            for (index, value) in zip(visible, values) {
                guard let value else {
                    if !run.isEmpty { runs.append(run) }
                    run = []
                    continue
                }
                let x = size.width - 1 - Self.step * CGFloat(samples.count - 1 - index)
                run.append(Point(index: index, x: x, first: y(value.first), second: y(value.second), third: y(value.third), total: y(value.total), value: value.total))
            }
            if !run.isEmpty { runs.append(run) }
            return runs
        }
        runs = joined(values)
        outline = wholes.map(joined)
        var highest: Point?, lowest: Point?
        // #3143: of two lines each may have the highest.
        tops = areLines ? (outline ?? []) + runs : outline ?? runs
        for point in tops.joined() {
            if point.value >= highest?.value ?? 0 { highest = point }
            if point.value <= lowest?.value ?? .infinity { lowest = point }
        }
        self.highest = highest
        self.lowest = lowest

        // The lines belong to samples (every tenth ever taken), so they move with them.
        let back = ((newest % Self.gridEvery) + Self.gridEvery) % Self.gridEvery
        columns = hasGrid && fits ? Array(stride(from: size.width - 1 - Self.step * CGFloat(back), to: 0, by: -Self.step * CGFloat(Self.gridEvery))) : []
        let parts: [CGFloat] = size.height >= 40 ? [0.25, 0.5, 0.75] : size.height >= 20 ? [0.5] : []
        rows = hasGrid ? parts.map { 1 + (size.height - 1) * $0 } : []
    }

    typealias Value = (first: Double, second: Double, third: Double, total: Double)

    /// The first series, the first two and the first three together, and the sum; nil is a gap.
    static func value(_ sample: ProcessGraphSample, isStacked: Bool, hasThird: Bool = false, hasFourth: Bool = false) -> Value? {
        guard let first = sample.first, first.isFinite, first >= 0 else { return nil }
        guard isStacked else { return (first, first, first, first) }
        guard let second = sample.second, second.isFinite, second >= 0, (first + second).isFinite else { return nil }
        guard hasThird else { return (first, first + second, first + second, first + second) }
        guard let third = sample.third, third.isFinite, third >= 0, (first + second + third).isFinite else { return nil }
        let three = first + second + third
        guard hasFourth else { return (first, first + second, three, three) }
        guard let fourth = sample.fourth, fourth.isFinite, fourth >= 0, (three + fourth).isFinite else { return nil }
        return (first, first + second, three, three + fourth)
    }

    /// #3146: nil is a gap.
    static func whole(_ sample: ProcessGraphSample) -> Double? { sample.whole.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }

    /// In steps of 1, 2, 5, 10, 20 ... times the floor, so the scale stands still while the peak moves a little.
    static func top(_ scale: ProcessGraphScale, peak: Double) -> Double {
        switch scale {
        case .fixed(let top): return top.isFinite && top > 0 ? top : 1
        case .peak(let floor):
            let least = floor.isFinite && floor > 0 ? floor : 1
            let times = peak / least
            guard times > 1 else { return least }
            guard times.isFinite else { return peak }
            let ten = pow(10, log10(times).rounded(.down))
            return [1, 2, 5, 10].map { least * $0 * ten }.first { $0 >= peak && $0.isFinite } ?? peak
        }
    }

    /// The sample under `x`, a gap too; nil where there is none.
    func index(at x: CGFloat) -> Int? {
        guard x >= 0, x <= size.width, !visible.isEmpty else { return nil }
        let back = ((size.width - x) / Self.step).rounded(.down)
        guard back < CGFloat(visible.count) else { return nil }
        return visible.upperBound - 1 - Int(back)
    }

    func x(of index: Int) -> CGFloat? {
        visible.contains(index) ? size.width - 1 - Self.step * CGFloat(visible.upperBound - 1 - index) : nil
    }

    func point(_ index: Int) -> Point? { Self.point(index, in: runs) }
    /// #3146: on the line around the stack.
    func outline(_ index: Int) -> Point? { outline.flatMap { Self.point(index, in: $0) } }
    private static func point(_ index: Int, in runs: [[Point]]) -> Point? {
        for run in runs {
            guard let start = run.first?.index, let end = run.last?.index, (start...end).contains(index) else { continue }
            return run[index - start]
        }
        return nil
    }

    /// #3100: the newest of the highest points that are not left of `x`.
    func highest(from x: CGFloat) -> Point? {
        tops.joined().reduce(nil) { best, point in point.x >= x && point.value >= best?.value ?? 0 ? point : best }
    }

    /// Left of and above the peak; right of it at the left edge, under the corner text where they meet.
    static func label(_ size: CGSize, at point: CGPoint, in bounds: CGSize, under corner: CGRect) -> CGRect {
        var frame = CGRect(origin: CGPoint(x: point.x - size.width - 5, y: point.y - size.height - 3), size: size)
        if frame.minX < 3 { frame.origin.x = point.x + 5 }
        frame.origin.y = max(3, frame.minY)
        if frame.intersects(corner) { frame.origin.y = corner.maxY + 3 }
        return inside(frame, bounds)
    }

    /// Beside the marked sample, on the side with room.
    static func plate(_ size: CGSize, at point: CGPoint, in bounds: CGSize) -> CGRect {
        var frame = CGRect(origin: CGPoint(x: point.x + 10, y: point.y - size.height / 2), size: size)
        if frame.maxX > bounds.width - 3 { frame.origin.x = point.x - size.width - 10 }
        return inside(frame, bounds)
    }

    /// Moved in; what is larger than the graph starts at its left and upper edge.
    private static func inside(_ frame: CGRect, _ bounds: CGSize) -> CGRect {
        var frame = frame
        frame.origin.x = max(3, min(frame.minX, bounds.width - frame.width - 3))
        frame.origin.y = max(3, min(frame.minY, bounds.height - frame.height - 3))
        return frame
    }
}
