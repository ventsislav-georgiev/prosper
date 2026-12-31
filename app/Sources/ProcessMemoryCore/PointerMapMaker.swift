import Foundation

/// #3463: makes the map of a program while it runs. The program is never held: what it changes meanwhile is in the map as
/// it was when its piece was read.
///
/// `run` works on the caller's thread and helpers of the system until it ends, once. The rest is for any thread.
public final class PointerMapMaker: @unchecked Sendable, PointerMapPrivate {
    private struct Piece: PointerMapPrivate { let address: UInt64, starts: Int, length: Int }

    /// Room for one piece and what is read beyond it.
    private final class Room {
        let bytes: UnsafeMutableRawBufferPointer
        private let live: LiveCount

        init(_ settings: PointerMapSettings) {
            bytes = .allocate(byteCount: settings.pieceSize + PointerMapMaker.beyond, alignment: 16_384)
            live = settings.buffers
            live.add()
        }

        deinit {
            bytes.deallocate()
            live.drop()
        }
    }

    /// Bytes read beyond a piece, so that a value over its border is whole.
    private static let beyond = 7

    private let memory: any TargetMemory
    private let ground: PointerMapGround
    private let libraries: [PointerMapLibrary]
    private let names: [PointerMapName]
    private let file: URL
    private let settings: PointerMapSettings
    private let pageSize: Int

    private let lock = NSLock()
    // All below under `lock`.
    private var now = PointerMapProgress()
    private var reason: PointerMapStop?
    private var hasBegun = false
    private var at: (run: Int, address: UInt64)
    private var held: PointerMapWriter?
    var writer: PointerMapWriter? { lock.withLock { held } }

    /// - Parameters:
    ///   - regions: what the program has, best by `PointerMapSettings.filter`; the settings choose from it.
    ///   - libraries: see `PointerMapLibrary.all`. Their data is taken, and paths can start in them.
    ///   - names: rows of the person's list and their addresses now.
    ///   - file: in a folder of Process Lab's own, for nothing but maps: the writer closes it to others.
    public init(memory: any TargetMemory, regions: [MachRegion], libraries: [PointerMapLibrary], names: [PointerMapName] = [],
                file: URL, settings: PointerMapSettings) {
        (self.memory, self.libraries, self.names, self.file, self.settings) = (memory, libraries, names, file, settings)
        ground = PointerMapGround(regions, libraries, settings)
        pageSize = min(max(1, memory.pageSize), 1 << 30)
        at = (0, ground.runs.first?.start ?? 0)
        // The runs lie apart, so their sum fits.
        now.all = ground.runs.reduce(0) { $0 + $1.size }
    }

    public var progress: PointerMapProgress { lock.withLock { now } }

    /// Ends the work within one piece, and leaves no file. After the map has its name this does nothing.
    public func cancel() {
        stop(.cancelled)
        writer?.cancel()
    }

    /// The first reason stays.
    private func stop(_ why: PointerMapStop) { lock.withLock { reason = reason ?? why } }

    private func check() throws(PointerMapStop) { if let reason = lock.withLock({ reason }) { throw reason } }

    public func run() -> PointerMapEnd {
        let isFirst = lock.withLock {
            defer { hasBegun = true }
            return !hasBegun
        }
        guard isFirst else { return .stopped(.file(.closed)) }
        do throws(PointerMapStop) {
            let writer = try begin()
            DispatchQueue.concurrentPerform(iterations: max(1, settings.workers)) { _ in work(writer) }
            do throws(PointerMapStop) { try check() } catch {
                // Lets go of the disk; the reason is already known.
                writer.cancel()
                throw error
            }
            lock.withLock { now.isWriting = true }
            do throws(PointerMapFault) {
                try writer.finish(libraries: libraries, regions: ground.regions, names: names)
            } catch { throw stop(for: error) }
            return .done(progress)
        } catch { return .stopped(error) }
    }

    private func begin() throws(PointerMapStop) -> PointerMapWriter {
        guard PointerMapSettings.steps.contains(settings.step) else { throw .badStep }
        guard !ground.runs.isEmpty else { throw .nothingToRead }
        try check()
        try checkRoom(for: 0)
        let writer: PointerMapWriter
        do throws(PointerMapFault) {
            writer = try PointerMapWriter(file: file, mask: settings.mask, made: Date(), limits: settings.limits, calls: settings.calls)
        } catch { throw stop(for: error) }
        // A cancel before this did not know the writer, and is seen by the first look of each worker.
        lock.withLock { held = writer }
        return writer
    }

    private func stop(for fault: PointerMapFault) -> PointerMapStop {
        switch fault {
        case .cancelled: .cancelled
        case .tooLarge: .size(limit: settings.limits.file)
        default: .file(fault)
        }
    }

    // MARK: One worker

    private func work(_ writer: PointerMapWriter) {
        let room = Room(settings)
        var lot: [PointerPair] = []
        lot.reserveCapacity(settings.lot)
        do throws(PointerMapStop) {
            while let piece = try nextPiece() {
                for part in try read(piece, into: room.bytes) {
                    try ground.pointers(in: UnsafeRawBufferPointer(rebasing: room.bytes[part]), at: piece.address + UInt64(part.lowerBound),
                                        before: piece.starts - part.lowerBound, settings) { pair throws(PointerMapStop) in
                        lot.append(pair)
                        if lot.count == settings.lot { try hand(&lot, to: writer) }
                    }
                }
                lock.withLock { now.done += UInt64(piece.starts) }
            }
            try hand(&lot, to: writer)
        } catch { stop(error) }
    }

    private func nextPiece() throws(PointerMapStop) -> Piece? {
        try check()
        return lock.withLock {
            guard at.run < ground.runs.count else { return nil }
            let left = ground.runs[at.run].end - at.address
            let starts = Int(min(UInt64(settings.pieceSize), left))
            let piece = Piece(address: at.address, starts: starts,
                              length: starts + Int(min(UInt64(Self.beyond), left - UInt64(starts))))
            at.address += UInt64(starts)
            if at.address == ground.runs[at.run].end {
                at.run += 1
                if at.run < ground.runs.count { at.address = ground.runs[at.run].start }
            }
            return piece
        }
    }

    /// Fills the piece and gives the parts that could be read, lowest first. What fails or comes short is halved down to
    /// single pages.
    private func read(_ piece: Piece, into buffer: UnsafeMutableRawBufferPointer) throws(PointerMapStop) -> [Range<Int>] {
        var good: [Range<Int>] = [], lost = 0, open = [0..<piece.length]
        func pageStart(_ offset: Int) -> Int { offset - Int((piece.address + UInt64(offset)) % UInt64(pageSize)) }
        while let part = open.popLast() {
            try check()
            var count = 0
            do throws(ReadFault) {
                count = try memory.read(piece.address + UInt64(part.lowerBound), into: UnsafeMutableRawBufferPointer(rebasing: buffer[part]))
            } catch {
                if error == .targetGone { throw .targetGone }
            }
            // Whole pages in front that were read are good.
            let from = count >= part.count ? part.upperBound : count > 0 ? max(part.lowerBound, pageStart(part.lowerBound + count)) : part.lowerBound
            if from > part.lowerBound {
                if let last = good.last, last.upperBound == part.lowerBound {
                    good[good.count - 1] = last.lowerBound..<from
                } else {
                    good.append(part.lowerBound..<from)
                }
            }
            guard from < part.upperBound else { continue }
            let second = pageStart(from) + pageSize
            if second >= part.upperBound {
                // Bytes beyond the piece belong to the next one, which counts them.
                lost += (from..<part.upperBound).clamped(to: 0..<piece.starts).count
            } else {
                let middle = max(second, pageStart(from + (part.upperBound - from) / 2))
                open.append(middle..<part.upperBound)
                open.append(from..<middle)
            }
        }
        if lost > 0 { lock.withLock { now.notRead += UInt64(lost) } }
        return good
    }

    // MARK: Keeping

    private func hand(_ lot: inout [PointerPair], to writer: PointerMapWriter) throws(PointerMapStop) {
        guard !lot.isEmpty else { return }
        try checkRoom(for: UInt64(lot.count))
        do throws(PointerMapFault) { try writer.add(lot) } catch { throw stop(for: error) }
        lot.removeAll(keepingCapacity: true)
    }

    /// Counts the pairs, and looks whether the disk has room for them: for those the writer still has in memory, and for
    /// the file, which is written while all that is already on the disk still lies there.
    private func checkRoom(for pairs: UInt64) throws(PointerMapStop) {
        let all = lock.withLock {
            now.pairs += pairs
            return now.pairs
        }
        // It gathers a pair for each 24 bytes of its limit, and lays each down as 32.
        let size = PointerMap.size(ofPairs: all), inMemory = min(size, UInt64(max(0, settings.limits.memory)) / 3 * 4)
        let needed = [size, inMemory, settings.mustStayFree].reduce(UInt64(0)) { sum, part in
            let (sum, over) = sum.addingReportingOverflow(part)
            return over ? .max : sum
        }
        let free = settings.freeSpace?() ?? settings.calls.free(file.deletingLastPathComponent())
        guard free >= needed else { throw .freeSpace(mustStay: settings.mustStayFree) }
    }
}
