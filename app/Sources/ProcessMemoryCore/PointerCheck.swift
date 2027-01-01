import Foundation

/// #3480: what the end of a found path has to be when the path is followed again.
public enum PointerCheckGoal: Equatable, Sendable, PointerMapPrivate {
    case address(UInt64)
    /// A number of 4 or 8 bytes. For what a person typed take `near`.
    case value(TypedValue)
    /// Every step and the end can be read, whatever is there.
    case readable

    /// A typed number. A decimal may be one unit of its last typed digit away, either way.
    public static func near(_ text: String, as type: ValueType, locale: Locale = .current) throws(TypedValueRefusal) -> Self {
        .value(try TypedValue(text, as: type, rounding: .near, locale: locale))
    }
}

/// The starts of one library, all moved by one distance: found by a check, used only by one that is told to.
public struct PointerCheckMove: Hashable, Sendable, PointerMapPrivate {
    /// Either way.
    public static let farthest: Int64 = 1 << 20
    public static let step: Int64 = 8

    /// The library's path.
    public let library: String
    public let distance: Int64
    /// How many of the paths that were `tried` with it would be right. Both are 0 in a move that was not found by a check.
    public let right: Int
    public let tried: Int

    public init(library: String, distance: Int64, right: Int = 0, tried: Int = 0) {
        (self.library, self.distance, self.right, self.tried) = (library, distance, right, tried)
    }

    var isPossible: Bool { distance != 0 && distance % Self.step == 0 && distance.magnitude <= Self.farthest.magnitude }
}

/// What a check keeps. Everything beside the goal is off at first.
public struct PointerCheckWish: Equatable, Sendable, PointerMapPrivate {
    public var goal: PointerCheckGoal
    /// Only paths that start in the library with this path.
    public var library: String?
    /// Only paths whose offsets begin, or end, with these, in the order in which one follows them.
    public var firstOffsets: [Int64] = []
    public var lastOffsets: [Int64] = []
    /// The other way round: only paths that cannot be followed to an end that can be read. For `readable` alone.
    public var keepsBroken = false
    /// At most one for a library. The new file has the moved starts, so the next check goes without: see `again`.
    public var moves: [PointerCheckMove] = []
    /// #3616: false: none are tried and proposed, which can take far longer than the check itself when many paths missed.
    package var findsMoves = true

    public init(_ goal: PointerCheckGoal) { self.goal = goal }

    /// The same for the file this has made.
    public var again: Self {
        var wish = self
        wish.moves = []
        return wish
    }

    /// Why no check starts with it.
    public var fault: PointerCheckStop? {
        if case .value(let value) = goal, ![4, 8].contains(value.type.size) { return .badValue }
        if keepsBroken, goal != .readable { return .brokenNeedsReadable }
        guard moves.allSatisfy(\.isPossible), Set(moves.map(\.library)).count == moves.count, !keepsBroken || moves.isEmpty else {
            return .badMove
        }
        return nil
    }

    func takes(_ offsets: [Int64]) -> Bool {
        offsets.starts(with: firstOffsets) && offsets.count >= lastOffsets.count && offsets.suffix(lastOffsets.count).elementsEqual(lastOffsets)
    }
}

/// Where paths are followed: a program that runs, or a map that was saved.
public struct PointerCheckGround: Sendable, PointerMapPrivate {
    enum Kind: Sendable, PointerMapPrivate {
        /// A value with a bit of `barred` holds no address.
        case program(any TargetMemory, mask: UInt64, barred: UInt64)
        case map(PointerMap)
    }

    let kind: Kind
    let libraries: [PointerMapLibrary]

    /// - Parameters:
    ///   - libraries: as they lie now: `PointerMapLibrary.all`.
    ///   - mask, hasSignatures: as in the settings of the map the paths come from.
    public static func program(_ memory: any TargetMemory, libraries: [PointerMapLibrary], mask: UInt64 = PointerMapSettings.addressBits,
                               hasSignatures: Bool = true) -> Self {
        Self(kind: .program(memory, mask: mask, barred: hasSignatures ? 0 : 1 << 63), libraries: libraries)
    }

    /// It holds addresses only, so there is no asking for a value.
    public static func map(_ map: PointerMap) -> Self { Self(kind: .map(map), libraries: map.libraries) }

    /// What the new file says of this.
    func told(_ goal: PointerCheckGoal, now: Date) -> PointerResultsChecked {
        let address: UInt64? = if case .address(let address) = goal { address } else { nil }
        return switch kind {
        case .program: PointerResultsChecked(isMap: false, at: now, program: libraries.first(where: \.entry.isProgram)?.uuid, address: address)
        case .map(let map): PointerResultsChecked(isMap: true, at: map.made, program: map.program, address: address)
        }
    }
}

public struct PointerCheckProgress: Equatable, Sendable, PointerMapPrivate {
    /// Paths looked at, of all, and those among them that stay.
    public internal(set) var done = 0
    public internal(set) var all = 0
    public internal(set) var kept = 0
    /// All are looked at, and those that missed are tried with moved starts.
    public internal(set) var isTryingMoves = false
    public internal(set) var isWriting = false
}

/// Why there is no new file. Nothing of it is left, and the old one is as it was.
public enum PointerCheckStop: Error, Equatable, Sendable {
    case cancelled, targetGone
    /// There is a file of the new one's name already.
    case nameTaken
    /// A value was asked for, and a map has none.
    case needsProgram
    /// The wish does not hold together.
    case badValue, brokenNeedsReadable, badMove
    /// The old file, or the new one.
    case file(PointerMapFault)
}

public struct PointerCheckDone: Equatable, Sendable, PointerMapPrivate {
    public let before: Int
    public let kept: Int
    /// Paths of the old file's libraries that are not there now, or there twice.
    public let missing: [String]
    /// Of those that are there in another version. Not refused.
    public let changed: [String]
    /// Not used: a person decides, and a second check on the old file is told.
    public let proposed: [PointerCheckMove]
    public var dropped: Int { before - kept }

    /// For "repeat until it settles": whether the last three of these runs, each on the file of the one before, have thrown
    /// away nothing.
    public static func isSettled(_ runs: [PointerCheckDone]) -> Bool {
        runs.count >= 3 && runs.suffix(3).allSatisfy { $0.dropped == 0 }
    }
}

public enum PointerCheckEnd: Equatable, Sendable, PointerMapPrivate {
    /// The new file has its name.
    case done(PointerCheckDone)
    case stopped(PointerCheckStop)
}

public enum PointerCheckWords {
    public static func stop(_ stop: PointerCheckStop) -> String {
        switch stop {
        case .cancelled: "This was cancelled."
        case .targetGone: "The program ended before all paths were checked."
        case .nameTaken: "There are saved paths with this name already."
        case .needsProgram: "A saved map holds no values. Check for a value while the program runs."
        case .badValue: "Choose a number of 4 or 8 bytes."
        case .brokenNeedsReadable: "Only a check of whether paths can be read can keep the broken ones."
        case .badMove: "The start of these paths cannot be moved like this."
        case .file(let fault): PointerResultsWords.fault(fault)
        }
    }
}
