import Foundation
import ProcessMemoryCore

public struct ImageUse: Equatable, Sendable, PointerMapPrivate {
    public let user, target: UInt64
    public let kind: ImageUseKind
    /// The function the user is in, up to the next one.
    public let function: Range<UInt64>?
    /// The user is a selector's slot or a part of a constant string: code uses that one, so ask for its users next.
    public let holder: Range<UInt64>?
}

/// A part of an answer.
public struct ImageUsesPage<Row: Sendable>: Sendable, PointerMapPrivate {
    public let rows: [Row]
    /// Of the whole answer; nil where only looking at all would tell.
    public let total: Int?
    /// To ask from for the rest; nil at the end.
    public let next: Int?
}

public struct ImageText: Equatable, Sendable, PointerMapPrivate {
    public let address: UInt64
    /// In bytes, without the nought behind it.
    public let length: Int
    public let coding: ImageTextCoding

    public var range: Range<UInt64> { address..<address + UInt64(length) }
}

/// #3623: a place in the data of a library that its code uses.
public struct ImageDataTarget: Equatable, Sendable, PointerMapPrivate {
    public let address: UInt64
    /// Of all kinds, as `count(of:)` of this one address.
    public let count: Int
}

/// What the first thing is that a function without a name uses.
public enum ImageUsesHint: Equatable, Sendable, PointerMapPrivate {
    case text(ImageText)
    /// As it stands in the file: a stranger's text.
    case imported(String)
}

/// Who uses what in one library. Never changes: any thread may ask. It holds places, not texts: those are read again.
public struct ImageUses: Sendable, PointerMapPrivate {
    public let buildID: UUID?
    public let processor: ImageProcessor
    public let shortestText: Int
    public let gaps: ImageUsesGaps
    let layout: ImageUsesLayout
    /// By user.
    let rows: [ImageUseRow]
    /// Indexes of `rows` by target.
    let order: [UInt32]
    let texts: [ImageTextRow]
    let slots: [ImageSlotRow]
    let names: [String]
    let starts: [UInt32]

    /// Reads a part of a file. `head` and `table` were made of the same part. The caller's thread works too and is held until the end.
    public init(file: any ImageSource, part: ImagePart, table: ImageTable, settings: ImageUsesSettings = .init(),
                isWanted: @escaping @Sendable () -> Bool = { true },
                progress: @escaping @Sendable (ImageUsesProgress) -> Void = { _ in }) throws(ImageUsesFault) {
        var reader = try ImageUsesReader(ImageUsesBytes(source: file, head: table.head, part: part), table, settings, isWanted: isWanted, progress: progress)
        self = reader.read()
    }

    /// Reads a library in memory.
    public init(memory: any ImageSource, table: ImageTable, settings: ImageUsesSettings = .init(),
                isWanted: @escaping @Sendable () -> Bool = { true },
                progress: @escaping @Sendable (ImageUsesProgress) -> Void = { _ in }) throws(ImageUsesFault) {
        var reader = try ImageUsesReader(ImageUsesBytes(source: memory, head: table.head, part: nil), table, settings, isWanted: isWanted, progress: progress)
        self = reader.read()
    }

    init(_ head: ImageHead, _ layout: ImageUsesLayout, _ finds: ImageUsesFinds, names: [String], starts: [UInt32], order: [UInt32]? = nil,
         _ settings: ImageUsesSettings) {
        (buildID, processor, shortestText, gaps, self.layout) = (head.buildID, head.processor, settings.shortestText, finds.gaps, layout)
        (rows, texts, slots, self.names, self.starts) = (finds.rows, finds.texts, finds.slots, names, starts)
        self.order = order ?? ImageUsesOrder.byTarget(finds.rows)
    }

    public var isComplete: Bool { gaps.isEmpty }
    public var count: Int { rows.count }
    public var textCount: Int { texts.count }
    public var functionCount: Int { starts.count }
    /// What it holds in memory, about.
    public var bytes: Int { rows.count * 16 + texts.count * 12 + slots.count * 8 + starts.count * 4 + names.reduce(0) { $0 + 16 + $1.utf8.count } }

    private static func first(_ count: Int, where fits: (Int) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = low + (high - low) / 2
            if fits(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    private static func page<Row>(_ all: Range<Int>, _ from: Int, _ limit: Int, _ row: (Int) -> Row) -> ImageUsesPage<Row> {
        let start = min(max(from, 0), all.count), end = start + min(max(limit, 1), ImageUsesLimit.page, all.count - start)
        return ImageUsesPage(rows: (start..<end).map { row(all.lowerBound + $0) }, total: all.count, next: end < all.count ? end : nil)
    }

    private func use(_ row: ImageUseRow) -> ImageUse {
        let user = layout.address(of: row.user)
        return ImageUse(user: user, target: layout.address(of: row.target), kind: ImageUseKind(rawValue: row.kind) ?? .data,
                        function: function(at: user), holder: layout.holder(of: user))
    }

    // MARK: Who uses this

    private func indexes(to range: Range<UInt64>) -> Range<Int> {
        guard let numbers = layout.numbers(range) else { return 0..<0 }
        let from = Self.first(order.count) { rows[Int(order[$0])].target >= numbers.lowerBound }
        return from..<max(from, Self.first(order.count) { rows[Int(order[$0])].target >= numbers.upperBound })
    }

    /// How many use an address of the range. Of a range over the end of a segment only the first segment counts.
    public func count(of range: Range<UInt64>) -> Int { indexes(to: range).count }

    /// By target, then by user.
    public func users(of range: Range<UInt64>, from: Int = 0, limit: Int = 200) -> ImageUsesPage<ImageUse> {
        Self.page(indexes(to: range), from, limit) { use(rows[Int(order[$0])]) }
    }

    public func users(of address: UInt64, from: Int = 0, limit: Int = 200) -> ImageUsesPage<ImageUse> {
        users(of: address..<max(address, address &+ 1), from: from, limit: limit)
    }

    /// #3623: the places in the library's own data (`ImageUsesLayout.ownData`) that code uses at least once, by address, each with all its
    /// uses. What only pointers in the data lead to is left out, and so is a slot that an imported name fills. `from` is a `next` of the
    /// same question. Each use is looked at once at most, and code and texts are stepped over.
    public func dataTargets(in range: ClosedRange<UInt64> = 0...UInt64.max, least: Int = 1, from: Int = 0, limit: Int = 200) -> ImageUsesPage<ImageDataTarget> {
        func target(_ at: Int) -> UInt32 { rows[Int(order[at])].target }
        let numbers = layout.numbers(over: range), most = min(max(limit, 1), ImageUsesLimit.page)
        let end = Self.first(order.count) { target($0) >= numbers.upperBound }
        var at = max(from, Self.first(order.count) { target($0) >= numbers.lowerBound }), found: [ImageDataTarget] = []
        var part = (isIt: false, end: UInt32(0))
        while at < end, found.count < most {
            let number = target(at)
            if number >= part.end { part = layout.ownData(at: number) }
            guard part.isIt else {
                let here = at
                at += Self.first(end - here) { target(here + $0) >= part.end }
                continue
            }
            var count = 0, isOfCode = false
            while at < end, target(at) == number {
                if rows[Int(order[at])].kind != ImageUseKind.pointer.rawValue { isOfCode = true }
                (count, at) = (count + 1, at + 1)
            }
            let address = layout.address(of: number)
            if isOfCode, count >= least, importedName(at: address) == nil { found.append(ImageDataTarget(address: address, count: count)) }
        }
        return ImageUsesPage(rows: found, total: nil, next: at < end ? at : nil)
    }

    // MARK: What does this use

    private func indexes(from range: Range<UInt64>) -> Range<Int> {
        guard let numbers = layout.numbers(range) else { return 0..<0 }
        let from = Self.first(rows.count) { rows[$0].user >= numbers.lowerBound }
        return from..<max(from, Self.first(rows.count) { rows[$0].user >= numbers.upperBound })
    }

    /// What the code or data in the range uses, by user.
    public func uses(in range: Range<UInt64>, from: Int = 0, limit: Int = 200) -> ImageUsesPage<ImageUse> {
        Self.page(indexes(from: range), from, limit) { use(rows[$0]) }
    }

    // MARK: Functions

    public func function(at address: UInt64) -> Range<UInt64>? {
        guard let room = layout.room(of: address), room.isCode, let number = layout.number(of: address) else { return nil }
        let after = Self.first(starts.count) { starts[$0] > number }
        guard after > 0 else { return nil }
        let start = layout.address(of: starts[after - 1])
        guard start >= room.start else { return nil }
        return start..<(after < starts.count ? min(room.end, layout.address(of: starts[after])) : room.end)
    }

    /// Functions that nothing in this library calls, jumps to or points to, themselves left out. Others may still call one that is exported.
    public func unusedFunctions(from: Int = 0, limit: Int = 200) -> ImageUsesPage<Range<UInt64>> {
        var found: [Range<UInt64>] = [], at = max(from, 0)
        while at < starts.count, found.count < min(max(limit, 1), ImageUsesLimit.page) {
            let address = layout.address(of: starts[at])
            at += 1
            guard let own = function(at: address) else { continue }
            let isUsed = indexes(to: address..<address + 1).contains { !own.contains(layout.address(of: rows[Int(order[$0])].user)) }
            if !isUsed { found.append(own) }
        }
        return ImageUsesPage(rows: found, total: nil, next: at < starts.count ? at : nil)
    }

    /// The first text or import that the function uses.
    public func hint(of function: Range<UInt64>) -> ImageUsesHint? {
        for index in indexes(from: function).prefix(ImageUsesLimit.hint) {
            let row = rows[index], target = layout.address(of: row.target)
            if row.kind == ImageUseKind.data.rawValue {
                if let found = hint(at: target) { return found }
            } else if row.kind == ImageUseKind.call.rawValue || row.kind == ImageUseKind.jump.rawValue, layout.room(of: target)?.use == .stubs {
                // A stub reads its slot with its first three instructions.
                for index in indexes(from: target..<target + 12) where rows[index].kind == ImageUseKind.data.rawValue {
                    if let found = hint(at: layout.address(of: rows[index].target)) { return found }
                }
            }
        }
        return nil
    }

    private func hint(at address: UInt64) -> ImageUsesHint? {
        if let name = importedName(at: address) { return .imported(name) }
        if let text = text(at: address) { return .text(text) }
        guard let holder = layout.holder(of: address) else { return nil }
        for index in indexes(from: holder) {
            if let text = text(at: layout.address(of: rows[index].target)) { return .text(text) }
        }
        return nil
    }

    /// What the program puts into this slot when it starts.
    public func importedName(at slot: UInt64) -> String? {
        guard let number = layout.number(of: slot) else { return nil }
        let at = Self.first(slots.count) { slots[$0].place >= number }
        guard at < slots.count, slots[at].place == number, names.indices.contains(Int(slots[at].name)) else { return nil }
        return names[Int(slots[at].name)]
    }

    // MARK: Texts

    private func text(_ row: ImageTextRow) -> ImageText {
        ImageText(address: layout.address(of: row.place), length: Int(row.length), coding: ImageTextCoding(rawValue: row.coding) ?? .ascii)
    }

    /// By address.
    public func texts(from: Int = 0, limit: Int = 200) -> ImageUsesPage<ImageText> {
        Self.page(texts.indices, from, limit) { text(texts[$0]) }
    }

    /// The text that the address is in.
    public func text(at address: UInt64) -> ImageText? {
        guard let number = layout.number(of: address) else { return nil }
        let after = Self.first(texts.count) { texts[$0].place > number }
        guard after > 0, number - texts[after - 1].place < texts[after - 1].length else { return nil }
        return text(texts[after - 1])
    }

    /// The letters of a text, read again from the file (`part`) or from memory; at most `most` bytes of them. Signs that cannot
    /// be seen are written out, so that it can be drawn. Nil when it cannot be read.
    public static func shown(_ text: ImageText, of head: ImageHead, from source: any ImageSource, part: ImagePart?, most: Int = 1_024) -> String? {
        let count = min(max(text.length, 0), max(most, 0), ImageUsesLimit.pointedText)
        guard let spot = head.spot(of: text.address), UInt64(count) <= head.segments[spot.segment].size - spot.offset,
              let (bytes, isWhole) = try? ImageUsesBytes(source: source, head: head, part: part).at(text.address, count), isWhole else { return nil }
        let isCut = count < text.length
        switch text.coding {
        case .ascii, .utf8:
            var letters = String(decoding: bytes, as: UTF8.self)
            // A sign cut in two.
            if isCut { while letters.unicodeScalars.last == "\u{FFFD}" { letters.unicodeScalars.removeLast() } }
            return ImageReadable.shown(letters)
        case .utf16:
            let units = stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
            return ImageReadable.shown(String(decoding: isCut && units.last.map { $0 & 0xFC00 == 0xD800 } == true ? units.dropLast() : units[...], as: UTF16.self))
        }
    }
}
