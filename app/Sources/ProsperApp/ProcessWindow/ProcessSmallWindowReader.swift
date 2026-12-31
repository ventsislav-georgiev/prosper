import Foundation
import StatsCore

/// #3441: where the small window reads. `read` is asked for one section at a time and never on the main thread.
struct ProcessSmallSource: Sendable {
    /// `list` false: the main window has just read the programs.
    var read: @Sendable (_ section: ProcessSmallSection, _ list: Bool) async -> ProcessSmallReading?
    /// Nobody looks at the connections for now: what macOS holds open for them is closed.
    var leave: @Sendable () -> Void = {}
    var close: @Sendable () -> Void = {}

    /// Nothing is read before the first `read`.
    static func live(_ helper: ProcessHelperSource) -> ProcessSmallSource {
        let reader = ProcessSmallReader(helper)
        return ProcessSmallSource(read: { await reader.read($0, list: $1) }, leave: { reader.flows.leave() }, close: { reader.close() })
    }
}

/// The readers of the main window's list, its tab Network and System Information, each asked only for its own section.
actor ProcessSmallReader {
    private let list: ProcessReader
    nonisolated let flows: FlowReader
    private var same = FlowSame(), book = FlowRateBook()
    /// Of the whole Mac: the network in bytes per second, the memory of the GPU in bytes.
    private let network: @Sendable () -> (received: Double, sent: Double)?, graphics: @Sendable () -> Double?

    init(_ helper: ProcessHelperSource) {
        self.init(list: ProcessReader(helper: helper), flows: FlowReader(), network: ProcessSmallMac.network(), graphics: ProcessSmallMac.graphics())
    }
    init(list: ProcessReader, flows: FlowReader, network: @escaping @Sendable () -> (received: Double, sent: Double)?, graphics: @escaping @Sendable () -> Double?) {
        (self.list, self.flows, self.network, self.graphics) = (list, flows, network, graphics)
    }

    nonisolated func close() {
        list.close()
        flows.leave()
    }

    func read(_ section: ProcessSmallSection, list isListWanted: Bool) async -> ProcessSmallReading? {
        var new = ProcessSmallReading()
        if isListWanted, let reads = section.reads {
            guard let reading = await list.read(FlatTree(), RowSearch(), reads, isSeen: true) else { return nil }
            (new.rows, new.totals) = (reading.rows, reading.totals)
        }
        switch section {
        case .network:
            let flows = flows
            let answer = same.take(await ProcessDetailWork.kernel { flows.read() })
            var net = ProcessSmallNet(answer, book.take(answer))
            if let all = network() { (net.received, net.sent) = (all.received, all.sent) }
            new.net = net
        case .gpuMemory:
            new.gpuMemory = graphics()
        case .graphs, .cpu, .memory, .disk, .gpu: break
        }
        return new
    }
}

/// The two numbers of the whole Mac that no list has. Each reader is made at the first question.
private enum ProcessSmallMac {
    static func network() -> @Sendable () -> (received: Double, sent: Double)? {
        let kept = Kept<NetworkReader>()
        return { kept.use({ NetworkReader() }) { reader in
            (try? reader.read()).flatMap { $0.isKnown ? ($0.downloadBytesPerSec, $0.uploadBytesPerSec) : nil }
        } }
    }
    static func graphics() -> @Sendable () -> Double? {
        let kept = Kept<GPUReader>()
        return { kept.use({ GPUReader(frameRate: false) }) { reader in
            (try? reader.read()).flatMap { $0.isMemoryKnown ? Double($0.usedMemory) : nil }
        } }
    }
    private final class Kept<Reader>: @unchecked Sendable {
        private let lock = NSLock()
        private var reader: Reader?
        func use<Answer>(_ make: () -> Reader, _ read: (inout Reader) -> Answer) -> Answer {
            lock.withLock {
                var now = reader ?? make()
                defer { reader = now }
                return read(&now)
            }
        }
    }
}
