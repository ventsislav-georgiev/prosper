import Foundation

/// #3627: what is left of a search that was cancelled, so that it can go on later, also when Prosper was closed meanwhile.
///
/// The way a search goes is fixed by the map, the place it began at and its settings. So nothing it has read is kept: only the
/// branches nobody has gone through yet, and how far somebody has come in those that were begun. That is a few KB.
///
/// It does not hold the paths that were given until then. Whoever goes on needs both: a path is given once.
public struct PointerSearchRest: Equatable, Sendable, PointerMapPrivate {
    /// An open step. Its pairs are counted only: they are taken from the near end, so those left are the far ones.
    struct Step: Hashable, Sendable, PointerMapPrivate {
        let address: UInt64
        /// From the value held at `address` to the step before; 0 for the first one.
        let offset: Int64
        /// Pairs left at and below the middle, and above it.
        let lower: Int
        let upper: Int
        let hits: Int
        let lastHit: Int64?
    }

    struct Part: Hashable, Sendable, PointerMapPrivate {
        let branch: PointerSearchBranch
        /// Of the whole search, 0 to 1.
        let part: Double
        /// The first one stands at the branch itself. None: nobody has begun it.
        let steps: [Step]
    }

    /// What `PointerMap.isSame` compares.
    struct MapMark: Hashable, Sendable, PointerMapPrivate {
        let made: Int64
        let program: UUID?
        let count: UInt64
        let size: UInt64
        let pairSum: UInt64
    }

    struct Compared: Hashable, Sendable, PointerMapPrivate {
        let map: MapMark
        /// Of the value there.
        let address: UInt64
    }

    /// As many as a crew can have waiting, and as many as can be at work: see `PointerSearchCrew`.
    static let mostParts = 128
    /// Far more than can be counted in a lifetime, and sums of all of them are far from the end of an `Int`.
    static let mostCounted: UInt64 = 1 << 56

    /// Where the search began and how: a search made from them, on the same map, can go on.
    public let branch: PointerSearchBranch
    public let settings: PointerSearchSettings
    /// Of all pieces until now.
    public let progress: PointerSearchCrewProgress
    let map: MapMark
    let compared: [Compared]
    let parts: [Part]

    init(_ search: PointerSearch, progress: PointerSearchCrewProgress, parts: [Part]) {
        (branch, settings, self.progress, self.parts) = (search.branch, search.settings, progress, parts)
        map = MapMark(search.map)
        compared = search.comparison?.maps.map { Compared(map: MapMark($0.map), address: $0.address) } ?? []
    }

    /// #3628: on the same map, and compared with the same ones in the same order.
    func isOfSame(_ other: PointerSearchRest) -> Bool { map == other.map && compared == other.compared }

    // MARK: Going on

    /// The branches as searches of their own. Everything is looked up in the map: a file can say what it likes.
    ///
    /// What it cannot know: whether fewer pairs are left than there were, or other counts of hits stand there than a search
    /// would have come to. Then paths are missing or given again, but each one is right in the map.
    func begun(on search: PointerSearch) throws(PointerSearchRestFault) -> [PointerSearchCrew.Job] {
        let now = PointerSearchRest(search, progress: progress, parts: [])
        guard map == now.map, compared == now.compared else { throw .otherMap }
        guard branch == now.branch else { throw .otherAddress }
        guard settings == now.settings else { throw .otherSettings }
        guard (1...Self.mostParts).contains(parts.count), Set(parts.map(\.branch)).count == parts.count,
              progress.thrownAway.count == compared.count, progress.paths < settings.mostPaths else { throw .damaged }
        var jobs: [PointerSearchCrew.Job] = []
        for part in parts {
            guard let job = part.begun(on: search) else { throw .damaged }
            jobs.append(job)
        }
        return jobs
    }
}

extension PointerSearchRest.MapMark {
    init(_ map: PointerMap) {
        self.init(made: PointerMapHead.milliseconds(map.made), program: map.program, count: UInt64(map.count),
                  size: UInt64(map.size), pairSum: map.pairSum)
    }
}

private extension PointerSearchRest.Part {
    /// Nil: no search like this one can have left it.
    func begun(on whole: PointerSearch) -> PointerSearchCrew.Job? {
        let map = whole.map, settings = whole.settings, longer = branch.depth - whole.branch.depth
        guard longer >= 0, longer == 0 || branch.depth < settings.depth, steps.count <= max(settings.depth - branch.depth, 0),
              branch.offsets.dropFirst(longer).elementsEqual(whole.branch.offsets),
              let behind = map.trail(from: branch.address, offsets: branch.offsets) else { return nil }
        // From the branch to the address that was asked for; it has one more than there are offsets.
        let way = [branch.address] + behind
        guard way[longer] == whole.branch.address else { return nil }
        // The last offset of a path is that of the first step.
        for (at, offset) in branch.offsets.prefix(longer).enumerated() {
            guard settings.takes(offset, at: branch.depth - 1 - at) else { return nil }
        }
        // No search comes to a place twice.
        var places = Set(way.dropFirst(longer))
        for place in way.prefix(longer) + steps.dropFirst().map(\.address) {
            guard places.insert(place).inserted else { return nil }
        }

        if let first = steps.first { guard first.address == branch.address, first.offset == 0 else { return nil } }
        for (before, step) in zip(steps, steps.dropFirst()) {
            guard before.lastHit == step.offset, map.trail(from: step.address, offsets: [step.offset]) == [before.address] else { return nil }
        }
        let search = PointerSearch(whole, from: branch, behind: behind)
        // Before they are looked up: a length below 0 would end the program.
        guard steps.allSatisfy({ $0.lower >= 0 && $0.upper >= 0 }) else { return nil }
        let (open, now) = search.opened(steps)
        for (top, (step, rest)) in zip(open, steps).enumerated() {
            let depth = branch.depth + top
            // Another count comes back when more pairs are left than there are.
            guard step.rest == rest, (0...step.taken).contains(rest.hits), (rest.hits == 0) == (rest.lastHit == nil),
                  rest.lastHit.map({ settings.takes($0, at: depth) }) ?? true,
                  depth == 0 || rest.hits <= settings.offsetsPerStep ?? .max else { return nil }
        }
        return PointerSearchCrew.Job(search: search, part: part, steps: steps, share: now.share)
    }
}

private extension PointerSearchSettings {
    /// Whether a step at this depth can go on with this offset.
    func takes(_ offset: Int64, at depth: Int) -> Bool {
        let reach = reach(at: depth), from = Int128(offset) - Int128(reach.middle)
        // The value lies below the address by the offset.
        return offset % Int64(step) == 0 && from <= Int128(reach.below) && -from <= Int128(reach.above)
    }
}

/// Why a rest cannot go on with this search.
public enum PointerSearchRestFault: Error, Equatable, CaseIterable, Sendable {
    /// Or it was compared with other maps, or in another order.
    case otherMap
    case otherAddress, otherSettings
    /// It says what no search in this map can have left.
    case damaged
}

public enum PointerSearchRestWords {
    public static func fault(_ fault: PointerSearchRestFault) -> String {
        switch fault {
        case .otherMap: "This search was begun with other saved maps."
        case .otherAddress: "This search was begun for another address."
        case .otherSettings: "This search was begun with other settings."
        case .damaged: "What was saved of this search is damaged."
        }
    }

    public static func fault(_ fault: PointerMapFault) -> String {
        switch fault {
        case .missing: "What was saved of this search is no longer there."
        case .cannotRead: "What was saved of this search cannot be read."
        case .notAMap: "This file does not hold a stopped search."
        case .newer: "This search was saved by a newer version of Prosper."
        case .damaged: "What was saved of this search is damaged."
        case .folder: "The folder for stopped searches cannot be used."
        case .cannotWrite, .closed: "The stopped search could not be saved."
        case .diskFull: "There is not enough free space to save the stopped search."
        case .tooLarge, .notWhole: "This search cannot be saved to go on later."
        case .cancelled: "This was cancelled."
        }
    }
}

// MARK: The file

/// All numbers with the lowest byte first, 8 bytes each:
///
///     head        256 bytes, the shell of `PointerMapHead`: length of the settings, count of maps, count of branches,
///                 sum of all behind the head, length of the file
///     settings    as they are encoded, JSON
///     numbers     addresses, questions, paths, share
///     maps        the searched one: moment, UUID, pairs, bytes, sum; then each it was compared with: the same, the address
///                 of the value there, the paths it threw away
///     beginning   address, count of offsets, offsets
///     branches    part, address, count of offsets, offsets, count of steps, then each: address, offset, left below, left
///                 above, hits, whether there is a last hit, the last hit
extension PointerSearchRest {
    static let version: UInt32 = 1
    private static let mark = Array("PrsprRst".utf8)
    /// More than the most branches with the most steps, all maps and the longest settings.
    static let sizeLimit = UInt64(PointerResultsHead.settingsLimit) + 1 << 18

    /// Only what was read from the file, its counts inside their limits. Whether it fits a search is seen when one goes on.
    public init(opening file: URL) throws(PointerMapFault) { try self.init(opening: file, calls: PointerMapCalls()) }

    init(opening file: URL, calls: PointerMapCalls) throws(PointerMapFault) {
        let mapping = try PointerMapMapping(file, calls: calls)
        defer { withExtendedLifetime(mapping) {} }
        try self.init(reading: mapping.bytes)
    }

    /// Into a FOLDER OF PROCESS LAB'S OWN, as `PointerResultsWriter`. Until the last step an old file of this name stays; after
    /// an error nothing new is there.
    public func write(to file: URL) throws(PointerMapFault) { try write(to: file, calls: PointerMapCalls()) }

    func write(to file: URL, calls: PointerMapCalls) throws(PointerMapFault) {
        let bytes = try encoded()
        try PointerMapPassing.prepare(file.deletingLastPathComponent())
        let new = try PointerMapPassingFile(beside: file, calls: calls)
        try new.write(bytes, at: 0)
        try new.sync()
        do throws(PointerMapFault) {
            guard try PointerSearchRest(opening: new.url, calls: calls) == self else { throw .cannotWrite }
        } catch {
            throw error == .diskFull ? error : .cannotWrite
        }
        try new.name(file)
    }

    func encoded() throws(PointerMapFault) -> [UInt8] {
        guard (1...Self.mostParts).contains(parts.count), compared.count <= PointerComparison.mostMaps,
              progress.thrownAway.count == compared.count,
              ([branch] + parts.map(\.branch)).allSatisfy({ $0.depth <= PointerSearchSettings.depths.upperBound }) else { throw .notWhole }
        var out = PointerMapBytes()
        out.bytes = try PointerResultsTables.encoded(settings)
        let settingsLength = UInt64(out.bytes.count)
        for number in [progress.addresses, progress.questions, progress.paths] { out.put(number) }
        out.put(progress.share.bitPattern)
        out.put(map)
        for (one, thrownAway) in zip(compared, progress.thrownAway) {
            out.put(one.map)
            out.put(one.address)
            out.put(thrownAway)
        }
        out.put(branch)
        for part in parts {
            out.put(part.part.bitPattern)
            out.put(part.branch)
            out.put(part.steps.count)
            for step in part.steps {
                out.put(step.address)
                out.put(step.offset)
                for count in [step.lower, step.upper, step.hits, step.lastHit == nil ? 0 : 1] { out.put(count) }
                out.put(step.lastHit ?? 0)
            }
        }
        var head = PointerMapHead.opening(mark: Self.mark, version: Self.version)
        head.put(settingsLength)
        head.put(compared.count)
        head.put(parts.count)
        head.put(out.bytes.withUnsafeBytes(PointerMapHead.sum))
        let total = UInt64(PointerMapHead.size + out.bytes.count)
        guard settingsLength <= PointerResultsHead.settingsLimit, total <= Self.sizeLimit else { throw .tooLarge }
        head.put(total)
        return PointerMapHead.sealed(head) + out.bytes
    }

    /// `file`: the whole file. Every count is compared with its limit before anything is made of it.
    init(reading file: UnsafeRawBufferPointer) throws(PointerMapFault) {
        var head = try PointerMapHead.reader(of: file, mark: Self.mark, newest: Self.version)
        let settingsLength = try head.count(atMost: PointerResultsHead.settingsLimit)
        let maps = try head.count(atMost: UInt64(PointerComparison.mostMaps)), count = try head.count(atMost: UInt64(Self.mostParts))
        let sum = try head.number(UInt64.self), total = try head.number(UInt64.self)
        guard count > 0, total == UInt64(file.count), total <= Self.sizeLimit else { throw .damaged }
        let body = UnsafeRawBufferPointer(rebasing: file[PointerMapHead.size...])
        guard settingsLength <= body.count, PointerMapHead.sum(body) == sum else { throw .damaged }
        do {
            settings = try JSONDecoder().decode(PointerSearchSettings.self, from: Data(body[..<settingsLength]))
        } catch {
            throw error as? PointerSearchFault == .newer ? .newer : .damaged
        }
        guard settings.faults.isEmpty else { throw .damaged }

        var from = PointerMapReader(body), now = PointerSearchCrewProgress()
        from.at = settingsLength
        now.addresses = try from.count(atMost: Self.mostCounted)
        now.questions = try from.count(atMost: Self.mostCounted)
        now.paths = try from.count(atMost: Self.mostCounted)
        now.share = try from.share()
        map = try from.map()
        var compared: [Compared] = [], parts: [Part] = []
        for _ in 0..<maps {
            compared.append(Compared(map: try from.map(), address: try from.number()))
            now.thrownAway.append(try from.count(atMost: Self.mostCounted))
        }
        branch = try from.branch()
        for _ in 0..<count {
            let part = try from.share(), branch = try from.branch()
            var steps: [Step] = []
            for _ in 0..<(try from.count(atMost: UInt64(PointerSearchSettings.depths.upperBound))) { steps.append(try from.step()) }
            parts.append(Part(branch: branch, part: part, steps: steps))
        }
        guard from.isAtEnd else { throw .damaged }
        (progress, self.compared, self.parts) = (now, compared, parts)
    }
}

private extension PointerMapBytes {
    mutating func put(_ map: PointerSearchRest.MapMark) {
        put(map.made)
        put(map.program)
        for number in [map.count, map.size, map.pairSum] { put(number) }
    }

    mutating func put(_ branch: PointerSearchBranch) {
        put(branch.address)
        put(branch.offsets.count)
        for offset in branch.offsets { put(offset) }
    }
}

private extension PointerMapReader {
    /// `limit` is far below the end of an `Int`, so what comes out is one.
    mutating func count(atMost limit: UInt64) throws(PointerMapFault) -> Int {
        let number = try number(UInt64.self)
        guard number <= limit, let count = Int(exactly: number) else { throw .damaged }
        return count
    }

    mutating func share() throws(PointerMapFault) -> Double {
        let share = Double(bitPattern: try number())
        // What is no number is in no range.
        guard (0...1).contains(share) else { throw .damaged }
        return share
    }

    mutating func map() throws(PointerMapFault) -> PointerSearchRest.MapMark {
        .init(made: try number(), program: try uuid(), count: try number(), size: try number(), pairSum: try number())
    }

    mutating func branch() throws(PointerMapFault) -> PointerSearchBranch {
        let address = try number(UInt64.self)
        var offsets: [Int64] = []
        for _ in 0..<(try count(atMost: UInt64(PointerSearchSettings.depths.upperBound))) { offsets.append(try number()) }
        return PointerSearchBranch(address: address, offsets: offsets)
    }

    mutating func step() throws(PointerMapFault) -> PointerSearchRest.Step {
        let address = try number(UInt64.self), offset = try number(Int64.self)
        let lower = try count(atMost: PointerSearchRest.mostCounted), upper = try count(atMost: PointerSearchRest.mostCounted)
        let hits = try count(atMost: PointerSearchRest.mostCounted), has = try count(atMost: 1), last = try number(Int64.self)
        guard has == 1 || last == 0 else { throw .damaged }
        return .init(address: address, offset: offset, lower: lower, upper: upper, hits: hits, lastHit: has == 1 ? last : nil)
    }
}
