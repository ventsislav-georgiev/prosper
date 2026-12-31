import Foundation
import StatsCore

// #3233: the columns "Arguments" and "Working Folder", and the arguments in the tip of the name.
// Arguments can hold passwords. They are in the memory of this book and in the rows on screen while somebody shows them, and
// nowhere else: not kept, not logged, not in an answer to an agent.

/// How arguments are written.
enum ProcessArgumentWords {
    static let secret = "Arguments may hold passwords."
    /// Signs of a line, and how many of them a cell draws; the tip has the whole line.
    static let longest = 4_096, inCell = 512
    /// In the tip of the name.
    static let tipLines = 3, tipWidth = 100

    /// On one line: a blank inside an argument stands in quotes, and a sign without a picture is written out, as on the page General.
    static func line(_ list: [String], isCut: Bool) -> String {
        var out = String.UnicodeScalarView(), isCut = isCut
        for (place, one) in list.enumerated() {
            guard out.count <= longest else { break }
            if place > 0 { out.append(" ") }
            // Cut before it is cleaned: it can be a megabyte.
            let short = String(one.unicodeScalars.prefix(longest + 1)), clean = ProcessGeneralContent.line(short)
            let isQuoted = short.contains(where: \.isWhitespace)
            out.append(contentsOf: (isQuoted ? "\"" + clean.replacingOccurrences(of: "\"", with: "\\\"") + "\"" : clean).unicodeScalars)
        }
        if out.count > longest { (out, isCut) = (String.UnicodeScalarView(out.prefix(longest)), true) }
        return String(out) + (isCut ? "\u{2026}" : "")
    }

    static func row(_ answer: ProcessDetailAnswer<ProcessArguments>, path: String?) -> ProcessRowCommandLine {
        switch answer {
        case .late: return .late
        case .not(let why): return .not(why)
        case .given(let all):
            let (list, isCut) = all.behindName(path: path)
            return .line(line(list, isCut: isCut))
        }
    }

    static let none = "This program was started without arguments."
    /// Why a cell has none.
    @Sendable static func lacking(_ row: ProcessRow) -> String? {
        switch row.commandLine {
        case nil, .late: ProcessColumnSpec.tooEarly
        case .line: none
        case .not(let why): ProcessGeneralContent.text(why)
        }
    }

    static func tip(_ answer: ProcessRowCommandLine) -> String {
        switch answer {
        case .late: "Arguments: " + ProcessColumnSpec.notComing
        case .line(let text): text.isEmpty ? "Arguments: none" : folded("Arguments: " + text)
        case .not(let why): "Arguments: " + ProcessGeneralContent.text(why)
        }
    }

    /// At most `tipLines` lines, broken at a blank where one is near the end.
    private static func folded(_ text: String) -> String {
        var rest = text[...], lines: [String] = []
        while !rest.isEmpty, lines.count < tipLines {
            guard rest.count > tipWidth else { return (lines + [String(rest)]).joined(separator: "\n") }
            let most = rest.prefix(tipWidth)
            if lines.count == tipLines - 1 { return (lines + [most + "\u{2026}"]).joined(separator: "\n") }
            let end = most.lastIndex(of: " ").flatMap { most.distance(from: $0, to: most.endIndex) < 30 ? $0 : nil } ?? most.endIndex
            lines.append(String(rest[..<end]))
            rest = rest[end...].drop { $0 == " " }
        }
        return lines.joined(separator: "\n")
    }
}

/// What the rows of the list get from the book.
struct ProcessArgumentLook: Sendable {
    struct Known<Value: Sendable & Equatable>: Sendable, Equatable {
        /// `ProcessRow.program` of the row it was read for: with another one the process has become another program.
        let program: Int
        let value: Value
    }
    /// Another one after each answer that brought something, and for each choice of what is wanted.
    let edition: Int
    /// Whose programs were asked.
    let user: UInt32
    /// nil: not wanted.
    let arguments: [ProcessIdentity: Known<ProcessRowCommandLine>]?
    let folders: [ProcessIdentity: ProcessDetailAnswer<String>]?

    /// Why this program is not asked, or nil.
    static func refusal(_ row: ProcessRow, user: UInt32) -> ProcessDetailFault? {
        if row.state == .zombie { return .ended }
        return row.userID == user ? nil : .belongsTo(row.userID == 0 ? "root" : row.user ?? "user \(row.userID)")
    }

    /// Without a look nothing is known, and what a row had goes.
    static func fill(_ look: Self?, _ rows: inout [ProcessRow]) {
        guard let look else {
            for place in rows.indices { (rows[place].commandLine, rows[place].workingFolder) = (nil, nil) }
            return
        }
        for place in rows.indices {
            let row = rows[place], why = refusal(row, user: look.user)
            rows[place].commandLine = look.arguments.map { all in
                why.map { .not($0) } ?? all[row.id].flatMap { $0.program == row.program ? $0.value : nil } ?? .late
            }
            rows[place].workingFolder = look.folders.map { all in why.map { .not($0) } ?? all[row.id] ?? .late }
        }
    }
}

/// The arguments and the working folders of the person's own programs, for one list. It has no timer: it reads when the list asks
/// after a reading of its own, the arguments once for each program, the folders again after `every`.
@MainActor
final class ProcessArgumentBook {
    struct Source: Sendable {
        var arguments: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments>
        /// The path alone: nothing in the folder is touched.
        var folder: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<String>
        var user: UInt32 = geteuid()

        static var live: Source {
            let calls = ProcessDetailSource.live { _, _ in nil }
            return Source(arguments: calls.arguments, folder: calls.folder)
        }
    }
    nonisolated static let every = Duration.seconds(10)

    private let source: Source, now: () -> ContinuousClock.Instant
    private var arguments: [ProcessIdentity: ProcessArgumentLook.Known<ProcessRowCommandLine>] = [:]
    private var folders: [ProcessIdentity: ProcessDetailAnswer<String>] = [:], foldersAt: ContinuousClock.Instant?
    private var wantsArguments = false, wantsFolders = false
    private var edition = 0, isGoing = false
    /// Asked for while it read: once more after it.
    private var later: [ProcessRow]?
    /// The program under the pointer.
    private var pointed: (id: ProcessIdentity, program: Int, answer: ProcessRowCommandLine)?
    /// Something new is there.
    var hear: () -> Void = {}

    init(_ source: Source, now: @escaping () -> ContinuousClock.Instant = { .now }) { (self.source, self.now) = (source, now) }

    /// Whether anything of a program's arguments is kept, for tests.
    var holdsArguments: Bool { !arguments.isEmpty || pointed != nil }

    /// What the list shows now. What it does not show is forgotten.
    func follow(arguments: Bool, folders: Bool) {
        guard (arguments, folders) != (wantsArguments, wantsFolders) else { return }
        (wantsArguments, wantsFolders) = (arguments, folders)
        if !arguments { self.arguments = [:] }
        if !folders { (self.folders, foldersAt) = ([:], nil) }
        if !arguments, !folders { later = nil }
        edition += 1
    }

    func stop() {
        follow(arguments: false, folders: false)
        (pointed, hear) = (nil, {})
    }

    /// nil: nothing is wanted.
    var look: ProcessArgumentLook? {
        guard wantsArguments || wantsFolders else { return nil }
        return ProcessArgumentLook(edition: edition, user: source.user, arguments: wantsArguments ? arguments : nil, folders: wantsFolders ? folders : nil)
    }

    /// After a reading of a list that can be seen. The list never waits for this.
    func ask(_ rows: [ProcessRow]) {
        guard wantsArguments || wantsFolders else { return }
        guard !isGoing else { return later = rows }
        let there = Set(rows.lazy.map(\.id)), mine = rows.filter { ProcessArgumentLook.refusal($0, user: source.user) == nil }
        arguments = arguments.filter { there.contains($0.key) }
        folders = folders.filter { there.contains($0.key) }
        let time = now(), isOld = foldersAt.map { $0.duration(to: time) >= Self.every } ?? true
        let forArguments = wantsArguments ? mine.filter { arguments[$0.id]?.program != $0.program }.map { ($0.id, $0.program, $0.path) } : []
        let forFolders = wantsFolders ? mine.map(\.id).filter { isOld || folders[$0] == nil } : []
        if wantsFolders, isOld { foldersAt = time }
        guard !forArguments.isEmpty || !forFolders.isEmpty else { return }
        isGoing = true
        let source = source
        Task { [weak self] in
            let (lines, places) = await ProcessDetailWork.files {
                (forArguments.map { id, program, path in (id, program, ProcessArgumentWords.row(source.arguments(id), path: path)) },
                 forFolders.map { ($0, source.folder($0)) })
            }
            self?.take(lines, places)
        }
    }

    private func take(_ lines: [(ProcessIdentity, Int, ProcessRowCommandLine)], _ places: [(ProcessIdentity, ProcessDetailAnswer<String>)]) {
        isGoing = false
        let (oldArguments, oldFolders) = (arguments, folders)
        // The column may have gone meanwhile.
        if wantsArguments { for (id, program, line) in lines { arguments[id] = .init(program: program, value: line) } }
        if wantsFolders { for (id, folder) in places { folders[id] = folder } }
        if arguments != oldArguments || folders != oldFolders {
            edition += 1
            hear()
        }
        if let rows = later {
            later = nil
            ask(rows)
        }
    }

    // MARK: the tip

    /// The pointer is on this program's name; nil: on none, and what was read for it goes.
    func point(at row: ProcessRow?) {
        guard let row else { return pointed = nil }
        if let pointed, pointed.id == row.id, pointed.program == row.program { return }
        let id = row.id, program = row.program, path = row.path
        if let why = ProcessArgumentLook.refusal(row, user: source.user) { return pointed = (id, program, .not(why)) }
        if let known = arguments[id], known.program == program { return pointed = (id, program, known.value) }
        pointed = (id, program, .late)
        let source = source
        Task { [weak self] in
            let line = await ProcessDetailWork.files { ProcessArgumentWords.row(source.arguments(id), path: path) }
            guard let self, let pointed, pointed.id == id, pointed.program == program else { return }
            self.pointed = (id, program, line)
        }
    }

    /// For the tip that is about to come: what is known now. Nobody waits.
    func pointed(_ row: ProcessRow) -> ProcessRowCommandLine {
        point(at: row)
        return pointed?.answer ?? .late
    }
}
