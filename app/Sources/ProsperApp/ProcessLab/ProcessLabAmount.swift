import Combine
import Foundation
import ProcessMemoryCore

/// #3447: how much memory a first search will look through. The tool is asked when the window comes on screen, when a search
/// can be begun and when the pages or the range change; no timer, and nothing while the window is not seen.
@MainActor
final class ProcessLabAmount: ObservableObject {
    /// nil: not known.
    @Published private(set) var bytes: UInt64?
    /// #3570: with the pages that are not changed; nil: not known, or they count already.
    private(set) var all: UInt64?
    var isSeen = false { didSet { if isSeen != oldValue { look() } } }

    private struct Want: Equatable { let pages: RegionFilter, range: ScanRange, turn: Int }
    /// Regions of the list that one count takes at most.
    static let most = 200_000

    private weak var session: ProcessLabSession?
    private var watch: AnyCancellable?, asked: Want?, reading: Task<Void, Never>?
    /// Goes up whenever a first search can be begun again: the program's memory is another by then.
    private var turn = 0, wasReady = false

    init(_ session: ProcessLabSession) {
        self.session = session
        // Told a moment before it stands there.
        watch = session.$shown.map(\.$panel).switchToLatest().map { _ in }.merge(with: session.$state.map { _ in }).sink { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.look() }
        }
    }
    deinit { reading?.cancel() }

    private func look() {
        guard let session else { return }
        let isReady = session.state == .open && session.panel.phase == .before
        if isReady, !wasReady { turn += 1 }
        wasReady = isReady
        guard isReady, isSeen else {
            // A count that was on its way is of no more use, and is asked for again.
            if reading != nil { (reading, asked) = (nil, nil) }
            return
        }
        guard let range = session.panel.fields.searchedRange else { return }
        let want = Want(pages: session.panel.fields.pages, range: range, turn: turn)
        guard want != asked else { return }
        reading?.cancel()
        if bytes != nil { bytes = nil }
        asked = want
        reading = Task { [weak self, weak session] in
            var found: UInt64?, all: UInt64?
            if let session {
                if want.pages.changedOnly { all = await Self.count(session, want.pages.withUnchanged, want.range) }
                found = await Self.count(session, want.pages, want.range)
            }
            guard !Task.isCancelled, let self, self.asked == want else { return }
            self.all = all   // before `bytes`, which tells the view
            (self.bytes, self.reading) = (found, nil)
        }
    }

    /// nil: the tool did not say.
    private static func count(_ session: ProcessLabSession, _ pages: RegionFilter, _ range: ScanRange) async -> UInt64? {
        var walk = RegionWalk(most: most)
        while !walk.isOver {
            guard !Task.isCancelled, case .success(let part)? = await session.regions(pages, from: walk.from) else { return nil }
            if range == .all { return part.bytes }
            walk.take(part.map, bytes: part.bytes, count: part.count)
            // They come in the order of their addresses: what is still missing lies behind the range.
            if !walk.isOver, let last = walk.regions.last?.memory, last.start >= range.end { break }
        }
        // Over, but not one list: several walks were in each other's way.
        guard !walk.isOver || walk.isOneList else { return nil }
        return walk.regions.reduce(0) { $0.addingReportingOverflow(Self.shared($1.memory, range)).partialValue }
    }

    static func shared(_ region: MemoryRegion, _ range: ScanRange) -> UInt64 {
        let (sum, isOver) = region.start.addingReportingOverflow(region.size)
        let start = max(region.start, range.start), end = min(isOver ? .max : sum, range.end)
        return start < end ? end - start : 0
    }
}
