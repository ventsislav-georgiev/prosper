import Darwin
import Foundation
import os
import ProcessMemoryCore

/// #3490: one file that a person chose, open for reading only and only as long as its window. Its calls can stand still (a disk that
/// does not answer), so each file has a queue of its own, and nothing is called on the main thread. It is never mapped: a file that
/// gets shorter under a map ends the program.
final class ProcessLabFileReader: ProcessLabBytesMemory, @unchecked Sendable {
    struct ID: Hashable, Sendable { let device: dev_t, number: ino_t }
    enum Fate: Equatable, Sendable { case there, replaced, gone }
    /// What the file is at one moment. Another size or time: its bytes may be others.
    struct Look: Equatable, Sendable {
        let size: UInt64, fate: Fate
        fileprivate let times: [Int]
    }
    struct Refusal: Error, Equatable, Sendable { let words: String }
    /// Told on the queue just before each call.
    enum Step: Equatable, Sendable { case open, look, read, close }
    /// Bytes of an answer that is kept for the next beat: what a view asks for at each (`ByteViewModel.mostLive`).
    private static let short = 64 << 10

    let id: ID, first: Look
    private let path: String, queue: DispatchQueue, will: @Sendable (Step) -> Void
    /// These three: on the queue only. -1: closed.
    private var file: Int32
    private var now: Look
    /// The last short answer, and what the file was then: while it is the same nothing is read.
    private var last: (range: ClosedRange<UInt64>, look: Look, seen: SeenBytes)?

    /// On the queue.
    private init(_ path: String, _ queue: DispatchQueue, _ will: @escaping @Sendable (Step) -> Void) throws(Refusal) {
        will(.open)
        var info = stat()
        guard stat(path, &info) == 0 else { throw Self.refusal(errno) }
        // Asked before it is opened, since opening a device can do something. What came to its place meanwhile is not waited for.
        if let words = Self.whyNot(info.st_mode) { throw Refusal(words: words) }
        let file = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Self.refusal(errno) }
        guard fstat(file, &info) == 0, Self.whyNot(info.st_mode) == nil else {
            Darwin.close(file)
            throw Refusal(words: Self.whyNot(info.st_mode) ?? "This file cannot be read.")
        }
        (self.path, self.queue, self.will, self.file) = (path, queue, will, file)
        id = ID(device: info.st_dev, number: info.st_ino)
        first = Self.look(info, .there)
        now = first
    }
    deinit { if file >= 0 { Darwin.close(file) } }

    static func open(_ path: String, will: @escaping @Sendable (Step) -> Void = { _ in }) async -> Result<ProcessLabFileReader, Refusal> {
        let queue = DispatchQueue(label: "process-lab-file", qos: .userInitiated)
        return await withCheckedContinuation { done in
            queue.async {
                do throws(Refusal) { done.resume(returning: .success(try ProcessLabFileReader(path, queue, will))) } catch { done.resume(returning: .failure(error)) }
            }
        }
    }

    /// Whatever is under way ends first; what waits behind it reads nothing.
    func close() {
        isClosed.withLock { $0 = true }
        queue.async { [self] in
            guard file >= 0 else { return }
            will(.close)
            Darwin.close(file)
            (file, last) = (-1, nil)
        }
    }
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    // MARK: what it is now

    /// nil: it is not known now.
    func look() async -> Look? {
        await ask(nil) { [self] in
            will(.look)
            return looked()
        }
    }
    private func looked() -> Look? {
        var info = stat(), there = stat()
        guard fstat(file, &info) == 0 else { return nil }
        let fate: Fate
        if stat(path, &there) == 0 { fate = there.st_dev == info.st_dev && there.st_ino == info.st_ino ? .there : .replaced } else {
            fate = errno == ENOENT || errno == ENOTDIR ? .gone : now.fate
        }
        now = Self.look(info, fate)
        return now
    }
    private static func look(_ info: stat, _ fate: Fate) -> Look {
        Look(size: UInt64(clamping: info.st_size), fate: fate, times: [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec])
    }

    // MARK: reading

    func read(_ range: ClosedRange<UInt64>) async -> SeenBytes? {
        await ask(SeenBytes(start: range.lowerBound, bytes: [])) { [self] in
            if let last, last.range == range, last.look == now { return last.seen }
            will(.read)
            guard let seen = try? SeenBytes(reading: range, of: Bytes(file: file)) else { return SeenBytes(holes: range) }
            // Only what is on screen comes again.
            if seen.bytes.count <= Self.short { last = (range, now, seen) }
            return seen
        }
    }

    /// One region, as long as the file is now.
    func regions() async -> ByteRegions? {
        await ask(ByteRegions([], isWhole: false)) { [self] in
            will(.look)
            guard let size = looked()?.size else { return ByteRegions([], isWhole: false) }
            return ByteRegions([MachRegion(memory: MemoryRegion(start: 0, size: size), protection: VM_PROT_READ, tag: 0)])
        }
    }

    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        await ask([[UInt8]?](repeating: nil, count: spots.count)) { [self] in
            will(.read)
            let bytes = Bytes(file: file)
            return spots.map { spot in
                var room = [UInt8](repeating: 0, count: max(spot.count, 0))
                let given = room.withUnsafeMutableBytes { try? bytes.read(spot.address, into: $0) }
                return given == spot.count ? room : nil
            }
        }
    }

    /// `otherwise`: it is closed, or nobody waits for the answer any more.
    private func ask<T: Sendable>(_ otherwise: T, _ call: @escaping @Sendable () -> T) async -> T {
        let isEnded = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                queue.async { [self] in
                    let isOver = isEnded.withLock { $0 } || isClosed.withLock { $0 } || file < 0
                    done.resume(returning: isOver ? otherwise : call())
                }
            }
        } onCancel: { isEnded.withLock { $0 = true } }
    }

    private struct Bytes: TargetMemory {
        let file: Int32
        var pageSize: Int { 4_096 }
        func regions() throws(ReadFault) -> [MemoryRegion] { [] }
        /// Fewer than asked for: the file ends there.
        func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
            var given = 0
            while given < buffer.count, let base = buffer.baseAddress {
                let (sum, isOver) = address.addingReportingOverflow(UInt64(given))
                guard !isOver, let place = off_t(exactly: sum) else { throw .unreadable }
                let count = pread(file, base + given, buffer.count - given, place)
                if count > 0 { given += count } else if count == 0 { break } else if errno != EINTR { throw .unreadable }
            }
            return given
        }
    }

    // MARK: words

    private static func whyNot(_ mode: mode_t) -> String? {
        switch mode & S_IFMT {
        case S_IFREG: nil
        case S_IFDIR: "This is a folder. Choose one file."
        case S_IFIFO: "This is a pipe between programs, not a file with bytes to look at."
        default: "This is a device or a connection, not a file with bytes to look at."
        }
    }
    private static func refusal(_ code: Int32) -> Refusal {
        let words = switch code {
        case EACCES: "You do not have the right to read this file."
        case EPERM: "macOS does not let Prosper read this file."
        case ENOENT, ENOTDIR: "There is no file at this place."
        default: "This file cannot be opened."
        }
        return Refusal(words: words)
    }
}
