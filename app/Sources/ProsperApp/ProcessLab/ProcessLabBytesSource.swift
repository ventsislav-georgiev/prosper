import Foundation
import os
import ProcessMemoryCore

/// #3445: all that the window of the bytes asks of the program. It can only read. nil: the program is gone.
protocol ProcessLabBytesMemory: ByteViewSource {
    func regions() async -> ByteRegions?
    /// One question, `ProgramToolSource.mostBytes` at most. A nil inside: this spot cannot be read.
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]?
    /// #3531: what tells the file that is loaded there from another version of it. nil: not known.
    func build(at start: UInt64) async -> UUID?
}

extension ProcessLabBytesMemory {
    func build(at start: UInt64) async -> UUID? { nil }

    /// Cut where pages end, so that one which cannot be read costs only itself.
    static func spots(_ range: ClosedRange<UInt64>, page: UInt64) -> [MemorySpot] {
        var spots: [MemorySpot] = [], at = range.lowerBound
        while true {
            let last = min(range.upperBound, at | (page - 1))
            spots.append(MemorySpot(address: at, count: Int(last - at) + 1))
            guard last < range.upperBound else { return spots }
            at = last + 1
        }
    }

    /// `SeenBytes.limit` bytes at most, a hole for each page that cannot be read.
    func read(_ range: ClosedRange<UInt64>) async -> SeenBytes? {
        let range = range.lowerBound...range.lowerBound + min(range.upperBound - range.lowerBound, UInt64(SeenBytes.limit - 1))
        let spots = Self.spots(range, page: 4_096), most = ProgramToolSource.mostBytes / 4_096
        var bytes: [UInt8?] = []
        for start in stride(from: 0, to: spots.count, by: most) {
            let part = Array(spots[start..<min(start + most, spots.count)])
            guard !Task.isCancelled, let values = await values(part) else { return nil }
            for (spot, value) in zip(part, values) {
                if let value, value.count == spot.count { bytes += value.map(Optional.some) } else { bytes += [UInt8?](repeating: nil, count: spot.count) }
            }
        }
        return SeenBytes(start: range.lowerBound, bytes: bytes)
    }
}

/// The memory tool. Its calls wait, so they have a queue of their own, where one is under way at a time: the view waits
/// behind one question of a find at most.
struct ProcessLabBytesSource: ProcessLabBytesMemory {
    let tool: ProgramToolSource
    private let queue = DispatchQueue(label: "process-lab-bytes", qos: .userInitiated)
    init(_ tool: ProgramToolSource) { self.tool = tool }

    func regions() async -> ByteRegions? { await ask { () throws(ReadFault) in try tool.regions() } ?? .some(ByteRegions([], isWhole: false)) }
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        await ask { () throws(ReadFault) in try tool.values(spots) } ?? .some([[UInt8]?](repeating: nil, count: spots.count))
    }

    func build(at start: UInt64) async -> UUID? { (await ask { () throws(ReadFault) in (try? ImageHead(memory: tool, at: start))?.buildID } ?? nil) ?? nil }

    /// The outer nil: it could not be read now. The inner one: the program is gone, or nobody waits any more.
    private func ask<T: Sendable>(_ call: @escaping @Sendable () throws(ReadFault) -> T) async -> T?? {
        let isEnded = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<T??, Never>) in
                queue.async {
                    if isEnded.withLock({ $0 }) { return done.resume(returning: .some(nil)) }
                    do throws(ReadFault) { done.resume(returning: .some(.some(try call()))) } catch {
                        done.resume(returning: error == .targetGone ? .some(nil) : nil)
                    }
                }
            }
        } onCancel: { isEnded.withLock { $0 = true } }
    }
}
