import Foundation

// #3167: a list as the text of a file, and the file. No view and no list is known here, so all of it runs beside the main thread.

/// The raw value is what is stored.
enum ProcessListKind: String, CaseIterable, Sendable {
    case text, csv

    var ending: String { self == .text ? "txt" : "csv" }
    var title: String { self == .text ? "Text with tabs (.txt)" : "Comma-separated values (.csv)" }

    /// Only the two endings that the panel gives itself are taken away: "20.31" at the end of a time is none.
    func named(_ name: String) -> String {
        let old = Self.allCases.first { name.lowercased().hasSuffix("." + $0.ending) }
        return (old.map { String(name.dropLast($0.ending.count + 1)) } ?? name) + "." + ending
    }
}

/// The columns and the rows, as they are shown.
struct ProcessListTable: Sendable {
    struct Row: Equatable, Sendable {
        let cells: [String]
        /// In a tree: how many rows it stands below.
        var depth = 0
    }
    let titles: [String]
    /// The column that is indented in a tree.
    var tree: Int?
    let rows: [Row]
}

enum ProcessListFile {
    static func bytes(_ table: ProcessListTable, _ kind: ProcessListKind) -> Data {
        // A spreadsheet takes a file without the mark for one of an old encoding.
        Data(((kind == .csv ? "\u{FEFF}" : "") + (kind == .csv ? csv(table) : text(table))).utf8)
    }

    static func text(_ table: ProcessListTable) -> String {
        var out = table.titles.map(ProcessText.shown).joined(separator: "\t") + "\n"
        for row in table.rows {
            for (place, cell) in row.cells.enumerated() {
                if place > 0 { out += "\t" }
                if place == table.tree, row.depth > 0 { out += String(repeating: "  ", count: row.depth) }
                out += ProcessText.shown(cell)          // a tab and a line break are control characters
            }
            out += "\n"
        }
        return out
    }

    /// RFC 4180.
    static func csv(_ table: ProcessListTable) -> String {
        var out = ""
        for cells in [table.titles] + table.rows.map(\.cells) {
            for (place, cell) in cells.enumerated() {
                if place > 0 { out += "," }
                out += field(cell, isFirst: place == 0)
            }
            out += "\r\n"
        }
        return out
    }

    /// `isFirst`: in its line, so the next cell can go on with a number, as in `guarded`.
    static func field(_ cell: String, isFirst: Bool = false) -> String {
        var text = lines(cell)
        if isFormula(text) || isFirst && isSign(text.unicodeScalars.first { !$0.properties.isWhitespace }) { text = "'" + text }
        text = guarded(text)
        guard text.utf8.contains(where: { $0 == 0x2C || $0 == 0x22 || $0 == 0x0A || $0 == 0x0D }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// As `ProcessText.shown`, but the tabs and line breaks stay: in quotes they are part of a cell.
    private static func lines(_ cell: String) -> String {
        func isKept(_ scalar: Unicode.Scalar) -> Bool { scalar == "\t" || scalar == "\n" || scalar == "\r" }
        guard cell.unicodeScalars.contains(where: isKept) else { return ProcessText.shown(cell) }
        var out = "", part = String.UnicodeScalarView()
        for scalar in cell.unicodeScalars {
            guard isKept(scalar) else { part.append(scalar); continue }
            out += ProcessText.shown(String(part))
            out.unicodeScalars.append(scalar)
            part = .init()
        }
        return out + ProcessText.shown(String(part))
    }

    /// Where the comma is the decimal sign, a spreadsheet parts a line at ";" (others at a tab), and quotes that do not begin the line
    /// do not count there: so what follows one inside a cell can begin a cell of its own. A quote there is doubled by `field`, which
    /// is an empty text to such a reader, and the rest still runs.
    private static func guarded(_ text: String) -> String {
        func parts(_ scalar: Unicode.Scalar) -> Bool { scalar == ";" || scalar == "\t" || scalar == "\n" || scalar == "\r" }
        let all = text.unicodeScalars
        guard all.contains(where: parts) else { return text }
        var out = String.UnicodeScalarView(), rest = all[...]
        while let place = rest.firstIndex(where: parts) {
            out.append(contentsOf: rest[...place])
            rest = rest[rest.index(after: place)...]
            let cell = rest.prefix { !parts($0) }.drop { $0 == "\"" || $0.properties.isWhitespace }
            // A number too: the next cell of the line would go on with it.
            if isSign(cell.first) { out.append("'") }
        }
        out.append(contentsOf: rest)
        return String(out)
    }

    /// A program chooses its own name, and a spreadsheet would run "=...". Looked at by scalars: a sign with an accent on it is
    /// another character, and still the sign to a spreadsheet.
    static func isFormula(_ text: String) -> Bool {
        let all = text.unicodeScalars
        if all.first == "\t" || all.first == "\r" { return true }
        let rest = all.drop { $0.properties.isWhitespace }
        guard let first = rest.first, isSign(first) else { return false }
        return first == "=" || first == "@" || !isNumber(rest.dropFirst())
    }

    private static func isSign(_ scalar: Unicode.Scalar?) -> Bool { scalar == "=" || scalar == "+" || scalar == "-" || scalar == "@" }

    /// Digits, with single points or commas between them, after the sign, and perhaps a unit ("-3 KB", "-1.5 MB/s", "-2%"):
    /// a few letters with no digit, bracket or mark name nothing that a spreadsheet could run.
    private static func isNumber(_ text: Substring.UnicodeScalarView) -> Bool {
        let digits = text.prefix { ("0"..."9").contains($0) || $0 == "." || $0 == "," }, unit = text.dropFirst(digits.count)
        guard unit.prefix(7).count < 7, unit.allSatisfy({ ("a"..."z").contains($0) || ("A"..."Z").contains($0) || $0 == " " || $0 == "%" || $0 == "/" }) else { return false }
        var isAfterDigit = false
        for scalar in digits {
            if ("0"..."9").contains(scalar) { isAfterDigit = true; continue }
            guard isAfterDigit, scalar == "." || scalar == "," else { return false }
            isAfterDigit = false
        }
        return isAfterDigit
    }

    // MARK: the name

    /// "Threads node 2026-12-28 20.31", without an ending.
    static func name(_ list: String, _ program: String?, _ time: Date, _ zone: TimeZone = .current) -> String {
        let clock = DateFormatter()
        (clock.locale, clock.timeZone, clock.dateFormat) = (Locale(identifier: "en_US_POSIX"), zone, "yyyy-MM-dd HH.mm")
        // A name has 255 bytes at most, and macOS adds the ending.
        var short = ""
        for sign in ProcessText.shown(program ?? "") where short.utf8.count + String(sign).utf8.count <= 120 { short.append(sign) }
        let all = [list.prefix(1).uppercased() + list.dropFirst(), short, clock.string(from: time)].filter { !$0.isEmpty }.joined(separator: " ")
        return String(all.map { $0 == "/" || $0 == ":" ? "-" : $0 })
    }

    // MARK: the file

    typealias Put = @Sendable (_ file: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int

    /// A new file beside it, for the person alone, then renamed over it: a full disk leaves the old one as it was. One that was
    /// there keeps its mode. The answer: why not, in macOS's words, or nil. As ProcessNoteStore.
    static func write(_ bytes: Data, to file: URL, put: Put = { Darwin.write($0, $1, $2) }) -> String? {
        func reason(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }
        let file = file.resolvingSymlinksInPath()
        var old = stat()
        let isThere = stat(file.path, &old) == 0
        if isThere, old.st_mode & S_IFMT != S_IFREG { return reason(old.st_mode & S_IFMT == S_IFDIR ? EISDIR : EINVAL) }
        let fresh = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).prosper").path
        let fd = open(fresh, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return reason() }
        var why: String?
        bytes.withUnsafeBytes { all in
            guard let start = all.baseAddress else { return }
            var done = 0
            while done < all.count {
                let n = put(fd, start + done, all.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { why = n < 0 ? reason() : reason(EIO); return }
                done += n
            }
        }
        // Not every kind of volume knows fsync.
        if why == nil, fsync(fd) != 0, errno != ENOTSUP, errno != EINVAL { why = reason() }
        if why == nil, isThere, fchmod(fd, old.st_mode & 0o777) != 0 { why = reason() }
        if close(fd) != 0, why == nil { why = reason() }
        if why == nil, rename(fresh, file.path) != 0 { why = reason() }
        if why != nil { unlink(fresh) }
        return why
    }
}
