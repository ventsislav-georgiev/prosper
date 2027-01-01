// #3652: which program reads and writes which file, from the lines of `DiskLineReader`. It has no clock, no timer and no reader of
// its own: the caller gives the lines, who owns which thread, and the time. Nothing of it is stored or logged.

import Foundation

package struct DiskRates: Sendable, Equatable {
    /// Bytes per second.
    package var read = 0.0, written = 0.0
    package init(read: Double = 0, written: Double = 0) { (self.read, self.written) = (read, written) }
}

package struct DiskTable: Sendable {
    /// Whose row it is. ONLY `known` MAY BE USED TO FIND A PROGRAM OR TO DO SOMETHING WITH IT, and only for what the person then
    /// sees and confirms. It comes from the list of threads that the caller made, never from the text. Everything else in a row
    /// (the unknown one's name, `claimedName`, path, device) is what the text says, and the name of a file can forge that. The
    /// thread's number is in the text too: a forged line can add to the numbers of a wrong program, but not name one that is not there.
    package enum Program: Hashable, Sendable {
        case known(ProcessIdentity)
        /// Not known which. Never joined with a program that is known and has this name.
        case unknown(name: String)
        package var identity: ProcessIdentity? { if case .known(let id) = self { id } else { nil } }
    }
    package enum Place: Hashable, Sendable {
        case file(String)
        /// The tool knew no path.
        case device(String)
    }
    package struct Key: Hashable, Sendable {
        package let program: Program, place: Place
        package init(program: Program, place: Place) { (self.program, self.place) = (program, place) }
    }

    package struct Row: Sendable, Equatable, Identifiable {
        /// nil: the row "others".
        package let id: Key?
        /// What the newest line calls the program. To show when nothing better is known, for nothing else.
        package let claimedName: String
        /// Bytes since the beginning.
        package let read: UInt64, written: UInt64
        /// Between the last two beats. nil: there are no two yet.
        package let rates: DiskRates?
        /// Over the whole time shown, the same for all rows, so that they add up. nil: that was too short.
        package let average: DiskRates?
        package let operations: Int
        /// Of these, the file system's own notes, and memory that came or went.
        package let metaOperations: Int, pagingOperations: Int
        /// Seconds. The median of the last `DiskTable.remembered` operations and not the mean: one that waited for a disk to wake
        /// up would hide how fast the others were. That one is in `longest`. nil in "others": medians do not add up.
        package let response: Double?
        /// The longest of the last 5 to 10 seconds (since the beat before the last, when beats are rarer). nil: none.
        package let longest: Double?
        /// Seconds since its last operation.
        package let quiet: Double
        /// The program is no longer there. Its rows stay for `DiskTable.kept` seconds.
        package let hasEnded: Bool
    }

    static let most = 2_000
    /// So many go at once when it is full: each time all are sorted.
    static let leaving = 200
    static let kept = 60.0, remembered = 63, shortest = 0.2, span = 5.0

    private struct Entry {
        var name = "", read: UInt64 = 0, written: UInt64 = 0, newRead: UInt64 = 0, newWritten: UInt64 = 0
        var rates: DiskRates?
        var operations = 0, meta = 0, paging = 0
        var recent: [Double] = [], oldest = 0
        var longest: Double?, longestBefore: Double?
        var seen = 0.0, ended: Double?

        mutating func add(_ line: DiskLine, at clock: Double) {
            if line.isWrite {
                (written, newWritten) = (sum(written, line.bytes), sum(newWritten, line.bytes))
            } else {
                (read, newRead) = (sum(read, line.bytes), sum(newRead, line.bytes))
            }
            operations += 1
            if line.isMeta { meta += 1 }
            if line.isPaging { paging += 1 }
            if recent.count < DiskTable.remembered {
                recent.append(line.seconds)
            } else {
                recent[oldest] = line.seconds
                oldest = (oldest + 1) % recent.count
            }
            longest = max(longest ?? 0, line.seconds)
            (name, seen) = (line.name, clock)
        }
        /// For the row "others".
        mutating func add(_ more: Entry) {
            (read, written) = (sum(read, more.read), sum(written, more.written))
            (newRead, newWritten) = (sum(newRead, more.newRead), sum(newWritten, more.newWritten))
            if let new = more.rates { rates = DiskRates(read: (rates?.read ?? 0) + new.read, written: (rates?.written ?? 0) + new.written) }
            (operations, meta, paging) = (operations + more.operations, meta + more.meta, paging + more.paging)
            longest = [longest, more.longest].compactMap(\.self).max()
            longestBefore = [longestBefore, more.longestBefore].compactMap(\.self).max()
            seen = max(seen, more.seen)
        }
        mutating func close(after seconds: Double?) {
            rates = seconds.map { DiskRates(read: Double(newRead) / $0, written: Double(newWritten) / $0) }
            (newRead, newWritten) = (0, 0)
        }
        private func sum(_ a: UInt64, _ b: UInt64) -> UInt64 { let (all, isOver) = a.addingReportingOverflow(b); return isOver ? .max : all }
    }

    private var entries: [Key: Entry] = [:], rest: Entry?
    /// The caller's clock, and the seconds shown so far: these never go back.
    private var last: Double?, clock = 0.0
    private var beat = 0.0, turned = 0.0
    package init() {}

    /// Seconds of the averages.
    package var shown: Double { clock }

    /// `owners`: who has which thread, as new as the lines. macOS does not use a thread's number again. `now`: seconds of any clock.
    package mutating func take(_ lines: [DiskLine], owners: [UInt64: ProcessIdentity], at now: Double) {
        advance(to: now)
        for line in lines {
            let key = Key(program: owners[line.thread].map { .known($0) } ?? .unknown(name: line.name), place: line.path.map { .file($0) } ?? .device(line.device))
            if let place = entries.index(forKey: key) {
                entries.values[place].add(line, at: clock)
            } else {
                if entries.count >= Self.most { makeRoom() }
                var new = Entry()
                new.add(line, at: clock)
                entries[key] = new
            }
        }
    }

    /// Once for each time the rows are shown, with or without lines before it. The first begins the time. `alive`: all programs there
    /// are, as new as `owners`; nil: not known this time.
    package mutating func beat(at now: Double, alive: Set<ProcessIdentity>?) {
        advance(to: now)
        let seconds = clock - beat, isStep = seconds >= Self.shortest, isTurn = clock - turned >= Self.span
        func step(_ entry: inout Entry) {
            if isStep { entry.close(after: seconds) }
            if isTurn { (entry.longestBefore, entry.longest) = (entry.longest, nil) }
        }
        for (key, entry) in entries {
            var entry = entry
            step(&entry)
            if let alive, let id = key.program.identity { entry.ended = alive.contains(id) ? nil : entry.ended ?? clock }
            if let ended = entry.ended, clock - ended >= Self.kept {
                entries[key] = nil
                rest = joined(entry)
            } else {
                entries[key] = entry
            }
        }
        if var others = rest {
            step(&others)
            rest = others
        }
        if isStep { beat = clock }
        if isTurn { turned = clock }
    }

    /// Nobody looks for now. The time until the next call counts for nothing.
    package mutating func pause() {
        (last, beat) = (nil, clock)
        entries = entries.mapValues { var entry = $0; entry.close(after: nil); return entry }
        rest?.close(after: nil)
    }

    /// In no order.
    package var rows: [Row] { entries.map { row($0.key, $0.value) } }
    /// What had no place any more, or whose program ended a while ago. With `rows` it is the sum of all lines.
    package var others: Row? { rest.map { row(nil, $0) } }

    private func row(_ key: Key?, _ entry: Entry) -> Row {
        let sorted = key == nil ? [] : entry.recent.sorted()
        return Row(id: key, claimedName: entry.name, read: entry.read, written: entry.written, rates: entry.rates,
                   average: clock >= Self.shortest ? DiskRates(read: Double(entry.read) / clock, written: Double(entry.written) / clock) : nil,
                   operations: entry.operations, metaOperations: entry.meta, pagingOperations: entry.paging,
                   response: sorted.isEmpty ? nil : sorted[(sorted.count - 1) / 2],
                   longest: [entry.longest, entry.longestBefore].compactMap(\.self).max(), quiet: clock - entry.seen, hasEnded: entry.ended != nil)
    }

    /// A clock that goes back costs the time since the last call, nothing else.
    private mutating func advance(to now: Double) {
        guard now.isFinite else { return }
        if let last, now > last { clock += now - last }
        last = now
    }

    private func joined(_ entry: Entry) -> Entry {
        var others = rest ?? Entry()
        others.add(entry)
        return others
    }

    /// Those that were quiet for longest go, of these the ones with the fewest bytes.
    private mutating func makeRoom() {
        let order = entries.map { (key: $0.key, seen: $0.value.seen, bytes: Double($0.value.read) + Double($0.value.written)) }
            .sorted { $0.seen != $1.seen ? $0.seen < $1.seen : $0.bytes < $1.bytes }
        for one in order.prefix(Self.leaving) {
            if let entry = entries.removeValue(forKey: one.key) { rest = joined(entry) }
        }
    }
}
