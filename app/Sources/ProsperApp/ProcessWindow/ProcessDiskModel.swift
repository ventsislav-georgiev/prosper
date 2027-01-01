import AppKit
import ProsperClipboard
import StatsCore

// #3661: what the tab Disk is made of, beside its view: the seam to the source, what one run of it has sent, and the table with
// its reader, all used off the main thread. It is for the person at the window: nothing of it is logged, stored or given to agents.

/// Why a source sends nothing more.
enum DiskTraceEnd: Sendable, Equatable {
    /// macOS gives this trace to one program at a time.
    case busy
    /// The facts of all programs are off.
    case notAllowed
    case ended
}

enum DiskTraceEvent: Sendable, Equatable {
    /// The text, cut anywhere.
    case bytes(Data)
    /// So many lines were left out at this place of the text.
    case lost(UInt64)
    /// The last one of a run.
    case end(DiskTraceEnd)
}

/// Where the lines come from. Both are called on the main thread and return at once. `tell` comes from any thread, in order; what it
/// says after `stop` is passed over. One run at a time: `start` comes only after `stop`, or as the first.
protocol DiskTraceSource: Sendable {
    func start(_ tell: @escaping @Sendable (DiskTraceEvent) -> Void)
    func stop()
    /// #3676: the threads of all programs, from any thread; nil: no answer, also because the last question was a moment ago.
    func others() async -> OtherThreads?
}
extension DiskTraceSource {
    func others() async -> OtherThreads? { nil }
}

/// Who has which thread, and all programs there are, of one moment. ONLY this says which program a line belongs to.
struct DiskThreads: Sendable {
    var owners: [UInt64: ProcessIdentity] = [:], programs: [ProcessIdentity: FlowProgram] = [:]
    /// nil: the list could not be read. It is asked off the main thread, once for each batch.
    typealias Read = @Sendable () -> DiskThreads?

    /// #3676: the programs of other users, by the names that the list of the window has for them.
    static func others(_ rows: [ProcessRow], own: UInt32 = getuid()) -> [ProcessIdentity: FlowProgram] {
        Dictionary(rows.filter { $0.userID != own }.map { ($0.id, FlowProgram(id: $0.id, name: $0.name, path: $0.path, user: $0.user ?? "user \($0.userID)")) }) { one, _ in one }
    }
}

/// What came since the last time, before it goes into the table.
struct DiskBatch: Sendable {
    let lines: [DiskLine], known: DiskThreads?
    /// #3676: the threads of these lines that nobody knows, so that it is worth a question.
    let strangers: Set<UInt64>
}

/// What one run has sent and nobody has read yet.
final class DiskInbox: @unchecked Sendable {
    /// More than this between two batches is counted as lost.
    static let most = 16 << 20
    private let lock = NSLock()
    private var events: [DiskTraceEvent] = [], held = 0, ending: DiskTraceEnd?, isClosed = false
    private let onEnd: @Sendable () -> Void

    /// `onEnd`: on the thread of the source, once.
    init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }

    var end: DiskTraceEnd? { lock.withLock { ending } }

    func tell(_ event: DiskTraceEvent) {
        let isEnd = lock.withLock { () -> Bool in
            guard !isClosed, ending == nil else { return false }
            switch event {
            case .end(let why):
                ending = why
                return true
            case .bytes(let piece) where piece.count <= Self.most - held:
                held += piece.count
                events.append(event)
            case .bytes: lose(1)
            case .lost(let count): lose(count)
            }
            return false
        }
        if isEnd { onEnd() }
    }

    /// Losses that follow each other are one, so that no flood of them fills the memory.
    private func lose(_ count: UInt64) {
        guard case .lost(let before)? = events.last else { return events.append(.lost(count)) }
        let (sum, isOver) = before.addingReportingOverflow(count)
        events[events.count - 1] = .lost(isOver ? .max : sum)
    }

    /// nil: nobody looks any more.
    func take() -> [DiskTraceEvent]? {
        lock.withLock {
            guard !isClosed else { return nil }
            defer { (events, held) = ([], 0) }
            return events
        }
    }

    func close() { lock.withLock { (isClosed, events, held) = (true, [], 0) } }
}

/// The table and its reader, for as long as the window is open. Never on the main thread.
final class DiskDesk: @unchecked Sendable {
    private let lock = NSLock()
    private var reader = DiskLineReader(), table = DiskTable(), programs: [ProcessIdentity: FlowProgram] = [:], hasMissed = false
    /// #3676: the last two answers, the newer one first: a line may come after its thread has ended. macOS does not use a number again.
    private var answers: [OtherThreads] = []
    /// Threads that were in no whole answer, as those of macOS itself: they are not asked for again.
    private var nobodys: Set<UInt64> = []

    /// One batch. `began`: the run is new, and began then: the time since the last batch counts for nothing. nil: nobody looks, and
    /// nothing was read.
    func read(_ inbox: DiskInbox, began: Double?, _ threads: DiskThreads.Read) -> DiskBatch? {
        lock.withLock {
            guard let events = inbox.take() else { return nil }
            if let began {
                reader = DiskLineReader()           // a line that had begun when the last run was stopped does not go on
                table.pause()
                table.beat(at: began, alive: nil)
            }
            let known = threads()
            var lines: [DiskLine] = []
            for event in events {
                switch event {
                case .bytes(let piece): lines += reader.take(piece)
                case .lost(let count): reader.lose(count)
                case .end: break
                }
            }
            let strangers = known.map { known in
                Set(lines.map(\.thread)).filter { one in one != 0 && known.owners[one] == nil && !nobodys.contains(one) && !answers.contains { $0.has(one) } }
            }
            return DiskBatch(lines: lines, known: known, strangers: strangers ?? [])
        }
    }

    /// Its rows. `isLast`: the run has ended, so nothing has a rate any more. `told`: what came of asking for the strangers. `list`: the
    /// programs of the window.
    func rows(_ batch: DiskBatch, at now: Double, isLast: Bool, told: OtherThreads?, list: [ProcessRow]) -> DiskRows {
        lock.withLock {
            if let told {
                answers = [told] + answers.prefix(1)
                if nobodys.count > 10_000 { nobodys = [] }
                if !told.isCut { nobodys.formUnion(batch.strangers.filter { !told.has($0) }) }
            }
            let known = batch.known.map { named($0, batch.lines, list) }
            table.take(batch.lines, owners: known?.owners ?? [:], at: now)
            table.beat(at: now, alive: known.map { Set($0.programs.keys) })
            if isLast { table.pause() }
            if reader.lost > 0 || reader.notUnderstood > 0 { hasMissed = true }
            let rows = table.rows, used = Set(rows.compactMap { $0.id?.program.identity })
            programs = programs.merging(known?.programs ?? [:]) { _, new in new }.filter { used.contains($0.key) }
            return DiskRows(rows, others: table.others, programs, hasMissed: hasMissed)
        }
    }

    /// With the threads of other users' programs. One that the list does not have (yet) stays unknown: the text of a line names nobody.
    private func named(_ own: DiskThreads, _ lines: [DiskLine], _ list: [ProcessRow]) -> DiskThreads {
        guard !answers.isEmpty else { return own }
        var all = own
        all.programs.merge(DiskThreads.others(list)) { own, _ in own }
        for thread in Set(lines.map(\.thread)) where own.owners[thread] == nil {
            guard let id = answers.lazy.compactMap({ $0.owner(of: thread) }).first, all.programs[id] != nil else { continue }
            all.owners[thread] = id
        }
        return all
    }
}

/// The raw value is what is stored.
enum DiskColumn: String, CaseIterable, Sendable {
    case name, pid, place, readRate, writeRate, rate, response, read, written, averageRead, averageWrite, operations, lastSeen

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: rate.rawValue, ascending: false), then = PlainListLayout.Sort(column: name.rawValue, ascending: true)
    static let noPath = "macOS did not say which file."

    private var column: PlainListColumn {
        func number(_ title: String, _ hint: String, _ width: Double, isUsual: Bool = true) -> PlainListColumn {
            PlainListColumn(id: rawValue, title: title, hint: hint, width: width, isRight: true, isUsual: isUsual)
        }
        switch self {
        case .name: return PlainListColumn(id: rawValue, title: "Name", hint: "The program that reads or writes.", width: 150)
        case .pid: return number("PID", "The number of the program's process.", 60)
        case .place: return PlainListColumn(id: rawValue, title: "File or disk", hint: "The file, or the disk where macOS did not say which file.", width: 220, isWide: true, isCutInMiddle: true)
        case .readRate: return number("Read rate", "Bytes read from the disk each second, as far as macOS told.", 96)
        case .writeRate: return number("Write rate", "Bytes written to the disk each second, as far as macOS told.", 98)
        case .rate: return number("Total rate", "Read and written together, each second, as far as macOS told.", 98)
        case .response: return number("Response time", "How long the disk takes for one operation: half of the last ones took less.", 122)
        case .read: return number("Bytes read", "Bytes read from the disk while this tab was shown, as far as macOS told.", 104, isUsual: false)
        case .written: return number("Bytes written", "Bytes written to the disk while this tab was shown, as far as macOS told.", 118, isUsual: false)
        case .averageRead: return number("Average read rate", "Bytes read each second, over all the time this tab was shown, as far as macOS told.", 148, isUsual: false)
        case .averageWrite: return number("Average write rate", "Bytes written each second, over all the time this tab was shown, as far as macOS told.", 150, isUsual: false)
        case .operations: return number("Operations", "How often the disk was asked to read or write, as far as macOS told.", 104, isUsual: false)
        case .lastSeen: return number("Last seen", "How long ago it last read or wrote, of the time this tab was shown.", 98, isUsual: false)
        }
    }

    /// `name`, `place`: cleaned. In the row of the others nothing has an order, so it is last in every one.
    fileprivate func cell(_ row: DiskTable.Row, name: String, place: PlainListCell) -> PlainListCell {
        let isOthers = row.id == nil
        func number(_ text: String, _ value: Double, _ hint: String? = nil) -> PlainListCell {
            guard isOthers else { return PlainListCell(text, value, hint: hint) }
            var cell = PlainListCell(text, unknown: DiskRows.aboutOthers)
            cell.isDim = false
            return cell
        }
        func rate(_ rates: DiskRates?, _ value: (DiskRates) -> Double) -> PlainListCell {
            guard let rates else { return PlainListCell(unknown: "A rate needs two readings.") }
            let now = value(rates)
            return now > 0 ? number(StatsFormat.rateMenu(now), now) : number("", 0, "macOS told of nothing since the last reading.")
        }
        func bytes(_ count: UInt64) -> PlainListCell { number(StatsFormat.bytes(Double(count)), Double(count), "\(count.formatted()) bytes") }
        switch self {
        case .name:
            guard isOthers else { return PlainListCell(name) }
            return number(name, 0)
        case .pid:
            if let id = row.id?.program.identity { return PlainListCell(String(id.pid), Double(id.pid)) }
            return isOthers ? PlainListCell(none: DiskRows.aboutOthers) : PlainListCell(unknown: "It could not be told which program this is. It may have ended at once.")
        case .place: return place
        case .readRate: return rate(row.rates, \.read)
        case .writeRate: return rate(row.rates, \.written)
        case .rate: return rate(row.rates) { $0.read + $0.written }
        case .response:
            guard let usual = row.response else { return PlainListCell(unknown: isOthers ? "The times of many rows do not make one." : "No operation has ended yet.") }
            return number(Self.time(usual), usual, row.longest.map { "The longest of the last seconds: \(Self.time($0))" })
        case .read: return bytes(row.read)
        case .written: return bytes(row.written)
        case .averageRead: return rate(row.average, \.read)
        case .averageWrite: return rate(row.average, \.written)
        case .operations:
            return number(row.operations.formatted(), Double(row.operations), "Of these \(row.metaOperations.formatted()) for the disk's own notes on its files, and \(row.pagingOperations.formatted()) for memory")
        case .lastSeen: return number(Self.ago(row.quiet), -row.quiet)
        }
    }

    private static func time(_ seconds: Double) -> String { SystemGrid.milliseconds(seconds * 1_000) }
    /// A minute and more in whole minutes, so that a quiet row is not another one at each reading.
    static func ago(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 1 else { return "Now" }
        return seconds < 60 ? String(format: "%.0f s ago", seconds.rounded(.down)) : seconds < 3_600 ? String(format: "%.0f min ago", (seconds / 60).rounded(.down)) : String(format: "%.0f h ago", (seconds / 3_600).rounded(.down))
    }
}

/// One batch as rows of the list; made off the main thread.
struct DiskRows: Sendable {
    static let othersID = "others"
    static let aboutOthers = "What had no row of its own any more, and programs that ended a while ago, as one sum."
    /// The row of the others is the last one.
    let rows: [PlainListRow]
    /// Only of the rows whose program the thread table named.
    let programs: [String: ProcessIdentity]
    let programCount: Int, hasMissed: Bool

    init(_ all: [DiskTable.Row], others: DiskTable.Row?, _ known: [ProcessIdentity: FlowProgram], hasMissed: Bool) {
        var rows: [PlainListRow] = [], programs: [String: ProcessIdentity] = [:]
        rows.reserveCapacity(all.count + 1)
        for one in all {
            guard let key = one.id else { continue }
            let row = Self.row(one, key, key.program.identity.flatMap { known[$0] })
            rows.append(row)
            if let id = key.program.identity { programs[row.id] = id }
        }
        // The table has no order: equal rows would change places at each batch.
        rows.sort { $0.id < $1.id }
        if let others {
            var row = PlainListRow(id: Self.othersID, cells: DiskColumn.allCases.map { $0.cell(others, name: "Others", place: PlainListCell(none: Self.aboutOthers)) }, spoken: "Others, all that has no row of its own", words: "")
            row.hasMenu = false
            rows.append(row)
        }
        (self.rows, self.programs, self.hasMissed) = (rows, programs, hasMissed)
        programCount = Set(all.compactMap { $0.id?.program }).count
    }

    private static func row(_ one: DiskTable.Row, _ key: DiskTable.Key, _ program: FlowProgram?) -> PlainListRow {
        let name = ProcessText.shown(program?.name ?? one.claimedName), place: PlainListCell, where_: String, raw: String
        switch key.place {
        case .file(let path):
            (where_, raw) = (ProcessText.shown(path), path)
            place = PlainListCell(where_, hint: path.hasPrefix("/") ? where_ : "\(where_)\nmacOS told only a part of this path.")
        case .device(let device):
            (where_, raw) = (device == "NOTFOUND" ? "Unknown disk" : ProcessText.shown(device), device)
            place = PlainListCell(where_, hint: DiskColumn.noPath)
        }
        var cells = DiskColumn.allCases.map { $0.cell(one, name: name, place: place) }
        if one.hasEnded { for n in cells.indices { cells[n].isDim = true } }
        let id = key.program.identity, isFile = if case .file = key.place { true } else { false }
        // The length before a name that the text gave: no two rows have one id, whatever is in it.
        let who = id.map { "\($0.pid) \($0.startSeconds) \($0.startMicroseconds)" } ?? "?\(one.claimedNameKey(key).utf8.count) \(one.claimedNameKey(key))"
        var row = PlainListRow(id: "\(who)\n\(isFile ? "file" : "disk") \(raw)", cells: cells,
                               spoken: [name, where_, isFile ? nil : "macOS did not say which file", one.hasEnded ? "ended" : nil].compactMap { $0 }.joined(separator: ", "),
                               words: [name, id.map { String($0.pid) }, where_].compactMap { $0 }.joined(separator: "\n"))
        row.program = program?.path
        row.canOpen = id != nil && !one.hasEnded
        // One that is cut in front is the path of nothing.
        if isFile, raw.hasPrefix("/") { row.path = raw }
        return row
    }
}

private extension DiskTable.Row {
    /// The name that is a part of its key, which no newer line changes.
    func claimedNameKey(_ key: DiskTable.Key) -> String { if case .unknown(let name) = key.program { name } else { "" } }
}

/// Whether the screen can be seen at all: locked, asleep, or another user in front. It ends with whoever holds it. No timer.
@MainActor
final class DiskScreenWatch {
    private var gate: ScreenGate, isAway = false
    private let changed: @MainActor (_ isHidden: Bool) -> Void
    private nonisolated(unsafe) var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    /// `center`: as ScreenGate says where each notification is.
    init(center: (ScreenGate.Center) -> NotificationCenter = { $0 == .distributed ? DistributedNotificationCenter.default() : NSWorkspace.shared.notificationCenter },
         _ changed: @escaping @MainActor (_ isHidden: Bool) -> Void) {
        (gate, self.changed) = (ScreenGate(), changed)
        for (name, event) in ScreenGate.notifications { watch(center(ScreenGate.center(for: event)), name) { $0.gate.apply(event) } }
        watch(center(.workspace), NSWorkspace.sessionDidResignActiveNotification) { $0.isAway = true }
        watch(center(.workspace), NSWorkspace.sessionDidBecomeActiveNotification) { $0.isAway = false }
        gate = ScreenGate.atStart()
        changed(gate.hidden)
    }

    private func watch(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (DiskScreenWatch) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                change(self)
                self.changed(self.gate.hidden || self.isAway)
            }
        }))
    }

    deinit { for (center, token) in observers { center.removeObserver(token) } }
}
