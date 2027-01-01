import Foundation

// #3410: the lists, the files read and written, the typed addresses and what is read of the program, written out as kinds,
// counts and lengths (SizesOnly).

// Typed addresses.

extension AddressToken: SizesOnly { public var sizes: String { "\(range.count) characters" } }
extension AddressToken.Kind: SizesOnly { public var sizes: String { "a word" } }
extension AddressLexer: SizesOnly { public var sizes: String { "\(tokens.count) words" } }
extension AddressParser: SizesOnly { public var sizes: String { "\(steps) steps" } }
extension AddressPointer: SizesOnly { public var sizes: String { "a pointer" } }
extension AddressRegister: SizesOnly { public var sizes: String { "a register" } }
extension AddressStop: SizesOnly { public var sizes: String { "stopped" } }
extension AddressWork: SizesOnly { public var sizes: String { "\(taken.count) fixes" } }
extension PlaceDistance: SizesOnly { public var sizes: String { "a distance" } }
extension KeptPlace: SizesOnly { public var sizes: String { "a place" } }
extension KeptPlace.Base: SizesOnly { public var sizes: String { "a base" } }
extension PlaceWord: SizesOnly { public var sizes: String { "a word" } }
extension PlaceEntry: SizesOnly { public var sizes: String { "name of \(name.count) characters, \(size) bytes" } }
extension PlaceLibrary: SizesOnly { public var sizes: String { "a library" } }
extension PlaceState: SizesOnly {
    public var sizes: String { if case .at = self { "found" } else { "nowhere" } }
}
extension PlaceRead: SizesOnly { public var sizes: String { "quoted \(quoted?.count ?? 0) characters" } }
extension PlaceReader: SizesOnly { public var sizes: String { "a reader" } }

// These two say what a person reads: the words stay, only the fields are hidden.
extension PlaceLibraries: CustomReflectable { public var customMirror: Mirror { Mirror(self, children: ["sizes": description]) } }
extension PlaceRefusal: CustomReflectable { public var customMirror: Mirror { Mirror(self, children: ["sizes": "at \(range.count) characters"]) } }

// The kept list: the person's own, with the program's values in it.

extension KeptShift: SizesOnly { public var sizes: String { "\(rows.count) rows, \(lost) lost" } }
extension KeptShift.Row: SizesOnly { public var sizes: String { "\(old.count) characters, now \(new.count)" } }
extension KeptState: SizesOnly {
    public var sizes: String { if case .bytes(let bytes) = self { "\(bytes.count) bytes" } else { "no bytes" } }
}
extension KeptReads.Row: SizesOnly { public var sizes: String { "piece \(piece)" } }
extension KeptWrite: SizesOnly { public var sizes: String { "\(bytes.count) bytes, seen \(seen?.count ?? 0)" } }
extension KeptPlan: SizesOnly { public var sizes: String { "\(writes.count) writes, \(missed.count) missed" } }
extension KeptAnswer: SizesOnly {
    public var sizes: String { if case .done(let old) = self { "done, \(old.count) bytes" } else { "not done" } }
}
extension KeptUndo: SizesOnly {
    public var sizes: String { if case .write(let plan) = self { "write, \(plan.sizes)" } else { "no write" } }
}
extension KeptList: SizesOnly { public var sizes: String { "\(count) rows" } }
extension KeptPath: SizesOnly { public var sizes: String { "\(steps.count) steps" } }
extension KeptPaths.Item: SizesOnly { public var sizes: String { path.sizes } }
extension KeptFollowed: SizesOnly { public var sizes: String { "a way" } }
extension KeptFound: SizesOnly { public var sizes: String { path.sizes } }
extension KeptFollowing: SizesOnly { public var sizes: String { "\(paths.items.count) ways, \(pieces.count) to read" } }
extension KeptFollowRound: SizesOnly { public var sizes: String { "\(passes) times" } }
extension KeptWay: SizesOnly { public var sizes: String { "\(parts.count) rows" } }
extension KeptWay.Part: SizesOnly { public var sizes: String { "\(path?.steps.count ?? 0) steps" } }
extension KeptChoice: SizesOnly { public var sizes: String { "\(value.count) characters, name of \(name.count)" } }
extension KeptLine: SizesOnly { public var sizes: String { "depth \(depth), \(content.sizes)" } }
extension KeptData: SizesOnly { public var sizes: String { "\(choices.count) choices" } }
extension KeptContent: SizesOnly { public var sizes: String { "name of \(name.count) characters" } }
extension KeptTree: SizesOnly { public var sizes: String { "\(items.count) rows" } }
extension KeptTree.Item: SizesOnly { public var sizes: String { "\(children.count) children, \(content.sizes)" } }
extension KeptTree.Change: SizesOnly { public var sizes: String { "a change" } }
extension KeptTree.Changes: SizesOnly { public var sizes: String { "\(items.count) changes" } }
extension KeptValue.Number: SizesOnly {
    public var sizes: String { if case .whole = self { "whole" } else { "decimal" } }
}
extension KeptMerge: SizesOnly { public var sizes: String { "\(added) added, \(same) same, \(other) other" } }
extension KeptMerge.Adding: SizesOnly { public var sizes: String { "\(lines.count) rows" } }
extension KeptMerge.Meeting: SizesOnly { public var sizes: String { "one row" } }
extension KeptFile: SizesOnly { public var sizes: String { "\(lines.count) rows, \(values.count) values" } }
extension KeptFileProgram: SizesOnly { public var sizes: String { "name of \(name.count) characters" } }
extension KeptFrame: SizesOnly { public var sizes: String { "\(extra.fields.count) more fields" } }
extension KeptExtra: SizesOnly { public var sizes: String { "\(fields.count) fields" } }
extension KeptJSON: SizesOnly { public var sizes: String { "a JSON value" } }
extension KeptJSONReader: SizesOnly { public var sizes: String { "a reader" } }
extension KeptJSONWriter: SizesOnly { public var sizes: String { "\(out.count) bytes" } }

// Another tool's list.

extension ForeignKind: SizesOnly { public var sizes: String { "a kind" } }
extension ForeignPlace: SizesOnly { public var sizes: String { "a place" } }
extension ForeignRow: SizesOnly { public var sizes: String { "depth \(depth), name of \(name.count) characters" } }
extension ForeignText: SizesOnly { public var sizes: String { "\(text.count) characters" } }
extension ForeignKeys: SizesOnly { public var sizes: String { "\(keys.count) keys" } }
extension ForeignSummary: SizesOnly { public var sizes: String { "\(rows) rows, \(unknown.count) unknown" } }
extension ForeignSummary.Unknown: SizesOnly { public var sizes: String { "\(count) of a name of \(name.count) characters" } }
extension ForeignList: SizesOnly { public var sizes: String { "\(rows.count) rows, \(scripts.count) scripts" } }
extension ForeignListReader: SizesOnly { public var sizes: String { "a reader" } }
extension ForeignXML: SizesOnly { public var sizes: String { "\(text.count) bytes" } }
extension ForeignXML.Tag: SizesOnly { public var sizes: String { "\(attributes.count) attributes" } }
extension ForeignXML.Piece: SizesOnly { public var sizes: String { "a part" } }

// The program read: values, bytes, paths and the names in its files.

extension ProgramIdentity: SizesOnly { public var sizes: String { "path of \(path.count) characters" } }
extension WriteAnswer: SizesOnly {
    public var sizes: String {
        switch self {
        case .written(let old): "written, \(old.count) bytes"
        case .changed(let now, _): "changed, \(now.count) bytes"
        case .notWritable: "not writable"
        case .notConfirmed: "not confirmed"
        case .gone: "gone"
        }
    }
}
extension ImageReader: SizesOnly { public var sizes: String { "a reader" } }
extension ImageNameReader: SizesOnly { public var sizes: String { "\(entries.count) names, \(block.count) bytes" } }
extension ProgramNames: SizesOnly { public var sizes: String { "\(bytes) bytes" } }
extension ProgramNames.Slot: SizesOnly { public var sizes: String { "\(bytes) bytes" } }
extension ProgramExportsSource: SizesOnly { public var sizes: String { "a source" } }
extension ProgramAnswer: SizesOnly { public var sizes: String { "\(loaded) loaded, \(missing) missing" } }
extension PointerKey: SizesOnly { public var sizes: String { "a pair" } }
extension PointerMapBytes: SizesOnly { public var sizes: String { "\(bytes.count) bytes" } }
extension PointerMapTables: SizesOnly { public var sizes: String { "\(libraries.count) libraries, \(names.count) names" } }
extension PointerResultsHead: SizesOnly { public var sizes: String { "\(count) paths" } }
extension PointerResultsTables: SizesOnly { public var sizes: String { "\(libraries.count) libraries" } }
extension PointerSearchStep: SizesOnly { public var sizes: String { "\(taken) of \(count)" } }
