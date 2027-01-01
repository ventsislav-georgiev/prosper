import Foundation

// #3514: the words of Prosper and its memory tool about the texts in the memory of a program. Where they lie stays in the tool; only the
// page that is asked for goes over, with the bytes that are there at that moment.

/// Which texts are looked for, and where.
package struct MemoryTextsWish: Equatable, Sendable {
    /// Of a text, in characters.
    package static let leasts = 3...64, usualLeast = 5
    /// Of what is typed in the filter: characters as the computer counts them, each of four bytes at most.
    package static let longestTyped = 64

    /// Each start has another one, from 1 on. All that is said about it carries it, so an older answer is never one to a newer start.
    package let number: UInt32
    /// #3564: what is kept, and whose memory is looked through, of the pages `filter` takes. At least one of each.
    package let forms: TextForms, memory: MemoryKinds
    package let filter: RegionFilter
    package let least: Int
    /// Empty: all texts.
    package let typed: String
    /// Nothing has a usual value here: whoever asks says all of it.
    package init(number: UInt32, forms: TextForms, memory: MemoryKinds, filter: RegionFilter, least: Int, typed: String) {
        (self.number, self.forms, self.memory, self.filter, self.least, self.typed) = (number, forms, memory, filter, least, typed)
    }

    /// The writable memory of the program's own, or also what it can only read.
    package static func pages(readOnlyToo: Bool) -> RegionFilter {
        var filter = RegionFilter.usual
        if readOnlyToo { filter.writable = .either }
        return filter
    }

    /// Both ends ask it.
    package var makesSense: Bool {
        number > 0 && Self.leasts.contains(least) && typed.unicodeScalars.count <= Self.longestTyped
            && !forms.isEmpty && forms.isSubset(of: .all) && !memory.isEmpty && memory.isSubset(of: .all)
    }
}

package struct MemoryTextsProgress: Equatable, Sendable {
    package let number: UInt32
    /// Bytes looked at, of all.
    package let done: UInt64, all: UInt64
    package let texts: UInt64
    package init(number: UInt32, done: UInt64, all: UInt64, texts: UInt64) { (self.number, self.done, self.all, self.texts) = (number, done, all, texts) }

    package var fits: Bool { number > 0 && done <= all && texts <= UInt64(MemoryTextsLimits.mostTexts) }
}

/// What the tool keeps at most. At either limit it stops and keeps what it has.
package struct MemoryTextsLimits: Sendable {
    package static let mostTexts = 1_000_000, mostBytes = 64 << 20
    /// In bytes, of one text: what is longer is kept with this length. The highest bit of a place is its form.
    package static let longestText: UInt64 = 0x7FFF_FFFE
    package var texts = mostTexts, bytes = mostBytes, longest = longestText
    package init(texts: Int = mostTexts, bytes: Int = mostBytes, longest: UInt64 = longestText) { (self.texts, self.bytes, self.longest) = (texts, bytes, longest) }
}

/// The places are there, in the tool, also when there are none.
package struct MemoryTextsFound: Equatable, Sendable {
    package enum End: UInt8, Sendable, CaseIterable {
        case done = 1, cancelled
        /// MemoryTextsLimits
        case texts, bytes
    }
    package let number: UInt32
    package let count: UInt64
    package let end: End
    /// Bytes that could not be read: texts can be missing.
    package let notRead: UInt64
    package init(number: UInt32, count: UInt64, end: End, notRead: UInt64 = 0) { (self.number, self.count, self.end, self.notRead) = (number, count, end, notRead) }

    package var fits: Bool { number > 0 && count <= UInt64(MemoryTextsLimits.mostTexts) && (count > 0 || end == .done || end == .cancelled) }

    /// For a person; nil: there is nothing to say. Every reason has its own sentence.
    package func words(locale: Locale = .current) -> String? {
        let gaps = notRead == 0 ? nil : "\(ScanWords.bytes(notRead, .memory, locale)) could not be read, so texts can be missing."
        let why: String? = switch end {
        case .done: nil
        case .cancelled: "Stopped. These are the texts found until then."
        case .texts: "Stopped at the limit: these are the first \(Int(clamping: count).formatted(.number.locale(locale))) texts. Type something in the filter to see others."
        case .bytes: "Stopped at the limit: the places of these texts take \(ScanWords.bytes(UInt64(MemoryTextsLimits.mostBytes), .memory, locale)). Type something in the filter to see others."
        }
        let all = [why, gaps].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
}

/// Why there is no list. The end of the program is the end of the tool and says so itself.
package enum MemoryTextsStop: UInt8, Sendable, CaseIterable {
    case nothingToRead = 1, unreadable

    /// For a person.
    package var words: String {
        switch self {
        case .nothingToRead: "This program has no memory of this kind."
        case .unreadable: "The memory of this program could not be read."
        }
    }
}

/// One text, as its bytes are at the moment its page is asked for.
package struct MemoryText: Equatable, Sendable {
    /// Of one text. What is longer is shown up to the last whole character before that.
    package static let mostShown = 1024

    package enum Now: Equatable, Sendable {
        /// `mostShown` at most: the text or its beginning.
        case text([UInt8])
        /// There are bytes, and they are no text any more.
        case noText
        case unreadable
    }
    package let address: UInt64
    /// In bytes, of the whole text when it was found.
    package let length: UInt32
    package let form: TextForm
    package let now: Now
    package init(address: UInt64, length: UInt32, form: TextForm, now: Now) { (self.address, self.length, self.form, self.now) = (address, length, form, now) }

    package var fits: Bool {
        let width: UInt32 = form == .utf16 ? 2 : 1
        guard length > 0, length % width == 0, !address.addingReportingOverflow(UInt64(length)).overflow else { return false }
        guard case .text(let bytes) = now else { return true }
        return !bytes.isEmpty && bytes.count <= min(Self.mostShown, Int(length)) && bytes.count % Int(width) == 0
    }
    /// As it lies there, the other program's: clean it before it is shown. nil: there is none now.
    package var text: String? { if case .text(let bytes) = now { form.text(bytes) } else { nil } }
}

package struct MemoryTextsPage: Equatable, Sendable {
    package static let most = 1000
    /// Of the start these are of.
    package let number: UInt32
    /// Of all texts, not only of those in here.
    package let count: Int
    /// May be fewer than asked for: go on behind them. None is the end.
    package let rows: [MemoryText]
    package init(number: UInt32, count: Int, rows: [MemoryText]) { (self.number, self.count, self.rows) = (number, count, rows) }

    /// Whether it can be the answer to this question.
    package func fits(number asked: UInt32, from: Int, count most: Int) -> Bool {
        number == asked && rows.count <= most && (rows.isEmpty || from <= count && rows.count <= count - from)
    }
}

extension MemoryTextsWish: SizesOnly { package var sizes: String { "number \(number), from \(least) characters on, filter of \(typed.count)" } }
extension MemoryText: SizesOnly {
    package var sizes: String {
        switch now {
        case .text(let bytes): "\(length) bytes, \(bytes.count) shown, \(form.rawValue)"
        case .noText: "\(length) bytes, no text, \(form.rawValue)"
        case .unreadable: "\(length) bytes, gone, \(form.rawValue)"
        }
    }
}
extension MemoryText.Now: SizesOnly {
    package var sizes: String {
        switch self {
        case .text(let bytes): "\(bytes.count) bytes"
        case .noText: "no text"
        case .unreadable: "gone"
        }
    }
}
extension MemoryTextsPage: SizesOnly { package var sizes: String { "number \(number), \(rows.count) of \(count) texts" } }
