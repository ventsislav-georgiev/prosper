import Foundation

/// #3403: the way from a row's place to its value over pointers. At the place lies a pointer; where it leads plus the first step
/// lies the next one, and so on. Where the last pointer leads plus the last step is the value's own address.
public struct KeptPath: Hashable, Sendable {
    public static let limit = 64
    public let steps: [PlaceDistance]

    /// Nil for none and for more than `limit`.
    public init?(_ steps: [PlaceDistance]) {
        guard (1...Self.limit).contains(steps.count) else { return nil }
        self.steps = steps
    }

    /// "+F0", "-8": as `words` gives them.
    init?(words: [String]) {
        guard words.count <= Self.limit else { return nil }
        let steps = words.compactMap { try? PlaceReader.distance($0) }
        guard steps.count == words.count else { return nil }
        self.init(steps)
    }

    var words: [String] { steps.map(PlaceText.signed) }
}

/// The pointer rows to follow. The list reads nothing: the caller does, and hands the answers to `KeptList.take`.
public struct KeptPaths: Equatable, Sendable {
    public struct Item: Hashable, Sendable {
        public let row: KeptID
        /// Where the first pointer lies.
        public let base: UInt64
        public let path: KeptPath
    }

    /// Each row once, one that others count from before them.
    public internal(set) var items: [Item] = []
    let run: Int
}

public enum KeptFollowed: Equatable, Sendable {
    /// The value's own address: the last step is in it.
    case at(UInt64)
    /// 1 for the first step: its pointer could not be read, or the sum is no address.
    case failed(step: Int)
}

/// What came of following a row. Counts only while the row has this base and this path.
struct KeptFound: Equatable, Sendable {
    let base: UInt64
    let path: KeptPath
    let state: PlaceState
    /// #3488: where each of its pointers lay.
    var trail: [UInt64] = []
}

public extension PlaceText {
    /// With the steps of a pointer row: "program+10 → +F0 → -8". To look at; a field takes the place alone.
    static func whole(_ data: KeptData) -> String {
        ([whole(data.place)] + (data.path?.words ?? [])).joined(separator: " \u{2192} ")
    }
}

/// Which bytes an act writes already. Kept as stretches: a text can have many bytes.
struct KeptTaken {
    /// By their first address, none touching another's bytes.
    private var stretches: [ClosedRange<UInt64>] = []

    /// False, and nothing is kept, when one of the bytes is taken. `count` is at least 1 and does not lead past the last address.
    mutating func insert(_ address: UInt64, count: Int) -> Bool {
        let new = address...(address + UInt64(count - 1))
        var low = 0, high = stretches.count
        while low < high {
            let middle = (low + high) / 2
            if stretches[middle].upperBound < new.lowerBound { low = middle + 1 } else { high = middle }
        }
        if low < stretches.count, stretches[low].overlaps(new) { return false }
        stretches.insert(new, at: low)
        return true
    }
}
