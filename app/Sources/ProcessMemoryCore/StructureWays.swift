import Foundation

/// #3472: how far the search along pointers goes.
public struct StructureWaySettings: Equatable, Sendable {
    public static let bytesAllowed = 16...4_096, stepsAllowed = 1...4
    public static let usual = StructureWaySettings()

    /// That are looked at in each object, and in what each pointer leads to.
    public let bytes: Int
    /// Pointers one behind the other.
    public let steps: Int
    public let compare: StructureCompareSettings

    private init() { (bytes, steps, compare) = (256, 2, .usual) }

    /// Nil: one of the two is not allowed.
    public init?(bytes: Int, steps: Int, compare: StructureCompareSettings = .usual) {
        guard Self.bytesAllowed.contains(bytes), Self.stepsAllowed.contains(steps) else { return nil }
        (self.bytes, self.steps, self.compare) = (bytes, steps, compare)
    }
}

public struct StructureWayLimits: Equatable, Sendable {
    /// Ways looked at.
    public var ways = 200_000
    public var found = 2_000
    /// #3495: bytes that the pointers still to be followed take, wherever they lead: the other program decides how many there are.
    public var waiting = 16 << 20

    public init() {}
}

/// A way that is the same in every object: its value is alike within each group and not the same between the groups.
public struct StructureWay: Equatable, Sendable {
    public let path: StructurePath
    public let type: ValueType
    /// Why this type fits best.
    public let reason: StructureGuess.Reason
    /// One for each object, in their order.
    public internal(set) var values: [[UInt8]]
}

/// #3472: the search for ways. It reads nothing itself: `question` says what to read, `take` gets the answers, until a question
/// is empty. Each found way is asked for a second time at the end, and what does not hold any more is left out.
///
/// The ways go level by level, so the shorter ones are found first. A way is given up as soon as one object cannot go on.
public struct StructureWaySearch: Sendable {
    /// What lies behind the same pointers in every object.
    private struct Node {
        let pointers: [Int128]
        /// Where each object was on this way, step by step. The last is where this one lies; 0: nowhere.
        let met: [[UInt64]]
    }
    /// Numbers that look like pointers. Where nothing can be read behind them in any object, they are numbers after all: kept by
    /// place and type only, as the second reading brings the values.
    private struct Lead {
        let node: Node
        let bytes: Int
        let asNumbers: [Slot]
        /// Asked only to learn whether it is a pointer.
        var isLast = false

        /// What it takes in memory, or a little more: what it shares with others counts for each.
        var weight: Int {
            let array = 32, targets = node.met.reduce(0) { $0 + array + $1.count * MemoryLayout<UInt64>.stride }
            return MemoryLayout<Lead>.stride + array + node.pointers.count * MemoryLayout<Int128>.stride
                + array + node.met.count * MemoryLayout<[UInt64]>.stride + targets + array + asNumbers.count * MemoryLayout<Slot>.stride
        }
    }
    private struct Slot { let at: Int, type: ValueType, reason: StructureGuess.Reason }
    private struct Part { let object: Int, count: Int }
    private enum Phase { case look, again, done }

    static let valueStep = 4, pointerStep = 8
    /// Memory can be read or not in pieces of this size.
    private static let line: UInt64 = 4_096

    public let settings: StructureWaySettings
    /// Looked at so far.
    public private(set) var seen = 0
    /// Those that could not be read in every object, each once; of what lies behind them nothing is known.
    public private(set) var dropped = 0
    /// Found, but not the second time.
    public private(set) var gone = 0
    /// A limit was reached: there may be more.
    public private(set) var isCut = false
    /// They count only when the search is done, and have no values before.
    public private(set) var found: [StructureWay] = []
    public var isDone: Bool { phase == .done }
    /// The found ways are read the second time.
    public var isAgain: Bool { phase == .again }

    private let limits: StructureWayLimits, groups: [Int]
    private var phase = Phase.look
    private var level: [Lead], next: [Lead] = [], at = 0
    /// #3495: the bytes of both. Those of a level go when all of it was looked at.
    private var levelBytes = 0, nextBytes = 0
    var waiting: Int { levelBytes + nextBytes }
    /// Of the last question: the leads, and the pieces of each.
    private var asked: [[Part]] = []

    // The second reading: first the pointers, the shorter ways before the longer ones, then the values.
    private var stages: [[StructurePath]] = [], starts: [[Int128]: [UInt64]] = [:]
    private var got: [[UInt8]?] = [], askedAgain: [Int] = []

    /// Nil: fewer than two groups, more objects than can be compared, or not one group for each address.
    public init?(addresses: [UInt64], groups: [Int], settings: StructureWaySettings = .usual, limits: StructureWayLimits = StructureWayLimits()) {
        guard addresses.count == groups.count, addresses.count <= StructureCells.mostColumns, Set(groups).count > 1,
              groups.allSatisfy({ (0..<StructureCells.mostGroups).contains($0) }) else { return nil }
        (self.settings, self.limits, self.groups) = (settings, limits, groups)
        level = [Lead(node: Node(pointers: [], met: [addresses]), bytes: settings.bytes, asNumbers: [])]
        starts[[]] = addresses
    }

    /// The next page: at most as many places and bytes as the tool answers at once. Empty: the search is done.
    package mutating func question() -> [MemorySpot] {
        if phase == .look {
            let spots = lookOn()
            if !spots.isEmpty { return spots }
            readAgain()
        }
        return phase == .again ? askAgain() : []
    }

    /// The answers to the last question. Of another number than was asked for: nothing could be read.
    package mutating func take(_ answers: [[UInt8]?]) {
        switch phase {
        case .look: takeLeads(answers)
        case .again:
            for (number, place) in askedAgain.enumerated() { got[place] = answers.count == askedAgain.count ? answers[number] : nil }
            askedAgain = []
        case .done: break
        }
    }

    // MARK: looking

    private mutating func lookOn() -> [MemorySpot] {
        asked = []
        if isCut { return [] }
        if at == level.count { (level, next, at, levelBytes, nextBytes) = (next, [], 0, nextBytes, 0) }
        var spots: [MemorySpot] = [], room = MemorySearch.mostBytes
        for lead in level[at...] {
            var parts: [Part] = [], mine: [MemorySpot] = []
            for (object, start) in (lead.node.met.last ?? []).enumerated() where start != 0 && start <= UInt64.max - UInt64(lead.bytes) {
                var from = start
                let end = start + UInt64(lead.bytes)
                while from < end {
                    let to = min(end, (from / Self.line + 1) * Self.line), count = Int(to - from)
                    parts.append(Part(object: object, count: count))
                    mine.append(MemorySpot(address: from, count: count))
                    from = to
                }
            }
            let bytes = parts.reduce(0) { $0 + $1.count }
            // The most one lead can need, 64 objects with 4,096 bytes in two pieces each, always has room in an empty page.
            if !spots.isEmpty, spots.count + mine.count > MemorySearch.most || bytes > room { break }
            room -= bytes
            spots += mine
            asked.append(parts)
        }
        // Objects at the very end of all addresses: nothing to ask, and nothing lies there.
        if spots.isEmpty, !asked.isEmpty {
            takeLeads([])
            return lookOn()
        }
        return spots
    }

    private mutating func takeLeads(_ answers: [[UInt8]?]) {
        let isRight = answers.count == asked.reduce(0) { $0 + $1.count }
        var number = 0
        for parts in asked {
            let lead = level[at]
            at += 1
            var blocks = [[UInt8]](repeating: [], count: groups.count), broken = Set<Int>()
            for part in parts {
                let bytes = isRight ? answers[number] : nil
                number += 1
                // Up to the first hole.
                if let bytes, bytes.count == part.count, !broken.contains(part.object) { blocks[part.object] += bytes } else { broken.insert(part.object) }
            }
            arrive(lead, blocks)
            if isCut { break }
        }
        asked = []
    }

    private mutating func arrive(_ lead: Lead, _ blocks: [[UInt8]]) {
        if !lead.node.pointers.isEmpty, blocks.allSatisfy(\.isEmpty) { return lead.asNumbers.forEach { keep($0, behind: lead.node.pointers.dropLast()) } }
        if lead.isLast { return }
        guard blocks.allSatisfy({ !$0.isEmpty }) else { return dropped += 1 }
        look(lead.node, blocks)
    }

    /// Its values are those of the second reading.
    private mutating func keep(_ slot: Slot, behind pointers: [Int128]) {
        guard found.count < limits.found else { return isCut = true }
        found.append(StructureWay(path: StructurePath(pointers: pointers, offset: Int128(slot.at)), type: slot.type, reason: slot.reason, values: []))
    }

    /// Without room for it the search ends, as at the other limits.
    private mutating func wait(_ lead: Lead) {
        let bytes = lead.weight
        guard waiting + bytes <= limits.waiting else { return isCut = true }
        nextBytes += bytes
        next.append(lead)
    }

    private mutating func look(_ node: Node, _ blocks: [[UInt8]]) {
        let length = blocks.map(\.count).min() ?? 0
        dropped += (settings.bytes - length) / Self.valueStep
        var slots: [Slot] = [], leads: [(at: Int, targets: [UInt64], slots: Range<Int>)] = []
        for at in stride(from: 0, through: length - Self.valueStep, by: Self.pointerStep) {
            if seen >= limits.ways {
                isCut = true
                break
            }
            guard at + Self.pointerStep <= length else {
                seen += 1
                slots += Self.four(blocks.map { Self.word($0, at) }, at)
                break
            }
            seen += 2
            let words = blocks.map { Self.word($0, at) as UInt64 }
            // The same in every object: neither this nor anything behind it can tell them apart.
            if words.allSatisfy({ $0 == words.first }) { continue }
            let from = slots.count, targets = words.map(Self.target)
            slots += Self.eight(words, at)
            if targets.contains(where: { $0 != 0 }) { leads.append((at, targets, from..<slots.count)) }
        }
        let different = Set(judge(slots, blocks))
        let perhaps = IndexSet(leads.flatMap { $0.slots })
        for number in slots.indices where different.contains(number) && !perhaps.contains(number) { keep(slots[number], behind: node.pointers) }
        for lead in leads { follow(node, lead.at, lead.targets, lead.slots.filter(different.contains).map { slots[$0] }) }
    }

    private mutating func follow(_ node: Node, _ at: Int, _ targets: [UInt64], _ asNumbers: [Slot]) {
        let isLast = node.pointers.count == settings.steps
        // Nothing goes on from the last one, so the way to it is not needed.
        let new = Node(pointers: node.pointers + [Int128(at)], met: isLast ? [targets] : node.met + [targets])
        let back = targets.indices.filter { object in targets[object] != 0 && node.met.contains { $0[object] == targets[object] } }
        // An object is not followed to where it was already. In all of them: the way without the circle says the same.
        if !back.isEmpty {
            if !isLast, back.count < targets.count { dropped += 1 }
            return
        }
        if isLast {
            if !asNumbers.isEmpty { wait(Lead(node: new, bytes: 1, asNumbers: asNumbers, isLast: true)) }
        } else {
            wait(Lead(node: new, bytes: targets.contains(0) ? 1 : settings.bytes, asNumbers: asNumbers))
        }
    }

    /// By their number, those that tell the groups apart.
    private func judge(_ slots: [Slot], _ blocks: [[UInt8]]) -> [Int] {
        guard !slots.isEmpty else { return [] }
        var page = StructurePage()
        page.rows = slots.map { slot in
            StructureRow(id: StructureRowID([]), field: StructureField(offset: Int64(slot.at), type: .value(slot.type)),
                         path: StructurePath(pointers: [], offset: Int128(slot.at)), canOpen: false, isOpen: false)
        }
        page.join()
        let columns = blocks.enumerated().map { number, block in
            StructureColumn(id: number, group: groups[number], pieces: page.pieces.map { piece in
                let from = Int(piece.path.offset)
                return from + piece.size <= block.count ? Array(block[from..<from + piece.size]) : nil
            })
        }
        guard let cells = try? StructureCells(page: page, columns: columns), let compared = StructureCompared(cells, settings.compare) else { return [] }
        return compared.rows(.betweenGroups)
    }

    // MARK: what a number looks like

    private static func word<Word: FixedWidthInteger>(_ block: [UInt8], _ at: Int) -> Word {
        block.withUnsafeBytes { Word(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: Word.self)) }
    }

    private static func isUsual(_ bits: UInt32) -> Bool {
        bits & 0x7FFF_FFFF == 0 || StructurePlausible.isFloat(bits) || Int32(bitPattern: bits).magnitude <= StructurePlausible.small
    }

    /// Where it would lead; 0: it is no pointer. The upper bits can hold a signature.
    static func target(_ value: UInt64) -> UInt64 {
        if StructurePlausible.isAddress(value) { return value }
        let low = value & StructurePlausible.addressMask
        guard value & StructurePlausible.systemBit == 0, StructurePlausible.isAddress(low), !StructurePlausible.isDouble(value),
              !(isUsual(UInt32(truncatingIfNeeded: value)) && isUsual(UInt32(truncatingIfNeeded: value >> 32))) else { return 0 }
        return low
    }

    /// Eight bytes that are not the same in all objects: one number of 8, or those of its halves that differ.
    private static func eight(_ words: [UInt64], _ at: Int) -> [Slot] {
        let filled = words.filter { $0 != 0 }, lower = words.map { UInt32(truncatingIfNeeded: $0) }, upper = words.map { UInt32(truncatingIfNeeded: $0 >> 32) }
        if isDouble(filled) { return [Slot(at: at, type: .double, reason: .decimal)] }
        let whole = filled.map { Int64(bitPattern: $0) }
        // Below zero the upper half is full of ones.
        if whole.contains(where: { $0 < 0 }), whole.allSatisfy({ $0.magnitude <= StructurePlausible.small }) { return [Slot(at: at, type: .int64, reason: .small)] }
        if filled.allSatisfy({ !isUsual(UInt32(truncatingIfNeeded: $0)) && !isUsual(UInt32(truncatingIfNeeded: $0 >> 32)) }) {
            return [Slot(at: at, type: .uint64, reason: .number)]
        }
        return four(lower, at) + four(upper, at + valueStep)
    }

    /// The upper half of a usual double is a usual float too: then what people type decides, which has few digits.
    private static func isDouble(_ filled: [UInt64]) -> Bool {
        guard filled.allSatisfy(StructurePlausible.isDouble) else { return false }
        let halves = filled.map { (low: UInt32(truncatingIfNeeded: $0), high: UInt32(truncatingIfNeeded: $0 >> 32)) }
        guard halves.allSatisfy({ ($0.low == 0 || StructurePlausible.isFloat($0.low)) && StructurePlausible.isFloat($0.high) }) else { return true }
        guard halves.allSatisfy({ $0.low == 0 }) else { return false }
        let digits = filled.map { StructurePlausible.digits(Double(bitPattern: $0)) }.max() ?? 0
        let halfDigits = halves.map { StructurePlausible.digits(Double(Float(bitPattern: $0.high))) }.max() ?? 0
        return digits < halfDigits || digits == halfDigits && digits < 4 && filled.allSatisfy { Double(bitPattern: $0).magnitude <= 100_000 }
    }

    private static func four(_ words: [UInt32], _ at: Int) -> [Slot] {
        if words.allSatisfy({ $0 == words.first }) { return [] }
        // A zero may carry a sign.
        let filled = words.filter { $0 & 0x7FFF_FFFF != 0 }
        if filled.allSatisfy(StructurePlausible.isFloat) { return [Slot(at: at, type: .float, reason: .decimal)] }
        func isSmall(_ bits: UInt32) -> Bool { Int32(bitPattern: bits).magnitude <= StructurePlausible.small }
        if words.allSatisfy(isSmall) { return [Slot(at: at, type: .int32, reason: .small)] }
        let isHigh = words.contains { $0 >= 0x8000_0000 && !isSmall($0) }
        return [Slot(at: at, type: isHigh ? .uint32 : .int32, reason: .number)]
    }

    // MARK: the second reading

    private mutating func readAgain() {
        (level, next, at, levelBytes, nextBytes) = ([], [], 0, 0, 0)
        let pointers = Set(found.flatMap { way in way.path.pointers.indices.map { Array(way.path.pointers[...$0]) } })
        for count in 1...max(settings.steps, 1) {
            let some = pointers.filter { $0.count == count }.map { StructurePath(pointers: Array($0.dropLast()), offset: $0.last ?? 0) }
            if !some.isEmpty { stages.append(some) }
        }
        if !found.isEmpty { stages.append(found.map(\.path)) }
        phase = stages.isEmpty ? .done : .again
    }

    /// Of the first stage, object by object in each of its places. `got` is as long as what was asked for or needs no question.
    private mutating func askAgain() -> [MemorySpot] {
        while let stage = stages.first {
            // The values are the last stage, and are of different sizes.
            let isValues = stages.count == 1
            var spots: [MemorySpot] = []
            while got.count < stage.count * groups.count, spots.count < MemorySearch.most {
                let (place, object) = got.count.quotientAndRemainder(dividingBy: groups.count)
                let size = isValues ? found[place].type.size : Self.pointerStep, start = starts[stage[place].pointers]?[object] ?? 0
                if start != 0, let address = UInt64(exactly: Int128(start) + stage[place].offset), address <= UInt64.max - UInt64(size) {
                    askedAgain.append(got.count)
                    spots.append(MemorySpot(address: address, count: size))
                }
                got.append(nil)
            }
            if !spots.isEmpty { return spots }
            close(stage, isValues: isValues)
        }
        phase = .done
        return []
    }

    private mutating func close(_ stage: [StructurePath], isValues: Bool) {
        var left: [StructureWay] = []
        for place in stage.indices {
            let answers = got[place * groups.count..<(place + 1) * groups.count]
            guard isValues else {
                starts[stage[place].pointers + [stage[place].offset]] = answers.map { bytes in
                    bytes.map { $0.count == Self.pointerStep ? Self.target(Self.word($0, 0)) : 0 } ?? 0
                }
                continue
            }
            var way = found[place]
            way.values = answers.map { $0.flatMap { $0.count == way.type.size ? $0 : nil } ?? [] }
            let slot = Slot(at: 0, type: way.type, reason: way.reason)
            if way.values.allSatisfy({ !$0.isEmpty }), !judge([slot], way.values).isEmpty { left.append(way) } else { gone += 1 }
        }
        if isValues { found = left.sorted { Self.isBefore($0.path, $1.path) } }
        stages.removeFirst()
        got = []
    }

    /// The shorter way first, then by the offsets.
    private static func isBefore(_ a: StructurePath, _ b: StructurePath) -> Bool {
        if a.pointers.count != b.pointers.count { return a.pointers.count < b.pointers.count }
        return (a.pointers + [a.offset]).lexicographicallyPrecedes(b.pointers + [b.offset])
    }
}

public extension StructurePath {
    /// The same way as a row of the kept list: where its first pointer lies, and the steps behind it. No pointer on it: no steps.
    func following(from base: KeptPlace) throws(StructureRefusal) -> (place: KeptPlace, path: KeptPath?) {
        let steps = (pointers + [offset]).compactMap { PlaceDistance(exactly: $0) }
        guard steps.count == pointers.count + 1, steps.count <= KeptPath.limit, let first = steps.first, let place = base.shifted(by: first) else { throw .noAddress }
        return (place, KeptPath(Array(steps.dropFirst())))
    }
}

// They hold values of another program: written out they say sizes only.
extension StructureWay: SizesOnly { public var sizes: String { "\(path.pointers.count) pointers, \(values.count) values" } }
extension StructureWaySearch: SizesOnly { public var sizes: String { "\(groups.count) objects, \(seen) ways, \(found.count) found" } }

/// The texts of the search. None carries a name, an offset or a value.
public enum StructureWayWords {
    public static func progress(_ search: StructureWaySearch, locale: Locale) -> String {
        search.isAgain ? "Reading what was found a second time\u{2026}" : "Looked at \(ways(search.seen, locale))\u{2026}"
    }

    /// When it is done.
    public static func result(_ search: StructureWaySearch, limits: StructureWayLimits = StructureWayLimits(), locale: Locale) -> String {
        guard search.seen > 0 else { return "One of the addresses cannot be read, so there is nothing to compare." }
        let count = search.found.count
        var parts = [count == 0 ? "Nothing along the pointers tells the groups apart." : count == 1 ? "1 way tells the groups apart." : "\(ways(count, locale)) tell the groups apart.",
                     "Looked at \(ways(search.seen, locale))."]
        if search.isCut { parts.append("There may be more: the search stops at \(number(limits.ways, locale)) ways, at \(number(limits.found, locale)) found, or when too many pointers wait to be followed.") }
        if search.dropped > 0 { parts.append("Left out, not to be read at every address: \(number(search.dropped, locale)).") }
        if search.gone > 0 { parts.append("Changed meanwhile: \(number(search.gone, locale)).") }
        return parts.joined(separator: " ")
    }

    private static func ways(_ count: Int, _ locale: Locale) -> String { count == 1 ? "1 way" : "\(number(count, locale)) ways" }
    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
