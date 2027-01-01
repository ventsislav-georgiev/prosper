import Foundation

/// Answers for one address text, and what it went through. It holds only the own names that are in the text: a word read as a number
/// is asked for too, and must not count.
final class OwnNamesAsk: AddressNames, PointerMapPrivate {
    private let own: [String: (name: String, state: OwnNameState)]
    private let others: any AddressNames
    private let ground: OwnNameGround
    private(set) var builds: Set<UUID> = []
    /// Something in it cannot be told from another version.
    private(set) var isUnsure = false
    private(set) var needs: String?

    init(_ own: [String: (name: String, state: OwnNameState)], _ others: any AddressNames, _ ground: OwnNameGround) {
        (self.own, self.others, self.ground) = (own, others, ground)
    }

    private func note(_ found: AddressFound) -> AddressFound {
        for match in found.matches {
            if let at = ground.library(at: match.value), let build = ground.libraries[at].build { builds.insert(build) } else { isUnsure = true }
        }
        return found
    }

    func own(_ name: String) -> AddressFound {
        guard let known = own[OwnNameRule.key(name)] else { return .none }
        switch known.state {
        case .here(let address): return AddressFound([AddressMatch(kind: .own, name: known.name, value: address)])
        case .loading: return .loading
        default:
            // Never the function or library of that name instead: the outcome no longer counts.
            needs = needs ?? known.name
            return .none
        }
    }

    func modules(_ library: PlaceLibrary) -> AddressFound { note(others.modules(library)) }
    func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound { note(others.symbols(name, in: library)) }
    func segments(_ name: String, of library: PlaceLibrary) -> AddressFound { note(others.segments(name, of: library)) }
    func elements(_ name: String, of structure: String) -> AddressFound { others.elements(name, of: structure) }
    func register(_ name: String) -> AddressRegister { others.register(name) }
    func pointer(at address: UInt64) -> AddressPointer { others.pointer(at: address) }
    func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch] { others.similar(to: word, in: library) }
    func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch] { others.candidates(for: typed, in: library) }
    func beginning(of text: String) -> String? { others.beginning(of: text) }
}

/// Own names together with all others, for a field that takes an address. `others` is never asked for own ones.
///
/// Only names that are surely here are given: a field may be used to write. For a word that nothing is called by, ask
/// `OwnNames.state(of:)`: it says why an own name of that spelling has no address.
public struct OwnNamesAnswers: AddressNames, Sendable, PointerMapPrivate {
    private let names: OwnNames
    private let others: any AddressNames & Sendable

    public init(_ names: OwnNames, others: any AddressNames & Sendable) { (self.names, self.others) = (names, others) }

    public func own(_ name: String) -> AddressFound { names.own(name) }
    public func modules(_ library: PlaceLibrary) -> AddressFound { others.modules(library) }
    public func symbols(_ name: String, in library: PlaceLibrary?) -> AddressFound { others.symbols(name, in: library) }
    public func segments(_ name: String, of library: PlaceLibrary) -> AddressFound { others.segments(name, of: library) }
    public func elements(_ name: String, of structure: String) -> AddressFound { others.elements(name, of: structure) }
    public func register(_ name: String) -> AddressRegister { others.register(name) }
    public func pointer(at address: UInt64) -> AddressPointer { others.pointer(at: address) }

    /// Only the first of them are looked at: each side gets its half.
    public func similar(to word: String, in library: PlaceLibrary?) -> [AddressMatch] {
        let more = others.similar(to: word, in: library)
        return library != nil ? more : names.similar(to: word, limit: AddressText.similarLimit / 2) + more
    }

    public func candidates(for typed: String, in library: PlaceLibrary?) -> [AddressMatch] {
        let more = others.candidates(for: typed, in: library)
        return library != nil ? more : names.candidates(for: typed, limit: AddressText.candidateLimit / 2) + more
    }

    public func beginning(of text: String) -> String? {
        let mine = names.beginning(of: text), more = others.beginning(of: text)
        return (mine?.utf16.count ?? 0) >= (more?.utf16.count ?? 0) ? mine ?? more : more
    }
}

/// An own name at or before an address.
public struct OwnNameNear: Equatable, Sendable, PointerMapPrivate {
    public let id: OwnNameID
    public let name: String
    public let distance: UInt64
}

public extension OwnNames {
    // MARK: From a name

    /// In any case of letters.
    func id(of name: String) -> OwnNameID? { byKey[OwnNameRule.key(name)] }

    /// Nil when there is no such name.
    func state(of name: String) -> OwnNameState? { id(of: name).flatMap { state(of: $0) } }

    /// The one question before a write. A name with a pointer in it leads where the pointer led when it was last worked out: call
    /// `workOut(with:again:)` just before.
    func mayBeWritten(_ id: OwnNameID) -> UInt64? { state(of: id)?.writable }

    internal func own(_ name: String) -> AddressFound {
        guard let id = id(of: name), let state = state(of: id) else { return .none }
        return state == .loading ? .loading : AddressFound(match(id).map { [$0] } ?? [])
    }

    private func match(_ id: OwnNameID) -> AddressMatch? {
        guard let name = self[id]?.name, !name.isEmpty, let address = mayBeWritten(id) else { return nil }
        return AddressMatch(kind: .own, name: name, value: address)
    }

    /// The likeliest first. Which are really near is for the caller to say; what has quite other letters is left out.
    internal func similar(to word: String, limit: Int) -> [AddressMatch] {
        let key = OwnNameRule.key(word), typed = OwnNameItem.letters(key), count = key.unicodeScalars.count
        guard (1...80).contains(count) else { return [] }
        let allowed = max(1, min(4, (count + 2) / 3))
        var found: [(rate: Int, id: OwnNameID)] = []
        for (id, item) in items {
            // A letter changed takes one kind of letter away and brings one.
            let rate = (item.letters ^ typed).nonzeroBitCount
            if abs(item.count - count) <= allowed && rate <= 2 * allowed || count > 2 && item.key.hasPrefix(key) { found.append((rate, id)) }
        }
        return first(limit, found.sorted { ($0.rate, $0.id) < ($1.rate, $1.id) }.map(\.id))
    }

    /// Those that begin so first.
    internal func candidates(for typed: String, limit: Int) -> [AddressMatch] {
        let key = Array(OwnNameRule.key(typed).utf8)
        guard !key.isEmpty, key.count <= 4 * OwnNameRule.lengthLimit else { return [] }
        var starts: [OwnNameID] = [], others: [OwnNameID] = []
        for (id, item) in items {
            let place = item.key.utf8.withContiguousStorageIfAvailable { name -> Int? in
                guard let base = name.baseAddress, let found = memmem(base, name.count, key, key.count) else { return nil }
                return UnsafeRawPointer(base).distance(to: found)
            }
            guard let place = place ?? nil else { continue }
            if place == 0 { starts.append(id) } else { others.append(id) }
        }
        return first(limit, starts.sorted() + others.sorted())
    }

    private func first(_ limit: Int, _ ids: [OwnNameID]) -> [AddressMatch] { Array(ids.lazy.compactMap { match($0) }.prefix(limit)) }

    /// The longest name that needs quotes and that the text begins with, a sign, a blank or nothing behind it.
    internal func beginning(of text: String) -> String? {
        let start = text.unicodeScalars.prefix(OwnNameRule.lengthLimit + 1)
        for count in stride(from: min(start.count, OwnNameRule.lengthLimit), to: 0, by: -1) {
            if let next = start.dropFirst(count).first, !next.properties.isWhitespace, !AddressLexer.isMinus(next),
               !"+*])".unicodeScalars.contains(next) { continue }
            let word = String(start.prefix(count))
            guard let id = id(of: word), let name = match(id)?.name, name.utf16.elementsEqual(word.utf16),
                  AddressText.written(name) != name else { continue }
            return name
        }
        return nil
    }

    // MARK: From an address

    /// Every name of exactly this address. The first made is first: it is the one to show. #3504: notes without a name come last.
    func names(at address: UInt64) -> [OwnNameID] {
        var at = spots.partition(before: OwnNameSpot(address: address, id: OwnNameID(number: 0))), result: [OwnNameID] = []
        while at < spots.count, spots[at].address == address {
            result.append(spots[at].id)
            at += 1
        }
        let alone = result.filter { self[$0]?.name.isEmpty == true }
        return alone.isEmpty || alone.count == result.count ? result : result.filter { self[$0]?.name.isEmpty == false } + alone
    }

    /// #3504: whose note is shown at this address, and changed there: the first that has one, else the one whose name is shown.
    func noteID(at address: UInt64) -> OwnNameID? {
        let all = names(at: address)
        return all.first { self[$0].map { !OwnName.isBlank($0.note) } == true } ?? all.first
    }

    /// What a name for this address would be. Nil: the program is not known yet.
    func mark(at address: UInt64) -> OwnNamePlace.Mark? { ground?.place(of: address).mark }

    /// The nearest name at or before the address, in the same library and no further away than `most`. Outside of all libraries only
    /// one at the very address: nothing says where memory of one kind ends there.
    func near(_ address: UInt64, atMost most: UInt64) -> OwnNameNear? {
        let library = ground?.library(at: address)
        var at = spots.partition(before: OwnNameSpot(address: address, id: OwnNameID(number: .max)))
        while at > 0, address - spots[at - 1].address <= (library == nil ? 0 : most) {
            let found = spots[at - 1].address
            guard library == nil || ground?.library(at: found) == library else { at -= 1; continue }
            // The first made of those there.
            guard let id = names(at: found).first, let name = self[id]?.name else { return nil }
            guard !name.isEmpty else { at = spots.partition(before: OwnNameSpot(address: found, id: OwnNameID(number: 0))); continue }
            return OwnNameNear(id: id, name: name, distance: address - found)
        }
        return nil
    }
}

struct OwnNameSpot: Comparable, Sendable, PointerMapPrivate {
    let address: UInt64
    let id: OwnNameID

    static func < (a: OwnNameSpot, b: OwnNameSpot) -> Bool { (a.address, a.id) < (b.address, b.id) }
}

extension [OwnNameSpot] {
    /// How many come before it, in a sorted list.
    func partition(before spot: OwnNameSpot) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = low + (high - low) / 2
            if self[middle] < spot { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

public extension OwnNames {
    /// The first own name in this text that has no address now, and why. #3443: a field says it, since something else of the same
    /// spelling would answer in its place. One that is still loading is no such name.
    func notHere(in text: AddressText) -> (name: String, state: OwnNameState)? {
        for use in OwnNameUses(text).all.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            guard let id = byKey[use.key], let name = self[id]?.name, let state = state(of: id), state.writable == nil, state != .loading else { continue }
            return (name, state)
        }
        return nil
    }
}
