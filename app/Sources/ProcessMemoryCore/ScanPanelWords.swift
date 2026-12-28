import Foundation

/// #3157: every word of the search panel. The code says "scan", a person reads "search".
public enum ScanWords {
    public static func name(_ shape: ValueShape) -> String {
        switch shape {
        case .whole1: "Whole number, 1 byte"
        case .whole2: "Whole number, 2 bytes"
        case .whole4: "Whole number, 4 bytes"
        case .whole8: "Whole number, 8 bytes"
        case .float: "Decimal, 4 bytes (Float)"
        case .double: "Decimal, 8 bytes (Double)"
        }
    }

    public static func sign(_ withSign: Bool) -> String { withSign ? "With minus" : "Zero and up" }

    public static func name(_ type: ValueType) -> String {
        if type.isDecimal { return name(type.shape) }
        return name(type.shape) + (type.hasSign ? ", with minus" : ", zero and up")
    }

    public static func name(_ rule: RuleKind) -> String {
        switch rule {
        case .exact: "Exactly"
        case .more: "More than"
        case .less: "Less than"
        case .between: "Between"
        case .same: "Not changed"
        case .changed: "Changed"
        case .up: "Went up"
        case .down: "Went down"
        case .upBy: "Went up by"
        case .downBy: "Went down by"
        case .unknown: "Not known yet"
        }
    }

    public static func step(everyByte: Bool, type: ValueType) -> String {
        everyByte ? "At every byte (slower)" : "Every \(type.size) bytes (usual)"
    }

    static func name(_ control: ScanControl, isNew: Bool, takesBackNew: Bool) -> (title: String, voice: String) {
        switch control {
        case .search: isNew ? ("New Search", "New search, forgets these results") : ("First Search", "First search")
        case .next: ("Next Search", "Next search, in the results")
        case .undo: takesBackNew ? ("Undo", "Undo new search") : ("Undo", "Undo last search")
        case .cancel: ("Cancel", "Cancel search")
        case .value: ("Value", "Value to search for")
        case .secondValue: ("and", "Second value")
        case .hex: ("Hex", "Values in hex")
        case .rule: ("Look for", "What to look for")
        case .kind: ("Kind", "Kind of number")
        case .sign: ("Minus", "Numbers below zero")
        case .step: ("Places", "Which places to look at")
        case .start: ("From", "First address")
        case .end: ("To", "Address to stop at")
        case .allMemory: ("All", "All memory")
        }
    }

    // MARK: Numbers

    static func number<T: BinaryInteger>(_ value: T, _ locale: Locale) -> String {
        IntegerFormatStyle<T>(locale: locale).format(value)
    }

    private static func bytes(_ count: UInt64, _ style: ByteCountFormatStyle.Style, _ locale: Locale) -> String {
        Int64(clamping: count).formatted(.byteCount(style: style).locale(locale))
    }

    static func count(_ found: Int, locale: Locale) -> String {
        "\(number(found, locale)) \(found == 1 ? "result" : "results")"
    }

    static func results(_ found: Int, locale: Locale) -> String {
        "\(count(found, locale: locale)) \(found == 1 ? "is" : "are")"
    }

    // MARK: What stands beside a field

    static func refusal(_ why: TypedValueRefusal, type: ValueType, isHex: Bool, locale: Locale) -> String {
        switch why {
        case .empty: return "Type a number."
        case .notANumber: return isHex ? "This is not a hex number: use 0 to 9 and A to F." : "This is not a number."
        case .unfinished: return "This number is not finished."
        case .notWhole: return "This kind holds whole numbers only."
        case .negative: return "This kind holds no numbers below zero."
        case .tooLarge:
            guard let limits = type.wholeLimits else { return "This number is too large for this kind." }
            return "This kind holds \(number(limits.lowerBound, locale)) to \(number(limits.upperBound, locale))."
        case .tooSmall: return "This number is too close to zero for this kind."
        case .tooManyDigits: return "This number has too many digits."
        }
    }

    static func address(_ fault: AddressFault) -> String {
        switch fault {
        case .endBeforeStart: return "The end must come after the start."
        case .noRoom: return "There is no room for a value between start and end."
        case .refused(let why):
            switch why {
            case .unfinished: return "This address is not finished."
            case .negative: return "An address is never below zero."
            case .tooLarge: return "This address is too long."
            // The last four cannot come from a hex text; an empty field means all.
            case .notANumber, .empty, .notWhole, .tooSmall, .tooManyDigits:
                return "This is not an address: use 0 to 9 and A to F."
            }
        }
    }

    // MARK: What goes on, and what happened

    static func progress(_ search: ScanSearch, locale: Locale) -> String {
        if search.isStopping { return "Stopping the search" }
        guard let now = search.progress, now.all > 0 else { return "Searching" }
        // Between 0 and 1, so it fits; cut, so 100% is said only at the end.
        let share = Int(min(1, Double(now.done) / Double(now.all)) * 100)
        return "Searching, \(share.formatted(.percent.locale(locale)))"
    }

    static func found(_ found: Int, rule: RuleKind, isFirst: Bool, isDecimal: Bool, locale: Locale) -> String {
        if found < 1 { return "Nothing found. \(advice(rule, isFirst: isFirst, isDecimal: isDecimal))" }
        if rule == .unknown {
            return "\(number(found, locale)) \(found == 1 ? "place" : "places") noted. "
                + "Let the value change, then search for what changed."
        }
        return "\(number(found, locale)) found"
    }

    static func advice(_ rule: RuleKind, isFirst: Bool, isDecimal: Bool) -> String {
        switch rule {
        case .exact where isFirst:
            isDecimal ? "Start a new search with fewer digits, or for a whole number."
                : "Start a new search for another kind of number, such as Decimal."
        case .more where isFirst, .less where isFirst, .between where isFirst:
            "Start a new search with wider limits, or for another kind of number."
        case .exact: "Undo, then try Changed: the value may be kept in another form."
        case .more, .less, .between: "Undo, then try wider limits."
        case .same: "Undo, then try Changed."
        case .changed: "Undo, then try Not changed."
        case .up: "Undo, then try Went down or Changed."
        case .down: "Undo, then try Went up or Changed."
        case .upBy: "Undo, then try Went up, without a number."
        case .downBy: "Undo, then try Went down, without a number."
        case .unknown: "There is no memory to read here. Start a new search in all memory."
        }
    }

    static func stop(_ why: ScanStop, locale: Locale) -> String {
        switch why {
        case .cancelled: "Search cancelled."
        case .targetGone: "The program has ended."
        case .noRegions: "The memory of this program could not be read."
        case .results(let limit): "Stopped: more than \(count(limit, locale: locale)). Look for something rarer."
        case .memory(let limit):
            "Stopped: the results need more than \(bytes(UInt64(clamping: limit), .memory, locale)) of memory. Look for something rarer."
        case .disk(let limit):
            "Stopped: the results need more than \(bytes(limit, .file, locale)) on the disk. Look in a smaller part of memory."
        case .freeSpace(let mustStay):
            "Stopped: \(bytes(mustStay, .file, locale)) of the disk must stay free. Make some room and try again."
        case .file(let fault): file(fault)
        }
    }

    static func file(_ fault: OldValueFault) -> String {
        if fault.step == .write, fault.code == ENOSPC { return "The disk is full." }
        let what = switch fault.step {
        case .folder: "The folder for the values of this search cannot be used"
        case .create: "The file for the values of this search could not be made"
        case .write: "The values of this search could not be saved"
        case .read: "The values of the last search could not be read"
        }
        return "\(what) (macOS error \(fault.code))."
    }

    static func refusal(_ why: ScanRefusal) -> String {
        switch why {
        case .alreadyScanning: "Another search is still running."
        case .badStep: "Prosper cannot look at these places."
        case .needsEarlierScan: "There is no earlier search to compare with."
        case .firstScanOnly: "\u{201C}Not known yet\u{201D} only works as a first search."
        case .otherType(let type): "The results are of another kind: \(name(type))."
        }
    }
}
