import Foundation

/// A loaded library, as far as own names need it.
public struct OwnNameLibrary: Sendable, PointerMapPrivate {
    public let path: String
    /// Where its first byte lies: offsets count from here.
    public let start: UInt64
    public let build: UUID?
    public let isProgram: Bool
    /// All memory it lies in, its data too.
    let parts: [(start: UInt64, size: UInt64)]

    public init(path: String, start: UInt64, build: UUID?, isProgram: Bool = false, parts: [(start: UInt64, size: UInt64)]) {
        (self.path, self.start, self.build, self.isProgram, self.parts) = (path, start, build, isProgram, parts)
    }
}

/// The run that is looked at and its libraries at one moment. Never changes.
public struct OwnNameGround: Sendable, PointerMapPrivate {
    public let run: OwnNameRun
    let libraries: [OwnNameLibrary]
    /// By name. Their size says nothing: `parts` has the memory.
    private let names: PlaceLibraries
    private let parts: PlaceLibraries
    private let owners: [Int]
    private let byBuild: [UUID: [Int]]

    public init(run: OwnNameRun, libraries: [OwnNameLibrary]) {
        (self.run, self.libraries) = (run, libraries)
        names = PlaceLibraries(libraries.map {
            PlaceEntry(name: PlaceLibraries.lastPart($0.path), path: $0.path, start: $0.start, size: 1, isProgram: $0.isProgram)
        }, number: 0)
        var entries: [PlaceEntry] = [], owners: [Int] = [], byBuild: [UUID: [Int]] = [:]
        for (at, library) in libraries.enumerated() {
            if let build = library.build { byBuild[build, default: []].append(at) }
            for part in library.parts where part.size > 0 {
                entries.append(PlaceEntry(name: "", path: "", start: part.start, size: part.size))
                owners.append(at)
            }
        }
        (parts, self.owners, self.byBuild) = (PlaceLibraries(entries, number: 0), owners, byBuild)
    }

    public init(run: OwnNameRun, modules: ProgramModules) {
        self.init(run: run, libraries: modules.all.map { one in
            // The tables that all libraries of the shared cache have in common are nobody's.
            let own = one.segments.filter { !$0.isBarred && !(one.isInSharedCache && $0.name == "__LINKEDIT") }
            return OwnNameLibrary(path: one.path, start: one.header, build: one.buildID, isProgram: one.isMain,
                                  parts: own.map { ($0.address, $0.size) })
        })
    }

    /// The library that has this address in its memory.
    func library(at address: UInt64) -> Int? { parts.index(at: address).map { owners[$0] } }

    /// Fixed inside a library. Without a build id the library could not be told from another version later, so that place
    /// counts for this run only, like a number outside of all libraries.
    func place(of address: UInt64) -> OwnNamePlace {
        guard let at = library(at: address), let build = libraries[at].build,
              case .library(let library) = names.place(of: libraries[at].start).base,
              let offset = PlaceDistance(exactly: Int128(address) - Int128(libraries[at].start)) else { return .thisRun(address, run) }
        return .fixed(library, build: build, offset: offset)
    }

    func state(_ library: PlaceLibrary, _ build: UUID, _ offset: PlaceDistance) -> OwnNameState {
        let same = byBuild[build] ?? []
        let found: Int
        if let only = same.first, same.count == 1 {
            // The same file, whatever it is called now.
            found = only
        } else {
            do throws(PlaceFault) {
                guard let at = names.index(at: try names.start(of: library)) else { return .notLoaded }
                found = at
            } catch { return error == .notLoaded ? .notLoaded : .nowhere(.severalLibraries) }
        }
        guard let address = UInt64(exactly: Int128(libraries[found].start) + offset.value), self.library(at: address) == found else {
            return .nowhere(.outsideOfLibrary)
        }
        return libraries[found].build == build ? .here(address) : .otherVersion(probably: address)
    }
}

/// What a name comes to now.
public enum OwnNameState: Equatable, Sendable, PointerMapPrivate {
    case here(UInt64)
    case noProgram
    case notLoaded
    /// To look at, greyed. Nothing may be written there until the person has said that it is right: `OwnNames.confirm`.
    case otherVersion(probably: UInt64)
    case otherRun
    /// Not worked out yet, or something it needs is still being read.
    case loading
    case nowhere(OwnNameFault)

    /// Where it may be used and written to. There is no other way to ask: all that is not surely here has none.
    public var writable: UInt64? { if case .here(let address) = self { address } else { nil } }
}

/// Why a name cannot be worked out.
public enum OwnNameFault: Equatable, Sendable, PointerMapPrivate {
    case severalLibraries
    /// Its library is loaded and does not reach so far.
    case outsideOfLibrary
    case circle
    case tooDeep(limit: Int)
    /// This own name has no address now.
    case needs(String)
    case address(AddressOutcome)
}
