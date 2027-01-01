import Foundation

/// #3514: one look through the memory of a running program for its texts. `run` works on the caller's thread until it ends, once; the
/// rest is for any thread.
package final class MemoryTextsJob: @unchecked Sendable, PointerMapPrivate {
    /// The program. A seam: a test replaces single calls.
    package struct Source: Sendable, PointerMapPrivate {
        var memory: any TargetMemory
        var map: @Sendable (RegionFilter, MemoryKinds) throws(ReadFault) -> MachMap
        package init(_ reader: MachReader) {
            memory = reader
            map = { filter, memory throws(ReadFault) in try reader.map(filter, memory) }
        }
        init(memory: any TargetMemory, map: @escaping @Sendable (RegionFilter, MemoryKinds) throws(ReadFault) -> MachMap) { (self.memory, self.map) = (memory, map) }
    }

    package enum Outcome: Sendable, PointerMapPrivate {
        case found(MemoryTextsHeld, MemoryTextsFound)
        case stopped(MemoryTextsStop)
        /// The program ended.
        case gone
    }

    static let piece = 1 << 20

    package let wish: MemoryTextsWish
    private let source: Source, limits: MemoryTextsLimits
    private let lock = NSLock()
    // All under `lock`.
    private var isCancelled = false, done: UInt64 = 0, all: UInt64 = 0, texts = 0

    package init(_ source: Source, _ wish: MemoryTextsWish, limits: MemoryTextsLimits = .init()) { (self.source, self.wish, self.limits) = (source, wish, limits) }

    package var progress: MemoryTextsProgress { lock.withLock { MemoryTextsProgress(number: wish.number, done: done, all: all, texts: UInt64(texts)) } }

    /// What was found until then stays.
    package func cancel() { lock.withLock { isCancelled = true } }
    private var isWanted: Bool { lock.withLock { !isCancelled } }

    package func run() -> Outcome {
        let map: MachMap
        do throws(ReadFault) { map = try source.map(wish.filter, wish.memory) } catch { return error == .targetGone ? .gone : .stopped(.unreadable) }
        let ranges = AddressRange.joined(map.regions.map(\.memory))
        guard !ranges.isEmpty else { return .stopped(map.isWhole ? .nothingToRead : .unreadable) }
        lock.withLock { all = ranges.reduce(0) { $0 + $1.size } }   // they do not overlap, so the sum fits
        var finder = MemoryTextFinder(least: wish.least, typed: wish.typed, forms: wish.forms, limits: limits), notRead: UInt64 = 0
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.piece, alignment: 16)
        defer { room.deallocate() }
        work: for range in ranges {
            var at = range.start
            while at < range.end {
                guard isWanted else { break work }
                let count = Int(min(UInt64(Self.piece), range.end - at))
                do throws(ReadFault) { try look(at, count, room, &finder, &notRead) } catch { return .gone }
                // Cancelled inside the piece: that was not looked at whole.
                guard isWanted || finder.full != nil else { break work }
                at += UInt64(count)
                lock.withLock { (done, texts) = (done + UInt64(count), finder.places.count) }
                if finder.full != nil { break work }
            }
            finder.end()
        }
        // Cancelled, what is open is not looked at any more: nobody knows where it would have ended.
        let isDone = lock.withLock { done == all }
        if isDone { finder.end() }
        let end = finder.full ?? (isDone ? .done : .cancelled)
        return .found(MemoryTextsHeld(number: wish.number, places: finder.places), MemoryTextsFound(number: wish.number, count: UInt64(finder.places.count), end: end, notRead: notRead))
    }

    /// Throws only `.targetGone`. What cannot be read as a whole is read page by page; a page that cannot be read ends a text.
    private func look(_ start: UInt64, _ count: Int, _ room: UnsafeMutableRawBufferPointer, _ finder: inout MemoryTextFinder, _ notRead: inout UInt64) throws(ReadFault) {
        if try read(start, count, room) {
            _ = finder.take(UnsafeRawBufferPointer(rebasing: room[..<count]), at: start) { isWanted }
            return
        }
        let size = UInt64(source.memory.pageSize)
        var at = start
        while at - start < UInt64(count), isWanted, finder.full == nil {
            let part = Int(min(size - at % size, UInt64(count) - (at - start)))
            if try read(at, part, room) {
                _ = finder.take(UnsafeRawBufferPointer(rebasing: room[..<part]), at: at) { isWanted }
            } else {
                finder.end()
                notRead += UInt64(part)
            }
            at += UInt64(part)
        }
    }

    private func read(_ address: UInt64, _ count: Int, _ room: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Bool {
        do throws(ReadFault) { return try source.memory.read(address, into: UnsafeMutableRawBufferPointer(rebasing: room[..<count])) == count } catch {
            if error == .targetGone { throw error }
            return false
        }
    }
}

/// Where the texts of one start lie, by address. Never a text.
package struct MemoryTextsHeld: Sendable, PointerMapPrivate {
    package let number: UInt32
    let places: [MemoryTextFinder.Place]
    package var count: Int { places.count }

    /// `room`: bytes of the answer; `read`: of the program, now. nil: it cannot be read.
    package func page(from: Int, count: Int, room: Int, read: (UInt64, Int) throws(ReadFault) -> [UInt8]?) throws(ReadFault) -> MemoryTextsPage {
        var rows: [MemoryText] = [], left = room
        if from >= 0, from < places.count {
            for place in places[from...].prefix(count) {
                let wanted = MemoryTextFinder.wanted(place.length)
                let now: MemoryText.Now = if let bytes = try read(place.address, wanted) {
                    MemoryTextFinder.shown(bytes, place.form, isAll: wanted == Int(place.length)).map { .text($0) } ?? .noText
                } else { .unreadable }
                // 18 bytes before them on the wire.
                left -= 18
                if case .text(let bytes) = now { left -= bytes.count }
                guard left >= 0 else { break }
                rows.append(MemoryText(address: place.address, length: place.length, form: place.form, now: now))
            }
        }
        return MemoryTextsPage(number: number, count: places.count, rows: rows)
    }
}
