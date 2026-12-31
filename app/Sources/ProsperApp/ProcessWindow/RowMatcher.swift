import Foundation
import ProsperCore
import StatsCore

/// #3023: what the Process Inspector's search field holds. It lives in the window's model only: never saved, never logged.
struct RowSearch: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case matchCase = "Match Case", regex = "Regular Expression", fuzzy = "Fuzzy Match", exclude = "Exclude Matches"
    }

    var text = ""
    private(set) var modes: Set<Mode> = []
    /// #3124: the rules of the View menu. They hold with and without a text, and `isOn` does not know them.
    var hides: Set<ProcessHideRule> = []

    /// Regular Expression and Fuzzy Match are two ways to read the text: one turns the other off.
    mutating func toggle(_ mode: Mode) {
        guard modes.remove(mode) == nil else { return }
        modes.insert(mode)
        if mode == .regex { modes.remove(.fuzzy) }
        if mode == .fuzzy { modes.remove(.regex) }
    }

    /// Only blanks are no search.
    var isOn: Bool { !text.allSatisfy(\.isWhitespace) }
    /// #3231: "signer:ad hoc": the words after it. nil: it does not ask for the signer.
    var signerWords: [String]? { Self.signerWords(RowMatcher.Form.folded.of(text.trimmingCharacters(in: .whitespacesAndNewlines))) }
    static let signerMark = "signer:"
    static func signerWords(_ typed: String) -> [String]? {
        guard typed.lowercased().hasPrefix(signerMark) else { return nil }
        return typed.dropFirst(signerMark.count).split(whereSeparator: \.isWhitespace).map(String.init)
    }
    /// #3231: nobody else has the signers of all programs read.
    var needsSigners: Bool { hides.contains(.signed) || signerWords?.isEmpty == false }
    /// Something can be hidden, so somebody has to look.
    var isNeeded: Bool { isOn || !hides.isEmpty }
}

/// Why a search hides nothing although a text is typed.
enum RowSearchProblem: String, Equatable, Sendable {
    case broken = "This pattern is not valid. Nothing is hidden."
    case slow = "This pattern takes too long. Nothing is hidden."
    case noNumber = "Type a number after pid:. Nothing is hidden."
    case noSigner = "Type a word after signer:, such as apple, developer, a name, a team or ad hoc. Nothing is hidden."

    /// #3094: beside the field; the whole text is its tooltip.
    var short: String {
        switch self {
        case .broken: "Not a valid pattern"
        case .slow: "Pattern too slow"
        case .noNumber: "pid: needs a number"
        case .noSigner: "signer: needs a word"
        }
    }
}

/// #3023: one search, compiled once: does a process fit? Pure.
struct RowMatcher: Sendable {
    /// How a text is made comparable; accents, width and case count only with Match Case.
    enum Form: Equatable, Sendable {
        case folded, exact
        /// Without accents but with its case: a pattern's own case has a meaning (\d and \D), so its option ignores case.
        case unaccented

        func of(_ text: String) -> String {
            let options: String.CompareOptions? = switch self {
            case .folded: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            case .unaccented: [.diacriticInsensitive, .widthInsensitive]
            case .exact: nil
            }
            // Composed: a file's name can hold an accent as a character of its own.
            return (options.map { text.folding(options: $0, locale: nil) } ?? text).precomposedStringWithCanonicalMapping
        }
    }

    /// A process's texts in one form.
    struct Texts: Sendable {
        let name: String, path: String?, user: String
        /// #3094: the name as the table shows it, where that is another text (line breaks are spaces there).
        let shown: String?
        /// #3095: on one line, as in its column.
        let comment: String?
        /// #3198: as in its column; nil while that is not shown.
        let session: String?
        /// #3231: as in the column "Signed by"; nil while no search asks for it, or macOS does not say.
        let signer: String?
        /// #3233: as in its column; nil while that is not shown.
        let arguments: String?
        init(_ row: ProcessRow, _ form: Form, signer: String? = nil) {
            arguments = (row.commandLine?.text).map(form.of)
            self.signer = signer.map((form == .exact ? Form.exact : .folded).of)
            name = form.of(row.name)
            shown = row.listedName == row.name ? nil : form.of(row.listedName)
            path = row.path.map(form.of)
            comment = row.comment.map { form.of(ProcessText.shown($0)) }
            session = row.session.map { form.of($0.text) }
            user = form.of(row.user ?? String(row.userID))      // as the table shows it
        }
    }

    private enum Rule: Sendable {
        case all                            // no search, or a problem: everything fits
        case pid(Int32?)                    // nil: a number no process can have
        case text(String)
        case signer([String])               // #3231: all of these words
        case fuzzy(String)
        case regex(NSRegularExpression)
    }

    let search: RowSearch
    /// #3231: the texts need the signer.
    var asksSigner: Bool { if case .signer = rule { true } else { false } }
    let form: Form
    let problem: RowSearchProblem?
    private let rule: Rule
    private let number: Int32?              // a plain number also fits a pid
    private let excludes: Bool

    /// `ofPrograms` false: #3375: the texts are names of files, so a number is a text like any other and pid: is none.
    init(_ search: RowSearch, ofPrograms: Bool = true) {
        self.search = search
        let exact = search.modes.contains(.matchCase), isRegex = search.modes.contains(.regex)
        let form: Form = exact ? .exact : isRegex ? .unaccented : .folded
        let typed = search.text.trimmingCharacters(in: .whitespacesAndNewlines), needle = form.of(typed)
        let plain = Form.folded.of(typed)
        var problem: RowSearchProblem?
        let rule: Rule
        if plain.isEmpty || needle.isEmpty {
            rule = .all
        } else if ofPrograms, plain.hasPrefix("pid:") {
            let digits = plain.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if digits.isEmpty || !digits.allSatisfy(\.isNumberDigit) {
                (rule, problem) = (.all, .noNumber)
            } else {
                rule = .pid(Int32(digits))
            }
        } else if ofPrograms, let words = RowSearch.signerWords(exact ? needle : plain) {
            if words.isEmpty { (rule, problem) = (.all, .noSigner) } else { rule = .signer(words) }
        } else if isRegex {
            if let regex = try? NSRegularExpression(pattern: form.of(search.text), options: exact ? [] : .caseInsensitive) {
                rule = .regex(regex)
            } else {
                (rule, problem) = (.all, .broken)
            }
        } else if search.modes.contains(.fuzzy) {
            rule = .fuzzy(needle.filter { !$0.isWhitespace })
        } else {
            rule = .text(needle)
        }
        self.form = form
        self.rule = rule
        self.problem = problem
        number = ofPrograms && plain.allSatisfy(\.isNumberDigit) ? Int32(plain) : nil
        excludes = search.modes.contains(.exclude)
    }

    /// false: every process is shown, there is nothing to look for.
    var hides: Bool { if case .all = rule { false } else { true } }

    /// nil: a regular expression was still not done when `isLate` said true.
    func fits(_ pid: Int32, _ texts: Texts, isLate: () -> Bool = { false }) -> Bool? {
        let found: Bool?
        switch rule {
        case .all: return true
        case .pid(let wanted): found = pid == wanted
        case .signer(let words): found = texts.signer.map { signer in words.allSatisfy { signer.range(of: $0, options: .literal) != nil } } ?? false
        case _ where pid == number: found = true
        case .text(let needle):
            found = [texts.name, texts.shown, texts.path, texts.user, texts.comment, texts.session, texts.arguments].contains { $0?.range(of: needle, options: .literal) != nil }
        case .fuzzy(let needle):
            let words = [texts.comment, texts.arguments].flatMap { $0?.split(separator: " ").map(String.init) ?? [] }
            // Each folder of a path by itself: over a whole path nearly every short text would fit.
            found = ([texts.name, texts.shown ?? texts.name, texts.user] + (texts.path?.split(separator: "/").map(String.init) ?? [])
                + words + [texts.session].compactMap { $0 })
                .contains { SearchScore.isSubsequence(needle, of: $0) }
        case .regex(let regex):
            found = Self.first(regex, in: [texts.name, texts.shown, texts.path, texts.user, texts.comment, texts.session, texts.arguments], isLate)
        }
        return found.map { $0 != excludes }
    }

    /// #3375: one text that belongs to no program's row; it is brought into this search's form here.
    func fits(_ text: String, isLate: () -> Bool = { false }) -> Bool? {
        let text = form.of(text), found: Bool?
        switch rule {
        case .all: return true
        case .pid, .signer: found = false
        case .text(let needle): found = text.range(of: needle, options: .literal) != nil
        case .fuzzy(let needle): found = text.split(separator: "/").contains { SearchScore.isSubsequence(needle, of: String($0)) }
        case .regex(let regex): found = Self.first(regex, in: [text], isLate)
        }
        return found.map { isHit in isHit != excludes }
    }

    /// The system calls the block now and then while it is still looking, so that a pattern such as (a+)+$ can be ended.
    private static func first(_ regex: NSRegularExpression, in texts: [String?], _ isLate: () -> Bool) -> Bool? {
        for case let text? in texts {
            var found = false, late = false
            regex.enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) { match, flags, stop in
                if match != nil { found = true } else if flags.contains(.internalError) || isLate() { late = true }
                if found || late { stop.pointee = true }
            }
            if found { return true }
            if late || isLate() { return nil }
        }
        return false
    }
}

private extension Character {
    var isNumberDigit: Bool { ("0"..."9").contains(self) }
}

/// The processes that fit.
struct RowsFound: Equatable, Sendable {
    /// nil: the search hides nothing.
    var fitting: Set<ProcessIdentity>?
    /// #3124: what the rules hide, whether it fits the search or not.
    var hidden: Set<ProcessIdentity> = []
    /// #3231: of so many programs it is not known yet who signed them, and the search or a rule asks for it.
    var waiting = 0
    /// #3402: of so many it is not known yet what their team is called, and the search asks for it.
    var unnamed = 0
    var problem: RowSearchProblem?
}

/// #3023: a search over reading after reading. A pattern is compiled once per search, a process's texts are folded
/// once, and its answer is kept until its texts or the search change.
struct RowFinder: Sendable {
    /// Processor time for one pass of a regular expression, not time on the clock: a busy Mac does not make it late.
    static let limit: UInt64 = 250_000_000

    private struct Known: Sendable {
        let row: (name: String, path: String?, user: String?, comment: String?, session: String?, signer: String?)
        let arguments: String?      // #3233
        let texts: RowMatcher.Texts
        var fits: Bool?
    }

    private(set) var matcher = RowMatcher(RowSearch())
    private var known: [ProcessIdentity: Known] = [:]
    private var isTooSlow = false
    /// For the tests: how many processes' texts were folded, how many answers were worked out.
    private(set) var folded = 0, asked = 0

    mutating func find(_ search: RowSearch, in rows: [ProcessRow], limit: UInt64 = RowFinder.limit) -> RowsFound {
        var found = fitting(search, in: rows, limit)
        found.hidden = search.hides.hidden(in: rows)
        if search.needsSigners { found.waiting = rows.lazy.filter(\.isSignerAwaited).count }
        if search.asksNames { found.unnamed = rows.lazy.filter { $0.maker == .awaited }.count }
        return found
    }

    private mutating func fitting(_ search: RowSearch, in rows: [ProcessRow], _ limit: UInt64) -> RowsFound {
        if search != matcher.search {
            let next = RowMatcher(search)
            if next.form != matcher.form { known = [:] }
            for id in known.keys { known[id]?.fits = nil }
            matcher = next
            isTooSlow = false
        }
        guard matcher.hides else {
            known = [:]
            return RowsFound(problem: matcher.problem)
        }
        // Not tried again at each refresh.
        guard !isTooSlow else { return RowsFound(problem: .slow) }

        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var now: [ProcessIdentity: Known] = [:], fitting = Set<ProcessIdentity>()
        now.reserveCapacity(rows.count)
        for row in rows {
            var item: Known
            let signer = matcher.asksSigner ? ProcessFormat.signerSearched(row) : nil
            // A program that starts another one in its place keeps its identity and gets a new name.
            let name = row.isNotResponding ? row.name + ProcessRow.hungMark : row.name       // #3369
            if let old = known[row.id], old.row == (name, row.path, row.user, row.comment, row.session?.text, signer), old.arguments == row.commandLine?.text {
                item = old
            } else {
                folded += 1
                item = Known(row: (name, row.path, row.user, row.comment, row.session?.text, signer), arguments: row.commandLine?.text, texts: .init(row, matcher.form, signer: signer))
            }
            if item.fits == nil {
                asked += 1
                item.fits = matcher.fits(row.id.pid, item.texts) { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start > limit }
                if item.fits == nil {
                    isTooSlow = true
                    known = [:]
                    return RowsFound(problem: .slow)
                }
            }
            if item.fits == true { fitting.insert(row.id) }
            now[row.id] = item
        }
        known = now
        return RowsFound(fitting: fitting)
    }
}
