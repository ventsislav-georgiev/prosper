import Foundation

/// The texts of the list. None of the reasons carries a name, an address or a value.
public enum KeptWords {
    /// What the name column shows.
    public static func name(_ row: KeptContent) -> String {
        row.name.isEmpty ? (row.isGroup ? "Group" : "No name") : row.name
    }

    public static func kind(_ kind: ValueType) -> String {
        let size = kind.size == 1 ? "1 byte" : "\(kind.size) bytes"
        if kind.isDecimal { return "Decimal, \(size)" }
        return "Whole number, \(size)" + (kind.wholeLimits?.lowerBound == 0 ? ", never below zero" : "")
    }

    public static func kind(_ kind: KeptKind, locale: Locale) -> String {
        func bytes(_ length: KeptLength) -> String { length.bytes == 1 ? "1 byte" : "\(number(length.bytes, locale)) bytes" }
        return switch kind {
        case .number(let type): self.kind(type)
        case .text(let form, let length, let isEnded):
            "Text, \(form == .utf8 ? "UTF-8" : "UTF-16"), \(bytes(length))" + (isEnded ? ", ended by zero" : "")
        case .bytes(let length): "Row of bytes, \(bytes(length))"
        case .ownType(let type): "\(ScanWords.shown(type.name, max: 40)), own type, \(type.type.size == 1 ? "1 byte" : "\(type.type.size) bytes")"
        case .bits(let bits): "\(bits.count == 1 ? "1 bit" : "\(bits.count) bits"), from bit \(bits.first)"
        }
    }

    /// Nil when there is a value to show.
    public static func state(_ state: KeptState) -> String? {
        switch state {
        case .notRead: "Not read yet."
        case .cannotBeRead: "Cannot be read."
        case .nowhere(let fault): PlaceWords.fault(fault)
        case .bytes: nil
        }
    }

    public static func refusal(_ refusal: KeptRefusal, locale: Locale) -> String {
        switch refusal {
        case .nothingChosen: "No row is selected."
        case .noSuchRow: "That row is no longer in the list."
        case .intoItself: "A row cannot go inside itself."
        case .tooManyRows(let limit): "The list can hold \(number(limit, locale)) rows at most."
        case .tooDeep(let limit): "Rows can be nested \(number(limit, locale)) deep at most."
        case .groupsOnly: "A group has no value of its own."
        case .groupsHaveNoAddress: "A group has no address."
        case .nothingBelow: "No rows are below this one."
        case .previewOutdated: "The rows have changed since. Look at the preview again."
        case .notesTooLong(let limit): "The notes can have \(number(limit, locale)) bytes at most."
        case .tooManyNames(let limit): "There can be \(number(limit, locale)) names at most."
        case .tooManyTypes(let limit): types(limit, locale)
        }
    }

    static func types(_ limit: Int, _ locale: Locale) -> String { "A list can have \(number(limit, locale)) types of your own at most." }

    public static func miss(_ miss: KeptMiss) -> String {
        switch miss {
        case .typed(let refusal): typed(refusal)
        case .dividedByZero: "Nothing can be divided by zero."
        case .leavesRest: "This whole number cannot be divided evenly."
        case .noNumberThere: "The value there now is not a number to calculate with."
        case .notRead: "The value has not been read yet, so there is nothing to calculate with."
        case .cannotBeRead: "The value cannot be read."
        case .group: "A group has no value of its own."
        case .nowhere(let fault): PlaceWords.fault(fault)
        case .moved: "The row is at another address now."
        case .leadsElsewhere: "The pointers lead somewhere else by now. Look at the value and try again."
        case .sameBytes: "Another selected row already changes the same place in memory."
        case .longerThanRow: "This is longer than the row."
        case .brokenText: "The sign \u{FFFD} stands for bytes that are no text. To change them, show the row as bytes."
        case .notHex: "Only hexadecimal digits belong here, two for each byte."
        case .halfByte: "One digit is missing: each byte has two."
        case .notBit: "Only 0 and 1 belong here, one for each bit, the highest first."
        case .bitCount(let count): count == 1 ? "This row has 1 bit: type 0 or 1." : "This row has \(count) bits: type all \(count), the highest first."
        case .refused: "The program did not take the value."
        case .otherValueThere: "The value has changed in the meantime, so it was left alone."
        case .noAnswer: "It is not known whether the value was written."
        case .nothingThere: "This place in memory is gone."
        case .readOnly: "This place in memory can only be read."
        case .stopped: "Changing was stopped before it was written."
        case .notConfirmed: "It was written, but something else is there now."
        case .atLimit: "The value is already at the limit of what this kind can hold."
        case .otherLibrary: "What is loaded at its address now is not what was there when you wrote it."
        case .ownType(let why): OwnTypeWords.miss(why)
        case .notWrittenThere: "Its script could not write it at its new address."
        case .libraryUnknown: "Prosper cannot tell whether the same is loaded there now, so nothing was written."
        }
    }

    /// #3547: why a value is not held any more. It was written while it was held.
    package static func lost(_ why: KeptMiss) -> String { why == .libraryUnknown ? "Prosper cannot tell whether the same is loaded there now." : miss(why) }

    private static func typed(_ refusal: TypedValueRefusal) -> String {
        switch refusal {
        case .empty: "Type a value."
        case .notANumber: "This is not a number."
        case .unfinished: "The number is not finished."
        case .notWhole: "This kind holds whole numbers only."
        case .negative: "This kind holds no numbers below zero. To take 5 away, type +-5."
        case .tooLarge: "The number is outside what this kind can hold."
        case .tooSmall: "The number is too close to zero for this kind."
        case .tooManyDigits: "The number has too many digits."
        }
    }

    /// Under the field for a new value.
    public static let changeHint = "+5, *2 and /2 calculate with each row's own value. -5 sets minus five; to take 5 away, type +-5."

    public static func note(_ note: KeptNote) -> String {
        switch note {
        case .notChanged(let reason): "Not changed. " + miss(reason)
        case .notPutBack(let reason): "Not put back. " + miss(reason)
        }
    }

    public static func report(_ report: KeptReport, locale: Locale) -> String {
        let word = report.way == .undo ? "put back" : "changed"
        if report.changed == report.chosen { return "\(rows(report.changed, locale)) \(word)." }
        return "\(number(report.changed, locale)) of \(number(report.chosen, locale)) \(word)."
    }

    /// Before a delete; `count` from `countToDelete`.
    public static func delete(_ count: Int, locale: Locale) -> String {
        count == 1 ? "1 row will be deleted."
            : "\(rows(count, locale)) will be deleted, including those inside the selected ones."
    }

    /// "Undo Delete 4 Rows"; put "Redo" in front for a redo.
    public static func act(_ act: KeptAct, locale: Locale) -> String {
        let rows = act.rows == 1 ? "Row" : "\(number(act.rows, locale)) Rows"
        return switch act.kind {
        case .add: "Add \(rows)"
        case .delete: "Delete \(rows)"
        case .move: "Move \(rows)"
        case .group: "Group \(rows)"
        case .order: "Sort \(rows)"
        case .name: "Rename \(rows)"
        case .kind: "Change Kind of \(rows)"
        case .hex: "Change Hex of \(rows)"
        case .color: "Change Color of \(rows)"
        case .value: "Change Value of \(rows)"
        case .place: "Change Address of \(rows)"
        case .shift: "Shift \(rows)"
        case .show: "Change Format of \(rows)"
        case .choices: "Change Value Names of \(rows)"
        case .panel: "Change Small Panel for \(rows)"
        case .below: "Change Rows Below of \(rows)"
        case .open: "Open List"
        case .merge: "Merge Lists"
        case .notes: "Change Notes"
        }
    }

    /// What VoiceOver reads for a row: name, value or its state, kind, and what went wrong last.
    public static func spoken(_ id: KeptID, in list: KeptList, locale: Locale) -> String {
        guard let row = list[id] else { return "" }
        guard let data = row.data, let state = list.state(of: id) else {
            let below = rows(list.children(of: id).count, locale)
            return row.name.isEmpty ? "Group, \(below)" : "\(row.name), group, \(below)"
        }
        let read = list.text(of: id, locale: locale).map { text in list.choice(of: id).map { "\($0.name), \(text)" } ?? text }
        let value = read ?? Self.state(state).map { String($0.dropLast()) } ?? list.whyNoText(of: id).map { String($0.dropLast()) } ?? ""
        let text = "\(name(row)), \(value), \(kind(data.kind, locale: locale))"
        let remarks = [row.asksWhichBits ? ForeignListWords.mark(.whichBits) : nil, list.note(of: id).map(note)].compactMap(\.self)
        return remarks.isEmpty ? text : text + ". " + remarks.joined(separator: " ")
    }

    private static func rows(_ count: Int, _ locale: Locale) -> String {
        count == 1 ? "1 row" : "\(number(count, locale)) rows"
    }

    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
