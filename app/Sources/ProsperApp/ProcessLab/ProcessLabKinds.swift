import Foundation
import ProcessMemoryCore
import StatsCore

/// #3447: one value of a result that has several.
struct ProcessLabPart: Equatable, Sendable {
    let at: UInt64, old: String, now: String, canBeRead: Bool, hasChanged: Bool
    /// nil: what was searched for does not say it.
    let kind: KeptKind?
}

/// #3589: the values of a result in the words of a type of one's own.
struct ProcessLabOwnValue: Equatable, Sendable {
    let type: OwnType, old: String
    /// nil: it cannot be read.
    let now: String?
    /// Why there is no number.
    let whyNotOld: String?, whyNotNow: String?

    init(_ type: OwnType, _ row: MemoryRow, _ locale: Locale) {
        func said(_ bytes: [UInt8]) -> (text: String, why: String?) {
            do throws(OwnTypeMiss) { return (try type.text(bytes, locale: locale), nil) } catch { return (KeptTableWords.noNumber, OwnTypeWords.miss(error)) }
        }
        let was = said(row.old), now = row.now.map(said)
        (self.type, old, whyNotOld, self.now, whyNotNow) = (type, was.text, was.why, now?.text, now?.why)
    }
}

/// #3447: what a result says beside its values, and what becomes of it in the kept list.
struct ProcessLabMore: Equatable, Sendable {
    /// Of all number types at once: what it can be.
    var types: ScanTypes?
    /// Of a run of bits.
    var bit: Int?
    var parts: [ProcessLabPart] = []
    var own: ProcessLabOwnValue?
    /// #3590: of a text or a pattern of bytes: the row it becomes. nil there: a row cannot be so long.
    var found: KeptKind?

    /// Beside the values: "4, 1, 2 bytes", "bit 3", "3 values".
    var words: String {
        if let types { return ScanWords.fits(types) }
        if let bit { return ScanWords.bit(bit) }
        return parts.isEmpty ? "" : parts.count == 1 ? "1 value" : "\(parts.count) values"
    }

    /// The type a result of all types is kept as: the likeliest, or the chosen one where it fits.
    func type(_ chosen: ValueType?) -> ValueType? {
        guard let types else { return nil }
        guard let chosen else { return types.likeliest }
        return types.types.contains(chosen) ? chosen : nil
    }
}

extension KeptKind {
    /// #3590: what was searched for, as long as it was typed (gaps of a pattern count) and in the form it was found in. What stands
    /// behind it does not belong to it, so no zero ends it.
    init?(found row: MemoryRow, _ subject: ScanSubject) {
        guard let length = KeptLength(row.old.count) else { return nil }
        switch subject {
        case .text:
            guard let form = row.form else { return nil }
            self = .text(form, length, isEnded: false)
        case .bytes: self = .bytes(length)
        case .number, .allNumbers, .bits, .together: return nil
        }
    }
}

extension ProcessLabMore {
    /// The values of `row` and what it says of them; the texts of the whole result are made of these.
    init(_ row: MemoryRow, _ sought: ScanSought?, hex: Bool, locale: Locale) {
        own = sought?.own.map { ProcessLabOwnValue($0, row, locale) }
        switch row.detail {
        case .types(let types)?: self.types = types
        case .bit(let bit)?: self.bit = bit
        case .parts(let list)?:
            var from = 0
            for (index, part) in list.enumerated() {
                guard part.count > 0, part.distance >= 0, part.count <= row.old.count - from else { break }
                let place = from..<from + part.count, kind = sought?.count == list.count ? sought?.kind(index, size: part.count) : nil
                from += part.count
                let old = Array(row.old[place]), now = row.now.flatMap { $0.count == row.old.count ? Array($0[place]) : nil }
                func text(_ bytes: [UInt8]) -> String {
                    let one = kind ?? KeptLength(bytes.count).map(KeptKind.bytes)
                    return one.flatMap { KeptValue.text(bytes, kind: $0, show: hex && $0.isNumber && KeptShow.hex.fits($0) ? .hex : .usual, locale: locale) }.map { ProcessText.shown($0) } ?? ""
                }
                parts.append(ProcessLabPart(at: row.address &+ UInt64(part.distance), old: text(old), now: now.map(text) ?? ProcessLabHit.unreadable,
                                            canBeRead: now != nil, hasChanged: now != nil && now != old, kind: kind))
            }
        case nil: break
        }
    }

    /// All of `bytes` in one line; nil: as before.
    func text(_ bytes: [UInt8], isOld: Bool, _ sought: ScanSought?) -> String? {
        if let own { return isOld ? own.old : own.now }
        if let bit, let sought, sought.bits > 0 { return ScanSought.bits(bytes, from: bit, count: sought.bits) }
        return parts.isEmpty ? nil : parts.map { isOld ? $0.old : $0.now }.joined(separator: "; ")
    }

    /// Whether what was searched for is another now: the bytes hold more than that.
    func hasChanged(_ old: [UInt8], _ now: [UInt8], _ sought: ScanSought?) -> Bool {
        if let bit, let sought, sought.bits > 0 { return ScanSought.bits(old, from: bit, count: sought.bits) != ScanSought.bits(now, from: bit, count: sought.bits) }
        if let size = types?.likeliest?.size { return old.prefix(size) != now.prefix(size) }
        return old != now
    }
}

// Values of another program.
extension ProcessLabPart: SizesOnly { var sizes: String { "\(old.count) characters, now \(now.count)" } }
extension ProcessLabOwnValue: SizesOnly { var sizes: String { "\(old.count) characters, now \(now?.count ?? 0)" } }
extension ProcessLabMore: SizesOnly { var sizes: String { "\(parts.count) parts" } }

// MARK: - into the kept list

extension ProcessLabModel {
    /// Rows that one result takes: several values are a group.
    func rowsOfOne(_ tab: ProcessLabTab) -> Int { tab.subject == .together ? 1 + (tab.sought?.count ?? 0) : 1 }

    /// Why none of some results became a row.
    func whyNone(_ tab: ProcessLabTab) -> String {
        guard tab.subject == .text || tab.subject == .bytes else { return "None was kept: another type is at these places now." }
        return "None was kept: a row of the list has \(KeptLength.limit.formatted(.number.locale(session.locale))) bytes at most, and this is longer."
    }

    /// One result as rows of the kept list; nil: the chosen type does not fit at its place.
    func lines(_ hit: ProcessLabHit, as chosen: ValueType?, isHex: Bool, in tab: ProcessLabTab) -> [KeptLine]? {
        func row(_ at: UInt64, _ kind: KeptKind, depth: Int = 0) -> KeptLine {
            let data = KeptData(place: libraries?.place(of: at) ?? .address(at), kind: kind, show: isHex && kind.isNumber ? .hex : .usual)
            return KeptLine(depth: depth, content: KeptContent(data: data))
        }
        switch tab.subject {
        case .number(let kind): return [row(hit.at, hit.more.own.map { .ownType($0.type) } ?? .number(kind))]
        case .allNumbers: return hit.more.type(chosen).map { [row(hit.at, .number($0))] }
        case .together:
            let rows = hit.more.parts.compactMap { part in part.kind.map { row(part.at, $0, depth: 1) } }
            // All of its values or none.
            guard !rows.isEmpty, rows.count == hit.more.parts.count else { return nil }
            return [KeptLine(depth: 0, content: KeptContent(data: nil))] + rows
        case .bits:
            guard let first = hit.more.bit, let bits = KeptBits(first: first, count: tab.sought?.bits ?? 0) else { return nil }
            return [row(hit.at, .bits(bits))]
        case .text, .bytes: return hit.more.found.map { [row(hit.at, $0)] }
        }
    }

    /// Those that fit at the places of all these results, the likeliest of the first one before the others.
    static func types(_ hits: [ProcessLabHit]) -> [ValueType] {
        guard let first = hits.first?.more.types else { return [] }
        return ScanTypes.likely.filter { type in first.types.contains(type) && hits.allSatisfy { $0.more.types?.types.contains(type) == true } }
    }
}

// MARK: - results that are open

/// #3447: which row of the table is which result, when some show their values below them.
struct ProcessLabOpened: Equatable {
    /// In their order.
    private(set) var hits: [Int] = []
    /// Values of each.
    var each = 0
    static let most = 200

    var more: Int { hits.count * each }

    func spot(_ row: Int) -> (hit: Int, part: Int?) {
        var shift = 0
        for hit in hits {
            if row <= hit + shift { break }
            if row <= hit + shift + each { return (hit, row - hit - shift - 1) }
            shift += each
        }
        return (row - shift, nil)
    }
    func row(_ hit: Int) -> Int { hit + hits.prefix { $0 < hit }.count * each }
    func results(_ rows: IndexSet) -> IndexSet { hits.isEmpty ? rows : IndexSet(rows.map { spot($0).hit }) }

    /// false: nothing is different.
    mutating func set(_ hit: Int, _ isOpen: Bool) -> Bool {
        let at = hits.firstIndex(of: hit)
        guard isOpen == (at == nil) else { return false }
        if let at { hits.remove(at: at) } else {
            guard each > 0, hits.count < Self.most else { return false }
            hits.insert(hit, at: hits.firstIndex { $0 > hit } ?? hits.count)
        }
        return true
    }
}
