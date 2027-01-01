import Foundation

/// What is known of a row's value.
public enum KeptState: Equatable, Sendable {
    case notRead
    case cannotBeRead
    /// The row has no address now, so nothing is read or written.
    case nowhere(PlaceFault)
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

package extension KeptList {
    /// #3590: so many bytes at the address of a row, whatever its kind is.
    func piece(of id: KeptID, size: Int) -> KeptReads.Piece? {
        guard size > 0, case .at(let address)? = address(of: id) else { return nil }
        return KeptReads.Piece(address: address, size: size)
    }
}

/// What to read for the rows on screen, each address once.
public struct KeptReads: Equatable, Sendable {
    public struct Piece: Equatable, Sendable {
        public let address: UInt64
        public let size: Int
    }

    struct Row: Equatable, Sendable {
        let id: KeptID
        let address: UInt64
        let kind: KeptKind
        let piece: Int
    }

    public internal(set) var pieces: [Piece] = []
    var rows: [Row] = []
    let run: Int
    /// The rows that are asked for.
    public var ids: [KeptID] { rows.map(\.id) }
}

/// One value to write.
public struct KeptWrite: Equatable, Sendable {
    public let row: KeptID
    public let address: UInt64
    public let kind: KeptKind
    /// All that is written, from `address` on, and never more than the kind has. As many as a number has; of a text or a row of
    /// bytes only what was typed, a text with its zero where there is room. What stands behind them in the row is not touched. Of bits
    /// all bytes that they touch, with the neighbors as they were in `seen`.
    public let bytes: [UInt8]
    /// What these bytes were when they were last seen, as many: to be written only when this still lies there. Nil: never read.
    public let seen: [UInt8]?
    /// #3535: of a value that goes back: what was loaded there when it was written. Nil: a new value.
    package var ground: KeptGround? = nil
}

/// #3535: what the caller knows of the moment of a write. The list keeps it with the values for the undo and never looks at it.
package struct KeptGround: Equatable, Sendable {
    package let then: any AnyObject & Sendable
    package init(_ then: any AnyObject & Sendable) { self.then = then }
    package static func == (a: Self, b: Self) -> Bool { a.then === b.then }
}

extension KeptWrite {
    /// #3434: the same bytes over others than were seen.
    /// #3457: of bits the neighbors are those that lie there now.
    package func over(_ now: [UInt8]) -> KeptWrite { KeptWrite(row: row, address: address, kind: kind, bytes: kind.joined(bytes, over: now), seen: now, ground: ground) }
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
    /// The number of the library list it was made with.
    let libraries: UInt64?

    /// #3434: with these writes in the place of those of the same rows, for `finish`.
    package func with(_ new: [KeptWrite]) -> KeptPlan {
        let new = Dictionary(new.map { ($0.row, $0) }, uniquingKeysWith: { $1 })
        return KeptPlan(way: way, writes: writes.map { new[$0.row] ?? $0 }, missed: missed, number: number, acts: acts, libraries: libraries)
    }
}

public enum KeptAnswer: Equatable, Sendable {
    /// Written; `old` is what lay there before.
    case done(old: [UInt8])
    case refused
    /// Not the bytes that were seen.
    case otherValueThere
    /// #3434
    case missed(KeptMiss)
}

/// "3 of 5 changed", and why the others did not.
public struct KeptReport: Equatable, Sendable {
    public let way: KeptPlan.Way
    public let changed: Int
    public let chosen: Int
    public let missed: [KeptMissed]
}

/// Said at a row until the next change of its value, a new kind or address, or the end of the program.
public enum KeptNote: Equatable, Sendable {
    case notChanged(KeptMiss)
    case notPutBack(KeptMiss)
}

public struct KeptAct: Equatable, Sendable {
    public enum Kind: CaseIterable, Sendable {
        case add, delete, move, group, order, name, kind, hex, color, value, place, shift, show, choices, panel, below
        case open, merge, notes
    }

    public let kind: Kind
    /// 0 when only the notes changed.
    public let rows: Int
}

public enum KeptUndo: Equatable, Sendable {
    case nothing
    /// The writes of the undo or redo before are not answered yet.
    case waiting
    case done
    /// Values: write these and call `finish`, also when none of the rows stands where it was written and `writes` is
    /// empty.
    case write(KeptPlan)
}

/// #3159: the list of kept addresses: rows, groups, what is known of their values, and one undo for all of it.
/// A plain value. It opens no program, writes to none, and keeps nothing on disk.
public struct KeptList: Sendable {
    private struct ValueChange: Equatable, Sendable {
        let row: KeptID
        let address: UInt64
        let kind: KeptKind
        let old: [UInt8]
        let new: [UInt8]
        let libraries: UInt64?
        let ground: KeptGround?
    }

    private struct FrameChange: Sendable {
        let before: KeptFrame
        let after: KeptFrame
    }

    private enum Work: Sendable {
        case rows(KeptTree.Changes, FrameChange?)
        case values([ValueChange])
    }

    private struct Step: Sendable {
        let act: KeptAct
        let work: Work
        /// #3450: of a new act; 0 for one that came back.
        var number = 0

        var isValue: Bool { if case .values = work { true } else { false } }
    }

    public let limits: KeptLimits
    /// The rows with every row above them open, in order.
    public private(set) var shown: [KeptShown] = []

    private(set) var tree = KeptTree()
    /// The notes, and what else a file holds beside the rows.
    public private(set) var frame = KeptFrame()
    private var closed: Set<KeptID> = []
    private var states: [KeptID: KeptState] = [:]
    /// What each row with a value was last worked out to.
    private var placed: [KeptID: PlaceState] = [:]
    /// Where the pointer rows led when they were last followed.
    private(set) var found: [KeptID: KeptFound] = [:]
    /// Nil until the caller has handed one in for this program.
    public private(set) var libraries: PlaceLibraries?
    private var notes: [KeptID: KeptNote] = [:]
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    private var lastID: UInt64 = 0
    /// Plans that wait for `finish`, and the one of them that is an undo or redo.
    private var unanswered: Set<Int> = []
    private var goingBack: Int?
    private var lastPlan = 0
    /// Counts new acts: a value put back after one can no longer be redone.
    public private(set) var acts = 0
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
        guard let place = placed[id] else { return nil }
        if case .nowhere(let fault) = place { return .nowhere(fault) }
        return states[id] ?? .notRead
    }
    /// Where the row stands now, or why nowhere. Nil for a group.
    public func address(of id: KeptID) -> PlaceState? { placed[id] }
    public func note(of id: KeptID) -> KeptNote? { notes[id] }

    /// The value as the list shows it; nil when there is none, and then `state` says why.
    public func text(of id: KeptID, locale: Locale) -> String? {
        guard let data = self[id]?.data, case .bytes(let bytes)? = states[id] else { return nil }
        return KeptValue.text(bytes, kind: data.kind, show: data.show, locale: locale)
    }

    /// The name that the row has for the value it has now.
    public func choice(of id: KeptID) -> KeptChoice? {
        guard let data = self[id]?.data, !data.choices.isEmpty, case .bytes(let bytes)? = states[id] else { return nil }
        return data.choice(for: bytes)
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
        try checkTypes(adding: rows)
        let ids = rows.map { _ in newID() }
        for (id, row) in zip(ids, rows) { tree.set(id, KeptTree.Item(content: row, parent: parent)) }
        var children = tree.children(of: parent)
        children.insert(contentsOf: ids, at: index)
        tree.setChildren(of: parent, children)
        keep(.add, ids.count)
        return ids
    }

    public mutating func move(_ ids: Set<KeptID>, to spot: KeptSpot) throws(KeptRefusal) {
        let (tops, parent, index) = try moving(ids, to: spot)
        tree.move(tops, below: parent, at: index)
        keep(.move, tops.count)
    }

    /// Whether `move` would do it: asked again and again while rows are dragged.
    public func canMove(_ ids: Set<KeptID>, to spot: KeptSpot) -> Bool { (try? moving(ids, to: spot)) != nil }

    private func moving(_ ids: Set<KeptID>, to spot: KeptSpot) throws(KeptRefusal) -> (tops: [KeptID], parent: KeptID?, index: Int) {
        let tops = tree.chosenTops(ids)
        guard !tops.isEmpty else { throw .nothingChosen }
        let (parent, index) = try place(spot)
        let above = tree.path(to: parent)
        guard Set(above).isDisjoint(with: tops) else { throw .intoItself }
        try checkDepth(above.count, tops)
        return (tops, parent, index)
    }

    /// Rows with rows below them, as one act. Gives the topmost of the new ones.
    @discardableResult
    public mutating func add(_ lines: [KeptLine], at spot: KeptSpot = .end) throws(KeptRefusal) -> [KeptID] {
        guard !lines.isEmpty else { throw .nothingChosen }
        let (parent, index) = try place(spot)
        guard lines.count <= limits.rows - count else { throw .tooManyRows(limit: limits.rows) }
        guard (lines.map(\.depth).max() ?? 0) < limits.depth - tree.depth(of: parent) else { throw .tooDeep(limit: limits.depth) }
        try checkTypes(adding: lines.map(\.content))
        let tops = insert(lines, below: parent, at: index).tops
        keep(.add, lines.count)
        return tops
    }

    /// Several changes as one act: all rows go, some take another content, new ones come below others as their last children,
    /// and the frame is another one. None when nothing is different. Gives the new rows. The caller has checked the limits.
    @discardableResult
    mutating func together(_ act: KeptAct.Kind, _ new: KeptFrame, isEmptied: Bool = false,
                           changing: [(KeptID, KeptContent)] = [], adding: [KeptMerge.Adding] = []) -> [KeptID] {
        if isEmptied {
            for id in tree.items.keys { tree.set(id, nil) }
            tree.setChildren(of: nil, [])
        }
        for (id, content) in changing {
            guard var item = tree.items[id] else { continue }
            item.content = content
            tree.set(id, item)
        }
        var ids: [KeptID] = []
        for add in adding { ids += insert(add.lines, below: add.parent, at: tree.children(of: add.parent).count).all }
        let old = frame
        frame = new
        keep(act, changing.count + ids.count, old == new ? nil : FrameChange(before: old, after: new))
        return ids
    }

    private mutating func insert(_ lines: [KeptLine], below parent: KeptID?, at index: Int) -> (tops: [KeptID], all: [KeptID]) {
        var above: [KeptID] = [], tops: [KeptID] = [], order: [KeptID] = [], items: [KeptID: KeptTree.Item] = [:]
        for line in lines {
            above.removeLast(max(0, above.count - max(0, line.depth)))
            let id = newID()
            items[id] = KeptTree.Item(content: line.content, parent: above.last ?? parent)
            if let up = above.last { items[up]?.children.append(id) } else { tops.append(id) }
            order.append(id)
            above.append(id)
        }
        for id in order { tree.set(id, items[id]) }
        var children = tree.children(of: parent)
        children.insert(contentsOf: tops, at: index)
        tree.setChildren(of: parent, children)
        return (tops, order)
    }

    /// The chosen rows and all below them, in the order kept.
    public func lines(of ids: Set<KeptID>) -> [KeptLine] {
        tree.chosenTops(ids).flatMap { top in
            var lines = self[top].map { [KeptLine(depth: 0, content: $0)] } ?? []
            tree.walk(below: top) { id, depth in
                if let row = self[id] { lines.append(KeptLine(depth: depth, content: row)) }
                return true
            }
            return lines
        }
    }

    /// The chosen rows without those that lie below another chosen one, in the order kept.
    public func tops(of ids: Set<KeptID>) -> [KeptID] { tree.chosenTops(ids) }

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
    /// without this column (a group has no address, a library may not be loaded, a value may not be read) come last, both ways.
    public mutating func order(by column: KeptColumn, descending: Bool = false, locale: Locale) {
        var changed = 0
        for parent in [nil] + tree.items.keys.map(Optional.some) {
            let children = tree.children(of: parent)
            guard children.count > 1 else { continue }
            let ordered = self.ordered(children, by: column, descending: descending, locale: locale)
            guard ordered != children else { continue }
            changed += children.count
            tree.setChildren(of: parent, ordered)
        }
        keep(.order, changed)
    }

    /// The same order for looking only: nothing in the list changes.
    public func ordered(_ ids: [KeptID], by column: KeptColumn, descending: Bool = false, locale: Locale) -> [KeptID] {
        var keyed: [(id: KeptID, key: Key?, at: Int)] = []
        for id in ids { keyed.append((id, key(id, column), keyed.count)) }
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
        return keyed.map(\.id)
    }

    // MARK: Changes to many rows

    public mutating func rename(_ ids: Set<KeptID>, to name: String) throws(KeptRefusal) {
        try change(ids, .name) { $0.name = name }
    }

    public mutating func setColor(_ ids: Set<KeptID>, _ color: KeptColor?) throws(KeptRefusal) {
        try change(ids, .color) { $0.color = color }
    }

    /// Groups among the chosen rows stay as they are. The value is forgotten until it is read as the new kind. Whoever chooses the
    /// bits, the same ones too, has looked at them.
    public mutating func setKind(_ ids: Set<KeptID>, _ kind: KeptKind) throws(KeptRefusal) {
        try change(ids, .kind, valuesOnly: true) {
            $0.asksWhichBits = false
            // #3568: of a type that its file could not give.
            $0.extra.fields[KeptFile.own] = nil
            $0.data?.kind = kind
        }
    }

    public mutating func setKind(_ ids: Set<KeptID>, _ kind: ValueType) throws(KeptRefusal) { try setKind(ids, .number(kind)) }

    /// #3573: each of these rows takes the new version of the type it has, by its id, as one act.
    mutating func follow(_ ids: Set<KeptID>, _ new: [UUID: OwnType]) throws(KeptRefusal) {
        try change(ids, .kind, valuesOnly: true) { row in
            if let own = row.data?.kind.asOwnType, let type = new[own.id] { row.data?.kind = .ownType(type) }
        }
    }

    public mutating func setHex(_ ids: Set<KeptID>, _ isHex: Bool) throws(KeptRefusal) {
        try change(ids, .hex, valuesOnly: true) { $0.data?.isHex = isHex }
    }

    /// Rows whose kind does not have this look show their value as usual.
    public mutating func setShow(_ ids: Set<KeptID>, _ show: KeptShow) throws(KeptRefusal) {
        try change(ids, .show, valuesOnly: true) { $0.data?.show = show }
    }

    /// An empty list takes the names away.
    public mutating func setChoices(_ ids: Set<KeptID>, _ choices: [KeptChoice]) throws(KeptRefusal) {
        try change(ids, .choices, valuesOnly: true) { $0.data?.choices = choices }
    }

    /// #3468: whether they stand in the small panel.
    public mutating func setInPanel(_ ids: Set<KeptID>, _ isIn: Bool) throws(KeptRefusal) {
        try change(ids, .panel, valuesOnly: true) { $0.isInPanel = isIn }
    }

    /// #3508: of those among them that have rows below them.
    public mutating func setBelow(_ ids: Set<KeptID>, _ option: KeptBelow, _ isOn: Bool) throws(KeptRefusal) {
        let above = ids.filter { !children(of: $0).isEmpty }
        if above.isEmpty, !ids.isEmpty { throw .nothingBelow }
        try change(above, .below) { if isOn { $0.below.insert(option) } else { $0.below.remove(option) } }
    }

    // MARK: Addresses

    /// Works out all rows against another library list. No act: nothing to undo. A row that stands at another address
    /// afterwards has forgotten its value.
    public mutating func setLibraries(_ new: PlaceLibraries) {
        guard new.number != libraries?.number else { return }
        libraries = new
        workOut()
    }

    /// Reads what was typed as the address of these rows, or of a new row when there are none.
    public func read(_ text: String, for ids: Set<KeptID> = []) throws(PlaceRefusal) -> PlaceRead {
        var known: Set<PlaceLibrary> = [], hasParent = false
        for id in ids {
            guard let place = self[id]?.data?.place else { continue }
            if case .library(let library) = place.base { known.insert(library) }
            if parent(of: id) != nil || place.base == .parent { hasParent = true }
        }
        return try PlaceReader(libraries: libraries, known: known, hasParent: hasParent).read(text)
    }

    /// Groups among the chosen rows stay as they are. A row that still stands at the same address keeps its value.
    /// A pointer row keeps its steps.
    public mutating func setPlace(_ ids: Set<KeptID>, _ place: KeptPlace) throws(KeptRefusal) {
        try change(ids, .place, valuesOnly: true, onlyGroups: .groupsHaveNoAddress) { $0.data?.place = place }
    }

    /// The same with the steps. Nil makes a plain row of a pointer row.
    public mutating func setPlace(_ ids: Set<KeptID>, _ place: KeptPlace, path: KeptPath?) throws(KeptRefusal) {
        try change(ids, .place, valuesOnly: true, onlyGroups: .groupsHaveNoAddress) {
            $0.data?.place = place
            $0.data?.path = path
        }
    }

    // MARK: Pointers

    /// What to follow so that these rows have an address: the pointer rows among them and those that they count from. One that
    /// counts from another pointer row comes only when that one has an address, so follow and ask again.
    public func paths(for ids: [KeptID]) -> KeptPaths {
        var paths = KeptPaths(run: run), known: Set<KeptID> = []
        for id in ids {
            var way: [KeptPaths.Item] = [], next: KeptID? = id
            while let row = next, let data = self[row]?.data, known.insert(row).inserted {
                if let path = data.path, let base = base(of: row) { way.append(.init(row: row, base: base, path: path)) }
                next = data.place.base == .parent ? parent(of: row) : nil
            }
            paths.items += way.reversed()
        }
        return paths
    }

    /// Takes in one answer per item; no act. A row that is at another address than before has forgotten its value. Rows with
    /// another place or other steps by now stay as they are, and so does everything when the program has ended since.
    /// `trails`: where the pointers of each item lay.
    public mutating func take(_ answers: [KeptFollowed], for paths: KeptPaths, trails: [[UInt64]] = []) {
        guard paths.run == run, answers.count == paths.items.count else { return }
        var isNew = false
        for (n, (item, answer)) in zip(paths.items, answers).enumerated() {
            guard self[item.row]?.data?.path == item.path, base(of: item.row) == item.base else { continue }
            let state: PlaceState
            switch answer {
            case .at(let address): state = .at(address)
            case .failed(let step):
                guard (1...item.path.steps.count).contains(step) else { continue }
                state = .nowhere(.step(step))
            }
            let new = KeptFound(base: item.base, path: item.path, state: state, trail: trails.indices.contains(n) ? trails[n] : [])
            let old = found.updateValue(new, forKey: item.row)
            if old?.base != new.base || old?.path != new.path || old?.state != new.state { isNew = true }
        }
        if isNew { workOut() }
    }

    /// Where the place of this row is, before any step. Nil when it is nowhere.
    func base(of id: KeptID) -> UInt64? {
        guard let data = self[id]?.data,
              case .at(let base) = data.place.workedOut(in: libraries, parent: parent(of: id).flatMap { placed[$0] }) else { return nil }
        return base
    }

    /// One act out of a preview, for the rows of it that can move. Refused when the preview would be another one by now.
    public mutating func apply(_ shift: KeptShift) throws(KeptRefusal) {
        guard try self.shift(Set(shift.rows.map(\.id)), by: shift.distance) == shift else { throw .previewOutdated }
        var count = 0
        for row in shift.rows where row.outcome == .shifted {
            guard let place = row.place, var item = tree.items[row.id] else { continue }
            item.content.data?.place = place
            tree.set(row.id, item)
            count += 1
        }
        keep(.shift, count)
    }

    // MARK: New values

    /// What to write so that the chosen rows take the typed text; see `KeptValue.change`. Rows below a chosen one are
    /// not meant. With `writes` empty there is nothing to finish.
    public mutating func plan(_ text: String, for ids: Set<KeptID>, locale: Locale, stops: Bool = false) throws(KeptRefusal) -> KeptPlan {
        let chosen = tree.chosen(ids)
        guard !chosen.isEmpty else { throw .nothingChosen }
        var writes: [KeptWrite] = [], missed: [KeptMissed] = []
        var taken = KeptTaken()
        for id in chosen {
            do throws(KeptMiss) {
                let write = try self.write(text, id, locale, stops)
                guard taken.insert(write.address, count: write.bytes.count) else { throw .sameBytes }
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
                if placed[write.row] == .at(write.address) {
                    notes[write.row] = nil
                    if self[write.row]?.data?.kind == write.kind, let now = whole(write) { states[write.row] = .bytes(now) }
                }
                let before = plan.way == .undo ? write.bytes : old
                let after = plan.way == .undo ? write.seen ?? old : write.bytes
                // Old bytes of another length can never be put back.
                if before.count == after.count {
                    changes.append(ValueChange(row: write.row, address: write.address, kind: write.kind,
                                               old: before, new: after, libraries: plan.libraries, ground: write.ground))
                }
                continue
            case .refused?: reason = .refused
            case .otherValueThere?: reason = .otherValueThere
            case .missed(let why)?: reason = why
            case nil: reason = .noAnswer
            }
            missed.append(KeptMissed(row: write.row, reason: reason))
            // #3488: of a row that moved nothing else is said; that its pointers moved is what is said.
            if placed[write.row] == .at(write.address) || reason == .leadsElsewhere { note(write.row, reason, plan.way) }
        }
        for miss in plan.missed { note(miss.row, miss.reason, plan.way) }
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

    /// #3434: the same write once more, over what lies there by now: "+5" calculates with that. As long as before.
    package func again(_ write: KeptWrite, typed text: String, over now: [UInt8], locale: Locale, stops: Bool = false) throws(KeptMiss) -> KeptWrite {
        guard write.kind.calculates, let data = self[write.row]?.data else { return write.over(now) }
        let bytes = try KeptValue.change(text, own: now, kind: write.kind, show: data.show, locale: locale, stops: stops)
        return KeptWrite(row: write.row, address: write.address, kind: write.kind, bytes: bytes, seen: now)
    }

    /// #3434: the values that an undo left alone, because others lay there, as an act of its own: over those that are known now.
    package mutating func plan(anyway writes: [KeptWrite]) -> KeptPlan {
        var new: [KeptWrite] = [], missed: [KeptMissed] = []
        for write in writes {
            if placed[write.row] != .at(write.address) || self[write.row]?.data?.kind != write.kind {
                missed.append(KeptMissed(row: write.row, reason: .moved))
            } else if case .bytes(let now)? = states[write.row] {
                new.append(write.over(Array(now.prefix(write.bytes.count))))
            } else {
                missed.append(KeptMissed(row: write.row, reason: .cannotBeRead))
            }
        }
        return newPlan(.change, new, missed)
    }

    /// #3450: why the row cannot take this text, whatever its value is now. True: it can, and nought would stay nought.
    package static func tries(_ text: String, for data: KeptData, locale: Locale) throws(KeptMiss) -> Bool {
        if case .ownType(let type) = data.kind { return try type.tries(text, locale: locale) }
        let zero = [UInt8](repeating: 0, count: data.kind.size)
        do throws(KeptMiss) {
            return try KeptValue.change(text, own: zero, kind: data.kind, show: data.show, locale: locale, stops: true) == zero
        } catch {
            guard error == .atLimit else { throw error }
            return false
        }
    }

    /// #3450: the newest step, as long as it is that of a new act.
    package var stepNumber: Int? { undoSteps.last.flatMap { $0.number > 0 ? $0.number : nil } }
    /// #3450: takes one step away whose values were put back. false: it is not there any more.
    package mutating func dropStep(_ number: Int) -> Bool {
        guard goingBack == nil, let index = undoSteps.lastIndex(where: { $0.number == number }) else { return false }
        undoSteps.remove(at: index)
        return true
    }

    // MARK: Undo

    public var undoAct: KeptAct? { undoSteps.last?.act }
    public var redoAct: KeptAct? { redoSteps.last?.act }

    /// One act back. A value is written back only where what we wrote still lies, and only when the row still stands
    /// there (a deleted one: when no other library list came since); a row where that failed leaves the
    /// step and says so (`note`), so one such row never blocks the steps before it.
    public mutating func undo() -> KeptUndo {
        guard goingBack == nil else { return .waiting }
        guard let step = undoSteps.popLast() else { return .nothing }
        switch step.work {
        case .rows(let changes, let frames):
            apply(changes, back: true)
            if let frames { frame = frames.before }
            redoSteps.append(step)
            return .done
        case .values(let changes):
            return goBack(.undo, changes, changes.map {
                goingBack($0, bytes: $0.old, seen: $0.new)
            })
        }
    }

    public mutating func redo() -> KeptUndo {
        guard goingBack == nil else { return .waiting }
        guard let step = redoSteps.popLast() else { return .nothing }
        switch step.work {
        case .rows(let changes, let frames):
            apply(changes, back: false)
            if let frames { frame = frames.after }
            pushBack(step)
            return .done
        case .values(let changes):
            return goBack(.redo, changes, changes.map {
                goingBack($0, bytes: $0.new, seen: $0.old)
            })
        }
    }

    /// The program ended or another is chosen: values, their steps, all open answers and the library list are gone.
    /// Rows and the other steps stay. Hand in the libraries of the next program after this.
    public mutating func programEnded() {
        run += 1
        (states, notes, found, unanswered, goingBack) = ([:], [:], [:], [], nil)
        undoSteps.removeAll(where: \.isValue)
        redoSteps.removeAll(where: \.isValue)
        libraries = nil
        workOut()
    }

    // MARK: Reading

    /// What to read for these rows of `shown`; numbers outside of it and rows without an address are left out.
    public func reads(for range: Range<Int>) -> KeptReads {
        reads(for: shown[range.clamped(to: 0..<shown.count)].map(\.id))
    }

    /// The same for rows in an order of the window's own.
    public func reads(for ids: [KeptID]) -> KeptReads {
        var reads = KeptReads(run: run)
        var known: [UInt64: Int] = [:]
        for id in ids {
            guard let data = self[id]?.data, case .at(let address)? = placed[id] else { continue }
            let index = known[address] ?? reads.pieces.count
            if index == reads.pieces.count {
                known[address] = index
                reads.pieces.append(KeptReads.Piece(address: address, size: data.kind.size))
            } else if reads.pieces[index].size < data.kind.size {
                reads.pieces[index] = KeptReads.Piece(address: address, size: data.kind.size)
            }
            reads.rows.append(KeptReads.Row(id: id, address: address, kind: data.kind, piece: index))
        }
        return reads
    }

    /// Takes in one answer per piece: the bytes from its start on, as many as could be read, or nil. Rows whose kind or
    /// address is another one by now stay as they are, and so does everything when the program has ended since.
    public mutating func take(_ answers: [[UInt8]?], for reads: KeptReads) {
        guard reads.run == run, answers.count == reads.pieces.count else { return }
        for row in reads.rows {
            guard self[row.id]?.data?.kind == row.kind, placed[row.id] == .at(row.address) else { continue }
            let size = row.kind.size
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
                                 onlyGroups: KeptRefusal = .groupsOnly,
                                 _ body: (inout KeptContent) -> Void) throws(KeptRefusal) {
        let chosen = tree.chosen(ids)
        guard !chosen.isEmpty else { throw .nothingChosen }
        let meant = valuesOnly ? chosen.filter { self[$0]?.isGroup == false } : chosen
        guard !meant.isEmpty else { throw onlyGroups }
        for id in meant {
            guard var item = tree.items[id] else { continue }
            body(&item.content)
            tree.set(id, item)
        }
        keep(act, meant.count)
    }

    /// Makes one step of what was done to the tree; none when nothing is different.
    private mutating func keep(_ act: KeptAct.Kind, _ rows: Int, _ frames: FrameChange? = nil) {
        let changes = tree.takeChanges()
        guard !changes.isEmpty || frames != nil else { return }
        forgetValues(changes)
        workOut()
        showAgain()
        push(Step(act: KeptAct(kind: act, rows: rows), work: .rows(changes, frames)))
    }

    private mutating func apply(_ changes: KeptTree.Changes, back: Bool) {
        tree.apply(changes, back: back)
        forgetValues(changes)
        workOut()
        showAgain()
    }

    /// Of rows that went, came, or have another kind. `workOut` sees to those with another address.
    private mutating func forgetValues(_ changes: KeptTree.Changes) {
        for change in changes.items {
            if self[change.id] == nil { found[change.id] = nil }
            if let a = change.before?.content.data, let b = change.after?.content.data, a.kind == b.kind { continue }
            states[change.id] = nil
            notes[change.id] = nil
        }
    }

    /// The address of every row, each once and after the row above it. A row that is at another one now has forgotten
    /// its value: what is known was read elsewhere.
    private mutating func workOut() {
        var now: [KeptID: PlaceState] = [:]
        now.reserveCapacity(count)
        var open = Array(tree.top.reversed())
        while let id = open.popLast() {
            guard let item = tree.items[id] else { continue }
            open.append(contentsOf: item.children.reversed())
            guard let data = item.content.data else { continue }
            now[id] = workedOut(data, parent: item.parent.flatMap { now[$0] }, found: found[id])
        }
        for (id, state) in placed where now[id] != state {
            states[id] = nil
            notes[id] = nil
        }
        placed = now
    }

    /// `parent`: what the row above was worked out to. `found`: where the row led, when it is a pointer row.
    func workedOut(_ data: KeptData, parent: PlaceState?, found: KeptFound? = nil) -> PlaceState {
        var state = data.place.workedOut(in: libraries, parent: parent)
        if let path = data.path, case .at(let base) = state {
            state = found.flatMap { $0.base == base && $0.path == path ? $0.state : nil } ?? .nowhere(.notFollowed)
        }
        if case .at(let address) = state, address > UInt64.max - UInt64(data.kind.size - 1) { return .nowhere(.pastEnd) }
        return state
    }

    /// The value after this write; nil when what stands behind the written bytes is not known.
    private func whole(_ write: KeptWrite) -> [UInt8]? {
        if write.bytes.count == write.kind.size { return write.bytes }
        guard case .bytes(let old)? = states[write.row], old.count == write.kind.size else { return nil }
        return write.bytes + old.dropFirst(write.bytes.count)
    }

    private mutating func note(_ id: KeptID, _ reason: KeptMiss, _ way: KeptPlan.Way) {
        guard placed[id] != nil else { return }
        notes[id] = way == .undo ? .notPutBack(reason) : .notChanged(reason)
    }

    private mutating func push(_ step: Step) {
        acts += 1
        redoSteps = []
        var step = step
        step.number = acts
        pushBack(step)
    }

    private mutating func pushBack(_ step: Step) {
        undoSteps.append(step)
        if undoSteps.count > limits.steps { undoSteps.removeFirst(undoSteps.count - max(0, limits.steps)) }
    }

    /// #3457: the neighbors of bits may have changed since: they stay as they were last seen, as long as our own bits still lie there.
    private func goingBack(_ change: ValueChange, bytes: [UInt8], seen: [UInt8]) -> KeptWrite {
        let write = KeptWrite(row: change.row, address: change.address, kind: change.kind, bytes: bytes, seen: seen, ground: change.ground)
        guard case .bits = change.kind, self[change.row]?.data?.kind == change.kind, placed[change.row] == .at(change.address),
              case .bytes(let now)? = states[change.row], change.kind.own(now) == change.kind.own(seen) else { return write }
        return write.over(now)
    }

    private mutating func goBack(_ way: KeptPlan.Way, _ changes: [ValueChange], _ writes: [KeptWrite]) -> KeptUndo {
        var standing: [KeptWrite] = [], missed: [KeptMissed] = []
        for (change, write) in zip(changes, writes) {
            let isThere = self[change.row] == nil ? change.libraries == libraries?.number
                : placed[change.row] == .at(change.address)
            if isThere { standing.append(write) } else { missed.append(KeptMissed(row: change.row, reason: .moved)) }
        }
        let plan = newPlan(way, standing, missed)
        // Also without writes: `finish` says what was missed and lets the next undo go on.
        unanswered.insert(plan.number)
        goingBack = plan.number
        return .write(plan)
    }

    private mutating func newPlan(_ way: KeptPlan.Way, _ writes: [KeptWrite], _ missed: [KeptMissed]) -> KeptPlan {
        lastPlan += 1
        if !writes.isEmpty { unanswered.insert(lastPlan) }
        return KeptPlan(way: way, writes: writes, missed: missed, number: lastPlan, acts: acts,
                        libraries: libraries?.number)
    }

    private func write(_ text: String, _ id: KeptID, _ locale: Locale, _ stops: Bool) throws(KeptMiss) -> KeptWrite {
        guard let data = self[id]?.data, let place = placed[id] else { throw .group }
        let address: UInt64
        switch place {
        case .at(let at): address = at
        case .nowhere(let fault): throw .nowhere(fault)
        }
        var seen: [UInt8]?
        switch states[id] ?? .notRead {
        case .notRead: break
        case .nowhere(let fault): throw .nowhere(fault)
        case .cannotBeRead: throw .cannotBeRead
        case .bytes(let bytes): seen = bytes
        }
        let bytes = try KeptValue.change(text, own: seen, kind: data.kind, show: data.show, locale: locale, stops: stops)
        return KeptWrite(row: id, address: address, kind: data.kind, bytes: bytes, seen: seen.map { Array($0.prefix(bytes.count)) })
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
        case bytes([UInt8])

        /// One column can hold numbers, texts and rows of bytes: they stand in this order.
        private var rank: Int {
            switch self {
            case .whole, .decimal: 0
            case .text: 1
            case .bytes: 2
            }
        }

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
            case (.bytes(let a), .bytes(let b)): a.lexicographicallyPrecedes(b) ? .orderedAscending : a == b ? .orderedSame : .orderedDescending
            case (.text, _), (.bytes, _), (_, .text), (_, .bytes): Self.compare(rank, other.rank)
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

    /// Numbers in their own order, then texts, rows of bytes, bits and own types, each by its length.
    private static func rank(_ kind: KeptKind) -> Int128 {
        let first = switch kind {
        case .number(let type): ValueType.allCases.firstIndex(of: type) ?? 0
        case .text(.utf8, _, _): 100
        case .text(.utf16, _, _): 101
        case .bytes: 102
        case .bits: 103
        case .ownType: 104
        }
        // Bits by their count, then by where they begin.
        let size = if case .bits(let bits) = kind { bits.count * 8 + bits.first } else { kind.size }
        return Int128(first) << 32 + Int128(size)
    }

    /// Nil where the row has none: it goes last.
    private func key(_ id: KeptID, _ column: KeptColumn) -> Key? {
        guard let row = self[id] else { return nil }
        switch column {
        case .name: return row.name.isEmpty ? nil : .text(row.name)
        case .address:
            guard case .at(let address)? = placed[id] else { return nil }
            return .whole(Int128(address))
        case .kind: return row.data.map { .whole(Self.rank($0.kind)) }
        case .value:
            guard let data = row.data, case .bytes(let bytes)? = states[id] else { return nil }
            let number: KeptValue.Number?
            switch data.kind {
            case .number(let type): number = KeptValue.number(bytes, data.show.kind(for: type))
            // #3568: by the number that is shown.
            case .ownType(let type): number = (try? type.seen(bytes)).flatMap { KeptValue.number($0, type.shown) }
            case .text, .bytes, .bits:
                if case .bytes = data.kind { return .bytes(bytes) }
                // Among the numbers, as one that they write.
                if case .bits(let bits) = data.kind {
                    return .whole(bits.joined(bytes, over: []).reversed().reduce(Int128(0)) { $0 << 8 | Int128($1) } >> Int128(bits.first))
                }
                return KeptValue.text(bytes, kind: data.kind, show: data.show, locale: KeptChoice.locale).map { .text($0) }
            }
            switch number {
            case .whole(let value)?: return .whole(value)
            case .decimal(let value)? where !value.isNaN: return .decimal(value)
            default: return nil
            }
        }
    }
}
