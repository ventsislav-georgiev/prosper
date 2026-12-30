// #3201: what the read-only root helper tells about programs whose numbers macOS refuses to the app: its answer, and when it is
// asked. Only the list of Process Inspector's window may use this: no ctl command, extension or agent gets a number of it.

import Darwin
import Foundation

/// One answer to `processNumbers`. Every byte of it may be wrong: a bad entry is left out.
package struct ProcessHelperNumbers: Sendable {
    struct Program: Sendable {
        let uniqueID: UInt64
        let usage: ProcessUsage
        let task: ProcessTaskNumbers
    }

    /// When it came, on the clock of the readings.
    let time: Double
    private let programs: [Int32: Program]

    /// An entry: pid 4, pid version 4, unique id 8, usage 36, then proc_taskinfo without the zeros at its end (the top of
    /// ProcessHelperReads.swift). A pid that is there twice counts as not there.
    package init(_ entries: [Data], time: Double) {
        var programs: [Int32: Program] = [:], twice: Set<Int32> = []
        programs.reserveCapacity(entries.count)
        for entry in entries {
            guard let (pid, program) = entry.withUnsafeBytes(Self.decoded) else { continue }
            if programs.updateValue(program, forKey: pid) != nil { twice.insert(pid) }
        }
        for pid in twice { programs[pid] = nil }
        (self.time, self.programs) = (time, programs)
    }

    var count: Int { programs.count }
    /// The caller compares the unique id: the pid can be another program's by now.
    func program(_ pid: Int32) -> Program? { programs[pid] }

    private static func decoded(_ bytes: UnsafeRawBufferPointer) -> (Int32, Program)? {
        let head = 52
        guard bytes.count >= head, bytes.count - head <= MemoryLayout<proc_taskinfo>.size else { return nil }
        func number(_ at: Int) -> UInt64 { bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
        let pid = bytes.loadUnaligned(as: Int32.self), uniqueID = number(8), state = bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
        guard pid > 1, uniqueID != 0, state <= 2 else { return nil }
        var task = proc_taskinfo()
        withUnsafeMutableBytes(of: &task) { $0.copyBytes(from: bytes[head...]) }
        let (ticks, tooLarge) = task.pti_total_user.addingReportingOverflow(task.pti_total_system)
        guard !tooLarge, task.pti_threadnum >= 0, task.pti_numrunning >= 0 else { return nil }
        // State 0: not read; 1: without the energy. Not told is nil, never 0.
        let isRead = state > 0
        return (pid, Program(uniqueID: uniqueID, usage: ProcessUsage(
            cpuTicks: ticks, memory: isRead ? number(20) : nil, diskRead: isRead ? number(28) : nil, diskWritten: isRead ? number(36) : nil,
            systemTicks: task.pti_total_system, peakMemory: nil, residentMemory: task.pti_resident_size, wakeups: nil,
            energy: state == 2 ? number(44) : nil), task: ProcessTaskNumbers(task)))
    }
}

/// #3302: one answer about one program. `result`: HelperResult's number; `entries` only with done.
package struct ProcessHelperAnswer: Sendable {
    let result: Int32, entries: [Data], isCut: Bool
    /// #3303: when it came, on the clock of the readings, and how many seconds that took. The asker sets both.
    var time = 0.0, cost = 0.0
    package init(result: Int32, entries: [Data] = [], isCut: Bool = false) { (self.result, self.entries, self.isCut) = (result, entries, isCut) }
}

/// #3303: how many files a program has open, or that there are more than so many.
package struct ProcessFileCount: Sendable, Equatable {
    package let count: Int, isCut: Bool
}

/// Where the answers come from. #3202 fills it with the one ProcessHelperClient of the app.
package struct ProcessHelperSource: Sendable {
    /// Whether there is a helper to ask. Looked at with every reading.
    package internal(set) var isOn: @Sendable () -> Bool
    /// The entries of one answer. nil: none, for whatever reason, `tooEarly` too.
    var numbers: @Sendable () async -> [Data]?
    /// #3302: one question about one program, with the number and the values of HelperCall. nil: no answer.
    var page: @Sendable (_ call: UInt32, _ values: [UInt64]) async -> ProcessHelperAnswer?
    /// Closes the connection, for the list and for every window: only when the helper is off.
    var end: @Sendable () -> Void
    var now: @Sendable () -> Double

    package init(isOn: @escaping @Sendable () -> Bool, numbers: @escaping @Sendable () async -> [Data]?,
                 page: @escaping @Sendable (_ call: UInt32, _ values: [UInt64]) async -> ProcessHelperAnswer? = { _, _ in nil }, end: @escaping @Sendable () -> Void,
                 now: @escaping @Sendable () -> Double = { NetworkReader.monotonicSeconds() }) {
        (self.isOn, self.numbers, self.page, self.end, self.now) = (isOn, numbers, page, end, now)
    }

    /// No helper: no connection is made. The app has this one, in ProcessDetailWindows.helper.
    package static let none = ProcessHelperSource(isOn: { false }, numbers: { nil }, end: {})
}

/// Asks for one list, beside its readings: no reading waits for an answer, each takes the newest that is there.
package final class ProcessHelperBook: @unchecked Sendable {        // everything mutable only under the lock
    /// Seconds between two questions: HelperCall.Name.processNumbers.limits.gap.
    static let gap = 0.5
    /// So many readings use one answer: when none follows it, its numbers become dashes. And after so many seconds, for a list
    /// that stood still: more than two of the longest interval, 10 s.
    static let mostReadings = 2, longest = 25.0

    private let source: ProcessHelperSource
    private let lock = NSLock()
    private var answer: ProcessHelperNumbers?, readings = 0
    private var askedAt: Double?, isOut = false, isClosed = false
    /// Raised when the helper is gone: an answer from before is not taken.
    private var round = 0

    package init(_ source: ProcessHelperSource) { self.source = source }

    /// As a reading begins. `isSeen`: somebody can see the list; nothing is asked otherwise.
    package func next(isSeen: Bool) -> ProcessHelperNumbers? {
        guard source.isOn() else {
            forget(forGood: false)
            return nil
        }
        let time = source.now()
        let (answer, asks) = lock.withLock { () -> (ProcessHelperNumbers?, Int?) in
            guard !isClosed else { return (nil, nil) }
            readings += 1
            if let old = self.answer, readings > Self.mostReadings || !(0...Self.longest).contains(time - old.time) { self.answer = nil }
            guard isSeen, !isOut, askedAt.map({ !(0..<Self.gap).contains(time - $0) }) ?? true else { return (self.answer, nil) }
            (isOut, askedAt) = (true, time)
            return (self.answer, round)
        }
        if let asks { ask(asks) }
        return answer
    }

    /// The connection stays: a window of a single program may have a question out.
    package func close() { forget(forGood: true) }

    /// A question is on its way (tests wait for its end).
    var isAsking: Bool { lock.withLock { isOut } }

    private func ask(_ asked: Int) {
        let source = source
        Task.detached(priority: .userInitiated) { [weak self] in
            let entries = await source.numbers()
            self?.take(entries.map { ProcessHelperNumbers($0, time: source.now()) }, asked)
        }
    }

    private func take(_ new: ProcessHelperNumbers?, _ asked: Int) {
        lock.withLock {
            guard asked == round else { return }
            isOut = false
            if let new { (answer, readings) = (new, 0) }
        }
    }

    /// Without a helper the connection is closed when there may be one.
    private func forget(forGood: Bool) {
        let hasAsked = lock.withLock { () -> Bool in
            defer { (answer, askedAt, isOut) = (nil, nil, false) }
            isClosed = isClosed || forGood
            guard askedAt != nil else { return false }
            round += 1
            return true
        }
        if hasAsked, !forGood { source.end() }
    }
}
