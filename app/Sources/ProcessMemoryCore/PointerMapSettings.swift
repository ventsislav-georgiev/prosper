import Foundation

/// #3463: what the map of a running program takes in, and how much it may use.
public struct PointerMapSettings: Sendable {
    public static let steps = [8, 4]
    /// The highest address of a program on this Mac is just below 2 to the 47th (MACH_VM_MAX_ADDRESS), so the bits above
    /// are a signature or a tag. `PointerMap.mask` keeps it, and whoever follows a path cuts with the same.
    public static let addressBits: UInt64 = 0x7FFF_FFFF_FFFF

    /// A pointer lies at a multiple of it.
    public var step = 8
    /// Memory the program cannot change. The data of its libraries that is locked after loading is always taken.
    public var readOnlyToo = false
    /// Files the program has mapped, and memory it shares with others.
    public var mappedFiles = false
    /// The data of the system's own libraries.
    public var systemLibraries = false
    /// Whether the program can sign pointers (arm64e). In any other one a value with the highest bit is a small number or
    /// text that the system keeps in the pointer itself, and is left out.
    public var hasSignatures = true
    public var mask = Self.addressBits
    /// Each has one buffer of `pieceSize`.
    public var workers = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2))
    public var limits = PointerMapWriter.Limits()
    /// Bytes of the disk the map never touches.
    public var mustStayFree = ScanLimits().mustStayFree
    /// Free bytes on the disk of the map's folder. Nil: the system is asked.
    public var freeSpace: (@Sendable () -> UInt64)?
    /// A multiple of the largest page.
    var pieceSize = 1 << 20
    /// Pairs handed to the writer at once.
    var lot = 8192
    var calls = PointerMapCalls()
    let buffers = LiveCount()

    public init() {}

    /// As the main program is made.
    public init(for modules: ProgramModules) { hasSignatures = modules.main?.processor != .arm64 }

    /// For `MachReader.map`: everything `PointerMapGround` chooses from.
    public var filter: RegionFilter {
        var filter = RegionFilter()
        (filter.writable, filter.privateOnly, filter.sharedCache) = (.either, false, systemLibraries)
        return filter
    }
}

/// No number in it ever goes back.
public struct PointerMapProgress: Equatable, Sendable {
    /// Bytes looked at, with those that could not be read, of all.
    public internal(set) var done: UInt64 = 0
    public internal(set) var all: UInt64 = 0
    /// Bytes that could not be read.
    public internal(set) var notRead: UInt64 = 0
    public internal(set) var pairs: UInt64 = 0
    /// All is read, and the file is being put together.
    public internal(set) var isWriting = false
    /// Bytes the file has with these pairs, without its lists.
    public var size: UInt64 { PointerMap.size(ofPairs: pairs) }
    /// More than a tenth could not be read: paths can be missing.
    public var hasGaps: Bool { notRead > all / 10 }
}

/// Why there is no map. Nothing of it is left, and an older one of the same name stays as it was.
public enum PointerMapStop: Error, Equatable, Sendable {
    case cancelled, targetGone
    /// No memory to look at, or a step that is none of `PointerMapSettings.steps`.
    case nothingToRead, badStep
    /// The limits, each with its own number.
    case size(limit: UInt64), freeSpace(mustStay: UInt64)
    case file(PointerMapFault)
    /// Only of PointerMapJob (#3467): the memory or the list of loaded files cannot be read; there is no such list, or it
    /// is over a limit; the program is just changing it.
    case unreadable, noList, tooManyFiles, changing
}

public enum PointerMapEnd: Equatable, Sendable {
    /// The map has its name. The numbers are the last ones.
    case done(PointerMapProgress)
    case stopped(PointerMapStop)
}
