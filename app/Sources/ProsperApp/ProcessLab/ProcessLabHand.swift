import Foundation
import ProcessMemoryCore

/// #3434: a list whose values are written: the kept one, or that of one change of results.
@MainActor
protocol ProcessLabWritten: AnyObject {
    var list: KeptList { get }
    var steps: KeptUndoSteps { get }
    func edit<T>(_ body: (inout KeptList) -> T) -> T
    /// What became of the last act; nil: nothing has to be said.
    func say(_ text: String?)
    /// Values or marks differ.
    func show()
    /// #3461: other bytes lie there than were seen, and nothing was written; whether the hand offers to write over them.
    func found(_ now: [UInt8])
    var canPutBackAnyway: Bool { get }
    /// The tool has written these.
    func wrote(_ values: [UInt64: [UInt8]])
    /// #3503
    var from: ProcessLabChangeFrom { get }
}

extension ProcessLabWritten {
    func found(_ now: [UInt8]) {}
    var canPutBackAnyway: Bool { true }
}

/// #3434: which way a held value may still go.
enum KeptHoldWay: CaseIterable {
    case still, up, down
    var title: String {
        switch self {
        case .still: "Hold Still"
        case .up: "Hold, May Go Up"
        case .down: "Hold, May Go Down"
        }
    }
    var mark: String {
        switch self {
        case .still: "="
        case .up: "\u{2191}"
        case .down: "\u{2193}"
        }
    }
    var spoken: String {
        switch self {
        case .still: "held"
        case .up: "held, may go up"
        case .down: "held, may go down"
        }
    }
    /// nil: only numbers go up or down.
    func way(_ kind: KeptKind) -> MemoryHold.Way? {
        switch (self, kind) {
        // #3457: the program goes on with the other bits of these bytes.
        case (.still, .bits(let bits)): .onlyBits(bits.mask)
        case (.still, .number), (.still, .text), (.still, .bytes), (.still, .ownType): .exactly
        case (.up, .number(let type)): .onlyGrows(type)
        case (.down, .number(let type)): .onlyFalls(type)
        // #3568: what is compared is the number in memory; with "100 - value" it goes the other way.
        case (.up, .ownType(let type)), (.down, .ownType(let type)): type.rises.map { $0 == (self == .up) ? .onlyGrows(type.type) : .onlyFalls(type.type) }
        case (.up, .text), (.up, .bytes), (.up, .bits), (.down, .text), (.down, .bytes), (.down, .bits): nil
        }
    }
}

/// #3434: the one place in the window that writes to the opened program and holds values of it: one act after the other, each with
/// the yes of the person. It has no clock and reads nothing by itself. What it shows is what the tool said.
@MainActor
final class ProcessLabHand {
    struct Hold: Equatable {
        /// Another one each time a value is held: what the tool says of an earlier one does not count.
        fileprivate(set) var number: UInt32
        let address: UInt64, kind: KeptKind, way: KeptHoldWay, from: ProcessLabChangeFrom
        /// The tool has not said yes to it yet.
        var isOnItsWay = true
        /// What the tool puts back.
        var bytes: [UInt8] = []
        /// #3488: the pointers that lead there, for a row that has some. The tool holds the address alone.
        var follows: KeptWay?
        /// #3547: where the first of those pointers is looked for.
        var root: UInt64?
        /// #3547: what was loaded when it began. The tool knows bytes alone.
        var then: KeptGround?
        /// #3597: the run of a script that holds it; it goes with that run. nil: the person does.
        var run: ProcessLabScriptWay?
        /// #3597: false: a script holds this address without a row of the list.
        var hasRow = true

        /// What is loaded here decides where the value goes.
        private var places: [UInt64] { (root.map { [$0] } ?? []) + [address] }
        @MainActor private func was(_ place: UInt64) -> ProcessLabGround { (then?.then as? ProcessLabGroundThen)?.at(place) ?? .unknown }
        @MainActor var isGrounded: Bool { places.allSatisfy { was($0) != .unknown } }
        /// Why it may not be held on; nil: it is known that the same is loaded. `here`: false when the row leads to another address by now.
        /// #3594: `goesOn`: a place that nobody knew when it began does not count.
        @MainActor func miss(_ now: ProcessLabGround.Map, here: Bool = true, goesOn: Bool = false) -> KeptMiss? {
            for place in here ? places : places.dropLast() {
                let was = was(place), now = now(place)
                if goesOn, was == .unknown { continue }
                if was == .unknown || now == .unknown || was != now { return ProcessLabHand.miss(was, now) }
            }
            return nil
        }
    }
    /// Values that an undo left alone, since others lay there.
    struct Left { let box: any ProcessLabWritten, writes: [KeptWrite] }

    private(set) var holds: [KeptID: Hold] = [:] { didSet { stayAwake() } }
    /// Rows that the tool let go by itself, until the next act with them.
    private(set) var lost: [KeptID: KeptMiss] = [:]
    /// #3488: holds that go to where their pointers lead now, until the tool has let go of the old address.
    private var moving: Set<UInt32> = []
    /// #3508: held rows that are let go only to be held again at once: for what stands below them they are held all the time.
    private var staying: Set<KeptID> = [] { didSet { stayAwake() } }
    /// #3594: tells macOS that Prosper is at work, and gives what ends that. As long as something is held the tool writes, and a covered
    /// window must not slow the clock that looks after it. Set by the window of the lab; nil: nothing is told.
    var beginWork: (() -> () -> Void)?
    private var endWork: (() -> Void)?
    /// Each change of `holds` comes here. What is let go only to be held again at once goes on.
    private func stayAwake() {
        let isAtWork = !holds.isEmpty || !staying.isEmpty
        guard isAtWork != (endWork != nil) else { return }
        if isAtWork { return endWork = beginWork?() }
        endWork?()
        endWork = nil
    }
    /// #3527: where the tool could not write a held row at all, since the place can only be read. A group passes over it there until the
    /// row itself is pressed.
    private var readOnly: [KeptID: UInt64] = [:]
    /// Rows whose box was pressed, until the answer.
    private(set) var pressed: Set<KeptID> = []
    private(set) var left: Left?
    private var going: [ObjectIdentifier: Set<KeptID>] = [:]
    /// Of results.
    private(set) var addresses: Set<UInt64> = []
    /// Something for the part above the kept list differs.
    var onResults: () -> Void = {}, sayOfResults: (String?) -> Void = { _ in }

    private let session: ProcessLabSession, kept: KeptTableModel
    private typealias Job = @MainActor (_ isAllowed: Bool) async -> Void
    private typealias Work = @MainActor () async -> Void
    private var jobs: [Work] = [], waiting: [Job] = [], isBusy = false
    /// Goes up when the program goes: nothing goes on after that.
    private var turn = 0
    /// #3547: the turn in which what is loaded is being asked for.
    private var looking: Int?
    private var lastNumber: UInt32 = 0
    /// The changes of results, for the undo.
    private var results: [ProcessLabResultValues] = []
    private var watch: Any?
    /// How often a typed value is written over one that has just changed.
    static let tries = 4
    static let onlyNumbers = "Only a number can be held so that it may go up or down."
    /// #3568
    static let noUpOrDown = "With this type Prosper cannot tell which way is up, so its value can only be held as it is."
    /// Why these cannot be held so that they may go up or down.
    static func whyNot(_ kinds: [KeptKind]) -> String { kinds.allSatisfy(\.calculates) ? noUpOrDown : onlyNumbers }

    init(_ session: ProcessLabSession, _ kept: KeptTableModel) {
        (self.session, self.kept) = (session, kept)
        session.onLetGo = { [weak self] in self?.lost($0, $1) }
        watch = session.$changing.dropFirst().removeDuplicates().sink { [weak self] in self?.hear($0) }
    }

    func isGoing(_ id: KeptID, in box: any ProcessLabWritten) -> Bool { going[ObjectIdentifier(box)]?.contains(id) == true }
    var held: Int { holds.values.filter { !$0.isOnItsWay }.count }

    /// #3477: what becomes of bytes written here from elsewhere; nil: no held value has one of them. One that may go up or down is put
    /// back only when it went the other way, and of single bits only those.
    func heldWords(in range: ClosedRange<UInt64>) -> String? {
        let there = holds.values.filter { hold in
            // #3597: what a script holds there is let go before the person writes.
            hold.run == nil && hold.address <= range.upperBound && (hold.address >= range.lowerBound || range.lowerBound - hold.address < UInt64(hold.kind.size))
        }
        if there.isEmpty { return nil }
        return there.contains { $0.way.way($0.kind) == .exactly } ? "The list holds a value there and puts it back." : "The list holds a value there and may put it back."
    }

    /// The program ended, was closed, or is another one. The tool lets go of all by itself.
    func forget() {
        turn += 1
        (jobs, waiting, isBusy) = ([], [], false)
        // What was held went with the yes (`hear`).
        (lost, pressed, left, going, addresses, moving, staying, readOnly) = ([:], [], nil, [:], [], [], [], [:])
        for one in results { one.steps.forgetValues() }
        results = []
        kept.show()
        onResults()
    }

    // MARK: one after the other, and only with a yes

    /// Asks the person first where it has to be. After a no nothing waits any more.
    private func act(_ job: @escaping Job) {
        guard session.state == .open else { return enqueue { await job(false) } }
        switch session.changing {
        case .yes: enqueue { await job(true) }
        case .no:
            waiting.append(job)
            session.pressChanging()
        case .asking: waiting.append(job)
        case .stopping:
            kept.say("Changing is being stopped.")
            enqueue { await job(false) }
        }
    }

    private func hear(_ changing: ProcessLabSession.Changing) {
        guard changing == .yes || changing == .no else { return }
        let all = waiting
        waiting = []
        for job in all { enqueue { await job(changing == .yes) } }
        guard changing == .no else { return }
        // The tool has let go of all before it says so.
        (holds, pressed, moving, staying) = ([:], [], [], [])
        kept.show()
    }

    private func enqueue(_ job: @escaping Work) {
        jobs.append(job)
        guard !isBusy else { return }
        isBusy = true
        let mine = turn
        Task { [weak self] in
            while let next = self?.next(mine) { await next() }
        }
    }
    private func next(_ mine: Int) -> Work? {
        guard turn == mine else { return nil }
        guard !jobs.isEmpty else {
            isBusy = false
            return nil
        }
        return jobs.removeFirst()
    }

    // MARK: changing

    /// Nothing is asked and nothing written when no row can take the text.
    func change(_ ids: Set<KeptID>, to text: String, locale: Locale? = nil, from: ProcessLabChangeFrom = .list) {
        change(ids, to: text, locale: locale ?? kept.locale, in: kept, from: from)
    }

    private func change(_ ids: Set<KeptID>, to text: String, locale: Locale, in box: any ProcessLabWritten, from: ProcessLabChangeFrom, press: ProcessLabPress? = nil) {
        // #3508: a group that hands the value on has none itself, and is not one of those that cannot take it.
        let below = box.list.rowsBelow(ids, passing: .changes)
        let own = ids.filter { box.list[$0].map { !$0.isGroup || !$0.below.contains(.changes) } ?? true }
        // #3631: "+5" that a number takes, or a group hands to one, is nothing to be written as letters into a text or bytes below.
        let isStep = KeptValue.isStep(text) && (own.isEmpty ? Set(below) : own).contains { box.list[$0]?.data?.kind.calculates == true }
        let out = isStep ? below.filter { box.list[$0]?.data?.kind.hasRoom == true } : [], ids = own.union(below).subtracting(out)
        (left, lost) = (nil, lost.filter { !ids.contains($0.key) })
        let stops = press != nil
        var trial = box.list
        do throws(KeptRefusal) {
            let plan = try trial.plan(text, for: own.isEmpty ? ids : own, locale: locale, stops: stops)
            // A value that was not read yet is read before it is written; a hotkey never counts from the one on screen, which may be old.
            if press == nil, plan.writes.isEmpty, let why = plan.missed.map(\.reason).first(where: { $0 != .notRead }) { return box.say(KeptWords.miss(why)) }
        } catch {
            box.say(KeptWords.refusal(error, locale: kept.locale))
            press?.end(false)
            return
        }
        // A row that becomes another one while the question stands does not take what was typed for it.
        let typed = Dictionary(uniqueKeysWithValues: ids.compactMap { id in box.list[id]?.data.map { (id, $0) } })
        // #3488: nor is it written where the pointers of the row lead by then, when that is not the address the person saw.
        let seen = followedAddresses(ids, in: box)
        box.say(nil)
        act { [weak self] isAllowed in
            var isDone = false
            defer { press?.end(isDone) }
            guard let self, isAllowed else { return }
            let ids = ids.filter { typed[$0] == box.list[$0]?.data }
            mark(ids, in: box)
            // A hotkey is pressed without looking: it means where the pointers lead now.
            if press != nil { guard await follow(ids, in: box) else { return } }
            let shown = press == nil ? seen : followedAddresses(ids, in: box)
            guard await read(ids, in: box) else { return }
            guard let plan = box.edit({ try? $0.plan(text, for: ids, locale: locale, stops: stops) }) else {
                mark([], in: box)
                return box.say("These rows are others by now, so nothing was changed.")
            }
            let report = await carryOut(plan, in: box, from: from, shown: shown, press: press) { write, now throws(KeptMiss) in try box.list.again(write, typed: text, over: now, locale: locale, stops: stops) }
            isDone = report?.changed ?? 0 > 0
            if report != nil, !out.isEmpty {
                kept.say([kept.problem, KeptTableWords.notAdded(out.count, of: below.count, locale: kept.locale)].compactMap { $0 }.joined(separator: " "))
            }
            if isDone, let act = box.list.undoAct {
                let link = box.steps.register(act)
                press?.step = (box.list.stepNumber, link)
            }
        }
    }

    /// #3461: bytes that a person typed over others that they saw: once, and only while those still lie there. It asks for no yes: without
    /// one, or once it is taken back, nothing is written. `done` hears nil then, and nothing once the program is gone.
    func overwrite(_ id: KeptID, with text: String, in box: any ProcessLabWritten, _ done: @escaping @MainActor (KeptReport?) -> Void) {
        enqueue { [weak self] in
            guard let self, session.changing == .yes, let plan = box.edit({ try? $0.plan(text, for: [id], locale: kept.locale) }) else { return done(nil) }
            let report = await carryOut(plan, in: box, from: box.from)
            if report?.changed ?? 0 > 0, let act = box.list.undoAct { box.steps.register(act) }
            done(report)
        }
    }

    /// One act back or forth. `done`: whether the opposite step is there now.
    func goBack(_ box: any ProcessLabWritten, _ back: Bool, _ done: @escaping @MainActor (Bool) -> Void) {
        left = nil
        act { [weak self] isAllowed in
            guard let self, case .write(let plan) = box.edit({ back ? $0.undo() : $0.redo() }) else { return done(false) }
            done(await carryOut(plan, in: box, from: back ? .undo : .redo, isAllowed: isAllowed)?.changed ?? 0 > 0)
        }
    }

    /// Those that the last undo left alone. An act of its own.
    func putBackAnyway() {
        guard let left else { return }
        self.left = nil
        let box = left.box, ids = Set(left.writes.map(\.row))
        box.say(nil)
        act { [weak self] isAllowed in
            guard let self, isAllowed else { return }
            mark(ids, in: box)
            guard await read(ids, in: box) else { return }
            let plan = box.edit { $0.plan(anyway: left.writes) }
            let report = await carryOut(plan, in: box, from: .undo) { write, now throws(KeptMiss) in write.over(now) }
            if report?.changed ?? 0 > 0, let act = box.list.undoAct { box.steps.register(act) }
        }
    }

    private func mark(_ ids: Set<KeptID>, in box: any ProcessLabWritten) {
        going[ObjectIdentifier(box)] = ids.isEmpty ? nil : ids
        if box !== kept { addresses = Set(ids.compactMap { box.address(of: $0) }) }
        box.show()
    }

    /// What lies there now. false: the program is gone.
    private func read(_ ids: Set<KeptID>, in box: any ProcessLabWritten) async -> Bool {
        let mine = turn, reads = box.list.reads(for: Array(ids))
        guard !reads.pieces.isEmpty else { return true }
        let values = await session.values(reads.pieces.map { MemorySpot(address: $0.address, count: $0.size) })
        guard let values, turn == mine else { return false }
        box.edit { $0.take(values, for: reads) }
        return true
    }

    // MARK: pointer rows (#3488). They are followed anew directly before each write

    /// Where the rows lead now, by the same tool that writes. Asks nothing for rows without pointers. false: the program is gone.
    private func follow(_ ids: Set<KeptID>, in box: any ProcessLabWritten) async -> Bool {
        let mine = turn
        var round = KeptFollowRound()
        while let paths = round.next(in: box.list, for: Array(ids)) {
            var following = KeptFollowing(paths)
            while !following.pieces.isEmpty {
                let values = await session.values(following.pieces.map { MemorySpot(address: $0.address, count: $0.size) })
                guard let values, turn == mine else { return false }
                following.take(values)
            }
            box.edit { $0.take(following) }
            if box === kept { kept.followedElsewhere() }
        }
        return true
    }

    /// Of the rows that pointers lead to.
    private func followedAddresses(_ ids: Set<KeptID>, in box: any ProcessLabWritten) -> [KeptID: UInt64] {
        Dictionary(uniqueKeysWithValues: ids.compactMap { id in box.list.way(of: id) == nil ? nil : box.address(of: id).map { (id, $0) } })
    }

    /// Those of the writes whose row still leads to their address; the others get their answer. nil: the program is gone.
    private func standing(_ writes: [KeptWrite], in box: any ProcessLabWritten, _ answers: inout [KeptID: KeptAnswer]) async -> [KeptWrite]? {
        let led = Set(writes.map(\.row).filter { box.list.way(of: $0) != nil })
        guard !led.isEmpty else { return writes }
        guard await follow(led, in: box) else { return nil }
        return writes.filter { write in
            guard led.contains(write.row) else { return true }
            switch box.list.address(of: write.row) {
            case .at(write.address)?: return true
            case .nowhere(let fault)?: answers[write.row] = .missed(.nowhere(fault))
            default: answers[write.row] = .missed(.leadsElsewhere)
            }
            return false
        }
    }

    /// #3535: values from before go only to where the same is loaded as when they were written, as in Put Back. `anyway`: over whatever lies
    /// there. New values ask nothing. nil: the program is gone.
    private func grounded(_ writes: [KeptWrite], anyway: Bool, _ answers: inout [KeptID: KeptAnswer]) async -> [KeptWrite]? {
        guard writes.contains(where: { $0.ground != nil }) else { return writes }
        let mine = turn, ground = await session.ground()
        guard turn == mine else { return nil }
        return writes.filter { write in
            guard let then = write.ground?.then as? ProcessLabGroundThen else { return true }
            let was = then.at(write.address), now = ground(write.address)
            if was.allows(now, anyway: anyway) { return true }
            answers[write.row] = .missed(Self.miss(was, now))
            return false
        }
    }
    fileprivate static func miss(_ was: ProcessLabGround, _ now: ProcessLabGround) -> KeptMiss { was == .unknown || now == .unknown ? .libraryUnknown : .otherLibrary }

    /// The writes of one plan, and what became of them. `shown`: where the person saw the pointer rows. `over`: what a typed value is over another one than was seen; nil: an undo,
    /// which writes only over what we wrote.
    private func carryOut(_ plan: KeptPlan, in box: any ProcessLabWritten, from: ProcessLabChangeFrom, shown: [KeptID: UInt64] = [:], isAllowed: Bool = true, press: ProcessLabPress? = nil,
                          over: ((KeptWrite, [UInt8]) throws(KeptMiss) -> KeptWrite)? = nil) async -> KeptReport? {
        let mine = turn, act = ProcessLabAct(from)
        var answers: [KeptID: KeptAnswer] = [:], todo: [KeptWrite] = [], written: [KeptID: KeptWrite] = [:]
        for write in plan.writes {
            // The tool writes nothing without knowing what lies there.
            if !isAllowed { answers[write.row] = .missed(.stopped) } else if let place = shown[write.row], place != write.address { answers[write.row] = .missed(.leadsElsewhere) } else if write.seen?.count != write.bytes.count { answers[write.row] = .missed(.cannotBeRead) } else { todo.append(write) }
        }
        mark(Set(todo.map(\.row)), in: box)
        let before = box === kept ? holds.filter { hold in todo.contains { $0.row == hold.key } } : [:]
        staying.formUnion(before.keys)
        defer {
            if !before.isEmpty {
                staying.subtract(before.keys)
                kept.show()
            }
        }
        // The tool would put the held value back over the new one.
        await letGo(before.values.map(\.number))
        await letScriptsGo(todo.map { ($0.address, $0.bytes.count) })
        for _ in 0..<(over == nil ? 1 : Self.tries) where !todo.isEmpty {
            var again: [KeptWrite] = []
            for part in Self.parts(todo) {
                // #3535: first what is loaded there, which can take longer, then the pointers.
                guard turn == mine, let same = await grounded(part, anyway: over != nil, &answers), let part = await standing(same, in: box, &answers), turn == mine else { return nil }
                if part.isEmpty { continue }
                let then = ProcessLabGroundThen()
                switch await session.change(part.map { Self.write($0, box) }, act, known: { then.map = $0 }) {
                case nil: return nil
                case .failure(let no)?: for write in part { answers[write.row] = .missed(no == .onlyReading ? .stopped : .refused) }
                case .success(let all)?:
                    for (write, answer) in zip(part, all) {
                        written[write.row] = write
                        // #3535: one that was left alone keeps the ground it had.
                        if case .written = answer { written[write.row]?.ground = KeptGround(then) }
                        answers[write.row] = Self.answer(answer)
                        guard case .otherBytes(let now) = answer else { continue }
                        box.found(now)
                        guard let over else { continue }
                        do throws(KeptMiss) { again.append(try over(write, now)) } catch { answers[write.row] = .missed(error) }
                    }
                }
            }
            todo = again
        }
        guard turn == mine else { return nil }
        for (row, write) in written {
            guard let press, case .done(let old)? = answers[row], let then = write.ground?.then as? ProcessLabGroundThen else { continue }
            press.backs.append(.init(row: row, address: write.address, old: old, new: write.bytes, then: then, kind: write.kind, follows: box.list.way(of: row) != nil))
        }
        let plan = plan.with(Array(written.values))
        let report = box.edit { $0.finish(plan, answers) }
        mark([], in: box)
        if plan.writes.isEmpty, plan.way == .change, let why = plan.missed.first?.reason { box.say(KeptWords.miss(why)) }
        // #3594: an undo begins nothing again where nobody knows what is loaded.
        await holdAgain(before, plan, answers, goesOn: from != .undo && from != .redo)
        guard turn == mine, let report else { return nil }
        tell(report, plan, box)
        return report
    }

    private static func write(_ write: KeptWrite, _ box: any ProcessLabWritten) -> ProcessLabWrite {
        ProcessLabWrite(change: MemoryChange(address: write.address, new: write.bytes, expected: write.seen ?? []), kind: write.kind, show: box.list[write.row]?.data?.show ?? .usual)
    }

    /// As many as one question may have.
    private static func parts(_ writes: [KeptWrite]) -> [[KeptWrite]] {
        var parts: [[KeptWrite]] = [], bytes = 0
        for write in writes {
            if let last = parts.last, last.count < MemoryChange.most, write.bytes.count <= MemoryChange.mostBytes - bytes {
                parts[parts.count - 1].append(write)
                bytes += write.bytes.count
            } else {
                parts.append([write])
                bytes = write.bytes.count
            }
        }
        return parts
    }

    private static func answer(_ answer: MemoryChanged) -> KeptAnswer {
        switch answer {
        case .written(let old): .done(old: old)
        case .otherBytes: .otherValueThere
        case .notWritable(let why): .missed(miss(why))
        case .notConfirmed(nil): .missed(.nothingThere)
        case .notConfirmed: .missed(.notConfirmed)
        }
    }
    static func miss(_ why: MemoryObstacle) -> KeptMiss {
        switch why {
        case .nothingThere: .nothingThere
        case .protected: .readOnly
        case .cannotBeRead: .cannotBeRead
        case .refused: .refused
        case .notConfirmed: .notConfirmed
        case .stopped: .stopped
        }
    }

    private func tell(_ report: KeptReport, _ plan: KeptPlan, _ box: any ProcessLabWritten) {
        var values: [UInt64: [UInt8]] = [:]
        let missed = Set(report.missed.map(\.row))
        for write in plan.writes where !missed.contains(write.row) { values[write.address] = write.bytes }
        box.wrote(values)
        guard report.changed < report.chosen else { return }
        var text = [KeptWords.report(report, locale: kept.locale)]
        let others = Set(report.missed.filter { $0.reason == .otherValueThere }.map(\.row))
        if plan.way != .change, !others.isEmpty, box.canPutBackAnyway {
            left = Left(box: box, writes: plan.writes.filter { others.contains($0.row) })
            text.append(others.count == 1 ? "1 has another value by now and was left alone." : "\(others.count.formatted(.number.locale(kept.locale))) have other values by now and were left alone.")
        }
        // Each row says its own reason; here the first of those that were not said yet.
        if let why = report.missed.map(\.reason).first(where: { plan.way == .change || $0 != .otherValueThere }) { text.append(KeptWords.miss(why)) }
        box.say(text.joined(separator: " "))
    }

    // MARK: hotkeys (#3450). Without the yes of the person nothing comes here: ProcessLabHotkeys asks no question

    /// As a typed text, and a "+" stops at the limits of the type.
    func press(_ press: ProcessLabPress, _ text: String) { change([press.row], to: text, locale: kept.locale, in: kept, from: .hotkey, press: press) }

    /// The keys are let go: what the press did ends, after all that is under way.
    func release(_ press: ProcessLabPress) {
        enqueue { [weak self] in
            guard let self else { return }
            if !press.backs.isEmpty { return await putBack(press) }
            // #3527: those below go whatever became of the row itself: none of them was held before the press.
            // A value that was held before the press stays held.
            let own = press.isHold && !press.wasHeld ? holds[press.row] : nil
            await letGo(press.below.reversed().compactMap { self.holds[$0]?.number }, byPerson: true)
            if let own { await letGo([own.number], byPerson: true) }
            kept.show()
        }
    }

    /// After all that is under way.
    func after(_ run: @escaping @MainActor () -> Void) { enqueue { run() } }

    /// Over whatever lies there by now, also when the row was deleted meanwhile. #3535: but not when another library is loaded there, and when
    /// that is not known only over what the press wrote. Then the act of the press has done nothing any
    /// more, and its step goes.
    private func putBack(_ press: ProcessLabPress) async {
        let mine = turn, act = ProcessLabAct(.hotkey)
        var isDone = true
        for back in press.backs {
            isDone = await putBack(back, act) && isDone
            guard turn == mine else { return }
        }
        if isDone, let number = press.step?.number, kept.edit({ $0.dropStep(number) }) { kept.steps.forget(press.step?.link) }
        kept.show()
    }

    /// Of one row. false: it was not put back, or the program is gone.
    private func putBack(_ back: ProcessLabPress.Back, _ act: ProcessLabAct) async -> Bool {
        let mine = turn, hold = holds[back.row], (address, old, kind) = (back.address, back.old, back.kind)
        let show = kept.list[back.row]?.data.flatMap { $0.kind == kind ? $0.show : nil } ?? .usual
        // The tool would put the held value back over the old one.
        if hold != nil { staying.insert(back.row) }
        defer { if hold != nil { staying.remove(back.row) } }
        if let hold { await letGo([hold.number]) }
        await letScriptsGo([(address, old.count)])
        guard turn == mine, let values = await session.values([MemorySpot(address: address, count: old.count)]), turn == mine else { return false }
        var now = values.first ?? nil, why: KeptMiss? = now == nil ? .cannotBeRead : .otherValueThere
        for _ in 0..<Self.tries {
            guard let there = now, why == .otherValueThere else { break }
            // #3535: while the first look runs nobody waits for it, as long as the bytes alone tell enough.
            let isOurs = kind.own(there) == kind.own(back.new)
            if !isOurs || back.then.at(address) != .unknown {
                let ground = await session.ground()
                guard turn == mine else { return false }
                let was = back.then.at(address), now = ground(address)
                guard was.allows(now, anyway: !isOurs) else {
                    why = Self.miss(was, now)
                    break
                }
            }
            if back.follows {
                guard await follow([back.row], in: kept) else { return false }
                // Nobody can follow the pointers of a row that is gone.
                guard kept.list.address(of: back.row) == .at(address) else {
                    why = kept.list[back.row] == nil ? .nowhere(.notFollowed) : .leadsElsewhere
                    break
                }
            }
            guard let answer = await session.change([ProcessLabWrite(change: MemoryChange(address: address, new: kind.joined(old, over: there), expected: there), kind: kind, show: show)], act), turn == mine else { return false }
            switch answer {
            case .failure(let no): why = no == .onlyReading ? .stopped : .refused
            case .success(let all):
                switch all.first {
                case .otherBytes(let other)?: now = other
                case .written?: why = nil
                case let one?: if case .missed(let miss) = Self.answer(one) { why = miss }
                case nil: why = .noAnswer
                }
            }
        }
        if let why { kept.say("The value from before the hotkey was not put back. " + KeptWords.miss(why)) }
        if kept.list[back.row]?.data != nil {
            // #3547: asked before the bytes are read, so that they are of what is known.
            let ground = ProcessLabGroundThen()
            if hold != nil { ground.map = await session.ground() }
            guard turn == mine, await read([back.row], in: kept) else { return false }
            // #3535: another library is not held in the place of the one that was.
            if why == .otherLibrary { if hold != nil { lost[back.row] = .otherLibrary } } else if let hold, session.changing == .yes, case .bytes(let bytes)? = kept.list.state(of: back.row) {
                let rows = grounded([back.row: (why == .leadsElsewhere ? hold.bytes : bytes, hold.way)], as: [back.row: hold], ground, says: why == nil)
                await start(rows, as: [back.row: hold], on: ground)
            }
        }
        return why == nil
    }

    // MARK: the list of changes (#3503)

    /// The values from before, each only where what was written still lies there; `anyway`: over whatever lies there. What is held there
    /// is let go first, and so are `numbers`. An act like all others: with the yes, and itself in the list. `done` hears nothing once the
    /// program is gone.
    func putBack(_ places: [ProcessLabBack], lettingGo numbers: Set<UInt32>, anyway: Bool = false, _ done: @escaping @MainActor (ProcessLabBackReport) -> Void) {
        let work: Job = { [weak self] isAllowed in
            guard let self else { return }
            let mine = turn, chosen = holds.values.map(\.number).filter(numbers.contains)
            await letGo(chosen, byPerson: true)
            var report = ProcessLabBackReport(letGo: chosen.count)
            if isAllowed { await putBack(places, anyway, &report) } else { (report.missed, report.why) = (places.count, .stopped) }
            guard turn == mine else { return }
            kept.show()
            done(report)
        }
        // To let go needs no yes.
        if places.isEmpty { enqueue { await work(true) } } else { act(work) }
    }

    private func putBack(_ places: [ProcessLabBack], _ anyway: Bool, _ report: inout ProcessLabBackReport) async {
        let mine = turn, act = ProcessLabAct(.undo)
        func miss(_ count: Int, _ why: KeptMiss) { (report.missed, report.why) = (report.missed + count, report.why ?? why) }
        for all in Self.parts(places) {
            // #3526: each part anew, as near before its writes as its values.
            let ground = await session.ground()
            guard turn == mine else { return }
            let part = all.filter { $0.ground.allows(ground($0.address), anyway: anyway) }
            // #3535: what nobody can tell is not said to be something else.
            let unknown = all.count { place in
                let now = ground(place.address)
                return (place.ground == .unknown || now == .unknown) && !place.ground.allows(now, anyway: anyway)
            }
            report.unknown += unknown
            report.elsewhere += all.count - part.count - unknown
            if part.isEmpty { continue }
            guard let values = await session.values(part.map { MemorySpot(address: $0.address, count: $0.written.count) }), turn == mine else { return }
            var todo = Array(zip(part, values)), round = 0
            while !todo.isEmpty {
                var ready: [(place: ProcessLabBack, write: ProcessLabWrite)] = []
                for (place, now) in todo {
                    guard let now else { miss(1, .cannotBeRead); continue }
                    if place.isBack(now) {
                        report.already += 1
                        report.places.append(place)
                    } else if round < Self.tries, anyway || place.isThere(now) { ready.append((place, place.write(over: now))) }
                    else { report.others.append(place) }
                }
                (todo, round) = ([], round + 1)
                guard !ready.isEmpty else { break }
                // The tool would put the held value back over the old one.
                let there = holds.values.filter { hold in ready.contains { Self.meet(hold, $0.place) } }.map(\.number)
                await letGo(there, byPerson: true)
                report.letGo += there.count
                guard turn == mine, let answer = await session.change(ready.map(\.write), act), turn == mine else { return }
                guard case .success(let all) = answer else {
                    if case .failure(.onlyReading) = answer { miss(ready.count, .stopped) } else { miss(ready.count, .refused) }
                    break
                }
                var written: [UInt64: [UInt8]] = [:]
                for (one, answer) in zip(ready, all) {
                    switch answer {
                    case .written:
                        report.back += 1
                        report.places.append(one.place)
                        written[one.place.address] = one.write.change.new
                    case .otherBytes(let now): todo.append((one.place, now))
                    default: if case .missed(let why) = Self.answer(answer) { miss(1, why) }
                    }
                }
                session.wrote(written)
            }
        }
    }

    private static func meet(_ hold: Hold, _ place: ProcessLabBack) -> Bool {
        hold.address >= place.address ? hold.address - place.address < UInt64(place.written.count) : place.address - hold.address < UInt64(hold.kind.size)
    }

    /// As many as one question may have.
    private static func parts(_ places: [ProcessLabBack]) -> [[ProcessLabBack]] {
        var parts: [[ProcessLabBack]] = [], bytes = 0
        for place in places {
            if let last = parts.last, last.count < MemoryChange.most, place.written.count <= MemoryChange.mostBytes - bytes {
                parts[parts.count - 1].append(place)
                bytes += place.written.count
            } else {
                parts.append([place])
                bytes = place.written.count
            }
        }
        return parts
    }

    // MARK: scripts (#3592). Nothing of a script reaches the session past these

    /// Brings up the question of the program itself, as an act of the person does. Hears nothing once the program is gone.
    func mayChange(_ done: @escaping @MainActor (Bool) -> Void) { act { done($0) } }

    /// The places of one call: all of them, or what was written of them is put back. It asks the person nothing: `asksScript` and `asksProgram`
    /// say who has to be asked first. `done` hears nothing once the program is gone.
    func write(by way: ProcessLabScriptWay, _ make: @escaping @MainActor () async -> ProcessLabScriptMade, _ done: @escaping @MainActor (ProcessLabScriptWrote) -> Void) {
        enqueue { [weak self] in if let self { done(await write(by: way, make)) } }
    }

    private func write(by way: ProcessLabScriptWay, _ make: @MainActor () async -> ProcessLabScriptMade) async -> ProcessLabScriptWrote {
        let mine = turn
        if let no = obstacle(way, mine, []) { return no }
        let writes: [ProcessLabScriptWrite]
        switch await make() {
        case .writes(let all): writes = all
        case .not(let why): return .not(why)
        case .wrong(let why): return .wrong(why)
        }
        return await write(writes, way, mine).wrote
    }

    /// `written`: what lies there by it, with its old bytes: what it did not put back itself.
    private func write(_ writes: [ProcessLabScriptWrite], _ way: ProcessLabScriptWay, _ mine: Int) async -> (wrote: ProcessLabScriptWrote, written: [(write: ProcessLabScriptWrite, old: [UInt8])]) {
        if let no = obstacle(way, mine, writes) { return (no, []) }
        if let why = way.old.whyNot(writes) { return (.not(why), []) }
        // All of them are looked at before the first is written.
        var todo: [(write: ProcessLabScriptWrite, there: [UInt8])] = []
        for part in Self.parts(writes, most: MemorySearch.most, bytes: MemorySearch.mostBytes) {
            let values = await patiently(way) { await $0.read(part.map { MemorySpot(address: $0.address, count: $0.bytes.count) }) }
            guard turn == mine, let values else { return (.gone, []) }
            guard case .success(let all) = values, all.count == part.count else { return (.not(ProcessLabScriptWords.noAnswerFromTool), []) }
            for (write, now) in zip(part, all) {
                guard let now, now.count == write.bytes.count else { return (.not(ProcessLabScriptWords.cannotWrite(write.address, KeptWords.miss(.cannotBeRead))), []) }
                todo.append((write, now))
            }
        }
        way.begin()
        var written: [(write: ProcessLabScriptWrite, old: [UInt8])] = [], unsure = 0
        var from = 0, round = 0, no: ProcessLabScriptWrote?
        let parts = Self.parts(writes, most: MemoryChange.most, bytes: MemoryChange.mostBytes).map(\.count)
        for count in parts where no == nil {
            var part = Array(todo[from..<(from + count)])
            (from, round) = (from + count, 0)
            while !part.isEmpty, no == nil {
                guard round < Self.tries else {
                    no = .not(ProcessLabScriptWords.cannotWrite(part[0].write.address, ProcessLabScriptWords.tooFast))
                    break
                }
                round += 1
                let answer = await change(part, way, mine)
                guard turn == mine else { return (.gone, []) }
                let all: [MemoryChanged]
                switch answer {
                case .no(let why): no = why; continue
                case .all(let answers): all = answers
                }
                var again: [(write: ProcessLabScriptWrite, there: [UInt8])] = []
                for (one, answer) in zip(part, all) {
                    switch answer {
                    case .written(let old): written.append((one.write, old))
                    case .otherBytes(let now): again.append((one.write, now))
                    case .notConfirmed:
                        unsure += 1
                        no = no ?? .not(ProcessLabScriptWords.cannotWrite(one.write.address, KeptWords.miss(.notConfirmed)))
                    case .notWritable(let why): no = no ?? .not(ProcessLabScriptWords.cannotWrite(one.write.address, KeptWords.miss(Self.miss(why))))
                    }
                }
                part = again
            }
        }
        guard let no else { return (.done, written) }
        let left = await putBack(written, way, mine)
        guard turn == mine, case .not(let why) = no else { return (no, []) }
        return (.not(why + " " + ProcessLabScriptWords.stays(left + unsure)), [])
    }

    /// What stands in the way at this moment: of the run, of the program, or a value that the list holds at one of these places, also one
    /// that is on its way or overlaps only.
    private func obstacle(_ way: ProcessLabScriptWay, _ mine: Int, _ writes: [ProcessLabScriptWrite]) -> ProcessLabScriptWrote? {
        guard turn == mine, session.state == .open else { return .gone }
        if let no = way.obstacle(session.changing, session.program?.id) { return no }
        for hold in holds.values {
            if let one = writes.first(where: { Self.meet(hold, $0.address, $0.bytes.count) }) { return .not(Self.held(hold, one.address, way)) }
        }
        return nil
    }
    private static func held(_ hold: Hold, _ address: UInt64, _ way: ProcessLabScriptWay) -> String {
        hold.run === way ? ProcessLabScriptWords.heldItself(address) : hold.run == nil ? ProcessLabScriptWords.held(address) : ProcessLabScriptWords.heldByOther(address)
    }

    // MARK: what scripts hold (#3597)

    /// Why this run may not hold there; nil: nobody else does, and the person did not let go of it.
    private func whyNotHeld(_ way: ProcessLabScriptWay, _ id: KeptID, _ address: UInt64, _ count: Int) -> String? {
        for (other, hold) in holds where (other != id || hold.run !== way) && (other == id || Self.meet(hold, address, count)) { return Self.held(hold, address, way) }
        return way.isTaken(id, address, count) ? ProcessLabScriptWords.personLetGo(address) : nil
    }

    /// The person writes or holds there, which they always may: what scripts hold at these places goes, and their runs do not hold it again.
    func letScriptsGo(_ places: [(address: UInt64, count: Int)]) async {
        let there = holds.values.filter { hold in hold.run != nil && places.contains { Self.meet(hold, $0.address, $0.count) } }
        await letGo(there.map(\.number), byPerson: true)
    }

    /// One value for a script to hold. It is written first, as by `write`: so its old bytes are in the way back, and it is known whether
    /// it can be written at all. `make`, `done`: as there.
    func hold(by way: ProcessLabScriptWay, _ make: @escaping @MainActor () async -> ProcessLabScriptWish, _ done: @escaping @MainActor (ProcessLabScriptWrote) -> Void) {
        way.onEnd = { [weak self, weak way] in if let way { self?.ended(way) } }
        enqueue { [weak self] in if let self { done(await hold(by: way, make)) } }
    }

    private func hold(by way: ProcessLabScriptWay, _ make: @MainActor () async -> ProcessLabScriptWish) async -> ProcessLabScriptWrote {
        let mine = turn
        if let no = obstacle(way, mine, []) { return no }
        let row: KeptID?, address: UInt64, kind: KeptKind, given: [UInt8]?
        switch await make() {
        case .value(let its, let at, let what, let bytes): (row, address, kind, given) = (its, at, what, bytes)
        case .not(let why): return .not(why)
        case .wrong(let why): return .wrong(why)
        }
        guard turn == mine else { return .gone }
        guard kind.size <= MemoryHold.longest else { return .not(ProcessLabScriptWords.tooLongToHold) }
        if let row {
            guard await follow([row], in: kept), turn == mine else { return .gone }
            guard kept.list[row]?.data?.kind == kind, kept.list.address(of: row) == .at(address) else { return .not(ProcessLabScriptWords.rowDiffers) }
        }
        lastNumber &+= 1
        let id = row ?? holds.first { !$0.value.hasRow && $0.value.run === way && $0.value.address == address }?.key ?? .beside(lastNumber)
        let ground = await session.groundThen()
        guard turn == mine else { return .gone }
        if let why = whyNotHeld(way, id, address, kind.size) { return .not(why) }
        // The same place again takes no more room.
        guard Set(holds.keys).union([id]).count <= MemoryHold.most else { return .not(MemoryNo.tooManyHolds.words ?? ProcessLabScriptWords.noAnswerFromTool) }
        var bytes = given ?? []
        if given == nil {
            let values = await patiently(way) { await $0.read([MemorySpot(address: address, count: kind.size)]) }
            guard turn == mine, let values else { return .gone }
            guard case .success(let all) = values, let now = all.first ?? nil, now.count == kind.size else { return .not(ProcessLabScriptWords.cannotHold(address)) }
            bytes = now
        }
        // Its own value from before would be put back over the new one.
        let before = holds[id]
        if before != nil { staying.insert(id) }
        defer {
            if before != nil { staying.remove(id) }
            kept.show()
            kept.heldChanged()
        }
        if let before { await letGo([before.number]) }
        guard turn == mine else { return .gone }
        let (wrote, written) = await write([ProcessLabScriptWrite(address: address, bytes: bytes, kind: kind)], way, mine)
        guard turn == mine else { return .gone }
        var no: ProcessLabScriptWrote? = wrote == .done ? nil : wrote
        if no == nil {
            let new = Hold(number: 0, address: address, kind: kind, way: .still, from: .script, bytes: bytes, follows: row.flatMap { kept.list.way(of: $0) }, root: row.flatMap { kept.list.root(of: $0) },
                           then: KeptGround(ground), run: way, hasRow: row != nil)
            no = await begin(id, new, way, mine)
            guard turn == mine else { return .gone }
            guard let failed = no else { return .done }
            let left = await putBack(written, way, mine)
            if case .not(let why) = failed { no = .not(why + " " + ProcessLabScriptWords.stays(left)) }
        }
        // What it held before it holds on.
        if let before, turn == mine { _ = await begin(id, before, way, mine) }
        return no ?? .done
    }

    /// The question to the tool, in the scripts' one place there. Nothing comes between the last look and the question. nil: it is held.
    private func begin(_ id: KeptID, _ hold: Hold, _ way: ProcessLabScriptWay, _ mine: Int) async -> ProcessLabScriptWrote? {
        guard let how = hold.way.way(hold.kind) else { return .not(ProcessLabScriptWords.cannotHold(hold.address)) }
        for _ in 0..<Self.patience {
            await way.desk.enter()
            if let no = obstacle(way, mine, []) ?? whyNotHeld(way, id, hold.address, hold.kind.size).map(ProcessLabScriptWrote.not) {
                way.desk.leave()
                return no
            }
            lastNumber &+= 1
            let number = lastNumber
            var new = hold
            (new.number, new.isOnItsWay) = (number, true)
            holds[id] = new
            let held = ProcessLabHeld(hold: MemoryHold(id: number, address: hold.address, bytes: hold.bytes, way: how), kind: hold.kind, show: .usual, way: hold.way)
            let answer = await session.hold([held], ProcessLabAct(.script, way))
            way.desk.leave()
            guard turn == mine, let answer else { return .gone }
            let isThere = holds[id]?.number == number
            switch answer {
            case .success:
                // Stop, the end of the yes or the tool itself was faster than the answer.
                guard isThere else { return obstacle(way, mine, []) ?? .not(ProcessLabScriptWords.cannotHold(hold.address)) }
                holds[id]?.isOnItsWay = false
                lost[id] = nil
                return nil
            case .failure(let no):
                if isThere { holds[id] = nil }
                guard no == .busy else { return .not(no.words ?? ProcessLabScriptWords.noAnswerFromTool) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        return .not(ProcessLabScriptWords.noAnswerFromTool)
    }

    /// What this run holds, and nothing else. It needs no yes.
    func letGo(by way: ProcessLabScriptWay, _ make: @escaping @MainActor () async -> ProcessLabScriptWish, _ done: @escaping @MainActor (ProcessLabScriptWrote) -> Void) {
        enqueue { [weak self] in
            guard let self else { return }
            let mine = turn, made = await make()
            guard turn == mine, way.mayAct else { return done(.gone) }
            let its: [Hold]
            switch made {
            case .value(let row?, _, _, _): its = [holds[row]].compactMap { $0 }.filter { $0.run === way }
            case .value(nil, let address, _, _): its = holds.values.filter { $0.run === way && $0.address == address }
            case .not(let why): return done(.not(why))
            case .wrong(let why): return done(.wrong(why))
            }
            guard !its.isEmpty else { return done(.not(ProcessLabScriptWords.holdsNothing)) }
            await letGo(its.map(\.number))
            guard turn == mine else { return done(.gone) }
            kept.show()
            done(.done)
        }
    }

    /// The run is over: all that it holds goes at once, also what is still on its way, and behind nothing that waits. What is only let go to
    /// be held again is not: `start` and `begin` look at the run.
    private func ended(_ way: ProcessLabScriptWay) {
        let numbers = holds.values.filter { $0.run === way }.map(\.number)
        guard !numbers.isEmpty else { return }
        holds = holds.filter { $0.value.run !== way }
        kept.show()
        way.goes = Task { [session] in await session.letGo(numbers) }
    }

    private enum ScriptAnswer { case no(ProcessLabScriptWrote), all([MemoryChanged]) }
    /// One question to the tool, in the scripts' one place there. Nothing comes between the last look and the question.
    private func change(_ part: [(write: ProcessLabScriptWrite, there: [UInt8])], _ way: ProcessLabScriptWay, _ mine: Int) async -> ScriptAnswer {
        let writes = part.map(\.write)
        for _ in 0..<Self.patience {
            await way.desk.enter()
            if let no = obstacle(way, mine, writes) {
                way.desk.leave()
                return .no(no)
            }
            let answer = await session.change(part.map { Self.write($0.write, $0.write.bytes, over: $0.there) }, ProcessLabAct(.script, way), known: { way.knows(writes, on: $0) })
            way.desk.leave()
            switch answer {
            case nil: return .no(.gone)
            case .success(let all)?: return .all(all)
            case .failure(.busy)?: try? await Task.sleep(for: .milliseconds(20))
            case .failure(let no)?: return .no(.not(no.words ?? ProcessLabScriptWords.noAnswerFromTool))
            }
        }
        return .no(.not(ProcessLabScriptWords.noAnswerFromTool))
    }

    /// What one call has written before it failed, each only where its own bytes still lie; also after Stop. Gives how many stay.
    private func putBack(_ written: [(write: ProcessLabScriptWrite, old: [UInt8])], _ way: ProcessLabScriptWay, _ mine: Int) async -> Int {
        var left = 0, from = 0
        for count in Self.parts(written.map(\.write), most: MemoryChange.most, bytes: MemoryChange.mostBytes).map(\.count) {
            let part = Array(written[from..<(from + count)])
            from += count
            // The neighbors of bits are those of then: where they differ the bits are joined with those of now.
            var todo = part.map { (one: $0, there: $0.write.kind.joined($0.write.bytes, over: $0.old)) }
            for _ in 0..<Self.tries where !todo.isEmpty {
                let asked = todo
                let answer = await patiently(way) { await $0.change(asked.map { Self.write($0.one.write, $0.one.old, over: $0.there) }, ProcessLabAct(.script, way)) }
                guard turn == mine, case .success(let all)? = answer else { break }
                todo = []
                for (place, answer) in zip(asked, all) {
                    switch answer {
                    case .written: way.putBack(place.one.write)
                    case .otherBytes(let now) where place.one.write.kind.own(now) == place.one.write.kind.own(place.one.write.bytes): todo.append((place.one, now))
                    default: left += 1
                    }
                }
            }
            left += todo.count
        }
        return left
    }

    private static func write(_ write: ProcessLabScriptWrite, _ bytes: [UInt8], over there: [UInt8]) -> ProcessLabWrite {
        ProcessLabWrite(change: MemoryChange(address: write.address, new: write.kind.joined(bytes, over: there), expected: there), kind: write.kind, show: .usual)
    }

    /// While the windows have all places at the tool it asks again, for two seconds.
    private static let patience = 100
    private func patiently<Value: Sendable>(_ way: ProcessLabScriptWay, _ ask: (ProcessLabSession) async -> Result<Value, MemoryNo>?) async -> Result<Value, MemoryNo>? {
        for _ in 0..<Self.patience {
            await way.desk.enter()
            let answer = await ask(session)
            way.desk.leave()
            guard case .failure(.busy)? = answer else { return answer }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return .failure(.busy)
    }

    private static func parts(_ writes: [ProcessLabScriptWrite], most: Int, bytes: Int) -> [[ProcessLabScriptWrite]] {
        var parts: [[ProcessLabScriptWrite]] = [], room = 0
        for write in writes {
            if let last = parts.last, last.count < most, write.bytes.count <= room { parts[parts.count - 1].append(write) } else {
                parts.append([write])
                room = bytes
            }
            room -= write.bytes.count
        }
        return parts
    }

    private static func meet(_ hold: Hold, _ address: UInt64, _ count: Int) -> Bool {
        hold.address >= address ? hold.address - address < UInt64(count) : address - hold.address < UInt64(hold.kind.size)
    }

    /// All that one run wrote, by a press of the person. A script that still runs is stopped first, and its last answer is waited for.
    func takeBack(_ way: ProcessLabScriptWay, _ done: @escaping @MainActor (ProcessLabBackReport) -> Void) {
        way.stop()
        enqueue { [weak self] in
            // #3597: the tool would put what the run held over the old values.
            await way.goes?.value
            let places = way.old.backs
            self?.putBack(places, lettingGo: []) { report in
                way.areBack(report.places)
                done(report)
            }
        }
    }
    func words(_ report: ProcessLabBackReport) -> String { report.words(kept.locale) }

    // MARK: results

    /// The places are those that the person saw when the value was typed, not what a later search finds.
    /// #3602: `say`: to the tab they are of, also later and by its undo; nil: to the one on screen.
    func change(results addresses: [UInt64], _ kind: ValueType, as own: OwnType? = nil, isHex: Bool, to text: String, say: ((String?) -> Void)? = nil) {
        guard !addresses.isEmpty else { return }
        let box = ProcessLabResultValues(self, session, kept)
        box.sayIt = say
        // #3589: a value of a type of one's own goes its way back.
        let rows = own.map { own in addresses.map { KeptContent(data: KeptData(place: .address($0), kind: .ownType(own))) } }
            ?? addresses.map { KeptContent(data: KeptData(place: .address($0), kind: kind, isHex: isHex)) }
        guard let ids = box.edit({ try? $0.add(rows) }) else {
            return box.say("Select fewer results: \(box.list.limits.rows.formatted(.number.locale(kept.locale))) can be changed at once.")
        }
        results = results.suffix(box.list.limits.steps) + [box]
        change(Set(ids), to: text, locale: kept.locale, in: box, from: box.from)
    }

    // MARK: holding

    /// For all of these rows. nil: let go. #3508: with them go the rows below, where a row says so.
    func hold(_ ids: Set<KeptID>, _ way: KeptHoldWay?, from: ProcessLabChangeFrom = .list, press: ProcessLabPress? = nil) {
        func no(_ text: String?) {
            kept.say(text)
            press?.end(false)
        }
        let above = ids.filter { kept.list[$0] != nil }, ids = above.filter { kept.list[$0]?.data != nil }, option: KeptBelow = way == nil ? .letsGo : .holds
        let below = kept.list.rowsBelow(above, passing: option), all = ids.union(below)
        lost = lost.filter { !all.contains($0.key) }
        guard !all.isEmpty else { return no(KeptTableWords.nothingHeld(above.compactMap { kept.list[$0]?.below }, option)) }
        guard let way else { return letGo(rows: ids, below, press: press) }
        if ids.contains(where: { kept.list[$0]?.data.flatMap { way.way($0.kind) } == nil }) { return no(Self.whyNot(ids.compactMap { kept.list[$0]?.data?.kind })) }
        if ids.contains(where: { kept.list[$0]?.data?.kind.size ?? 0 > MemoryHold.longest }) {
            return no("A value of more than \(MemoryHold.longest.formatted(.number.locale(kept.locale))) bytes cannot be held.")
        }
        guard Set(holds.keys).union(ids).count <= MemoryHold.most else { return no(MemoryNo.tooManyHolds.words) }
        kept.say(nil)
        for id in ids { readOnly[id] = nil }
        pressed.formUnion(all)
        kept.show()
        act { [weak self] isAllowed in
            guard let self else { return }
            defer {
                pressed.subtract(all)
                kept.show()
                if let press { press.end(holds[press.row]?.isOnItsWay == false) }
            }
            let mine = turn
            guard isAllowed else { return }
            let ground = await session.groundThen()
            guard turn == mine, await follow(ids, in: kept), await read(ids, in: kept) else { return }
            let old = ids.compactMap { self.holds[$0]?.number }
            press?.wasHeld = !old.isEmpty
            let again = ids.filter { self.holds[$0] != nil }
            staying.formUnion(again)
            defer { staying.subtract(again) }
            await letGo(old, byPerson: true)
            var rows: [KeptID: ([UInt8], KeptHoldWay)] = [:], isMissing = false
            for id in ids { if case .bytes(let bytes)? = kept.list.state(of: id) { rows[id] = (bytes, way) } else { isMissing = true } }
            let nowhere = ids.compactMap { id -> PlaceFault? in if self.kept.list.way(of: id) != nil, case .nowhere(let fault)? = self.kept.list.address(of: id) { fault } else { nil } }.first
            await start(rows, press == nil ? from : .hotkey, on: ground)
            if isMissing { kept.say("What cannot be read cannot be held." + (nowhere.map { " " + PlaceWords.fault($0) } ?? "")) }
            guard turn == mine else { return }
            // Those below after the row itself, and none below a row that is not held.
            let over = above.filter { self.kept.list[$0]?.isGroup == true || self.holds[$0] != nil }
            await hold(below: kept.list.rowsBelow(over, passing: .holds).filter { all.contains($0) && !ids.contains($0) }, from, press)
        }
    }

    /// #3508: what can be held of these, in their order, as if each box had been pressed. The others are counted in one sentence.
    private func hold(below rows: [KeptID], _ from: ProcessLabChangeFrom, _ press: ProcessLabPress?) async {
        let rows = rows.filter { holds[$0] == nil }
        guard !rows.isEmpty else { return }
        let mine = turn, ground = await session.groundThen()
        guard turn == mine, await follow(Set(rows), in: kept), await read(Set(rows), in: kept) else { return }
        var new: [KeptID: ([UInt8], KeptHoldWay)] = [:], order: [KeptID] = []
        for id in rows where canBeHeld(id) && holds.count + order.count < MemoryHold.most {
            guard case .bytes(let bytes)? = kept.list.state(of: id) else { continue }
            new[id] = (bytes, .still)
            order.append(id)
        }
        await start(new, press == nil ? from : .hotkey, on: ground, order: order)
        press?.below = order.filter { holds[$0] != nil }
        // The tool has said why it took none.
        guard order.allSatisfy({ holds[$0] != nil }), order.count < rows.count else { return }
        kept.say([kept.problem, KeptTableWords.left(rows.count - order.count, of: rows.count, locale: kept.locale)].compactMap { $0 }.joined(separator: " "))
    }

    /// By what is known now: not of too many bytes, and somewhere.
    private func canBeHeld(_ id: KeptID) -> Bool {
        guard let kind = kept.list[id]?.data?.kind, kind.size <= MemoryHold.longest, kept.list.state(of: id) != .cannotBeRead else { return false }
        if let place = readOnly[id], kept.list.address(of: id) == .at(place) { return false }
        return switch kept.list.address(of: id) {
        case .at?, .nowhere(.notFollowed)?: true
        default: false
        }
    }

    /// #3508: the box of a group: how many of the rows below that can be held are held, and how many cannot be. Nil: it has no box.
    func below(_ id: KeptID) -> (held: Int, all: Int, rest: Int)? {
        guard let row = kept.list[id], row.isGroup, !row.below.isDisjoint(with: [.holds, .letsGo]) else { return nil }
        let rows = kept.list.rowsBelow(id, passing: row.below.contains(.holds) ? .holds : .letsGo), held = rows.count { holds[$0] != nil }
        let all = held + (holds.count < MemoryHold.most ? rows.count { holds[$0] == nil && canBeHeld($0) } : 0)
        return (held, all, rows.count - all)
    }

    /// #3508: whether the row is held, and a group when something below it is. Nil: that is not decided at this moment.
    func isHeld(_ id: KeptID) -> Bool? {
        let rows = kept.list[id]?.isGroup == true ? kept.list.rowsBelow(id, passing: .holds, always: true) : [id]
        if rows.contains(where: { pressed.contains($0) || staying.contains($0) || holds[$0]?.isOnItsWay == true }) { return nil }
        return rows.contains { holds[$0] != nil }
    }

    /// Space: lets all of them go when each is held, or else holds them.
    func switchHold(_ ids: Set<KeptID>, from: ProcessLabChangeFrom = .list) {
        var boxes: Set<KeptID> = [], off: Set<KeptID> = []
        for id in ids {
            guard let row = kept.list[id], !row.isGroup || below(id) != nil else { continue }
            boxes.insert(id)
            // #3508: a dash holds the rest, and lets go where holding does not go down.
            let isOn = below(id).map { $0.held > 0 && ($0.held == $0.all || !row.below.contains(.holds)) } ?? (holds[id] != nil)
            if !isOn { off.insert(id) }
        }
        if off.isEmpty, !boxes.isEmpty { hold(boxes, nil) } else { hold(off, .still, from: from) }
    }
    func letAllGo() { letGo(rows: Set(holds.keys)) }

    /// Needs no yes.
    private func letGo(rows ids: Set<KeptID>, _ below: [KeptID] = [], press: ProcessLabPress? = nil) {
        let all = ids.union(below)
        guard !all.isEmpty else {
            press?.end(false)
            return
        }
        pressed.formUnion(all)
        kept.show()
        enqueue { [weak self] in
            guard let self else { return }
            let mine = turn
            // #3508: those below first, the lowest before the others.
            await letGo(below.reversed().compactMap { self.holds[$0]?.number }, byPerson: true)
            guard turn == mine else { return }
            await letGo(ids.compactMap { self.holds[$0]?.number }, byPerson: true)
            pressed.subtract(all)
            kept.show()
            press?.end(true)
        }
    }

    /// `byPerson`: a script whose value it was does not hold it again in its run.
    private func letGo(_ numbers: [UInt32], byPerson: Bool = false) async {
        guard !numbers.isEmpty else { return }
        let mine = turn
        if byPerson { for (id, hold) in holds where numbers.contains(hold.number) { hold.run?.personTook(id, hold.follows != nil, hold.address, hold.kind.size) } }
        await session.letGo(numbers)
        guard turn == mine else { return }
        holds = holds.filter { !numbers.contains($0.value.number) }
    }

    /// As they are held from now on, all or none. `ground`: asked before their bytes were read, so that what comes after it is seen by
    /// `lookAtGround`. `were`: the numbers of those that were let go for a moment only.
    private func start(_ rows: [KeptID: (bytes: [UInt8], way: KeptHoldWay)], _ from: ProcessLabChangeFrom, on ground: ProcessLabGroundThen, _ were: [KeptID: UInt32] = [:], order: [KeptID]? = nil, runs: [KeptID: ProcessLabScriptWay] = [:]) async {
        var new: [ProcessLabHeld] = [], ids: [KeptID] = []
        let mine = turn
        // #3597: the person may hold over what a script holds.
        await letScriptsGo(rows.keys.filter { runs[$0] == nil }.compactMap { id in
            guard let kind = kept.list[id]?.data?.kind, case .at(let address)? = kept.list.address(of: id) else { return nil }
            return (address, kind.size)
        })
        guard turn == mine else { return }
        for id in order ?? Array(rows.keys) {
            guard let row = rows[id], let data = kept.list[id]?.data, case let kind = data.kind, case .at(let address)? = kept.list.address(of: id), let way = row.way.way(kind), row.bytes.count == kind.size else { continue }
            // #3597: nothing comes between this and the question to the tool.
            if let run = runs[id], obstacle(run, mine, []) != nil || whyNotHeld(run, id, address, kind.size) != nil { continue }
            lastNumber &+= 1
            holds[id] = Hold(number: lastNumber, address: address, kind: kind, way: row.way, from: from, bytes: row.bytes, follows: kept.list.way(of: id), root: kept.list.root(of: id), then: KeptGround(ground), run: runs[id])
            new.append(ProcessLabHeld(hold: MemoryHold(id: lastNumber, address: address, bytes: row.bytes, way: way), kind: kind, show: data.show, way: row.way, was: were[id]))
            ids.append(id)
        }
        guard !new.isEmpty else { return }
        let numbers = Set(new.map(\.hold.id)), answer = await session.hold(new, ProcessLabAct(from, ids.first.flatMap { runs[$0] }))
        guard turn == mine, let answer else { return }
        for id in ids where holds[id].map({ numbers.contains($0.number) }) == true {
            if case .success = answer { holds[id]?.isOnItsWay = false } else { holds[id] = nil }
        }
        if case .failure(let no) = answer, runs.isEmpty { kept.say(no.words) }
        listChanged()
        kept.show()
        kept.heldChanged()
    }

    /// A typed value for a held row is the held one from now on. One that was not written leaves the row held as it was.
    private func holdAgain(_ before: [KeptID: Hold], _ plan: KeptPlan, _ answers: [KeptID: KeptAnswer], goesOn: Bool) async {
        guard !before.isEmpty, session.changing == .yes else { return }
        var rows: [KeptID: ([UInt8], KeptHoldWay)] = [:]
        for write in plan.writes {
            guard let hold = before[write.row] else { continue }
            var known: [UInt8]? = if case .bytes(let now)? = kept.list.state(of: write.row) { now } else { nil }
            // #3488: a row that moved has no value until it is read again. It is held where it leads now.
            if known == nil, hold.follows != nil, kept.list.way(of: write.row) == hold.follows {
                if case .done? = answers[write.row], write.bytes.count == write.kind.size { known = write.bytes } else { known = hold.bytes }
            }
            guard let now = known else { continue }
            switch answers[write.row] {
            case .missed(.nothingThere)?: lost[write.row] = .nothingThere
            case .missed(.readOnly)?: (lost[write.row], readOnly[write.row]) = (.readOnly, write.address)
            case .missed(.cannotBeRead)?: lost[write.row] = .cannotBeRead
            case .missed(.otherLibrary)?: lost[write.row] = .otherLibrary
            case .missed(.nowhere(let fault))?: lost[write.row] = .nowhere(fault)
            case .missed(.leadsElsewhere)?: rows[write.row] = (hold.bytes, hold.way)
            default: rows[write.row] = (now, hold.way)
            }
        }
        if rows.isEmpty { return }
        let mine = turn, ground = ProcessLabGroundThen()
        ground.map = await session.ground()
        guard turn == mine, session.changing == .yes else { return }
        await start(grounded(rows, as: before, ground, goesOn: goesOn), as: before, on: ground)
    }

    // MARK: what is loaded where a value is held (#3547)

    /// Those that may be held again with what was held: where the same is known to be loaded. The others stay let go and say why.
    /// #3594: `goesOn`: also where nobody knew it when it began. `start` then keeps what is known now.
    private func grounded(_ rows: [KeptID: (bytes: [UInt8], way: KeptHoldWay)], as before: [KeptID: Hold], _ ground: ProcessLabGroundThen, says: Bool = true, goesOn: Bool = false) -> [KeptID: (bytes: [UInt8], way: KeptHoldWay)] {
        var why: KeptMiss?
        let same = rows.filter { id, _ in
            guard let hold = before[id], let miss = hold.miss(ground.at, here: kept.list.address(of: id) == .at(hold.address), goesOn: goesOn) else { return true }
            (lost[id], why) = (miss, hold.run == nil ? miss : why)
            return false
        }
        if says, let why { sayLost(why) }
        return same
    }

    /// Whether the clock of the kept list has to run though nobody sees the list: the tool goes on writing.
    var needsClock: Bool { !led.isEmpty || session.groundOf != nil && !holds.isEmpty }

    /// With each turn of that clock: one short question while the list of libraries stays the same, never two at once, none while nothing
    /// is held. What is held where another library is loaded now, or nobody knows, is let go, and nothing holds it again by itself.
    func lookAtGround() {
        let some = holds.filter { !$0.value.isOnItsWay && !moving.contains($0.value.number) }, mine = turn
        guard session.groundOf != nil, !some.isEmpty, looking != mine else { return }
        looking = mine
        Task { [weak self] in
            guard let self else { return }
            var now = await session.ground()
            // A list that was read while the program changed it is read once more.
            if turn == mine, some.values.contains(where: { $0.isGrounded && $0.miss(now) == .libraryUnknown }) { now = await session.ground() }
            guard turn == mine else { return }
            looking = nil
            await letGo(some, where: now)
        }
    }

    private func letGo(_ some: [KeptID: Hold], where now: @escaping ProcessLabGround.Map) async {
        var numbers: [UInt32] = [], said: KeptMiss?
        for (id, hold) in some where holds[id]?.number == hold.number && !moving.contains(hold.number) {
            guard hold.isGrounded else {
                // It began before anybody could tell.
                let then = ProcessLabGroundThen()
                then.map = now
                holds[id]?.then = KeptGround(then)
                continue
            }
            guard let why = hold.miss(now) else { continue }
            (holds[id], lost[id], said) = (nil, hold.hasRow ? why : nil, hold.run == nil ? why : said)
            numbers.append(hold.number)
        }
        guard !numbers.isEmpty else { return }
        if let said { sayLost(said) }
        kept.show()
        // Not behind the acts that wait: the tool writes until it hears this.
        await session.letGo(numbers)
    }

    /// #3503: each goes on as the act it came from.
    private func start(_ rows: [KeptID: (bytes: [UInt8], way: KeptHoldWay)], as before: [KeptID: Hold], on ground: ProcessLabGroundThen) async {
        let mine = turn
        // #3597: those of scripts first: where the person holds too, a script does not.
        for (from, part) in Dictionary(grouping: rows, by: { before[$0.key]?.from ?? .list }).sorted(by: { $0.key == .script && $1.key != .script }) {
            // #3625: a script goes on at another address as it began: there it has written nothing yet.
            let moved = part.filter { id, _ in before[id].map { $0.run != nil && kept.list.address(of: id) != .at($0.address) } == true }.sorted { (before[$0.key]?.number ?? 0) < (before[$1.key]?.number ?? 0) }
            await start(Dictionary(uniqueKeysWithValues: part.filter { row in !moved.contains { $0.key == row.key } }.map { ($0.key, $0.value) }), from, on: ground, before.mapValues(\.number), runs: from == .script ? before.compactMapValues(\.run) : [:])
            for (id, row) in moved {
                guard turn == mine else { return }
                if let hold = before[id], let run = hold.run { await goOn(id, hold, run, with: row.bytes, on: ground) }
            }
            guard turn == mine else { return }
        }
    }

    /// #3625: a value that a script holds stands at another address by now. It is written there first, as in `hold(by:)`: so the old bytes of that
    /// place are in the way back too, and the limits of the run count it. What the place before has in the way back stays there.
    private func goOn(_ id: KeptID, _ hold: Hold, _ way: ProcessLabScriptWay, with bytes: [UInt8], on ground: ProcessLabGroundThen) async {
        let mine = turn, kind = hold.kind, follows = kept.list.way(of: id), root = kept.list.root(of: id)
        guard kept.list[id]?.data?.kind == kind, case .at(let address)? = kept.list.address(of: id), bytes.count == kind.size,
              obstacle(way, mine, []) == nil, whyNotHeld(way, id, address, kind.size) == nil else { return }
        let (wrote, written) = await write([ProcessLabScriptWrite(address: address, bytes: bytes, kind: kind)], way, mine)
        guard turn == mine else { return }
        if wrote == .done {
            // While it was written the row can have become another one. Where its pointers lead, `followed` looks.
            if kept.list[id]?.data?.kind == kind, kept.list.way(of: id) == follows, follows != nil || kept.list.address(of: id) == .at(address) {
                let new = Hold(number: 0, address: address, kind: kind, way: hold.way, from: hold.from, bytes: bytes, follows: follows, root: root, then: KeptGround(ground), run: way)
                let no = await begin(id, new, way, mine)
                guard turn == mine else { return }
                if no == nil {
                    listChanged()
                    return kept.heldChanged()
                }
            }
            _ = await putBack(written, way, mine)
        }
        // After Stop, or without the yes, nothing was lost: it ended.
        guard turn == mine, obstacle(way, mine, []) == nil, kept.list[id] != nil, holds[id] == nil else { return }
        lost[id] = .notWrittenThere
    }

    /// Rows that went, or are another kind or at another place by now, also those of a list that was opened: what was held for
    /// them is let go. No row comes with a hold.
    func listChanged() {
        lost = lost.filter { kept.list[$0.key] != nil }
        let gone = holds.filter { id, hold in
            // #3488: with the same pointers in its way `followed` sees to it.
            hold.hasRow && !hold.isOnItsWay && !moving.contains(hold.number) && (kept.list[id]?.data?.kind != hold.kind || (hold.follows == nil || kept.list.way(of: id) != hold.follows) && kept.list.address(of: id) != .at(hold.address))
        }
        guard !gone.isEmpty else { return }
        // By their numbers: the row may be held anew until it is their turn.
        enqueue { [weak self] in
            await self?.letGo(gone.values.map(\.number), byPerson: true)
            self?.kept.show()
        }
    }

    /// #3508: an act that puts rows at other addresses. What is held there is let go at the old one first, and then held anew at the new one
    /// with what lies there: the old place was the wrong one, so nothing from it is written.
    func rowsMove(_ act: () -> Bool) -> Bool {
        // #3527: also one that the tool has not said yes to yet: it goes on at the new place.
        let before = holds.filter { !moving.contains($0.value.number) }, numbers = Set(before.values.map(\.number))
        moving.formUnion(numbers)
        let isDone = act()
        moving.subtract(numbers)
        guard isDone else { return false }
        let moved = before.filter { id, hold in
            kept.list[id]?.data?.kind == hold.kind && (kept.list.way(of: id) != hold.follows || hold.follows == nil && kept.list.address(of: id) != .at(hold.address))
        }
        guard !moved.isEmpty else { return true }
        moving.formUnion(moved.values.map(\.number))
        staying.formUnion(moved.keys)
        enqueue { [weak self] in await self?.holdElsewhere(moved) }
        return true
    }

    private func holdElsewhere(_ all: [KeptID: Hold]) async {
        let mine = turn, here = all.filter { holds[$0.key]?.number == $0.value.number }, ids = Set(here.keys)
        moving.subtract(all.values.map(\.number))
        defer {
            staying.subtract(all.keys)
            kept.show()
        }
        await letGo(here.values.map(\.number))
        let ground = await session.groundThen()
        // #3527: a row that was moved on meanwhile has no value yet, and is read where it is now.
        for _ in 0..<Self.tries {
            guard turn == mine, session.changing == .yes, await follow(ids, in: kept), await read(ids, in: kept) else { return }
            if !ids.contains(where: { kept.list.state(of: $0) == .notRead }) { break }
        }
        var rows: [KeptID: ([UInt8], KeptHoldWay)] = [:], why: KeptMiss?
        for (id, hold) in here where holds[id] == nil && kept.list[id]?.data?.kind == hold.kind {
            if case .bytes(let bytes)? = kept.list.state(of: id) { rows[id] = (bytes, hold.way) } else {
                let miss: KeptMiss = if case .nowhere(let fault)? = kept.list.address(of: id) { .nowhere(fault) } else { .cannotBeRead }
                (lost[id], why) = (miss, hold.run == nil ? miss : why)
            }
        }
        if let why { sayLost(why) }
        await start(rows, as: all, on: ground)
    }

    /// #3488: rows whose pointers have to be followed as long as they are held.
    var led: [KeptID] { holds.filter { $0.value.follows != nil }.map(\.key) }

    /// #3488: the pointers were followed. The tool holds an address, so a held row that leads to another one is let go there first and
    /// then held anew, and one that leads nowhere is let go. `isAll`: nothing is left to follow in this round.
    func followed(isAll: Bool) {
        let moved = holds.filter { id, hold in
            guard let way = hold.follows, !hold.isOnItsWay, !moving.contains(hold.number), kept.list.way(of: id) == way else { return false }
            return switch kept.list.address(of: id) {
            case .at(let now)?: now != hold.address
            case .nowhere(.notFollowed)?: isAll
            case .nowhere?: true
            case nil: false
            }
        }
        guard !moved.isEmpty else { return }
        moving.formUnion(moved.values.map(\.number))
        enqueue { [weak self] in await self?.move(moved) }
    }

    private func move(_ all: [KeptID: Hold]) async {
        let mine = turn, old = all.filter { holds[$0.key]?.number == $0.value.number }
        moving.subtract(all.values.map(\.number))
        guard !old.isEmpty else { return }
        staying.formUnion(old.keys)
        defer {
            staying.subtract(old.keys)
            kept.show()
        }
        await letGo(old.values.map(\.number))
        guard turn == mine, session.changing == .yes else { return }
        let ground = ProcessLabGroundThen()
        ground.map = await session.ground()
        guard turn == mine, session.changing == .yes, await follow(Set(old.keys), in: kept) else { return }
        var rows: [KeptID: ([UInt8], KeptHoldWay)] = [:], broken: PlaceFault?
        for (id, hold) in old where holds[id] == nil && kept.list[id]?.data?.kind == hold.kind && kept.list.way(of: id) == hold.follows {
            switch kept.list.address(of: id) {
            case .at?: rows[id] = (hold.bytes, hold.way)
            case .nowhere(let fault)?: (lost[id], broken) = (.nowhere(fault), hold.run == nil ? fault : broken)
            case nil: break
            }
        }
        if let broken { sayLost(.nowhere(broken)) }
        // #3547: pointers that are read out of another library lead anywhere.
        await start(grounded(rows, as: old, ground, goesOn: true), as: old, on: ground)
        kept.show()
    }

    private func sayLost(_ why: KeptMiss) {
        kept.say(lost.count == 1 ? "1 value is not held any more. " + KeptWords.lost(why) : "\(lost.count) values are not held any more.")
    }

    /// By the word of the tool.
    private func lost(_ number: UInt32, _ why: MemoryObstacle) {
        guard let (id, hold) = holds.first(where: { $0.value.number == number }) else { return }
        if why == .protected { readOnly[id] = hold.address }
        (holds[id], lost[id]) = (nil, hold.hasRow ? Self.miss(why) : nil)
        // #3597: what a script loses is marked in its row, and the line of the list stays as it is.
        if hold.run == nil { sayLost(Self.miss(why)) } else { kept.show() }
    }
}

/// #3450: one press of a hotkey, from its keys down until they are let go.
@MainActor
final class ProcessLabPress {
    let row: KeptID, isHold: Bool
    /// What lay there before. #3508: of the rows below too, where the value went to them.
    /// #3535: `new` is what the press wrote, `then` what was loaded there.
    struct Back { let row: KeptID, address: UInt64, old: [UInt8], new: [UInt8], then: ProcessLabGroundThen, kind: KeptKind, follows: Bool }
    /// Empty: nothing was written.
    var backs: [Back] = []
    var step: (number: Int?, link: AnyObject?)?
    var wasHeld = false
    /// #3508: rows below that are held since this press.
    var below: [KeptID] = []
    /// Hears once whether it was done. Never when the program goes first.
    private var onEnd: ((Bool) -> Void)?

    init(_ row: KeptID, isHold: Bool, onEnd: @escaping (Bool) -> Void) { (self.row, self.isHold, self.onEnd) = (row, isHold, onEnd) }
    func end(_ isDone: Bool) {
        onEnd?(isDone)
        onEnd = nil
    }
}

/// #3434: the values of one change of results, with an undo of its own.
@MainActor
final class ProcessLabResultValues: ProcessLabWritten {
    private(set) var list = KeptList()
    private(set) lazy var steps = KeptUndoSteps(locale: kept?.locale ?? .current, has: { [weak self] in ($0 ? self?.list.undoAct : self?.list.redoAct)?.kind == .value },
                                                go: { [weak self] back, done in
        guard let self, let hand else { return done(false) }
        hand.goBack(self, back, done)
    })
    private weak var hand: ProcessLabHand?, session: ProcessLabSession?, kept: KeptTableModel?

    init(_ hand: ProcessLabHand, _ session: ProcessLabSession, _ kept: KeptTableModel) {
        (self.hand, self.session, self.kept) = (hand, session, kept)
        steps.manager = { [weak kept] in kept?.undoManager() }
    }
    func edit<T>(_ body: (inout KeptList) -> T) -> T { body(&list) }
    var sayIt: ((String?) -> Void)?
    func say(_ text: String?) { if let sayIt { sayIt(text) } else { hand?.sayOfResults(text) } }
    func show() { hand?.onResults() }
    func wrote(_ values: [UInt64: [UInt8]]) { session?.wrote(values) }
    var from: ProcessLabChangeFrom { .results }
}

extension ProcessLabWritten {
    fileprivate func address(of id: KeptID) -> UInt64? { if case .at(let address)? = list.address(of: id) { address } else { nil } }
}
