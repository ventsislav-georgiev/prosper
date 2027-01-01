import Foundation

/// #3539: every sentence about types of one's own.
public enum OwnTypeWords {
    public static let noWayBack = "This type can be shown and searched. To change its values too, type the formula back."

    public static func fault(_ fault: OwnTypeFault, locale: Locale) -> String {
        switch fault {
        case .name(let refusal): OwnNamesWords.refusal(refusal, locale: locale)
        case .formula(let mistake): formula(mistake.reason, example: "value / 8", locale: locale)
        case .back(let mistake): formula(mistake.reason, example: "value * 8", locale: locale)
        case .taken: "There is already a type like this. Capital and small letters make no difference."
        case .tooMany(let limit): "There can be \(number(limit, locale)) types of your own at most."
        }
    }

    /// As in a search, but for the words that ask for a comparison or for an earlier value: neither is possible here.
    private static func formula(_ reason: FormulaMistake.Reason, example: String, locale: Locale) -> String {
        switch reason {
        case .empty: "Type a formula, such as \(example)."
        case .unknownWord: "This word is not known. Use value, or a function such as abs."
        case .valueMissing: "A number or value is missing here."
        case .signMissing: "A sign such as + is missing here."
        case .asksNothing: "The formula must use value."
        case .nothingBefore: "Only value can be used here: a type knows no earlier number."
        default: ScanWords.formula(reason, locale: locale)
        }
    }

    public static func miss(_ miss: OwnTypeMiss) -> String {
        switch miss {
        case .value(let reason): KeptWords.miss(reason)
        case .noAnswer: "The formula of this type gives no number here."
        case .notFinite: "This is not a finite number."
        case .outside: "The number in memory cannot hold this value."
        case .neverShown: neverShown
        case .noWayBack: noWayBack
        }
    }

    private static let neverShown = "No number in memory is shown as exactly this with this type."

    public static func search(_ fault: OwnTypeSearchFault) -> String {
        switch fault {
        case .typed(let refusal): KeptWords.miss(.typed(refusal.reason))
        case .neverShown: neverShown
        case .turnedDecimal: "Decimal numbers with their bytes turned can only be searched for everything, the same or changed."
        case .notForOwnTypes: "This search does not work with a type of your own."
        case .tooLong: "The formula of this type is too long for this search."
        }
    }

    public static func doubt(_ doubt: OwnTypeDoubt) -> String {
        switch doubt.reason {
        case .notShown(let reason): "\(doubt.number) in memory: \(miss(reason))"
        case .notBack(let shown, let reason): "\(doubt.number) in memory is shown as \(shown). Typed again: \(miss(reason))"
        case .other(let shown, let back): "\(doubt.number) in memory is shown as \(shown), and typed again it becomes \(back)."
        }
    }

    public static func left(_ left: OwnTypeLeft, locale: Locale) -> String {
        let place = "Type \(number(left.number, locale))"
        let name = left.name.map { ScanWords.shown($0, max: 40) } ?? "", head = name.isEmpty ? place : "\(place), \u{201C}\(name)\u{201D}"
        return switch left.reason {
        case .broken: "\(head), was left out: it cannot be read."
        case .version: "\(head), was left out: it was made by a newer Prosper."
        case .refused(let fault): "\(head), was left out. \(self.fault(fault, locale: locale))"
        case .rest: "\(place) and all behind it were left out: there can be \(number(OwnTypes.limit, locale)) types of your own at most."
        }
    }

    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
