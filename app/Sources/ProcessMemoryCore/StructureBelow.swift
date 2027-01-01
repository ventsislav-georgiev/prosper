import Foundation

/// #3540: what is looked for below an object. It says itself where in some bytes it lies.
public struct StructureBelowWish: Equatable, Sendable, PointerMapPrivate {
    public enum Kind: CaseIterable, Sendable, PointerMapPrivate { case word, anyText, number, between, address }
    /// Why it cannot be looked for, in words.
    public struct Fault: Error, Equatable, Sendable, PointerMapPrivate { public let words: String }
    private enum What: Equatable, Sendable, PointerMapPrivate {
        /// An empty word: each text.
        case text(word: String, least: Int, ignoresCase: Bool)
        case number(ScanRule)
        case address(ClosedRange<UInt64>)
    }
    struct Hit: PointerMapPrivate { let at: Int, type: StructureType }

    /// Of a text without a word, in characters.
    public static let leasts = MemoryTextsWish.leasts, usualLeast = 4
    /// A text begins in the bytes that are looked at, and is read this much further.
    private static let textTail = 256

    private let what: What

    /// Texts that hold this word. What counts as a text says `MemoryTextFinder`.
    public init(word: String, ignoresCase: Bool, locale: Locale) throws(Fault) {
        let count = word.unicodeScalars.count
        if count == 0 { throw Fault(words: ScanWords.pattern(.empty, .text, locale: locale)) }
        guard count <= MemoryTextsWish.longestTyped else { throw Fault(words: ScanWords.pattern(.tooLong(limit: MemoryTextsWish.longestTyped), .text, locale: locale)) }
        what = .text(word: word, least: min(count, Self.usualLeast), ignoresCase: ignoresCase)
    }

    /// Every text of so many characters or more.
    public init(least: String) throws(Fault) {
        guard let count = Int(least.trimmingCharacters(in: .whitespaces)), Self.leasts.contains(count) else {
            throw Fault(words: "Type \(Self.leasts.lowerBound) to \(Self.leasts.upperBound) characters.")
        }
        what = .text(word: "", least: count, ignoresCase: true)
    }

    /// One number, or with `end` all from one to the other. Decimals fit as in the search of the lab.
    public init(number: String, to end: String? = nil, type: ValueType, locale: Locale) throws(Fault) {
        do throws(RuleRefusal) {
            what = .number(try ScanRule(end == nil ? .exact : .between, type: type, text: number, secondText: end ?? "", locale: locale))
        } catch { throw Fault(words: ScanWords.refusal(error.reason, type: type, isHex: false, locale: locale)) }
    }

    /// Pointers that lead from `first` to `last`, both included.
    public init(addresses first: UInt64, to last: UInt64) throws(Fault) {
        guard first <= last else { throw Fault(words: ScanWords.address(.endBeforeStart)) }
        what = .address(first...last)
    }

    /// Read behind what is looked at.
    var tail: Int { if case .text = what { Self.textTail } else { 0 } }

    /// Those that begin in the first `starts` bytes, lowest first. A text is one hit, not one at each of its characters.
    func hits(in bytes: [UInt8], at address: UInt64, starts: Int) -> [Hit] {
        switch what {
        case .text(let word, let least, let ignoresCase):
            var finder = MemoryTextFinder(least: least, typed: word, forms: .all)
            _ = bytes.withUnsafeBytes { finder.take($0, at: address) { true } }
            finder.end()
            var hits: [Hit] = []
            for place in finder.places.sorted(by: { $0.address < $1.address }) {
                let at = Int(place.address - address), count = Int(place.length)
                guard at < starts else { break }
                // The finder looks without regard to case.
                if !ignoresCase, place.form.text(Array(bytes[at..<at + count])).range(of: word) == nil { continue }
                hits.append(Hit(at: at, type: place.form == .utf8 ? .text(count) : .wideText(count)))
            }
            return hits
        case .number(let rule):
            var found = PieceHits()
            guard (try? bytes.withUnsafeBytes { try PieceCompare.run(rule, piece: $0, starts: starts, into: &found) }) != nil else { return [] }
            return found.offsets().map { Hit(at: $0, type: .value(rule.type)) }
        case .address(let range):
            let size = StructureWaySearch.pointerStep
            return stride(from: 0, to: min(starts, bytes.count - size + 1), by: size).compactMap { at in
                let word: UInt64 = StructureWaySearch.word(bytes, at), target = StructureWaySearch.target(word)
                // Nought is no address. Low ones, as typed, are none of a program of this Mac but can be asked for.
                return word != 0 && range.contains(target == 0 ? word : target) ? Hit(at: at, type: .pointer(nil)) : nil
            }
        }
    }
}

/// A place below the object that fits.
public struct StructureBelowFind: Equatable, Sendable {
    public let path: StructurePath
    public let type: StructureType
    public let address: UInt64
    /// Those of the second reading.
    public let bytes: [UInt8]
}

/// #3540: what hangs on one object. As `StructureWaySearch` it reads nothing itself: `question` says what to read, `take` gets the
/// answers, until a question is empty. Each find is asked for a second time at the end, and what does not fit any more is left out.
///
/// It goes level by level, and through each thing once: the first way to it, so a shortest one, is told.
public struct StructureBelowSearch: Sendable {
    private struct Lead: PointerMapPrivate {
        let pointers: [Int128], start: UInt64
        /// What it takes in memory, or a little more, with its address among those that were met.
        var weight: Int { MemoryLayout<Lead>.stride + 32 + pointers.count * MemoryLayout<Int128>.stride + 2 * MemoryLayout<UInt64>.stride }
    }
    private enum Phase: PointerMapPrivate { case look, again, done }
    /// Which limit ended it.
    public enum Cut: CaseIterable, Sendable, PointerMapPrivate { case places, found, waiting }

    public let settings: StructureWaySettings
    /// Places looked at so far, each of 4 bytes.
    public private(set) var seen = 0
    /// Numbers that look like pointers, and behind which nothing can be read.
    public private(set) var unread = 0
    /// Found, but not the second time.
    public private(set) var gone = 0
    /// There may be more.
    public private(set) var cut: Cut?
    /// They count only when the search is done, and have no bytes before.
    public private(set) var found: [StructureBelowFind] = []
    public var isDone: Bool { phase == .done }
    /// What was found is read the second time.
    public var isAgain: Bool { phase == .again }

    private let address: UInt64, wish: StructureBelowWish, limits: StructureWayLimits
    private var phase = Phase.look
    private var queue: StructureWayQueue<Lead>
    var waiting: Int { queue.waiting }
    /// Where the object and each thing behind a pointer begins.
    private var met: Set<UInt64>
    /// Things can lie over each other: what was told is not told again. Texts do not lie over each other, in order of address.
    private var told: Set<UInt64> = [], toldTexts: [Range<UInt64>] = []
    /// Of the last question: the sizes of the pieces of each lead.
    private var asked: [[Int]] = []
    private var again: StructureWayAgain?

    public init(address: UInt64, wish: StructureBelowWish, settings: StructureWaySettings = .usual, limits: StructureWayLimits = StructureWayLimits()) {
        (self.address, self.wish, self.settings, self.limits, met) = (address, wish, settings, limits, [address])
        queue = StructureWayQueue(Lead(pointers: [], start: address))
    }

    /// The next page: at most as many places and bytes as the tool answers at once. Empty: the search is done.
    package mutating func question() -> [MemorySpot] {
        if phase == .look {
            let spots = lookOn()
            if !spots.isEmpty { return spots }
            queue.clear()
            (met, told, toldTexts, phase) = ([], [], [], .again)
            again = StructureWayAgain(addresses: [address], ways: found.map { ($0.path, $0.type.size) })
        }
        let spots = again?.question() ?? []
        if spots.isEmpty, phase == .again { close() }
        return spots
    }

    /// The answers to the last question. Of another number than was asked for: nothing could be read.
    package mutating func take(_ answers: [[UInt8]?]) {
        switch phase {
        case .look: takeLeads(answers)
        case .again: again?.take(answers)
        case .done: break
        }
    }

    // MARK: looking

    private mutating func lookOn() -> [MemorySpot] {
        asked = []
        if cut != nil { return [] }
        var spots: [MemorySpot] = [], room = MemorySearch.mostBytes
        for lead in queue.rest() {
            // At the end of all addresses there are fewer.
            let count = Int(min(UInt64(settings.bytes + wish.tail), UInt64.max - lead.start)), pieces = MemorySpot.pieces(from: lead.start, count: count)
            if !spots.isEmpty, spots.count + pieces.count > MemorySearch.most || count > room { break }
            room -= count
            spots += pieces
            asked.append(pieces.map(\.count))
        }
        return spots
    }

    private mutating func takeLeads(_ answers: [[UInt8]?]) {
        let isRight = answers.count == asked.reduce(0) { $0 + $1.count }
        var number = 0
        for counts in asked {
            guard let lead = queue.pop() else { break }
            var block: [UInt8] = [], isBroken = false
            for count in counts {
                // Up to the first hole.
                if isRight, !isBroken, let bytes = answers[number], bytes.count == count { block += bytes } else { isBroken = true }
                number += 1
            }
            if block.isEmpty { unread += lead.pointers.isEmpty ? 0 : 1 } else { look(lead, block) }
            if cut != nil { break }
        }
        asked = []
    }

    private mutating func look(_ lead: Lead, _ block: [UInt8]) {
        let step = StructureWaySearch.valueStep, mine = min(block.count, settings.bytes), places = (mine + step - 1) / step, room = limits.ways - seen
        guard room > 0 else { return cut = .places }
        let length = min(mine, min(places, room) * step)
        seen += min(places, room)
        // Of a text what lies behind too; a number has to lie in the bytes whole.
        for hit in wish.hits(in: wish.tail > 0 ? block : Array(block[..<length]), at: lead.start, starts: length) where isNew(hit, lead.start + UInt64(hit.at)) {
            guard found.count < limits.found else { return cut = .found }
            found.append(StructureBelowFind(path: StructurePath(pointers: lead.pointers, offset: Int128(hit.at)), type: hit.type, address: lead.start + UInt64(hit.at), bytes: []))
        }
        if places > room { return cut = .places }
        if lead.pointers.count < settings.steps { follow(lead, block, length) }
    }

    private mutating func follow(_ lead: Lead, _ block: [UInt8], _ length: Int) {
        let size = StructureWaySearch.pointerStep
        for at in stride(from: 0, to: length - size + 1, by: size) {
            let target = StructureWaySearch.target(StructureWaySearch.word(block, at))
            guard target != 0, met.insert(target).inserted else { continue }
            let next = Lead(pointers: lead.pointers + [Int128(at)], start: target), bytes = next.weight
            guard queue.waiting + bytes <= limits.waiting else { return cut = .waiting }
            queue.add(next, bytes: bytes)
        }
    }

    private mutating func isNew(_ hit: StructureBelowWish.Hit, _ start: UInt64) -> Bool {
        switch hit.type {
        case .text(let count), .wideText(let count):
            let end = start + UInt64(count)
            var low = 0, high = toldTexts.count
            while low < high {
                let middle = low + (high - low) / 2
                if toldTexts[middle].upperBound <= start { low = middle + 1 } else { high = middle }
            }
            if low < toldTexts.count, toldTexts[low].lowerBound < end { return false }
            toldTexts.insert(start..<end, at: low)
            return true
        default: return told.insert(start).inserted
        }
    }

    // MARK: the second reading

    private mutating func close() {
        var left: [StructureBelowFind] = []
        for (number, find) in found.enumerated() {
            // The same question again, so a text may be another one by now, or a shorter one.
            if let bytes = again?.values(number).first ?? nil, let address = again?.address(number, 0),
               let hit = wish.hits(in: bytes, at: address, starts: 1).first, Self.isAlike(hit.type, find.type) {
                left.append(StructureBelowFind(path: find.path, type: hit.type, address: address, bytes: Array(bytes.prefix(hit.type.size))))
            } else { gone += 1 }
        }
        (found, again, phase) = (left.sorted { StructureWaySearch.isBefore($0.path, $1.path) }, nil, .done)
    }

    private static func isAlike(_ a: StructureType, _ b: StructureType) -> Bool {
        switch (a, b) {
        case (.text, .text), (.wideText, .wideText): true
        default: a == b
        }
    }
}

public extension StructureBelowFind {
    /// What a row of the kept list has to know: a text ends where a zero stands, a pointer is a number.
    var kept: (kind: KeptKind, show: KeptShow)? {
        switch type {
        case .value(let type): (.number(type), .usual)
        case .pointer: (.number(.uint64), .hex)
        case .text(let count): KeptLength(count).map { (.text(.utf8, $0, isEnded: true), .usual) }
        case .wideText(let count): KeptLength(count).map { (.text(.utf16, $0, isEnded: true), .usual) }
        case .bytes, .inner: nil
        }
    }
}

// They hold values of another program: written out they say sizes only.
extension StructureBelowFind: SizesOnly { public var sizes: String { "\(path.pointers.count) pointers, \(bytes.count) bytes" } }
extension StructureBelowSearch: SizesOnly { public var sizes: String { "\(seen) places, \(found.count) found" } }

/// The texts of the search. None carries a name, an offset or a value.
public enum StructureBelowWords {
    public static func progress(_ search: StructureBelowSearch, locale: Locale) -> String {
        search.isAgain ? StructureWayWords.again : "Looked at \(places(search.seen, locale))\u{2026}"
    }

    /// When it is done.
    public static func result(_ search: StructureBelowSearch, limits: StructureWayLimits = StructureWayLimits(), locale: Locale) -> String {
        guard search.seen > 0 else { return "This address cannot be read, so there is nothing to look through." }
        let count = search.found.count
        var parts = [count == 0 ? "Nothing below this object fits." : count == 1 ? "1 place fits." : "\(places(count, locale)) fit.", "Looked at \(places(search.seen, locale))."]
        switch search.cut {
        case nil: break
        case .places: parts.append("There may be more: the search stops at \(places(limits.ways, locale)).")
        case .found: parts.append("There may be more: the search stops at \(number(limits.found, locale)) found.")
        case .waiting: parts.append("There may be more: the search stops when too many pointers wait to be followed.")
        }
        if search.unread > 0 { parts.append("Led to nothing that can be read: \(number(search.unread, locale)).") }
        if search.gone > 0 { parts.append("Changed meanwhile: \(number(search.gone, locale)).") }
        return parts.joined(separator: " ")
    }

    private static func places(_ count: Int, _ locale: Locale) -> String { count == 1 ? "1 place" : "\(number(count, locale)) places" }
    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
