import Foundation

/// How to come from the base to a field: go so far, read the pointer there, go on from where it leads, and so on. Every
/// distance but the last ends at a pointer.
public struct StructurePath: Hashable, Sendable {
    /// Where each pointer on the way lies, from the base or from where the pointer before leads.
    public let pointers: [Int128]
    public let offset: Int128

    /// The same place for the list of values. Its rows cannot follow a pointer, so behind one the place is the address of
    /// now: `followed` is where the last pointer on the way led when it was read.
    public func place(from base: KeptPlace, followed: UInt64? = nil) throws(StructureRefusal) -> KeptPlace {
        var start = base
        if !pointers.isEmpty {
            guard let followed else { throw .pointerNotRead }
            start = .address(followed)
        }
        guard let distance = PlaceDistance(exactly: offset), let place = start.shifted(by: distance) else { throw .noAddress }
        return place
    }
}

/// A row in the view: the fields from the top down to its own. The same field can stand in many rows.
public struct StructureRowID: Hashable, Sendable {
    public let fields: [StructureFieldID]
    public init(_ fields: [StructureFieldID]) { self.fields = fields }
}

public struct StructureRow: Equatable, Sendable {
    public let id: StructureRowID
    public let field: StructureField
    public let path: StructurePath
    /// Whether there is a structure to show below it.
    public let canOpen: Bool
    public let isOpen: Bool
    /// 1 at the top.
    public var depth: Int { id.fields.count }
    /// Bytes to read; none for an inner structure, whose fields are rows of their own.
    public var size: Int { field.type.size }
}

/// Which rows are open. Closing one forgets what was open below it. Rows that are gone since do no harm.
public struct StructureOpened: Equatable, Sendable {
    private(set) var below: [StructureFieldID: StructureOpened] = [:]

    public init() {}

    public func contains(_ row: StructureRowID) -> Bool {
        var at = self
        for field in row.fields {
            guard let next = at.below[field] else { return false }
            at = next
        }
        return !row.fields.isEmpty
    }

    /// Opens the rows above it too.
    public mutating func open(_ row: StructureRowID, limits: StructureLimits = StructureLimits()) throws(StructureRefusal) {
        guard row.fields.count < limits.levels else { throw .tooFarOpen(limit: limits.levels) }
        open(row.fields[...])
    }

    public mutating func close(_ row: StructureRowID) { close(row.fields[...]) }

    private mutating func open(_ fields: ArraySlice<StructureFieldID>) {
        guard let first = fields.first else { return }
        below[first, default: StructureOpened()].open(fields.dropFirst())
    }

    private mutating func close(_ fields: ArraySlice<StructureFieldID>) {
        guard let first = fields.first else { return }
        if fields.count == 1 { below[first] = nil } else { below[first]?.close(fields.dropFirst()) }
    }
}

/// The rows on screen and what to read for them.
public struct StructurePage: Equatable, Sendable {
    public struct Piece: Equatable, Sendable {
        /// Of its first byte.
        public let path: StructurePath
        public let size: Int
    }

    struct Spot: Equatable, Sendable {
        let piece: Int
        let at: Int
    }

    /// Longest joined piece. A field that is longer alone is read whole.
    static let joined: Int128 = 65_536

    /// Of the whole view with what is open now.
    public internal(set) var count = 0
    public internal(set) var rows: [StructureRow] = []
    public internal(set) var pieces: [Piece] = []
    var spots: [Spot?] = []
    /// Rows that were made for it.
    var made = 0

    /// The bytes of the row with this number in `rows`, out of one answer per piece. Nil when they could not all be read.
    public func bytes(of row: Int, in answers: [[UInt8]?]) -> [UInt8]? {
        guard rows.indices.contains(row), spots.indices.contains(row), let spot = spots[row],
              answers.count == pieces.count, let bytes = answers[spot.piece] else { return nil }
        let size = rows[row].size
        guard bytes.count >= size, spot.at <= bytes.count - size else { return nil }
        return Array(bytes[spot.at..<spot.at + size])
    }

    /// Fields of one object that touch or overlap are read together.
    mutating func join() {
        var objects: [[Int128]: [Int]] = [:], known: [[Int128]] = []
        for (at, row) in rows.enumerated() where row.size > 0 {
            if objects[row.path.pointers] == nil { known.append(row.path.pointers) }
            objects[row.path.pointers, default: []].append(at)
        }
        spots = Array(repeating: nil, count: rows.count)
        for pointers in known {
            let ordered = (objects[pointers] ?? []).sorted { rows[$0].path.offset < rows[$1].path.offset }
            var start: Int128 = 0, end: Int128 = 0, isOpen = false
            for at in ordered {
                let low = rows[at].path.offset, high = low + Int128(rows[at].size)
                if isOpen, low <= end, max(end, high) - start <= Self.joined {
                    end = max(end, high)
                    pieces.removeLast()
                } else {
                    (start, end, isOpen) = (low, high, true)
                }
                pieces.append(Piece(path: StructurePath(pointers: pointers, offset: start), size: Int(end - start)))
                spots[at] = Spot(piece: pieces.count - 1, at: Int(low - start))
            }
        }
    }
}

public extension StructureList {
    /// The rows with these numbers of the view of one structure. Only they are made; of the others only the open ones are
    /// looked at, so neither a long structure nor a deep one costs more than what is seen of it.
    func page(of root: StructureID, open: StructureOpened, rows range: Range<Int>) -> StructurePage {
        var page = StructurePage()
        guard name(of: root) != nil else { return page }
        let whole = branch(root, first: 0, open, level: 1)
        page.count = whole.count
        let wanted = range.clamped(to: 0..<whole.count)
        if !wanted.isEmpty { make(wanted, of: whole, Way(fields: [], pointers: [], base: 0), into: &page) }
        page.join()
        return page
    }

    /// One open structure and those open inside of it.
    private struct Branch {
        let structure: StructureID
        /// Fields before this one are not shown: the pointer leads into the middle.
        let first: Int
        /// In order, `at` counted in the fields of the structure.
        var below: [(at: Int, branch: Branch)] = []
        var count = 0
    }

    private struct Way {
        let fields: [StructureFieldID]
        let pointers: [Int128]
        /// Of the structure, counted from where the last pointer leads.
        let base: Int128
    }

    private func branch(_ structure: StructureID, first: Int, _ open: StructureOpened, level: Int) -> Branch {
        var branch = Branch(structure: structure, first: first)
        branch.count = fields(of: structure).count - first
        guard level < limits.levels else { return branch }
        for (field, more) in open.below {
            guard let type = self[field]?.type, let next = type.structure, self.structure(of: field) == structure,
                  let at = position(of: field, in: structure), at >= first else { continue }
            let below = self.branch(next, first: firstShown(type), more, level: level + 1)
            branch.below.append((at, below))
            branch.count += below.count
        }
        branch.below.sort { $0.at < $1.at }
        return branch
    }

    /// Behind a pointer into the middle the first field that reaches over that place; all when none does.
    private func firstShown(_ type: StructureType) -> Int {
        guard case .pointer(let link?) = type, link.into > 0 else { return 0 }
        return fields(of: link.structure).firstIndex { model.range(of: $0).upperBound > Int128(link.into) } ?? 0
    }

    /// `wanted` is counted in the rows of this branch.
    private func make(_ wanted: Range<Int>, of branch: Branch, _ way: Way, into page: inout StructurePage) {
        let ids = fields(of: branch.structure)
        var field = branch.first, row = 0, next = 0
        while field < ids.count, row < wanted.upperBound {
            // Fields up to and with the next open one are one row each.
            let open = next < branch.below.count ? branch.below[next] : nil
            let end = open.map { $0.at + 1 } ?? ids.count
            let from = field + max(0, wanted.lowerBound - row), to = min(end, field + wanted.upperBound - row)
            if from < to {
                for at in from..<to { add(ids[at], isOpen: open?.at == at, way, to: &page) }
            }
            row += end - field
            field = end
            guard let open else { return }
            let part = wanted.clamped(to: row..<row + open.branch.count)
            if !part.isEmpty, let inside = self.way(through: ids[open.at], way) {
                make(part.lowerBound - row..<part.upperBound - row, of: open.branch, inside, into: &page)
            }
            row += open.branch.count
            next += 1
        }
    }

    private func way(through id: StructureFieldID, _ way: Way) -> Way? {
        guard let field = self[id] else { return nil }
        let at = way.base + Int128(field.offset)
        guard case .pointer(let link) = field.type else { return Way(fields: way.fields + [id], pointers: way.pointers, base: at) }
        return Way(fields: way.fields + [id], pointers: way.pointers + [at], base: -Int128(link?.into ?? 0))
    }

    private func add(_ id: StructureFieldID, isOpen: Bool, _ way: Way, to page: inout StructurePage) {
        guard let field = self[id] else { return }
        page.made += 1
        page.rows.append(StructureRow(id: StructureRowID(way.fields + [id]), field: field,
                                      path: StructurePath(pointers: way.pointers, offset: way.base + Int128(field.offset)),
                                      canOpen: field.type.structure != nil, isOpen: isOpen))
    }
}
