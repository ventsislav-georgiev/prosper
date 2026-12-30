import Foundation
import StatsCore
import os

/// #3375: what is looked for in the names of open files.
struct ProcessFileQuery: Sendable {
    let matcher: RowMatcher
    /// Of a file or folder that was dropped: that one, and what is below it. Folded as `ProcessFolders` does.
    let place: [UInt8]?

    init(_ search: RowSearch) { (matcher, place) = (RowMatcher(search, ofPrograms: false), nil) }
    /// The kernel tells a path without links, so the links in this one are followed: one call to its disk.
    init(place path: String, real: (String) -> String? = CleanupFinder.realPath) { (matcher, place) = (RowMatcher(RowSearch()), ProcessFolders.folded(real(path) ?? path)) }

    /// nil: a pattern was still not done when `isLate` said true.
    func fits(_ name: String, isPath: Bool, isLate: () -> Bool) -> Bool? {
        guard let place else { return matcher.fits(name, isLate: isLate) }
        return isPath && ProcessFolders.isIn(ProcessFolders.folded(name), place)
    }
}

/// What came of one program.
struct ProcessFileFound: Sendable {
    enum End: Sendable, Equatable {
        case searched
        /// Something of it was not told, or macOS cut its list.
        case partly
        case refused, ended
        /// Its call has not come back: a disk that does not answer.
        case silent
        case tooSlow
    }
    var rows: [PlainListRow] = [], end = End.searched
}

/// The columns of the window, in their usual order.
enum ProcessFileSearchColumn: String, CaseIterable {
    case program, pid, kind, name, access

    var column: PlainListColumn {
        switch self {
        case .program: PlainListColumn(id: rawValue, title: "Program", hint: "The program that has it open.", width: 150)
        case .pid: PlainListColumn(id: rawValue, title: "PID", hint: "The number of the process.", width: 72, isRight: true)
        case .kind: PlainListColumn(id: rawValue, title: "Kind", hint: "What it is, and whether the program opened it or has it in its memory.", width: 116)
        case .name: PlainListColumn(id: rawValue, title: "Name", hint: "The path of a file or folder, the addresses of a socket.", width: 380, isWide: true, isCutInMiddle: true)
        case .access: PlainListColumn(id: rawValue, title: "Access", hint: "What the program can do with it.", width: 92)
        }
    }
}

enum ProcessFileSearch {
    typealias Program = ProcessFileSearchSource.Program
    /// Processor time for one name. A pattern that takes longer ends the search.
    static let limit: UInt64 = 250_000_000
    static let endedWord = "ended"

    static func id(_ program: ProcessIdentity) -> String { "\(program.pid) \(program.startSeconds) \(program.startMicroseconds)" }

    /// One program, beside the main thread. `isWanted` is asked between two names.
    static func look(_ program: Program, _ query: ProcessFileQuery, _ source: ProcessFileSearchSource, limit: UInt64 = ProcessFileSearch.limit,
                     isWanted: () -> Bool) -> ProcessFileFound {
        var found = ProcessFileFound(), known: [String: Bool] = [:]
        /// nil: no more names are wanted.
        func fits(_ name: String, shown: String, isPath: Bool) -> Bool? {
            guard isWanted() else { return nil }
            if let before = known[name] { return before }
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            func isLate() -> Bool { !isWanted() || clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start > limit }
            for text in shown == name ? [name] : [name, shown] {
                guard let isHit = query.fits(text, isPath: isPath, isLate: isLate) else {
                    if isWanted() { found.end = .tooSlow }
                    return nil
                }
                if isHit {
                    known[name] = true
                    return true
                }
            }
            known[name] = false
            return false
        }
        func add(_ key: String, _ kind: PlainListCell, _ name: String, _ access: PlainListCell, path: String?) {
            found.rows.append(row(program, key, kind, name, access, path: path))
        }

        guard isWanted() else { return found }
        if case .given(let path) = source.folder(program.id) {
            guard let isHit = fits(path, shown: ProcessText.shown(path), isPath: true) else { return found }
            if isHit { add("w", PlainListCell("Working folder", hint: "The program works in this folder. It counts as open: its disk cannot be ejected."), ProcessText.shown(path), PlainListCell(none: "The program only stands in it."), path: path) }
        }

        guard isWanted() else { return found }
        let files = source.files(program.id)
        if let files = files.value {
            if files.isCut || files.total > files.files.count { found.end = .partly }
            for file in files.files {
                let shown = file.shownName
                if shown.isEmpty {
                    // A file always has a path; a pipe or a queue often has no name, and then nobody looks for it.
                    if file.kind == .file || file.kind == .folder || file.kind == .device { found.end = .partly }
                    continue
                }
                guard let isHit = fits(file.socket == nil ? file.name : shown, shown: shown, isPath: file.isPath) else { return found }
                if isHit { add("f \(file.id)", ProcessFileColumn.kind.cell(file), shown, ProcessFileColumn.access.cell(file), path: file.isPath ? file.name : nil) }
            }
        }

        guard isWanted() else { return found }
        let libraries = source.libraries(program.id, isWanted)
        guard isWanted() else { return found }
        if let libraries = libraries.value {
            if !libraries.isWhole || libraries.total > libraries.libraries.count { found.end = .partly }
            for one in libraries.libraries where !one.file.path.isEmpty {
                let shown = ProcessText.shown(one.file.path)
                guard let isHit = fits(one.file.path, shown: shown, isPath: one.file.isPath) else { return found }
                let kind = one.isProgram ? PlainListCell("Program file", hint: "The program itself: it runs from this file.")
                    : one.canRun ? PlainListCell("Library", hint: "The program has it in its memory and can run what stands in it.")
                    : PlainListCell("Mapped file", hint: "The program has it in its memory.")
                if isHit { add("m \(one.id)", kind, shown, PlainListCell(none: "It is in the program's memory, not open under a number."), path: one.file.isPath ? one.file.path : nil) }
            }
        }

        if files.value == nil || libraries.value == nil {
            if files == .not(.ended) || libraries == .not(.ended) { found.end = .ended } else { found.end = files.value == nil && libraries.value == nil ? .refused : .partly }
        }
        return found
    }

    private static func row(_ program: Program, _ key: String, _ kind: PlainListCell, _ name: String, _ access: PlainListCell, path: String?) -> PlainListRow {
        let app = ProcessText.shown(program.name)
        let cells = [PlainListCell(app, hint: program.path.map(ProcessText.shown) ?? app), PlainListCell(String(program.id.pid), Double(program.id.pid)), kind, PlainListCell(name, hint: name), access]
        let spoken = [app, "process \(program.id.pid)", kind.text, name, access.order == .unknown ? "" : access.text].filter { !$0.isEmpty }.joined(separator: ", ")
        var row = PlainListRow(id: "\(id(program.id)) \(key)", cells: cells, spoken: spoken)
        (row.program, row.path, row.canOpen) = (program.path, path, true)
        return row
    }

    /// The same row, once its program is known to have ended.
    static func ended(_ row: PlainListRow) -> PlainListRow {
        var cells = row.cells
        guard row.kind != .ended, let app = cells.first else { return row }
        cells[0] = PlainListCell("\(app.text) (\(endedWord))", sortedBy: RowMatcher.Form.folded.of(app.text), hint: "This program has ended.")
        var new = PlainListRow(id: row.id, cells: cells, spoken: "\(row.spoken), \(endedWord)", kind: .ended)
        (new.program, new.path, new.canOpen) = (row.program, row.path, row.canOpen)
        return new
    }

    /// The calls that are out. One that a disk keeps for good is not made a second time at the next search.
    private static let out = OSAllocatedUnfairLock<Set<ProcessIdentity>>(initialState: [])

    /// As `look`, in the line of all such calls. nil: nobody wanted it any more.
    static func look(_ program: Program, _ query: ProcessFileQuery, _ source: ProcessFileSearchSource, _ visit: ProcessWanted) async -> ProcessFileFound? {
        guard out.withLock({ $0.insert(program.id).inserted }) else { return ProcessFileFound(end: .silent) }
        let found = await ProcessDetailWork.line.run(isWanted: { visit.isOn }) { look(program, query, source) { visit.isOn } }
        out.withLock { _ = $0.remove(program.id) }
        return found
    }
}

/// How many programs were looked at, and why others were not.
struct ProcessFileSearchCount: Equatable, Sendable {
    var searched = 0, partly = 0, others = 0, refused = 0, ended = 0, silent = 0
    /// Not asked any more when the search was stopped.
    var left = 0
    var missed: Int { others + refused + ended + silent + left }

    mutating func take(_ end: ProcessFileFound.End) {
        switch end {
        case .searched: searched += 1
        case .partly: (searched, partly) = (searched + 1, partly + 1)
        case .refused: refused += 1
        case .ended: ended += 1
        case .silent: silent += 1
        case .tooSlow: break
        }
    }

    static func programs(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "program" : "programs")" }

    /// One line. What is zero is not said, but the two sums are.
    var line: String {
        let why = [(others, others == 1 ? "belongs to another user" : "belong to other users"), (refused, refused == 1 ? "is not shown by macOS" : "are not shown by macOS"),
                   (silent, "did not answer"), (ended, "ended meanwhile"), (left, left == 1 ? "was not reached" : "were not reached")].filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }
        return "\(Self.programs(searched)) searched\(partly > 0 ? " (\(partly.formatted()) only in part)" : ""), \(missed.formatted()) not"
            + (why.isEmpty ? "" : ": \(why.joined(separator: ", "))")
    }
}
