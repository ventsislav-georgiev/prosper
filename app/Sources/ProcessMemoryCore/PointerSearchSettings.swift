import Foundation

/// #3187: how far and how wide a search on a pointer map goes.
///
/// Any value can be put in and written down; `faults` says what is wrong with it, and no search starts while there is one.
/// It can hold addresses of a program (the range of the start), so it is private like the map.
public struct PointerSearchSettings: Codable, Equatable, Sendable, PointerMapPrivate {
    public static let current = 1
    public static let depths = 1...10
    /// For the largest offset, the known offsets and their difference. Sums of two are far from the end of an `Int64`.
    public static let offsetLimit: UInt64 = 1 << 32
    public static let steps = [8, 4, 1]

    public private(set) var version = Self.current
    /// The most steps of a path.
    public var depth = 5
    public var largestOffset: UInt64 = 2048
    /// How many different offsets one step goes on with, the nearest first; nil: all. The first step takes all.
    public var offsetsPerStep: Int? = 3
    /// An offset that is no multiple of it is no hit.
    public var step = 8
    /// Not to go further back from a place a path starts at.
    public var stopsAtStart = true
    public var startsInProgram = true
    /// In every library that is neither the program nor Apple's.
    public var startsInOwnLibraries = true
    public var startsInAppleLibraries = false
    public var negativeOffsets = false
    /// What the offsets of a path end with, in the order in which one follows it. Each takes the place of the largest
    /// offset and of the sign in its step. A path with fewer steps is none.
    public var lastOffsets: [Int64] = []
    /// How far from a known offset, either way.
    public var lastOffsetDifference: UInt64 = 0
    /// The start of a path lies from here to `highestStart`, both counted. Paths elsewhere are left out; the search goes
    /// the same ways.
    public var lowestStart: UInt64 = 0
    public var highestStart: UInt64 = .max
    public var mostPaths = 1_000_000

    public init() {}

    /// Its errors are `PointerSearchFault`: the decoder's own can repeat what stands in the file.
    public init(from decoder: any Decoder) throws {
        do {
            let from = try decoder.container(keyedBy: CodingKeys.self)
            version = try from.decode(Int.self, forKey: .version)
            // Before the rest: a newer one may have other fields.
            guard version <= Self.current else { throw PointerSearchFault.newer }
            guard version == Self.current else { throw PointerSearchFault.unreadable }
            depth = try from.decode(Int.self, forKey: .depth)
            largestOffset = try from.decode(UInt64.self, forKey: .largestOffset)
            offsetsPerStep = try from.decodeIfPresent(Int.self, forKey: .offsetsPerStep)
            step = try from.decode(Int.self, forKey: .step)
            stopsAtStart = try from.decode(Bool.self, forKey: .stopsAtStart)
            startsInProgram = try from.decode(Bool.self, forKey: .startsInProgram)
            startsInOwnLibraries = try from.decode(Bool.self, forKey: .startsInOwnLibraries)
            startsInAppleLibraries = try from.decode(Bool.self, forKey: .startsInAppleLibraries)
            negativeOffsets = try from.decode(Bool.self, forKey: .negativeOffsets)
            lastOffsets = try from.decode([Int64].self, forKey: .lastOffsets)
            lastOffsetDifference = try from.decode(UInt64.self, forKey: .lastOffsetDifference)
            lowestStart = try from.decode(UInt64.self, forKey: .lowestStart)
            highestStart = try from.decode(UInt64.self, forKey: .highestStart)
            mostPaths = try from.decode(Int.self, forKey: .mostPaths)
        } catch let fault as PointerSearchFault {
            throw fault
        } catch {
            throw PointerSearchFault.unreadable
        }
    }

    /// Everything that is wrong, each once.
    public var faults: [PointerSearchFault] {
        var faults: [PointerSearchFault] = []
        func check(_ isRight: Bool, _ fault: PointerSearchFault) { if !isRight { faults.append(fault) } }
        check(Self.depths.contains(depth), .depth)
        check(largestOffset <= Self.offsetLimit, .largestOffset)
        check(offsetsPerStep.map { $0 > 0 } ?? true, .offsetsPerStep)
        let hasStep = Self.steps.contains(step)
        check(hasStep, .step)
        check(startsInProgram || startsInOwnLibraries || startsInAppleLibraries, .noStart)
        check(lastOffsets.count <= max(depth, 0), .tooManyLastOffsets)
        check(lastOffsets.allSatisfy { $0.magnitude <= Self.offsetLimit }, .lastOffset)
        check(!hasStep || lastOffsets.allSatisfy { $0 % Int64(step) == 0 }, .lastOffsetOffStep)
        check(lastOffsetDifference <= Self.offsetLimit, .lastOffsetDifference)
        check(lowestStart <= highestStart, .startRange)
        check(mostPaths > 0, .mostPaths)
        return faults
    }
}

public enum PointerSearchFault: Error, Equatable, CaseIterable, Sendable {
    case newer, unreadable
    case depth, largestOffset, offsetsPerStep, step, noStart
    case tooManyLastOffsets, lastOffset, lastOffsetOffStep, lastOffsetDifference, startRange, mostPaths
    case foreignBranch
}

public enum PointerSearchWords {
    public static func fault(_ fault: PointerSearchFault) -> String {
        switch fault {
        case .newer: "These settings were saved by a newer version of Prosper."
        case .unreadable: "These settings cannot be read."
        case .depth: "A path can have one to ten steps."
        case .largestOffset: "The largest offset is too large."
        case .offsetsPerStep: "Each step needs at least one offset."
        case .step: "Offsets can go in steps of eight, four or one."
        case .noStart: "Choose at least one place where a path can start."
        case .tooManyLastOffsets: "There are more known offsets than steps."
        case .lastOffset: "A known offset is too large."
        case .lastOffsetOffStep: "A known offset does not fit the step of the offsets."
        case .lastOffsetDifference: "The allowed difference is too large."
        case .startRange: "The range for the start ends before it begins."
        case .mostPaths: "The search has to be allowed at least one path."
        case .foreignBranch: "This part of a search belongs to another map."
        }
    }
}
