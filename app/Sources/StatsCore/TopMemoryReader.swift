// #3643: the memory of everybody's programs, for the command procs.list. macOS tells a program without root only that of its
// own user's programs; its own /usr/bin/top runs as root by itself and tells everybody the same. The root helper has no part
// in this. Only the numbers of top are used: a program's name and whose it is come from the list of programs.

import Darwin
import Foundation

package struct TopMemory: Sendable, Equatable {
    package struct Numbers: Sendable, Equatable {
        /// nil: top wrote something that is not understood.
        package let memory: UInt64?, compressed: UInt64?
        package init(memory: UInt64?, compressed: UInt64?) { (self.memory, self.compressed) = (memory, compressed) }
    }
    /// Only of programs that had their number already before top was started.
    package let numbers: [ProcessIdentity: Numbers]
    package init(_ numbers: [ProcessIdentity: Numbers]) { self.numbers = numbers }
}

/// Never on the main thread. Without a call it does nothing.
package final class TopMemoryReader: @unchecked Sendable {      // `last` is touched only under `turn`
    struct Source: Sendable {
        var text: @Sendable () -> String? = { TopMemoryReader.output() }
        var list: @Sendable () -> [ProcessIdentity]? = { ProcessSource.liveList()?.map(\.id) }
        var now: @Sendable () -> Double = NetworkReader.monotonicSeconds
    }
    package static let live = TopMemoryReader(Source())
    /// Seconds for which an answer is given again.
    static let time = 5.0

    private let source: Source, turn = NSLock()
    private var last: (answer: TopMemory, at: Double)?
    init(_ source: Source) { self.source = source }

    /// One top at a time: who asks meanwhile waits and has the same answer. nil: top gave none, or not all of it.
    package func read() -> TopMemory? {
        turn.withLock {
            if let last, (0..<Self.time).contains(source.now() - last.at) { return last.answer }
            last = nil
            guard let before = source.list(), let text = source.text(), let rows = Self.parse(text) else { return nil }
            let answer = TopMemory(Dictionary(before.compactMap { id in rows[id.pid].map { (id, $0) } }, uniquingKeysWith: { first, _ in first }))
            last = (answer, source.now())
            return answer
        }
    }

    // MARK: its text

    private static let head: [Substring] = ["PID", "MEM", "CMPRS", "COMMAND"]

    /// nil: this is not the whole text. Its first line says how many programs there are.
    static func parse(_ text: String) -> [Int32: TopMemory.Numbers]? {
        // By bytes: a name that ends in "\r" makes one Character of it and the "\n" behind it, and the next program would be lost.
        let lines = text.utf8.split(separator: 10, omittingEmptySubsequences: false), start = "Processes: "
        func words(_ line: Substring.UTF8View, _ most: Int = .max) -> [Substring] { line.split(separator: 32, maxSplits: most).map { Substring($0) } }
        guard let first = lines.first.map({ Substring($0) }), first.hasPrefix(start), let total = Int(first.dropFirst(start.count).prefix { $0 != " " }), total > 0,
              let top = lines.firstIndex(where: { words($0) == head }) else { return nil }
        var rows: [Int32: TopMemory.Numbers] = [:], count = 0
        for line in lines[(top + 1)...] {
            let parts = words(line, 3)
            guard parts.count >= 3, parts[0].utf8.allSatisfy(isDigit), let pid = Int32(parts[0]) else { continue }
            count += 1
            // A program can have a line break in its name and so write a line of its own: of two for one number neither counts.
            rows[pid] = rows[pid] == nil ? .init(memory: bytes(parts[1]), compressed: bytes(parts[2])) : .init(memory: nil, compressed: nil)
        }
        return count >= total ? rows : nil
    }

    /// "4075M", "87G", "512K", "0B", each also with the sign of a change behind it. nil: anything else.
    static func bytes(_ text: Substring) -> UInt64? {
        var text = text
        if text.last == "+" || text.last == "-" { text.removeLast() }
        let unit: UInt64
        switch text.popLast() {
        case "B": unit = 1
        case "K": unit = 1 << 10
        case "M": unit = 1 << 20
        case "G": unit = 1 << 30
        case "T": unit = 1 << 40
        default: return nil
        }
        guard !text.isEmpty, text.utf8.allSatisfy(isDigit), let count = UInt64(text) else { return nil }
        let (whole, isTooLarge) = count.multipliedReportingOverflow(by: unit)
        return isTooLarge ? nil : whole
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }

    // MARK: the call

    static let arguments = ["-l", "1", "-stats", "pid,mem,cmprs,command"]
    /// Measured on macOS 27.3: half a second and 67 KB for 1,800 programs.
    static let longest = 10.0, mostBytes = 4 << 20

    /// The one that did not end when it was told to. Nothing new is started beside it.
    private final class Stuck: @unchecked Sendable {     // `process` only under `lock`
        private let lock = NSLock()
        private var process: Process?
        var isThere: Bool { lock.withLock { process?.isRunning == true } }
        func keep(_ one: Process) { lock.withLock { process = one } }
    }
    private static let stuck = Stuck()

    /// What the tool wrote. nil: it did not start, wrote too much, did not end in time or ended with an error.
    static func output(_ tool: String = "/usr/bin/top", _ arguments: [String] = arguments, longest: Double = longest, most: Int = mostBytes) -> String? {
        guard !stuck.isThere else { return nil }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        let end = NetworkReader.monotonicSeconds() + longest, reading = pipe.fileHandleForReading
        func isInTime() -> Bool { NetworkReader.monotonicSeconds() < end }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1 << 16), isWhole = false
        while isInTime(), data.count <= most {
            var wanted = pollfd(fd: reading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&wanted, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { break }
            let count = Darwin.read(reading.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { isWhole = count == 0; break }
            data.append(contentsOf: buffer[0..<count])
        }
        try? reading.close()
        while isWhole, process.isRunning, isInTime() { usleep(1_000) }
        guard !process.isRunning else {
            stop(process)
            return nil
        }
        guard isWhole, process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Only ever the program that `output` has just started.
    private static func stop(_ process: Process) {
        func hasEnded() -> Bool {
            for _ in 0..<200 where process.isRunning { usleep(5_000) }
            return !process.isRunning
        }
        process.terminate()
        if hasEnded() { return }
        kill(process.processIdentifier, SIGKILL)
        if !hasEnded() { stuck.keep(process) }
    }
}
