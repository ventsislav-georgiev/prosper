import Foundation

/// One running scan. Its threads take one piece after the other; the first reason to stop ends them all.
final class ScanWork: @unchecked Sendable {
    /// A part of memory to look at: new, or a block of the scan before.
    struct Piece {
        let address: UInt64
        let starts: Int
        let length: Int
        var held: ScanBlock?
        /// #3458: the later block whose places alone count, when `held` is of an earlier result.
        var among: ScanBlock?
    }

    /// Room for one piece and what is read beyond it. Counted, so a test can show how many live at once.
    final class Buffer {
        let bytes: UnsafeMutableRawBufferPointer
        private let live: LiveCount

        init(_ settings: ScanSettings) {
            // No value, text or pattern is longer, so less than that lies beyond the piece.
            bytes = .allocate(byteCount: settings.pieceSize + ScanPattern.mostBytes, alignment: 16_384)
            live = settings.buffers
            live.add()
        }

        deinit {
            bytes.deallocate()
            live.drop()
        }

        func first(_ count: Int) -> UnsafeMutableRawBufferPointer { .init(rebasing: bytes[0..<count]) }
    }

    let isFirst: Bool
    let rule: ScanRule
    /// Bytes a hit of the scan before and of this one has, for each form; for a number one entry, its size.
    let oldWidths: [Int], widths: [Int]
    /// The most bytes looked at from one place on.
    let readWidth: Int
    /// #3435: what the hits of the scan before were found with, and those of this one.
    let heldBits: ScanBits?, heldTogether: ScanTogether?
    private let newBits: ScanBits?, newTogether: ScanTogether?
    private let step: Int
    /// Where the first place of each range lies; `step` leads from there to the next. Nil: where the range begins.
    private let ending: ScanEnding?
    /// Bytes read beyond a piece, so that what lies over its border is found whole.
    private let beyond: Int
    private let memory: any TargetMemory
    private let settings: ScanSettings
    private let pageSize: Int
    /// #3458: what else is kept, and which of it is compared with when that is not the scan before. Nil for a first scan.
    /// Weak: a session that goes takes its results along, also while the work of its last scan is still there.
    private weak var shelf: ScanShelf?
    /// #3600: what other sessions hold. Called under the lock below.
    private let beside: @Sendable () -> ScanBeside
    let chosen: Int?

    private let lock = NSLock()
    // All below under the lock.
    private var base: ScanResult?
    /// #3458: the scan before, whose places are looked at, when `base` is an earlier one.
    private var before: ScanResult?
    private var reason: ScanStop?
    private var ranges: [AddressRange] = []
    /// The range or the held block that is next, and how far into the range.
    private var at = (index: 0, address: UInt64(0))
    private var doneBytes: UInt64 = 0
    private var allBytes: UInt64 = 0
    private var blocks: [ScanBlock] = []
    private var file: OldValueFile?
    private var count = 0
    private var usedMemory = 0
    /// Room asked for by lists that still grow.
    private var growing = 0
    private var usedDisk: UInt64 = 0
    /// Given out and not written yet, so the disk does not know of it.
    private var pendingDisk: UInt64 = 0
    private var notRead: UInt64 = 0
    private var dropped = 0

    init(rule: ScanRule, step: Int, ending: ScanEnding? = nil, base: ScanResult?, before: ScanResult? = nil, shelf: ScanShelf? = nil,
         chosen: Int? = nil, memory: any TargetMemory, settings: ScanSettings, beside: @escaping @Sendable () -> ScanBeside = { ScanBeside() }) {
        self.beside = beside
        (self.before, self.shelf, self.chosen) = (before === base ? nil : before, shelf, chosen)
        self.rule = rule
        self.step = step
        self.ending = ending
        self.base = base
        self.memory = memory
        self.settings = settings
        let typed = rule.together.map { [$0.stretch] } ?? rule.patterns.map(\.count)
        oldWidths = base?.widths ?? (rule.subject.isNumber ? [rule.type.size] : rule.subject == .allNumbers ? [8] : typed)
        // What no longer is a text keeps the bytes it was held with.
        widths = typed.isEmpty || rule.isNot ? oldWidths : typed
        (heldBits, heldTogether) = (base?.bits, base?.together)
        newBits = rule.isNot ? base?.bits : rule.bits ?? base?.bits
        newTogether = rule.isNot ? base?.together : rule.together ?? base?.together
        readWidth = (oldWidths + typed).max() ?? 1
        beyond = step < readWidth ? readWidth - 1 : 0
        isFirst = base == nil
        pageSize = min(max(1, memory.pageSize), 1 << 30)
    }

    var progress: ScanProgress { lock.withLock { ScanProgress(done: doneBytes, all: allBytes) } }
    var stopped: ScanStop? { lock.withLock { reason } }

    /// The first reason stays.
    func stop(_ why: ScanStop) { lock.withLock { reason = reason ?? why } }

    /// Runs the whole scan on this thread and helpers of the system. Nil when it was stopped. Holds nothing afterwards.
    func run() -> ScanResult? {
        defer { lock.withLock { (blocks, file, base, before) = ([], nil, nil, nil) } }
        do throws(ScanStop) {
            let pieces = try prepare()
            if pieces > 0 {
                DispatchQueue.concurrentPerform(iterations: min(max(1, settings.workers), pieces)) { _ in work() }
            }
        } catch { stop(error) }
        return lock.withLock {
            if reason != nil { return nil }
            return ScanResult(type: rule.type, kind: rule.kind, step: step, subject: rule.subject, widths: widths,
                              blocks: blocks.sorted { $0.address < $1.address }, file: file, diskBytes: usedDisk,
                              memoryBytes: usedMemory, notReadBytes: notRead, droppedCount: dropped, bits: newBits, together: newTogether)
        }
    }

    /// Finds out what there is to read, and gives the number of pieces.
    private func prepare() throws(ScanStop) -> Int {
        try check()
        if let base = lock.withLock({ before ?? base }) {
            lock.withLock { allBytes = base.blocks.reduce(0) { $0 + UInt64($1.starts) } }
            return base.blocks.count
        }
        var found: [AddressRange]
        do { found = AddressRange.joined(try memory.regions()) } catch {
            throw error == .targetGone ? .targetGone : .noRegions
        }
        // A piece is a multiple of the step, so each one starts at such an address when its range does.
        if let ending {
            found = found.compactMap { range in
                guard let start = ending.first(from: range.start), start < range.end else { return nil }
                return AddressRange(start: start, end: range.end)
            }
        }
        // The ranges lie apart, so their sum fits.
        let all = found.reduce(UInt64(0)) { $0 + $1.size }
        // "Unknown" keeps everything, so it is known before the start whether that fits. #3600: not what lies beside: that may go meanwhile.
        if rule.kind == .unknown, let full = refusal(of: all, pending: 0, used: 0, others: 0) { throw full }
        lock.withLock { (ranges, allBytes, at) = (found, all, (0, found.first?.start ?? 0)) }
        let piece = UInt64(settings.pieceSize)
        return found.reduce(0) { $0 + Int($1.size / piece) + 1 }
    }

    func check() throws(ScanStop) {
        if let reason = stopped { throw reason }
    }

    private func work() {
        let now = Buffer(settings)
        var old: Buffer?
        let finder = rule.together.map(TogetherFinder.init)
        do throws(ScanStop) {
            while var piece = try nextPiece() {
                if let among = piece.among { piece.held = piece.held?.narrowed(to: among, widths: oldWidths) }
                if rule.subject == .allNumbers || rule.subject == .together {
                    switch (piece.held, rule.together, finder) {
                    case (nil, let line?, let finder?): try firstTogether(piece, now, finder, line)
                    case (nil, _, _): try firstAll(piece, now)
                    case (let held?, _, let finder):
                        if case .together(let hits) = held.form { try nextTogether(piece, hits, now, finder); break }
                        if case .typedDense = held.form, old == nil, rule.needsOldBytes { old = Buffer(settings) }
                        try nextAll(piece, held, now, old)
                    }
                    lock.withLock { doneBytes += UInt64(piece.starts) }
                    continue
                }
                if !rule.subject.isNumber {
                    if case .dense? = piece.held?.form, old == nil, rule.needsOldBytes { old = Buffer(settings) }
                    if let held = piece.held { try nextPattern(piece, held, now, old) } else { try firstPattern(piece, now) }
                    lock.withLock { doneBytes += UInt64(piece.starts) }
                    continue
                }
                switch piece.held?.form {
                case nil: try first(piece, now)
                case .sparse(let offsets, let values)?: try sparse(piece, offsets, values, now)
                case .dense(let hits, let copy)?:
                    if old == nil, rule.needsOldBytes { old = Buffer(settings) }
                    try dense(piece, hits, copy, now, old)
                case .typed?, .typedDense?, .together?: preconditionFailure("another search")
                }
                lock.withLock { doneBytes += UInt64(piece.starts) }
            }
        } catch { stop(error) }
    }

    private func nextPiece() throws(ScanStop) -> Piece? {
        try check()
        let piece: Result<Piece?, ScanStop> = lock.withLock {
            if let base {
                let last = before ?? base
                guard at.index < last.blocks.count else { return .success(nil) }
                defer { at.index += 1 }
                let here = last.blocks[at.index]
                guard let block = before == nil ? here : base.block(at: here.address) else {
                    return .failure(.file(OldValueFault(step: .read, code: EINVAL)))
                }
                // Only a longer text than the one before looks further. The address space may end first.
                let longer = min(UInt64(block.starts + beyond), .max - block.address)
                let length = readWidth > (oldWidths.max() ?? 0) ? max(block.length, Int(longer)) : block.length
                return .success(Piece(address: block.address, starts: block.starts, length: length, held: block, among: before == nil ? nil : here))
            }
            guard at.index < ranges.count else { return .success(nil) }
            let range = ranges[at.index]
            let left = range.end - at.address
            let starts = Int(min(UInt64(settings.pieceSize), left))
            // A value over the border belongs to the piece it starts in. A range holds nothing beyond its end.
            let piece = Piece(address: at.address, starts: starts,
                              length: starts + Int(min(UInt64(beyond), left - UInt64(starts))))
            at.address += UInt64(starts)
            if at.address == range.end {
                at.index += 1
                if at.index < ranges.count { at.address = ranges[at.index].start }
            }
            return .success(piece)
        }
        return try piece.get()
    }

    // MARK: The three kinds of pieces

    private func first(_ piece: Piece, _ buffer: Buffer) throws(ScanStop) {
        let now = buffer.first(piece.length)
        let bad = try read(0..<piece.length, of: piece, into: now)
        var hits = compare(rule, UnsafeRawBufferPointer(now), nil, starts: piece.starts, step: step)
        for range in bad { hits.remove(slots(touching: range, of: hits.slots, size: rule.type.size, step: step)) }
        try keep(piece, hits, UnsafeRawBufferPointer(now))
    }

    private func dense(_ piece: Piece, _ before: PieceHits, _ copy: OldCopy, _ buffer: Buffer,
                       _ oldBuffer: Buffer?) throws(ScanStop) {
        let now = buffer.first(piece.length)
        var held = before
        var lost = 0
        for range in try read(0..<piece.length, of: piece, into: now) {
            lost += held.remove(slots(touching: range, of: held.slots, size: rule.type.size, step: step))
        }
        countDropped(lost)
        guard held.count > 0 else { return }
        let old = oldBuffer?.first(piece.length)
        if let old {
            try loadOld(copy, into: old)
        }
        var hits = compare(rule, UnsafeRawBufferPointer(now), old.map { UnsafeRawBufferPointer($0) }, starts: piece.starts,
                           step: step)
        hits.keep(in: held)
        try keep(piece, hits, UnsafeRawBufferPointer(now))
    }

    /// Reads only the pages with hits, and compares the values packed one behind the other.
    private func sparse(_ piece: Piece, _ offsets: [UInt32], _ values: [UInt8], _ buffer: Buffer) throws(ScanStop) {
        let size = rule.type.size
        let now = buffer.first(piece.length)
        let bad = try readPages(of: offsets.lazy.map { Int($0)..<Int($0) + size }, piece, into: now)
        var places: [UInt32] = [], new: [UInt8] = [], old: [UInt8] = []
        places.reserveCapacity(offsets.count)
        new.reserveCapacity(values.count)
        old.reserveCapacity(values.count)
        var next = 0
        for (index, place) in offsets.enumerated() {
            let offset = Int(place)
            // Both lists go up, so a bad range below this place is below all that follow.
            while next < bad.count, bad[next].upperBound <= offset { next += 1 }
            if next < bad.count, bad[next].lowerBound < offset + size { continue }
            places.append(place)
            new.append(contentsOf: now[offset..<offset + size])
            old.append(contentsOf: values[index * size..<(index + 1) * size])
        }
        countDropped(offsets.count - places.count)

        let hits = new.withUnsafeBytes { new in
            old.withUnsafeBytes { compare(rule, new, $0, starts: new.count, step: size) }
        }
        guard hits.count > 0 else { return }
        var foundPlaces: [UInt32] = [], foundValues: [UInt8] = []
        foundPlaces.reserveCapacity(hits.count)
        foundValues.reserveCapacity(hits.count * size)
        hits.forEachOffset { offset in
            foundPlaces.append(places[offset / size])
            foundValues.append(contentsOf: new[offset..<offset + size])
        }
        try add(piece, .sparse(offsets: foundPlaces, values: foundValues))
    }

    func compare(_ rule: ScanRule, _ now: UnsafeRawBufferPointer, _ old: UnsafeRawBufferPointer?, starts: Int,
                 step: Int) -> PieceHits {
        var hits = PieceHits()
        do { try PieceCompare.run(rule, piece: now, old: old, starts: starts, step: step, into: &hits, isWanted: { stopped == nil }) } catch {     // after a stop `run` gives back nothing
            // The session checked the step, and old bytes are always as long as the new ones.
            preconditionFailure("\(error)")
        }
        return hits
    }

    // MARK: Reading

    func loadOld(_ copy: OldCopy, into old: UnsafeMutableRawBufferPointer) throws(ScanStop) {
        let file = lock.withLock { base?.file }
        do { try copy.load(0..<old.count, from: file, into: old) } catch { throw .file(error) }
    }

    func countDropped(_ lost: Int) { lock.withLock { dropped += lost } }

    /// Reads only the pages of the piece that hold these places, given lowest first. Gives back what could not be read.
    func readPages(of places: some Sequence<Range<Int>>, _ piece: Piece,
                   into now: UnsafeMutableRawBufferPointer) throws(ScanStop) -> [Range<Int>] {
        var bad: [Range<Int>] = []
        var span: Range<Int>?
        for place in places {
            let low = max(0, pageStart(place.lowerBound, of: piece))
            let high = min(piece.length, pageStart(place.upperBound - 1, of: piece) + pageSize)
            if let open = span, low <= open.upperBound {
                span = open.lowerBound..<max(open.upperBound, high)
            } else {
                if let span { bad += try read(span, of: piece, into: now) }
                span = low..<high
            }
        }
        if let span { bad += try read(span, of: piece, into: now) }
        return bad
    }

    /// Start of the target's page that holds this byte of the piece; below 0 when the page starts before the piece.
    private func pageStart(_ offset: Int, of piece: Piece) -> Int {
        offset - Int((piece.address + UInt64(offset)) % UInt64(pageSize))
    }

    /// Fills this part of the piece. What fails or comes short is halved down to single pages; pages that still fail
    /// are filled with zeros and given back, lowest first.
    func read(_ range: Range<Int>, of piece: Piece,
              into buffer: UnsafeMutableRawBufferPointer) throws(ScanStop) -> [Range<Int>] {
        var bad: [Range<Int>] = [], open = [range]
        while let part = open.popLast() {
            try check()
            var count = 0
            do {
                count = try memory.read(piece.address + UInt64(part.lowerBound),
                                        into: UnsafeMutableRawBufferPointer(rebasing: buffer[part]))
            } catch {
                if error == .targetGone { throw .targetGone }
            }
            if count >= part.count { continue }
            // Whole pages in front that were read are good.
            let from = count > 0 ? max(part.lowerBound, pageStart(part.lowerBound + count, of: piece)) : part.lowerBound
            let rest = from..<part.upperBound
            let second = pageStart(from, of: piece) + pageSize
            if second >= rest.upperBound {
                memset(buffer.baseAddress! + rest.lowerBound, 0, rest.count)
                bad.append(rest)
            } else {
                let middle = max(second, pageStart(from + rest.count / 2, of: piece))
                open.append(middle..<rest.upperBound)
                open.append(from..<middle)
            }
        }
        // Bytes beyond the piece belong to the next one, which counts them.
        let lost = bad.reduce(0) { $0 + $1.clamped(to: 0..<piece.starts).count }
        lock.withLock { notRead += UInt64(lost) }
        return bad
    }

    /// The slots whose value lies in `range`, with one byte or more.
    func slots(touching range: Range<Int>, of slots: Int, size: Int, step: Int) -> Range<Int> {
        let low = range.lowerBound < size ? 0 : (range.lowerBound - size) / step + 1
        let high = (range.upperBound - 1) / step + 1
        return min(low, slots)..<max(min(low, slots), min(high, slots))
    }

    // MARK: Keeping

    private func keep(_ piece: Piece, _ hits: PieceHits, _ now: UnsafeRawBufferPointer) throws(ScanStop) {
        guard hits.count > 0 else { return }
        guard ScanBlock.isSparse(count: hits.count, slots: hits.slots) else {
            var copy = OldCopy(of: now)
            try write(&copy, now)
            return try add(piece, .dense(hits, copy))
        }
        let size = rule.type.size
        var offsets: [UInt32] = [], values: [UInt8] = []
        offsets.reserveCapacity(hits.count)
        values.reserveCapacity(hits.count * size)
        hits.forEachOffset { offset in
            offsets.append(UInt32(offset))
            values.append(contentsOf: now[offset..<offset + size])
        }
        try add(piece, .sparse(offsets: offsets, values: values))
    }

    /// Why these bytes may not go to the disk; nil when they may.
    private func refusal(of bytes: UInt64, pending: UInt64, used: UInt64, others: UInt64) -> ScanStop? {
        let limits = settings.limits, left = limits.disk - min(limits.disk, others)
        if bytes > left - min(left, used) { return .disk(limit: limits.disk) }
        let (needed, over) = limits.mustStayFree.addingReportingOverflow(bytes)
        let (sum, overToo) = needed.addingReportingOverflow(pending)
        return over || overToo || settings.freeSpace() < sum ? .freeSpace(mustStay: limits.mustStayFree) : nil
    }

    /// #3458: takes what is refused for want of room once more, with one kept result less each time. Under the lock.
    private func withRoom(_ refusal: () -> ScanStop?) -> ScanStop? {
        while let full = refusal() {
            guard shelf?.drop(chosen: chosen) != nil else { return full }
        }
        return nil
    }

    /// #3600: all of other sessions, and of our own what stays beside this scan.
    private var others: (disk: UInt64, memory: Int) {
        let own = shelf?.counted ?? (disk: 0, memory: 0), beside = beside()
        let (disk, isOver) = own.disk.addingReportingOverflow(beside.disk), (memory, isOverToo) = own.memory.addingReportingOverflow(beside.memory)
        return (isOver ? .max : disk, isOverToo ? .max : memory)
    }

    func write(_ copy: inout OldCopy, _ now: UnsafeRawBufferPointer) throws(ScanStop) {
        let bytes = UInt64(copy.stored)
        guard bytes > 0 else { return }
        let target: Result<OldValueFile, ScanStop> = lock.withLock {
            if let full = withRoom({ refusal(of: bytes, pending: pendingDisk, used: usedDisk, others: others.disk) }) { return .failure(full) }
            do throws(OldValueFault) {
                let file: OldValueFile
                if let made = self.file { file = made } else {
                    file = try OldValueFile(folder: settings.folder, calls: settings.calls, live: settings.files)
                }
                self.file = file
                usedDisk += bytes
                pendingDisk += bytes
                return .success(file)
            } catch { return .failure(.file(error)) }
        }
        let file = try target.get()
        copy.offset = file.room(for: copy.stored)
        do { try copy.write(now, to: file) } catch { throw .file(error) }
        lock.withLock { pendingDisk -= bytes }
    }

    /// Asked by a list before it grows, so that the limit counts for one piece too. Gives room for `least` bytes or more.
    func grow(_ least: Int) throws(ScanStop) -> Int {
        let limits = settings.limits
        let got: Int? = lock.withLock {
            func free() -> Int { limits.memory - others.memory - usedMemory - growing }
            guard withRoom({ least <= free() ? nil : .memory(limit: limits.memory) }) == nil else { return nil }
            let got = min(max(least, 1 << 16), free())
            growing += got
            return got
        }
        guard let got else { throw .memory(limit: limits.memory) }
        return got
    }

    func shrink(_ room: Int) { lock.withLock { growing -= room } }

    func add(_ piece: Piece, _ form: ScanBlock.Form) throws(ScanStop) {
        let block = ScanBlock(address: piece.address, starts: piece.starts, length: piece.length, form: form)
        let limits = settings.limits
        let full: ScanStop? = lock.withLock {
            if rule.kind != .unknown, block.count > limits.results - count { return .results(limit: limits.results) }
            if let full = withRoom({ block.memory > limits.memory - others.memory - usedMemory ? .memory(limit: limits.memory) : nil }) { return full }
            count += block.count
            usedMemory += block.memory
            blocks.append(block)
            return nil
        }
        if let full { throw full }
    }
}
