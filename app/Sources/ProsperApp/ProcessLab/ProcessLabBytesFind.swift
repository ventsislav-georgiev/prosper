import Foundation
import ProcessMemoryCore

/// #3445: Find in the window of the bytes. One hit at a time and no list; it knows nothing of the search of the lab. What is looked for
/// can be a password: it stays here.
@MainActor
final class ProcessLabBytesFind: ObservableObject {
    enum Phase: Equatable {
        case idle, running
        /// `ByteFind.limit` was looked through; it asks whether to go on.
        case asks
    }
    static let around = "Around again from the other end."
    /// Seconds between two words about the progress.
    private static let beat = 0.1

    let locale: Locale
    @Published var kind = ByteWanted.Kind.text { didSet { if kind != oldValue { forget() } } }
    @Published var text = "" { didSet { if text != oldValue { forget() } } }
    @Published var matchesCase = false { didSet { if matchesCase != oldValue { forget() } } }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var share = 0.0
    @Published private(set) var words: String?
    var onHit: (ClosedRange<UInt64>) -> Void = { _ in }, onGone: () -> Void = {}

    private let now: () -> Double, limit: UInt64
    private var source: (any ProcessLabBytesMemory)?, wanted: ByteWanted?, search: ByteFind?
    private var task: Task<Void, Never>?, isAround = false, isWhole = true, told = -Double.infinity
    /// Goes up when what runs is no longer wanted.
    private var turn = 0

    init(locale: Locale, now: @escaping () -> Double, limit: UInt64 = ByteFind.limit) { (self.locale, self.now, self.limit) = (locale, now, limit) }

    func begin(_ source: any ProcessLabBytesMemory) { self.source = source }
    /// The program is gone.
    func end() {
        forget()
        source = nil
    }

    /// Covered, it rests and goes on from there.
    var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            if isVisible { if phase == .running, search != nil { run() } } else { rest() }
        }
    }
    private func rest() {
        task?.cancel()
        task = nil
    }

    private func forget() {
        rest()
        turn += 1
        (search, wanted, isAround) = (nil, nil, false)
        if phase != .idle { phase = .idle }
        if words != nil { words = nil }
    }

    func prepare(_ way: ByteFind.Way, _ from: @escaping @MainActor () async -> (regions: ByteRegions, place: UInt64)?) {
        guard source != nil else { return }
        forget()
        let new: ByteWanted
        do throws(ByteWantedFault) { new = try ByteWanted(text, kind, ignoresCase: !matchesCase, locale: locale) } catch { return words = error.words }
        (phase, share, wanted) = (.running, 0, new)
        let mine = turn
        Task { [weak self] in
            guard let start = await from(), let self, turn == mine else { return }
            isWhole = start.regions.isWhole
            search = ByteFind(new, in: start.regions, from: start.place, way, limit: limit)
            run()
        }
    }

    func stop() {
        guard phase != .idle else { return }
        forget()
        words = "Stopped."
    }

    func goOn() {
        guard phase == .asks else { return }
        search?.goOn()
        phase = .running
        run()
    }

    /// One piece after the other, each read and looked through off the main thread. A piece counts once its answer is there, so
    /// one that was given up is read again.
    private func run() {
        guard isVisible, task == nil, let source, let wanted else { return }
        let mine = turn
        task = Task { [weak self] in
            while let self, turn == mine, !Task.isCancelled, var search {
                switch search.next() {
                case .end:
                    finish(!isWhole ? "Not found. The list of regions is not whole: there may be more to look through." : isAround ? "Not found. All that can be read was looked through." : "Not found.")
                    return
                case .limit:
                    (task, phase) = (nil, .asks)
                    words = "Not found in \(size(search.done)) of \(size(search.all)). Go on?"
                    return
                case .piece(let piece):
                    let isLast = search.way == .back
                    let work = Task.detached(priority: .userInitiated) { () -> (isGone: Bool, hit: ClosedRange<UInt64>?) in
                        let spots = Self.spots(piece.read)
                        guard let values = await source.values(spots) else { return (true, nil) }
                        return (false, wanted.hit(in: zip(spots, values).map { ($0.count, $1) }, from: piece.read.lowerBound, starts: piece.starts, last: isLast))
                    }
                    let answer = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                    guard turn == mine, !Task.isCancelled else { return }
                    if answer.isGone { return onGone() }
                    self.search = search
                    if piece.isAround { isAround = true }
                    if let hit = answer.hit {
                        finish("Found at \(PlaceText.hex(hit.lowerBound)).\(isAround ? " " + Self.around : "")")
                        return onHit(hit)
                    }
                    tell(search)
                }
            }
        }
    }

    nonisolated private static func spots(_ range: ClosedRange<UInt64>) -> [MemorySpot] { ProcessLabBytesSource.spots(range, page: 16_384) }

    private func finish(_ text: String) {
        (task, search, phase, words, isAround) = (nil, nil, .idle, text, false)
    }

    private func tell(_ search: ByteFind) {
        guard now() - told >= Self.beat else { return }
        told = now()
        share = search.all > 0 ? min(1, Double(search.done) / Double(search.all)) : 0
        words = "Looked through \(size(search.done)) of \(size(search.all)).\(isAround ? " " + Self.around : "")"
    }
    private func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }
}
