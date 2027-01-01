import Foundation

/// The texts for a list of another program. None but the names of unknown parts comes from the file.
public enum ForeignListWords {
    /// Why it was not read; put what was tried in front.
    public static func fault(_ fault: ForeignListFault, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        let why = switch fault.reason {
        case .notReadable: "This is no list that can be read here. Protected and packed ones are not opened."
        case .notAList: "This is no list of another program that is known here."
        case .encoding: "The text is not in UTF-8 or UTF-16."
        case .declares: "The file brings definitions of its own. Such a file is not opened."
        case .damaged: "The file is damaged or not complete."
        case .twice: "The same thing is said twice."
        case .afterEnd: "There is something behind the end of the list."
        case .tooLarge(let limit): "The file is larger than \(number(limit / 1_000_000)) MB."
        case .nested(let limit): "More than \(number(limit)) parts lie one inside the other."
        case .tooManyParts(let limit): "There are more than \(number(limit)) parts."
        case .tooManyAttributes(let limit): "One part has more than \(number(limit)) properties."
        case .tooLong(let limit): "One text is longer than \(number(limit)) bytes."
        case .tooManyRows(let limit): "The list has more than \(number(limit)) rows."
        case .tooDeep(let limit): "Rows are nested more than \(number(limit)) deep."
        }
        return fault.line.map { "Line \(number($0)): \(why)" } ?? why
    }

    /// At a row that comes without a value, or with one that has to be looked at.
    public static func mark(_ mark: ForeignMark) -> String {
        switch mark {
        case .holdsScript: "Holds script, was not run."
        case .noAddress: "Has no address."
        case .pointer: "Is reached through more pointers than the list can hold."
        case .text: "Is a text of a length or an encoding that the list cannot hold."
        case .bytes: "Is a row of bytes of a length that the list cannot hold."
        case .bits: "Is a part of a byte, without saying rightly which bits it has."
        case .address: "Is an address of something else, which the list cannot hold."
        case .custom: "Has a type that is made by a script."
        case .every: "Has no type of its own."
        case .grouped: "Is several values in one."
        case .script: "Is a script, was not run."
        case .unknown: "Has a type that is not known here."
        case .whichBits: "Check which bits are meant before you change them."
        }
    }

    /// One line for each thing that was counted, the rows first.
    public static func lines(_ summary: ForeignSummary, locale: Locale) -> [String] {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        var lines = ["Rows: \(number(summary.rows))", "Groups: \(number(summary.groups))", "Rows with address and type: \(number(summary.whole))"]
        for mark in ForeignMark.allCases { if let count = summary.marks[mark] { lines.append("\(number(count)) × \(self.mark(mark))") } }
        for part in ForeignPart.allCases { if let count = summary.parts[part] { lines.append("\(self.part(part)): \(number(count))") } }
        lines += summary.unknown.map { "Unknown part \(KeptText.quoted($0.name)): \(number($0.count))" }
        if summary.moreUnknown > 0 { lines.append("Other unknown parts: \(number(summary.moreUnknown))") }
        if summary.isNewer { lines.append("The list was made by a newer version than the one known here.") }
        return lines
    }

    private static func part(_ part: ForeignPart) -> String {
        switch part {
        case .script: "Scripts of rows, only to look at"
        case .tableScript: "Scripts of the list, only to look at"
        case .form: "Windows, not opened"
        case .file: "Files inside, not unpacked"
        case .signature: "Signatures, not checked"
        case .code: "Places in code, left out"
        case .ownName: "Own names for addresses, left out"
        case .structure: "Structures, left out"
        case .comment: "Comments in code, left out"
        case .keys: "Keys, only to look at"
        case .sound: "Sounds, left out"
        case .savedValue: "Saved values, left out"
        case .option: "Options of rows, left out"
        case .choice: "Names for values, left out"
        }
    }
}
