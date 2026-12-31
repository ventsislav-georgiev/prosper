import Foundation

/// A place, or a way over pointers to one: take the start's address; for each offset read the pointer there and add the
/// offset. The same order as in `PointerPath`. Without offsets it is a plain place.
public struct AddressPath: Hashable, Sendable, PointerMapPrivate {
    public let start: KeptPlace
    public let offsets: [Int64]

    public init(start: KeptPlace, offsets: [Int64] = []) { (self.start, self.offsets) = (start, offsets) }
}

public enum AddressPathFault: Error, Equatable, Sendable, PointerMapPrivate {
    /// This part cannot stand in a path: a path has one start, a module or a number, and only numbers beside it.
    case notAPath(Range<Int>)
    /// An offset over what a path can hold.
    case tooFar(Range<Int>)
    /// What there is to say of the text itself.
    case outcome(AddressOutcome)
}

public extension AddressText {
    // MARK: Text back

    /// A name as it has to be typed. Nil when it cannot be typed: it is empty, or has signs that are not seen.
    static func written(_ name: String) -> String? {
        guard !name.isEmpty, name.unicodeScalars.count <= lengthLimit - 40 else { return nil }
        // By bytes: a dot with a mark on it is another letter to a `String`, and still a dot to the reader.
        let bytes = name.utf8, dot = UInt8(ascii: ".")
        let hasLooseDot = bytes.first == dot || bytes.last == dot || zip(bytes, bytes.dropFirst()).contains { $0 == dot && $1 == dot }
        let isPlain = PlaceText.isPlain(name) && !hasLooseDot && !AddressParser.isDivision(name) && !couldBeRegister(name)
        if isPlain { return name }
        let quoted = self.quoted(name)
        return AddressText(quoted).mistake == nil ? quoted : nil
    }

    internal static func quoted(_ name: String) -> String {
        var result = String.UnicodeScalarView("\"".unicodeScalars)
        for scalar in name.unicodeScalars { result.append(contentsOf: scalar == "\"" ? [scalar, scalar] : [scalar]) }
        result.append("\"")
        return String(result)
    }

    /// Without quotes it would mean the register while the program is stopped.
    private static func couldBeRegister(_ name: String) -> Bool {
        let name = name.lowercased()
        if ["sp", "pc", "fp", "lr", "cpsr"].contains(name) { return true }
        return name.hasPrefix("x") && Int(name.dropFirst()).map { (0...31).contains($0) } == true
    }

    /// The name with all that tells it from others.
    static func whole(_ match: AddressMatch) -> String? {
        guard let name = written(match.name) else { return nil }
        let owner: String? = switch match.kind {
        case .own, .module: ""
        case .element: match.structure.flatMap(written)
        case .segment, .symbol:
            switch match.library {
            case nil: ""
            case .program: PlaceText.program
            case .named(let library): written(library)
            }
        }
        return owner.map { $0.isEmpty ? name : $0 + (match.kind == .symbol ? "!" : ".") + name }
    }

    /// Gives the same path when it is typed. Nil when no text does: a name that cannot be typed, a place counted from
    /// the row above, or more than the limits allow.
    static func text(of path: AddressPath) -> String? {
        guard path.offsets.count <= depthLimit else { return nil }
        let place = path.start
        var result: String
        switch place.base {
        case .number(let number): result = PlaceText.hex(number)
        case .library(.program): result = PlaceText.program
        case .library(.named(let name)):
            guard let name = written(name) else { return nil }
            result = name
        case .parent: return nil
        }
        if place.offset != .zero || place.added != .zero { result += PlaceText.signed(place.offset) }
        if place.added != .zero { result += PlaceText.signed(place.added) }
        for offset in path.offsets {
            result = "[" + result + "]" + (offset == 0 ? "" : PlaceText.signed(PlaceDistance(offset)))
        }
        return AddressText(result).tree == nil ? nil : result
    }

    static func text(of place: KeptPlace) -> String? { text(of: AddressPath(start: place)) }

    // MARK: Path

    /// The text taken apart. With names, the start has to be a module they know, and is given the name they give it;
    /// without, any plain name is taken for a module: for a kept row whose program does not run.
    func path(with names: (any AddressNames)?) throws(AddressPathFault) -> AddressPath {
        guard case .one(let part)? = tree else {
            if case .range(_, let end)? = tree { throw .notAPath(end.range) }
            throw .outcome(mistake.map { .mistake($0, fix: nil) } ?? .empty)
        }
        return try path(part, names)
    }

    private func path(_ part: AddressPart, _ names: (any AddressNames)?) throws(AddressPathFault) -> AddressPath {
        var terms: [(part: AddressPart, isMinus: Bool)] = []
        Self.flatten(part, isMinus: false, into: &terms)
        var start: AddressPart?, numbers: [Int128] = []
        for term in terms {
            if case .number(nil, _) = term.part.kind { throw .outcome(.outside(term.part.range, isBelow: false)) }
            if let number = Self.constant(term.part) {
                numbers.append(term.isMinus ? -number : number)
            } else {
                guard start == nil, !term.isMinus else { throw .notAPath(term.part.range) }
                start = term.part
            }
        }
        guard let sum = AddressWork.sum(numbers) else { throw .outcome(.outside(part.range, isBelow: false)) }
        if case .pointer(let inner, _)? = start?.kind {
            let path = try path(inner, names)
            guard let offset = Int64(exactly: sum) else { throw .tooFar(part.range) }
            return AddressPath(start: path.start, offsets: path.offsets + [offset])
        }
        let outside = AddressPathFault.outcome(.outside(part.range, isBelow: sum < 0))
        func distances(_ numbers: some Collection<Int128>) throws(AddressPathFault) -> (PlaceDistance, PlaceDistance) {
            guard let offset = PlaceDistance(exactly: numbers.first ?? 0), let added = AddressWork.sum(numbers.dropFirst()),
                  let added = PlaceDistance(exactly: added) else { throw outside }
            return (offset, added)
        }
        if let start {
            guard case .name(let name) = start.kind, name.owner == nil else { throw .notAPath(start.range) }
            let (offset, added) = try distances(numbers)
            return AddressPath(start: .library(try module(name, start.range, names), offset, added: added))
        }
        // "-8+1000" is the address FF8: a place cannot start below zero.
        guard let first = numbers.first.flatMap({ UInt64(exactly: $0) }) else {
            guard let address = UInt64(exactly: sum) else { throw outside }
            return AddressPath(start: .address(address))
        }
        let (offset, added) = try distances(numbers.dropFirst())
        guard let place = KeptPlace.number(first, offset, added: added) else { throw outside }
        return AddressPath(start: place)
    }

    private func module(_ name: AddressName, _ range: Range<Int>, _ names: (any AddressNames)?) throws(AddressPathFault) -> PlaceLibrary {
        guard let names else { return name.name.library }
        var work = AddressWork(self, names)
        let match: AddressMatch
        do throws(AddressStop) { match = try work.match(name, range) } catch { throw .outcome(error.outcome) }
        guard match.kind == .module else { throw .notAPath(range) }
        return match.library ?? name.name.library
    }

    /// Parentheses around a sum change nothing here: a minus before them goes to each term inside.
    private static func flatten(_ part: AddressPart, isMinus: Bool, into terms: inout [(part: AddressPart, isMinus: Bool)]) {
        switch part.kind {
        case .group(let inner): flatten(inner, isMinus: isMinus, into: &terms)
        case .sum(let inner): for term in inner { flatten(term.part, isMinus: isMinus != term.isMinus, into: &terms) }
        default: terms.append((part, isMinus))
        }
    }

    /// The value of a part with nothing but numbers in it.
    private static func constant(_ part: AddressPart) -> Int128? {
        switch part.kind {
        case .number(let number, _): return number.map { Int128($0) }
        case .group(let inner): return constant(inner)
        case .sum(let terms):
            var values: [Int128] = []
            for term in terms {
                guard let value = constant(term.part) else { return nil }
                values.append(term.isMinus ? -value : value)
            }
            return AddressWork.sum(values)
        case .product(let factors):
            var result: Int128 = 1
            for factor in factors {
                guard let value = constant(factor) else { return nil }
                let (next, isOver) = result.multipliedReportingOverflow(by: value)
                guard !isOver, next != .min else { return nil }
                result = next
            }
            return result
        case .name, .register, .pointer: return nil
        }
    }
}
