import Foundation

/// #3508: what goes from a row to the rows below it. All of it is off at first. Each level has its own: a row in between without the
/// option is reached and ends the way down.
public struct KeptBelow: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let holds = KeptBelow(rawValue: 1), letsGo = KeptBelow(rawValue: 2), changes = KeptBelow(rawValue: 4), hides = KeptBelow(rawValue: 8)
    public static let all: [KeptBelow] = [.holds, .letsGo, .changes, .hides]

    /// In a file and in a text: one that is not known here means nothing.
    private static let words: [(word: String, option: KeptBelow)] = [("hold", .holds), ("letgo", .letsGo), ("value", .changes), ("hide", .hides)]
    /// The name of the field, and of the part of a line.
    static let field = "below"

    init(words: [String]) { self = Self.words.reduce(into: []) { if words.contains($1.word) { $0.insert($1.option) } } }
    var words: [String] { Self.words.filter { contains($0.option) }.map(\.word) }

    /// Takes the known words out of a field. What is not known here stays in it, and goes back into the file.
    init(taking fields: inout [String: KeptJSON]) {
        guard case .array(let items)? = fields[Self.field] else {
            self = []
            return
        }
        let known = Set(Self.words.map(\.word))
        self.init(words: items.compactMap { if case .text(let word) = $0 { word } else { nil } })
        let rest = items.filter { if case .text(let word) = $0 { !known.contains(word) } else { true } }
        fields[Self.field] = rest.isEmpty ? nil : .array(rest)
    }

    func put(into fields: inout [String: KeptJSON]) {
        guard !isEmpty else { return }
        let rest: [KeptJSON] = if case .array(let items)? = fields[Self.field] { items } else { [] }
        fields[Self.field] = .array(words.map { .text($0) } + rest)
    }
}

public extension KeptList {
    /// The rows with a value below this one that the option leads to, from the top down. `always`: those right below it also when its own
    /// option is off.
    func rowsBelow(_ id: KeptID, passing option: KeptBelow, always: Bool = false) -> [KeptID] {
        var rows: [KeptID] = []
        func go(_ id: KeptID, _ depth: Int, _ always: Bool) {
            guard depth <= limits.depth, always || self[id]?.below.contains(option) == true else { return }
            for child in children(of: id) {
                if self[child]?.isGroup == false { rows.append(child) }
                go(child, depth + 1, false)
            }
        }
        go(id, 1, always)
        return rows
    }

    /// The same for several, each once, without these themselves.
    func rowsBelow(_ ids: Set<KeptID>, passing option: KeptBelow) -> [KeptID] {
        guard ids.contains(where: { self[$0]?.below.contains(option) == true }) else { return [] }
        var known = ids
        return tops(of: ids).flatMap { top in
            // A chosen row below another one has its own way down.
            lines(below: top).filter(ids.contains).flatMap { rowsBelow($0, passing: option) }
        }.filter { known.insert($0).inserted }
    }

    /// All that have this option, in no order.
    func rows(with option: KeptBelow) -> [KeptID] { tree.items.filter { $0.value.content.below.contains(option) }.map(\.key) }

    private func lines(below top: KeptID) -> [KeptID] { tree.withAllBelow([top]) }
}
