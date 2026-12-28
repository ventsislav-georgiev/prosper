import Foundation

/// What is known of a row's value.
public enum KeptState: Equatable, Sendable {
    case notRead
    case cannotBeRead
    /// Exactly as many as the row's kind has.
    case bytes([UInt8])
}

public struct KeptShown: Equatable, Sendable {
    public let id: KeptID
    /// 1 at the top.
    public let depth: Int
}

public enum KeptColumn: CaseIterable, Sendable {
    case name, address, kind, value
}

/// What to read for the rows on screen, each address once.
public struct KeptReads: Equatable, Sendable {
    public struct Piece: Equatable, Sendable {
        public let address: UInt64
        public let size: Int
    }

    struct Row: Equatable, Sendable {
        let id: KeptID
        let data: KeptData
        let piece: Int
    }

    public internal(set) var pieces: [Piece] = []
    var rows: [Row] = []
    let run: Int
}

/// One value to write.
public struct KeptWrite: Equatable, Sendable {
    public let row: KeptID
    public let address: UInt64
    public let kind: ValueType
    /// Exactly as many as the kind has.
    public let bytes: [UInt8]
    /// What the value was when it was last seen: to be written only when this still lies there. Nil: never read.
    public let seen: [UInt8]?
}

public struct KeptMissed: Equatable, Sendable {
    public let row: KeptID
    public let reason: KeptMiss
}

/// The writes of one act. The list writes nothing: the caller does, and hands the answers to `finish`.
public struct KeptPlan: Equatable, Sendable {
    public enum Way: Equatable, Sendable { case change, undo, redo }

    public let way: Way
    public let writes: [KeptWrite]
    /// Chosen rows that cannot take the value.
    public let missed: [KeptMissed]
    let number: Int
    let acts: Int
}

public enum KeptAnswer: Equatable, Sendable {
    /// Written; `old` is what lay there before.
    case done(old: [UInt8])
    case refused
    /// Not the bytes that were seen.
    case otherValueThere
}

/// "3 of 5 changed", and why the others did not.
public struct KeptReport: Equatable, Sendable {
    public let way: KeptPlan.Way
    public let changed: Int
    public let chosen: Int
    public let missed: [KeptMissed]
}

/// Said at a row until the next change of its value, a new kind, or the end of the program.
public enum KeptNote: Equatable, Sendable {
    case notChanged(KeptMiss)
    case notPutBack(KeptMiss)
}

public struct KeptAct: Equatable, Sendable {
    public enum Kind: CaseIterable, Sendable { case add, delete, move, group, order, name, kind, hex, color, value }

    public let kind: Kind
    public let rows: Int
}

public enum KeptUndo: Equatable, Sendable {
    case nothing
    /// The writes of the undo or redo before are not answered yet.
    case waiting
    case done
    /// Values: write these and call `finish`.
    case write(KeptPlan)
}

/// #3159: the list of kept addresses: rows, groups, what is known of their values, and one undo for all of it.
/// A plain value. It opens no program, writes to none, and keeps nothing on disk.
public struct KeptList: Sendable {
    private struct ValueChange: Equatable, Sendable {
        let row: KeptID
        let address: UInt64
        let kind: ValueType
        let old: [UInt8]
        let new: [UInt8]
    }

    private enum Work: Sendable {
        case rows(KeptTree.Changes)
        case values([ValueChange])
    }

    private struct Step: Sendable {
        let act: KeptAct
        let work: Work

        var isValue: Bool { if case .values = work { true } else { false } }
    }

    public let limits: KeptLimits
    /// The rows with every row above them open, in order.
    public private(set) var shown: [KeptShown] = []

    private(set) var tree = KeptTree()
    private var closed: Set<KeptID> = []
    private var states: [KeptID: KeptState] = [:]
    private var notes: [KeptID: KeptNote] = [:]
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    private var lastID: UInt64 = 0
    /// Plans that wait for `finish`, and the one of them that is an undo or redo.
    private var unanswered: Set<Int> = []
    private var goingBack: Int?
    private var lastPlan = 0
    /// Counts new acts: a value put back after one can no longer be redone.
    private var acts = 0
    /// Counts the programs: an answer from an ended one changes nothing.
    private var run = 0

    public init(limits: KeptLimits = KeptLimits()) { self.limits = limits }

    // MARK: Looking

    public var count: Int { tree.items.count }
    public subscript(id: KeptID) -> KeptContent? { tree.items[id]?.content }
    /// Nil: the rows at the top.
    public func children(of id: KeptID?) -> [KeptID] { tree.children(of: id) }
    public func parent(of id: KeptID) -> KeptID? { tree.items[id]?.parent }
    public func isOpen(_ id: KeptID) -> Bool { !closed.contains(id) }
    /// Nil for a group.
    public func state(of id: KeptID) -> KeptState? {
        self[id]?.data == nil ? nil : states[id] ?? .notRead
    }
    public func note(of id: KeptID) -> KeptNote? { notes[id] }

    /// The value as the list shows it; nil when there is none, and then `state` says why.
    public func text(of id: KeptID, locale: Locale) -> String? {
        guard let data = self[id]?.data, case .bytes(let bytes)? = states[id] else { return nil }
        return KeptValue.text(bytes, kind: data.kind, hex: data.isHex, locale: locale)
    }

    /// Opening and closing is no act: nothing to undo.
    public mutating func setOpen(_ id: KeptID, _ isOpen: Bool) {
        if isOpen { closed.remove(id) } else if self[id] != nil { closed.insert(id) }
        showAgain()
    }

    // MARK: The tree

    @discardableResult
    public mutating func add(_ rows: [KeptContent], at spot: KeptSpot = .end) throws(KeptRefusal) -> [KeptID] {
        guard !rows.isEmpty else { throw .nothingChosen }
        let (parent, index) = try place(spot)
        guard rows.count <= limits.rows - count else { throw .tooManyRows(limit: limits.rows) }
        guard tree.depth(of: parent) < limits.depth else { throw .tooDeep(limit: limits.depth) }
        let ids = rows.map { _ in newID() }
        for (id, row) in zip(ids, rows) { tree.set(id, KeptTree.Item(content: row, parent: parent)) }
        var children = tree.children(of: parent)
        children.insert(contentsOf: ids, at: index)
        tree.setChildren(of: parent, children)
        keep(.add, ids.count)
        return ids
    }

    public mutating func move(_ ids: Set<KeptID>, to spot: KeptSpot) throws(KeptRefusal) {
        let tops = tree.chosenTops(ids)
        guard !tops.isEmpty else { throw .nothingChosen }
        let (parent, index) = try place(spot)
        let above = tree.path(to: parent)
        guard Set(above).isDisjoint(with: tops) else { throw .intoItself }
        try checkDepth(above.count, tops)
        tree.move(tops, below: parent, at: index)
        keep(.move, tops.count)
    }

    /// The new group stands where the first chosen row was.
    @discardableResult
    public mutating func group(_ ids: Set<KeptID>, name: String) throws(KeptRefusal) -> KeptID {
        let tops = tree.chosenTops(ids)
        guard let first = tops.first else { throw .nothingChosen }
        let (parent, index) = try place(.before(first))
        guard count < limits.rows else { throw .tooManyRows(limit: limits.rows) }
        try checkDepth(tree.depth(of: parent) + 1, tops)
        let group = newID()
        tree.set(group, KeptTree.Item(content: KeptContent(name: name, data: nil), parent: parent))
        var children = tree.children(of: parent)
        children.insert(group, at: index)
        tree.setChildren(of: parent, children)
        tree.move(tops, below: group, at: 0)
        keep(.group, tops.count)
        return group
    }

    /// How many rows `delete` takes away, those below the chosen ones included.
    public func countToDelete(_ ids: Set<KeptID>) -> Int { tree.withAllBelow(tree.chosenTops(ids)).count }

    public mutating func delete(_ ids: Set<KeptID>) throws(KeptRefusal) {
        let tops = tree.chosenTops(ids)
        guard !tops.isEmpty else { throw .nothingChosen }
        let gone = tree.withAllBelow(tops), top = Set(tops)
        for parent in Set(tops.map { self.parent(of: $0) }) {
            tree.setChildren(of: parent, tree.children(of: parent).filter { !top.contains($0) })
        }
        for id in gone { tree.set(id, nil) }
        keep(.delete, gone.count)
    }

    /// Orders the children of every row among themselves. Rows that are equal stay in their order, both ways; rows
    /// without this column (a group has no address, a value may not be read) come last, both ways.
    public mutating func order(by column: KeptColumn, descending: Bool = false, locale: Locale) {
        var changed = 0
        for parent in [nil] + tree.items.keys.map(Optional.some) {
            let children = tree.children(of: parent)
            guard children.count > 1 else { continue }
            var keyed: [(id: KeptID, key: Key?, at: Int)] = []
            for id in children { keyed.append((id, key(id, column), keyed.count)) }
            keyed.sort { a, b in
                guard let x = a.key, let y = b.key else {
                    return (a.key == nil) == (b.key == nil) ? a.at < b.at : a.key != nil
                }
                switch x.compare(y, locale) {
                case .orderedSame: return a.at < b.at
                case .orderedAscending: return !descending
                case .orderedDescending: return descending
                }
            }
            let ordered = keyed.map(\.id)
            guard ordered != children else { continue }
            changed += children.count
            tree.setChildren(of: parent, ordered)
        }
        keep(.order, changed)
    }

    // MARK: Changes to many rows

    public mutating func rename(_ ids: Set<KeptID>, to name: String) throws(KeptRefusal) {
        try change(ids, .name) { $0.name = name }
    }

    public mutating func setColor(_ ids: Set<KeptID>, _ color: KeptColor?) throws(KeptRefusal) {
        try change(ids, .color) { $0.color = color }
    }

    /// Groups among the chosen rows stay as they are. The value is forgotten until it is read as the new kind.
    public mutating func setKind(_ ids: Set<KeptID>, _ kind: ValueType) throws(KeptRefusal) {
        try change(ids, .kind, valuesOnly: true) { $0.data?.kind = kind }
    }

    public mutating func setHex(_ ids: Set<KeptID>, _ isHex: Bool) throws(KeptRefusal) {
        try change(ids, .hex, valuesOnly: true) { $0.data?.isHex = isHex }
    }

    /// What to write so that the chosen rows take the typed text; see `KeptValue.change`. Rows below a chosen one are
    /// not meant. With `writes` empty there is nothing to finish.
    public mutating func plan(_ text: String, for ids: Set<KeptID>, locale: Locale) throws(KeptRefusal) -> KeptPlan {
        let chosen = tree.chosen(ids)
        guard !chosen.isEmpty else { throw .nothingChosen }
        var writes: [KeptWrite] = [], missed: [KeptMissed] = []
        var taken: Set<UInt64> = []
        for id in chosen {
            do throws(KeptMiss) {
                let write = try self.write(text, id, locale)
                let covered = (0..<UInt64(write.bytes.count)).map { write.address &+ $0 }
                guard taken.isDisjoint(with: covered) else { throw .sameBytes }
                taken.formUnion(covered)
                writes.append(write)
            } catch {
                missed.append(KeptMissed(row: id, reason: error))
            }
        }
        return newPlan(.change, writes, missed)
    }

    /// Takes in what came of a plan, each once. A row without an answer counts as not changed. Nil when the plan was
    /// finished before or its program has ended: nothing changes.
    @discardableResult
    public mutating func finish(_ plan: KeptPlan, _ answers: [KeptID: KeptAnswer]) -> KeptReport? {
        guard unanswered.remove(plan.number) != nil else { return nil }
        if goingBack == plan.number { goingBack = nil }
        var changes: [ValueChange] = [], missed = plan.missed, changed = 0
        for write in plan.writes {
            let reason: KeptMiss
            switch answers[write.row] {
            case .done(let old)?:
                changed += 1
                notes[write.row] = nil
                if let data = self[write.row]?.data, data.place.address == write.address, data.kind == write.kind {
                    states[write.row] = .bytes(write.bytes)
                }
                let before = plan.way == .undo ? write.bytes : old
                let after = plan.way == .undo ? write.seen ?? old : write.bytes
                // Old bytes of another length can never be put back.
                if before.count == after.count {
                    changes.append(ValueChange(row: write.row, address: write.address, kind: write.kind,
                                               old: before, new: after))
                }
                continue
            case .refused?: reason = .refused
            case .otherValueThere?: reason = .otherValueThere
            case nil: reason = .noAnswer
            }
            missed.append(KeptMissed(row: write.row, reason: reason))
        }
        for miss in missed where self[miss.row]?.isGroup == false {
            notes[miss.row] = plan.way == .undo ? .notPutBack(miss.reason) : .notChanged(miss.reason)
        }
        if !changes.isEmpty {
            let step = Step(act: KeptAct(kind: .value, rows: changes.count), work: .values(changes))
            switch plan.way {
            case .change: push(step)
            case .redo: pushBack(step)
            case .undo: if plan.acts == acts { redoSteps.append(step) }
            }
        }
        return KeptReport(way: plan.way, changed: changed, chosen: plan.writes.count + plan.missed.count, missed: missed)
    }

    // MARK: Undo

    public var undoAct: KeptAct? { undoSteps.last?.act }
    public var redoAct: KeptAct? { redoSteps.last?.act }

    /// One act back. A value is written back only where what we wrote still lies; a row where that failed leaves the
    /// step and says so (`note`), so one such row never blocks the steps before it.
    public mutating func undo() -> KeptUndo {
        guard goingBack == nil else { return .waiting }
        guard let step = undoSteps.popLast() else { return .nothing }
        switch step.work {
        case .rows(let changes):
            apply(changes, back: true)
            redoSteps.append(step)
            return .done
        case .values(let changes):
            return goBack(.undo, changes.map {
                KeptWrite(row: $0.row, address: $0.address, kind: $0.kind, bytes: $0.old, seen: $0.new)
            })
        }
    }

    public mutating func redo() -> KeptUndo {
        guard goingBack == nil else { return .waiting }
        guard let step = redoSteps.popLast() else { return .nothing }
        switch step.work {
        case .rows(let changes):
            apply(changes, back: false)
            pushBack(step)
            return .done
        case .values(let changes):
            return goBack(.redo, changes.map {
                KeptWrite(row: $0.row, address: $0.address, kind: $0.kind, bytes: $0.new, seen: $0.old)
            })
        }
    }

    /// The program ended or another is chosen: values, their steps and all open answers are gone. Rows and the other
    /// steps stay.
    public mutating func programEnded() {
        run += 1
        (states, notes, unanswered, goingBack) = ([:], [:], [], nil)
        undoSteps.removeAll(where: \.isValue)
        redoSteps.removeAll(where: \.isValue)
    }

    // MARK: Reading

    /// What to read for these rows of `shown`; numbers outside of it are left out.
    public func reads(for range: Range<Int>) -> KeptReads {
        var reads = KeptReads(run: run)
        var known: [UInt64: Int] = [:]
        for row in shown[range.clamped(to: 0..<shown.count)] {
            guard let data = self[row.id]?.data else { continue }
            let address = data.place.address
            let index = known[address] ?? reads.pieces.count
            if index == reads.pieces.count {
                known[address] = index
                reads.pieces.append(KeptReads.Piece(address: address, size: data.kind.size))
            } else if reads.pieces[index].size < data.kind.size {
                reads.pieces[index] = KeptReads.Piece(address: address, size: data.kind.size)
            }
            reads.rows.append(KeptReads.Row(id: row.id, data: data, piece: index))
        }
        return reads
    }

    /// Takes in one answer per piece: the bytes from its start on, as many as could be read, or nil. Rows whose kind or
    /// address is another one by now stay as they are, and so does everything when the program has ended since.
    public mutating func take(_ answers: [[UInt8]?], for reads: KeptReads) {
        guard reads.run == run, answers.count == reads.pieces.count else { return }
        for row in reads.rows {
            guard let data = self[row.id]?.data, data.readsLike(row.data) else { continue }
            let size = data.kind.size
            if let bytes = answers[row.piece], (size...reads.pieces[row.piece].size).contains(bytes.count) {
                states[row.id] = .bytes(Array(bytes.prefix(size)))
            } else {
                states[row.id] = .cannotBeRead
            }
        }
    }

    // MARK: Inside

    private mutating func newID() -> KeptID {
        lastID += 1
        return KeptID(number: lastID)
    }

    private func place(_ spot: KeptSpot) throws(KeptRefusal) -> (parent: KeptID?, index: Int) {
        switch spot {
        case .end: return (nil, tree.top.count)
        case .into(let id):
            guard let item = tree.items[id] else { throw .noSuchRow }
            return (id, item.children.count)
        case .before(let id), .after(let id):
            guard let item = tree.items[id], let index = tree.children(of: item.parent).firstIndex(of: id) else {
                throw .noSuchRow
            }
            return (item.parent, spot == .after(id) ? index + 1 : index)
        }
    }

    private func checkDepth(_ above: Int, _ tops: [KeptID]) throws(KeptRefusal) {
        for id in tops where above + tree.height(of: id) > limits.depth { throw .tooDeep(limit: limits.depth) }
    }

    private mutating func change(_ ids: Set<KeptID>, _ act: KeptAct.Kind, valuesOnly: Bool = false,
                                 _ body: (inout KeptContent) -> Void) throws(KeptRefusal) {
        let chosen = tree.chosen(ids)
        guard !chosen.isEmpty else { throw .nothingChosen }
        let meant = valuesOnly ? chosen.filter { self[$0]?.isGroup == false } : chosen
        guard !meant.isEmpty else { throw .groupsOnly }
        for id in meant {
            guard var item = tree.items[id] else { continue }
            body(&item.content)
            tree.set(id, item)
        }
        keep(act, meant.count)
    }

    /// Makes one step of what was done to the tree; none when nothing is different.
    private mutating func keep(_ act: KeptAct.Kind, _ rows: Int) {
        let changes = tree.takeChanges()
        guard !changes.isEmpty else { return }
        forgetValues(changes)
        showAgain()
        push(Step(act: KeptAct(kind: act, rows: rows), work: .rows(changes)))
    }

    private mutating func apply(_ changes: KeptTree.Changes, back: Bool) {
        tree.apply(changes, back: back)
        forgetValues(changes)
        showAgain()
    }

    /// Of rows that went, came, or have another kind or address.
    private mutating func forgetValues(_ changes: KeptTree.Changes) {
        for change in changes.items {
            if let a = change.before?.content.data, let b = change.after?.content.data, a.readsLike(b) { continue }
            states[change.id] = nil
            notes[change.id] = nil
        }
    }

    private mutating func push(_ step: Step) {
        acts += 1
        redoSteps = []
        pushBack(step)
    }

    private mutating func pushBack(_ step: Step) {
        undoSteps.append(step)
        if undoSteps.count > limits.steps { undoSteps.removeFirst(undoSteps.count - max(0, limits.steps)) }
    }

    private mutating func goBack(_ way: KeptPlan.Way, _ writes: [KeptWrite]) -> KeptUndo {
        let plan = newPlan(way, writes, [])
        goingBack = plan.number
        return .write(plan)
    }

    private mutating func newPlan(_ way: KeptPlan.Way, _ writes: [KeptWrite], _ missed: [KeptMissed]) -> KeptPlan {
        lastPlan += 1
        if !writes.isEmpty { unanswered.insert(lastPlan) }
        return KeptPlan(way: way, writes: writes, missed: missed, number: lastPlan, acts: acts)
    }

    private func write(_ text: String, _ id: KeptID, _ locale: Locale) throws(KeptMiss) -> KeptWrite {
        guard let data = self[id]?.data else { throw .group }
        var seen: [UInt8]?
        switch states[id] ?? .notRead {
        case .notRead: break
        case .cannotBeRead: throw .cannotBeRead
        case .bytes(let bytes): seen = bytes
        }
        let bytes = try KeptValue.change(text, own: seen, kind: data.kind, hex: data.isHex, locale: locale)
        return KeptWrite(row: id, address: data.place.address, kind: data.kind, bytes: bytes, seen: seen)
    }

    private mutating func showAgain() {
        var rows: [KeptShown] = []
        rows.reserveCapacity(count)
        tree.walk { id, depth in
            rows.append(KeptShown(id: id, depth: depth))
            return !closed.contains(id)
        }
        shown = rows
    }

    // MARK: Order

    private enum Key {
        case text(String)
        case whole(Int128)
        case decimal(Double)

        func compare(_ other: Key, _ locale: Locale) -> ComparisonResult {
            switch (self, other) {
            case (.text(let a), .text(let b)): a.compare(b, options: [.caseInsensitive, .numeric], locale: locale)
            case (.whole(let a), .whole(let b)): Self.compare(a, b)
            case (.decimal(let a), .decimal(let b)): Self.compare(a, b)
            case (.whole(let a), .decimal(let b)): Self.compare(a, b)
            case (.decimal(let a), .whole(let b)):
                switch Self.compare(b, a) {
                case .orderedAscending: .orderedDescending
                case .orderedDescending: .orderedAscending
                case .orderedSame: .orderedSame
                }
            // One column gives texts or numbers, never both.
            case (.text, _), (_, .text): .orderedSame
            }
        }

        private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
            a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
        }

        /// Exact: a whole number of 64 bits has more digits than a decimal holds.
        private static func compare(_ a: Int128, _ b: Double) -> ComparisonResult {
            // Far outside of every whole kind.
            guard b.magnitude < 1e20 else { return b > 0 ? .orderedAscending : .orderedDescending }
            let floor = b.rounded(.down)
            let whole = compare(a, Int128(floor))
            return whole == .orderedSame && b > floor ? .orderedAscending : whole
        }
    }

    /// Nil where the row has none: it goes last.
    private func key(_ id: KeptID, _ column: KeptColumn) -> Key? {
        guard let row = self[id] else { return nil }
        switch column {
        case .name: return row.name.isEmpty ? nil : .text(row.name)
        case .address: return row.data.map { .whole(Int128($0.place.address)) }
        case .kind: return row.data.flatMap { ValueType.allCases.firstIndex(of: $0.kind) }.map { .whole(Int128($0)) }
        case .value:
            guard let data = row.data, case .bytes(let bytes)? = states[id] else { return nil }
            switch KeptValue.number(bytes, data.kind) {
            case .whole(let value)?: return .whole(value)
            case .decimal(let value)? where !value.isNaN: return .decimal(value)
            default: return nil
            }
        }
    }
}
