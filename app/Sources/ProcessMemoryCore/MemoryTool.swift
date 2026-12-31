import Foundation

// #3396: the memory tool as the session of Process Lab knows it. The session is in ProsperApp, which does not link the tool's
// own modules, so both sides meet in these words; ProcessMemoryToolAppSide turns them into calls of the wire.

/// One start of the tool for one program. Everything it says and answers comes from a thread of its own, in its order.
package protocol MemoryTool: AnyObject, Sendable {
    /// Once. The person is asked, then macOS may ask; `.opened` or `.over` follows.
    func start()
    /// `.over` follows.
    func stop()
    /// Ends the opening, or the running search.
    func cancel()
    func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void)
}

package enum MemoryAsk: Equatable, Sendable {
    /// `rows`: `MemorySearch.most` at most. The answer may have fewer: go on behind them. None is the end.
    case first(MemorySearch), next(MemorySearch), undo, rows(from: Int, count: Int), values([MemorySpot])
}

package struct MemorySpot: Equatable, Sendable {
    package let address: UInt64, count: Int
    package init(address: UInt64, count: Int) { (self.address, self.count) = (address, count) }
}

/// A search with its texts as typed: the tool reads them itself. They may be a password: they go to the tool and nowhere else.
package struct MemorySearch: Equatable, Sendable {
    /// Rows, or values, of one question; and bytes of all values of one.
    package static let most = 1000, mostBytes = 1 << 20
    /// For `first` and `second`, whatever the person's own decimal mark is.
    package static let locale = "en_US_POSIX"

    package let rule: ScanRule, step: Int, range: ScanRange
    package let first: String, second: String, ignoresCase: Bool

    /// `fields`: those `rule` was read from.
    package init(_ rule: ScanRule, step: Int, range: ScanRange, fields: ScanFields, locale: Locale) {
        (self.rule, self.step, self.range) = (rule, step, range)
        let marks = locale.decimalSeparator ?? "."
        func text(_ number: TypedValue?, _ typed: String, _ place: Int) -> String {
            guard rule.kind.typedValues > place else { return "" }
            if case .whole(let whole)? = number?.number { return "\(whole)" }   // typed in hex or as a sum
            return rule.subject.isNumber ? String(typed.map { marks.contains($0) ? "." : $0 }) : typed
        }
        (first, second) = (text(rule.first, fields.value, 0), text(rule.second, fields.secondValue, 1))
        ignoresCase = rule.subject == .text && rule.kind.typedValues > 0 && fields.ignoresCase
    }
}

package enum MemoryAnswer: Equatable, Sendable {
    /// The end comes as `MemoryNews`.
    case started
    case undone(found: Int)
    case rows([MemoryRow])
    /// In the order asked for; nil: cannot be read.
    case values([[UInt8]?])
}

/// A hit.
package struct MemoryRow: Equatable, Sendable {
    package let address: UInt64
    /// At the search.
    package let old: [UInt8]
    /// nil: cannot be read.
    package var now: [UInt8]?
    package let form: TextForm?
    package init(address: UInt64, old: [UInt8], now: [UInt8]?, form: TextForm? = nil) {
        (self.address, self.old, self.now, self.form) = (address, old, now, form)
    }

    /// Bytes of it as text. Those of a text are the other program's: clean them before they are shown.
    package func text(_ bytes: [UInt8], _ subject: ScanSubject, hex: Bool, locale: Locale) -> String? {
        switch subject {
        case .number(let type): KeptValue.text(bytes, kind: type, hex: hex, locale: locale)
        case .text: ScanWords.text(ScanPlace(address: address, bytes: bytes, form: form))
        case .bytes: bytes.compactMap { KeptValue.text([$0], kind: .uint8, hex: true, locale: locale)?.dropFirst(2) }.joined(separator: " ")
        }
    }
}

/// Why something was not done. Nothing has changed.
package enum MemoryNo: Error, Equatable, Sendable {
    case scan(ScanRefusal)
    /// The hits are of another kind than the rule.
    case otherKind
    case nothingToUndo, unreadable, file, tooLong, busy, notOpen
    /// The tool cannot be told a part of memory yet (#3397).
    case onlyAllMemory
    /// `MemoryNews.over` says why.
    case over

    /// For a person, where ScanWords has none. Never what was searched for or found.
    package var words: String? {
        switch self {
        case .scan, .over: nil
        case .otherKind: "The results are of another kind than this search."
        case .nothingToUndo: "There is no step to go back to."
        case .unreadable: "The memory of this program could not be read."
        case .file: "The results could not be read from the disk."
        case .tooLong: "This is too long to search for."
        case .busy: "Prosper is still waiting for earlier answers. Try again in a moment."
        case .notOpen: "The program is not open yet."
        case .onlyAllMemory: "Nothing was searched: Prosper can only search all memory for now. Empty both addresses and try again."
        }
    }
}

package enum MemoryNews: Equatable, Sendable {
    case opened
    /// Of the one search that runs.
    case progress(done: UInt64, all: UInt64), done(found: Int)
    /// `words`: said instead of those of ScanWords.
    case stopped(ScanStop, words: String? = nil)
    /// Once, and the last one.
    case over(MemoryOver)
}

package struct MemoryOver: Equatable, Sendable {
    package enum Kind: Sendable, CaseIterable {
        /// The program ended.
        case ended
        /// The tool went without a word.
        case lost
        case refused, cancelled, stopped
        /// What it says cannot be trusted, nor what it said.
        case broken
    }
    package let kind: Kind, words: String
    package init(_ kind: Kind, _ words: String) { (self.kind, self.words) = (kind, words) }
}

extension ScanProgress {
    package static func at(_ done: UInt64, of all: UInt64) -> ScanProgress { ScanProgress(done: done, all: all) }
}

extension ScanStop {
    /// The tool does not say which step failed.
    package static let someFile = ScanStop.file(OldValueFault(step: .write, code: 0))
}
