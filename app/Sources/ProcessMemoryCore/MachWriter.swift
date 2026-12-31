import Foundation

public enum WriteAnswer: Equatable, Sendable {
    /// The new bytes were read back. `old` is what lay there before.
    case written(old: [UInt8])
    /// Other bytes lie there than expected. `wrote` false: not the old ones the caller gave, nothing was written.
    /// True: written, but not all of it lies there: the kernel took a part of a long value only, or something outside the
    /// program, such as shared memory, put other bytes there at once.
    case changed(now: [UInt8], wrote: Bool)
    /// Nothing was written.
    case notWritable(WriteObstacle)
    /// Written, but the bytes cannot be read any more.
    case notConfirmed
    case gone
}

public enum WriteObstacle: Equatable, Sendable {
    /// None, more than `MachWriter.mostBytes`, or old bytes of another length.
    case badLength
    /// No memory at this address, or not for all bytes.
    case nothingThere
    /// The page is not writable. Its protection stays as it is.
    case protected
    case cannotBeRead
    /// The kernel's own answer: to the hold when the port can only read, else to the write.
    case refused(kern_return_t)
}

/// #3052: a program whose values can be changed. Needs its control port.
///
/// Safe from any thread; writes of one writer go one after the other. Two writers of one program do not know of each
/// other. No call has a time limit: a hold waits until the program's threads stand still, a write may wait for the disk.
public final class MachWriter: Sendable {
    public static let mostBytes = 65_536

    private let task: MachTask
    private let lock = NSLock()

    /// Takes over one right to `port` and gives it back when refused or dropped. The caller opened the program.
    public convenience init(port: mach_port_t, expecting identity: TargetIdentity) throws(TargetRefusal) {
        try self.init(port: port, expecting: identity, calls: MachCalls())
    }

    init(port: mach_port_t, expecting identity: TargetIdentity, calls: MachCalls) throws(TargetRefusal) {
        task = try MachTask.take(port, expecting: identity, calls: calls)
    }

    /// Holds the program, writes, reads back and lets it go. With `old`, only when these bytes still lie there.
    /// A program someone else holds stays held by them. Bytes that cross pages are refused whole when one page is not writable.
    /// The kernel does not promise that it takes a long value whole; when it did not, the answer is `changed`, wrote true.
    public func write(_ bytes: [UInt8], at address: UInt64, expecting old: [UInt8]? = nil) -> WriteAnswer {
        guard old == nil || old?.count == bytes.count else { return .notWritable(.badLength) }
        var others: [UInt8] = []
        let answer = held(address, bytes.count) { before in
            if let old, old != before { others = before; return nil }
            return bytes
        }
        return answer ?? .changed(now: others, wrote: false)
    }

    /// #3411: writes what `wanted` makes of the bytes that lie there; nil from it: they are right. It is asked first while the
    /// program runs, and only when something is to be written once more while it is held, so that nothing comes in between.
    /// Nil: nothing was to be written.
    public func keep(at address: UInt64, count: Int, _ wanted: ([UInt8]) -> [UInt8]?) -> WriteAnswer? {
        let (end, over) = address.addingReportingOverflow(UInt64(clamping: count))
        // What cannot be read now is judged while it is held.
        if (1...Self.mostBytes).contains(count), !over, let now = read(address..<end), wanted(now) == nil { return nil }
        return held(address, count, wanted)
    }

    /// #3451: stands still until the answer is dropped, with this writer or without it. Writes go on meanwhile.
    package func pause() -> PauseAnswer {
        lock.withLock {
            let (rc, hold) = task.calls.hold(task.port)
            guard rc == KERN_SUCCESS else { return task.isGone ? .gone : .refused(rc) }
            let pause = MachPause(hold, task.calls)
            return task.isGone ? .gone : .paused(pause)     // as in `held`: an exec may have come before
        }
    }

    private func held(_ address: UInt64, _ count: Int, _ wanted: ([UInt8]) -> [UInt8]?) -> WriteAnswer? {
        guard (1...Self.mostBytes).contains(count) else { return .notWritable(.badLength) }
        let (end, over) = address.addingReportingOverflow(UInt64(count))
        guard !over else { return .notWritable(.nothingThere) }
        return lock.withLock {
            let (rc, hold) = task.calls.hold(task.port)
            guard rc == KERN_SUCCESS else { return task.isGone ? .gone : .notWritable(.refused(rc)) }
            // The only way out from here on.
            defer { task.calls.letGo(hold) }
            // #3420: an exec makes another program of it, and the watch tells of that late. Held, it can make none.
            guard !task.isGone else { return .gone }
            return writeHeld(address..<end, wanted)
        }
    }

    /// `wanted` nil: what lies there stays.
    private func writeHeld(_ range: Range<UInt64>, _ wanted: ([UInt8]) -> [UInt8]?) -> WriteAnswer? {
        if let obstacle = obstacle(in: range) { return task.isGone ? .gone : .notWritable(obstacle) }
        guard let before = read(range) else { return task.isGone ? .gone : .notWritable(.cannotBeRead) }
        guard let bytes = wanted(before) else { return nil }
        let rc = task.calls.write(task.port, range.lowerBound, bytes)
        guard let after = read(range) else { return task.isGone ? .gone : .notConfirmed }
        if rc != KERN_SUCCESS, after == before { return .notWritable(.refused(rc)) }
        return after == bytes ? .written(old: before) : .changed(now: after, wrote: true)
    }

    /// Looks at every region the bytes lie in, so a write over a border is refused whole.
    private func obstacle(in range: Range<UInt64>) -> WriteObstacle? {
        var at = range.lowerBound
        while at < range.upperBound {
            let (rc, entry) = task.entry(at: at)
            let (end, over) = entry.start.addingReportingOverflow(entry.size)
            // The kernel gives the next region when none lies here.
            guard rc == KERN_SUCCESS, entry.start <= at, over || end > at else { return .nothingThere }
            guard entry.protection & VM_PROT_WRITE != 0 else { return .protected }
            if over { return nil }
            at = end
        }
        return nil
    }

    private func read(_ range: Range<UInt64>) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: Int(range.upperBound - range.lowerBound))
        let count = bytes.withUnsafeMutableBytes { try? task.read(range.lowerBound, into: $0) }
        return count == bytes.count ? bytes : nil
    }
}
