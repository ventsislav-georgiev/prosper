import Foundation

/// #3193: takes the paths of a search on a map, from any thread, and makes their file. Holds one block of them.
///
/// The file goes into a FOLDER OF PROCESS LAB'S OWN. That folder is made when it is missing, set to 0700, left out of
/// backups, and swept of what a crash left. Never hand in a file in a folder a person chose.
///
/// Until the last step of `finish` nothing has the file's name, and an old file of that name stays as it was. When there is
/// no room for more, `add` says so and `finish` keeps what there is. After an error or `discard` the writer is done: every
/// later call gives that error. A writer that is let go leaves nothing.
public final class PointerResultsWriter: @unchecked Sendable, PointerMapPrivate {
    public struct Limits: Sendable {
        /// For the finished file.
        public var file: UInt64
        /// What has to stay free on the disk. Asked once for each block, so others can take up to a block of it unseen.
        public var free: UInt64

        public init(file: UInt64 = 20 << 30, free: UInt64 = 10 << 30) { (self.file, self.free) = (file, free) }
    }

    private enum Phase { case open, closed, failed(PointerMapFault) }

    private let file: URL
    private let map: PointerMap
    private let depth: Int
    private let rowSize: UInt64
    private let block: Int
    private let calls: PointerMapCalls

    private let lock = NSLock()
    private let stop = NSLock()
    private var isStopped = false
    // All below under `lock`, or by `finish` alone once the phase is no longer open.
    private var limits: Limits
    private var phase = Phase.open
    private var new: PointerMapPassingFile?
    private var head = PointerResultsHead()
    private var tables: PointerResultsTables
    private var tableSize: UInt64
    /// Of a library of the map: its number here, and its segments'.
    private var numbers: [Int: (library: Int, segments: [Int: Int])] = [:]
    /// Rows not yet written, and where they go.
    private var rows = PointerMapBytes()
    private var at = UInt64(PointerMapHead.size)
    /// What may still be written, as of the beginning of this block.
    private var room: UInt64?
    private var full: Lack?
    private var isFull: Bool { full != nil }

    /// #3478: what a path had no room in.
    enum Lack: Sendable { case file, free }
    /// Not nil: `add` takes no more until `goOn`.
    var lack: Lack? { lock.withLock { full } }

    /// #3628: where a library of the file, at its place here, and each of its segments are in the map.
    struct Source: Sendable, PointerMapPrivate { let library: Int, segments: [Int] }
    /// Of all paths taken so far, also after `finish`.
    var sources: [Source] {
        lock.withLock {
            numbers.sorted { $0.value.library < $1.value.library }.map { one in
                Source(library: one.key, segments: one.value.segments.sorted { $0.value < $1.value }.map(\.key))
            }
        }
    }

    /// Paths taken so far.
    public var count: Int { counted {} }

    /// `meanwhile`: for a row, while this has the lock.
    func counted(_ meanwhile: () -> Void) -> Int {
        // As in `add`: a `discard` that came while this held the lock leaves the end to this.
        defer { if stop.withLock({ isStopped }) { letGo() } }
        return lock.withLock {
            meanwhile()
            return Int(head.count)
        }
    }

    /// `target`: the address the search begins at. `starts`: see `PointerComparison.starts`; one without a comparison.
    /// Throws when the limits leave no room for a file without paths.
    public convenience init(file: URL, map: PointerMap, target: UInt64, settings: PointerSearchSettings, starts: Int = 1,
                            limits: Limits = Limits()) throws(PointerMapFault) {
        try self.init(file: file, map: map, target: target, settings: settings, starts: starts, limits: limits, block: 1 << 20,
                      calls: PointerMapCalls())
    }

    init(file: URL, map: PointerMap, target: UInt64, settings: PointerSearchSettings, starts: Int = 1, limits: Limits, block: Int,
         calls: PointerMapCalls) throws(PointerMapFault) {
        (self.file, self.map, self.limits, self.block, self.calls) = (file, map, limits, block, calls)
        depth = settings.depth
        tables = PointerResultsTables(settings: settings)
        // Before the size of a row: that is right for a depth that is.
        guard settings.faults.isEmpty else { throw .notWhole }
        rowSize = PointerResultsRow.size(depth: settings.depth)
        tableSize = UInt64(try PointerResultsTables.encoded(settings).count)
        head.mapMilliseconds = PointerMapHead.milliseconds(map.made)
        (head.program, head.target, head.depth) = (map.program, target, UInt32(settings.depth))
        head.starts = UInt32(clamping: starts)
        let folder = file.deletingLastPathComponent(), least = UInt64(PointerMapHead.size) + tableSize
        try PointerMapPassing.prepare(folder)
        guard least <= limits.file else { throw .tooLarge }
        guard least <= Self.room(folder, limits, calls) else { throw .diskFull }
        new = try PointerMapPassingFile(beside: file, calls: calls)
    }

    private static func room(_ folder: URL, _ limits: Limits, _ calls: PointerMapCalls) -> UInt64 {
        let free = calls.free(folder)
        return free > limits.free ? free - limits.free : 0
    }

    // MARK: Paths

    /// From any thread; one at a time goes on. False: there is no room for more, as many of these as fitted were taken, and
    /// `finish` is what is left to do.
    @discardableResult
    public func add(_ paths: [PointerPath]) throws(PointerMapFault) -> Bool {
        // A `discard` that came while this held the lock leaves the end to this.
        defer { if stop.withLock({ isStopped }) { letGo() } }
        lock.lock()
        defer { lock.unlock() }
        try isOpen()
        do throws(PointerMapFault) {
            try goOn()
            for path in paths {
                guard !isFull else { return false }
                try add(path)
            }
        } catch {
            end(.failed(error))
            throw error
        }
        return !isFull
    }

    private func add(_ path: PointerPath) throws(PointerMapFault) {
        guard (1...depth).contains(path.offsets.count), map.address(of: path.start) != nil else { throw .notWhole }
        let known = numbers[path.start.library], segment = known?.segments[path.start.segment]
        let source = map.libraries[path.start.library]
        var more = rowSize
        if known == nil { more += PointerResultsLibrary(source).size }
        let new = segment == nil ? PointerResultsSegment(path.start.segment, of: source) : nil
        // Neither: it begins before its library, so it has no distance from there.
        guard segment != nil || new != nil else { throw .notWhole }
        more += new?.size ?? 0

        let room = room ?? Self.room(file.deletingLastPathComponent(), limits, calls)
        self.room = room
        // The head and the tables are written last, so their room is still to be taken.
        let unwritten = UInt64(PointerMapHead.size) + tableSize + UInt64(rows.bytes.count)
        guard at - UInt64(PointerMapHead.size) + unwritten + more <= limits.file, unwritten + more <= room else {
            full = unwritten + more <= room ? .file : .free
            return
        }
        tableSize += more - rowSize
        let number = new.map { take(path.start, source, $0) } ?? (known?.library ?? 0, segment ?? 0)
        put(PointerResultsRow.first(library: number.0, segment: number.1, count: path.offsets.count))
        put(path.start.offset)
        for index in 0..<depth { put(index < path.offsets.count ? UInt64(bitPattern: path.offsets[index]) : 0) }
        head.count += 1
        if rows.bytes.count + Int(rowSize) > block { try layDown() }
    }

    /// #3478: takes paths again, with these limits. The free space is asked for anew. The file will say `mostPaths`, so it is the one a
    /// search with these limits from the start would have made.
    func goOn(limits: Limits, mostPaths: Int) throws(PointerMapFault) {
        lock.lock()
        // As in `add`.
        defer {
            lock.unlock()
            if stop.withLock({ isStopped }) { letGo() }
        }
        try isOpen()
        var settings = tables.settings
        settings.mostPaths = mostPaths
        guard settings.faults.isEmpty else { throw .notWhole }
        let before = UInt64(try PointerResultsTables.encoded(tables.settings).count), after = UInt64(try PointerResultsTables.encoded(settings).count)
        tableSize = tableSize - before + after
        (tables.settings, self.limits, room, full) = (settings, limits, nil, nil)
    }

    /// Gives a segment that was not met before its number, and its library if need be.
    private func take(_ start: PointerMapSpot, _ source: PointerMapLibrary, _ segment: PointerResultsSegment) -> (Int, Int) {
        var entry = numbers[start.library] ?? (tables.libraries.count, [:])
        if entry.library == tables.libraries.count { tables.libraries.append(PointerResultsLibrary(source)) }
        let number = tables.libraries[entry.library].segments.count
        tables.libraries[entry.library].segments.append(segment)
        entry.segments[start.segment] = number
        numbers[start.library] = entry
        return (entry.library, number)
    }

    private func put(_ word: UInt64) {
        rows.put(word)
        head.rowSum = PointerResultsRow.sum(head.rowSum, word)
    }

    private func layDown() throws(PointerMapFault) {
        try goOn()
        guard let new else { throw .closed }
        try new.write(rows.bytes, at: at)
        at += UInt64(rows.bytes.count)
        rows.bytes.removeAll(keepingCapacity: true)
        room = nil
    }

    // MARK: The end

    /// Throws all away, at the next step of whichever call is at work. After the file has its name, or after an error, this
    /// does nothing. A search that was cancelled calls `finish`: what it found is worth keeping.
    public func discard() {
        stop.withLock { isStopped = true }
        letGo()
    }

    private func letGo() {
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
        (new, rows) = (nil, PointerMapBytes())
    }

    /// Writes what is left, checks the whole file, and only then gives it its name. Gives the end that stands in it: `disk`
    /// instead of `end` when paths had to be left out.
    @discardableResult
    public func finish(_ end: PointerResultsEnd) throws(PointerMapFault) -> PointerResultsEnd {
        lock.lock()
        do throws(PointerMapFault) { try isOpen() } catch {
            lock.unlock()
            throw error
        }
        // From here on no other call touches anything but the stop.
        phase = .closed
        lock.unlock()
        let result = Result { () throws(PointerMapFault) in try write(isFull ? .disk : end) }
        lock.withLock {
            if case .failure(let fault) = result { self.end(.failed(fault)) } else { self.end(.closed) }
        }
        return try result.get()
    }

    private func write(_ end: PointerResultsEnd) throws(PointerMapFault) -> PointerResultsEnd {
        var head = head
        head.end = end
        let tableBytes = try tables.encoded(into: &head)
        try layDown()
        guard let new, let bytes = head.encoded() else { throw .tooLarge }
        try new.write(tableBytes, at: at)
        // Last, so a file without all its parts has no mark.
        try new.write(bytes, at: 0)
        try goOn()
        try new.sync()
        do throws(PointerMapFault) {
            try PointerResults(opening: new.url, calls: calls).check { stop.withLock { isStopped } }
        } catch {
            // Every path was looked at before it was taken, so what cannot be read back was not kept by the disk.
            throw error == .cancelled || error == .diskFull ? error : .cannotWrite
        }
        // The check has asked for a stop last.
        try new.name(file)
        return end
    }
}
