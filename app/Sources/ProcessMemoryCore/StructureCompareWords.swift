import Foundation

/// The texts of the comparison, for a tooltip and for VoiceOver. None carries a name, an offset or a value.
public enum StructureCompareWords {
    public static func answer(_ answer: StructureAnswer) -> String {
        switch answer {
        case .nothing: "Nothing to compare"
        case .alike: "Alike in this group"
        case .unlike: "Different within this group"
        case .groupsAlike: "Alike in this group and the same in the others"
        case .groupsDiffer: "Alike in each group, but the groups differ"
        }
    }

    /// "Changed 3 times, last in round 12".
    public static func change(_ change: StructureChange, locale: Locale) -> String {
        let round = number(change.round, locale)
        return change.times == 1 ? "Changed once, in round \(round)" : "Changed \(number(change.times, locale)) times, last in round \(round)"
    }

    /// No row is left in that direction.
    public static func noMore(_ difference: StructureDifference) -> String {
        switch difference {
        case .betweenGroups: "No more fields that tell the groups apart."
        case .withinGroup: "No more fields that differ within a group."
        }
    }

    public static func refusal(_ refusal: StructureCompareRefusal, locale: Locale) -> String {
        switch refusal {
        case .noColumns: "Add an address to compare."
        case .tooManyColumns(let limit): "\(number(limit, locale)) addresses can be compared at most."
        case .tooManyGroups(let limit): "There can be \(number(limit, locale)) groups at most."
        case .sameColumnTwice: "This address is in the comparison already."
        case .tolerance: "The tolerance must be zero or more. As a share of the number it must be less than a half."
        case .tooManyWatched(let limit): "\(number(limit, locale)) fields can be watched at most."
        case .tooMuchKept(let limit):
            "Some fields are not watched: the kept values would need more than \(number(limit >> 20, locale)) MB. Watch fewer fields or addresses."
        }
    }

    private static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
}
