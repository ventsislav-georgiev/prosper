import ProcessMemoryCore

// #3401: what the wire carries, written out as kinds and sizes (SizesOnly). LabMessage needs none of its own: it shows its
// parts, and each part is one of these or has nothing to hide.

extension LabTarget: SizesOnly { package var sizes: String { "path of \(path.count) characters" } }
extension LabOpen: SizesOnly { package var sizes: String { "\(session), \(reach), asker of \(asker.count) characters, \(target.sizes)" } }
extension LabPiece: SizesOnly { package var sizes: String { "\(count) bytes" } }
extension LabRow: SizesOnly { package var sizes: String { Self.hit(old, now, form) } }
extension LabHanded: SizesOnly { package var sizes: String { "a file of \(size) bytes" } }
extension LabRegions: SizesOnly { package var sizes: String { "\(regions.count) of \(count), \(bytes) bytes" } }

extension LabRule: SizesOnly {
    package var sizes: String { Self.typed(kind, subject == .number ? type.rawValue : "\(subject)", first, second) }
}

extension LabCall: SizesOnly {
    package var sizes: String {
        switch self {
        case .regions(_, let from): "regions from \(from)"
        case .readMany(let pieces): "readMany, \(pieces.count) pieces"
        case .scanStart(let rule, let step, _, _, _, _, _): "scanStart, \(rule.sizes), step \(step)"
        case .scanNext(let rule, _, _, _): "scanNext, \(rule.sizes)"
        case .scanUndo: "scanUndo"
        case .forget: "forget"
        case .dropSet(let set): "dropSet, \(set)"
        case .results(let from, let count, _, _): "results, \(count) from \(from)"
        case .askToChange: "askToChange"
        case .takeBack: "takeBack"
        case .change(let list): "change, \(list.count) values"
        case .hold(let rows): "hold, \(rows.count) rows"
        case .letGo(let ids): "letGo, \(ids.count) rows"
        case .modulesStamp: "modulesStamp"
        case .modules(let from): "modules from \(from)"
        case .pause: "pause"
        case .goOn: "goOn"
        case .mapStart(let wish): "mapStart, step \(wish.step)"
        case .pathsStart(let wish, let starts): "pathsStart, depth \(wish.settings.depth)" + (starts.isEmpty ? "" : ", \(starts.count) starts")
        case .pathsAnswer(let number, let goOn): "pathsAnswer, \(number), \(goOn)"
        case .paths(let from, let count, let bytes): "paths, \(count) from \(from), \(bytes) bytes each"
        case .textsStart(let wish): "textsStart, \(wish.sizes)"
        case .textsStop(let keeps): "textsStop, \(keeps)"
        case .texts(let number, let from, let count): "texts, number \(number), \(count) from \(from)"
        case .handMap: "handMap"
        case .handPaths: "handPaths"
        case .pathsGoOn(let starts): "pathsGoOn" + (starts.isEmpty ? "" : ", \(starts.count) starts")
        case .takeStart(let number, _, let handed): "takeStart, \(number), \(handed.sizes)"
        case .takePaths(let handed): "takePaths, \(handed.sizes)"
        case .checkPaths: "checkPaths"
        case .letGoStarts(let restToo): "letGoStarts, \(restToo)"
        }
    }
}

extension LabReply: SizesOnly {
    package var sizes: String {
        switch self {
        case .regions(let regions): "regions, \(regions.sizes)"
        case .pieces(let pieces): Self.pieces(pieces)
        case .started: "started"
        case .undone(let hits): "undone, \(hits.count) hits"
        case .forgotten: "forgotten"
        case .results(let rows): "results, \(rows.count) rows"
        case .asking: "asking"
        case .takenBack: "takenBack"
        case .changed(let list): "changed, \(list.count) answers"
        case .holding(let count): "holding, \(count) rows"
        case .modulesStamp: "modulesStamp"
        case .modules(let page): "modules, \(page.sizes)"
        case .changing: "changing"
        case .paused(let isPaused): "paused, \(isPaused)"
        case .heard: "heard"
        case .paths(let page): "paths, \(page.rows.count) of \(page.count)"
        case .texts(let page): "texts, \(page.sizes)"
        case .handed(let handed): "handed, \(handed.sizes)"
        case .startTaken(let isOtherBuild): "startTaken, \(isOtherBuild)"
        case .pathsTaken(let count, let depth, let isOtherBuild): "pathsTaken, \(count), depth \(depth), \(isOtherBuild)"
        case .refused(let why): "refused, \(why)"
        }
    }
}
