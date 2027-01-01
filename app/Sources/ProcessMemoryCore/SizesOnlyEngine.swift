// #3410: the engine's scan and structure values, written out as kinds, counts and lengths (SizesOnly). The lists, the files
// and the program's names are in SizesOnlyEngineLists.swift.

// The scan.

extension ScanRule: SizesOnly {
    public var sizes: String { "\(kind.rawValue), \(type.rawValue), \([first, second].compactMap { $0 }.count) values, \(patterns.count) patterns" + (formula.map { ", \($0.steps.count) steps" } ?? "") }
}
extension ScanFormula: SizesOnly { public var sizes: String { "\(type.rawValue), \(steps.count) steps, \(numbers.count) numbers" } }
extension ScanOrder: SizesOnly {
    public var sizes: String {
        switch self {
        case .first(_, let rule, _, _): "first, \(rule.sizes)"
        case .next(_, let rule, _, _, _, _): "next, \(rule.sizes)"
        case .cancel: "cancel"
        case .undo: "undo"
        case .forget: "forget"
        }
    }
}
extension ScanEvent: SizesOnly {
    public var sizes: String {
        switch self {
        case .value(let text): "value, \(text.count) characters"
        case .secondValue(let text): "second value, \(text.count) characters"
        case .start(let text): "start, \(text.count) characters"
        case .end(let text): "end, \(text.count) characters"
        case .ending(let text): "ending, \(text.count) characters"
        case .bitCount(let text): "bits, \(text.count) characters"
        case .row(let edit): "row, \(edit.sizes)"
        case .stretch(let text): "stretch, \(text.count) characters"
        case .spacing(let text): "spacing, \(text.count) characters"
        case .finished(_, .done(let found)): "finished, \(found) found"
        default: "another event"
        }
    }
}
extension ScanFields: SizesOnly {
    public var sizes: String { "\(rule.rawValue), \(typed.count) characters and \(secondValue.count)" }
}
extension ScanTable: SizesOnly { public var sizes: String { "\(rows.count) rows, \(line.count) characters" } }
extension ScanTableRow: SizesOnly { public var sizes: String { "\(kind), \(text.count) characters" } }
extension ScanTableEdit: SizesOnly {
    public var sizes: String {
        switch self {
        case .add: "add"
        case .remove: "remove"
        case .kind(_, let kind): "\(kind)"
        case .text(_, let text): "\(text.count) characters"
        }
    }
}
extension ScanSought: SizesOnly { public var sizes: String { "\(bits) bits, \(count) values" } }
extension ScanPanel: SizesOnly { public var sizes: String { "found \(found ?? 0), \(fields.sizes)" } }
extension ScanCompared: SizesOnly { public var sizes: String { "\(kept.count) kept" } }
extension ScanKept: SizesOnly { public var sizes: String { "number \(number), \(rule.rawValue)" } }
extension ScanSearch: SizesOnly { public var sizes: String { "number \(number), \(runs) runs" } }
extension ScanPanel.Kept: SizesOnly { public var sizes: String { "found \(held.found), \(fields.sizes)" } }
extension ScanNote: SizesOnly { public var sizes: String { "\(text.count) characters" } }
extension ScanLook: SizesOnly { public var sizes: String { "\(title.count) characters, \(isOn ? "on" : "off")" } }
extension ScanArea: SizesOnly { public var sizes: String { "a range" + (ending == nil ? "" : " with an ending") } }
extension ScanShare: SizesOnly { public var sizes: String { "\(high == nil ? 1 : 2) parts" } }
extension ScanShare.Part: SizesOnly { public var sizes: String { "a part" } }
extension ScanBits: SizesOnly { public var sizes: String { "\(count) bits" } }
extension ScanTogether: SizesOnly { public var sizes: String { "\(values.count) values in \(stretch) bytes" } }
extension ScanTogether.Value: SizesOnly { public var sizes: String { what.sizes } }
extension ScanTogether.What: SizesOnly {
    public var sizes: String {
        switch self {
        case .number(let kind, let text): "\(kind), \(text.count) characters"
        case .range(let kind, let low, let high): "\(kind), \(low.count) characters and \(high.count)"
        case .any(let kind): "any \(kind)"
        case .same(let kind, _): "the same \(kind)"
        case .text(let text, let form, _): "text, \(form.rawValue), \(text.count) characters"
        case .bytes(let text): "bytes, \(text.count) characters"
        case .gap: "a gap"
        }
    }
}
extension ScanTogether.Test: SizesOnly { public var sizes: String { "a test" } }
extension ScanTogether.Part: SizesOnly { public var sizes: String { "\(size) bytes" } }
extension TogetherHits: SizesOnly { public var sizes: String { "\(places.count) places, \(values.count) bytes" } }
extension ScanPlace: SizesOnly { public var sizes: String { "\(bytes.count) bytes" + (form.map { ", \($0.rawValue)" } ?? "") } }
extension ScanPattern: SizesOnly { public var sizes: String { "\(count) bytes" } }
extension ScanBlock: SizesOnly { public var sizes: String { "\(starts) starts, \(length) bytes, \(form.sizes)" } }
extension ScanBlock.Form: SizesOnly {
    public var sizes: String {
        switch self {
        case .sparse(let offsets, let values): "sparse, \(offsets.count) places, \(values.count) bytes"
        case .dense(let hits, let old): "dense, \(hits.count) places, \(old.length) bytes"
        case .typed(let offsets, _, let values): "sparse, \(offsets.count) places, \(values.count) bytes"
        case .typedDense(let places, let groups, let old): "dense, \(places.count) places, \(groups.count) kinds, \(old.length) bytes"
        case .together(let hits): hits.sizes
        }
    }
}
extension ScanResult: SizesOnly { public var sizes: String { "\(count) found, \(blocks.count) blocks" } }
extension ScanSession: SizesOnly { public var sizes: String { "found \(result?.count ?? 0)" } }
extension ScanShelf: SizesOnly { public var sizes: String { "\(numbers.count) kept" } }
extension ScanWork: SizesOnly { public var sizes: String { "\(isFirst ? "first" : "next"), \(rule.sizes)" } }
extension ScanWork.Piece: SizesOnly { public var sizes: String { "\(length) bytes" } }
extension SeenBytes: SizesOnly { public var sizes: String { "\(bytes.count) bytes" } }
extension SeenBytes.Byte: SizesOnly { public var sizes: String { "one byte" } }

// What was typed.

extension TypedValue: SizesOnly { public var sizes: String { "\(type.rawValue)" } }
extension TypedValue.Finds: SizesOnly { public var sizes: String { "\(lowText.count) characters and \(highText.count)" } }
extension TypedValue.Number: SizesOnly {
    public var sizes: String { if case .whole = self { "whole" } else { "decimal" } }
}
extension Amount: SizesOnly { public var sizes: String { "an amount" } }
extension PatternRefusal: SizesOnly {
    public var sizes: String {
        switch self {
        case .empty: "empty"
        case .tooLong(let limit): "longer than \(limit)"
        case .notHex: "not hex"
        case .notBit: "no bit"
        case .halfByte: "half a byte"
        case .onlyGaps: "only gaps"
        }
    }
}
extension ValueFault: SizesOnly {
    public var sizes: String {
        switch self {
        case .number(let why): "number, \(why)"
        case .percent(let why): "percent, \(why)"
        case .pattern(let why): "pattern, \(why.sizes)"
        case .bits(.number(let why)): "bits, \(why)"
        case .bits: "bits, another count"
        case .together: "several values"
        case .formula: "a formula"
        case .own: "a type of one's own"
        }
    }
}

// Structures.

extension StructureField: SizesOnly { public var sizes: String { "name of \(name.count) characters" } }
extension StructureEdit: SizesOnly { public var sizes: String { "name of \(name?.count ?? 0) characters" } }
extension StructureColumn: SizesOnly { public var sizes: String { Self.pieces(pieces) } }
extension StructureCells: SizesOnly { public var sizes: String { "\(columns.count) columns" } }
extension StructureChange: SizesOnly { public var sizes: String { "\(before.count) bytes, \(times) times" } }
extension StructureWatch: SizesOnly { public var sizes: String { "\(rowCount) rows, \(kept) kept" } }
extension StructureJudge: SizesOnly { public var sizes: String { "\(answers.count) rows" } }
extension StructureSample: SizesOnly { public var sizes: String { "\(bytes.count) bytes, \(missing.count) missing" } }
extension StructureGuess: SizesOnly { public var sizes: String { "\(filled) filled, \(empty) empty of \(objects)" } }
extension StructureList: SizesOnly { public var sizes: String { model.sizes } }
extension StructureModel: SizesOnly { public var sizes: String { "\(heads.count) structures, \(items.count) fields" } }
extension StructureModel.Head: SizesOnly { public var sizes: String { "name of \(name.count) characters" } }
extension StructureModel.Item: SizesOnly { public var sizes: String { field.sizes } }
extension StructureModel.Change: SizesOnly { public var sizes: String { "a change" } }
extension StructureModel.Changes: SizesOnly { public var sizes: String { "\(heads.count) structures, \(fields.count) fields" } }
extension StructureRow: SizesOnly { public var sizes: String { "depth \(depth), \(size) bytes" } }
extension StructurePage: SizesOnly { public var sizes: String { "\(spots.count) spots" } }
extension StructurePath: SizesOnly { public var sizes: String { "\(pointers.count) pointers" } }
extension StructureSaved: SizesOnly { public var sizes: String { "\(structures.count) structures" } }
extension StructureSaved.Structure: SizesOnly { public var sizes: String { "\(fields.count) fields" } }
extension StructureSaved.Field: SizesOnly { public var sizes: String { "name of \(name?.count ?? 0) characters" } }
