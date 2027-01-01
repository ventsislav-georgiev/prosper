import Foundation

/// #3393: what taking a file into the open list will do, for a question to the person. Made by `KeptList.merged`.
///
/// Rows are the same when they lie at the same place, wherever in the tree; one that counts from the row above, and a group (by
/// its name and what its file says it has lost), only below the same row. Pointer rows also need the same steps. Several rows can
/// lie at one place, and what a row hands on to those below it makes it no other one: first those that are equal find each other, then those of the same type, then the others.
public struct KeptMerge: Equatable, Sendable {
    /// For the rows that are at the same place and not equal.
    public enum Choice: CaseIterable, Sendable { case mine, theirs }

    /// Rows that will come. These three together are all rows of the file.
    public let added: Int
    /// Rows that are there already. One that the file has twice counts here the second time, and so does a group that would
    /// come only to stay empty.
    public let same: Int
    /// Rows whose place is there with another name, type or look.
    public let other: Int
    /// The notes of the file will be put below the own ones.
    public let joinsNotes: Bool

    struct Adding: Equatable, Sendable {
        let parent: KeptID?
        var lines: [KeptLine]
    }

    struct Meeting: Equatable, Sendable {
        let row: KeptID
        /// Nil when it is equal.
        var theirs: KeptContent?
        var extra: KeptExtra
    }

    let file: KeptFile
    let adding: [Adding]
    let meeting: [Meeting]
}

public extension KeptList {
    /// Changes nothing. Refused when the list cannot hold all of it.
    func merged(with file: KeptFile) throws(KeptRefusal) -> KeptMerge {
        var match = KeptMatch(self, file.lines)
        let plan = match.plan(file, joinsNotes: KeptFrame.joined(frame.notes, file.frame.notes) != frame.notes)
        guard plan.added <= limits.rows - count else { throw .tooManyRows(limit: limits.rows) }
        try checkTypes(adding: plan.adding.flatMap(\.lines).map(\.content))
        for add in plan.adding where (add.lines.map(\.depth).max() ?? 0) >= limits.depth - tree.depth(of: add.parent) {
            throw .tooDeep(limit: limits.depth)
        }
        guard KeptFrame.joined(frame.notes, file.frame.notes).utf8.count <= KeptFrame.notesLimit else {
            throw .notesTooLong(limit: KeptFrame.notesLimit)
        }
        guard OwnNamesPart.joined(frame.names, file.frame.names, .mine) != nil else { throw .tooManyNames(limit: OwnNamesLimits().names) }
        return plan
    }

    /// One act for rows and notes. The program the list names stays. Refused when the list has changed since `merged`.
    mutating func merge(_ plan: KeptMerge, _ choice: KeptMerge.Choice = .mine) throws(KeptRefusal) {
        guard try merged(with: plan.file) == plan else { throw .previewOutdated }
        func both(_ mine: KeptExtra, _ theirs: KeptExtra) -> KeptExtra {
            choice == .mine ? mine.adding(theirs) : theirs.adding(mine)
        }
        var changed: [(KeptID, KeptContent)] = []
        for meeting in plan.meeting {
            guard let mine = self[meeting.row] else { continue }
            var row = mine
            if choice == .theirs, let theirs = meeting.theirs {
                row = theirs
                // The same one; the own text of it may say more about the folder.
                if let place = mine.data?.place { row.data?.place = place }
            }
            row.extra = both(mine.extra, meeting.extra)
            // #3495: said of the bits that stay, by the one whose bits they are.
            var theirs = KeptContent(data: row.data)
            theirs.extra = meeting.extra
            row.asksWhichBits = row.data?.kind == mine.data?.kind ? mine.asksWhichBits : theirs.asksWhichBits
            if row != mine { changed.append((meeting.row, row)) }
        }
        // #3590: rows that take the other content can bring types too.
        try checkTypes(leaving: changed.compactMap { self[$0.0] }, adding: changed.map(\.1) + plan.adding.flatMap(\.lines).map(\.content))
        var frame = frame
        frame.notes = KeptFrame.joined(frame.notes, plan.file.frame.notes)
        frame.names = OwnNamesPart.joined(frame.names, plan.file.frame.names, choice) ?? frame.names
        frame.types = OwnTypesPart.joined(frame.types, plan.file.frame.types)
        frame.extra = both(frame.extra, plan.file.frame.extra)
        together(.merge, frame, changing: changed, adding: plan.adding)
    }

    /// The file in place of all rows, notes and the program's name, as one act. Gives the new rows in the order of `file.lines`.
    /// No value is taken over, so none is known until it is read.
    @discardableResult
    mutating func open(_ file: KeptFile) throws(KeptRefusal) -> [KeptID] {
        guard file.lines.count <= limits.rows else { throw .tooManyRows(limit: limits.rows) }
        guard file.lines.allSatisfy({ $0.depth < limits.depth }) else { throw .tooDeep(limit: limits.depth) }
        return together(.open, file.frame, isEmptied: true, adding: [.init(parent: nil, lines: file.lines)])
    }

    /// One act: call it when the person has finished typing.
    mutating func setNotes(_ notes: String) throws(KeptRefusal) {
        guard notes.utf8.count <= KeptFrame.notesLimit else { throw .notesTooLong(limit: KeptFrame.notesLimit) }
        var frame = frame
        frame.notes = notes
        together(.notes, frame)
    }
}

extension KeptFrame {
    /// An empty line between. Notes that are in there already do not come again.
    static func joined(_ mine: String, _ theirs: String) -> String {
        if theirs.allSatisfy(\.isWhitespace) { return mine }
        if mine.isEmpty { return theirs }
        let gap = "\n\n"
        if (gap + mine + gap).range(of: gap + theirs + gap, options: .literal) != nil { return mine }
        return mine + gap + theirs
    }
}

/// Finds for each row of a file the row of the list that it is.
private struct KeptMatch {
    enum Target: Hashable {
        case top
        case row(KeptID)
        /// The row of this number in the file, which will come.
        case new(Int)
    }

    enum Key: Hashable {
        case place(KeptPlace, KeptPath?)
        case below(Target, KeptPlace, KeptPath?)
        /// The last one: why a row of another list came without a value. Two that lost different things are two rows.
        case group(Target, String, KeptJSON?)

        init(_ row: KeptContent, _ parent: Target) {
            guard let data = row.data else {
                self = .group(parent, row.name, row.extra.fields[ForeignMark.field])
                return
            }
            self = data.place.base == .parent ? .below(parent, data.place, data.path) : .place(data.place.withoutHome, data.path)
        }
    }

    struct Typed: Hashable {
        let key: Key
        let kind: KeptKind?
    }

    struct Whole: Hashable {
        let typed: Typed
        let name: String
        let color: KeptColor?
        let isInPanel: Bool
        // Not `below` (#3508): of rows that differ in it alone the own one stays as it is.
        let show: KeptShow?
        let choices: [KeptChoice]

        init(_ row: KeptContent, _ parent: Target) {
            typed = Typed(key: Key(row, parent), kind: row.data?.kind)
            (name, color, show, choices) = (row.name, row.color, row.data?.show, row.data?.choices ?? [])
            isInPanel = row.isInPanel
        }
    }

    /// Rows still to be found, each step past a taken one made only once.
    struct Queue {
        var ids: [KeptID] = []
        var at = 0

        mutating func next(_ taken: Set<KeptID>) -> KeptID? {
            while at < ids.count, taken.contains(ids[at]) { at += 1 }
            return at < ids.count ? ids[at] : nil
        }
    }

    private let lines: [KeptLine]
    private let parents: [Int?]
    private var whole: [Whole: Queue] = [:]
    private var typed: [Typed: Queue] = [:]
    private var keyed: [Key: Queue] = [:]
    private var taken: Set<KeptID> = []
    private var targets: [Target?]
    private var isOther: Set<Int> = []
    /// Where a row of the file went, for one that is equal to it.
    private var known: [Whole: Target] = [:]

    init(_ list: KeptList, _ lines: [KeptLine]) {
        self.lines = lines
        targets = Array(repeating: nil, count: lines.count)
        var above: [Int] = [], parents: [Int?] = []
        for (at, line) in lines.enumerated() {
            above.removeLast(max(0, above.count - max(0, line.depth)))
            parents.append(above.last)
            above.append(at)
        }
        self.parents = parents
        list.tree.walk { id, _ in
            guard let row = list[id] else { return true }
            let mark = Whole(row, list.parent(of: id).map { .row($0) } ?? .top)
            whole[mark, default: Queue()].ids.append(id)
            typed[mark.typed, default: Queue()].ids.append(id)
            keyed[mark.typed.key, default: Queue()].ids.append(id)
            return true
        }
    }

    mutating func plan(_ file: KeptFile, joinsNotes: Bool) -> KeptMerge {
        let counted = lines.indices.filter { lines[$0].content.data.map { $0.place.base == .parent } ?? true }
        let isCounted = Set(counted)
        find(lines.indices.filter { !isCounted.contains($0) })
        // The others need to know first where the row above them went.
        for level in Dictionary(grouping: counted, by: { lines[$0].depth }).sorted(by: { $0.key < $1.key }) { find(level.value) }

        var extras: [Target: KeptExtra] = [:], order: [KeptID] = [], theirs: [KeptID: KeptContent] = [:]
        var children: [Target: [Int]] = [:], roots: [Target] = [], hasRows: Set<Int> = []
        for at in lines.indices {
            guard let target = targets[at] else { continue }
            if let parent = parents[at] { hasRows.insert(parent) }
            if case .row(let id) = target, extras[target] == nil { order.append(id) }
            // Of two equal rows of the file the first one's fields count.
            extras[target] = (extras[target] ?? KeptExtra()).adding(lines[at].content.extra)
            switch target {
            case .row(let id):
                if isOther.contains(at) { theirs[id] = lines[at].content }
            case .new(at):
                let parent = parent(at)
                if case .new = parent {} else if children[parent] == nil { roots.append(parent) }
                children[parent, default: []].append(at)
            default: break
            }
        }
        /// The row and all that come with it. None for a group whose rows are all somewhere else already.
        func coming(_ at: Int, _ depth: Int) -> [KeptLine] {
            let below = (children[.new(at)] ?? []).flatMap { coming($0, depth + 1) }
            var content = self.lines[at].content
            if content.isGroup, below.isEmpty, hasRows.contains(at) { return [] }
            content.extra = extras[.new(at)] ?? content.extra
            return [KeptLine(depth: depth, content: content)] + below
        }
        let adding = roots.compactMap { root -> KeptMerge.Adding? in
            let rows = (children[root] ?? []).flatMap { coming($0, 0) }
            guard !rows.isEmpty else { return nil }
            if case .row(let id) = root { return .init(parent: id, lines: rows) }
            return .init(parent: nil, lines: rows)
        }
        let added = adding.reduce(0) { $0 + $1.lines.count }
        return KeptMerge(added: added, same: self.lines.count - added - isOther.count, other: isOther.count,
                         joinsNotes: joinsNotes, file: file, adding: adding,
                         meeting: order.map { .init(row: $0, theirs: theirs[$0], extra: extras[.row($0)] ?? KeptExtra()) })
    }

    private func parent(_ at: Int) -> Target { parents[at].flatMap { targets[$0] } ?? .top }

    private mutating func find(_ rows: [Int]) {
        var left: [(at: Int, mark: Whole)] = []
        for at in rows {
            let mark = Whole(lines[at].content, parent(at))
            if let id = whole[mark]?.next(taken) { settle(at, mark, .row(id)) } else { left.append((at, mark)) }
        }
        let rounds: [(inout KeptMatch, Whole) -> KeptID?] = [
            { $0.typed[$1.typed]?.next($0.taken) }, { $0.keyed[$1.typed.key]?.next($0.taken) },
        ]
        for round in rounds {
            left = left.filter { at, mark in
                if known[mark] != nil { return true }
                guard let id = round(&self, mark) else { return true }
                isOther.insert(at)
                settle(at, mark, .row(id))
                return false
            }
        }
        for (at, mark) in left { settle(at, mark, known[mark] ?? .new(at)) }
    }

    private mutating func settle(_ at: Int, _ mark: Whole, _ target: Target) {
        targets[at] = target
        if known[mark] == nil { known[mark] = target }
        if case .row(let id) = target { taken.insert(id) }
    }
}
