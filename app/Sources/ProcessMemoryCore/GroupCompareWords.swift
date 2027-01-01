import Foundation

/// The texts of the comparison of two groups of records, for the table, a tooltip and VoiceOver.
public enum GroupCompareWords {
    public static func name(_ number: GroupCompareNumber) -> String {
        switch number {
        case .sp: "SP"
        case .address: "Address"
        default: "X\(number.rawValue)"
        }
    }

    /// "X8: 4 of 4 in group 1 have 1, 0 of 9 in group 2", from the side of one group. This one shows a value.
    public static func answer(_ answer: GroupCompareAnswer, from group: GroupCompareGroup, locale: Locale) -> String {
        let mine = name(group), other = name(group == .one ? .two : .one), start = name(answer.number) + ": "
        guard let side = answer[group] else { return start + "not read in \(mine)" }
        let has = side.count == 1 ? "has" : "have"
        return start + "\(share(side.count, side.read, locale)) in \(mine) \(has) \(value(side.value, locale)), "
            + (side.othersRead == 0 ? "not read in \(other)" : "\(share(side.others, side.othersRead, locale)) in \(other)")
    }

    /// Nil: it was read in all.
    public static func read(_ answer: GroupCompareAnswer, locale: Locale) -> String? {
        answer.read == answer.records ? nil : "Read in \(share(answer.read, answer.records, locale)) records"
    }

    /// Nil: no group rests on one record alone. The group can have more of them, in which it was not read.
    public static func lone(_ answer: GroupCompareAnswer) -> String? {
        switch (answer.first?.read == 1, answer.second?.read == 1) {
        case (true, true): "It was read in only one record of each group. One record proves little."
        case (true, false): "It was read in only one record of group 1. One record proves little."
        case (false, true): "It was read in only one record of group 2. One record proves little."
        case (false, false): nil
        }
    }

    public static func kind(_ kind: GroupCompareKind) -> String {
        switch kind {
        case .small: "A small number, may be a team or a kind"
        case .readable: "An address that can be read"
        }
    }

    public static func nothing(_ nothing: GroupCompareNothing) -> String {
        switch nothing {
        case .notRead: "Not read in at least one of the groups"
        case .same: "The same in every record where it was read"
        case .unlike: "Different in every record where it was read"
        case .even: "The value that most records of a group share is no rarer in the other group"
        }
    }

    /// Nil: all are taken.
    public static func columns(_ columns: GroupCompareColumns, locale: Locale) -> String? {
        let taken = columns.first + columns.second
        guard taken < columns.there else { return nil }
        return "\(share(taken, columns.there, locale)) addresses can be compared: the lowest \(number(columns.first, locale)) from group 1 "
            + "and the lowest \(number(columns.second, locale)) from group 2"
    }

    public static func refusal(_ refusal: GroupCompareRefusal, locale: Locale) -> String {
        switch refusal {
        case .tooManyRecords(let limit): "\(number(limit, locale)) records can be compared at most."
        case .nothingMarked: "Mark some records as group 1 or group 2."
        case .onlyGroup(let group): "All records are in \(name(group)). Leave some out of it to compare."
        case .ranges: "The readable memory could not be told from the rest."
        }
    }

    private static func name(_ group: GroupCompareGroup) -> String { group == .one ? "group 1" : "group 2" }
    private static func share(_ part: Int, _ whole: Int, _ locale: Locale) -> String { "\(number(part, locale)) of \(number(whole, locale))" }
    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }

    /// A small number as people write it, everything else as an address.
    private static func value(_ value: UInt64, _ locale: Locale) -> String {
        value < 65_536 ? value.formatted(.number.locale(locale)) : "0x" + String(value, radix: 16, uppercase: true)
    }
}
