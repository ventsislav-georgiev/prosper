import Foundation

/// #3422: the loaded files and the memory of the opened program for `ProgramNames`, asked of the memory tool. Each call waits
/// for the tool's answer, so it belongs on a thread of the reader: on the main thread it waits for nothing and has nothing.
///
/// How it shares the tool with the hits on screen: the tool answers one question after the other, and here one is open at a
/// time, of `mostBytes` at most. So a question for the values on screen waits behind one of these at most, however large the
/// table is that is read, and LabWire.mostOpen has a place for it.
package final class ProgramToolSource: ProgramModuleSource, ImageSource, @unchecked Sendable {   // all under `state`
    /// Bytes of one question.
    package static let mostBytes = 256 << 10
    /// A question is cut where the largest page of a Mac ends: a page that is not there costs only itself.
    static let piece: UInt64 = 16_384
    /// While others have all places of the tool: how often it is asked again, and the seconds between.
    static let tries = 100, pause = 0.02

    private let state = NSCondition()
    /// Nil: it is over.
    private var tool: (any MemoryTool)?
    private var isAsking = false, number = 0, answer: Result<MemoryAnswer, MemoryNo>?
    private var cache: ProgramSharedCache?

    package init(_ tool: any MemoryTool) { self.tool = tool }


    /// The program is closed: whoever waits hears `.targetGone` at once, and so does everybody after. Any thread.
    package func end() {
        state.withLock {
            tool = nil
            state.broadcast()
        }
    }

    // MARK: what the names ask

    package func stamp() throws(ReadFault) -> UInt64 {
        guard case .modulesStamp(let stamp) = try ask(.modulesStamp) else { throw .unreadable }
        return stamp
    }

    package func modules() throws(ReadFault) -> [ProgramModuleFound]? {
        var files: [ProgramModuleFound] = [], first: ProgramModulePage?
        // Each page but the last is full (`fits`), so this ends.
        repeat {
            let answer = try ask(.modules(from: files.count))
            if answer == .changing { return nil }
            guard case .modules(let page) = answer, page.fits(from: files.count) else { throw .unreadable }
            // The tool has read another list since the first page.
            if let first, first.stamp != page.stamp || first.count != page.count || first.cache != page.cache { return nil }
            if first == nil { first = page }
            files += page.files
        } while files.count < first?.count ?? 0
        state.withLock { cache = first?.cache }
        return files
    }

    /// Of the last list.
    package func sharedCache() -> ProgramSharedCache? { state.withLock { cache } }

    package func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        var done = 0
        while done < buffer.count {
            let spots = Self.spots(offset, from: done, of: buffer.count)
            if spots.isEmpty { break }
            guard case .values(let values) = try ask(.values(spots)), values.count == spots.count else { throw .unreadable }
            for (spot, value) in zip(spots, values) {
                guard let value, value.count == spot.count else {
                    guard done > 0 else { throw .unreadable }
                    return done
                }
                UnsafeMutableRawBufferPointer(rebasing: buffer[done..<done + spot.count]).copyBytes(from: value)
                done += spot.count
            }
        }
        guard done > 0 || buffer.isEmpty else { throw .unreadable }
        return done
    }

    // MARK: the window of the bytes (#3445)

    /// The most regions that are taken: a program with more has a list that is not whole.
    static let mostRegions = 1 << 20

    package func regions() throws(ReadFault) -> ByteRegions {
        var all: [MachRegion] = []
        while true {
            guard case .regions(let part, _, let count) = try ask(.regions(.all, from: all.count)) else { throw .unreadable }
            all += part.regions
            if all.count >= count { return ByteRegions(all, isWhole: part.isWhole) }
            if part.regions.isEmpty || all.count >= Self.mostRegions { return ByteRegions(all, isWhole: false) }
        }
    }

    /// One question: `mostBytes` at most. One answer for each spot; nil: cannot be read.
    package func values(_ spots: [MemorySpot]) throws(ReadFault) -> [[UInt8]?] {
        guard case .values(let values) = try ask(.values(spots)), values.count == spots.count else { throw .unreadable }
        return values
    }

    /// The pieces of the next question; none past the end of all addresses.
    private static func spots(_ offset: UInt64, from done: Int, of all: Int) -> [MemorySpot] {
        var (at, isOver) = offset.addingReportingOverflow(UInt64(done))
        var spots: [MemorySpot] = [], room = min(mostBytes, all - done)
        while room > 0, !isOver {
            let count = min(room, Int(piece - at % piece))
            spots.append(MemorySpot(address: at, count: count))
            room -= count
            (at, isOver) = at.addingReportingOverflow(UInt64(count))
        }
        return spots
    }

    // MARK: one question at a time

    private func ask(_ question: MemoryAsk) throws(ReadFault) -> MemoryAnswer {
        guard !Thread.isMainThread else { throw .unreadable }
        state.lock()
        defer { state.unlock() }
        while isAsking, tool != nil { state.wait() }
        guard tool != nil else { throw .targetGone }
        isAsking = true
        defer {
            (isAsking, answer) = (false, nil)
            state.broadcast()
        }
        for _ in 0..<Self.tries {
            guard let tool else { throw .targetGone }
            number += 1
            answer = nil
            let mine = number
            state.unlock()   // it may answer before it returns
            tool.ask(question) { [weak self] in self?.take($0, mine) }
            state.lock()
            while answer == nil, self.tool != nil { state.wait() }
            guard self.tool != nil else { throw .targetGone }
            guard answer == .failure(.busy) else { break }
            _ = state.wait(until: Date(timeIntervalSinceNow: Self.pause))
        }
        switch answer {
        case .success(let answer): return answer
        case .failure(.over): throw .targetGone
        case .failure, nil: throw .unreadable
        }
    }

    private func take(_ new: Result<MemoryAnswer, MemoryNo>, _ from: Int) {
        state.withLock {
            guard from == number, isAsking, answer == nil else { return }   // of a question nobody waits for any more
            answer = new
            state.broadcast()
        }
    }
}

extension ProgramToolSource: SizesOnly {
    package var sizes: String { state.withLock { tool == nil ? "over" : isAsking ? "asking" : "idle" } }
}
