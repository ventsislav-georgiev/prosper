import Foundation

// #3589: a type of one's own in the search panel. The search that goes out is one of the rules the tool knows (`OwnType.search`); that a
// type was meant rides beside the rule inside Prosper only, so that the results can be shown with it.

/// What a rule was made from. The tool never hears of it.
public struct ScanOwn: Equatable, Sendable, PointerMapPrivate {
    public let type: OwnType
    /// What is sent in place of what was typed, in `OwnTypeSearch.locale`.
    let first: String, second: String
}

/// The chosen type as it was when it was chosen, and the rules that cannot be made with it.
struct ScanOwnKind: Equatable, Sendable, PointerMapPrivate {
    let type: OwnType
    let refused: [RuleKind: OwnTypeSearchFault]

    init(_ type: OwnType) {
        self.type = type
        refused = RuleKind.allCases.reduce(into: [:]) { refused, rule in
            do throws(OwnTypeSearchFault) { _ = try type.search(rule, locale: OwnTypeSearch.locale) } catch {
                // Nothing is typed here, so a rule that misses only that can be made.
                if case .typed = error { return }
                refused[rule] = error
            }
        }
    }
}

/// The last question to a type and its answer. It is asked for several times with each drawing, and finding the ends runs the formula
/// some hundred times.
struct ScanOwnAsked: Equatable, Sendable, PointerMapPrivate {
    let type: OwnType, rule: RuleKind, first: String, second: String, isNot: Bool, rounding: DecimalRounding
    let answer: Result<ScanRule, OwnTypeSearchFault>

    init(_ type: OwnType, _ fields: ScanFields, _ locale: Locale) {
        (self.type, rule, first, second, isNot) = (type, fields.rule, fields.value, fields.secondValue, fields.isNot)
        rounding = fields.takesRounding ? fields.rounding : .rounded
        do throws(OwnTypeSearchFault) {
            let search = try type.search(rule, first, second, isNot: isNot, rounding: rounding, locale: locale)
            var made = search.rule
            made.own = ScanOwn(type: type, first: search.first, second: search.second)
            answer = .success(made)
        } catch { answer = .failure(error) }
    }

    func isOf(_ type: OwnType, _ fields: ScanFields) -> Bool {
        type == self.type && fields.rule == rule && fields.value == first && fields.secondValue == second && fields.isNot == isNot
            && (fields.takesRounding ? fields.rounding : .rounded) == rounding
    }
}

extension ScanFields {
    /// The chosen type of one's own; nil with every other kind. `type` is that of its number in memory then.
    public var own: OwnType? { ownKind?.type }
    /// What the typed numbers are numbers of.
    var typedType: ValueType { own?.shown ?? type }

    mutating func choose(_ own: OwnType, locale: Locale) {
        setHex(false, locale: locale)
        // `withSign` stays as it is, for the way back.
        (shape, ownKind) = (own.type.shape, ScanOwnKind(own))
    }

    /// Back to the kind that stands there at first.
    mutating func dropOwn() { (ownKind, ownAsked, shape, withSign) = (nil, nil, .whole4, true) }

    mutating func askOwn(_ locale: Locale) {
        guard let own else { return ownAsked = nil }
        if ownAsked?.isOf(own, self) != true { ownAsked = ScanOwnAsked(own, self, locale) }
    }

    func ownAnswer(_ own: OwnType, _ locale: Locale) -> Result<ScanRule, OwnTypeSearchFault> {
        if let ownAsked, ownAsked.isOf(own, self) { return ownAsked.answer }
        return ScanOwnAsked(own, self, locale).answer
    }

    func ownFault(_ own: OwnType, _ field: RuleRefusal.Field, locale: Locale) -> ValueFault? {
        // Each field by itself: the search tells of the first one only.
        if let why = refusal(field, locale: locale) { return .number(why) }
        guard case .failure(let fault) = ownAnswer(own, locale) else { return nil }
        if case .typed(let refusal) = fault { return refusal.field == field ? .number(refusal.reason) : nil }
        return field == .first ? .own(fault, rule) : nil
    }
}

extension ScanPanel {
    /// Why this rule cannot be chosen; nil: it can.
    public func whyNot(_ rule: RuleKind) -> String? { fields.ownKind?.refused[rule].map { OwnTypeWords.rule(rule, $0) } }

    /// Under the kind: which type the results were found with, and what it cannot do. Nil with every other kind.
    public var ownHelp: String? {
        guard let own = fields.own else { return nil }
        var lines = isNext ? [OwnTypeWords.found(with: own, now: ownTypes.first { $0.id == own.id })] : []
        for why in allRules.compactMap(whyNot) where !lines.contains(why) { lines.append(why) }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    /// Results keep the type they were found with. Without any, the chosen type is what the settings have: a changed formula counts from
    /// now on, and one that is gone or is called otherwise is chosen no more.
    mutating func settleOwn() {
        guard let own = fields.own else { return }
        switch phase {
        case .between, .searching: return
        case .noProgram, .programRefused, .programEnded, .before: break
        }
        let now = ownTypes.first { $0.id == own.id }
        guard let now, now.name == own.name else {
            fields.dropOwn()
            return kindNote = OwnTypeWords.chosenNoMore(own, now: now, kind: fields.shape)
        }
        if now != own { fields.choose(now, locale: locale) }
    }
}

extension OwnTypeWords {
    private static func quoted(_ type: OwnType) -> String { "\u{201C}\(ScanWords.short(.ownType(type)))\u{201D}" }

    static let notHex = "A value of your own type is typed as it is shown, not in hex."
    static let notPercent = "Percent does not work with a type of your own."
    static let hasSign = "The type of your own says this by itself."

    /// `now`: the type of the settings with that id.
    static func found(with own: OwnType, now: OwnType?) -> String {
        let found = "These results were found with \(quoted(own))"
        guard let now else { return "\(found), which was deleted since." }
        if now.name != own.name { return "\(found), which is called \(quoted(now)) now." }
        return now == own ? "\(found)." : "\(found) as it was then. Its change counts from the next first search."
    }

    static func chosenNoMore(_ own: OwnType, now: OwnType?, kind: ValueShape) -> String {
        let what = now.map { "is called \(quoted($0)) now" } ?? "was deleted"
        return "\(quoted(own)) \(what), so the kind is \u{201C}\(ScanWords.name(kind))\u{201D} again."
    }

    /// Why a rule is grey.
    static func rule(_ rule: RuleKind, _ fault: OwnTypeSearchFault) -> String {
        switch (fault, rule) {
        case (.notForOwnTypes, .upBy), (.notForOwnTypes, .downBy):
            "\u{201C}\(ScanWords.name(.upBy))\u{201D} and \u{201C}\(ScanWords.name(.downBy))\u{201D} do not work with a type of your own."
        case (.notForOwnTypes, .formula): "A formula to search by does not work with a type of your own, which has one already."
        default: search(fault)
        }
    }

    /// Beside the field.
    static func search(_ fault: OwnTypeSearchFault, _ rule: RuleKind) -> String {
        fault == .neverShown && rule != .exact ? "With this type no number in memory is shown as one of these." : search(fault)
    }
}
