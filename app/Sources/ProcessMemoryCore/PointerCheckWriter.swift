import Foundation

extension PointerMapCalls {
    /// The new file gets its name only while nothing has it.
    static var neverOver: PointerMapCalls {
        var calls = PointerMapCalls()
        calls.rename = { from, to in
            if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
            // A disk that cannot do both in one step.
            guard errno == ENOTSUP else { return -1 }
            var info = stat()
            guard lstat(to, &info) != 0 else {
                errno = EEXIST
                return -1
            }
            return Foundation.rename(from, to)
        }
        return calls
    }
}

/// #3480: some of the rows of one results file as a new one, under the rules of `PointerResultsWriter`: a folder of Process
/// Lab's own, its limits, one block in memory, no name until the whole file was read back.
///
/// Rows come from the old file and not from a map, so they can name a library that is not there now. Without room for all of
/// them there is no file: paths that were left out would look like paths that missed. The old one is still there.
///
/// For one thread. Let go before `finish` has ended, it leaves nothing.
final class PointerCheckWriter: PointerMapPrivate {
    private let file: URL
    private let libraries: [PointerResultsLibrary]
    private let depth: Int
    private let rowSize: UInt64
    private let limits: PointerResultsWriter.Limits
    private let block: Int
    private let calls: PointerMapCalls
    private let new: PointerMapPassingFile

    private var head = PointerResultsHead()
    private var tables: PointerResultsTables
    private var tableSize: UInt64
    /// Of a library of the old file: its number here, and its segments'.
    private var numbers: [Int: (library: Int, segments: [Int: Int])] = [:]
    private var rows = PointerMapBytes()
    private var at = UInt64(PointerMapHead.size)
    private var room: UInt64?

    /// `libraries`: those of the old file in its order, as the new one is to tell of them.
    init(file: URL, old: PointerResults, libraries: [PointerResultsLibrary], limits: PointerResultsWriter.Limits, block: Int,
         calls: PointerMapCalls) throws(PointerMapFault) {
        (self.file, self.libraries, self.limits, self.block, self.calls) = (file, libraries, limits, block, calls)
        depth = old.settings.depth
        rowSize = PointerResultsRow.size(depth: depth)
        tables = PointerResultsTables(settings: old.settings)
        tableSize = UInt64(try PointerResultsTables.encoded(old.settings).count)
        head.mapMilliseconds = PointerMapHead.milliseconds(old.mapMade)
        (head.program, head.target, head.end, head.depth) = (old.program, old.target, old.end, UInt32(depth))
        head.starts = UInt32(clamping: old.starts ?? 0)
        try PointerMapPassing.prepare(file.deletingLastPathComponent())
        new = try PointerMapPassingFile(beside: file, calls: calls)
        try takeRoom(for: 0)
    }

    /// `offset`: of the start, which may have been moved. The rest is as in the old file.
    func add(_ path: PointerResultsPath, offset: UInt64) throws(PointerMapFault) {
        let known = numbers[path.library], source = libraries[path.library]
        let new = known?.segments[path.segment] == nil ? source.segments[path.segment] : nil
        let more = (known == nil ? source.size : 0) + (new?.size ?? 0)
        try takeRoom(for: rowSize + more)
        tableSize += more
        let number = new.map { take(path, source, $0) } ?? (known?.library ?? 0, known?.segments[path.segment] ?? 0)
        put(PointerResultsRow.first(library: number.0, segment: number.1, count: path.offsets.count))
        put(offset)
        for index in 0..<depth { put(index < path.offsets.count ? UInt64(bitPattern: path.offsets[index]) : 0) }
        head.count += 1
        if rows.bytes.count + Int(rowSize) > block { try layDown() }
    }

    private func take(_ path: PointerResultsPath, _ source: PointerResultsLibrary, _ segment: PointerResultsSegment) -> (Int, Int) {
        var entry = numbers[path.library] ?? (tables.libraries.count, [:])
        if entry.library == tables.libraries.count {
            var library = source
            library.segments = []
            tables.libraries.append(library)
        }
        let number = tables.libraries[entry.library].segments.count
        tables.libraries[entry.library].segments.append(segment)
        entry.segments[path.segment] = number
        numbers[path.library] = entry
        return (entry.library, number)
    }

    /// The head and the tables are written last, so their room is still to be taken. The disk is asked once for each block.
    private func takeRoom(for more: UInt64) throws(PointerMapFault) {
        let free = room ?? calls.free(file.deletingLastPathComponent())
        room = free
        let unwritten = UInt64(PointerMapHead.size) + tableSize + UInt64(rows.bytes.count) + more
        guard at - UInt64(PointerMapHead.size) + unwritten <= limits.file else { throw .tooLarge }
        guard free > limits.free, unwritten <= free - limits.free else { throw .diskFull }
    }

    private func put(_ word: UInt64) {
        rows.put(word)
        head.rowSum = PointerResultsRow.sum(head.rowSum, word)
    }

    private func layDown() throws(PointerMapFault) {
        try new.write(rows.bytes, at: at)
        at += UInt64(rows.bytes.count)
        rows.bytes.removeAll(keepingCapacity: true)
        room = nil
    }

    /// Writes what is left, reads the whole file back, and only then gives it its name.
    func finish(_ checked: PointerResultsChecked, isCancelled: () -> Bool) throws(PointerMapFault) {
        head.checked = checked
        let tableBytes = try tables.encoded(into: &head)
        try layDown()
        guard let bytes = head.encoded() else { throw .tooLarge }
        try new.write(tableBytes, at: at)
        // Last, so a file without all its parts has no mark.
        try new.write(bytes, at: 0)
        if isCancelled() { throw .cancelled }
        try new.sync()
        do throws(PointerMapFault) {
            try PointerResults(opening: new.url, calls: calls).check(isCancelled: isCancelled)
        } catch {
            throw error == .cancelled || error == .diskFull ? error : .cannotWrite
        }
        // The check has asked for a stop last.
        try new.name(file)
    }
}
