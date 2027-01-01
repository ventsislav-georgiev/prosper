import Foundation
import ProcessMemoryCore

/// #3593: whoever searches for ONE run of a script, or a made-up one; the next run has another. It has one set of results at a time, apart from those of the
/// window, which it neither changes nor tells of. All on the main actor. When the program is gone, each call does nothing or answers `.gone`.
@MainActor
protocol ProcessLabScriptSeeker: AnyObject {
    /// A first search, or a next one in what is there. `ended` is called exactly once for each call of this, with how many there are now: also
    /// when it is refused, cancelled, or the tool, the program or the lab ends. A refused one changes nothing. Of a next one that is stopped
    /// the results before it stay.
    func begin(_ search: MemorySearch, isFirst: Bool, _ ended: @escaping @MainActor (ProcessLabScriptSought<Int>) -> Void)
    /// The results from this place on, 0 the first, each with its bytes of now. No more than `most`; none past the end.
    func rows(from: Int, most: Int) async -> ProcessLabScriptSought<[MemoryRow]>
    /// Back to the results before the last next search: how many.
    func stepBack() async -> ProcessLabScriptSought<Int>
    /// The search that runs, if one does. It returns at once; its end comes by `ended`.
    func cancel()
    /// What was found goes, once for each set. It can come while a cancelled search still ends.
    func drop()
}

enum ProcessLabScriptSought<Value: Sendable>: Sendable {
    case done(Value)
    /// The program, or the tool.
    case gone
    case not(ProcessLabScriptSearchNot)
}

/// Why a search found nothing out. A case and never a text, so that no name of a tab and no number of a set can come along.
enum ProcessLabScriptSearchNot: Equatable, Sendable {
    enum Work: CaseIterable, Sendable { case search, map, paths, texts, own }
    enum Room: CaseIterable, Sendable {
        case disk, memory, freeSpace
        var sentence: String {
            switch self {
            case .disk: "The results need more room on the disk than scripts may use."
            case .memory: "The results need more memory than scripts may use."
            case .freeSpace: "There is not enough free space on the disk for the results."
            }
        }
    }
    /// It did not begin.
    case busy(Work), crowded, cannotPause, refused, nobody
    /// It began and stopped. `found`: how many there were by then, if that is known.
    case full(Room, found: Int?), tooMany(limit: Int), unreadable, noFile, cancelled

    var hasBegun: Bool {
        switch self {
        case .busy, .crowded, .cannotPause, .refused, .nobody: false
        case .full, .tooMany, .unreadable, .noFile, .cancelled: true
        }
    }

    var sentence: String {
        switch self {
        case .busy(.search): "A search is running in Process Lab."
        case .busy(.map): "A map of the pointers is being made in Process Lab."
        case .busy(.paths): "Process Lab is looking for the ways to an address."
        case .busy(.texts): "Process Lab is looking for texts."
        case .busy(.own): "This script is searching already: wait until that search ends."
        case .crowded: "Process Lab has too much to do now. Try it again later."
        case .cannotPause: "The program could not be paused for the search."
        case .refused: "This search cannot be made."
        case .nobody: "Scripts cannot search yet."
        case .full(let room, let found): room.sentence + (found.map { " There were \(Self.number($0)) by then." } ?? "") + " Look for something rarer, or in a smaller part of memory."
        case .tooMany(let limit): "There are more than \(Self.number(limit)) results. Look for something rarer."
        case .unreadable: "The memory of the program could not be read."
        case .noFile: "The results could not be kept on the disk."
        case .cancelled: "The search was cancelled."
        }
    }

    /// As the sentences of the scripts write one everywhere.
    static func number(_ value: Int) -> String { IntegerFormatStyle<Int>(locale: Locale(identifier: "en_US")).format(value) }
}

/// #3593: what one run found. It is over with its run: the search that runs is cancelled then, what was found goes, and no answer comes after it.
@MainActor
final class ProcessLabScriptSearch {
    /// What is looked for. `form` of a text: nil: both.
    enum Kind: Equatable, Sendable { case number(ProcessLabScriptCall.Number), text(TextForm?), bytes }
    struct Asked: Sendable { let search: MemorySearch, kind: Kind, isFirst: Bool }
    /// What is there. Of the whole set: later searches look at the same kind and places.
    struct There: Sendable {
        let kind: Kind, area: ScanArea, step: Int
        var found: Int
        /// One step back.
        var before: Int?
    }

    private let seeker: any ProcessLabScriptSeeker
    private(set) var there: There?
    /// The number of the search that runs.
    private var running: Int? { didSet { if (running == nil) != (oldValue == nil) { onChange() } } }
    /// #3611: it begins to search, or has ended.
    var onChange: () -> Void = {}
    private var last = 0, hasSet = false, isOver = false

    init(_ seeker: any ProcessLabScriptSeeker) { self.seeker = seeker }

    var isRunning: Bool { running != nil }

    func begin(_ asked: Asked, _ done: @escaping @MainActor (ProcessLabScriptSought<Int>) -> Void) {
        guard !isOver else { return done(.gone) }
        guard running == nil else { return done(.not(.busy(.own))) }
        let hadSet = hasSet
        last += 1
        let mine = last
        (running, hasSet) = (mine, true)
        seeker.begin(asked.search, isFirst: asked.isFirst) { [weak self] end in
            guard let self, running == mine else { return }
            running = nil
            switch end {
            case .done(let found): there = There(kind: asked.kind, area: asked.search.area, step: asked.search.step ?? 1, found: found, before: asked.isFirst ? nil : there?.found)
            case .not(let why) where !why.hasBegun: hasSet = hadSet
            // What was there before a first search is gone with its beginning.
            case .not, .gone: if asked.isFirst { forget() }
            }
            done(end)
        }
    }

    func rows(from: Int, most: Int) async -> ProcessLabScriptSought<[MemoryRow]> {
        let rows = await seeker.rows(from: from, most: most)
        if case .done(let all) = rows { return .done(Array(all.prefix(most))) }
        return rows
    }

    func stepBack() async -> ProcessLabScriptSought<Int> {
        let end = await seeker.stepBack()
        if !isOver, case .done(let found) = end {
            there?.found = found
            there?.before = nil
        }
        return end
    }

    /// A new one: what was found goes.
    func forget() {
        guard running == nil else { return }
        there = nil
        drop()
    }

    /// The run is over. Any number of times.
    func end() {
        guard !isOver else { return }
        isOver = true
        let isSearching = running != nil
        // First: the end may come inside the cancel, and nobody waits for it any more.
        (running, there) = (nil, nil)
        if isSearching { seeker.cancel() }
        drop()
    }

    private func drop() {
        guard hasSet else { return }
        hasSet = false
        seeker.drop()
    }
}

extension ProcessLabScriptWords {
    static let noResults = "There are no results: search.first comes first."
    static let noStepBack = "There is no search to go back to: one step is kept, after search.next."
}
