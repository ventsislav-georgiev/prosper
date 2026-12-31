import Foundation

/// #3415: a file the program has loaded, as the caller found it in the program's own list.
public struct ProgramModuleFound: Equatable, Sendable, PointerMapPrivate {
    public let path: String
    /// Where its first byte lies.
    public let header: UInt64
    /// The program itself, not one of its libraries.
    public let isMain: Bool

    public init(path: String, header: UInt64, isMain: Bool = false) {
        (self.path, self.header, self.isMain) = (path, header, isMain)
    }
}

/// The one file with all system libraries that every program shares, and how far it lies from where it wants to be.
public struct ProgramSharedCache: Hashable, Sendable, PointerMapPrivate {
    public let id: UUID
    public let slide: UInt64

    public init(id: UUID, slide: UInt64) { (self.id, self.slide) = (id, slide) }
}

/// Where the list of a program's modules comes from. Never asked on its own account: only by `ProgramNames.look`.
public protocol ProgramModuleSource: Sendable {
    /// Another number whenever the program loaded or unloaded something. One short read.
    func stamp() throws(ReadFault) -> UInt64
    /// Nil while the program is just changing its list.
    func modules() throws(ReadFault) -> [ProgramModuleFound]?
    /// Nil when it is not known; then every name comes from the program's own memory.
    func sharedCache() -> ProgramSharedCache?
}

public enum ProgramGroup: CaseIterable, Sendable {
    /// The main file and all that lies in its bundle.
    case program
    case others
    /// In the shared cache or in one of the system's folders.
    case system
}

/// A file a program has loaded, with what its load commands say.
public struct ProgramModule: Equatable, Sendable, PointerMapPrivate {
    /// The same for a module that stayed when the list changed. Two copies of one file differ by their place.
    public struct ID: Hashable, Sendable, PointerMapPrivate {
        public let path: String
        public let header: UInt64
        public let buildID: UUID?
    }

    public let path: String
    public let header: UInt64
    public let isMain: Bool
    /// Nil when it could not be read; `fault` says why.
    public let head: ImageHead?
    public let fault: ImageFault?
    public let group: ProgramGroup
    /// Of the sections with instructions.
    public let codeSize: UInt64
    /// It has classes or categories, so methods can have names of their own.
    let hasClasses: Bool

    init(_ found: ProgramModuleFound, _ head: Result<ImageHead, ImageFault>, bundle: String?) {
        (path, header, isMain) = (found.path, found.header, found.isMain)
        switch head {
        case .success(let head): (self.head, fault) = (head, nil)
        case .failure(let why): (self.head, fault) = (nil, why)
        }
        hasClasses = self.head.map(ImageClasses.areIn) ?? false
        let isInside = bundle.map { found.path.hasPrefix($0) } ?? false
        let isSystem = self.head?.isInSharedCache == true || ["/System/", "/usr/lib/"].contains { found.path.hasPrefix($0) }
        group = found.isMain || isInside ? .program : isSystem ? .system : .others
        codeSize = (self.head?.segments ?? []).lazy.flatMap(\.sections).filter(\.isCode).reduce(0) {
            let (sum, isOver) = $0.addingReportingOverflow($1.size)
            return isOver ? .max : sum
        }
    }

    public var id: ID { ID(path: path, header: header, buildID: buildID) }
    /// The last part of the path. A stranger's text: `ProgramNamesWords.name` makes what may be drawn of it.
    public var name: String { PlaceLibraries.lastPart(path) }
    public var slide: UInt64? { head?.slide }
    public var buildID: UUID? { head?.buildID }
    public var processor: ImageProcessor? { head?.processor }
    public var isInSharedCache: Bool { head?.isInSharedCache ?? false }
    public var segments: [ImageSegment] { head?.segments ?? [] }

    /// What was loaded for the one is right for the other. Without a build id all load commands have to be the same.
    func isSame(as other: ProgramModule) -> Bool { id == other.id && (buildID != nil || head == other.head) }

    /// The outermost bundle a program lies in, with a "/" at the end; nil for a bare tool.
    static func bundle(of path: String) -> String? {
        var end = path.startIndex
        while let slash = path[end...].firstIndex(of: "/") {
            if [".app", ".appex", ".xpc", ".bundle"].contains(where: { path[end..<slash].hasSuffix($0) }) { return String(path[...slash]) }
            end = path.index(after: slash)
        }
        return nil
    }
}

/// An address told by a module and its segment.
public struct ProgramSpot: Equatable, Sendable, PointerMapPrivate {
    /// Index into `ProgramModules.all`.
    public let module: Int
    public let spot: ImageSpot
}

/// The modules of one program at one moment. Never changes: any thread may ask.
///
/// Where two overlap, the segment that begins last has the address, as `PlaceLibraries` has it for whole files.
public struct ProgramModules: Sendable, PointerMapPrivate {
    /// A higher number is a newer, different list.
    public let number: UInt64
    /// As the program lists them.
    public let all: [ProgramModule]
    /// For addresses as text: each by its name and header. By address it knows only the segment with the header.
    public let libraries: PlaceLibraries
    /// One entry for each segment, in the order of `owners`.
    private let ground: PlaceLibraries
    private let owners: [(module: Int, segment: Int)]
    private let numbers: [ProgramModule.ID: Int]
    private let groups: [ProgramGroup: [Int]]

    init(_ all: [ProgramModule], number: UInt64) {
        (self.all, self.number) = (all, number)
        numbers = Dictionary(all.enumerated().map { ($1.id, $0) }) { first, _ in first }
        libraries = PlaceLibraries(all.map { one in
            let own = one.segments.first { $0.contains(one.header) && !$0.isBarred }
            let size = own.map { $0.size - (one.header - $0.address) } ?? 0
            return PlaceEntry(name: one.name, path: one.path, start: one.header, size: size, isProgram: one.isMain)
        }, number: number)
        var entries: [PlaceEntry] = [], owners: [(module: Int, segment: Int)] = []
        for (module, one) in all.enumerated() {
            for (segment, own) in one.segments.enumerated() where !own.isBarred && own.size > 0 {
                // All libraries of the shared cache name the same tables: an address there is nobody's.
                if one.isInSharedCache, own.name == "__LINKEDIT" { continue }
                entries.append(PlaceEntry(name: "", path: "", start: own.address, size: own.size))
                owners.append((module, segment))
            }
        }
        (ground, self.owners) = (PlaceLibraries(entries, number: number), owners)
        groups = Dictionary(grouping: all.indices) { all[$0].group }.mapValues { some in
            some.sorted {
                let (a, b) = (all[$0], all[$1])
                if a.isMain != b.isMain { return a.isMain }
                if a.codeSize != b.codeSize { return a.codeSize > b.codeSize }
                return (a.name, a.header, $0) < (b.name, b.header, $1)
            }
        }
    }

    /// The main file first, then the one with the most code.
    public func modules(in group: ProgramGroup) -> [ProgramModule] { (groups[group] ?? []).map { all[$0] } }

    /// All of them, group after group.
    public var ordered: [ProgramModule] { ProgramGroup.allCases.flatMap(modules) }

    public var main: ProgramModule? { all.first(where: \.isMain) }

    public func module(_ id: ProgramModule.ID) -> ProgramModule? { numbers[id].map { all[$0] } }

    /// Nil in the room between two segments, though one module may have both.
    public func spot(of address: UInt64) -> ProgramSpot? {
        guard let entry = ground.index(at: address) else { return nil }
        let owner = owners[entry], segment = all[owner.module].segments[owner.segment]
        return ProgramSpot(module: owner.module, spot: ImageSpot(
            segment: owner.segment, section: segment.sections.firstIndex { $0.contains(address) }, offset: address - segment.address))
    }

    public func module(at address: UInt64) -> ProgramModule? { spot(of: address).map { all[$0.module] } }

    /// Module plus offset; the number itself where no module is, or where no text could tell it from another one.
    public func place(of address: UInt64) -> KeptPlace {
        guard let number = spot(of: address)?.module else { return .address(address) }
        return place(of: address, in: number)
    }

    func place(of address: UInt64, in number: Int) -> KeptPlace {
        let header = all[number].header
        guard libraries.index(at: header) == number, case .library(let library) = libraries.place(of: header).base,
              let offset = PlaceDistance(exactly: Int128(address) - Int128(header)) else { return .address(address) }
        return .library(library, offset)
    }

    /// Every module that typed text means: the word for the program, a name, or a name with folders before it.
    func modules(typed text: String) -> [ProgramModule] {
        if text == PlaceText.program { return all.filter(\.isMain) }
        guard !text.isEmpty else { return [] }
        return all.filter { $0.path == text || $0.path.hasSuffix("/" + text) }
    }

    /// Reads the head of each. One that cannot be read is in the list with the reason. The list is the program's word: all its
    /// entries may name one long head, so they share the room for load commands.
    static func read(_ found: [ProgramModuleFound], _ memory: any ImageSource,
                     isWanted: @escaping () -> Bool) throws(ImageFault) -> [ProgramModule] {
        let bundle = found.first(where: \.isMain).flatMap { ProgramModule.bundle(of: $0.path) }
        var result: [ProgramModule] = []
        let reader = ImageReader(source: memory, work: ImageWork(isWanted))
        for one in found {
            var head: Result<ImageHead, ImageFault>
            do throws(ImageFault) {
                head = .success(try ImageHead(reader, at: one.header, part: nil))
            } catch {
                guard error != .targetGone, error != .stopped else { throw error }
                head = .failure(error)
            }
            result.append(ProgramModule(one, head, bundle: bundle))
        }
        return result
    }
}
