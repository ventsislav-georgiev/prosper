import Foundation

public struct OwnNamesLimits: Equatable, Sendable {
    public var names = 100_000
    public var steps = KeptLimits().steps

    public init() {}
}

public struct OwnNameAct: Equatable, Sendable {
    public enum Kind: CaseIterable, Sendable { case add, delete, name, note, color, place, confirm, open, merge, lastRun }

    public let kind: Kind
    public let names: Int
}

/// A name with what is worked out of it once.
struct OwnNameItem: Sendable, PointerMapPrivate {
    let name: OwnName
    let key: String
    let count: Int
    let letters: UInt64
    /// Only of a worked-out one.
    let text: AddressText?
    let uses: Set<String>
    let isOfNumbers: Bool

    init(_ name: OwnName) {
        self.name = name
        key = OwnNameRule.key(name.name)
        (count, letters) = (key.unicodeScalars.count, Self.letters(key))
        if case .workedOut(let typed, _, _) = name.place {
            let read = AddressText(typed), uses = OwnNameUses(read)
            (text, self.uses, isOfNumbers) = (read, uses.keys, !uses.hasName)
        } else {
            (text, uses, isOfNumbers) = (nil, [], false)
        }
    }

    /// Which letters there are, some sharing a bit.
    static func letters(_ key: String) -> UInt64 { key.unicodeScalars.reduce(0) { $0 | 1 << UInt64($1.value & 63) } }
}

/// #3427: the names a person gave to places. A plain value: it reads nothing and has no clock.
///
/// Every change is checked first and then done in one step, so a refused one leaves all as it was. After a change, and when libraries
/// or bytes have come, call `workOut`: until then a worked-out name that it touches says `loading`.
public struct OwnNames: Sendable, PointerMapPrivate {
    /// Names that name others, one behind the other.
    public static let depthLimit = 16

    private struct Change: Sendable, PointerMapPrivate {
        let id: OwnNameID
        let before: OwnName?
        let after: OwnName?
    }

    private struct Step: Sendable, PointerMapPrivate {
        let act: OwnNameAct
        let changes: [Change]
    }

    public let limits: OwnNamesLimits
    /// Nil: no program is looked at.
    public private(set) var ground: OwnNameGround?
    private(set) var items: [OwnNameID: OwnNameItem] = [:]
    private(set) var byKey: [String: OwnNameID] = [:]
    /// Those that are here, by address.
    private(set) var spots: [OwnNameSpot] = []
    private var states: [OwnNameID: OwnNameState] = [:]
    /// By the key of a name: the worked-out ones that have it in their text, whether there is such a name or not.
    private var users: [String: Set<OwnNameID>] = [:]
    private var worked: Set<OwnNameID> = []
    /// Still to be worked out.
    private var stale: Set<OwnNameID> = []
    private var depths: [OwnNameID: Int] = [:]
    private var lastRun: OwnNameRun?
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    private var lastID: UInt64 = 0

    public init(limits: OwnNamesLimits = OwnNamesLimits()) { self.limits = limits }

    // MARK: Looking

    public var count: Int { items.count }
    /// In the order they were made.
    public var ids: [OwnNameID] { items.keys.sorted() }
    public subscript(id: OwnNameID) -> OwnName? { items[id]?.name }
    public func state(of id: OwnNameID) -> OwnNameState? { states[id] }
    /// `workOut` has something to do.
    public var needsWork: Bool { !stale.isEmpty }

    // MARK: Changes

    /// The mark comes by itself: a text with a bracket or an own name is worked out again and again; any other is an address, fixed
    /// inside a library and else for this run only.
    @discardableResult
    public mutating func add(_ name: String, at text: String, note: String = "", color: KeptColor? = nil,
                             with others: any AddressNames) throws(OwnNameRefusal) -> OwnNameID {
        let new = try newName(name, note)
        return add(OwnName(new, try place(text, key: OwnNameRule.key(new), others), note: note, color: color))
    }

    /// For a line that shows this address.
    @discardableResult
    public mutating func add(_ name: String, at address: UInt64, note: String = "", color: KeptColor? = nil) throws(OwnNameRefusal) -> OwnNameID {
        let new = try newName(name, note)
        guard let ground else { throw .noProgram }
        return add(OwnName(new, ground.place(of: address), note: note, color: color))
    }

    private func newName(_ name: String, _ note: String) throws(OwnNameRefusal) -> String {
        let new = try Self.name(name, with: note)
        guard byKey[OwnNameRule.key(new)] == nil else { throw .taken }
        try Self.check(note: note)
        guard count < limits.names else { throw .tooMany(limit: limits.names) }
        return new
    }

    /// #3504: with a note nothing has to be typed for a name: then the note stands alone, and its name is empty.
    private static func name(_ typed: String, with note: String) throws(OwnNameRefusal) -> String {
        OwnName.isBlank(typed) && !OwnName.isBlank(note) ? "" : try OwnNameRule(typed).name
    }

    private mutating func add(_ name: OwnName) -> OwnNameID {
        let id = newID()
        keep(name.name.isEmpty ? .note : .add, [Change(id: id, before: nil, after: name)])
        return id
    }

    /// Address texts with the old name in them get the new one, in the same step. #3504: one with a note can lose its name; then these
    /// texts stay as they are, as when a name is deleted.
    public mutating func rename(_ id: OwnNameID, to name: String) throws(OwnNameRefusal) {
        guard let item = items[id] else { throw .noSuchName }
        if try Self.name(name, with: item.name.note).isEmpty { return try change([id], .name) { $0.name = "" } }
        let rule = try OwnNameRule(name), key = OwnNameRule.key(rule.name)
        guard byKey[key] ?? id == id else { throw .taken }
        var new = item.name
        new.name = rule.name
        guard key != item.key else { return keep(.name, [Change(id: id, before: item.name, after: new)]) }
        // Something can have this name in its text already, and be in the text of this one.
        try checkChain(item.uses, key)
        var changes = [Change(id: id, before: item.name, after: new)]
        for user in (users[item.key] ?? []).sorted() {
            guard let old = items[user]?.name, case .workedOut(let text, let builds, let run) = old.place else { continue }
            let written = OwnNameUses.renamed(text, [item.key: rule.written])
            guard written.unicodeScalars.count <= AddressText.lengthLimit else { throw .textTooLong(limit: AddressText.lengthLimit) }
            var other = old
            other.place = .workedOut(written, builds: builds, run: run)
            changes.append(Change(id: user, before: old, after: other))
        }
        keep(.name, changes, count: 1)
    }

    public mutating func setNote(_ ids: Set<OwnNameID>, _ note: String) throws(OwnNameRefusal) {
        try Self.check(note: note)
        guard OwnName.isBlank(note) else { return try change(ids, .note) { $0.note = note } }
        // #3504: nothing is left of a note that stood alone.
        var changes: [Change] = [], isKnown = false
        for id in ids.sorted() {
            guard let old = items[id]?.name else { continue }
            isKnown = true
            var new: OwnName? = old
            if old.name.isEmpty { new = nil } else { new?.note = note }
            changes.append(Change(id: id, before: old, after: new))
        }
        guard isKnown else { throw .nothingChosen }
        keep(.note, changes)
    }

    public mutating func setColor(_ ids: Set<OwnNameID>, _ color: KeptColor?) throws(OwnNameRefusal) {
        try change(ids, .color) { $0.color = color }
    }

    public mutating func setPlace(_ id: OwnNameID, to text: String, with others: any AddressNames) throws(OwnNameRefusal) {
        guard let item = items[id] else { throw .noSuchName }
        let place = try place(text, key: item.key, others)
        try change([id], .place) { $0.place = place }
    }

    /// The person says that the probable places of these are right: they count for the version that is loaded now. Those that are not of
    /// another version stay as they are.
    public mutating func confirm(_ ids: Set<OwnNameID>, with others: any AddressNames) throws(OwnNameRefusal) {
        guard let ground else { throw .noProgram }
        var changes: [Change] = []
        for id in ids.sorted() {
            guard let item = items[id], case .otherVersion(let address) = states[id] else { continue }
            var new = item.name
            if case .workedOut(let text, _, let run) = new.place, let read = item.text {
                // Looked at again: only what it goes through now may be written down, and only where the person saw it lead.
                let work = work(read, item.uses, others, ground)
                guard work.outcome == .value(address), work.ask.needs == nil else { throw .outdated }
                new.place = .workedOut(text, builds: work.ask.builds, run: run)
            } else {
                new.place = ground.place(of: address)
            }
            changes.append(Change(id: id, before: item.name, after: new))
        }
        guard !changes.isEmpty else { throw .nothingToConfirm }
        keep(.confirm, changes)
    }

    public mutating func delete(_ ids: Set<OwnNameID>) throws(OwnNameRefusal) {
        let changes = ids.sorted().compactMap { id in items[id].map { Change(id: id, before: $0.name, after: nil) } }
        guard !changes.isEmpty else { throw .nothingChosen }
        keep(.delete, changes)
    }

    public mutating func deleteAll() throws(OwnNameRefusal) { try delete(Set(items.keys)) }

    static func check(note: String) throws(OwnNameRefusal) {
        guard note.unicodeScalars.count <= OwnNameRule.noteLimit else { throw .noteTooLong(limit: OwnNameRule.noteLimit) }
    }

    private mutating func change(_ ids: Set<OwnNameID>, _ act: OwnNameAct.Kind, _ body: (inout OwnName) -> Void) throws(OwnNameRefusal) {
        var changes: [Change] = [], isKnown = false
        for id in ids.sorted() {
            guard let old = items[id]?.name else { continue }
            isKnown = true
            var new = old
            body(&new)
            if new != old { changes.append(Change(id: id, before: old, after: new)) }
        }
        guard isKnown else { throw .nothingChosen }
        keep(act, changes)
    }

    /// `key`: of the name that will stand there.
    private func place(_ text: String, key: String, _ others: any AddressNames) throws(OwnNameRefusal) -> OwnNamePlace {
        guard let ground else { throw .noProgram }
        let read = AddressText(text), uses = OwnNameUses(read), keys = uses.keys
        try checkChain(keys, key)
        let work = work(read, keys, others, ground)
        if let needs = work.ask.needs { throw .needs(needs) }
        guard case .value(let address) = work.outcome else { throw .address(work.outcome) }
        guard uses.hasPointer || keys.contains(where: { byKey[$0] != nil }) else { return ground.place(of: address) }
        return .workedOut(text.trimmingCharacters(in: .whitespacesAndNewlines), builds: work.ask.builds,
                          run: uses.hasName ? nil : ground.run)
    }

    /// Whether names in a text lead back to this one. Stops at the limit, so a circle further off cannot hold it.
    private func checkChain(_ uses: Set<String>, _ key: String) throws(OwnNameRefusal) {
        var level = uses
        for _ in 0..<Self.depthLimit {
            guard !level.contains(key) else { throw .circle }
            level = level.reduce(into: []) { next, one in
                if let id = byKey[one], let item = items[id] { next.formUnion(item.uses) }
            }
            if level.isEmpty { return }
        }
        throw .tooDeep(limit: Self.depthLimit)
    }

    // MARK: Files

    /// All that is there goes, as one act.
    public mutating func open(_ part: OwnNamesPart) throws(OwnNameRefusal) {
        guard part.names.count <= limits.names else { throw .tooMany(limit: limits.names) }
        var changes = ids.map { Change(id: $0, before: items[$0]?.name, after: nil) }
        for name in part.names { changes.append(Change(id: newID(), before: nil, after: name)) }
        keep(.open, changes, count: part.names.count)
    }

    /// Of a list that has just been made.
    fileprivate mutating func begin(_ part: OwnNamesPart, _ first: UInt64) throws(OwnNameRefusal) {
        lastID = first
        try open(part)
        (undoSteps, redoSteps) = ([], [])
    }

    /// Of a note without a name: the note and its place, as a file has it.
    private static func words(_ name: OwnName) -> [String] {
        switch name.place {
        case .fixed(let library, let build, let offset): [name.note, build.uuidString, PlaceText.whole(KeptPlace.library(library, offset).withoutHome)]
        case .workedOut(let text, _, _): [name.note, OwnNamesPart.withoutHome(text, [])]
        case .thisRun(let address, _): [name.note, "", PlaceText.hex(address)]
        }
    }

    /// Changes nothing. For a question to the person when `other` is not 0.
    public func merged(with part: OwnNamesPart) throws(OwnNameRefusal) -> OwnNamesMerge {
        var plan = OwnNamesMerge(part: part)
        var alone: [[String]: [OwnNameID]] = [:]
        if part.names.contains(where: { $0.name.isEmpty }) {
            for id in ids.reversed() { if let one = items[id]?.name, one.name.isEmpty { alone[Self.words(one), default: []].append(id) } }
        }
        for (at, name) in part.names.enumerated() {
            if name.name.isEmpty {
                // #3504: a note without a name is there already when the same words stand at the same place.
                if let id = alone[Self.words(name)]?.popLast(), let mine = items[id]?.name {
                    plan.same.append(OwnNamesMerge.Meeting(at: at, id: id, mine: mine))
                } else { plan.added.append(at) }
                continue
            }
            guard let id = byKey[OwnNameRule.key(name.name)], let mine = items[id]?.name else { plan.added.append(at); continue }
            let meeting = OwnNamesMerge.Meeting(at: at, id: id, mine: mine)
            if mine.place.isSame(as: name.place) { plan.same.append(meeting) } else { plan.other.append(meeting) }
        }
        guard plan.added.count <= limits.names - count else { throw .tooMany(limit: limits.names) }
        return plan
    }

    /// One act. Refused when the names have changed since `merged`.
    public mutating func merge(_ plan: OwnNamesMerge, _ choice: OwnNamesMerge.Choice = .mine) throws(OwnNameRefusal) {
        guard try merged(with: plan.part) == plan else { throw .outdated }
        let theirs = plan.part.names
        var changes: [Change] = [], new = plan.added.map { theirs[$0] }
        for meeting in plan.same {
            // What only the file says is added; nothing of the own is lost.
            var mine = meeting.mine
            let other = theirs[meeting.at]
            if mine.note.isEmpty { mine.note = other.note }
            mine.color = mine.color ?? other.color
            mine.extra = mine.extra.adding(other.extra)
            if mine != meeting.mine { changes.append(Change(id: meeting.id, before: meeting.mine, after: mine)) }
        }
        switch choice {
        case .mine: break
        case .theirs:
            for meeting in plan.other {
                var other = theirs[meeting.at]
                other.extra = other.extra.adding(meeting.mine.extra)
                changes.append(Change(id: meeting.id, before: meeting.mine, after: other))
            }
        case .both:
            guard new.count + plan.other.count <= limits.names - count else { throw .tooMany(limit: limits.names) }
            var used = Set(new.map { OwnNameRule.key($0.name) }), numbered: [String: String] = [:], numbers: [String: Int] = [:]
            for meeting in plan.other {
                var other = theirs[meeting.at]
                let old = OwnNameRule.key(other.name)
                other.name = freeName(other.name, &used, &numbers)
                numbered[old] = AddressText.written(other.name)
                new.append(other)
            }
            // Texts of the file mean its own names.
            for at in new.indices {
                guard case .workedOut(let text, let builds, let run) = new[at].place else { continue }
                let written = OwnNameUses.renamed(text, numbered)
                guard written.unicodeScalars.count <= AddressText.lengthLimit else { throw .textTooLong(limit: AddressText.lengthLimit) }
                new[at].place = .workedOut(written, builds: builds, run: run)
            }
        }
        for name in new { changes.append(Change(id: newID(), before: nil, after: name)) }
        keep(.merge, changes, count: new.count + (choice == .theirs ? plan.other.count : 0))
    }

    /// "health 2", or the next number that is free here and in `used`. `numbers`: where to go on for each beginning, as many long names
    /// can have the same one.
    private func freeName(_ name: String, _ used: inout Set<String>, _ numbers: inout [String: Int]) -> String {
        let beginning = OwnNameRule.key(String(name.unicodeScalars.prefix(OwnNameRule.lengthLimit - 8)))
        var number = numbers[beginning] ?? 2
        defer { numbers[beginning] = number }
        while true {
            let end = " \(number)", new = String(name.unicodeScalars.prefix(OwnNameRule.lengthLimit - end.count)) + end
            let key = OwnNameRule.key(new)
            if byKey[key] == nil, used.insert(key).inserted { return new }
            number += 1
        }
    }

    // MARK: Undo

    public var undoAct: OwnNameAct? { undoSteps.last?.act }
    public var redoAct: OwnNameAct? { redoSteps.last?.act }

    /// False when there is nothing to undo.
    @discardableResult
    public mutating func undo() -> Bool {
        guard let step = undoSteps.popLast() else { return false }
        apply(step.changes.map { Change(id: $0.id, before: $0.after, after: $0.before) })
        redoSteps.append(step)
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard let step = redoSteps.popLast() else { return false }
        apply(step.changes)
        undoSteps.append(step)
        return true
    }

    private mutating func keep(_ act: OwnNameAct.Kind, _ changes: [Change], count: Int? = nil) {
        let changes = changes.filter { $0.before != $0.after }
        guard !changes.isEmpty else { return }
        apply(changes)
        redoSteps = []
        undoSteps.append(Step(act: OwnNameAct(kind: act, names: count ?? changes.count), changes: changes))
        if undoSteps.count > limits.steps { undoSteps.removeFirst(undoSteps.count - max(0, limits.steps)) }
    }

    private mutating func newID() -> OwnNameID {
        lastID += 1
        return OwnNameID(number: lastID)
    }

    /// All old names go before the new ones come, as one can have the name another had.
    private mutating func apply(_ changes: [Change]) {
        var touched: Set<String> = [], new: [(OwnNameID, OwnNameState?)] = [], come: [(OwnNameID, OwnNameItem)] = []
        for change in changes {
            let item = change.after.map { OwnNameItem($0) }
            if let item, let old = items[change.id], old.key == item.key, old.name.place == item.name.place {
                items[change.id] = item
                continue
            }
            if let old = items.removeValue(forKey: change.id) {
                if !old.key.isEmpty { byKey[old.key] = nil }
                touched.insert(old.key)
                worked.remove(change.id)
                stale.remove(change.id)
                depths[change.id] = nil
                for use in old.uses {
                    users[use]?.remove(change.id)
                    if users[use]?.isEmpty == true { users[use] = nil }
                }
            }
            if let item { come.append((change.id, item)) } else { new.append((change.id, nil)) }
        }
        for (id, item) in come {
            items[id] = item
            if !item.key.isEmpty { byKey[item.key] = id }
            touched.insert(item.key)
            if item.text != nil {
                worked.insert(id)
                stale.insert(id)
                for use in item.uses { users[use, default: []].insert(id) }
            }
            new.append((id, state(item.name.place)))
        }
        // All that have one of these in their text, also over others.
        var open = Array(touched)
        while let key = open.popLast() {
            for user in users[key] ?? [] where stale.insert(user).inserted {
                new.append((user, .loading))
                if let item = items[user], touched.insert(item.key).inserted { open.append(item.key) }
            }
        }
        settle(new)
    }

    /// Without what has to be worked out.
    private func state(_ place: OwnNamePlace) -> OwnNameState {
        guard let ground else { return .noProgram }
        switch place {
        case .fixed(let library, let build, let offset): return ground.state(library, build, offset)
        case .workedOut: return .loading
        case .thisRun(let address, let run): return run == ground.run ? .here(address) : .otherRun
        }
    }

    /// Many at once are put in order together: one by one each would move all others.
    private mutating func settle(_ new: [(OwnNameID, OwnNameState?)]) {
        let isBulk = new.count > 64
        for (id, state) in new {
            if !isBulk, let address = states[id]?.writable {
                let spot = OwnNameSpot(address: address, id: id), at = spots.partition(before: spot)
                if at < spots.count, spots[at] == spot { spots.remove(at: at) }
            }
            states[id] = state
            if !isBulk, let address = state?.writable {
                let spot = OwnNameSpot(address: address, id: id)
                spots.insert(spot, at: spots.partition(before: spot))
            }
        }
        if isBulk { orderSpots() }
    }

    private mutating func orderSpots() {
        spots = states.compactMap { id, state in state.writable.map { OwnNameSpot(address: $0, id: id) } }.sorted()
    }

    // MARK: The program

    /// The libraries now loaded, or another program or run; nil when none is looked at. Call `workOut` after it.
    ///
    /// When another run begins, the names of "this run only" go, as one act: undone, they come back greyed, to read their notes and to give
    /// them a new place. All others stay, so a list can wait for its program. Another list of libraries of the same run is no act.
    public mutating func setGround(_ new: OwnNameGround?) {
        ground = new
        if let new, new.run != lastRun {
            lastRun = new.run
            let gone = ids.compactMap { id -> Change? in
                guard let name = items[id]?.name, case .thisRun(_, let run) = name.place, run != new.run else { return nil }
                return Change(id: id, before: name, after: nil)
            }
            keep(.lastRun, gone)
        }
        stale = new == nil ? [] : worked
        settle(items.map { ($0.key, state($0.value.name.place)) })
        orderSpots()
    }

    /// Works out what is still open, and with `again` all address texts, since bytes or names have changed. What still waits for something
    /// stays open: call it when more has come. Never waits itself, and never goes round in a circle.
    public mutating func workOut(with others: any AddressNames, again: Bool = false) {
        guard let ground else { return }
        if again {
            stale = worked
            settle(worked.map { ($0, .loading) })
        }
        guard !stale.isEmpty else { return }
        let todo = stale
        func below(_ id: OwnNameID) -> [OwnNameID] { (items[id]?.uses ?? []).compactMap { byKey[$0] } }
        func above(_ id: OwnNameID) -> Set<OwnNameID> { items[id].flatMap { users[$0.key] } ?? [] }
        // First those that need none of the others.
        var open: [OwnNameID: Int] = [:], order: [OwnNameID] = [], at = 0
        for id in todo {
            open[id] = below(id).count { todo.contains($0) }
            if open[id] == 0 { order.append(id) }
        }
        while at < order.count {
            for user in above(order[at]) {
                guard let count = open[user] else { continue }
                open[user] = count - 1
                if count == 1 { order.append(user) }
            }
            at += 1
        }
        // The rest is in circles, or needs one that is. The latter are nobody's need, one after the other.
        var circles = todo.subtracting(order), needing = circles.filter { above($0).isDisjoint(with: circles) }, last: [OwnNameID] = []
        while let id = needing.popFirst() {
            circles.remove(id)
            last.append(id)
            for need in below(id) where circles.contains(need) && above(need).isDisjoint(with: circles) { needing.insert(need) }
        }
        for id in circles { states[id] = .nowhere(.circle) }
        stale = []
        for id in order + last.reversed() {
            guard let item = items[id], let text = item.text, case .workedOut(_, let builds, let run) = item.name.place else { continue }
            let depth = 1 + (below(id).map { depths[$0] ?? 0 }.max() ?? 0)
            depths[id] = depth
            guard depth <= Self.depthLimit else {
                states[id] = .nowhere(.tooDeep(limit: Self.depthLimit))
                continue
            }
            let work = work(text, item.uses, others, ground), state = work.state(builds, run, isOfNumbers: item.isOfNumbers, ground)
            states[id] = state
            if state == .loading { stale.insert(id) }
        }
        let here = todo.compactMap { id in states[id]?.writable.map { OwnNameSpot(address: $0, id: id) } }
        if here.count > 64 { orderSpots() } else { for spot in here { spots.insert(spot, at: spots.partition(before: spot)) } }
    }

    private struct Work: PointerMapPrivate {
        let outcome: AddressOutcome
        let ask: OwnNamesAsk

        func state(_ builds: Set<UUID>, _ run: OwnNameRun?, isOfNumbers: Bool, _ ground: OwnNameGround) -> OwnNameState {
            if let needs = ask.needs { return .nowhere(.needs(needs)) }
            switch outcome {
            case .value(let address):
                if isOfNumbers { return run == ground.run ? .here(address) : .otherRun }
                return !ask.isUnsure && ask.builds.isSubset(of: builds) ? .here(address) : .otherVersion(probably: address)
            case .loading: return .loading
            default: return .nowhere(.address(outcome))
            }
        }
    }

    private func work(_ text: AddressText, _ uses: Set<String>, _ others: any AddressNames, _ ground: OwnNameGround) -> Work {
        var own: [String: (name: String, state: OwnNameState)] = [:]
        for use in uses {
            if let id = byKey[use], let item = items[id], let state = states[id] { own[use] = (item.name.name, state) }
        }
        let ask = OwnNamesAsk(own, others, ground)
        return Work(outcome: text.workedOut(with: ask).outcome, ask: ask)
    }
}

public extension OwnNames {
    /// #3454: the names of a file that was opened, with nothing to undo. `first`: no name gets a number at or below it, so that no
    /// number means one name in this list and another in the list before.
    init(_ part: OwnNamesPart, limits: OwnNamesLimits = OwnNamesLimits(), first: UInt64 = 0) throws(OwnNameRefusal) {
        self.init(limits: limits)
        try begin(part, first)
    }
}
