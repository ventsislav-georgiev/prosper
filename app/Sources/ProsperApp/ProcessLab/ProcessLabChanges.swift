import Foundation
import ProcessMemoryCore

/// #3503: what the person did when something was written.
enum ProcessLabChangeFrom: CaseIterable {
    case list, results, bytes, loaded, filled, hotkey, smallPanel, script, undo, redo
    var title: String {
        switch self {
        case .list: "List"
        case .results: "Results"
        case .bytes: "Bytes"
        case .loaded: "Loaded from a file"
        case .filled: "Filled"
        case .hotkey: "Hotkey"
        case .smallPanel: "Small Panel"
        case .script: "Script"
        case .undo: "Undo"
        case .redo: "Redo"
        }
    }
    /// As wide as the column of the list.
    var short: String { self == .loaded ? "Loaded" : title }
}

/// #3503: one act of the person. Whatever is written for the same object is one line.
@MainActor
final class ProcessLabAct {
    let from: ProcessLabChangeFrom
    /// #3592: all acts of one run are one line, which has the places of the run and no items.
    let script: ProcessLabScriptWay?
    init(_ from: ProcessLabChangeFrom, _ script: ProcessLabScriptWay? = nil) { (self.from, self.script) = (from, script) }
}

/// #3503: one value for the tool, and how the person saw it.
struct ProcessLabWrite {
    let change: MemoryChange, kind: KeptKind, show: KeptShow
}
struct ProcessLabHeld {
    let hold: MemoryHold, kind: KeptKind, show: KeptShow, way: KeptHoldWay
    /// The number it had until a moment ago, when it was let go only for a write beside it.
    var was: UInt32?
}

/// #3526: what is loaded at an address at one moment: bytes alone do not tell one library from another that came to the same place.
enum ProcessLabGround: Hashable, Sendable {
    /// Memory of no library.
    case none
    /// The list of the libraries could not be read.
    case unknown
    /// With the address where it starts, so the same address is the same distance in it.
    case library(ProcessLabLibrary.Key, start: UInt64)

    /// Whether what was written on this ground may be put back on that one. Where one of them is not known the bytes alone tell, and
    /// `anyway` does not look at them.
    func allows(_ now: ProcessLabGround, anyway: Bool) -> Bool { self == .unknown || now == .unknown ? !anyway : self == now }

    typealias Map = (UInt64) -> ProcessLabGround
    /// By the list the program has now: one short question when it is still the one that was read before.
    @MainActor static func live(_ names: ProgramNames?) async -> Map {
        guard let names else { return { _ in .unknown } }
        let modules = await withCheckedContinuation { (next: CheckedContinuation<ProgramModules?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { next.resume(returning: names.look() == .known ? names.modules : nil) }
        }
        return of(modules)
    }
    /// nil: the list could not be read.
    static func of(_ modules: ProgramModules?) -> Map {
        guard let modules else { return { _ in .unknown } }
        return { address in modules.module(at: address).map { .library(.init($0), start: $0.header) } ?? .none }
    }
}

/// #3535: what was loaded when something was written. Not known until the session says so, which can be after the write.
@MainActor
final class ProcessLabGroundThen {
    var map: ProcessLabGround.Map?
    func at(_ address: UInt64) -> ProcessLabGround { map?(address) ?? .unknown }
}

/// #3503: what the person changed in the open program. It is kept in memory only, goes with the program, and is filled in one place:
/// where the session hears that the tool has written (ProcessLabSession.change) or holds (ProcessLabSession.hold).
@MainActor
final class ProcessLabChanges: ObservableObject {
    struct Hold: Equatable {
        fileprivate(set) var number: UInt32
        let way: KeptHoldWay
        /// nil: it is still held.
        fileprivate(set) var until: Date?
        /// #3526: how often it began at another address, as its pointers lead, the first one included. None of the old ones is kept.
        fileprivate(set) var addresses = 1
    }
    struct Item: Equatable, Identifiable {
        let id: Int
        /// Of a held value that follows pointers: where they lead now.
        fileprivate(set) var address: UInt64
        /// Empty: it is not known what lay there before.
        let before: [UInt8], written: [UInt8], kind: KeptKind, show: KeptShow
        /// #3526: false: it was written, but did not lie there when it was read again, or could not be read any more.
        let isConfirmed: Bool
        /// Where it was written.
        fileprivate(set) var ground: ProcessLabGround
        fileprivate(set) var hold: Hold?
        var isKnown: Bool { before.count == written.count }
        /// Put Back does something with it: writes, or lets go.
        var canGoBack: Bool { hold.map { $0.until == nil } ?? (isKnown && !written.isEmpty) }
    }
    struct Act: Identifiable {
        let id: Int, from: ProcessLabChangeFrom, time: Date
        fileprivate let key: ProcessLabAct
        fileprivate(set) var items: [Item]
        /// What the line of a script counted for when it was looked at last.
        fileprivate var counted = 0
        @MainActor var script: ProcessLabScriptWay? { key.script }
    }
    /// Acts, and old bytes of all of them. A short value counts as `least`: it takes at least that much itself.
    nonisolated static let most = 1_000, mostBytes = 16 << 20, least = 64
    /// #3532: what one large act may take, so that it and its own way back have room here together.
    static let mostOfAct = mostBytes / 2

    /// The oldest first.
    private(set) var acts: [Act] = []
    /// #3535: whoever keeps a copy of `acts` lets go of it here, and takes it anew when `turn` goes up: else all places of the act are copied
    /// for each write that comes to it.
    var willAdd: () -> Void = {}
    private(set) var hasDropped = false
    /// How many went with the program before, until the next change.
    private(set) var gone = 0
    /// Goes up after each difference, and with each program.
    @Published private(set) var turn = 0
    /// Goes up when a program goes.
    private(set) var program = 0
    private var bytes = 0, lastID = 0
    private var running: Set<UInt32> = []
    /// Let go by the tool before its answer to the hold came here.
    private var early: Set<UInt32> = []

    // MARK: what the session tells

    /// `all` are the answers to `list`. What was not written is none of the changes. #3526: what was written and not confirmed is one:
    /// the tool gives no old bytes then, but it writes only over the expected ones.
    /// #3535: the answer is for `knows`.
    @discardableResult
    func wrote(_ list: [ProcessLabWrite], _ all: [MemoryChanged], _ act: ProcessLabAct, at now: Date, on ground: ProcessLabGround.Map = { _ in .none }) -> Range<Int> {
        let first = lastID + 1
        if let script = act.script {
            var isWritten = false
            for (write, answer) in zip(list, all) {
                let change = write.change, before: [UInt8]
                switch answer {
                case .written(let old): before = old
                case .notConfirmed: before = change.expected
                case .otherBytes, .notWritable: continue
                }
                script.wrote(change.address, before, change.new, write.kind, ground(change.address))
                isWritten = true
            }
            if isWritten { wrote(act, script, now) }
            return first..<first
        }
        add(zip(list, all).compactMap { write, answer -> Item? in
            let change = write.change
            switch answer {
            case .written(let old): return item(change.address, old, change.new, write.kind, write.show, ground: ground(change.address))
            case .notConfirmed: return item(change.address, change.expected.count == change.new.count ? change.expected : [], change.new, write.kind, write.show, isConfirmed: false, ground: ground(change.address))
            case .otherBytes, .notWritable: return nil
            }
        }, act, now)
        return first..<(lastID + 1)
    }

    /// #3535: what was loaded where these were written, when it is known only later.
    func knows(_ ids: Range<Int>, on ground: ProcessLabGround.Map) {
        for act in acts.indices {
            guard let last = acts[act].items.last?.id, last >= ids.lowerBound else { continue }
            for place in acts[act].items.indices.reversed() {
                let item = acts[act].items[place]
                if item.id < ids.lowerBound { break }
                if item.hold == nil, ids.contains(item.id) { acts[act].items[place].ground = ground(item.address) }
            }
        }
        turn += 1
    }

    func holds(_ rows: [ProcessLabHeld], _ act: ProcessLabAct, at now: Date) {
        // #3597: what a script holds was written first, and is counted there.
        guard act.script == nil else { return early = [] }
        var new: [Item] = []
        for row in rows {
            let hold = Hold(number: row.hold.id, way: row.way, until: early.contains(row.hold.id) ? now : nil)
            if hold.until == nil { running.insert(hold.number) }
            if let was = row.was, goesOn(was, row, hold) { continue }
            new.append(item(row.hold.address, row.hold.bytes, row.hold.bytes, row.kind, row.show, hold))
        }
        early = []
        if new.isEmpty { turn += 1 } else { add(new, act, now) }
    }

    /// nil: all of them.
    func letGo(_ numbers: [UInt32]?, at now: Date) {
        let ended = numbers.map { running.intersection($0) } ?? running
        if let numbers { early.formUnion(Set(numbers).subtracting(ended)) }
        guard !ended.isEmpty else { return }
        running.subtract(ended)
        for act in acts.indices {
            for place in acts[act].items.indices {
                if let hold = acts[act].items[place].hold, hold.until == nil, ended.contains(hold.number) { acts[act].items[place].hold?.until = now }
            }
        }
        turn += 1
    }

    /// The program ended, was closed, or another one is opened.
    func forget() {
        if !acts.isEmpty { gone = acts.count }
        for act in acts { act.script?.forget() }
        (acts, bytes, running, early, hasDropped) = ([], 0, [], [], false)
        program += 1
        turn += 1
    }

    /// For the person; nil: none went.
    func goneWords(_ locale: Locale) -> String? {
        switch gone {
        case 0: nil
        case 1: "1 change of yours went with the program and is no longer listed."
        default: "\(gone.formatted(.number.locale(locale))) changes of yours went with the program and are no longer listed."
        }
    }

    // MARK: scripts (#3592)

    /// Seconds between two looks of the windows at a script that writes again and again.
    static let pause = 0.25
    var later: (Double, @escaping @MainActor () -> Void) -> Void = { seconds, run in DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { run() } } }
    private var watchers: Set<ObjectIdentifier> = [], isComing = false, isBehind = false

    /// A window that shows what scripts wrote is on the screen, or not any more. Nothing is told while there is none.
    func isSeen(by window: AnyObject, _ isSeen: Bool) {
        if isSeen { watchers.insert(ObjectIdentifier(window)) } else { watchers.remove(ObjectIdentifier(window)) }
        guard isSeen, isBehind else { return }
        isBehind = false
        turn += 1
    }

    private func wrote(_ act: ProcessLabAct, _ script: ProcessLabScriptWay, _ now: Date) {
        if let at = acts.lastIndex(where: { $0.script === script }) {
            bytes += script.size - acts[at].counted
            acts[at].counted = script.size
            makeRoom()
            return tellLater()
        }
        // A run whose line went writes no more; what was under way then has no line.
        guard !script.isCut else { return }
        willAdd()
        lastID += 1
        var new = Act(id: lastID, from: act.from, time: now, key: act, items: [])
        new.counted = script.size
        acts.append(new)
        bytes += script.size
        gone = 0
        makeRoom()
        turn += 1
    }

    private func tellLater() {
        guard !watchers.isEmpty else { return isBehind = true }
        guard !isComing else { return }
        isComing = true
        later(Self.pause) { [weak self] in
            guard let self else { return }
            isComing = false
            turn += 1
        }
    }

    // MARK: the store

    /// The same value is held on after a write that came to nothing, or where its pointers lead now: no other line.
    private func goesOn(_ was: UInt32, _ row: ProcessLabHeld, _ hold: Hold) -> Bool {
        for act in acts.indices.reversed() {
            guard let place = acts[act].items.firstIndex(where: { $0.hold?.number == was }) else { continue }
            let old = acts[act].items[place]
            guard old.written == row.hold.bytes, old.hold?.way == hold.way, old.kind == row.kind else { return false }
            var next = hold
            next.addresses = (old.hold?.addresses ?? 1) + (old.address == row.hold.address ? 0 : 1)
            (acts[act].items[place].hold, acts[act].items[place].address) = (next, row.hold.address)
            return true
        }
        return false
    }

    private func item(_ address: UInt64, _ before: [UInt8], _ written: [UInt8], _ kind: KeptKind, _ show: KeptShow, _ hold: Hold? = nil, isConfirmed: Bool = true, ground: ProcessLabGround = .none) -> Item {
        lastID += 1
        return Item(id: lastID, address: address, before: before, written: written, kind: kind, show: show, isConfirmed: isConfirmed, ground: ground, hold: hold)
    }

    private func add(_ new: [Item], _ act: ProcessLabAct, _ now: Date) {
        guard !new.isEmpty else { return }
        willAdd()
        if let at = acts.lastIndex(where: { $0.key === act }) { acts[at].items += new } else {
            lastID += 1
            acts.append(Act(id: lastID, from: act.from, time: now, key: act, items: new))
        }
        bytes += new.reduce(0) { $0 + Self.size($1) }
        gone = 0
        makeRoom()
        turn += 1
    }

    private static func size(_ item: Item) -> Int { max(item.before.count, least) }

    private func makeRoom() {
        var acts = 0
        while acts < self.acts.count - 1, self.acts.count - acts > Self.most || bytes > Self.mostBytes {
            bytes -= self.acts[acts].counted + self.acts[acts].items.reduce(0) { $0 + Self.size($1) }
            self.acts[acts].script?.cut()
            acts += 1
        }
        if acts > 0 { self.acts.removeFirst(acts) }
        // One act alone may have more than there is room for.
        var items = 0
        while bytes > Self.mostBytes, let first = self.acts.first, items < first.items.count {
            bytes -= Self.size(first.items[items])
            items += 1
        }
        if items > 0 { self.acts[0].items.removeFirst(items) }
        if acts > 0 || items > 0 { hasDropped = true }
    }
}

/// #3503: one place to put back: the oldest value of those chosen, and the newest that was written, over which alone it goes.
struct ProcessLabBack: Equatable {
    let address: UInt64
    /// A bit that is on was written. All have as many bytes.
    private(set) var before: [UInt8], written: [UInt8], mask: [UInt8]
    let kind: KeptKind, show: KeptShow, ground: ProcessLabGround

    /// Places that lie over one another are one, if the same library was there. What is held has no value from before: it is let go.
    static func places(_ items: [ProcessLabChanges.Item]) -> [ProcessLabBack] {
        let grounds = Dictionary(grouping: items.filter { $0.hold == nil && $0.canGoBack }, by: \.ground)
        return grounds.values.flatMap(merged).sorted { $0.address < $1.address }
    }
    private static func merged(_ items: [ProcessLabChanges.Item]) -> [ProcessLabBack] {
        var groups: [[ProcessLabChanges.Item]] = [], last: UInt64 = 0
        for item in items.sorted(by: { ($0.address, $0.id) < ($1.address, $1.id) }) {
            let (end, isOver) = item.address.addingReportingOverflow(UInt64(item.written.count - 1))
            guard !isOver else { continue }
            if !groups.isEmpty, item.address <= last { groups[groups.count - 1].append(item) } else { groups.append([item]) }
            last = groups.last?.count == 1 ? end : max(last, end)
        }
        return groups.flatMap(joined)
    }

    /// #3526: those of the places that one of the items lies in, by address.
    static func places(_ places: [ProcessLabBack], of items: [ProcessLabChanges.Item]) -> [ProcessLabBack] {
        let spans = items.filter { !$0.written.isEmpty }.map { (start: $0.address, end: $0.address &+ UInt64($0.written.count - 1)) }.sorted { $0.start < $1.start }
        var at = 0, end: UInt64?
        return places.sorted { $0.address < $1.address }.filter { place in
            while at < spans.count, spans[at].start <= place.address &+ UInt64(max(place.written.count, 1) - 1) {
                end = max(end ?? 0, spans[at].end)
                at += 1
            }
            return end.map { $0 >= place.address } ?? false
        }
    }

    private static func joined(_ items: [ProcessLabChanges.Item]) -> [ProcessLabBack] {
        guard let first = items.first, let end = items.map({ $0.address + UInt64($0.written.count - 1) }).max() else { return [] }
        let start = first.address, count = Int(end - start) + 1
        var before = [UInt8](repeating: 0, count: count), written = before, mask = before
        for item in items.sorted(by: { $0.id < $1.id }) {
            let own: [UInt8]? = if case .bits(let bits) = item.kind { bits.mask } else { nil }, from = Int(item.address - start)
            for at in item.written.indices {
                let mine = own.map { at < $0.count ? $0[at] : 0 } ?? 0xFF, new = mine & ~mask[from + at]
                before[from + at] |= item.before[at] & new
                written[from + at] = written[from + at] & ~mine | item.written[at] & mine
                mask[from + at] |= mine
            }
        }
        if items.allSatisfy({ $0.address == start && $0.written.count == count && $0.kind == first.kind }) {
            return [ProcessLabBack(address: start, before: before, written: written, mask: mask, kind: first.kind, show: first.show, ground: first.ground)]
        }
        return stride(from: 0, to: count, by: MemoryChange.longest).compactMap { from in
            let part = from..<min(from + MemoryChange.longest, count)
            guard let length = KeptLength(part.count) else { return nil }
            return ProcessLabBack(address: start + UInt64(from), before: Array(before[part]), written: Array(written[part]), mask: Array(mask[part]), kind: .bytes(length), show: .usual, ground: first.ground)
        }
    }

    private func has(_ bytes: [UInt8], _ now: [UInt8]) -> Bool { now.count == mask.count && mask.indices.allSatisfy { now[$0] & mask[$0] == bytes[$0] & mask[$0] } }
    /// What was written still lies there.
    func isThere(_ now: [UInt8]) -> Bool { has(written, now) }
    /// The value from before lies there already.
    func isBack(_ now: [UInt8]) -> Bool { has(before, now) }
    /// What was not written stays as it is now.
    func write(over now: [UInt8]) -> ProcessLabWrite {
        let new = mask.indices.map { before[$0] & mask[$0] | now[$0] & ~mask[$0] }
        return ProcessLabWrite(change: MemoryChange(address: address, new: new, expected: now), kind: kind, show: show)
    }
}

/// #3503: what became of one Put Back.
struct ProcessLabBackReport: Equatable {
    var back = 0, already = 0, letGo = 0
    /// Something else lies there by now: left alone.
    var others: [ProcessLabBack] = []
    /// #3526: another library lies there now, or none, or one where none was: left alone, and nothing puts them back.
    var elsewhere = 0
    /// #3535: nobody knows whether the same is loaded there, and nothing would look at the bytes: left alone.
    var unknown = 0
    var missed = 0, why: KeptMiss?
    /// #3592: where the value from before lies now: `back` and `already`.
    var places: [ProcessLabBack] = []

    /// Both as one.
    func with(_ more: ProcessLabBackReport) -> ProcessLabBackReport {
        ProcessLabBackReport(back: back + more.back, already: already + more.already, letGo: letGo + more.letGo, others: others + more.others, elsewhere: elsewhere + more.elsewhere,
                             unknown: unknown + more.unknown, missed: missed + more.missed, why: why ?? more.why, places: places + more.places)
    }

    func words(_ locale: Locale) -> String {
        func count(_ number: Int, _ one: String, _ many: String) -> String? { number == 0 ? nil : number == 1 ? "1 " + one : number.formatted(.number.locale(locale)) + " " + many }
        let all = [count(letGo, "held value was let go.", "held values were let go."), count(back, "value put back.", "values put back."),
                   count(already, "had its value from before already.", "had their values from before already."),
                   count(others.count, "was changed since by the program and left alone.", "were changed since by the program and left alone."),
                   count(elsewhere, "was left alone: what is loaded at its address now is not what was there when you wrote it.", "were left alone: what is loaded at their addresses now is not what was there when you wrote them."),
                   count(unknown, "was left alone: Prosper cannot tell whether the same is loaded at its address now, so nothing was written there.", "were left alone: Prosper cannot tell whether the same is loaded at their addresses now, so nothing was written there."),
                   count(missed, "was not put back.", "were not put back."), why.map(KeptWords.miss)].compactMap { $0 }
        return all.isEmpty ? "There was nothing to put back." : all.joined(separator: " ")
    }
}

// #3410: values of another program.
extension ProcessLabChanges.Item: SizesOnly { var sizes: String { "\(written.count) bytes" } }
extension ProcessLabBack: SizesOnly { var sizes: String { "\(written.count) bytes" } }
