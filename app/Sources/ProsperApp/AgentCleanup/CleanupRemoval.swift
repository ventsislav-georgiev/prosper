import Darwin
import Foundation

// #2967 (#2901, piece C4): the values of a removal as the page shows them. Nothing here draws and nothing here removes.
// The words are in CleanupRemoveWords.

/// What is asked before one removal. It is about the facts it was made from; other facts need another question.
struct CleanupQuestion: Equatable, Identifiable, Sendable {
    /// Never given twice by one model.
    let id: Int
    /// The id of the row.
    let row: String
    /// Ready to draw; the first of the lines says it too.
    let path: String
    /// All of them are to be said before the yes, in this order.
    let lines: [String]
    /// The name of the yes.
    let yes: String
}

enum CleanupRemoval: Equatable, Sendable {
    case nothing, asking(CleanupQuestion)
    case running(row: String, since: Date, stop: Stop)

    enum Stop: Equatable, Sendable {
        /// The engine has not said yet that it begins to write. A stop can still be too late.
        case can
        /// The person asked for it, and the engine has not answered.
        case asked
        /// The engine writes and runs to its end.
        case tooLate
    }

    /// The row it is about.
    var row: String? {
        switch self {
        case .nothing: nil
        case .asking(let q): q.row
        case .running(let row, _, _): row
        }
    }
}

/// What became of the last try on a row that is still in the list.
struct CleanupSaid: Equatable, Sendable {
    let text: String
    /// Whether a new try makes sense before the next look.
    let again: Bool
}

/// A text that is used as it is and never drawn, beside its form to be drawn.
struct CleanupExact: Equatable, Sendable {
    let exact: String
    let shown: String
}

/// The list of what was removed.
struct CleanupPast: Equatable, Sendable {
    static let most = 50

    struct Row: Equatable, Identifiable, Sendable {
        let id: String
        let what: String
        let when: String
        let result: String
        /// Where it is in the Trash; nil when nothing is there any more.
        let trash: CleanupExact?
        /// The shell line that brings a work copy back.
        let back: CleanupExact?
        /// Why there is no such line; nil when there is one.
        let noBack: String?
    }

    /// Newest first, the first `most`.
    let rows: [Row]
    let more: Int
    /// What could not be read of the log, in one sentence.
    let unread: String?

    /// Looks at the disk, so off the main thread.
    init(_ read: CleanupRecord.Read) {
        rows = read.entries.prefix(Self.most).map { Row($0) }
        more = read.entries.count - rows.count
        unread = CleanupRemoveWords.unread(read)
    }

    /// A link that leads nowhere is there too.
    fileprivate static func isThere(_ path: String) -> Bool {
        var st = stat()
        return path.hasPrefix("/") && lstat(path, &st) == 0
    }
}

extension CleanupPast.Row {
    init(_ e: CleanupRecord.Entry) {
        id = e.start.id
        what = CleanupRemoveWords.what(e.start)
        when = CleanupRemoveWords.when(e.start.time)
        result = CleanupRemoveWords.result(e)
        trash = e.end?.trash.flatMap { CleanupPast.isThere($0) ? CleanupExact(exact: $0, shown: CleanupWords.path($0)) : nil }
        noBack = CleanupRemoveWords.noBack(e)
        back = noBack == nil ? e.start.back.map { CleanupExact(exact: $0, shown: CleanupRemoveWords.command($0)) } : nil
    }
}
