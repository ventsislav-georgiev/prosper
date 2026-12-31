import Foundation

/// #3394: the structures of the lab: what lies at which offset of an object, and one undo for every change.
/// A plain value. It knows no address and no value, opens no program and keeps nothing on disk.
///
/// A shared structure has a name and can be used by any field. A local one belongs to one field and goes with it.
public struct StructureList: Sendable {
    private struct Step: Sendable {
        let act: StructureAct
        let changes: StructureModel.Changes
    }

    public let limits: StructureLimits
    private(set) var model = StructureModel()
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []

    public init(limits: StructureLimits = StructureLimits()) { self.limits = limits }

    // MARK: Looking

    /// In the order they were made.
    public var shared: [StructureID] {
        model.heads.filter { $0.value.owner == nil }.keys.sorted { $0.number < $1.number }
    }

    public func shared(named name: String) -> [StructureID] { shared.filter { model.heads[$0]?.name == name } }

    /// Nil when it is not there; empty for a local one.
    public func name(of id: StructureID) -> String? { model.heads[id]?.name }
    /// The field a local structure belongs to; nil for a shared one.
    public func owner(of id: StructureID) -> StructureFieldID? { model.heads[id]?.owner }
    public subscript(id: StructureFieldID) -> StructureField? { model.items[id]?.field }
    /// By offset, then by the order of making.
    public func fields(of id: StructureID) -> [StructureFieldID] { model.order[id] ?? [] }
    public func structure(of id: StructureFieldID) -> StructureID? { model.items[id]?.structure }

    /// How many fields lead to it or hold it, its own ones included. To be told before it is changed or deleted.
    public func uses(of id: StructureID) -> Int { model.users[id]?.count ?? 0 }

    /// Fields that share a byte with another one. Allowed; an inner structure counts from its start to its end.
    public func overlapping(in id: StructureID) -> Set<StructureFieldID> {
        var result: Set<StructureFieldID> = [], furthest: (id: StructureFieldID, end: Int128)?
        for (field, range) in covered(id) {
            if let before = furthest, before.end > range.lowerBound { result.formUnion([before.id, field]) }
            if range.upperBound > furthest?.end ?? range.lowerBound { furthest = (field, range.upperBound) }
        }
        return result
    }

    /// Between the start of the structure or its lowest field, whichever comes first, and its highest one.
    public func gaps(in id: StructureID) -> [StructureGap] {
        var result: [StructureGap] = [], end: Int128 = min(0, model.spans[id]?.low ?? 0)
        for (_, range) in covered(id) {
            if range.lowerBound > end, let offset = Int64(exactly: end), let size = UInt64(exactly: range.lowerBound - end) {
                result.append(StructureGap(offset: offset, size: size))
            }
            end = max(end, range.upperBound)
        }
        return result
    }

    /// Those that cover any byte, the lowest first: an inner structure can begin before its offset.
    private func covered(_ id: StructureID) -> [(id: StructureFieldID, range: Range<Int128>)] {
        fields(of: id).map { ($0, model.range(of: $0)) }.filter { !$0.1.isEmpty }.sorted { $0.1.lowerBound < $1.1.lowerBound }
    }

    // MARK: Structures

    @discardableResult
    public mutating func addStructure(named name: String, _ fields: [StructureField] = []) throws(StructureRefusal) -> StructureID {
        try act(.addStructures, 1) { model, limits throws(StructureRefusal) in
            guard fields.count <= limits.fields else { throw .tooManyFields(limit: limits.fields) }
            let id = model.addStructure(StructureModel.Head(name: name, owner: nil))
            for field in fields { model.addField(field, to: id) }
            return id
        }
    }

    /// Makes a structure that belongs to this field: behind its pointer, or lying there itself. One that belonged to it
    /// before goes.
    @discardableResult
    public mutating func addLocal(_ fields: [StructureField] = [], to field: StructureFieldID, inner: Bool = false,
                                  into: Int64 = 0) throws(StructureRefusal) -> StructureID {
        guard self[field] != nil else { throw .noSuchField }
        return try act(.addLocal, 1) { model, limits throws(StructureRefusal) in
            guard fields.count <= limits.fields else { throw .tooManyFields(limit: limits.fields) }
            let id = model.addStructure(StructureModel.Head(name: "", owner: field))
            for new in fields { model.addField(new, to: id) }
            model.change(field) { $0.type = inner ? .inner(id) : .pointer(StructureLink(id, into: into)) }
            return id
        }
    }

    /// A local structure becomes one of the list. Its field keeps the link.
    public mutating func share(_ id: StructureID, name: String) throws(StructureRefusal) {
        guard let head = model.heads[id] else { throw .noSuchStructure }
        guard head.owner != nil else { throw .sharedAlready }
        try act(.share, 1) { model, _ in model.set(id, StructureModel.Head(name: name, owner: nil)) }
    }

    public mutating func rename(_ id: StructureID, to name: String) throws(StructureRefusal) {
        guard let head = model.heads[id] else { throw .noSuchStructure }
        guard head.owner == nil else { throw .localHasNoName }
        try act(.rename, 1) { model, _ in model.set(id, StructureModel.Head(name: name, owner: nil)) }
    }

    /// Pointers to it lead to something unknown then; where it lay inside another one, its bytes stay as one field.
    public mutating func delete(_ id: StructureID) throws(StructureRefusal) {
        guard model.heads[id] != nil else { throw .noSuchStructure }
        try act(.deleteStructure, 1) { model, limits in model.delete(id, limits) }
    }

    // MARK: Fields

    @discardableResult
    public mutating func add(_ fields: [StructureField], to id: StructureID) throws(StructureRefusal) -> [StructureFieldID] {
        guard !fields.isEmpty else { throw .nothingChosen }
        guard model.heads[id] != nil else { throw .noSuchStructure }
        return try act(.addFields, fields.count) { model, limits throws(StructureRefusal) in
            guard fields.count <= limits.fields else { throw .tooManyFields(limit: limits.fields) }
            return fields.map { model.addField($0, to: id) }
        }
    }

    /// Right behind this field, of the same type and shown the same way. A local structure is not taken along.
    @discardableResult
    public mutating func add(behind id: StructureFieldID) throws(StructureRefusal) -> StructureFieldID {
        guard let item = model.items[id] else { throw .noSuchField }
        guard let offset = Int64(exactly: model.range(of: id).upperBound) else { throw .outside }
        return try act(.addFields, 1) { model, limits in
            let isLocal = item.field.type.structure.map { model.heads[$0]?.owner != nil } ?? false
            let type = isLocal ? model.withoutLink(item.field.type, limits) : item.field.type
            return model.addField(StructureField(offset: offset, type: type, show: item.field.show), to: item.structure)
        }
    }

    /// Only what was touched changes, in all of them.
    public mutating func change(_ ids: Set<StructureFieldID>, _ edit: StructureEdit) throws(StructureRefusal) {
        let chosen = try self.chosen(ids)
        guard edit.offset == nil || chosen.count == 1 else { throw .offsetForMany }
        try act(.changeFields, chosen.count) { model, _ in
            for id in chosen { model.change(id) { edit.apply(to: &$0) } }
        }
    }

    public mutating func delete(_ ids: Set<StructureFieldID>) throws(StructureRefusal) {
        let chosen = try self.chosen(ids)
        try act(.deleteFields, chosen.count) { model, _ in
            for id in chosen { model.set(id, nil) }
        }
    }

    /// Moves this field and all behind it in its structure: a newer version of a program has more or fewer bytes there.
    public mutating func moveOffsets(from id: StructureFieldID, by distance: Int64) throws(StructureRefusal) {
        guard let structure = structure(of: id), let first = position(of: id, in: structure) else { throw .noSuchField }
        let moved = fields(of: structure)[first...]
        try act(.moveOffsets, moved.count) { model, _ throws(StructureRefusal) in
            for id in moved {
                guard let offset = model.items[id]?.field.offset else { continue }
                let (sum, isOver) = offset.addingReportingOverflow(distance)
                guard !isOver else { throw .outside }
                model.change(id) { $0.offset = sum }
            }
        }
    }

    /// Fills every gap from its start on: values and pointers at multiples of their size, and what they leave over as one
    /// field of bytes.
    public mutating func fillGaps(in id: StructureID, with type: StructureType, show: KeptShow = .usual) throws(StructureRefusal) {
        guard model.heads[id] != nil else { throw .noSuchStructure }
        guard type.structure == nil else { throw .noFilling }
        let size = type.size, gaps = self.gaps(in: id), room = limits.fields - fields(of: id).count
        guard size >= 1, size <= limits.length else { throw .length(limit: limits.length) }
        guard !gaps.isEmpty else { throw .noGaps }
        let step: Int128 = switch type {
        case .value, .pointer: Int128(size)
        case .text, .wideText, .bytes, .inner: 1
        }
        var new: [StructureField] = []
        for gap in gaps {
            let end = Int128(gap.offset) + Int128(gap.size)
            var at = Int128(gap.offset)
            while at < end {
                // The room is looked at before each field, so a gap of any length ends here.
                guard new.count < room, let offset = Int64(exactly: at) else { throw .tooManyFields(limit: limits.fields) }
                let past = ((at % step) + step) % step
                let next = past == 0 ? at : at + step - past
                if next == at, end - at >= Int128(size) {
                    new.append(StructureField(offset: offset, type: type, show: show))
                    at += Int128(size)
                } else {
                    let left = min(next == at ? end - at : next - at, end - at, Int128(limits.length))
                    new.append(StructureField(offset: offset, type: .bytes(Int(left)), show: show))
                    at += left
                }
            }
        }
        try act(.fillGaps, new.count) { model, _ in
            for field in new { model.addField(field, to: id) }
        }
    }

    // MARK: Undo

    public var undoAct: StructureAct? { undoSteps.last?.act }
    public var redoAct: StructureAct? { redoSteps.last?.act }

    /// One act back; false when there is none.
    @discardableResult
    public mutating func undo() -> Bool {
        guard let step = undoSteps.last, go(step, back: true) else { return false }
        undoSteps.removeLast()
        redoSteps.append(step)
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard let step = redoSteps.last, go(step, back: false) else { return false }
        redoSteps.removeLast()
        undoSteps.append(step)
        return true
    }

    // MARK: Inside

    /// Changes a copy; it counts only when all of it is right. No step when nothing is different.
    @discardableResult
    mutating func act<Result>(_ kind: StructureAct.Kind, _ count: Int,
                              _ body: (inout StructureModel, StructureLimits) throws(StructureRefusal) -> Result)
        throws(StructureRefusal) -> Result {
        var next = model
        let result = try body(&next, limits)
        let changes = try next.settle(limits)
        guard !changes.isEmpty else { return result }
        model = next
        redoSteps = []
        undoSteps.append(Step(act: StructureAct(kind: kind, count: count), changes: changes))
        if undoSteps.count > limits.steps { undoSteps.removeFirst(undoSteps.count - max(0, limits.steps)) }
        return result
    }

    /// Reading a saved form is no act.
    mutating func forgetSteps() { (undoSteps, redoSteps) = ([], []) }

    private mutating func go(_ step: Step, back: Bool) -> Bool {
        var next = model
        guard (try? next.apply(step.changes, back: back, limits)) != nil else { return false }
        model = next
        return true
    }

    /// The first field at or behind this one's place, found by halves.
    func position(of id: StructureFieldID, in structure: StructureID) -> Int? {
        let ids = fields(of: structure)
        var low = 0, high = ids.count
        while low < high {
            let middle = (low + high) / 2
            if model.isBefore(ids[middle], id) { low = middle + 1 } else { high = middle }
        }
        return low < ids.count && ids[low] == id ? low : nil
    }

    private func chosen(_ ids: Set<StructureFieldID>) throws(StructureRefusal) -> [StructureFieldID] {
        let chosen = ids.filter { model.items[$0] != nil }.sorted { $0.number < $1.number }
        guard !chosen.isEmpty else { throw .nothingChosen }
        return chosen
    }
}
