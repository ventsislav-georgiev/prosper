import Foundation
import ProcessMemoryCore

/// #3453: one address of the window of structures. It never changes: another address is another object with a number of its own.
struct ProcessLabObject: Equatable, Sendable {
    let id: Int
    let address: UInt64
    /// As typed. May be empty.
    var name = ""
    var group = 0
}

/// #3453: what is read for some rows in all objects. Pointers are followed for each object by itself.
///
/// Where each pointer led the last time is known, so what lies behind it is asked for together with the pointer: as long as
/// none has moved, one question is enough. What was read behind one that has moved is thrown away and asked for again.
struct ProcessLabStructureReads: Sendable {
    /// The way of one object to what lies behind these pointers.
    struct Way: Hashable, Sendable { let object: Int, pointers: [Int128] }
    private struct Place: Hashable, Sendable { let page: Int, object: Int, piece: Int }
    private enum Ask: Sendable { case lead(Way), piece(Place), part(Place) }

    /// Bytes of one round. What is over it is not read.
    static let most = 16 << 20
    /// The upper bits of a pointer can hold a signature.
    static let mask: UInt64 = 0x7FFF_FFFF_FFFF
    /// A piece that cannot be read whole is asked for up to such lines.
    private static let line: UInt64 = 4_096

    let pages: [StructurePage], objects: [ProcessLabObject]
    /// Nil inside: the pointer leads nowhere, or could not be read.
    private(set) var leads: [Way: UInt64?]
    private(set) var isTooMuch = false
    /// By page, object and piece.
    private var answers: [Place: [UInt8]] = [:], settled = Set<Place>(), split = Set<Place>()
    private var followed = Set<Way>(), asked: [Ask] = [], room = Self.most
    /// All ways to a pointer, the shorter ones first.
    private let ways: [[Int128]]

    init(pages: [StructurePage], objects: [ProcessLabObject], leads: [Way: UInt64?] = [:]) {
        var all = Set<[Int128]>()
        for page in pages {
            for pointers in Set(page.pieces.map(\.path.pointers)) { for count in 0..<pointers.count { all.insert(Array(pointers[...count])) } }
        }
        (self.pages, self.objects, ways) = (pages, objects, all.sorted { $0.count < $1.count })
        self.leads = leads.filter { all.contains($0.key.pointers) }
    }

    /// Where the object itself, or what the last pointer leads to, begins. Nil: not known yet; nil inside: nowhere.
    private func start(_ object: ProcessLabObject, _ pointers: [Int128]) -> UInt64?? {
        pointers.isEmpty ? .some(object.address) : leads[Way(object: object.id, pointers: pointers)]
    }

    static func address(_ start: UInt64, _ offset: Int128) -> UInt64? { UInt64(exactly: Int128(start) + offset) }

    /// The next question. None: all is read.
    mutating func question() -> [MemorySpot] {
        var spots: [MemorySpot] = []
        asked = []
        for pointers in ways {
            for object in objects {
                let way = Way(object: object.id, pointers: pointers)
                guard !followed.contains(way), let last = pointers.last, let start = start(object, pointers.dropLast()) else { continue }
                guard let start, let at = Self.address(start, last) else {
                    leads[way] = .some(nil)
                    followed.insert(way)
                    continue
                }
                asked.append(.lead(way))
                spots.append(MemorySpot(address: at, count: 8))
            }
        }
        for page in pages.indices {
            for (number, piece) in pages[page].pieces.enumerated() {
                for (at, object) in objects.enumerated() {
                    let place = Place(page: page, object: at, piece: number)
                    guard !settled.contains(place), let start = start(object, piece.path.pointers) else { continue }
                    let first = start.flatMap { Self.address($0, piece.path.offset) }
                    guard let first, UInt64.max - first >= UInt64(piece.size) else {
                        settled.insert(place)
                        continue
                    }
                    if split.contains(place) {
                        var from = first
                        let end = first + UInt64(piece.size)
                        while from < end {
                            let to = min(end, (from / Self.line + 1) * Self.line)
                            asked.append(.part(place))
                            spots.append(MemorySpot(address: from, count: Int(to - from)))
                            from = to
                        }
                        continue
                    }
                    guard piece.size <= room else {
                        (isTooMuch, room) = (true, 0)
                        settled.insert(place)
                        continue
                    }
                    room -= piece.size
                    asked.append(.piece(place))
                    spots.append(MemorySpot(address: first, count: piece.size))
                }
            }
        }
        return spots
    }

    /// The answers to the last question.
    mutating func take(_ values: [[UInt8]?]) {
        guard values.count == asked.count else { return giveUp() }
        // Leads whose parent moved were read at the wrong place. The shorter ways stand first.
        var moved = Set<Way>(), broken = Set<Place>()
        func isRight(_ object: Int, _ pointers: [Int128]) -> Bool {
            let way = Way(object: object, pointers: pointers)
            return pointers.isEmpty || followed.contains(way) && !moved.contains(way)
        }
        for (ask, bytes) in zip(asked, values) {
            switch ask {
            case .lead(let way):
                guard isRight(way.object, way.pointers.dropLast()) else {
                    leads[way] = nil
                    continue
                }
                let new = bytes.flatMap(Self.pointer), old = leads[way]
                if old != .some(new) { moved.insert(way) }
                leads[way] = .some(new)
                followed.insert(way)
            case .piece(let place):
                let piece = pages[place.page].pieces[place.piece], object = objects[place.object]
                guard isRight(object.id, piece.path.pointers) else {
                    room += piece.size
                    continue
                }
                if let bytes { answers[place] = bytes } else if piece.size > 1, let start = start(object, piece.path.pointers) ?? nil,
                    let first = Self.address(start, piece.path.offset), first / Self.line != (first + UInt64(piece.size - 1)) / Self.line {
                    split.insert(place)
                    continue
                }
                settled.insert(place)
            case .part(let place):
                settled.insert(place)
                // Up to the first hole: what lies behind it has no place in the answer.
                if let bytes, !broken.contains(place) { answers[place, default: []] += bytes } else { broken.insert(place) }
            }
        }
    }

    /// Everything that is still open cannot be read.
    private mutating func giveUp() {
        for pointers in ways { for object in objects { _ = followed.insert(Way(object: object.id, pointers: pointers)) } }
        for page in pages.indices { for piece in pages[page].pieces.indices { for at in objects.indices { settled.insert(Place(page: page, object: at, piece: piece)) } } }
    }

    /// Nil: it leads nowhere.
    static func pointer(_ bytes: [UInt8]) -> UInt64? {
        guard bytes.count == 8 else { return nil }
        let number = bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } & mask
        return number == 0 ? nil : number
    }

    func columns(of page: Int) -> [StructureColumn] {
        objects.enumerated().map { at, object in
            StructureColumn(id: object.id, group: object.group, pieces: pages[page].pieces.indices.map { answers[Place(page: page, object: at, piece: $0)] })
        }
    }

    /// The address of a row in one object; nil when a pointer on the way leads nowhere.
    func address(of row: StructureRow, in object: ProcessLabObject) -> UInt64? {
        (start(object, row.path.pointers) ?? nil).flatMap { Self.address($0, row.path.offset) }
    }
}

/// What the cells of one row show, until the next reading.
struct ProcessLabStructureCells: Equatable, Sendable {
    /// By the number of the object. None: it cannot be read.
    var bytes: [Int: [UInt8]] = [:]
    /// By group.
    var answers: [Int: StructureAnswer] = [:]
}

/// The texts of values. A stranger's text is cleaned here, for the window and for the clipboard.
enum ProcessLabStructureText {
    static let longest = 200, bytesShown = 16
    static let nowhere = "leads nowhere", more = "\u{2026}"

    static func value(_ bytes: [UInt8], _ type: StructureType, _ show: KeptShow, _ locale: Locale) -> String {
        switch type {
        case .value(let kind): return KeptValue.text(bytes, kind: kind, show: show.fits(kind) ? show : .usual, locale: locale) ?? KeptTableWords.unread
        case .pointer: return ProcessLabStructureReads.pointer(bytes).map { "\u{2192} " + PlaceText.hex($0) } ?? "0, \(nowhere)"
        case .text: return quoted(String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
        case .wideText:
            let units = stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
            return quoted(String(decoding: units.prefix { $0 != 0 }, as: UTF16.self))
        case .bytes:
            return bytes.prefix(bytesShown).map { String(format: "%02X", $0) }.joined(separator: " ") + (bytes.count > bytesShown ? " " + more : "")
        case .inner: return ""
        }
    }

    private static func quoted(_ text: String) -> String {
        let clean = ProcessText.shown(text)
        return "\u{201C}" + (clean.count > longest ? clean.prefix(longest) + more : clean) + "\u{201D}"
    }

    /// "+18", "-8", "0x18" or "18": always hexadecimal, as offsets are shown.
    static func offset(_ text: String) -> Int64? {
        var rest = text.trimmingCharacters(in: .whitespaces)[...]
        let isBelow = rest.hasPrefix("-")
        if isBelow || rest.hasPrefix("+") { rest = rest.dropFirst() }
        if rest.lowercased().hasPrefix("0x") { rest = rest.dropFirst(2) }
        guard let first = rest.first, first.isHexDigit, let number = Int64(rest, radix: 16) else { return nil }
        return isBelow ? -number : number
    }
}

// They hold addresses, bytes and typed texts of another program: written out they say sizes only.
extension ProcessLabObject: SizesOnly { var sizes: String { "name of \(name.count) characters" } }
extension ProcessLabStructureReads: SizesOnly { var sizes: String { "\(pages.count) pages, \(objects.count) objects" } }
extension ProcessLabStructureReads.Way: SizesOnly { var sizes: String { "\(pointers.count) pointers" } }
extension ProcessLabStructureCells: SizesOnly { var sizes: String { "\(bytes.count) values" } }
