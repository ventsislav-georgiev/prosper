import Foundation

/// #3186: makes the file of a map from pairs that come in any order, from any thread, in memory of a fixed size.
///
/// Pairs are gathered, and whenever the room is full they are sorted both ways and laid down in a nameless file as two
/// runs. `finish` merges the runs of each order into the map. Until its last step nothing has the map's name, and an old
/// map of that name stays as it was. After an error or a cancel the writer is done: every later call gives that error.
public final class PointerMapWriter: @unchecked Sendable, PointerMapPrivate {
    public struct Limits: Sendable {
        /// For the pairs. The three tables and the pieces handed in come on top.
        public var memory: Int
        /// For the finished file. While it is written, as much again is needed.
        public var file: UInt64

        public init(memory: Int = 64 << 20, file: UInt64 = 20 << 30) { (self.memory, self.file) = (memory, file) }
    }

    private struct Run { var at: off_t, count: Int }
    private enum Phase { case open, closed, failed(PointerMapFault) }

    /// Read in one go from each run while merging.
    private static let block = 16_384 / PointerMapHead.pairSize

    private let file: URL
    private let mask: UInt64
    private let made: Date
    private let limits: Limits
    private let calls: PointerMapCalls
    let memory = PointerMapMemory()

    private let lock = NSLock()
    private let stop = NSLock()
    private var isStopped = false
    // All below under `lock`, or by `finish` alone once the phase is no longer open.
    private var phase = Phase.open
    private var scratch: OldValueFile?
    private var room: PointerKeys?
    private var filled = 0
    private var byValue: [Run] = [], byPlace: [Run] = []
    private var laidDown: UInt64 = 0
    var runs: Int { lock.withLock { byPlace.count } }

    public convenience init(file: URL, mask: UInt64, made: Date = Date(), limits: Limits = Limits()) throws(PointerMapFault) {
        try self.init(file: file, mask: mask, made: made, limits: limits, calls: PointerMapCalls())
    }

    init(file: URL, mask: UInt64, made: Date, limits: Limits, calls: PointerMapCalls) throws(PointerMapFault) {
        (self.file, self.mask, self.made, self.calls) = (file, mask, made, calls)
        self.limits = Limits(memory: max(limits.memory, 1 << 16), file: limits.file)
        let folder = file.deletingLastPathComponent()
        do { scratch = try OldValueFile(folder: folder, calls: calls.file) } catch { throw PointerMapFault(error) }
        // One that was there already may be open to others.
        guard chmod(folder.path, 0o700) == 0 else { throw .folder }
        PointerMapPassing.sweep(folder)
    }

    // MARK: Pairs

    /// From any thread; one at a time goes on. Pairs already there are kept once.
    public func add(_ pairs: [PointerPair]) throws(PointerMapFault) {
        lock.lock()
        defer { lock.unlock() }
        try isOpen()
        do throws(PointerMapFault) {
            try goOn()
            for pair in pairs {
                // Sorting takes half as much again beside the pairs.
                let keys = room ?? PointerKeys(self.limits.memory / 24, memory)
                room = keys
                keys.all[filled] = PointerKey(first: pair.place, second: pair.value)
                filled += 1
                if filled == keys.all.count { try layDown() }
            }
        } catch {
            end(.failed(error))
            throw error
        }
    }

    /// Ends the writing at its next step, in whichever call it is. Nothing is left of the new map. After the map has its
    /// name this does nothing.
    public func cancel() {
        stop.withLock { isStopped = true }
        // Nobody at work: let go of the disk now, not when somebody asks again.
        guard lock.try() else { return }
        if case .open = phase { end(.failed(.cancelled)) }
        lock.unlock()
    }

    private func goOn() throws(PointerMapFault) { if stop.withLock({ isStopped }) { throw .cancelled } }

    private func isOpen() throws(PointerMapFault) {
        switch phase {
        case .open: return
        case .closed: throw .closed
        case .failed(let fault): throw fault
        }
    }

    private func end(_ phase: Phase) {
        self.phase = phase
        (scratch, room, filled) = (nil, nil, 0)
    }

    private func layDown() throws(PointerMapFault) {
        guard filled > 0, let room else { return }
        try goOn()
        var keys = UnsafeMutableBufferPointer(rebasing: room.all[..<filled])
        keys.sort()
        var kept = 1
        for index in 1..<max(filled, 1) where keys[index] != keys[kept - 1] {
            keys[kept] = keys[index]
            kept += 1
        }
        keys = UnsafeMutableBufferPointer(rebasing: keys[..<kept])
        // Counted before doubles of different runs fall away, so a flood of the same pairs ends too.
        laidDown += UInt64(kept)
        guard PointerMap.size(ofPairs: laidDown) <= limits.file else { throw .tooLarge }
        byPlace.append(try lay(keys))
        for index in keys.indices { keys[index] = keys[index].swapped }
        keys.sort()
        byValue.append(try lay(keys))
        filled = 0
    }

    private func lay(_ keys: UnsafeMutableBufferPointer<PointerKey>) throws(PointerMapFault) -> Run {
        let bytes = UnsafeRawBufferPointer(keys)
        guard let scratch else { throw .closed }
        let at = scratch.room(for: bytes.count)
        do { try scratch.write(bytes, at: at) } catch { throw PointerMapFault(error) }
        return Run(at: at, count: keys.count)
    }

    // MARK: The map

    /// Writes the map, checks all of it, and only then gives it its name. Gives how many pairs it holds.
    @discardableResult
    public func finish(libraries: [PointerMapLibrary], regions: [PointerMapRegion],
                       names: [PointerMapName]) throws(PointerMapFault) -> Int {
        lock.lock()
        do throws(PointerMapFault) { try isOpen() } catch {
            lock.unlock()
            throw error
        }
        // From here on no other call touches anything but the stop.
        phase = .closed
        lock.unlock()
        let result = Result { () throws(PointerMapFault) in
            try write(PointerMapTables(libraries: libraries, regions: regions, names: names))
        }
        lock.withLock {
            if case .failure(let fault) = result { end(.failed(fault)) } else { end(.closed) }
        }
        return try result.get()
    }

    private func write(_ tables: PointerMapTables) throws(PointerMapFault) -> Int {
        try goOn()
        var head = PointerMapHead()
        guard tables.isWhole else { throw .notWhole }
        let tableBytes = try tables.encoded(into: &head)
        head.madeMilliseconds = Int64(exactly: (made.timeIntervalSince1970 * 1000).rounded()) ?? 0
        head.mask = mask
        try layDown()
        room = nil

        let new = try PointerMapPassingFile(beside: file, calls: calls)
        var at = UInt64(PointerMapHead.size), pairs: UInt64 = 0, sum: UInt64 = 0
        try merge(byValue) { keys throws(PointerMapFault) in
            try new.write(UnsafeRawBufferPointer(keys), at: at)
            at += UInt64(keys.count * PointerMapHead.pairSize)
            pairs += UInt64(keys.count)
            for key in keys { sum &+= PointerKey.mixed(place: key.second, value: key.first) }
        }
        (head.pairs, head.pairSum) = (pairs, sum)
        guard let layout = head.layout, layout.total <= limits.file, let bytes = head.encoded() else { throw .tooLarge }
        try merge(byPlace) { keys throws(PointerMapFault) in
            try new.write(UnsafeRawBufferPointer(keys), at: at)
            at += UInt64(keys.count * PointerMapHead.pairSize)
        }
        try new.write(tableBytes, at: at)
        // Last, so a file without all its parts has no mark.
        try new.write(bytes, at: 0)
        try goOn()
        try new.sync()
        do throws(PointerMapFault) {
            try PointerMap(opening: new.url, calls: calls).check { stop.withLock { isStopped } }
        } catch {
            // Damaged here means: a place outside the regions, or a value the mask should have cut.
            throw error == .damaged ? .notWhole : error
        }
        // The check has asked for a cancel last.
        try new.name(file)
        return Int(pairs)
    }

    /// All keys of the runs in order, each once, in pieces. More runs than the memory has room for are merged into fewer
    /// first.
    private func merge(_ runs: [Run], into take: (UnsafeBufferPointer<PointerKey>) throws(PointerMapFault) -> Void)
        throws(PointerMapFault) {
        let most = max(2, limits.memory / (Self.block * PointerMapHead.pairSize) - 1)
        var runs = runs
        while runs.count > most {
            let some = Array(runs.prefix(most))
            runs.removeFirst(most)
            guard let scratch else { throw .closed }
            var run = Run(at: scratch.room(for: some.reduce(0) { $0 + $1.count } * PointerMapHead.pairSize), count: 0)
            try mergeOnce(some) { keys throws(PointerMapFault) in
                let at = run.at + off_t(run.count * PointerMapHead.pairSize)
                do throws(OldValueFault) { try scratch.write(UnsafeRawBufferPointer(keys), at: at) } catch { throw PointerMapFault(error) }
                run.count += keys.count
            }
            runs.append(run)
        }
        try mergeOnce(runs, into: take)
    }

    private func mergeOnce(_ runs: [Run], into take: (UnsafeBufferPointer<PointerKey>) throws(PointerMapFault) -> Void)
        throws(PointerMapFault) {
        guard let scratch else { throw .closed }
        let readers = runs.map { Reader($0, of: scratch, PointerKeys(Self.block, memory)) }
        // The smallest at the front, and each not above the two at twice its place.
        var heap: [(key: PointerKey, run: Int)] = []
        for (index, reader) in readers.enumerated() {
            if let key = try reader.next() { heap.append((key, index)) }
        }
        heap.sort { $0.key < $1.key }
        let out = PointerKeys(Self.block, memory)
        var ready = 0, last: PointerKey?
        while let top = heap.first {
            if top.key != last {
                out.all[ready] = top.key
                last = top.key
                ready += 1
                if ready == out.all.count {
                    try goOn()
                    try take(UnsafeBufferPointer(out.all))
                    ready = 0
                }
            }
            let end = heap.removeLast()
            var moved = end
            if let key = try readers[top.run].next() {
                if !heap.isEmpty { heap.append(end) }
                moved = (key, top.run)
            }
            if heap.isEmpty {
                if moved.run == top.run, moved.key != top.key { heap = [moved] }
                continue
            }
            var at = 0
            while true {
                var child = 2 * at + 1
                guard child < heap.count else { break }
                if child + 1 < heap.count, heap[child + 1].key < heap[child].key { child += 1 }
                guard heap[child].key < moved.key else { break }
                heap[at] = heap[child]
                at = child
            }
            heap[at] = moved
        }
        try goOn()
        if ready > 0 { try take(UnsafeBufferPointer(rebasing: out.all[..<ready])) }
    }

    private final class Reader {
        private var run: Run
        private let file: OldValueFile
        private let keys: PointerKeys
        private var at = 0, loaded = 0

        init(_ run: Run, of file: OldValueFile, _ keys: PointerKeys) { (self.run, self.file, self.keys) = (run, file, keys) }

        func next() throws(PointerMapFault) -> PointerKey? {
            if at == loaded {
                guard run.count > 0 else { return nil }
                loaded = min(run.count, keys.all.count)
                let bytes = UnsafeMutableRawBufferPointer(UnsafeMutableBufferPointer(rebasing: keys.all[..<loaded]))
                do { try file.read(into: bytes, at: run.at) } catch { throw PointerMapFault(error) }
                run.at += off_t(bytes.count)
                run.count -= loaded
                at = 0
            }
            defer { at += 1 }
            return keys.all[at]
        }
    }
}

/// How many bytes of pairs are held now, and the most there ever were.
final class PointerMapMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = (now: 0, peak: 0)
    var now: Int { lock.withLock { bytes.now } }
    var peak: Int { lock.withLock { bytes.peak } }
    func add(_ count: Int) { lock.withLock { bytes.now += count; bytes.peak = max(bytes.peak, bytes.now) } }
}

/// Room for so many pairs. What is in it before it is filled is not looked at.
private final class PointerKeys {
    let all: UnsafeMutableBufferPointer<PointerKey>
    private let memory: PointerMapMemory

    init(_ count: Int, _ memory: PointerMapMemory) {
        all = .allocate(capacity: count)
        self.memory = memory
        memory.add(count * PointerMapHead.pairSize)
    }

    deinit {
        memory.add(-all.count * PointerMapHead.pairSize)
        all.deallocate()
    }
}
