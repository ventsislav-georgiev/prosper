import Foundation

/// An answer, and whether it is the last word.
public struct ProgramAnswer<Value: Sendable>: Sendable {
    /// Of the list of modules it is for. An answer of another list is of no use.
    public let number: UInt64
    public let value: Value
    /// Modules looked into whose names are all there.
    public let loaded: Int
    /// Modules still being read or waiting for it, which could add to the answer.
    public let loading: Int
    /// Modules that could add to it, which nobody reads.
    public let missing: Int
    /// The program is changing its list of modules just now.
    public let isChanging: Bool
    let used: [ProgramModule.ID]

    public var isFinal: Bool { loading == 0 && !isChanging }
}

/// What an address is called.
public struct ProgramPlaceName: Equatable, Sendable, PointerMapPrivate {
    public let address: UInt64
    /// Nil outside of all modules.
    public let module: ProgramModule.ID?
    /// Module plus offset, always there.
    public let place: KeptPlace
    /// The nearest name before it in the same section. Nil when there is none, or none yet.
    public let near: ImageNear?

    /// For drawing: a name in its readable form, else the module.
    public var shown: String {
        guard let near else { return ImageReadable.shown(PlaceText.short(place)) }
        let name = ImageReadable.shown(ImageReadable.text(near.name.name))
        return near.offset == 0 ? name : name + "+" + PlaceText.hex(near.offset)
    }
}

/// Where a name was found.
public struct ProgramNamePlace: Equatable, Sendable, PointerMapPrivate {
    public let module: ProgramModule.ID
    public let address: UInt64
    /// Only the way to a function that is elsewhere.
    public let isStub: Bool
}

public enum ProgramNameKind: CaseIterable, Sendable {
    case function, data, imported
    /// A function without a name.
    case nameless
    /// A name that a library passes on from another one.
    case elsewhere

    init(_ name: ImageName) {
        self = switch name.kind {
        case _ where name.isNameless: .nameless
        case _ where name.isElsewhere: .elsewhere
        case .function: .function
        case .data: .data
        case .imported: .imported
        }
    }
}

/// Which names to list.
public struct ProgramNameFilter: Equatable, Sendable, PointerMapPrivate {
    /// A part of the name, raw or readable, A and a being one letter. Empty: every name.
    public var text: String
    public var kinds: Set<ProgramNameKind>
    /// Nil: all that are loaded.
    public var module: ProgramModule.ID?

    public init(_ text: String = "", kinds: Set<ProgramNameKind> = Set(ProgramNameKind.allCases), module: ProgramModule.ID? = nil) {
        (self.text, self.kinds, self.module) = (text, kinds, module)
    }
}

public struct ProgramNameRow: Equatable, Sendable, PointerMapPrivate {
    public let module: ProgramModule.ID
    public let name: ImageName
    public let kind: ProgramNameKind

    /// For drawing.
    public var shown: String { ImageReadable.shown(ImageReadable.text(name.name)) }
}

/// What a filter found, given out in pages. While it is held it keeps the names it is of.
public struct ProgramNameHits: Sendable, PointerMapPrivate {
    fileprivate var parts: [(module: ProgramModule.ID, table: ImageTable, rows: [Int])] = []
    public fileprivate(set) var count = 0

    /// Those of the numbers that there are, module after module, by address in each.
    public func page(_ numbers: Range<Int>) -> [ProgramNameRow] {
        let wanted = numbers.clamped(to: 0..<count)
        var result: [ProgramNameRow] = [], first = 0
        for part in parts {
            let own = wanted.clamped(to: first..<first + part.rows.count)
            for number in own {
                guard let name = part.table.name(part.rows[number - first]) else { continue }
                result.append(ProgramNameRow(module: part.module, name: name, kind: ProgramNameKind(name)))
            }
            first += part.rows.count
        }
        return result
    }
}

/// The names a program has at one moment. Never changes and reads nothing: any thread may ask.
public struct ProgramNamesView: Sendable, PointerMapPrivate {
    let list: ProgramModules?
    let isChanging: Bool
    let slots: [ProgramModule.ID: ProgramNames.Slot]
    /// Those whose table is still to come, those whose readable forms are, and those whose methods are.
    let loading: Set<ProgramModule.ID>, unfolded: Set<ProgramModule.ID>, unclassed: Set<ProgramModule.ID>

    private func answer<Value>(_ value: Value, _ asked: [ProgramModule], needs layer: ProgramNames.Layer = .whole) -> ProgramAnswer<Value> {
        let coming = layer == .classes ? unclassed : layer == .readable ? unfolded : loading
        let open = asked.filter { one in
            one.head != nil && (slots[one.id]?.layer ?? .none) < (layer == .classes && !one.hasClasses ? .readable : layer)
        }, waiting = open.count { coming.contains($0.id) }
        return ProgramAnswer(number: list?.number ?? 0, value: value, loaded: asked.count - open.count, loading: waiting,
                             missing: open.count - waiting, isChanging: isChanging, used: asked.map(\.id).filter { slots[$0]?.table != nil })
    }

    // MARK: By address

    /// One answer for each address, in their order.
    public func names(of addresses: [UInt64]) -> ProgramAnswer<[ProgramPlaceName]> {
        var asked: [Int] = [], seen: Set<Int> = []
        let result = addresses.map { address -> ProgramPlaceName in
            guard let list, let number = list.spot(of: address)?.module else {
                return ProgramPlaceName(address: address, module: nil, place: .address(address), near: nil)
            }
            if seen.insert(number).inserted { asked.append(number) }
            let id = list.all[number].id
            return ProgramPlaceName(address: address, module: id, place: list.place(of: address, in: number), near: near(address, id))
        }
        return answer(result, asked.compactMap { list?.all[$0] })
    }

    /// While only the first layer is there, a function without a name may still get one, and without a table of starts another
    /// name may still come nearer: then there is no name yet.
    private func near(_ address: UInt64, _ id: ProgramModule.ID) -> ImageNear? {
        guard let slot = slots[id], let table = slot.table, let near = table.near(address) else { return nil }
        guard slot.layer < .whole else { return near }
        return near.name.isNameless || (table.head.starts == nil && near.offset > 0) ? nil : near
    }

    /// The function an address lies in: its start, and how far it reaches at most.
    public func function(at address: UInt64) -> ProgramAnswer<ImageFunction?> {
        function(address) { $0.function(at: address) }
    }

    /// The first one that starts behind the address, in the same module.
    public func function(after address: UInt64) -> ProgramAnswer<ImageFunction?> {
        function(address) { table in
            let next = Self.count(table.starts, upTo: address)
            return next < table.starts.count ? table.function(at: table.starts[next]) : nil
        }
    }

    /// The one before the function the address lies in; between functions, the last one that starts before it.
    public func function(before address: UInt64) -> ProgramAnswer<ImageFunction?> {
        function(address) { table in
            let started = Self.count(table.starts, upTo: address), last = started - (table.function(at: address) == nil ? 1 : 2)
            return last >= 0 ? table.function(at: table.starts[last]) : nil
        }
    }

    private func function(_ address: UInt64, _ find: (ImageTable) -> ImageFunction?) -> ProgramAnswer<ImageFunction?> {
        guard let module = list?.module(at: address) else { return answer(nil, []) }
        guard let slot = slots[module.id], let table = slot.table, slot.layer >= .whole || table.head.starts != nil else {
            return answer(nil, [module])
        }
        return answer(find(table), [module])
    }

    /// How many of the sorted numbers are no higher than this one.
    private static func count(_ all: [UInt64], upTo number: UInt64) -> Int {
        var low = 0, high = all.count
        while low < high {
            let middle = low + (high - low) / 2
            if all[middle] <= number { low = middle + 1 } else { high = middle }
        }
        return low
    }

    // MARK: By name

    /// Every place with exactly this name: "name" in all modules, "libx.dylib!name" in those of that name. The name as it
    /// stands in the file, with or without the underscore the compiler puts before it, or its readable form.
    /// Functions and data come before the stubs that only lead to one.
    public func addresses(of text: String) -> ProgramAnswer<[ProgramNamePlace]> {
        var name = text, asked = list?.ordered ?? []
        // A readable name may hold the sign too, so what stands before it has to be a module.
        if let sign = text.firstIndex(of: "!"), let some = list?.modules(typed: String(text[..<sign])), !some.isEmpty {
            (name, asked) = (String(text[text.index(after: sign)...]), some)
        }
        guard !name.isEmpty else { return answer([], []) }
        var result: [ProgramNamePlace] = []
        for module in asked {
            guard let slot = slots[module.id], let table = slot.table else { continue }
            var places = table.addresses(of: name)
            if places.isEmpty { places = table.addresses(of: "_" + name) }
            places += slot.readable?.addresses(of: name, in: table) ?? []
            for place in Set(places).sorted() {
                let spot = table.head.spot(of: place)
                let isStub = spot.flatMap { spot in spot.section.map { table.head.segments[spot.segment].sections[$0].isStubs } } ?? false
                result.append(ProgramNamePlace(module: module.id, address: place, isStub: isStub))
            }
        }
        // Only the name of a method can still come out of the classes.
        let isMethod = name.hasPrefix("-[") || name.hasPrefix("+[")
        return answer(result.filter { !$0.isStub } + result.filter(\.isStub), asked, needs: isMethod ? .classes : .readable)
    }

    /// The names that hold a text. Nil when it was no longer wanted. It goes through all names, so not on the main thread.
    ///
    /// The readable form is looked at when the text has a sign in it, as "Shape::area" does, and the raw name holds its
    /// longest word. A Swift name in which the compiler left out a word it had before is then found by its other words only.
    public func names(_ filter: ProgramNameFilter, isWanted: @escaping () -> Bool = { true }) -> ProgramAnswer<ProgramNameHits>? {
        let asked = filter.module.map { id in list?.module(id).map { [$0] } ?? [] } ?? list?.ordered ?? []
        let words = filter.text.split { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }.map(String.init)
        let word = words.max { $0.utf8.count < $1.utf8.count }.flatMap { $0 == filter.text || $0.utf8.count < 3 ? nil : $0 }
        let isEvery = filter.kinds == Set(ProgramNameKind.allCases)
        let work = ImageWork(isWanted)
        var hits = ProgramNameHits()
        for module in asked {
            guard let slot = slots[module.id], let table = slot.table else { continue }
            guard var rows = table.numbers(holding: filter.text, isWanted: isWanted) else { return nil }
            do throws(ImageFault) {
                if let word {
                    guard let some = table.numbers(holding: word, isWanted: isWanted) else { return nil }
                    let raw = Set(rows)
                    for row in some where !raw.contains(row) {
                        try work.step(256)
                        guard let name = table.name(row)?.name else { continue }
                        if ImageReadable.text(name).range(of: filter.text, options: .caseInsensitive) != nil { rows.append(row) }
                    }
                    rows.sort()
                }
                // A function without a name may still get one while only the first layer is there.
                let isFirst = slot.layer < .whole
                if !isEvery || isFirst {
                    rows = try rows.filter { row throws(ImageFault) in
                        try work.step(16)
                        guard let kind = table.name(row).map(ProgramNameKind.init) else { return false }
                        return filter.kinds.contains(kind) && !(isFirst && kind == .nameless)
                    }
                }
            } catch { return nil }
            guard !rows.isEmpty else { continue }
            hits.parts.append((module.id, table, rows))
            hits.count += rows.count
        }
        return answer(hits, asked)
    }
}
