// #3240: the programs that use the GPU most, for the popup of the GPU: ProcessGPUBook with the names of the rows shown.
// StatsPoller has one only while that popup is open. The calls are made on a queue of their own: one that hangs keeps that
// queue, and the poller goes on.

import Foundation

public final class GPUProcessReader {
    /// Less would be shown as 0.00%.
    static let smallest = 0.00005

    private let book: ProcessGPUBook
    private let record: @Sendable (Int32) -> ProcessRecord?
    private let path: @Sendable (Int32) -> String?
    private let queue = DispatchQueue(label: "com.prosper.stats.gpu", qos: .utility)
    private let lock = NSLock()
    private var cached: (answer: ProcessAnswer<[ProcInfo]>, reading: Double)?
    private var running = false
    /// Fired (on the reader's queue) when an answer is cached.
    public var onUpdate: (() -> Void)?

    public convenience init() {
        self.init(book: ProcessGPUBook(), record: { try? ProcessDetailSource.record($0).get() }, path: ProcessSource.livePath)
    }

    init(book: ProcessGPUBook, record: @escaping @Sendable (Int32) -> ProcessRecord?, path: @escaping @Sendable (Int32) -> String?) {
        (self.book, self.record, self.path) = (book, record, path)
    }

    /// The last answer and the reading it was asked for with.
    func taken() -> (answer: ProcessAnswer<[ProcInfo]>, reading: Double)? { lock.withLock { cached } }

    /// Kick a refresh unless one is already running. Returns immediately.
    func refresh(reading: Double, limit: Int = 5) {
        let go: Bool = lock.withLock { if running { return false }; running = true; return true }
        guard go else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let answer = self.rows(limit: limit)
            self.lock.withLock {
                if let answer { self.cached = (answer, reading) }
                self.running = false
            }
            if answer != nil { self.onUpdate?() }
        }
    }

    /// nil: nothing to compare with yet, or the registry did not hold still. `.missing`: this Mac does not tell. Of two that
    /// used the same the one with the lower pid is first.
    func rows(limit: Int) -> ProcessAnswer<[ProcInfo]>? {
        var records: [Int32: ProcessRecord] = [:]
        let answer = book.uses { pids in
            for pid in pids { if let one = record(pid), one.state != .zombie { records[pid] = one } }
            return records.mapValues(\.id)
        }
        guard let uses = answer.value else { return answer == .missing ? .missing : nil }
        let shares = uses.compactMap { id, use in use.value?.share.map { (id: id, share: $0) } }
        guard uses.isEmpty || !shares.isEmpty else { return nil }
        let first = shares.filter { $0.share >= Self.smallest }.sorted { ($0.share, $1.id.pid) > ($1.share, $0.id.pid) }.prefix(max(limit, 0))
        return .given(first.map { id, share in
            var row = ProcInfo(pid: id.pid, name: ProcessTable.name(short: records[id.pid]?.shortName ?? "", path: path(id.pid)), cpu: 0, memory: 0, identity: id)
            row.gpu = share
            return row
        })
    }
}
