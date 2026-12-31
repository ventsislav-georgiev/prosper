import Foundation

/// The structures and their fields, and what each changed one was before. A change is made on a copy, `settle` looks
/// at the whole of it, and only then it takes the place of the old one.
struct StructureModel: Equatable, Sendable {
    struct Head: Equatable, Sendable {
        /// Empty for a local one.
        var name: String
        /// The one field a local structure belongs to. Nil: shared.
        var owner: StructureFieldID?
    }

    struct Item: Equatable, Sendable {
        let structure: StructureID
        var field: StructureField
    }

    /// From the lowest to behind the highest byte, the start of the structure always counted in. Sums of a few 64-bit
    /// numbers never run over in 128 bits.
    struct Span: Equatable, Sendable {
        var low: Int128 = 0
        var high: Int128 = 0
        /// Structures inside each other from here on; 1 without an inner one.
        var depth = 1
    }

    struct Change<ID: Equatable & Sendable, Value: Equatable & Sendable>: Equatable, Sendable {
        let id: ID
        let before: Value?
        let after: Value?
    }

    struct Changes: Equatable, Sendable {
        var heads: [Change<StructureID, Head>] = []
        var fields: [Change<StructureFieldID, Item>] = []
        var isEmpty: Bool { heads.isEmpty && fields.isEmpty }
    }

    private(set) var heads: [StructureID: Head] = [:]
    private(set) var items: [StructureFieldID: Item] = [:]
    /// By offset, then by the order of making.
    private(set) var order: [StructureID: [StructureFieldID]] = [:]
    private(set) var spans: [StructureID: Span] = [:]
    private(set) var users: [StructureID: [StructureFieldID]] = [:]
    private var lastID: UInt64 = 0

    private var headsBefore: [StructureID: Head?] = [:]
    private var itemsBefore: [StructureFieldID: Item?] = [:]
    private var disordered: Set<StructureID> = []
    /// Local structures whose field may have let go of them.
    private var loosened: [StructureID] = []

    // MARK: Looking

    /// The bytes the field covers, those of a structure inside it included; empty for an inner one without fields.
    func range(of id: StructureFieldID) -> Range<Int128> {
        guard let field = items[id]?.field else { return 0..<0 }
        return Self.range(of: field, spans)
    }

    static func range(of field: StructureField, _ spans: [StructureID: Span]) -> Range<Int128> {
        let start = Int128(field.offset)
        if case .inner(let structure) = field.type {
            let span = spans[structure] ?? Span()
            return start + span.low..<start + span.high
        }
        return start..<start + Int128(field.type.size)
    }

    func isBefore(_ a: StructureFieldID, _ b: StructureFieldID) -> Bool {
        let x = items[a]?.field.offset ?? 0, y = items[b]?.field.offset ?? 0
        return x == y ? a.number < b.number : x < y
    }

    // MARK: Changing

    mutating func newNumber() -> UInt64 {
        lastID += 1
        return lastID
    }

    mutating func addStructure(_ head: Head) -> StructureID {
        let id = StructureID(number: newNumber())
        set(id, head)
        return id
    }

    @discardableResult
    mutating func addField(_ field: StructureField, to structure: StructureID) -> StructureFieldID {
        let id = StructureFieldID(number: newNumber())
        set(id, Item(structure: structure, field: field))
        return id
    }

    mutating func set(_ id: StructureID, _ head: Head?) {
        if !headsBefore.keys.contains(id) { headsBefore.updateValue(heads[id], forKey: id) }
        heads[id] = head
        if head == nil { order[id] = nil } else if order[id] == nil { order[id] = [] }
    }

    mutating func set(_ id: StructureFieldID, _ item: Item?) {
        let old = items[id]
        if !itemsBefore.keys.contains(id) { itemsBefore.updateValue(old, forKey: id) }
        items[id] = item
        if let used = old?.field.type.structure, used != item?.field.type.structure { loosened.append(used) }
        guard let structure = (item ?? old)?.structure else { return }
        if old == nil { order[structure, default: []].append(id) }
        if old == nil || item == nil || old?.field.offset != item?.field.offset { disordered.insert(structure) }
    }

    mutating func change(_ id: StructureFieldID, _ body: (inout StructureField) -> Void) {
        guard var item = items[id] else { return }
        body(&item.field)
        set(id, item)
    }

    /// With all its fields. Every link to it ends.
    mutating func delete(_ structure: StructureID, _ limits: StructureLimits) {
        for user in users[structure] ?? [] {
            guard let type = items[user]?.field.type else { continue }
            let left = withoutLink(type, limits)
            change(user) { $0.type = left }
        }
        remove(structure)
    }

    /// What is left of a type when its structure goes: a pointer to something unknown, or as many bytes.
    func withoutLink(_ type: StructureType, _ limits: StructureLimits) -> StructureType {
        switch type {
        case .pointer: .pointer(nil)
        case .inner(let structure): .bytes(Int(min(max(spans[structure]?.high ?? 1, 1), Int128(max(1, limits.length)))))
        case .value, .text, .wideText, .bytes: type
        }
    }

    private mutating func remove(_ structure: StructureID) {
        for id in order[structure] ?? [] { set(id, nil) }
        set(structure, nil)
    }

    // MARK: One act

    /// Ends the act: local structures that no field has any more go, and what changed is looked at. After a refusal this
    /// copy is not to be used.
    mutating func settle(_ limits: StructureLimits) throws(StructureRefusal) -> Changes {
        while let structure = loosened.popLast() {
            guard let owner = heads[structure]?.owner, items[owner]?.field.type.structure != structure else { continue }
            remove(structure)
        }
        try checkChanged(limits)
        putInOrder()
        try measure(limits)
        defer { (headsBefore, itemsBefore) = ([:], [:]) }
        return Changes(heads: headsBefore.compactMap { id, old in
            old == heads[id] ? nil : Change(id: id, before: old, after: heads[id])
        }, fields: itemsBefore.compactMap { id, old in
            old == items[id] ? nil : Change(id: id, before: old, after: items[id])
        })
    }

    /// Both states were looked at when the act was made.
    mutating func apply(_ changes: Changes, back: Bool, _ limits: StructureLimits) throws(StructureRefusal) {
        for change in changes.heads { set(change.id, back ? change.before : change.after) }
        for change in changes.fields { set(change.id, back ? change.before : change.after) }
        _ = try settle(limits)
    }

    private func checkChanged(_ limits: StructureLimits) throws(StructureRefusal) {
        guard heads.count <= limits.structures else { throw .tooManyStructures(limit: limits.structures) }
        guard items.count <= limits.allFields else { throw .tooManyFieldsInAll(limit: limits.allFields) }
        func check(_ name: String) throws(StructureRefusal) {
            // By scalars: one sign can be made of any number of them.
            guard name.unicodeScalars.count <= limits.name else { throw .nameTooLong(limit: limits.name) }
        }
        for id in headsBefore.keys {
            guard let head = heads[id] else { continue }
            guard head.owner != nil || !head.name.allSatisfy(\.isWhitespace) else { throw .nameMissing }
            try check(head.name)
        }
        for id in itemsBefore.keys {
            guard let item = items[id] else { continue }
            guard heads[item.structure] != nil else { throw .noSuchStructure }
            try check(item.field.name)
            switch item.field.type {
            case .text(let length), .bytes(let length), .wideText(let length):
                guard length >= 1, length <= limits.length else { throw .length(limit: limits.length) }
                if case .wideText = item.field.type, length % 2 != 0 { throw .oddLength }
            case .value, .pointer, .inner: break
            }
        }
    }

    private mutating func putInOrder() {
        for structure in disordered {
            guard let ids = order[structure] else { continue }
            order[structure] = ids.filter { items[$0] != nil }.sorted(by: isBefore)
        }
        disordered = []
    }

    /// Who uses whom, and how far each structure reaches: those without an inner structure first, then those that hold
    /// only measured ones. What is left over holds itself.
    private mutating func measure(_ limits: StructureLimits) throws(StructureRefusal) {
        var users: [StructureID: [StructureFieldID]] = [:]
        var holders: [StructureID: [StructureID]] = [:], waits: [StructureID: Int] = [:]
        for (structure, ids) in order {
            guard ids.count <= limits.fields else { throw .tooManyFields(limit: limits.fields) }
            for id in ids {
                guard let type = items[id]?.field.type, let used = type.structure else { continue }
                guard let head = heads[used] else { throw .noSuchStructure }
                guard head.owner == nil || head.owner == id else { throw .localElsewhere }
                users[used, default: []].append(id)
                if case .inner = type {
                    holders[used, default: []].append(structure)
                    waits[structure, default: 0] += 1
                }
            }
        }
        var spans: [StructureID: Span] = [:], ready = heads.keys.filter { waits[$0] == nil }
        while let structure = ready.popLast() {
            var span = Span()
            for id in order[structure] ?? [] {
                guard let field = items[id]?.field else { continue }
                let range = Self.range(of: field, spans)
                guard range.lowerBound >= Int128(Int64.min), range.upperBound <= Int128(Int64.max) + 1 else { throw .outside }
                span.low = min(span.low, range.lowerBound)
                span.high = max(span.high, range.upperBound)
                if case .inner(let inner) = field.type { span.depth = max(span.depth, (spans[inner]?.depth ?? 0) + 1) }
            }
            guard span.depth <= limits.depth else { throw .tooDeep(limit: limits.depth) }
            spans[structure] = span
            for holder in holders[structure] ?? [] {
                waits[holder, default: 0] -= 1
                if waits[holder] == 0 { ready.append(holder) }
            }
        }
        guard spans.count == heads.count else { throw .holdsItself }
        self.users = users.mapValues { $0.sorted { $0.number < $1.number } }
        self.spans = spans
    }
}
