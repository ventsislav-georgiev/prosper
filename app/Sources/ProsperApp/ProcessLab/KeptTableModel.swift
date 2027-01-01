import AppKit
import ProcessMemoryCore
import ProsperClipboard

// #3377: the person's own list of values of one program, as a table. This file reads and orders; it writes to no program.

/// Where the values come from: the program that is looked at, or a made-up one.
protocol KeptTableSource: Sendable {
    /// One answer per piece: the bytes from its start on, or nil where nothing can be read. Never called on the main thread, and
    /// never again before it has answered.
    func read(_ pieces: [KeptReads.Piece]) async -> KeptTableAnswer
}

enum KeptTableAnswer: Equatable, Sendable {
    case values([[UInt8]?])
    /// The program has ended.
    case gone
}

/// The clipboard, or a made-up one.
struct KeptTableClipboard {
    var read: () -> String?
    var write: (String) -> Void

    @MainActor static let general = KeptTableClipboard(
        read: { Pasteboard.general.string(forType: .string) },
        // Values of another program's memory: clipboard histories pass over them.
        write: { PlainListController.put([$0], isSecret: true) })
}

struct KeptTableSort: Equatable {
    var column: KeptColumn
    var isDescending = false
}

@MainActor
final class KeptTableModel {
    private(set) var list: KeptList
    /// What the table shows below each row (nil: at the top), after filter and sort. The order kept is the list's.
    private(set) var children: [KeptID?: [KeptID]] = [:]
    /// Rows that do not fit the filter and stand there for one below them.
    private(set) var dimmed: Set<KeptID> = []
    private(set) var sort: KeptTableSort?
    private(set) var filter = ""
    private(set) var isGone = false
    /// Why the last act did not happen.
    private(set) var problem: String?
    let locale: Locale

    /// The rows or their order differ.
    var onRows: (() -> Void)?
    /// Only values, marks or words differ.
    var onValues: (() -> Void)?
    /// #3468: after each of these two, for the small panel.
    var onPanel: ((_ isRows: Bool) -> Void)?
    /// #3488: the open sheet for an address, which shows where its pointers lead now.
    var onSheet: (() -> Void)?
    /// #3508: the rows below this one are open or closed from now on, without the person.
    var onOpen: ((KeptID) -> Void)?
    /// #3527: the row that a name or a value is being typed in.
    var onTyping: () -> KeptID? = { nil }
    /// The rows on screen now.
    var onScreen: () -> [KeptID] = { [] }
    var undoManager: () -> UndoManager? = { nil }
    /// #3444: after each act of the list, and each step back or forth (`back`).
    var onStep: ((KeptAct, _ back: Bool?) -> Void)?
    /// #3444: a file was let go on the table.
    var onFile: ((URL) -> Void)?
    /// #3445: shows the bytes at an address; nil: nobody can.
    var onShowBytes: ((UInt64) -> Void)?
    /// #3481: shows the code at an address; nil: nobody can.
    var onShowCode: ((UInt64) -> Void)?
    /// #3497: searches for the ways to an address; nil: nobody can.
    var onWays: ((UInt64) -> Void)?
    /// #3214 fills it: writes the value of the choice to these rows. Nil: the choices can be read and not chosen.
    var onChoose: ((Set<KeptID>, KeptChoice) -> Void)? { didSet { tellValues() } }
    var clipboard = KeptTableClipboard.general
    /// #3453: opens the window of structures at these addresses, or adds them there. Nil: nobody does.
    var onStructure: ((_ addresses: [UInt64], _ adds: Bool) -> Void)?
    /// #3434: writes and holds. Nil: nothing here does.
    weak var hand: ProcessLabHand?
    /// #3450: the hotkeys of the rows, and the sheet for those of one. Nil: nothing here has any.
    weak var hotkeys: ProcessLabHotkeys?
    /// #3443: the own name of an address, and the sheet that gives it one. Nil: nothing here has names.
    var ownName: ((UInt64) -> String?)?, nameSheet: ((UInt64, _ wish: String) -> NSWindow?)?
    /// #3573: the types of the settings, and the sheet for them. Nil: nothing here has any.
    var types: ProcessLabOwnTypes?
    /// #3589: after each change of them.
    var onTypes: () -> Void = {}
    /// #3485: who uses an address of a loaded file. Nil: nothing here can tell.
    weak var uses: ProcessLabUses?
    /// Selects the row. False: it is not among those shown.
    var showRow: ((KeptID) -> Bool)?
    private(set) lazy var steps = KeptUndoSteps(locale: locale, has: { [weak self] in ($0 ? self?.list.undoAct : self?.list.redoAct) != nil },
                                                go: { [weak self] in if let self { step(back: $0, $1) } else { $1(false) } })

    init(_ list: KeptList = KeptList(), locale: Locale = .current,
         wait: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(500)) }) {
        (self.list, self.locale, self.wait) = (list, locale, wait)
        steps.manager = { [weak self] in self?.undoManager() }
        rebuild()
    }

    // MARK: the program

    private var source: (any KeptTableSource)?
    /// Counts the programs: an answer about another one is passed over.
    private var target = 0

    /// Another program, or none. The rows and the undo stay.
    func setTarget(_ source: (any KeptTableSource)?, libraries: PlaceLibraries? = nil) {
        leave()
        self.source = source
        list.programEnded()
        steps.forgetValues()
        if let libraries { list.setLibraries(libraries) }
        (changedAt, isGone) = ([:], false)
        rebuild()
        startReading()
    }

    /// Lets go of the program before, also of an answer that it still owes: a program that hangs holds up no other.
    private func leave() {
        target += 1
        loop?.cancel()
        (loop, isAsking) = (nil, false)
    }

    /// Of the program that is looked at now.
    func setLibraries(_ libraries: PlaceLibraries) {
        guard !isGone else { return }
        list.setLibraries(libraries)
        rebuild()
    }

    func programEnded() {
        guard !isGone else { return }
        leave()
        (source, isGone, changedAt) = (nil, true, [:])
        list.programEnded()
        steps.forgetValues()
        rebuild()
    }

    // MARK: reading, only while the table is on screen

    private let wait: @Sendable () async throws -> Void
    /// #3468: the rows that can be seen in the small panel; none while it is hidden.
    private var isTableOn = false, inPanel: [KeptID] = [], isAsking = false
    private var isOnScreen: Bool { isTableOn || !inPanel.isEmpty }
    /// #3488: held pointer rows are followed also while nobody sees them: the tool holds an address, and they may lead to another one.
    /// #3547: and with each turn it is asked what is loaded where something is held.
    private var isNeeded: Bool { isOnScreen || hand?.needsClock == true }
    /// Counts what the hand followed: an answer that was asked for before it is older.
    private var followings = 0
    private var loop: Task<Void, Never>?
    private var round = 0
    private var changedAt: [KeptID: Int] = [:]
    /// Whether a reading is under way or waited for.
    var isReading: Bool { loop != nil }

    func setOnScreen(_ isOn: Bool) {
        guard isOn != isTableOn else { return }
        isTableOn = isOn
        follow()
    }
    /// #3468
    func setPanel(_ rows: [KeptID]) {
        guard rows != inPanel else { return }
        inPanel = rows
        follow()
    }

    private func follow() {
        if isNeeded { return startReading() }
        // One that is asked for stays: its loop ends with the answer, or goes on when the table is back by then.
        guard !isAsking else { return }
        loop?.cancel()
        loop = nil
    }

    private func startReading() {
        guard isNeeded, source != nil, loop == nil else { return }
        let wait = wait
        loop = Task { [weak self] in
            while true {
                guard let turn = self?.nextTurn() else { return }
                var round = KeptFollowRound()
                while let ways = self?.nextWays(turn, &round) {
                    let end = await ways.run()
                    guard self?.take(end, for: ways, &round) == true else { return }
                }
                guard let ask = self?.nextAsk(turn) else { return }
                let answer = await ask.run()
                guard self?.take(answer, for: ask) == true else { return }
                try? await wait()
                // Whoever cancels has let go of this loop already.
                if Task.isCancelled { return }
            }
        }
    }

    /// #3488: one time around: which rows, and what the pointer rows among them showed before they were followed anew.
    private struct Turn {
        let source: any KeptTableSource, target: Int, rows: [KeptID], led: [KeptID], before: [KeptID: (kind: KeptKind, bytes: [UInt8])]
    }

    /// The pointers of many rows, one page after the other. `run` gives nil when the program has ended.
    private struct Ways: Sendable {
        let source: any KeptTableSource, paths: KeptPaths, target: Int, followings: Int

        func run() async -> KeptFollowing? {
            var following = KeptFollowing(paths)
            while !following.pieces.isEmpty {
                let source = source, pieces = following.pieces
                guard case .values(let values) = await Task.detached(priority: .userInitiated, operation: { await source.read(pieces) }).value else { return nil }
                following.take(values)
            }
            return following
        }
    }

    private struct Ask: Sendable {
        let source: any KeptTableSource, reads: KeptReads, target: Int, before: [KeptID: (kind: KeptKind, bytes: [UInt8])]

        func run() async -> KeptTableAnswer {
            guard !reads.pieces.isEmpty else { return .values([]) }
            let source = source, pieces = reads.pieces
            return await Task.detached(priority: .userInitiated) { await source.read(pieces) }.value
        }
    }

    private func nextTurn() -> Turn? {
        guard isNeeded, let source else {
            loop = nil
            return nil
        }
        isAsking = true
        let rows = rowsToRead, known = Set(rows)
        var before: [KeptID: (kind: KeptKind, bytes: [UInt8])] = [:]
        for id in rows where list.way(of: id) != nil { if case .bytes(let bytes)? = list.state(of: id), let kind = list[id]?.data?.kind { before[id] = (kind, bytes) } }
        return Turn(source: source, target: target, rows: rows, led: hand?.led.filter { !known.contains($0) } ?? [], before: before)
    }

    /// nil: every row of this turn was followed.
    private func nextWays(_ turn: Turn, _ round: inout KeptFollowRound) -> Ways? {
        guard turn.target == target else { return nil }
        return round.next(in: list, for: turn.rows + turn.led).map { Ways(source: turn.source, paths: $0, target: target, followings: followings) }
    }

    private func nextAsk(_ turn: Turn) -> Ask? {
        guard turn.target == target else { return nil }
        hand?.followed(isAll: true)
        hand?.lookAtGround()
        return Ask(source: turn.source, reads: list.reads(for: turn.rows), target: target, before: turn.before)
    }

    /// false: the loop is over. An answer about another program, or after the end, has let go of the loop already.
    private func take(_ end: KeptFollowing?, for ways: Ways, _ round: inout KeptFollowRound) -> Bool {
        guard ways.target == target else { return false }
        guard isNeeded else {
            (loop, isAsking) = (nil, false)
            return false
        }
        guard let end else {
            programEnded()
            return false
        }
        // The hand followed meanwhile, and wrote or held by that: what was read before is not put over it.
        guard ways.followings == followings else {
            round.again(ways.paths)
            return true
        }
        list.take(end)
        hand?.followed(isAll: false)
        return true
    }

    /// #3488: the hand has followed rows of this list.
    func followedElsewhere() { followings += 1 }
    /// #3488: rows are held or let go.
    func heldChanged() { follow() }

    /// Each once.
    private var rowsToRead: [KeptID] {
        let table = isTableOn ? onScreen() : [], known = Set(table)
        return table + inPanel.filter { !known.contains($0) }
    }

    /// false: the loop is over.
    private func take(_ answer: KeptTableAnswer, for ask: Ask) -> Bool {
        guard ask.target == target else { return false }
        isAsking = false
        guard isNeeded else {
            loop = nil
            return false
        }
        switch answer {
        case .gone:
            programEnded()
            return false
        case .values(let values):
            let before = list
            list.take(values, for: ask.reads)
            round += 1
            for id in ask.reads.ids {
                guard case .bytes(let new)? = list.state(of: id), let kind = list[id]?.data?.kind else { continue }
                // #3488: a row that moved has forgotten its value: it is compared with the one it showed at its old address.
                let shown: [UInt8]? = if case .bytes(let old)? = before.state(of: id) { old } else { ask.before[id].flatMap { $0.kind == kind ? $0.bytes : nil } }
                if let old = shown, kind.own(old) != kind.own(new) { changedAt[id] = round }      // #3457: not the neighbors of bits
            }
            changedAt = changedAt.filter { round - $0.value < 2 }
            tellValues()
        }
        return true
    }

    /// Its value is another one than at the reading before, or was one reading ago.
    func isChanged(_ id: KeptID) -> Bool { changedAt[id] != nil }

    // MARK: what is shown

    func setFilter(_ text: String) {
        guard text != filter else { return }
        filter = text
        rebuild()
    }

    /// Up, down, and back to the order kept.
    func click(_ column: KeptColumn) {
        switch sort {
        case let now? where now.column == column: sort = now.isDescending ? nil : KeptTableSort(column: column, isDescending: true)
        default: sort = KeptTableSort(column: column)
        }
        rebuild()
    }

    var isFiltering: Bool { !words.isEmpty }
    private var words: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// By value: what is known now. The rows do not jump at each reading; the next click or change orders them anew.
    private func rebuild() {
        reached = [:]
        let words = words
        var shown: [KeptID?: [KeptID]] = [:], dimmed: Set<KeptID> = []
        /// Whether something of it is shown.
        func add(below parent: KeptID?) -> Bool {
            var rows: [KeptID] = []
            for id in list.children(of: parent) {
                let hasBelow = add(below: id), fits = words.isEmpty || fits(id, words)
                guard fits || hasBelow else { continue }
                if !fits { dimmed.insert(id) }
                rows.append(id)
            }
            guard !rows.isEmpty else { return false }
            shown[parent] = sort.map { list.ordered(rows, by: $0.column, descending: $0.isDescending, locale: locale) } ?? rows
            return true
        }
        _ = add(below: nil)
        (children, self.dimmed) = (shown, dimmed)
        hand?.listChanged()
        hiding = list.rows(with: .hides)
        _ = hide()
        hotkeys?.refresh()
        onRows?()
        onPanel?(true)
    }
    /// #3527: by row and option, and how often one was counted.
    private var reached: [KeptID: [UInt8: Int]] = [:]
    private(set) var counted = 0
    /// #3508: the rows that hide those below them while they are not held, and whether each was held when that was last looked at.
    private var hiding: [KeptID] = [], wasHeld: [KeptID: Bool] = [:]
    /// Closes and opens where that differs now, and only then: what a person opens or closes meanwhile stays. Nothing is removed or let
    /// go by it, and each row further down keeps what it was.
    /// #3527: none closes over a row that is being typed in. It closes when the typing has ended.
    private func hide() -> [KeptID] {
        guard let hand, !hiding.isEmpty || !wasHeld.isEmpty else { return [] }
        var above: Set<KeptID> = [], next = onTyping().flatMap(list.parent(of:))
        while let id = next, above.insert(id).inserted { next = list.parent(of: id) }
        var other: [KeptID] = [], now: [KeptID: Bool] = [:]
        for id in hiding {
            guard let isHeld = hand.isHeld(id), isHeld || !above.contains(id) else {
                now[id] = wasHeld[id]
                continue
            }
            now[id] = isHeld
            if wasHeld[id] != isHeld { other.append(id) }
        }
        // The option was taken away: what it has hidden comes back.
        let free = wasHeld.filter { !$0.value && list[$0.key] != nil && !hiding.contains($0.key) }.map(\.key)
        wasHeld = now
        for id in other { list.setOpen(id, now[id] == true) }
        for id in free { list.setOpen(id, true) }
        return other + free
    }

    /// #3527: nothing is being typed in a row any more.
    func typingEnded() { tellValues() }

    private func tellValues() {
        for id in hide() { onOpen?(id) }
        onValues?()
        onSheet?()
        onPanel?(false)
    }

    /// In name, address and type; the values change too often to come and go by them.
    private func fits(_ id: KeptID, _ words: String) -> Bool {
        guard let row = list[id] else { return false }
        let texts = [KeptWords.name(row)] + (row.data.map { [PlaceText.whole($0), KeptWords.kind($0.kind, locale: locale)] } ?? [])
        return texts.contains { $0.range(of: words, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil }
    }

    func setOpen(_ id: KeptID, _ isOpen: Bool) { list.setOpen(id, isOpen) }

    func edit<T>(_ body: (inout KeptList) -> T) -> T { body(&list) }

    // MARK: acts, each one step of the window's undo

    @discardableResult
    private func act<T>(_ body: (inout KeptList) throws(KeptRefusal) -> T) -> T? {
        let before = list.acts, result: T
        guard !steps.isWaiting else {
            say("Wait until the values are put back.")
            return nil
        }
        problem = nil
        do throws(KeptRefusal) {
            result = try body(&list)
        } catch {
            say(KeptWords.refusal(error, locale: locale))
            return nil
        }
        if list.acts != before, let act = list.undoAct { steps.register(act) }
        rebuild()
        if let onStep, list.acts != before, let act = list.undoAct { onStep(act, nil) }
        return result
    }

    func say(_ text: String?) {
        problem = text
        tellValues()
    }

    private func step(back: Bool, _ done: @escaping @MainActor (Bool) -> Void) {
        guard let act = back ? list.undoAct : list.redoAct else { return done(false) }
        problem = nil
        if act.kind == .value {
            guard let hand else { return done(false) }
            return hand.goBack(self, back, done)
        }
        let go = { [self] in
            guard case .done = back ? list.undo() : list.redo() else { return false }
            rebuild()
            return true
        }
        // #3508: a held row that moves back is held there, as on its way forth.
        guard act.kind == .shift ? hand?.rowsMove(go) ?? go() : go() else { return done(false) }
        onStep?(act, back)
        done(true)
    }

    func rename(_ ids: Set<KeptID>, to name: String) { act { list throws(KeptRefusal) in try list.rename(ids, to: name) } }
    func setColor(_ ids: Set<KeptID>, _ color: KeptColor?) { act { list throws(KeptRefusal) in try list.setColor(ids, color) } }
    func setKind(_ ids: Set<KeptID>, _ kind: KeptKind) { act { list throws(KeptRefusal) in try list.setKind(ids, kind) } }
    func setKind(_ ids: Set<KeptID>, _ kind: ValueType) { setKind(ids, .number(kind)) }
    /// #3568: a type of one's own was changed.
    func follow(_ type: OwnType) { act { list throws(KeptRefusal) in try list.follow(type) } }
    /// #3573: several of them.
    func follow(_ types: [OwnType]) { act { list throws(KeptRefusal) in try list.follow(types) } }
    func setShow(_ ids: Set<KeptID>, _ show: KeptShow) { act { list throws(KeptRefusal) in try list.setShow(ids, show) } }
    /// #3488: nil for `path`: a plain row. false: the list says why.
    func setPlace(_ ids: Set<KeptID>, _ place: KeptPlace, path: KeptPath?) -> Bool { act { list throws(KeptRefusal) in try list.setPlace(ids, place, path: path) } != nil }
    /// #3468: those with a value, and for a group all below it.
    func panelRows(_ ids: Set<KeptID>) -> Set<KeptID> {
        var rows = ids.filter { list[$0]?.data != nil }, open = ids.subtracting(rows).flatMap { list.children(of: $0) }
        while let id = open.popLast() {
            if list[id]?.data != nil { rows.insert(id) }
            open += list.children(of: id)
        }
        return rows
    }
    func setInPanel(_ ids: Set<KeptID>, _ isIn: Bool) { act { list throws(KeptRefusal) in try list.setInPanel(ids, isIn) } }
    /// #3508
    func setBelow(_ ids: Set<KeptID>, _ option: KeptBelow, _ isOn: Bool) { act { list throws(KeptRefusal) in try list.setBelow(ids, option, isOn) } }
    /// #3508: all of its rows as one act. false: the list says why.
    func move(_ shift: KeptShift) -> Bool {
        let go = { [self] in act { list throws(KeptRefusal) in try list.apply(shift) } != nil }
        return hand?.rowsMove(go) ?? go()
    }
    func delete(_ ids: Set<KeptID>) { act { list throws(KeptRefusal) in try list.delete(ids) } }
    func move(_ ids: Set<KeptID>, to spot: KeptSpot) { act { list throws(KeptRefusal) in try list.move(ids, to: spot) } }
    @discardableResult
    func add(_ lines: [KeptLine]) -> [KeptID] { act { list throws(KeptRefusal) in try list.add(lines) } ?? [] }
    @discardableResult
    func add(_ rows: [KeptContent], at spot: KeptSpot = .end) -> [KeptID] { act { list throws(KeptRefusal) in try list.add(rows, at: spot) } ?? [] }

    /// Around the rows, or an empty one at the end when there are none.
    @discardableResult
    func newGroup(_ ids: Set<KeptID>) -> KeptID? {
        act { list throws(KeptRefusal) in
            ids.isEmpty ? try list.add([KeptContent(data: nil)]).first : try list.group(ids, name: "")
        } ?? nil
    }

    // MARK: files (#3444). false: the list says why

    func open(_ file: KeptFile) -> Bool { act { list throws(KeptRefusal) in try list.open(file) } != nil }
    func merge(_ plan: KeptMerge, _ choice: KeptMerge.Choice) -> Bool { act { list throws(KeptRefusal) in try list.merge(plan, choice) } != nil }
    func setNotes(_ notes: String) -> Bool { act { list throws(KeptRefusal) in try list.setNotes(notes) } != nil }
    /// All rows. The notes and the file stay.
    func clear() { if list.count > 0 { delete(Set(list.children(of: nil))) } }

    // MARK: choices

    /// The text is checked against the type of each row. Gives what is wrong with it.
    func setChoices(_ ids: Set<KeptID>, _ text: String) -> String? {
        var choices: [KeptChoice] = []
        for data in ids.compactMap({ list[$0]?.data }) {
            do throws(KeptChoiceFault) { choices = try data.readChoices(text) } catch { return KeptWords.choices(error, locale: locale) }
        }
        act { list throws(KeptRefusal) in try list.setChoices(ids, choices) }
        return nil
    }

    /// The names that all chosen rows with a value have in common; none when they differ.
    func choices(of ids: Set<KeptID>) -> [KeptChoice] {
        let all = Set(ids.compactMap { list[$0]?.data?.choices })
        return all.count == 1 ? all.first ?? [] : []
    }

    /// Why nothing can be chosen now.
    var choiceObstacle: String? { isGone ? KeptTableWords.gone : onChoose == nil ? "Values cannot be changed here." : nil }

    func choose(_ choice: KeptChoice, for ids: Set<KeptID>) {
        guard choiceObstacle == nil else { return }
        onChoose?(ids, choice)
    }

    /// #3590: one look at so many bytes of a row, for a small window.
    func look(at id: KeptID?, _ count: Int) async -> KeptTextWindow.Seen {
        guard !isGone, let source else { return .gone }
        guard let id, let piece = list.piece(of: id, size: count) else { return .unreadable }
        let target = target
        let answer = await Task.detached(priority: .userInitiated) { await source.read([piece]) }.value
        guard self.target == target, case .values(let values) = answer else { return .gone }
        return values.first.flatMap { $0 }.map(KeptTextWindow.Seen.bytes) ?? .unreadable
    }

    // MARK: copy and paste

    func copy(_ ids: Set<KeptID>) {
        let lines = list.lines(of: ids)
        guard !lines.isEmpty else { return }
        clipboard.write(KeptText.write(lines))
    }

    /// Below the last chosen row, or at the end. All rows of the text or none.
    @discardableResult
    func paste(after ids: Set<KeptID>) -> [KeptID] {
        let lines: [KeptLine]
        do throws(KeptTextFault) {
            lines = try KeptText.read(clipboard.read() ?? "", limits: list.limits)
        } catch {
            say(KeptWords.paste(error, locale: locale))
            return []
        }
        let spot = list.tops(of: ids).last.map { KeptSpot.after($0) } ?? .end
        return act { list throws(KeptRefusal) in try list.add(lines, at: spot) } ?? []
    }

    // MARK: drag

    /// Where rows go that are let go below `parent` before its shown child number `index`; nil for `index`: on the row itself.
    /// Nil: they cannot go there. While the table is sorted or filtered a place between two rows is none of the order kept.
    func spot(for ids: Set<KeptID>, below parent: KeptID?, at index: Int?) -> KeptSpot? {
        let spot: KeptSpot
        if let index {
            guard sort == nil, !isFiltering else { return nil }
            let rows = children[parent] ?? []
            spot = rows.indices.contains(index) ? .before(rows[index]) : parent.map { .into($0) } ?? .end
        } else {
            spot = parent.map { .into($0) } ?? .end
        }
        return list.canMove(ids, to: spot) ? spot : nil
    }
}

// #3434: for the hand that writes.
extension KeptTableModel: ProcessLabWritten {
    func show() { tellValues() }
    /// The list has them already.
    func wrote(_ values: [UInt64: [UInt8]]) {}
    var from: ProcessLabChangeFrom { .list }

    func change(_ ids: Set<KeptID>, to text: String, from: ProcessLabChangeFrom = .list) {
        if let why = choiceObstacle { return say(why) }
        hand?.change(ids, to: text, from: from)
    }
    func hold(_ ids: Set<KeptID>, _ way: KeptHoldWay?) {
        if let why = choiceObstacle { return say(why) }
        hand?.hold(ids, way)
    }
    func switchHold(_ ids: Set<KeptID>, from: ProcessLabChangeFrom = .list) {
        if let why = choiceObstacle { return say(why) }
        hand?.switchHold(ids, from: from)
    }
    /// All of its value, to be typed over. Nil: a group.
    func typedValue(_ id: KeptID) -> String? { list[id]?.data == nil ? nil : list.text(of: id, locale: locale) ?? "" }

    /// #3508: the rows that a value typed for these goes to.
    func takers(_ ids: Set<KeptID>) -> Set<KeptID> { ids.filter { list[$0]?.data != nil }.union(list.rowsBelow(ids, passing: .changes)) }

    /// #3527: how many rows below this one the option leads to, also closed ones and those that do not fit the filter. Rows are drawn often and
    /// these numbers change only with the rows: each is counted when it is first asked for, and again after an act (`rebuild`).
    func reach(_ id: KeptID, _ option: KeptBelow) -> Int {
        guard list[id]?.below.contains(option) == true else { return 0 }
        if let known = reached[id]?[option.rawValue] { return known }
        let count = list.rowsBelow(id, passing: option).count
        reached[id, default: [:]][option.rawValue] = count
        counted += 1
        return count
    }

    /// What the box of a row shows. Nil: it has none, as a group that hands no hold on.
    func holdContent(_ id: KeptID) -> KeptHoldContent? {
        guard list[id]?.data != nil else { return groupContent(id) }
        let hold = hand?.holds[id], isOnItsWay = hold?.isOnItsWay == true || hand?.pressed.contains(id) == true
        let lost = hand?.lost[id].map { "Not held any more. " + KeptWords.lost($0) }
        // #3527: what one press does, with the rows below that it reaches.
        let count = reach(id, hold == nil ? .holds : .letsGo), rows = count == 0 ? nil : KeptTableWords.rowsBelow(count, locale: locale)
        let act = (hold == nil ? "Holds this value" : "Lets go of this value") + (rows.map { " and " + $0 } ?? "") + " (Space)"
        // #3597: whose it is, and that a press ends it.
        let script = hold?.run.map { "Held by the script \u{201C}\($0.script)\u{201D}" }
        let words = (script ?? lost ?? hold.map { $0.way.title }).map { rows == nil && script == nil ? $0 : $0 + "\n" + act } ?? act
        return KeptHoldContent(way: hold?.way, isOnItsWay: isOnItsWay, isLost: lost != nil, isOn: choiceObstacle == nil,
                               hint: choiceObstacle ?? (isOnItsWay ? KeptTableWords.onItsWay : words), rows: rows)
    }
    private func groupContent(_ id: KeptID) -> KeptHoldContent? {
        guard let below = hand?.below(id) else { return nil }
        let isOnItsWay = hand?.isHeld(id) == nil, isAll = below.held > 0 && below.held == below.all
        let hint = choiceObstacle ?? (isOnItsWay ? KeptTableWords.onItsWay : KeptTableWords.held(below.held, of: below.all, rest: below.rest, locale: locale))
        return KeptHoldContent(way: isAll ? .still : nil, isOnItsWay: isOnItsWay, isLost: false, isOn: choiceObstacle == nil && below.all > 0, hint: hint, isGroup: true, isPart: below.held > 0 && !isAll)
    }
}

/// #3434
struct KeptHoldContent: Equatable {
    /// Nil: not held.
    var way: KeptHoldWay?
    var isOnItsWay: Bool, isLost: Bool, isOn: Bool
    var hint: String
    /// #3527: the rows below that a press reaches too, in words.
    var rows: String?
    /// #3508: the box of a group stands for the rows below it. `isPart`: some of them are held.
    var isGroup = false, isPart = false
}

// MARK: - What a cell shows

struct KeptCellContent: Equatable {
    var text: String
    var hint: String
    var isDim = false, isChanged = false, hasChoices = false
}

enum KeptTableWords {
    static let gone = "The program has ended."
    static let unread = "??"
    static let noNumber = "no number", oneLook = "A type of your own shows its value in one way only"
    static let unknown = "\u{2026}"
    /// #3434: behind the old value until the tool has answered.
    static let going = " \u{2192} \u{2026}", onItsWay = "Waiting for the answer of the program"

    /// #3495: in front of bits that came from the list of another program, and how that ends.
    static let check = "Check: ", saveBits = "Choose \(KeptBitsWindow.item) and Save when they are right."

    /// #3508
    static let below = "Rows Below", nothingBelow = "No rows are below this one"
    static func title(_ option: KeptBelow) -> String {
        switch option {
        case .holds: "Hold With This One"
        case .letsGo: "Let Go With This One"
        case .changes: "New Value Goes to Them Too"
        default: "Hidden While This One Is Not Held"
        }
    }
    static func left(_ count: Int, of all: Int, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        return "\(number(count)) of \(number(all)) rows below cannot be held now and \(count == 1 ? "was" : "were") left as \(count == 1 ? "it was" : "they were")."
    }
    /// #3631: of a value that was raised or lowered with the rows below it.
    static func notAdded(_ count: Int, of all: Int, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        return KeptValueWindow.noAdding + " \(number(count)) of \(number(all)) rows below \(count == 1 ? "is a text or bytes and was left as it was" : "are texts or bytes and were left as they were")."
    }
    /// `rest`: #3527: those that cannot be held. They do not count for "all".
    static func held(_ count: Int, of all: Int, rest: Int = 0, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        return all == 0 ? "No row below can be held now" : "\(number(count)) of \(number(all)) rows below are held" + (rest == 0 ? "" : ", \(number(rest)) cannot be held now")
    }
    /// #3527
    static func rowsBelow(_ count: Int, locale: Locale) -> String { count == 1 ? "1 row below" : "\(count.formatted(.number.locale(locale))) rows below" }
    /// Behind the words of a menu for an act that goes to rows below too.
    static func also(_ count: Int, locale: Locale) -> String {
        count == 0 ? "" : count == 1 ? " (and 1 Row Below)" : " (and \(count.formatted(.number.locale(locale))) Rows Below)"
    }
    /// Why pressing the box of a group did nothing.
    static func nothingHeld(_ rows: [KeptBelow], _ option: KeptBelow) -> String {
        guard rows.contains(where: { !$0.isDisjoint(with: [.holds, .letsGo]) }) else { return KeptWords.miss(.group) }
        return rows.contains { $0.contains(option) } ? nothingBelow + "." : "\u{201C}\(title(option))\u{201D} is off under \(below) of this group."
    }

    static func title(_ column: KeptColumn) -> String {
        switch column {
        case .name: "Name"
        case .address: "Address"
        case .kind: "Type"
        case .value: "Value"
        }
    }

    /// One line, and no longer than anybody can read in a cell or a tooltip.
    static func clean(_ text: String) -> String {
        let shown = ProcessText.shown(String(text.prefix(1_000)))
        return text.count > 1_000 ? shown + "\u{2026}" : shown
    }
}

extension KeptTableModel {
    func content(_ id: KeptID, _ column: KeptColumn) -> KeptCellContent {
        guard let row = list[id] else { return KeptCellContent(text: "", hint: "") }
        let clean = KeptTableWords.clean, isDim = isGone || dimmed.contains(id)
        guard let data = row.data else {
            let name = column == .name ? clean(KeptWords.name(row)) : ""
            return KeptCellContent(text: name, hint: name, isDim: isDim)
        }
        switch column {
        case .name:
            let name = clean(KeptWords.name(row))
            return KeptCellContent(text: name, hint: name, isDim: isDim || row.name.isEmpty)
        case .address:
            // #3488: the way of a pointer row, a line for each of its pointers.
            var hint = ([clean(PlaceText.whole(data))] + (isGone ? [] : PlaceText.trail(of: id, in: list))).joined(separator: "\n")
            switch list.address(of: id) {
            case .at(let address)?: if data.path != nil || data.place != .address(address) { hint += "\nNow at \(PlaceText.hex(address))" }
            case .nowhere(let fault)?: if !isGone { hint += "\n" + PlaceWords.fault(fault) }
            case nil: break
            }
            if case .at(let address)? = list.address(of: id), let name = ownName?(address) { return KeptCellContent(text: name, hint: name + "\n" + hint, isDim: isDim) }
            if data.path != nil, !isGone {
                switch list.address(of: id) {
                case .at(let address)?: return KeptCellContent(text: PlaceText.hex(address), hint: hint, isDim: isDim)
                case .nowhere(let fault)?: return KeptCellContent(text: PlaceWords.fault(fault), hint: hint, isDim: true)
                case nil: break
                }
            }
            return KeptCellContent(text: clean(PlaceText.short(data.place)), hint: hint, isDim: isDim)
        case .kind:
            let kind = KeptWords.kind(data.kind, locale: locale)
            // #3495: in the cell itself: a hint alone is not seen before a value is typed.
            if row.asksWhichBits { return KeptCellContent(text: KeptTableWords.check + kind, hint: "\(kind)\n\(ForeignListWords.mark(.whichBits)) \(KeptTableWords.saveBits)", isDim: isDim) }
            return KeptCellContent(text: kind, hint: kind, isDim: isDim)
        case .value:
            var content = value(id, isDim: isDim)
            content.hasChoices = !data.choices.isEmpty
            if hand?.isGoing(id, in: self) == true {
                content.text += KeptTableWords.going
                content.hint = KeptTableWords.onItsWay + "\n" + content.hint
            }
            if let note = list.note(of: id) { content.hint += "\n" + KeptWords.note(note) }
            if row.asksWhichBits { content.hint += "\n" + ForeignListWords.mark(.whichBits) }
            return content
        }
    }

    private func value(_ id: KeptID, isDim: Bool) -> KeptCellContent {
        if isGone { return KeptCellContent(text: ProcessCellContent.dash, hint: KeptTableWords.gone, isDim: true) }
        guard let state = list.state(of: id) else { return KeptCellContent(text: "", hint: "") }
        if let text = list.text(of: id, locale: locale) {
            let name = list.choice(of: id).map { KeptTableWords.clean($0.name) }
            return KeptCellContent(text: name ?? text, hint: name.map { "\($0)\n\(text)" } ?? text, isDim: isDim, isChanged: isChanged(id))
        }
        // #3568: read, and the formula of its type gives no number.
        if let why = list.whyNoText(of: id) { return KeptCellContent(text: KeptTableWords.noNumber, hint: why, isDim: true) }
        let text = state == .notRead ? KeptTableWords.unknown : KeptTableWords.unread
        return KeptCellContent(text: text, hint: KeptWords.state(state) ?? "", isDim: true)
    }

    /// What VoiceOver says for the row.
    func spoken(_ id: KeptID) -> String {
        guard let row = list[id] else { return "" }
        var text: String
        if isGone, let data = row.data {
            text = "\(KeptWords.name(row)), \(KeptWords.kind(data.kind, locale: locale)), the program has ended"
        } else {
            text = KeptWords.spoken(id, in: list, locale: locale)
        }
        // #3488: the way to a pointer row in words; the name of a library in it is another program's.
        if let data = row.data, data.path != nil { text += ", " + PlaceWords.spoken(data) }
        if isChanged(id) { text += ", changed" }
        if let hold = holdContent(id) {
            if hold.isGroup { if !hold.isOnItsWay { text += ", " + hold.hint } } else if let way = hold.way, !hold.isOnItsWay { text += ", " + way.spoken }
            if hold.isLost { text += ", not held any more" }
            // #3527
            if !hold.isOnItsWay, hold.isOn, let rows = hold.rows { text += hold.way == nil ? ", Space holds this value and \(rows)" : ", Space lets go of this value and \(rows)" }
            if hold.isOnItsWay || hand?.isGoing(id, in: self) == true { text += ", waiting for an answer" }
        }
        if choiceObstacle == nil, case let count = reach(id, .changes), count > 0 { text += ", a new value goes to \(KeptTableWords.rowsBelow(count, locale: locale)) too" }
        if let color = row.color { text += ", \(color.rawValue)" }
        if dimmed.contains(id) { text += ", does not fit the filter" }
        return ProcessText.shown(text)
    }

    /// The fill of the row; none while the whole table is grey.
    func paint(_ id: KeptID) -> ProcessRowKind? { isGone || dimmed.contains(id) ? nil : list[id]?.color?.paint }
}

extension KeptColor {
    /// #3091: the fills that every theme's text can be read on.
    var paint: ProcessRowKind {
        switch self {
        case .red: .highlightRed
        case .orange: .highlightOrange
        case .yellow: .highlightYellow
        case .green: .highlightGreen
        case .blue: .highlightBlue
        case .purple: .highlightPurple
        case .gray: .suspended
        }
    }
}
