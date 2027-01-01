import Foundation
import ProcessMemoryCore

/// #3531, #3563: reads ranges of a program's memory and writes them into a file, for Process Lab and for the Process Inspector. Until all of
/// it is there no file has the chosen name. It logs nothing and tells only whoever started it. One file at a time.
@MainActor
final class SaveMemoryRun {
    enum End: Equatable {
        /// Bytes that could not be read, and are zero in the file.
        case saved(unread: UInt64)
        case fault(SavedMemoryFault)
        /// The reader says that nothing may be read any more.
        case gone
        /// `ready` found nothing to save, and: not one byte could be read.
        case lost, unreadable
    }
    typealias Write = @Sendable (SavedMemoryHead, URL, _ isPlain: Bool) -> Result<SavedMemoryWriter, SavedMemoryFault>
    /// Bytes of one piece. The tool is asked for a quarter of it at a time, so that the values on screen come between.
    nonisolated static let piece = 1 << 20
    /// Where a file waits until it is whole, when that is on the disk of the chosen folder. What a crash leaves there is swept.
    nonisolated static var ownFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Prosper/Process Lab", isDirectory: true)
    }
    /// What a crash left there, at the next start.
    nonisolated static func sweep(_ folder: URL? = ownFolder) { if let folder { SavedMemoryWriter.sweep(folder) } }
    nonisolated static func write(passing own: URL?) -> Write {
        { head, url, isPlain in
            do throws(SavedMemoryFault) { return .success(try SavedMemoryWriter(head, to: url, isPlain: isPlain, passing: own)) } catch { return .failure(error) }
        }
    }

    /// false: the next piece waits for `goOn`.
    var mayGoOn: () -> Bool = { true }
    var onWait: (Bool) -> Void = { _ in }
    /// So many bytes more.
    var onStep: (UInt64) -> Void = { _ in }

    private let source: any ProcessLabBytesMemory
    /// Goes up when a work is over, however it ended: what it still finds does not count.
    private var turn = 0
    private var work: Task<Void, Never>?, writer: SavedMemoryWriter?, waiter: CheckedContinuation<Void, Never>?
    init(_ source: any ProcessLabBytesMemory) { self.source = source }

    var isIdle: Bool { work == nil }

    /// - Parameters:
    ///   - needsBytes: a file of nothing but zeros is none.
    ///   - ready: what the head still lacks, asked away from the main thread before there is a file. nil: nothing is saved.
    ///   - onEnd: once, and never after `stop` or `end`.
    func start(_ head: SavedMemoryHead, to url: URL, isPlain: Bool, needsBytes: Bool = false, write: @escaping Write,
               ready: @escaping @Sendable (SavedMemoryHead) async -> SavedMemoryHead?, onEnd: @escaping (End) -> Void) {
        guard work == nil else { return }
        let mine = turn
        work = Task { [weak self, source] in
            let opened = await ByteViewModel.away { () -> (parts: [SavedMemoryPart], file: Result<SavedMemoryWriter, SavedMemoryFault>)? in
                guard let head = await ready(head), !Task.isCancelled else { return nil }
                return (head.parts, write(head, url, isPlain))
            }
            guard let self, turn == mine else {
                if case .success(let writer)? = opened?.file { writer.drop() }
                return
            }
            let end: End?
            switch opened?.file {
            case nil: end = .lost
            case .failure(let fault)?: end = .fault(fault)
            case .success(let writer)?:
                self.writer = writer
                end = await run(writer, opened?.parts ?? [], source, needsBytes, mine)
            }
            guard let end, turn == mine else { return }
            leave()
            onEnd(end)
        }
    }

    /// One piece after the other. nil: it was stopped.
    private func run(_ writer: SavedMemoryWriter, _ parts: [SavedMemoryPart], _ source: any ProcessLabBytesMemory, _ needsBytes: Bool, _ mine: Int) async -> End? {
        for part in parts {
            var offset: UInt64 = 0
            while offset < part.count {
                var hasWaited = false
                while !mayGoOn(), turn == mine {
                    hasWaited = true
                    onWait(true)
                    await withCheckedContinuation { waiter = $0 }
                }
                guard turn == mine else { return nil }
                if hasWaited { onWait(false) }
                let count = min(part.count - offset, UInt64(Self.piece)), start = part.start + offset
                let end = await ByteViewModel.away { await Self.copy(start...start + (count - 1), source, writer) }
                // Another program, its end or Cancel: nothing of it is taken any more, and the file is gone already.
                guard turn == mine else { return nil }
                switch end {
                case nil: return .gone
                case .failure(let fault)?: return .fault(fault)
                case .success?: break
                }
                offset += count
                onStep(count)
            }
        }
        if needsBytes, writer.unread == parts.reduce(0, { $0 + $1.count }) { return .unreadable }
        let fault = await ByteViewModel.away { () -> SavedMemoryFault? in
            do throws(SavedMemoryFault) { try writer.finish() } catch { return error }
            return nil
        }
        return fault.map { .fault($0) } ?? .saved(unread: writer.unread)
    }

    /// nil: the program is gone.
    private nonisolated static func copy(_ range: ClosedRange<UInt64>, _ source: any ProcessLabBytesMemory, _ writer: SavedMemoryWriter) async -> Result<Void, SavedMemoryFault>? {
        let spots = ProcessLabBytesSource.spots(range, page: SavedMemoryWriter.page), most = ProgramToolSource.mostBytes / Int(SavedMemoryWriter.page)
        for start in stride(from: 0, to: spots.count, by: most) {
            let part = Array(spots[start..<min(start + most, spots.count)])
            guard !Task.isCancelled, let values = await source.values(part), values.count == part.count else { return nil }
            do throws(SavedMemoryFault) {
                for (spot, value) in zip(part, values) { try writer.add(value?.count == spot.count ? value : nil, count: spot.count) }
            } catch { return .failure(error) }
        }
        return .success(())
    }

    /// What `mayGoOn` waited for may be over.
    func goOn() {
        let one = waiter
        waiter = nil
        one?.resume()
    }

    /// The work is over, and what it has written goes with it, at once. false: the file has its name already, and `onEnd` comes.
    func stop() -> Bool {
        if let writer, !writer.drop() { return false }
        leave()
        return true
    }

    /// As `stop`, but nobody is told of a file that has its name already.
    func end() { leave() }

    private func leave() {
        writer?.drop()
        turn += 1
        work?.cancel()
        (work, writer) = (nil, nil)
        goOn()
    }
}
