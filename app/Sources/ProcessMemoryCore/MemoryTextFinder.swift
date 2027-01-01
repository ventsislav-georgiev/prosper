import Foundation

/// #3514: finds the texts in bytes that come one piece after the other, and keeps their places. This is the whole rule of what a text is:
///
/// - A run of whole valid characters without a gap, in UTF-8, or in UTF-16 with the low byte first at an even address.
/// - Its characters are letters, digits, marks (punctuation, symbols, accents, joiners), spaces, tab and line ends. Any other one ends
///   it: a zero, a control character, one that Unicode has not given out, U+FFFD and U+FEFF. It never begins with an accent alone.
/// - It has `least` characters or more, and a letter or digit among them, and is not one character again and again.
/// - Nearly any two bytes are a letter in UTF-16. So a run of UTF-16 counts only when something else speaks for it: a zero or the end of
///   the memory behind it, neighbours with the same high byte for half of its characters, or 32 characters. And it does not count when
///   three quarters of its bytes are letters or marks of ASCII: those are texts of one byte each, also when they are too short. Nor
///   when half of its low bytes are zero: that is UTF-16 with the high byte first, or at an odd address.
/// - No byte is in two texts. Where a run of UTF-16 meets texts of UTF-8, it counts when they cover less than half of it, and then they do
///   not; else they count and it does not. Behind a run of UTF-16 that counts, a text of UTF-8 begins anew. A text of UTF-8 that has a
///   zero behind it and covers a run of UTF-16 from its beginning counts at once, and that run begins anew behind it.
/// - #3564: a form that is not wanted changes nothing of this. What is a text and in which form is decided as if both were, then one of the
///   other form is not kept and not counted. So bytes never become a text because a form is off, and both together are the two single looks.
/// - The filter looks at a whole text, also behind what is shown of it, without regard to case, as the filter of a library's texts does.
package struct MemoryTextFinder: PointerMapPrivate {
    package struct Place: Equatable, Sendable, PointerMapPrivate {
        package let address: UInt64
        /// The length, and in the highest bit the form.
        private let packed: UInt32
        /// What is longer than `longest` is cut: never reckon with this length where a text ends.
        init(_ address: UInt64, _ length: UInt64, _ form: TextForm, longest: UInt64 = MemoryTextsLimits.longestText) {
            self.address = address
            let cut = min(length, longest, MemoryTextsLimits.longestText)
            // Whole units of UTF-16.
            packed = form == .utf16 ? UInt32(cut & ~1) | 1 << 31 : UInt32(cut)
        }
        package var length: UInt32 { packed & 0x7FFF_FFFF }
        package var form: TextForm { packed >> 31 == 1 ? .utf16 : .utf8 }
    }

    private let limits: MemoryTextsLimits, forms: TextForms
    private var utf8: Run, utf16: Run
    /// The address after the last byte, while the next one may follow.
    private var next: UInt64?
    // A character of UTF-8 that has begun: where, its bits so far, how many bytes are missing, and what the next one may be.
    private var leadAt: UInt64 = 0, bits: UInt32 = 0, missing = 0, lowest: UInt8 = 0x80, highest: UInt8 = 0xBF
    // The first byte of a unit of UTF-16, and the first unit of a pair.
    private var low: UInt8?, high: UInt32 = 0, highAt: UInt64 = 0
    /// Texts of UTF-8 inside the run of UTF-16 that is open: its end says which counts.
    private var waiting: [Text] = []
    /// From its first byte to the one after its last, however long: only `keep` cuts it.
    private typealias Text = (range: Range<UInt64>, form: TextForm, isWanted: Bool)
    private static let mostWaiting = 4096
    /// It held more of them than are kept waiting, so they count.
    private var isBeaten = false
    /// Behind the last text of UTF-8 that counts: no run of UTF-16 begins before that.
    private var freeFrom: UInt64 = 0

    package private(set) var places: [Place] = []
    /// There is one more text, and no room for it.
    package private(set) var full: MemoryTextsFound.End?

    /// Bytes between two looks at whether it is still wanted.
    package static let stretch = 1 << 15

    package init(least: Int, typed: String, forms: TextForms, limits: MemoryTextsLimits = .init()) {
        let filter = typed.isEmpty ? nil : Filter(typed)
        (utf8, utf16) = (Run(.utf8, least, filter), Run(.utf16, least, filter))
        (self.limits, self.forms) = (limits, forms)
    }

    /// More bytes. They go on where the last ones ended, or what was open ends. false: not wanted any more, or full.
    package mutating func take(_ bytes: UnsafeRawBufferPointer, at address: UInt64, isWanted: () -> Bool) -> Bool {
        if next != address { end() }
        guard let base = bytes.baseAddress else { return full == nil }
        let kinds = MemoryTextKind.table, count = bytes.count
        var at = 0
        while at < count {
            guard full == nil, isWanted() else { return false }
            let stop = min(count, at + Self.stretch)
            while at < stop {
                let byte = base.load(fromByteOffset: at, as: UInt8.self), place = address &+ UInt64(at), isEven = place & 1 == 0
                if byte == 0, isEven, utf8.count == 0, utf16.count == 0, missing == 0, high == 0 {
                    // Most memory is empty.
                    var zeros = at
                    while zeros + 8 <= stop, base.loadUnaligned(fromByteOffset: zeros, as: UInt64.self) == 0 { zeros += 8 }
                    if zeros > at {
                        (at, low) = (zeros, nil)
                        continue
                    }
                }
                takeByte(byte, place, kinds)
                if isEven { low = byte } else if let first = low {
                    low = nil
                    takeUnit(UInt32(first) | UInt32(byte) << 8, place &- 1, kinds)
                }
                at += 1
            }
        }
        next = address &+ UInt64(count)
        return full == nil
    }

    /// The memory ends here, or cannot be read from here on.
    package mutating func end() {
        (missing, low, high, next) = (0, nil, 0, nil)
        closeByteText()
        closeUnitText(hasEnd: true)
    }

    // MARK: the two readings

    private mutating func takeByte(_ byte: UInt8, _ at: UInt64, _ kinds: UnsafePointer<UInt8>) {
        if missing > 0 {
            if byte >= lowest, byte <= highest {
                bits = bits << 6 | UInt32(byte & 0x3F)
                (missing, lowest, highest) = (missing - 1, 0x80, 0xBF)
                if missing == 0 { takeByteCharacter(bits, leadAt, at &+ 1, kinds) }
                return
            }
            missing = 0
            closeByteText()
        }
        if byte < 0x80 { return takeByteCharacter(UInt32(byte), at, at &+ 1, kinds) }
        // No overlong forms, no halves of a pair, nothing behind U+10FFFF.
        switch byte {
        case 0xC2...0xDF: (bits, missing) = (UInt32(byte & 0x1F), 1)
        case 0xE0...0xEF: (bits, missing, lowest, highest) = (UInt32(byte & 0x0F), 2, byte == 0xE0 ? 0xA0 : 0x80, byte == 0xED ? 0x9F : 0xBF)
        case 0xF0...0xF4: (bits, missing, lowest, highest) = (UInt32(byte & 0x07), 3, byte == 0xF0 ? 0x90 : 0x80, byte == 0xF4 ? 0x8F : 0xBF)
        default: return closeByteText()
        }
        leadAt = at
    }

    private mutating func takeByteCharacter(_ scalar: UInt32, _ at: UInt64, _ end: UInt64, _ kinds: UnsafePointer<UInt8>) {
        let kind = scalar < 0x10000 ? kinds[Int(scalar)] : MemoryTextKind.of(scalar)
        if kind == MemoryTextKind.none { closeByteText(hasZero: scalar == 0) } else { utf8.take(scalar, kind, at, end) }
    }

    private mutating func takeUnit(_ unit: UInt32, _ at: UInt64, _ kinds: UnsafePointer<UInt8>) {
        if high != 0 {
            let first = high
            high = 0
            if unit & 0xFC00 == 0xDC00 {
                let scalar = 0x10000 + ((first & 0x3FF) << 10 | unit & 0x3FF), kind = MemoryTextKind.of(scalar)
                if kind == MemoryTextKind.none { closeUnitText(hasEnd: false) } else if utf16.count > 0 || highAt >= freeFrom { utf16.take(scalar, kind, highAt, at &+ 2) }
                return
            }
            closeUnitText(hasEnd: false)
        }
        if unit & 0xFC00 == 0xD800 { return (high, highAt) = (unit, at) }
        let kind = kinds[Int(unit)]   // half a pair has none
        if kind == MemoryTextKind.none { closeUnitText(hasEnd: unit == 0) } else if utf16.count > 0 || at >= freeFrom { utf16.take(unit, kind, at, at &+ 2) }
    }

    // MARK: which one counts

    private mutating func closeByteText(hasZero: Bool = false) {
        guard utf8.count > 0 else { return }
        if utf8.isText {
            let text = utf8.text
            if utf16.count > 0, !isBeaten, utf8.end > utf16.start, !hasZero || utf8.start > utf16.start + 1 { waiting.append(text) } else {
                if !isBeaten, utf8.end > utf16.start { utf16.empty() }   // it covers all of that run, or there is none
                keep(text)
                freeFrom = utf8.end
            }
            if waiting.count > Self.mostWaiting {
                isBeaten = true
                keepWaiting()
            }
        }
        utf8.empty()
    }

    private mutating func closeUnitText(hasEnd: Bool) {
        guard utf16.count > 0 else { return }
        let length = utf16.end - utf16.start
        if !isBeaten, utf16.isText, hasEnd || utf16.alike * 2 >= utf16.count || utf16.count >= 32, utf16.ascii * 4 < length * 3, utf16.hollow * 2 < utf16.count {
            var covered: UInt64 = 0
            for text in waiting { covered += min(text.range.upperBound, utf16.end) - max(text.range.lowerBound, utf16.start) }
            if utf8.isText, utf8.start < utf16.end, utf8.end > utf16.start { covered += min(utf8.end, utf16.end) - max(utf8.start, utf16.start) }
            if covered * 2 < length {
                waiting.removeAll(keepingCapacity: true)
                if utf8.count > 0, utf8.start < utf16.end { utf8.empty() }
                if missing > 0, leadAt < utf16.end { missing = 0 }
                keep(utf16.text)
            }
        }
        keepWaiting()
        isBeaten = false
        utf16.empty()
    }

    private mutating func keepWaiting() {
        for text in waiting { keep(text) }
        if let last = waiting.last { freeFrom = last.range.upperBound }
        waiting.removeAll(keepingCapacity: true)
    }

    private mutating func keep(_ text: Text) {
        guard text.isWanted, forms.has(text.form), full == nil else { return }
        if places.count >= limits.texts { full = .texts }
        else if (places.count + 1) * MemoryLayout<Place>.stride > limits.bytes { full = .bytes }
        else { places.append(Place(text.range.lowerBound, text.range.upperBound - text.range.lowerBound, text.form, longest: limits.longest)) }
    }

    // MARK: a run

    /// The characters of one reading since the last one that was none.
    private struct Run: PointerMapPrivate {
        let form: TextForm, least: Int, filter: Filter?
        var start: UInt64 = 0, end: UInt64 = 0, count = 0
        private var first: UInt32 = 0, last: UInt32 = 0, hasLetter = false, isOneCharacter = true
        /// Of UTF-16: characters with the high byte of the one before, and bytes that are ASCII that can be seen.
        private(set) var alike = 0, ascii: UInt64 = 0
        /// And those whose low byte is zero.
        private(set) var hollow = 0
        /// What the filter has not looked at yet, in UTF-8, and the end of what it has.
        private var kept: [UInt8] = [], isFound = false

        init(_ form: TextForm, _ least: Int, _ filter: Filter?) { (self.form, self.least, self.filter) = (form, least, filter) }

        /// Of a run that is not empty.
        var text: Text { (start..<end, form, isFiltered()) }
        var isText: Bool { count >= least && hasLetter && !isOneCharacter }

        mutating func take(_ scalar: UInt32, _ kind: UInt8, _ at: UInt64, _ after: UInt64) {
            if count == 0 {
                guard kind != MemoryTextKind.accent else { return }
                (start, first, hasLetter, isOneCharacter, alike, ascii, hollow, isFound) = (at, scalar, false, true, 0, 0, 0, false)
            } else {
                if scalar != first { isOneCharacter = false }
                if scalar >> 8 == last >> 8 { alike += 1 }
            }
            if kind == MemoryTextKind.letter { hasLetter = true }
            if form == .utf16, scalar < 0x10000 {
                if scalar & 0xFF == 0 { hollow += 1 }
                if scalar & 0xFF > 0x20, scalar & 0xFF < 0x7F { ascii += 1 }
                if scalar >> 8 > 0x20, scalar >> 8 < 0x7F { ascii += 1 }
            }
            (last, end, count) = (scalar, after, count + 1)
            if let filter, !isFound {
                if let scalar = Unicode.Scalar(scalar) { kept.append(contentsOf: UTF8.encode(scalar)!) }
                if kept.count >= 4096 {
                    isFound = filter.isIn(kept)
                    // What lies over the border is found with the next part. The filter has 256 bytes at most.
                    var from = kept.count - 1024
                    while from < kept.count, kept[from] & 0xC0 == 0x80 { from += 1 }
                    kept.removeFirst(from)
                }
            }
        }

        func isFiltered() -> Bool { filter.map { isFound || $0.isIn(kept) } ?? true }

        mutating func empty() {
            count = 0
            kept.removeAll(keepingCapacity: true)
        }
    }

    private struct Filter: PointerMapPrivate {
        private let typed: String, small: [UInt8]?
        init(_ typed: String) {
            self.typed = typed
            small = typed.utf8.allSatisfy { $0 < 0x80 } ? typed.utf8.map(Self.small) : nil
        }
        private static func small(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }

        func isIn(_ text: [UInt8]) -> Bool {
            // The same answer, without making a String of each text in the memory.
            guard let small, text.allSatisfy({ $0 < 0x80 }) else { return String(decoding: text, as: UTF8.self).range(of: typed, options: .caseInsensitive) != nil }
            guard text.count >= small.count else { return false }
            return text.withUnsafeBufferPointer { text in
                small.withUnsafeBufferPointer { small in
                    for from in 0...(text.count - small.count) {
                        var at = 0
                        while at < small.count, Self.small(text[from + at]) == small[at] { at += 1 }
                        if at == small.count { return true }
                    }
                    return false
                }
            }
        }
    }

    // MARK: what is there now

    /// How many bytes to read of a text to show it: some more than are shown, so that a character over the end can be seen to be one.
    package static func wanted(_ length: UInt32) -> Int { min(Int(length), MemoryText.mostShown + 64) }

    /// What is shown of the bytes that now lie where a text was; nil: they are no text. `isAll`: not only its beginning.
    package static func shown(_ bytes: [UInt8], _ form: TextForm, isAll: Bool) -> [UInt8]? {
        var text = String.UnicodeScalarView(), read = 0, isBroken = false
        func decode<C: UnicodeCodec>(_ codec: C, _ units: some Sequence<C.CodeUnit>, _ width: (Unicode.Scalar) -> Int) {
            var codec = codec, units = units.makeIterator()
            while case let result = codec.decode(&units), result != .emptyInput {
                guard case .scalarValue(let scalar) = result, MemoryTextKind.of(scalar.value) != MemoryTextKind.none else { return isBroken = true }
                text.append(scalar)
                read += width(scalar)
            }
        }
        switch form {
        case .utf8: decode(UTF8(), bytes) { UTF8.width($0) }
        case .utf16: decode(UTF16(), stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }) { 2 * UTF16.width($0) }
        }
        // The beginning of a longer text may end inside a character.
        if isBroken, isAll || read < bytes.count - 3 { return nil }
        guard !text.isEmpty else { return nil }
        if read <= MemoryText.mostShown { return Array(bytes.prefix(read)) }
        func width(_ scalars: some Sequence<Unicode.Scalar>) -> Int { scalars.reduce(0) { $0 + (form == .utf8 ? UTF8.width($1) : 2 * UTF16.width($1)) } }
        var end = 0
        for character in String(text) {
            let one = width(character.unicodeScalars)
            guard end + one <= MemoryText.mostShown else { break }
            end += one
        }
        if end == 0 {   // one letter under a thousand accents
            for scalar in text {
                guard end + width([scalar]) <= MemoryText.mostShown else { break }
                end += width([scalar])
            }
        }
        return Array(bytes.prefix(end))
    }
}

/// What a character is for a text.
enum MemoryTextKind {
    static let none: UInt8 = 0, mark: UInt8 = 1, letter: UInt8 = 2, accent: UInt8 = 3

    /// Of all characters of up to two bytes in UTF-16: one look for each byte of the memory has to be short. Made once, never freed.
    nonisolated(unsafe) static let table: UnsafePointer<UInt8> = {
        let table = UnsafeMutablePointer<UInt8>.allocate(capacity: 0x10000)
        for value in 0..<0x10000 { (table + value).initialize(to: of(UInt32(value))) }
        return UnsafePointer(table)
    }()

    static func of(_ value: UInt32) -> UInt8 {
        guard let scalar = Unicode.Scalar(value) else { return none }
        switch value {
        case 0x09, 0x0A, 0x0D: return mark
        case 0xFFFD, 0xFEFF: return none
        default: break
        }
        return switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber: letter
        case .nonspacingMark, .spacingMark, .enclosingMark: accent
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol, .spaceSeparator, .lineSeparator, .paragraphSeparator, .format: mark
        default: none
        }
    }
}
