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
        case .text: "Text"
        case .bytes: "Byte pattern"
        case .allNumbers: "All Numbers"
        case .bits: "Bits"
        case .together: "Several Values"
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
        case .formula: "Formula"
        }
    }

    /// The rule in the list, as it reads with this shape and with percent.
    public static func name(_ rule: RuleKind, shape: ValueShape, isPercent: Bool) -> String {
        switch (rule, shape) {
        case (.exact, .text): "This text"
        case (.exact, .bytes): "These bytes"
        case (.exact, .bits): "These bits"
        case (.exact, .together): "These values"
        case (.upBy, _) where isPercent: "Went up by at least"
        case (.downBy, _) where isPercent: "Went down by at least"
        case (.between, _) where isPercent: "Changed by between"
        default: name(rule)
        }
    }

    /// Beside a hit of a text.
    public static func name(_ form: TextForm) -> String {
        switch form {
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        }
    }

    /// The text of a hit, for a list: text of another program, so never as it came. Nil when the hit is no text.
    public static func text(_ place: ScanPlace) -> String? { place.form.map { shown($0.text(place.bytes)) } }

    /// The rule of `OutsideText.shown`, which this target cannot link (it links nothing): signs without a picture are
    /// left out, a letter keeps three marks, and a long text is cut.
    static func shown(_ outside: String, max: Int = 160) -> String {
        var result = String.UnicodeScalarView(), marks = 0
        for scalar in outside.unicodeScalars where !isUnseen(scalar) {
            let category = scalar.properties.generalCategory
            marks = category == .nonspacingMark || category == .enclosingMark ? marks + 1 : 0
            if marks <= 3 { result.append(scalar) }
        }
        let text = String(result)
        return text.count <= max ? text : String(text.prefix(Swift.max(0, max - 1))) + "\u{2026}"
    }

    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: return true
        default: break
        }
        // The last one is a sign of dots without a dot.
        return scalar.properties.isDefaultIgnorableCodePoint || (scalar.properties.isWhitespace && scalar != " ")
            || scalar == "\u{2800}"
    }

    public static func step(everyByte: Bool, type: ValueType) -> String {
        everyByte ? "At every byte (slower)" : "Every \(type.size) bytes (usual)"
    }

    public static func name(_ rounding: DecimalRounding) -> String {
        switch rounding {
        case .rounded: "Rounded"
        case .near: "Near"
        case .cut: "Cut"
        }
    }

    /// Beside the choice.
    public static func example(_ rounding: DecimalRounding, locale: Locale) -> String {
        let mark = locale.decimalSeparator ?? "."
        func number(_ digits: String) -> String { "12\(mark)\(digits)" }
        return switch rounding {
        case .rounded: "\(number("5")) finds \(number("45")) up to \(number("55"))."
        case .near: "\(number("5")) finds \(number("4")) to \(number("6"))."
        case .cut: "\(number("5")) finds \(number("5")) up to just below \(number("6"))."
        }
    }

    public static func name(_ need: PageNeed) -> String {
        switch need {
        case .either: "Either"
        case .must: "Must be"
        case .mustNot: "Must not be"
        }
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
        case .not: ("Not", "Look for the opposite")
        case .percent: ("Percent", "Values in percent of the value before")
        case .ignoreCase: ("Upper and lower case are the same", "Upper and lower case are the same")
        case .kind: ("Kind", "Kind of value")
        case .sign: ("Minus", "Numbers below zero")
        case .step: ("Places", "Which places to look at")
        case .start: ("From", "First address")
        case .end: ("To", "Address to stop at")
        case .allMemory: ("All", "All memory")
        case .rounding: ("Rounding", "How decimals are rounded")
        case .ending: ("Address ends in", "Last digits of the address, in hex")
        case .writable: ("Writable", "Pages the program can write to")
        case .executable: ("Executable", "Pages with code that can run")
        case .copied: ("Copied", "Pages of a library or file, copied when the program changes them")
        case .changedOnly: ("Only changed memory", "Look only at memory the program has changed")
        case .usualPages: ("Usual", "Usual pages")
        case .allPages: ("All", "All pages that can be read")
        case .asNumber: ("As a number", "Type the bits as a number")
        case .bitCount: ("Bits", "How many bits the number has")
        case .table: ("Values", "Values that stand together")
        case .order: ("Order", "Order in which the values stand")
        case .stretch: ("Within", "How many bytes all the values stand in")
        case .spacing: ("Step", "The first value stands at a multiple of so many bytes")
        case .base: ("Compare with", "Which search to compare with")
        case .repeats: ("Repeat until stopped", "Repeat the next search until you stop it")
        }
    }

    // MARK: Numbers

    static func number<T: BinaryInteger>(_ value: T, _ locale: Locale) -> String {
        IntegerFormatStyle<T>(locale: locale).format(value)
    }

    static func bytes(_ count: UInt64, _ style: ByteCountFormatStyle.Style, _ locale: Locale) -> String {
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

    static func percent(_ why: TypedValueRefusal) -> String {
        switch why {
        case .empty: "Type a percentage."
        case .notANumber, .notWhole: "This is not a percentage."
        case .unfinished: "This percentage is not finished."
        case .negative: "A percentage here is never below zero. Choose whether the value went up or down."
        case .tooLarge: "This percentage is too large."
        case .tooSmall: "This percentage is too close to zero."
        case .tooManyDigits: "This percentage has too many digits."
        }
    }

    static func pattern(_ why: PatternRefusal, _ shape: ValueShape, locale: Locale) -> String {
        let isText = shape == .text
        switch why {
        case .empty where shape == .bits: return "Type bits, the highest first, such as 1?0 1101."
        case .tooLong(let limit) where shape == .bits: return "These are too many bits: \(number(limit, locale)) is the most."
        case .onlyGaps where shape == .bits: return "None of these bits matters. Type at least one 0 or 1."
        case .empty: return isText ? "Type the text to look for." : "Type bytes in hex, such as 48 8B ?? 05."
        case .tooLong(let limit):
            return isText ? "This text is too long: \(number(limit, locale)) characters is the most."
                : "This pattern is too long: \(number(limit, locale)) bytes is the most."
        case .notHex(let char, let at):
            let seen = shown(String(char))
            return "Character \(number(at, locale))\(seen.isEmpty ? "" : ", \u{201C}\(seen)\u{201D},") is not part of a byte: "
                + "use 0 to 9, A to F, and ? or * for a gap."
        case .notBit(_, let at): return "Character \(number(at, locale)) is no bit. Use 0, 1, and ? or * for one that does not matter."
        case .halfByte(let at):
            return "Character \(number(at, locale)) is only half a byte. Type two for each byte, such as 0A or ?A."
        case .onlyGaps: return "These are only gaps. Type at least one half of a byte."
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

    static func ending(_ fault: EndingFault) -> String {
        switch fault {
        case .notHex: "These are not the last digits of an address: use 0 to 9 and A to F."
        case .tooLong: "Type \(ScanEnding.mostDigits) digits at most."
        case .unfinished: "The digits after 0x are missing."
        }
    }

    /// Why one library cannot be searched. Never its name.
    public static func library(_ fault: LibraryRangeFault) -> String {
        switch fault {
        case .empty: "Type the name of a library."
        case .notLoaded: "No library with this name is loaded."
        case .severalLibraries: "Several libraries have this name. Type the folder too, as in Folder/name."
        case .noSize: "It is not known where this library ends, so it cannot be searched alone."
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

    static func found(_ found: Int, rule: RuleKind, isNot: Bool = false, isFirst: Bool, shape: ValueShape,
                      locale: Locale) -> String {
        if found < 1 {
            if isNot { return "Nothing found. \(isFirst ? "Start a new search" : "Undo, then try it") without Not." }
            if rule == .exact, let advice = kindAdvice(shape, isFirst: isFirst) { return "Nothing found. \(advice)" }
            if rule == .exact, !shape.isNumber { return "Nothing found. \(patternAdvice(isFirst: isFirst, isText: shape == .text))" }
            return "Nothing found. \(advice(rule, isFirst: isFirst, isDecimal: shape == .float || shape == .double))"
        }
        if rule == .unknown {
            return "\(number(found, locale)) \(found == 1 ? "place" : "places") noted. "
                + "Let the value change, then search for what changed."
        }
        return "\(number(found, locale)) found"
    }

    static func patternAdvice(isFirst: Bool, isText: Bool) -> String {
        if !isFirst { return "Undo, then try Changed." }
        return isText ? "Start a new search with fewer letters, or with upper and lower case the same."
            : "Start a new search with fewer bytes, or with more gaps."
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
        case .formula where isFirst: "Start a new search with a wider formula, or for another kind of number."
        case .formula: "Undo, then try a wider formula."
        case .unknown: "There is no memory to read here. Start a new search in all memory."
        }
    }

    /// #3602: `othersHold`: the limit is for all tabs together, and another one holds results too.
    static func stop(_ why: ScanStop, othersHold: Bool = false, locale: Locale) -> String {
        switch why {
        case .memory(let limit) where othersHold:
            "Stopped: the results of all tabs need more than \(bytes(UInt64(clamping: limit), .memory, locale)) of memory. Close a tab, or look for something rarer."
        case .disk(let limit) where othersHold:
            "Stopped: the results of all tabs need more than \(bytes(limit, .file, locale)) on the disk. Close a tab, or look in a smaller part of memory."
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
        case .baseGone: "The repeat stopped: the search it compares with is not kept any more."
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
        case .otherSubject(let subject):
            switch subject {
            case .text: "The results are of another kind: \(name(ValueShape.text))."
            case .bytes: "The results are of another kind: \(name(ValueShape.bytes))."
            case .allNumbers: "The results are of another kind: \(name(ValueShape.allNumbers))."
            case .bits: "The results are of another kind: \(name(ValueShape.bits))."
            case .together: "The results are of another kind: \(name(ValueShape.together))."
            case .number: "The results are of another kind than this search."
            }
        case .badRule: "These choices do not go together."
        case .baseGone: "The search to compare with is not kept any more. Choose another one."
        }
    }
}
