import Foundation
import ProcessMemoryCore

/// #3611: where ONE run of a script searches: beside the tabs of its window, with results of its own in the tool. Another run gets another one,
/// so that a late end of the run before cannot meet what this one finds. It knows no number of a set: the session keeps that.
@MainActor
final class ProcessLabScriptSeat: ProcessLabScriptSeeker {
    private weak var session: ProcessLabSession?
    /// Whoever waits for the end of the search that runs.
    private var ended: (@MainActor (ProcessLabScriptSought<Int>) -> Void)?
    /// How many results there are.
    private var found = 0

    /// nil: the window is gone, and with it the program.
    init(_ session: ProcessLabSession?) { self.session = session }

    func begin(_ search: MemorySearch, isFirst: Bool, _ ended: @escaping @MainActor (ProcessLabScriptSought<Int>) -> Void) {
        guard self.ended == nil else { return ended(.not(.busy(.own))) }
        guard let session else { return ended(.gone) }
        self.ended = ended
        session.search(search, isFirst: isFirst, for: self)
    }

    /// For the session: the search is over, or did not begin. Whoever hears of it may begin the next one at once.
    func end(_ how: ProcessLabScriptSought<Int>) {
        let tell = ended
        ended = nil
        if case .done(let count) = how { found = max(0, count) }
        tell?(how)
    }

    /// The tool may give fewer than it was asked for, so it is asked for the rest.
    func rows(from: Int, most: Int) async -> ProcessLabScriptSought<[MemoryRow]> {
        guard ended == nil else { return .not(.busy(.own)) }
        guard from >= 0, from < found else { return .done([]) }
        let most = min(most, MemorySearch.most, found - from)
        var rows: [MemoryRow] = []
        while rows.count < most {
            switch await patiently({ await $0.rows(of: self, from: from + rows.count, count: most - rows.count) }) {
            case .done(let more) where more.isEmpty: return .done(rows)
            case .done(let more): rows += more.prefix(most - rows.count)
            case .gone: return .gone
            case .not(let why): return .not(why)
            }
        }
        return .done(rows)
    }

    func stepBack() async -> ProcessLabScriptSought<Int> {
        guard ended == nil else { return .not(.busy(.own)) }
        let answer = await patiently { await $0.stepBack(of: self) }
        if case .done(let count) = answer { found = max(0, count) }
        return answer
    }

    func cancel() { session?.cancelSearch(of: self) }

    func drop() {
        found = 0
        session?.drop(of: self)
    }

    /// While the windows have all places at the tool it asks again, for two seconds, as for what a script reads.
    private func patiently<Value: Sendable>(_ ask: (ProcessLabSession) async -> Result<Value, MemoryNo>?) async -> ProcessLabScriptSought<Value> {
        for _ in 0..<100 {
            guard let session else { return .gone }
            switch await ask(session) {
            case .success(let value)?: return .done(value)
            case nil: return .gone
            case .failure(.busy)?:
                guard !Task.isCancelled else { return .gone }
                try? await Task.sleep(for: .milliseconds(20))
            case .failure(let no)?: return ProcessLabScriptSought(no)
            }
        }
        return .not(.crowded)
    }
}

// What the tool says, as a script may hear it. sec-1, S6: what is not named here is `refused`, never the words of the tool.
extension ProcessLabScriptSought {
    init(_ no: MemoryNo) {
        self = switch no {
        case .over: .gone
        case .busy, .tooManySets: .not(.crowded)
        case .scan(.alreadyScanning): .not(.busy(.search))
        case .mapRuns: .not(.busy(.map))
        case .pathsRun: .not(.busy(.paths))
        case .textsRun: .not(.busy(.texts))
        case .unreadable: .not(.unreadable)
        case .file: .not(.noFile)
        default: .not(.refused)
        }
    }

    init(_ stop: ScanStop) {
        self = switch stop {
        case .cancelled: .not(.cancelled)
        case .targetGone: .gone
        case .noRegions: .not(.unreadable)
        case .results(let limit): .not(.tooMany(limit: limit))
        case .memory: .not(.full(.memory, found: nil))
        case .disk: .not(.full(.disk, found: nil))
        case .freeSpace: .not(.full(.freeSpace, found: nil))
        case .file: .not(.noFile)
        case .baseGone: .not(.refused)
        }
    }

    /// Of a search that did not begin: nothing that was there is gone.
    var ofNoBeginning: ProcessLabScriptSought { if case .not(let why) = self, why.hasBegun { .not(.refused) } else { self } }
}
