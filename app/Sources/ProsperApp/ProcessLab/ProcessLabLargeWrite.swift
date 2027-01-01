import Combine
import Foundation
import ProcessMemoryCore
import ProsperEngineKernel

/// #3532: where new bytes come from.
enum ProcessLabNewBytes: Sendable, PointerMapPrivate {
    case file(SavedMemoryFile, part: Int)
    /// These, again and again from the start. Never empty.
    case again([UInt8])

    /// All of them, or a fault.
    func bytes(from offset: UInt64, count: Int) throws(SavedMemoryFault) -> [UInt8] {
        switch self {
        case .file(let file, let part):
            let bytes = try file.bytes(part: part, from: offset, count: count)
            guard bytes.count == count else { throw .cutShort }
            return bytes
        case .again(let one):
            guard !one.isEmpty else { throw .noBytes }
            let first = Int(offset % UInt64(one.count))
            return (0..<count).map { one[(first + $0) % one.count] }
        }
    }
}

/// #3532: one range of the open program, and what it would get.
struct ProcessLabTarget: Sendable, PointerMapPrivate {
    let id: Int, range: ClosedRange<UInt64>, new: ProcessLabNewBytes
    /// Counted from the first byte, in order: these stay as they are.
    var skips: [Range<UInt64>] = []
    /// false: it is looked at, and not written.
    var isWanted = true

    /// The addresses that get a byte.
    var stretches: [ClosedRange<UInt64>] {
        var all: [ClosedRange<UInt64>] = [], at: UInt64 = 0
        let start = range.lowerBound, last = range.upperBound - range.lowerBound
        for skip in skips {
            if skip.lowerBound > at { all.append(start + at...start + (skip.lowerBound - 1)) }
            at = skip.upperBound
        }
        if at <= last { all.append(start + at...range.upperBound) }
        return all
    }
}

/// #3532: many bytes at once into the opened program: what differs is shown, then written over exactly the bytes that were shown, all of it
/// or nothing. Loading a file and filling a range are made of it. Only a press in the lab's own windows makes one; it writes by
/// `ProcessLabSession.change` alone, as everything does, so it needs the yes and stands in the list of changes.
@MainActor
class ProcessLabLargeWrite: ObservableObject {
    enum Phase: Equatable { case form, working, puttingBack, done }
    struct Found: PointerMapPrivate {
        var differs: UInt64 = 0
        /// What the list of changes needs for it.
        var cost = 0
        var changes: [MemoryChange] = []
        /// Why it cannot be written after all.
        var wrong: String?
    }
    /// What one question told.
    struct Step: Sendable, PointerMapPrivate { var changes: [MemoryChange] = [], differs: UInt64 = 0, unreadable: UInt64? }

    static let needsRight = "Allow changing first: this writes into the program."
    static let gone = "The program is no longer open."
    /// #3594
    static let noFile = "The disk with the file does not answer. Close the lab to end it; nothing was written."
    var noAnswerWords: String { isChecking ? Self.noFile : Self.noAnswer }
    static let noAnswer = "The program's helper does not answer. Close the lab to end it; some bytes may stay changed."
    static let goesOn = "The program goes on meanwhile. When it changes one of these bytes before it is written, all of it is put back. Paused, it cannot."
    static let standsStill = "The program is paused: it changes nothing meanwhile."
    static let waits = "Waits until the search is over."
    static let same = "All of these bytes lie there already."
    static let list = "\u{201C}What You Changed\u{201D}"
    /// Bytes of one line of the list. Short, so that a byte the program changes later keeps only its neighbors from being put back.
    nonisolated static let longest = 1_024
    nonisolated static let tries = 3

    /// Why nothing may be written now; nil: it may.
    static func whyNot(_ session: ProcessLabSession) -> String? {
        guard session.state == .open else { return gone }
        return session.changing == .yes ? nil : needsRight
    }

    let session: ProcessLabSession, locale: Locale
    /// Cleaned.
    let program: String
    @Published private(set) var phase = Phase.form
    /// All that is to be written was compared.
    @Published private(set) var isCompared = false
    /// More than the list of changes could give back.
    @Published private(set) var isTooMuch = false
    @Published private(set) var looked: UInt64 = 0
    @Published private(set) var isWaiting = false
    @Published private(set) var isPaused: Bool
    @Published private(set) var mayChange: Bool
    @Published private(set) var isOpen: Bool
    /// The new bytes could not be read.
    @Published private(set) var fault: String?
    @Published private(set) var done: UInt64 = 0
    @Published private(set) var all: UInt64 = 0
    @Published private(set) var result = ""
    /// #3575: it is to end, and the tool has not answered for `ProcessLabSession.patience`: the lab may be closed. An answer takes it back.
    @Published private(set) var isStuck = false
    private(set) var found: [Int: Found] = [:]
    /// nil: they are not known yet.
    private(set) var regions: ByteRegions?

    var close: () -> Void = {}
    var announce: (String) -> Void = { _ in }
    /// Something of it is on screen. Covered, it reads nothing more.
    var isVisible = true { didSet { goOn() } }

    let choice: ProcessLabChoice?, source: (any ProcessLabBytesMemory)?, libraries: () -> PlaceLibraries?
    private weak var hand: ProcessLabHand?
    private var targets: [ProcessLabTarget] = [], watches: Set<AnyCancellable> = []
    /// Goes up when another comparison begins, or none counts any more.
    private var turn = 0
    private var comparing: Task<Void, Never>?, looking: Task<Void, Never>?, work: Task<Void, Never>?, waiter: CheckedContinuation<Void, Never>?
    private var isStopping = false, isLeft = false
    /// #3575: a question of the write is at the tool; and what waits for its answer.
    private var isAsking = false, alarm: AnyObject?
    /// #3594: what is asked is the file, before the first byte.
    private var isChecking = false

    init(_ session: ProcessLabSession, hand: ProcessLabHand?, libraries: @escaping () -> PlaceLibraries?, source: (ProcessLabSession) -> (any ProcessLabBytesMemory)?) {
        (self.session, self.hand, self.libraries, choice, locale) = (session, hand, libraries, session.program, session.locale)
        // Held: after another program was opened it still leads to this one only, and that one is over.
        (self.source, isOpen, isPaused, mayChange) = (source(session), session.state == .open, session.pause.isPaused, session.changing == .yes)
        let name = OutsideText.shown(session.program?.name ?? "", max: 120)
        program = name.isEmpty ? "Without a name" : name
        // Told at once, before another program can be there: nothing is written into that one.
        session.$state.removeDuplicates().sink { [weak self] in if $0 != .open { self?.ended() } }.store(in: &watches)
        // Told a moment before it stands there.
        session.objectWillChange.sink { [weak self] in DispatchQueue.main.async { [weak self] in self?.look() } }.store(in: &watches)
    }

    // MARK: for what is made of it

    /// The regions are known, or the program was paused: what is to be compared may be something else now.
    func refresh() {}
    /// Return, with `canWrite`.
    func start() {}
    /// What the press would do beside the bytes: nil: all is well.
    var wrong: String? { nil }

    func begin() {
        looking = Task { [weak self, source] in
            let found = await ByteViewModel.away { await source?.regions() }
            guard let self, !Task.isCancelled, isOpen else { return }
            guard let found else { return ended() }
            regions = found
            refresh()
        }
    }

    func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }
    func number(_ count: UInt64) -> String { count.formatted(.number.locale(locale)) }
    func bytes(_ count: UInt64) -> String { count == 1 ? "1 byte" : "\(number(count)) bytes" }
    func held(_ range: ClosedRange<UInt64>) -> String? { hand?.heldWords(in: range) }
    var moment: String { isPaused ? Self.standsStill : Self.goesOn }
    var tooMuch: String { "This changes too much at once. Prosper writes only what it can also put back: \(size(UInt64(ProcessLabChanges.mostOfAct))) at most in one go." }

    /// Of all that is to be written.
    var differs: UInt64 { targets.reduce(0) { $0 + ($1.isWanted ? usable($1.id)?.differs ?? 0 : 0) } }
    private func usable(_ id: Int) -> Found? { found[id].flatMap { $0.wrong == nil ? $0 : nil } }
    var canWrite: Bool { phase == .form && isOpen && mayChange && session.changing == .yes && isCompared && !session.isEnding && !isTooMuch && fault == nil && wrong == nil && differs > 0 }

    /// Why this stretch cannot be written, as far as the list of the regions knows it. `crosses`: it may go on in the region behind its own.
    static func refusal(_ stretch: ClosedRange<UInt64>, _ regions: ByteRegions, crosses: Bool) -> String? {
        var at = stretch.lowerBound
        while true {
            guard let region = regions.region(at: at) else {
                return regions.isWhole ? "There is no memory at \(ProcessLabFiles.hex(at))." : "Prosper does not know whether there is memory at \(ProcessLabFiles.hex(at))."
            }
            guard region.protection & 2 != 0 else { return "The memory at \(ProcessLabFiles.hex(at)) cannot be written." }
            let last = ProcessLabRegion.last(region.memory.start, region.memory.size)
            guard last < stretch.upperBound else { return nil }
            guard crosses, regions.region(at: last + 1) != nil else { return "It goes past the end of its region at \(ProcessLabFiles.hex(last))." }
            at = last + 1
        }
    }

    // MARK: what differs

    /// Those that are to be written come first; what was compared before does not count any more.
    func compare(_ new: [ProcessLabTarget]) {
        turn += 1
        comparing?.cancel()
        goOn()
        guard phase == .form else { return }
        (targets, found, isCompared, isTooMuch, fault, looked, isWaiting) = (new.filter(\.isWanted) + new.filter { !$0.isWanted }, [:], false, false, nil, 0, false)
        guard isOpen, let source, !targets.isEmpty else { return }
        let mine = turn
        comparing = Task { [weak self, targets] in await self?.run(targets, source, mine) }
    }

    private func run(_ targets: [ProcessLabTarget], _ source: any ProcessLabBytesMemory, _ mine: Int) async {
        for target in targets {
            if !target.isWanted, !isCompared { isCompared = true }
            var now = Found()
            let wasTooMuch = isTooMuch
            search: for stretch in target.stretches {
                var at = stretch.lowerBound
                while true {
                    // Both would wait for the same memory; and nothing is read for nobody.
                    while isSearching || !isVisible, turn == mine {
                        if !isWaiting { isWaiting = true }
                        await withCheckedContinuation { waiter = $0 }
                    }
                    guard turn == mine else { return }
                    if isWaiting { isWaiting = false }
                    let last = min(stretch.upperBound, at | UInt64(ProgramToolSource.mostBytes - 1)), part = at...last
                    let step = await ByteViewModel.away { await Self.step(part, target, source) }
                    guard turn == mine else { return }
                    switch step {
                    case nil: return ended()
                    case .failure(let why)?:
                        fault = SavedMemoryWords.fault(why)
                        return
                    case .success(let step)?:
                        if let bad = step.unreadable {
                            now = Found(wrong: "The bytes at \(ProcessLabFiles.hex(bad)) cannot be read now, so they are not written.")
                            // #3571: what cannot be written does not count.
                            if isTooMuch != wasTooMuch { isTooMuch = wasTooMuch }
                            break search
                        }
                        now.differs += step.differs
                        if target.isWanted { take(step.changes, &now) }
                    }
                    looked += last - at + 1
                    guard last < stretch.upperBound else { break }
                    at = last + 1
                }
            }
            objectWillChange.send()
            found[target.id] = now
            // None of them is written, so none is kept.
            if isTooMuch { for id in found.keys { found[id]?.changes = [] } }
        }
        isCompared = true
    }

    private func take(_ new: [MemoryChange], _ now: inout Found) {
        guard !isTooMuch else { return }
        now.cost += new.reduce(0) { $0 + max($1.new.count, ProcessLabChanges.least) }
        now.changes += new
        guard found.values.reduce(now.cost, { $0 + $1.cost }) > ProcessLabChanges.mostOfAct else { return }
        // The others keep theirs: this one may still prove unreadable.
        isTooMuch = true
        now.changes = []
    }

    /// One question. nil: the program is gone.
    nonisolated static func step(_ part: ClosedRange<UInt64>, _ target: ProcessLabTarget, _ source: any ProcessLabBytesMemory) async -> Result<Step, SavedMemoryFault>? {
        let spots = ProcessLabBytesSource.spots(part, page: 4_096)
        guard !Task.isCancelled, let values = await source.values(spots), values.count == spots.count else { return nil }
        let new: [UInt8]
        do throws(SavedMemoryFault) { new = try target.new.bytes(from: part.lowerBound - target.range.lowerBound, count: Int(part.upperBound - part.lowerBound) + 1) } catch { return .failure(error) }
        var step = Step(), at = 0
        for (spot, value) in zip(spots, values) {
            guard let value, value.count == spot.count else {
                step.unreadable = spot.address
                return .success(step)
            }
            let fresh = Array(new[at..<at + spot.count])
            at += spot.count
            for span in spans(value, fresh) {
                let change = MemoryChange(address: spot.address + UInt64(span.lowerBound), new: Array(fresh[span]), expected: Array(value[span]))
                step.differs += differing(change.new, change.expected)
                step.changes.append(change)
            }
        }
        return .success(step)
    }

    /// Where the two differ. What lies near is one: for the list of changes that costs no more than two.
    nonisolated static func spans(_ old: [UInt8], _ new: [UInt8]) -> [Range<Int>] {
        guard old.count == new.count, old != new else { return [] }
        var all: [Range<Int>] = [], first = -1, last = -1
        old.withUnsafeBufferPointer { old in
            new.withUnsafeBufferPointer { new in
                for at in 0..<old.count where old[at] != new[at] {
                    if first >= 0, at - last <= ProcessLabChanges.least, at - first < longest { last = at; continue }
                    if first >= 0 { all.append(first..<last + 1) }
                    (first, last) = (at, at)
                }
            }
        }
        if first >= 0 { all.append(first..<last + 1) }
        return all
    }
    nonisolated static func differing(_ one: [UInt8], _ other: [UInt8]) -> UInt64 {
        guard one.count == other.count else { return 0 }
        return one.withUnsafeBufferPointer { one in
            other.withUnsafeBufferPointer { other in
                var count: UInt64 = 0
                for at in 0..<one.count where one[at] != other[at] { count += 1 }
                return count
            }
        }
    }

    // MARK: the write

    /// - Parameter check: off the main thread, before the first byte: why nothing is written after all.
    func write(_ from: ProcessLabChangeFrom, check: (@Sendable () -> String?)? = nil) {
        guard canWrite else { return }
        let changes = targets.filter(\.isWanted).flatMap { usable($0.id)?.changes ?? [] }
        let held = targets.filter(\.isWanted).compactMap { self.held($0.range) }.first
        turn += 1
        comparing?.cancel()
        goOn()
        (all, done, phase, isStopping) = (differs, 0, .working, false)
        session.writeBegins(self) { [weak self] in self?.cancel() }
        // It holds this until the end, also when the sheet is gone: what it began it ends.
        work = Task { await self.carryOut(changes, from, held, check) }
    }

    /// As many as one question may have.
    static func parts(_ changes: [MemoryChange]) -> [[MemoryChange]] {
        var parts: [[MemoryChange]] = [], bytes = 0
        for change in changes {
            if let last = parts.last, last.count < MemoryChange.most, change.new.count <= MemoryChange.mostBytes - bytes {
                parts[parts.count - 1].append(change)
                bytes += change.new.count
            } else {
                parts.append([change])
                bytes = change.new.count
            }
        }
        return parts
    }

    private func carryOut(_ changes: [MemoryChange], _ from: ProcessLabChangeFrom, _ held: String?, _ check: (@Sendable () -> String?)?) async {
        if let check, let why = await ask(check) { return finish(why + " Nothing was written.") }
        let act = ProcessLabAct(from)
        var written: [MemoryChange] = [], unsure: UInt64 = 0, stop: String?
        for part in Self.parts(changes) {
            // #3597: what a script holds there would come back over the new bytes. For each part: it may hold anew while the others are written.
            await hand?.letScriptsGo(part.map { ($0.address, $0.new.count) })
            guard isOpen else { return finish(lost(written)) }
            if isStopping { stop = "Cancelled."; break }
            guard let answer = await change(part, act) else { return finish(lost(written, asked: part)) }
            switch answer {
            case .failure(let no): stop = no == .onlyReading ? "Changing is not allowed any more." : no.words ?? "Prosper could not write."
            case .success(let answers):
                for (change, answer) in zip(part, answers) {
                    let place = ProcessLabFiles.hex(change.address)
                    switch answer {
                    case .written: written.append(change)
                    // It was written, and is put back with the others.
                    case .notConfirmed:
                        written.append(change)
                        unsure += Self.differing(change.new, change.expected)
                    case .otherBytes: stop = stop ?? "The program has changed the bytes at \(place) meanwhile."
                    case .notWritable(let why): stop = stop ?? "The bytes at \(place) were not written. " + KeptWords.miss(ProcessLabHand.miss(why))
                    }
                }
                done = Self.sum(written)
            }
            if stop != nil { break }
        }
        // #3571: also when it was ended while the last of them was written.
        if stop == nil, isStopping { stop = "Cancelled." }
        guard let stop else {
            let doubt = unsure == 0 ? nil : "\(bytes(unsure)) of them \(unsure == 1 ? "is" : "are") not confirmed: something else lay there when Prosper looked again."
            return finish(["\(from.title). \(bytes(done)) \(done == 1 ? "was" : "were") different and \(done == 1 ? "was" : "were") written.", doubt, held].compactMap { $0 }.joined(separator: " "))
        }
        guard !written.isEmpty else { return finish(stop + " Nothing was written.") }
        phase = .puttingBack
        guard let words = await putBack(written) else { return finish(Self.gone + " Not all of the \(bytes(Self.sum(written))) written by then \(Self.sum(written) == 1 ? "was" : "were") put back.") }
        finish("\(stop) \(words)")
    }

    private static func sum(_ changes: [MemoryChange]) -> UInt64 { changes.reduce(0) { $0 + differing($1.new, $1.expected) } }
    /// - Parameter asked: its answer never came, so nobody knows whether it was written.
    private func lost(_ written: [MemoryChange], asked: [MemoryChange] = []) -> String {
        guard asked.isEmpty else {
            return Self.gone + (written.isEmpty ? "" : " \(bytes(Self.sum(written))) had been written by then.") + " Prosper does not know whether the next \(bytes(Self.sum(asked))) \(Self.sum(asked) == 1 ? "was" : "were") written too. Nothing was put back."
        }
        return lostAll(written)
    }
    private func lostAll(_ written: [MemoryChange]) -> String {
        Self.gone + (written.isEmpty ? " Nothing was written." : " \(bytes(Self.sum(written))) had been written by then and \(Self.sum(written) == 1 ? "was" : "were") not put back.")
    }

    /// #3594: its disk may hang as the tool may.
    private func ask(_ check: @escaping @Sendable () -> String?) async -> String? {
        (isAsking, isChecking) = (true, true)
        wait()
        defer {
            answered()
            isChecking = false
        }
        return await ByteViewModel.away(check)
    }

    private func change(_ part: [MemoryChange], _ act: ProcessLabAct) async -> Result<[MemoryChanged], MemoryNo>? {
        isAsking = true
        wait()
        defer { answered() }
        return await session.change(part.compactMap { change in
            KeptLength(change.new.count).map { ProcessLabWrite(change: change, kind: .bytes($0), show: .usual) }
        }, act)
    }

    /// #3575: only while it is to end: before that Cancel is the way out. Where the program is closed or changed, the session itself waits no longer.
    private func wait() {
        guard isAsking, isStopping || phase == .puttingBack, isOpen, !isLeft, !session.isEnding else { return }
        alarm = session.afterPatience { [weak self] in
            guard let self, isAsking, isOpen else { return }
            (alarm, isStuck) = (nil, true)
            announce(noAnswerWords)
        }
    }
    private func answered() {
        (isAsking, alarm) = (false, nil)
        if isStuck { isStuck = false }
    }

    /// What was written by now, the last first, and only where our bytes still lie. nil: the program is gone.
    private func putBack(_ written: [MemoryChange]) async -> String? {
        let act = ProcessLabAct(.undo), all = Self.sum(written)
        var back: UInt64 = 0, stuck: UInt64 = 0, others: [UInt64] = []
        for part in Self.parts(written.reversed()) {
            var todo = part.map { (change: $0, way: MemoryChange(address: $0.address, new: $0.expected, expected: $0.new)) }
            for round in 1...Self.tries where !todo.isEmpty {
                guard isOpen, let answer = await change(todo.map(\.way), act) else { return nil }
                guard case .success(let answers) = answer else {
                    stuck += todo.reduce(0) { $0 + Self.differing($1.way.new, $1.way.expected) }
                    break
                }
                var again: [(change: MemoryChange, way: MemoryChange)] = []
                for (one, answer) in zip(todo, answers) {
                    switch answer {
                    case .written: back += Self.differing(one.way.new, one.way.expected)
                    case .notConfirmed: others.append(one.change.address)
                    case .notWritable: stuck += Self.differing(one.way.new, one.way.expected)
                    case .otherBytes(let now):
                        if Self.ours(one.change, in: now) < Self.differing(one.change.new, one.change.expected) { others.append(one.change.address) }
                        if round < Self.tries, let way = Self.rest(one.change, over: now) { again.append((one.change, way)) }
                    }
                }
                todo = again
            }
        }
        var words = [back == all ? "The \(bytes(all)) written by then \(all == 1 ? "was" : "were") put back." : "Of the \(bytes(all)) written by then \(number(back)) \(back == 1 ? "was" : "were") put back."]
        if back + stuck < all {
            let left = all - back - stuck
            words.append("\(bytes(left)) \(left == 1 ? "was" : "were") left alone, since the program has written there" + (others.min().map { ": near \(ProcessLabFiles.hex($0))." } ?? "."))
        }
        if stuck > 0 { words.append("\(bytes(stuck)) could not be put back. They stand in \(Self.list).") }
        return words.joined(separator: " ")
    }

    /// Eight bytes at a time, as a program writes its numbers: none of them becomes half of ours and half of its own.
    private static func words(_ change: MemoryChange) -> [Range<Int>] {
        var all: [Range<Int>] = [], at = 0
        while at < change.new.count {
            let end = min(change.new.count, at + 8 - Int((change.address &+ UInt64(at)) % 8))
            all.append(at..<end)
            at = end
        }
        return all
    }
    /// What is put back over `now`; nil: nothing of ours lies there.
    static func rest(_ change: MemoryChange, over now: [UInt8]) -> MemoryChange? {
        guard now.count == change.new.count else { return nil }
        var new = now
        for word in words(change) where now[word] == change.new[word] { new.replaceSubrange(word, with: change.expected[word]) }
        return new == now ? nil : MemoryChange(address: change.address, new: new, expected: now)
    }
    private static func ours(_ change: MemoryChange, in now: [UInt8]) -> UInt64 { rest(change, over: now).map { differing($0.new, $0.expected) } ?? 0 }

    private func finish(_ words: String) {
        (phase, result, work) = (.done, words, nil)
        // Nobody sees the sheet any more.
        if isLeft {
            watches = []
            if isOpen { session.say(words) }
        } else { announce(words) }
        session.writeEnded(self)
    }

    // MARK: each way it ends

    /// What was written is put back.
    func cancel() {
        guard phase == .working, !isStopping else { return }
        isStopping = true
        wait()
    }

    /// The program is over, was closed or is another one.
    private func ended() {
        guard isOpen else { return }
        isOpen = false
        turn += 1
        looking?.cancel()
        comparing?.cancel()
        goOn()
        (regions, found, isCompared) = (nil, [:], false)
    }

    /// The sheet is gone, by whatever way. A write that runs is put back.
    func end() {
        guard !isLeft else { return }
        isLeft = true
        alarm = nil
        // #3575: nobody waits for it once more.
        if isStuck { session.writeEnded(self) }
        cancel()
        turn += 1
        looking?.cancel()
        comparing?.cancel()
        goOn()
        if !isAtWork { (watches, regions, found, isCompared) = ([], nil, [:], false) }
    }

    /// Escape: ends the work first, then closes.
    func escape() {
        switch phase {
        case .form, .done: close()
        case .working: cancel()
        case .puttingBack: break
        }
    }
    /// Return.
    func enter() {
        switch phase {
        case .form: if canWrite { start() }
        case .done: close()
        case .working, .puttingBack: break
        }
    }
    /// #3571: bytes of it may lie in the program that are not all of it.
    var isAtWork: Bool { phase == .working || phase == .puttingBack }
    /// For tests.
    var isIdle: Bool { work == nil }

    private var isSearching: Bool { session.isSearching }
    private func look() {
        if mayChange != (session.changing == .yes) { mayChange = session.changing == .yes }
        if isPaused != session.pause.isPaused {
            isPaused = session.pause.isPaused
            // What it has now is what it keeps.
            if isPaused, phase == .form { refresh() }
        }
        if !isSearching { goOn() }
    }
    private func goOn() {
        let one = waiter
        waiter = nil
        one?.resume()
    }

    /// An address as a person types it, or why it is none.
    func address(_ text: String, _ name: String) -> Result<UInt64, ProcessLabRegionAddressFault> {
        guard !text.allSatisfy(\.isWhitespace) else { return .failure(.init(words: "\(name) is empty.")) }
        do throws(PlaceRefusal) {
            let libraries = libraries()
            switch try PlaceReader(libraries: libraries, hasParent: false).read(text).place.workedOut(in: libraries, parent: nil) {
            case .at(let address): return .success(address)
            case .nowhere(let fault): return .failure(.init(words: "\(name): " + PlaceWords.fault(fault)))
            }
        } catch { return .failure(.init(words: "\(name): " + PlaceWords.refusal(error.reason, locale: locale))) }
    }
}
