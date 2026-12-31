import Foundation
import ProcessMemoryCore

/// #3461: where the bytes of two places differ. A byte that can be read in one of them only differs; one that can be read in
/// neither is not known, and is never called equal.
struct ByteDifference: Equatable, Sendable {
    enum Pair { case equal, differs, unknown, late }
    static func pair(_ one: SeenBytes.Byte, _ other: SeenBytes.Byte) -> Pair {
        switch (one, other) {
        case (.late, _), (_, .late): .late
        case (.value(let one), .value(let other)): one == other ? .equal : .differs
        case (.hole, .hole): .unknown
        case (.hole, .value), (.value, .hole): .differs
        }
    }

    /// In addresses of the first place.
    private(set) var places: Set<UInt64> = [], unknown = 0
    /// `way` further on lies the byte to compare with.
    init(_ one: SeenBytes, _ range: ClosedRange<UInt64>, _ other: SeenBytes, way: Int64) {
        for address in range {
            switch Self.pair(one[address], other[Self.moved(address, by: way)]) {
            case .differs: places.insert(address)
            case .unknown: unknown += 1
            case .equal, .late: break
            }
        }
    }
    /// Addresses here are below 2^47 (`BytePointer.last`), so the sum fits; below 0 becomes 0.
    static func moved(_ address: UInt64, by way: Int64) -> UInt64 { UInt64(max(Int64(clamping: address).addingReportingOverflow(way).partialValue, 0)) }

    /// Goes from byte to byte, away from where it stands, to the first byte of the next run that differs.
    struct Walk {
        private enum Phase { case standing, leaving, looking, inside(UInt64) }
        let way: ByteFind.Way
        private var phase: Phase
        /// `counts`: also the byte where it begins.
        init(_ way: ByteFind.Way, counts: Bool) { (self.way, phase) = (way, counts ? .looking : .standing) }

        /// The place to go to, once it is known.
        mutating func step(_ address: UInt64, differs: Bool) -> UInt64? {
            switch phase {
            case .standing: phase = differs ? .leaving : .looking
            case .leaving: if !differs { phase = .looking }
            case .looking:
                guard differs else { break }
                if way == .next { return address }
                phase = .inside(address)
            case .inside(let last):
                guard differs else { return last }
                phase = .inside(address)
            }
            return nil
        }
        /// Nothing comes any more.
        var end: UInt64? { if case .inside(let last) = phase { last } else { nil } }
    }
}

/// #3461: two views beside each other: whether they scroll together, and what differs in what they show. It has no timer: it
/// counts when one of the views has read something new.
@MainActor
final class ProcessLabBytesPair: ObservableObject {
    /// How far one press looks, and what one question reads for both views together.
    nonisolated static let farthest: UInt64 = 16 << 20, piece: UInt64 = 32 << 10

    let first: ByteViewModel, second: ByteViewModel
    @Published private(set) var isLinked = false
    @Published private(set) var words = ""
    @Published private(set) var isLooking = false
    /// What became of the last look for a difference.
    @Published private(set) var note: String?
    /// Before a difference is shown: the place that Back leads to.
    var willGo: () -> Void = {}

    private let source: any ProcessLabBytesMemory
    /// From the first view to the second. While linked it stands, so that rounding to rows never adds up.
    private var linkedWay: Int64 = 0
    private var isQuiet = false, isDue = false, isOver = false, looking: Task<Void, Never>?

    init(_ first: ByteViewModel, _ second: ByteViewModel, _ source: any ProcessLabBytesMemory) {
        (self.first, self.second, self.source) = (first, second, source)
        for view in [first, second] {
            view.most = Self.piece
            view.onScroll = { [weak self, weak view] in if let view { self?.scrolled(view) } }
            view.onSeen = { [weak self] in self?.compareSoon() }
        }
        compare()
    }

    func end() {
        isOver = true
        stop()
        for view in [first, second] { (view.onScroll, view.onSeen, view.differences) = ({}, {}, []) }
        first.most = ByteViewModel.mostLive
        second.end()
    }

    // MARK: linked

    private static func way(_ from: UInt64, _ to: UInt64) -> Int64 { Int64(clamping: to) - Int64(clamping: from) }
    private var way: Int64 { isLinked ? linkedWay : Self.way(first.onScreen.lowerBound, second.onScreen.lowerBound) }

    func link(_ isOn: Bool) {
        isLinked = isOn
        linkedWay = Self.way(first.place.top, second.place.top)
        compare()
    }
    private func scrolled(_ view: ByteViewModel) {
        guard isLinked, !isQuiet else { return }
        if view === first { second.follow(to: ByteDifference.moved(view.place.top, by: linkedWay)) } else { first.follow(to: ByteDifference.moved(view.place.top, by: -linkedWay)) }
    }
    /// One view goes to an address of its own; linked, both go on from there.
    func apart(_ go: () -> Void) {
        isQuiet = true
        go()
        isQuiet = false
        linkedWay = Self.way(first.place.top, second.place.top)
        compare()
    }

    // MARK: differences

    /// Not at once: a view says this also while the window is laid out. Once for both views.
    private func compareSoon() {
        guard !isDue else { return }
        isDue = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isDue = false
            if !isOver { compare() }
        }
    }
    private func compare() {
        let way = way, one = first.onScreen, other = second.onScreen
        let low = max(one.lowerBound, ByteDifference.moved(other.lowerBound, by: -way)), high = min(one.upperBound, ByteDifference.moved(other.upperBound, by: -way))
        guard low <= high else { return tell([], [], "The two views show nothing to compare.") }
        let found = ByteDifference(first.seen, low...high, second.seen, way: way)
        func number(_ count: Int) -> String { count.formatted(.number.locale(first.locale)) }
        var parts = [found.places.isEmpty ? "No difference on screen" : "\u{2260} \(found.places.count == 1 ? "1 byte differs" : "\(number(found.places.count)) bytes differ") on screen"]
        if found.unknown > 0 { parts.append("\(number(found.unknown)) cannot be read in either") }
        tell(found.places, Set(found.places.map { ByteDifference.moved($0, by: way) }), parts.joined(separator: ", "))
    }
    private func tell(_ one: Set<UInt64>, _ other: Set<UInt64>, _ new: String) {
        (first.differences, second.differences) = (one, other)
        if words != new { words = new }
    }

    /// From the chosen byte of `view` on, or from its first one on screen.
    func look(for direction: ByteFind.Way, from view: ByteViewModel) {
        stop()
        let way = way, chosen = view.selection?.range.lowerBound, at = chosen ?? view.onScreen.lowerBound
        let start = view === first ? at : ByteDifference.moved(at, by: -way), source = source
        (isLooking, note) = (true, nil)
        looking = Task { [weak self] in
            let hit = await Self.find(direction, from: start, way: way, counts: chosen == nil && direction == .next, source)
            guard let self, !Task.isCancelled else { return }
            (looking, isLooking) = (nil, false)
            guard let hit else { return note = "None in \(direction == .next ? "the next" : "the last") 16 MB." }
            willGo()
            let isTogether = isLinked
            isQuiet = true
            first.go(to: hit...hit)
            // By the same way as compared, whatever the rows are.
            second.follow(to: ByteDifference.moved(first.place.top, by: way))
            let other = ByteDifference.moved(hit, by: way)
            second.go(to: other...other)
            isQuiet = false
            if isTogether { linkedWay = way }
            compare()
        }
    }
    func stop() {
        looking?.cancel()
        (looking, isLooking) = (nil, false)
    }

    private nonisolated static func find(_ direction: ByteFind.Way, from start: UInt64, way: Int64, counts: Bool, _ source: any ProcessLabBytesMemory) async -> UInt64? {
        // Both places have to stay between the first and the last address.
        let low = way < 0 ? way.magnitude : 0, high = way > 0 ? BytePointer.last - min(way.magnitude, BytePointer.last) : BytePointer.last
        guard low <= high, (low...high).contains(start) else { return nil }
        let isNext = direction == .next
        var walk = ByteDifference.Walk(direction, counts: counts), at = start, left = farthest
        while left > 0, !Task.isCancelled {
            let count = min(piece, left, isNext ? high - at + 1 : at - low + 1)
            let range = isNext ? at...at + (count - 1) : at - (count - 1)...at
            let further = ByteDifference.moved(range.lowerBound, by: way)
            guard let one = await source.read(range), !Task.isCancelled, let other = await source.read(further...further + (count - 1)) else { return nil }
            for place in 0..<count {
                let address = isNext ? range.lowerBound + place : range.upperBound - place
                if let hit = walk.step(address, differs: ByteDifference.pair(one[address], other[ByteDifference.moved(address, by: way)]) == .differs) { return hit }
            }
            left -= count
            if isNext { if range.upperBound >= high { break }; at = range.upperBound + 1 } else { if range.lowerBound <= low { break }; at = range.lowerBound - 1 }
        }
        return walk.end
    }
}
