/// #3401: a value that carries what was searched for, or bytes of another program. Whatever writes it out (a text, a
/// debugger, a failed row of a test) sees its kind and sizes, never what it holds. `customMirror` counts too: a debugger
/// and the standard library walk it instead of the fields.
public protocol SizesOnly: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Kind and sizes. No text, no byte, no address.
    var sizes: String { get }
}

extension SizesOnly {
    public var description: String { "\(Self.self)(\(sizes))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["sizes": sizes]) }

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
extension ProgramModulePage: SizesOnly { package var sizes: String { "\(files.count) of \(count) files" } }
extension ProgramModuleReader: SizesOnly { package var sizes: String { "a program" } }
extension ProgramModuleReader.List: SizesOnly { package var sizes: String { "\(files.count) files" } }
extension MemoryRow: SizesOnly { package var sizes: String { Self.hit(old, now, form) } }

extension MemoryAsk: SizesOnly {
    package var sizes: String {
        switch self {
        case .first(let search, _, _): "first, \(search.sizes)"
        case .next(let search, _): "next, \(search.sizes)"
        case .undo: "undo"
        case .forget: "forget"
        case .drop(let set): "drop, \(set)"
        case .rows(let from, let count, _, _): "rows, \(count) from \(from)"
        case .values(let spots): "values, \(spots.count) spots"
        case .askToChange: "askToChange"
        case .takeBack: "takeBack"
        case .change(let list): "change, \(list.count) values"
        case .hold(let rows): "hold, \(rows.count) rows"
        case .letGo(let ids): "letGo, \(ids.count) rows"
        case .modulesStamp: "modulesStamp"
        case .modules(let from): "modules from \(from)"
        case .regions(_, let from): "regions from \(from)"
        case .pause: "pause"
        case .goOn: "goOn"
        case .makeMap(let wish): "makeMap, step \(wish.step)"
        case .findPaths(let wish, let starts): "findPaths, depth \(wish.settings.depth)" + (starts.isEmpty ? "" : ", \(starts.count) starts")
        case .checkPaths: "checkPaths"
        case .goOnPaths(let starts): "goOnPaths" + (starts.isEmpty ? "" : ", \(starts.count) starts")
        case .answerPaths(let number, let goOn): "answerPaths, \(number), \(goOn)"
        case .paths(let from, let count, let bytes): "paths, \(count) from \(from), \(bytes) bytes each"
        case .findTexts(let wish): "findTexts, \(wish.sizes)"
        case .stopTexts(let keeps): "stopTexts, \(keeps)"
        case .texts(let number, let from, let count): "texts, number \(number), \(count) from \(from)"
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
        case .modulesStamp: "modulesStamp"
        case .modules(let page): "modules, \(page.sizes)"
        case .changing: "changing"
        case .regions(let map, let bytes, let count): "\(map.regions.count) of \(count) regions, \(bytes) bytes"
        case .paused(let isPaused): "paused, \(isPaused)"
        case .heard: "heard"
        case .paths(let page): "paths, \(page.rows.count) of \(page.count)"
        case .texts(let page): "texts, \(page.sizes)"
        case .startTaken(let isOtherBuild): "startTaken, \(isOtherBuild)"
        case .pathsTaken(let count, let depth, let isOtherBuild): "pathsTaken, \(count), depth \(depth), \(isOtherBuild)"
        }
    }
}
