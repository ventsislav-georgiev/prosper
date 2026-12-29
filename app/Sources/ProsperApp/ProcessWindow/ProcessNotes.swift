import Combine
import Foundation
import ProsperEngineKernel
import StatsCore

/// #3095: the colours a person can give a program. The raw value is what is stored.
enum ProcessHighlight: String, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple

    var title: String { rawValue.capitalized }
    var kind: ProcessRowKind {
        switch self {
        case .red: .highlightRed
        case .orange: .highlightOrange
        case .yellow: .highlightYellow
        case .green: .highlightGreen
        case .blue: .highlightBlue
        case .purple: .highlightPurple
        }
    }
}

/// #3095: what a person wrote about a program, and how its rows look.
struct ProcessNote: Equatable, Sendable {
    /// The path as the kernel gives it, byte by byte: an accent written in another way is another path. Never the name.
    struct Key: Hashable, Sendable {
        let path: String
        /// nil: whatever its arguments are. They can hold passwords: they stand in the file and nowhere else.
        var arguments: [String]?

        static func == (one: Self, other: Self) -> Bool {
            func same(_ a: String, _ b: String) -> Bool {
                let count = a.utf8.count
                return count == b.utf8.count && a.withCString { one in b.withCString { memcmp(one, $0, count) == 0 } }
            }
            guard same(one.path, other.path) else { return false }
            switch (one.arguments, other.arguments) {
            case (nil, nil): return true
            case (let a?, let b?): return a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
            default: return false
            }
        }
    }

    var key: Key
    var comment = ""
    /// As it is stored. The name of a colour that only a newer version has stays, and gives no colour.
    var highlight: String?
    var isCollapsed = false
    /// #3168: put in the background each time it starts, by ProcessBackgroundKeeper.
    var isAlwaysInBackground = false
    /// The fields that only a newer version knows, as JSON.
    fileprivate(set) var rest: Data?

    var kind: ProcessRowKind? { highlight.flatMap(ProcessHighlight.init(rawValue:))?.kind }
    /// It says nothing, so it is not kept.
    var isEmpty: Bool { comment.isEmpty && highlight == nil && !isCollapsed && !isAlwaysInBackground && rest == nil }

    init(_ key: Key) { self.key = key }
}

/// #3095: all of them, found by program.
struct ProcessNotes: Equatable, Sendable {
    private(set) var all: [ProcessNote] = []
    private var places: [ProcessNote.Key: Int] = [:]
    /// The programs that have an entry with arguments: only of these are the arguments read.
    private var exact = Set<ProcessNote.Key>()
    private var version = 1
    private var rest: Data?

    static func == (one: Self, other: Self) -> Bool { one.all == other.all && one.version == other.version && one.rest == other.rest }

    func note(_ key: ProcessNote.Key) -> ProcessNote? { places[key].map { all[$0] } }
    func needsArguments(_ path: String) -> Bool { !exact.isEmpty && exact.contains(.init(path: path)) }

    /// The entry with these arguments goes before the one without. `arguments`: nil: not known.
    func match(_ path: String, _ arguments: [String]?) -> ProcessNote? {
        if let arguments, needsArguments(path), let place = places[.init(path: path, arguments: arguments)] { return all[place] }
        return places[.init(path: path)].map { all[$0] }
    }

    /// #3168: which entry keeps a program in the background. Not as `match`: a comment on the exact entry does not switch the
    /// general rule off. `arguments`: nil: not known.
    enum BackgroundRule: Equatable, Sendable { case none, general, exact }
    func backgroundRule(_ path: String, _ arguments: [String]?) -> BackgroundRule {
        if let arguments, note(.init(path: path, arguments: arguments))?.isAlwaysInBackground == true { return .exact }
        return note(.init(path: path))?.isAlwaysInBackground == true ? .general : .none
    }

    /// In place of the one with the same key; one that says nothing goes.
    mutating func set(_ note: ProcessNote) {
        if let place = places[note.key] {
            if note.isEmpty { all.remove(at: place) } else { all[place] = note }
        } else if !note.isEmpty {
            all.append(note)
        }
        index()
    }

    /// #3169: many with one look at the whole list. One that says nothing goes.
    mutating func set(_ notes: [ProcessNote]) {
        for note in notes {
            if let place = places[note.key] { all[place] = note } else { places[note.key] = all.count; all.append(note) }
        }
        all.removeAll(where: \.isEmpty)
        index()
    }

    mutating func remove(_ key: ProcessNote.Key) {
        all.removeAll { $0.key == key }
        index()
    }

    private mutating func index() {
        places = Dictionary(all.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { first, _ in first })
        exact = Set(all.lazy.filter { $0.key.arguments != nil }.map { .init(path: $0.key.path) })
    }

    // MARK: the file

    private static let entryFields: Set<String> = ["path", "arguments", "comment", "highlight", "collapsed", "background"]

    init() {}

    /// nil: not a file of this kind, or a damaged one.
    init?(json: Data) {
        guard let top = try? JSONSerialization.jsonObject(with: json) as? [String: Any], let list = top["notes"] as? [[String: Any]] else { return nil }
        func other(_ fields: [String: Any], than known: Set<String>) -> Data? {
            let rest = fields.filter { !known.contains($0.key) }
            return rest.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: rest, options: .sortedKeys)
        }
        for fields in list {
            guard let path = fields["path"] as? String else { return nil }
            var note = ProcessNote(.init(path: path))
            if let value = fields["arguments"] {
                guard let arguments = value as? [String] else { return nil }
                note.key.arguments = arguments
            }
            if let value = fields["comment"] {
                guard let comment = value as? String else { return nil }
                note.comment = comment
            }
            if let value = fields["highlight"] {
                guard let highlight = value as? String else { return nil }
                note.highlight = highlight
            }
            if let value = fields["collapsed"] {
                guard let isCollapsed = value as? Bool else { return nil }
                note.isCollapsed = isCollapsed
            }
            if let value = fields["background"] {
                guard let isAlwaysInBackground = value as? Bool else { return nil }
                note.isAlwaysInBackground = isAlwaysInBackground
            }
            note.rest = other(fields, than: Self.entryFields)
            if !note.isEmpty { all.append(note) }
        }
        version = top["version"] as? Int ?? 1
        rest = other(top, than: ["notes", "version"])
        index()
    }

    func json() throws -> Data {
        func fields(_ rest: Data?) -> [String: Any] { rest.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
        var top = fields(rest)
        top["version"] = version
        top["notes"] = all.map { note in
            var one = fields(note.rest)
            one["path"] = note.key.path
            one["arguments"] = note.key.arguments
            if !note.comment.isEmpty { one["comment"] = note.comment }
            one["highlight"] = note.highlight
            if note.isCollapsed { one["collapsed"] = true }
            if note.isAlwaysInBackground { one["background"] = true }
            return one
        }
        return try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }
}

/// #3095: the comments and highlights, in one file. Two Prospers at once: each has read the file when it first needed it, and
/// the one that writes last wins with its whole list. Read and written on the main thread: the file is small, and a write is
/// always something the person has just done.
@MainActor
final class ProcessNoteStore: ObservableObject {
    static let most = 1_000, mostCharacters = 2_000, mostArgumentBytes = 16_384, mostBytes = 8 << 20
    static let full = "\(most.formatted(.number.locale(Locale(identifier: "en_US")))) programs have a comment, a highlight or a rule already. Take one away first."
    static let tooMuch = "The comments and highlights take up too much room in their file. Shorten or take away some first."

    static func number(_ n: Int) -> String { n.formatted(.number.locale(Locale(identifier: "en_US"))) }
    static func tooLong(_ count: Int) -> String {
        "Not saved: a comment has at most \(number(mostCharacters)) characters, and this one has \(number(count))."
    }

    /// #3169: while it is typed. nil: it is not too long.
    static func tooMany(_ text: String) -> String? {
        guard text.utf8.count > mostCharacters, !isBlank(text) else { return nil }
        let over = text.count - mostCharacters
        guard over > 0 else { return nil }
        return "\(number(over)) \(over == 1 ? "character" : "characters") too many: a comment has at most \(number(mostCharacters)). Shorten it, or only its beginning is kept."
    }

    /// #3171: there is nothing to see in it, and it is kept as no comment.
    static func isBlank(_ text: some StringProtocol) -> Bool { text.allSatisfy(\.isWhitespace) }

    /// #3169: the beginning that can be kept. #3171: from the first sign that can be seen when only blanks would be kept.
    static func fitting(_ text: String) -> String {
        var out = "", bytes = 0
        let head = text.prefix(mostCharacters)
        for sign in isBlank(head) ? text.drop(while: \.isWhitespace).prefix(mostCharacters) : head {
            bytes += sign.utf8.count
            guard bytes <= mostCharacters * 16 else { break }
            out.append(sign)
        }
        return out
    }

    /// The person's own. A test that reaches it keeps nothing.
    static let live = ProcessNoteStore(file: NSClassFromString("XCTestCase") != nil ? nil
        : EngineHost.current.storageRoot.appendingPathComponent("process-notes.json"))

    private(set) var notes = ProcessNotes()
    /// Why the list is empty or cannot be kept; one line for the window.
    @Published private(set) var problem: String?
    /// After each change of `notes`.
    let changes = PassthroughSubject<Void, Never>()
    /// What is there could not be read nor put aside: it is not written over.
    private var isBlocked = false
    private let file: URL?

    /// `file` nil: nothing is kept.
    init(file: URL?) {
        self.file = file
        read()
    }

    /// Writes first: when that fails nothing has changed, and the answer says why. nil: done.
    @discardableResult
    func change(_ body: (inout ProcessNotes) -> String?) -> String? {
        var new = notes
        if let why = body(&new) { return why }
        guard new != notes else { return nil }
        if new.all.count > Self.most, new.all.count > notes.all.count { return Self.full }
        if let file {
            if isBlocked { return problem }
            guard let bytes = try? new.json() else { return "Not saved: the comments could not be put in a file." }
            guard bytes.count <= Self.mostBytes else { return Self.tooMuch }
            if let why = Self.write(bytes, to: file) { return "Not saved: \(why)." }
        }
        notes = new
        changes.send()
        return nil
    }

    private func read() {
        guard let file else { return }
        var look = stat()
        if lstat(file.path, &look) != 0, errno == ENOENT { return }
        do {
            if let found = ProcessNotes(json: try BoundedFileRead.data(file, maxBytes: Self.mostBytes)) { notes = found } else { putAside(file) }
        } catch BoundedFileRead.Failure.tooLarge {
            putAside(file)
        } catch {
            isBlocked = true
            problem = "The file with your comments and highlights cannot be read, so none can be shown or saved: \(file.lastPathComponent)."
        }
    }

    /// Under a name that nothing has. Nothing is ever written over.
    private func putAside(_ file: URL) {
        let name = file.deletingPathExtension().lastPathComponent, folder = file.deletingLastPathComponent()
        for n in 1...100 {
            let aside = folder.appendingPathComponent(name + (n == 1 ? "-damaged" : "-damaged-\(n)") + ".json")
            if renamex_np(file.path, aside.path, UInt32(RENAME_EXCL)) == 0 {
                problem = "The file with your comments and highlights is damaged. It is kept as \(aside.lastPathComponent), and the list starts empty."
                return
            }
            guard errno == EEXIST else { break }
        }
        isBlocked = true
        problem = "The file with your comments and highlights is damaged and cannot be put aside, so nothing can be saved: \(file.lastPathComponent)."
    }

    /// A new file beside it, for the person alone, then renamed over it: a kill leaves the old one or the new one. As LidGraceFile.
    private static func write(_ bytes: Data, to file: URL) -> String? {
        let folder = file.deletingLastPathComponent(), fresh = folder.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)").path
        func reason() -> String { String(cString: strerror(errno)) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(fresh, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return reason() }
        var why: String?
        bytes.withUnsafeBytes { all in
            var done = 0
            while done < all.count {
                let n = Darwin.write(fd, all.baseAddress! + done, all.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { why = reason(); return }
                done += n
            }
        }
        if why == nil, fsync(fd) != 0 { why = reason() }
        close(fd)
        if why == nil, rename(fresh, file.path) != 0 { why = reason() }
        if why != nil { unlink(fresh) }
        return why
    }
}

/// #3095: gives the rows of a reading what is kept of their programs. A copy goes to the reader with each reading.
struct ProcessNoteLook: Sendable {
    struct Program: Sendable {
        let path: String
        /// Not yet: the row has no entry until it is known which one is meant.
        var isLate = true
        /// nil: late, or macOS does not tell them: then the entry without arguments counts.
        var arguments: [String]?
    }
    var notes = ProcessNotes()
    /// Those whose arguments were asked for, once each. One that runs another program from the same file keeps the first answer.
    var programs: [ProcessIdentity: Program] = [:]
    /// Goes up with each change: a reading that began before it has older entries.
    var edition = 0

    func isLate(_ row: ProcessRow) -> Bool {
        guard let path = row.path, notes.needsArguments(path) else { return false }
        return programs[row.id].map { $0.isLate || $0.path != path } ?? true
    }

    func note(of row: ProcessRow) -> ProcessNote? {
        guard let path = row.path, !isLate(row) else { return nil }
        return notes.match(path, notes.needsArguments(path) ? programs[row.id]?.arguments : nil)
    }

    /// #3168: while the arguments are not known, only the general rule is.
    func backgroundRule(of row: ProcessRow) -> ProcessNotes.BackgroundRule {
        guard let path = row.path else { return .none }
        return notes.backgroundRule(path, isLate(row) ? nil : programs[row.id]?.arguments)
    }

    func fill(_ rows: inout [ProcessRow]) -> [ProcessIdentity: ProcessNote] {
        var found: [ProcessIdentity: ProcessNote] = [:]
        let isNone = notes.all.isEmpty
        for place in rows.indices {
            let note = isNone ? nil : note(of: rows[place]), comment = note.flatMap { $0.comment.isEmpty ? nil : $0.comment }
            if rows[place].comment != comment { rows[place].comment = comment }
            if let note { found[rows[place].id] = note }
        }
        return found
    }
}
