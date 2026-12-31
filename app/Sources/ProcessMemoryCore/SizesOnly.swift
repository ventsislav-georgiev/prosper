/// #3401: a value that carries what was searched for, or bytes of another program. Whatever writes it out (a text, a
/// debugger, a failed row of a test) sees its kind and sizes, never what it holds. `customMirror` counts too: a debugger
/// and the standard library walk it instead of the fields.
package protocol SizesOnly: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Kind and sizes. No text, no byte, no address.
    var sizes: String { get }
}

extension SizesOnly {
    package var description: String { "\(Self.self)(\(sizes))" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["sizes": sizes]) }

    /// "exact, int32, 5 characters", and the second text where there is one.
    package static func typed(_ rule: RuleKind, _ what: String, _ first: String, _ second: String) -> String {
        "\(rule.rawValue), \(what), \(first.count) characters" + (second.isEmpty ? "" : " and \(second.count)")
    }
    /// "4 bytes, now 4".
    package static func hit(_ old: [UInt8], _ now: [UInt8]?, _ form: TextForm?) -> String {
        "\(old.count) bytes, " + (now.map { "now \($0.count)" } ?? "gone") + (form.map { ", \($0.rawValue)" } ?? "")
    }
    /// "3 pieces, 12 bytes".
    package static func pieces(_ pieces: [[UInt8]?]) -> String { "\(pieces.count) pieces, \(pieces.reduce(0) { $0 + ($1?.count ?? 0) }) bytes" }
}

extension MemorySearch: SizesOnly {
    package var sizes: String {
        let what = if case .number(let type) = rule.subject { type.rawValue } else { "\(rule.subject)" }
        return Self.typed(rule.kind, what, first, second)
    }
}

extension MemorySpot: SizesOnly { package var sizes: String { "\(count) bytes" } }
extension MemoryRow: SizesOnly { package var sizes: String { Self.hit(old, now, form) } }

extension MemoryAsk: SizesOnly {
    package var sizes: String {
        switch self {
        case .first(let search): "first, \(search.sizes)"
        case .next(let search): "next, \(search.sizes)"
        case .undo: "undo"
        case .forget: "forget"
        case .rows(let from, let count): "rows, \(count) from \(from)"
        case .values(let spots): "values, \(spots.count) spots"
        case .askToChange: "askToChange"
        case .takeBack: "takeBack"
        case .change(let list): "change, \(list.count) values"
        case .hold(let rows): "hold, \(rows.count) rows"
        case .letGo(let ids): "letGo, \(ids.count) rows"
        }
    }
}

extension MemoryAnswer: SizesOnly {
    package var sizes: String {
        switch self {
        case .started: "started"
        case .undone(let found): "undone, \(found) found"
        case .forgotten: "forgotten"
        case .rows(let rows): "rows, \(rows.count)"
        case .values(let values): "values, \(Self.pieces(values))"
        case .asking: "asking"
        case .takenBack: "takenBack"
        case .changed(let list): "changed, \(list.count) answers"
        case .holding(let count): "holding, \(count) rows"
        }
    }
}
