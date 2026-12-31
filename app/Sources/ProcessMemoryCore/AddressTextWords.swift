import Foundation

/// The sentence under the field, which VoiceOver reads too.
public enum AddressWords {
    /// Under an empty field.
    public static let hint = "Numbers are hexadecimal; type # before a decimal one, as in #4096. "
        + "Also: names, module+offset, sums with + - *, and [ ] to read a pointer. A name with signs or blanks goes in quotes."

    public static func sentence(_ outcome: AddressOutcome, locale: Locale) -> String {
        switch outcome {
        case .value(let address): "This is the address \(PlaceText.hex(address))."
        case .range(let start, let end): "From \(PlaceText.hex(start)) up to \(PlaceText.hex(end))."
        case .endBeforeStart: "The end must come after the start."
        case .unknown(_, let word, let near):
            "Nothing is called \(name(word))." + (near.isEmpty ? "" : " Did you mean \(list(near.map { name($0.text) }, locale))?")
        case .several(_, let word, _, let count): "\(number(count, locale)) places are called \(name(word)). Choose one."
        case .unreadable(_, let bracket, let address):
            "Bracket \(number(bracket, locale)) cannot be read: there is no pointer at \(PlaceText.hex(address))."
        case .loading: "Still loading what this needs."
        case .outside(_, let isBelow): isBelow ? "This is below zero, so it is no address." : "This is past the last possible address."
        case .notStopped: "Registers can be read only while the program is stopped."
        case .empty: "Type an address."
        case .mistake(let mistake, let fix):
            self.mistake(mistake.reason, locale: locale) + (fix.map { " Did you mean \(name($0.text))?" } ?? "")
        }
    }

    public static func mistake(_ reason: AddressMistake.Reason, locale: Locale) -> String {
        switch reason {
        case .tooLong(let limit): "The text can have \(number(limit, locale)) characters at most."
        case .tooDeep(let limit): "Brackets can lie inside each other \(number(limit, locale)) deep at most."
        case .tooManyParts(let limit): "The text can have \(number(limit, locale)) numbers and names at most."
        case .hiddenSign: "There is a character here that cannot be seen. Delete it."
        case .openQuote: "The closing quotation mark is missing."
        case .emptyQuotes: "There is no name between the quotation marks."
        case .valueMissing: "A number or a name is missing here."
        case .plusFirst: "There is nothing before this plus."
        case .openBracket: "This bracket is not closed."
        case .strayBracket: "This bracket closes nothing."
        case .signMissing: "A sign is missing here. A name with blanks goes in quotes."
        case .unfinishedNumber: "The digits are missing here."
        case .notDecimal: "After # only the digits 0 to 9 can follow."
        case .noSuchSign: "Only + - and * work here. A name with other signs goes in quotes."
        case .rangeNotHere: "Only one address can stand here, not a range."
        case .registerMissing: "The name of a register is missing after @."
        case .nameMissing: "A name is missing here."
        }
    }

    /// Beside a word that was taken as a number.
    public static func taken(_ fix: AddressFix) -> String { "Taken as a number. For the name, type \(name(fix.text))." }

    public static func path(_ fault: AddressPathFault, locale: Locale) -> String {
        switch fault {
        case .notAPath: "A pointer path has one module or number at its start, and only offsets after it."
        case .tooFar: "This offset is too large for a pointer path."
        case .outcome(let outcome): sentence(outcome, locale: locale)
        }
    }

    /// A stranger's name inside a sentence: hidden signs written out, the middle of a long one left out.
    static func name(_ name: String) -> String {
        // Cut first: a name can be long, and each hidden sign gets longer.
        let scalars = name.unicodeScalars
        let cut = scalars.count <= 48 ? name : String(scalars.prefix(24)) + "…" + String(scalars.suffix(23))
        let shown = ImageReadable.shown(cut)
        return shown.hasPrefix("\"") ? shown : "“\(shown)”"
    }

    private static func list(_ names: [String], _ locale: Locale) -> String {
        names.formatted(.list(type: .or).locale(locale))
    }

    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
