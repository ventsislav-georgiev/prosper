import Foundation

/// #3508: which rows move when one of them turns out to lie elsewhere.
public enum KeptMoveChoice: CaseIterable, Sendable {
    case one, chosen
    /// Those in the same file; of a plain address those with a plain address close to it.
    case near
}

/// Why nothing moves.
public enum KeptMoveFault: Error, Equatable, Sendable {
    case gone
    /// It counts from the row above, or is a group.
    case notFixed
    /// One of the two places is nowhere now, so nobody can say how far it is.
    case unknown(PlaceFault)
    case samePlace
    /// This row would lie outside of all addresses.
    case outside(KeptID)
}

public extension KeptList {
    /// How far from a plain address others still belong to it, either way.
    static let nearBytes = 16 << 20

    /// Whether the row says itself where it lies.
    func isFixed(_ id: KeptID) -> Bool { self[id]?.data.map { $0.place.base != .parent } ?? false }

    /// What moves when the start of this row is really at `place`. It changes nothing: `apply` does.
    func moving(_ id: KeptID, to place: KeptPlace, _ choice: KeptMoveChoice, chosen: Set<KeptID> = []) throws(KeptMoveFault) -> KeptShift {
        guard let old = self[id]?.data?.place else { throw self[id] == nil ? .gone : .notFixed }
        guard old.base != .parent, place.base != .parent else { throw .notFixed }
        let distance = try distance(from: old, to: place)
        guard distance != .zero else { throw .samePlace }
        let ids: Set<KeptID> = switch choice {
        case .one: [id]
        case .chosen: chosen.union([id])
        case .near: near(old).union([id])
        }
        let shift: KeptShift
        do throws(KeptRefusal) { shift = try self.shift(ids, by: distance) } catch { throw .gone }
        if let row = shift.rows.first(where: { $0.outcome == .refused })?.id ?? shift.firstLost { throw .outside(row) }
        return shift
    }

    /// Two places in one file need no program for it.
    private func distance(from old: KeptPlace, to new: KeptPlace) throws(KeptMoveFault) -> PlaceDistance {
        let way: Int128
        if case .library = old.base, old.base == new.base {
            way = new.offset.value + new.added.value - old.offset.value - old.added.value
        } else {
            way = Int128(try start(new)) - Int128(try start(old))
        }
        guard let distance = PlaceDistance(exactly: way) else { throw .unknown(.pastEnd) }
        return distance
    }

    private func start(_ place: KeptPlace) throws(KeptMoveFault) -> UInt64 {
        switch place.workedOut(in: libraries, parent: nil) {
        case .at(let address): return address
        case .nowhere(let fault): throw .unknown(fault)
        }
    }

    private func near(_ place: KeptPlace) -> Set<KeptID> {
        var result: Set<KeptID> = []
        let start: UInt64? = if case .at(let at) = place.workedOut(in: libraries, parent: nil) { at } else { nil }
        for id in tree.items.keys {
            guard let other = self[id]?.data?.place else { continue }
            switch (place.base, other.base) {
            case (.library(let a), .library(let b)): if isSame(a, b) { result.insert(id) }
            case (.number, .number):
                guard let start, case .at(let at) = other.workedOut(in: nil, parent: nil) else { continue }
                if max(at, start) - min(at, start) <= UInt64(Self.nearBytes) { result.insert(id) }
            default: break
            }
        }
        return result
    }

    /// One file can be named in two ways, as long or as short as it takes to tell it apart.
    private func isSame(_ a: PlaceLibrary, _ b: PlaceLibrary) -> Bool {
        if a == b { return true }
        guard let libraries, let one = try? libraries.start(of: a), let other = try? libraries.start(of: b) else { return false }
        return one == other
    }
}

public extension KeptShift {
    /// All that will lie elsewhere, those included that only count from one that moves.
    var moving: Int { rows.count { $0.outcome == .shifted || $0.outcome == .withParent } + along }
}

public extension KeptWords {
    static func moving(_ shift: KeptShift, locale: Locale) -> String {
        let count = shift.moving
        return count == 1 ? "1 row moves by \(PlaceText.signed(shift.distance))." : "\(count.formatted(.number.locale(locale))) rows move by \(PlaceText.signed(shift.distance))."
    }

    /// `name`: of the row that would lie outside, for the window of the person alone.
    static func moving(_ fault: KeptMoveFault, name: (KeptID) -> String) -> String {
        switch fault {
        case .gone: "This row is not in the list any more."
        case .notFixed: "Type an address, or a distance in a file of the program."
        case .unknown(let why): PlaceWords.fault(why)
        case .samePlace: "It is at this address already."
        case .outside(let row): "\u{201C}\(name(row))\u{201D} would be outside of all possible addresses, so nothing moves."
        }
    }
}
