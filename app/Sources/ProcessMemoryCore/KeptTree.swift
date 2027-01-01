import Foundation

/// Lasting: a number of one list is never given to a second row, also not after a delete and its undo.
public struct KeptID: Hashable, Sendable {
    let number: UInt64
    /// #3597: for what stands beside the rows. Rows are counted from one, so none ever has it.
    package static func beside(_ number: UInt32) -> KeptID { KeptID(number: .max - UInt64(number)) }
}

/// What a row with a value has and a group has not.
public struct KeptData: Equatable, Sendable {
    public var place: KeptPlace
    /// A look that the new kind does not have is given up with the old one.
    public var kind: KeptKind { didSet { if !show.fits(kind) { show = .usual } } }
    /// Always one that fits the kind.
    public var show: KeptShow { didSet { if !show.fits(kind) { show = .usual } } }
    /// Names for some of its values; most rows have none.
    public var choices: [KeptChoice]
    /// Not nil: a pointer row, and `place` is where its first pointer lies.
    public var path: KeptPath?
    public var isHex: Bool {
        get { show == .hex }
        set { if newValue { show = .hex } else if show == .hex { show = .usual } }
    }

    public init(place: KeptPlace, kind: ValueType, isHex: Bool = false) {
        self.init(place: place, kind: kind, show: isHex ? .hex : .usual)
    }

    public init(place: KeptPlace, kind: ValueType, show: KeptShow, choices: [KeptChoice] = [], path: KeptPath? = nil) {
        self.init(place: place, kind: .number(kind), show: show, choices: choices, path: path)
    }

    public init(place: KeptPlace, kind: KeptKind, show: KeptShow = .usual, choices: [KeptChoice] = [], path: KeptPath? = nil) {
        (self.place, self.kind, self.choices, self.path) = (place, kind, choices, path)
        self.show = show.fits(kind) ? show : .usual
    }
}

public enum KeptColor: String, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple, gray
}

/// What a person gives a row. `data` nil makes it a group.
public struct KeptContent: Equatable, Sendable {
    /// May be empty; then the window shows `KeptWords.name`.
    public var name: String
    public var data: KeptData?
    public var color: KeptColor?
    /// #3468: it stands in the small panel. Only of a row with a value.
    public var isInPanel = false
    /// #3508: what goes from it to the rows below it. It stays when there are none.
    public var below: KeptBelow = []
    /// What its file said of it that this version does not know; goes back into the file.
    var extra = KeptExtra()

    public init(name: String = "", data: KeptData?, color: KeptColor? = nil) {
        self.name = name
        self.data = data
        self.color = color
    }

    public var isGroup: Bool { data == nil }
}

/// Where rows go.
public enum KeptSpot: Equatable, Sendable {
    case before(KeptID)
    case after(KeptID)
    /// Below this row, as its last children.
    case into(KeptID)
    case end
}

public struct KeptLimits: Equatable, Sendable {
    public var rows = 10_000
    /// Rows one below the other; a row at the top is the first.
    public var depth = 16
    public var steps = 100

    public init() {}
}

/// Why an act did not happen. Nothing has changed.
public enum KeptRefusal: Error, Equatable, Sendable {
    /// None of the chosen rows is in the list.
    case nothingChosen
    /// The row to go to is not in the list.
    case noSuchRow
    case intoItself
    case tooManyRows(limit: Int)
    case tooDeep(limit: Int)
    /// Only groups were chosen, for something only a value has.
    case groupsOnly
    case groupsHaveNoAddress
    /// #3508: for something that only goes to rows below.
    case nothingBelow
    /// The rows are not as they were when the preview of a shift was made.
    case previewOutdated
    case notesTooLong(limit: Int)
    case tooManyNames(limit: Int)
    /// #3590: types of one's own, more than a file can have.
    case tooManyTypes(limit: Int)
}

/// The rows and who lies below whom. Keeps what each changed row was before, so any act can be taken back.
struct KeptTree: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        var content: KeptContent
        var parent: KeptID?
        var children: [KeptID] = []
    }

    struct Change: Equatable, Sendable {
        let id: KeptID
        let before: Item?
        let after: Item?
    }

    struct Changes: Equatable, Sendable {
        var items: [Change] = []
        var topBefore: [KeptID] = []
        var topAfter: [KeptID] = []
        var isEmpty: Bool { items.isEmpty && topBefore == topAfter }
    }

    private(set) var items: [KeptID: Item] = [:]
    private(set) var top: [KeptID] = []
    private var before: [KeptID: Item?] = [:]
    private var topBefore: [KeptID]?

    // MARK: Looking

    func children(of parent: KeptID?) -> [KeptID] {
        guard let parent else { return top }
        return items[parent]?.children ?? []
    }

    /// Every row below `parent` in the order shown. `visit` says whether to go on below that row.
    func walk(below parent: KeptID? = nil, depth: Int = 1, _ visit: (KeptID, Int) -> Bool) {
        for id in children(of: parent) where visit(id, depth) { walk(below: id, depth: depth + 1, visit) }
    }

    /// The chosen rows that are in the list, in the order shown.
    func chosen(_ ids: Set<KeptID>) -> [KeptID] {
        var result: [KeptID] = []
        walk { id, _ in
            if ids.contains(id) { result.append(id) }
            return true
        }
        return result
    }

    /// The same, without rows that lie below another chosen one.
    func chosenTops(_ ids: Set<KeptID>) -> [KeptID] {
        var result: [KeptID] = []
        walk { id, _ in
            guard ids.contains(id) else { return true }
            result.append(id)
            return false
        }
        return result
    }

    /// These rows and all below them.
    func withAllBelow(_ tops: [KeptID]) -> [KeptID] {
        var result: [KeptID] = []
        for id in tops {
            result.append(id)
            walk(below: id) { below, _ in
                result.append(below)
                return true
            }
        }
        return result
    }

    /// Rows from the top down to this one; 0 for the top itself.
    func depth(of id: KeptID?) -> Int { path(to: id).count }

    /// This row and all above it.
    func path(to id: KeptID?) -> [KeptID] {
        var result: [KeptID] = []
        var at = id
        while let id = at {
            result.append(id)
            at = items[id]?.parent
        }
        return result
    }

    /// Rows one below the other from this one on; 1 for a row without children.
    func height(of id: KeptID) -> Int {
        var deepest = 1
        walk(below: id, depth: 2) { _, depth in
            deepest = max(deepest, depth)
            return true
        }
        return deepest
    }

    // MARK: Changing

    mutating func set(_ id: KeptID, _ item: Item?) {
        if !before.keys.contains(id) { before.updateValue(items[id], forKey: id) }
        items[id] = item
    }

    mutating func setChildren(of parent: KeptID?, _ children: [KeptID]) {
        guard let parent else {
            if topBefore == nil { topBefore = top }
            top = children
            return
        }
        guard var item = items[parent] else { return }
        item.children = children
        set(parent, item)
    }

    /// Takes rows out of their places and puts them, in this order, below `parent` before its child number `index`,
    /// counted with the rows that go.
    mutating func move(_ ids: [KeptID], below parent: KeptID?, at index: Int) {
        let moved = Set(ids)
        let ahead = self.children(of: parent).prefix(index).filter { !moved.contains($0) }.count
        for old in Set(ids.map { items[$0]?.parent }) {
            setChildren(of: old, children(of: old).filter { !moved.contains($0) })
        }
        for id in ids {
            guard var item = items[id] else { continue }
            item.parent = parent
            set(id, item)
        }
        var children = self.children(of: parent)
        children.insert(contentsOf: ids, at: min(ahead, children.count))
        setChildren(of: parent, children)
    }

    /// What was changed since the last call.
    mutating func takeChanges() -> Changes {
        defer { (before, topBefore) = ([:], nil) }
        let changed = before.compactMap { id, old in
            old == items[id] ? nil : Change(id: id, before: old, after: items[id])
        }
        return Changes(items: changed, topBefore: topBefore ?? top, topAfter: top)
    }

    mutating func apply(_ changes: Changes, back: Bool) {
        for change in changes.items { items[change.id] = back ? change.before : change.after }
        top = back ? changes.topBefore : changes.topAfter
    }
}
