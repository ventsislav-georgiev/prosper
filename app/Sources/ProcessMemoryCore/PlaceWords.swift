import Foundation

/// The texts for addresses. No reason carries a name, a path or an address.
public enum PlaceWords {
    /// Under the field.
    public static let hint = "Numbers are hexadecimal; type # before a decimal one, as in #4096. "
        + "Also: a library and an offset, as in libfoo.dylib+1A2B, program+10 for the program itself, "
        + "or +10 to count from the row above. A name with signs or blanks goes in quotes."

    public static func refusal(_ reason: PlaceRefusal.Reason, locale: Locale) -> String {
        switch reason {
        case .empty: "Type an address."
        case .tooLong(let limit): "The text can have \(limit.formatted(.number.locale(locale))) characters at most."
        case .tooManyTerms(let limit): "At most \(limit.formatted(.number.locale(locale))) numbers can be added."
        case .unfinished: "A number is missing here."
        case .openQuote: "The closing quotation mark is missing."
        case .unknownName: "No library with this name is loaded."
        case .severalLibraries: "Several libraries have this name. Type the folder too, as in Folder/name."
        case .nameNotFirst: "A name can only stand at the beginning."
        case .notHere: "Multiplication, division and brackets do not work here."
        case .signMissing: "A plus or minus is missing. A name with blanks goes in quotes."
        case .notANumber: "A hexadecimal number belongs here."
        case .notDecimal: "After # only the digits 0 to 9 can follow."
        case .pastEnd: "This is outside of all possible addresses."
        case .noParent: "This row is not inside another one, so there is nothing to count from."
        }
    }

    /// The button beside a refusal with a suggestion.
    public static func suggestion(_ text: String) -> String { "Use \(ScanWords.shown(text))" }

    /// Beside a word that was taken as a number though a library has that name.
    public static func quoted(_ text: String) -> String { "Taken as it stands. For the library type \(ScanWords.shown(text))." }

    /// Why a row has no address.
    public static func fault(_ fault: PlaceFault) -> String {
        switch fault {
        case .notLoaded: "The library is not loaded."
        case .severalLibraries: "Several loaded libraries have this name."
        case .noParentAddress: "The row above has no address to count from."
        case .pastEnd: "The address is outside of all possible addresses."
        case .notFollowed: "The pointers have not been followed yet."
        case .step(let step): "Step \(step) of the pointers leads nowhere."
        }
    }

    /// What VoiceOver reads for an address.
    public static func spoken(_ place: KeptPlace) -> String {
        func steps(_ distance: PlaceDistance) -> String {
            distance == .zero ? "" : (distance.value < 0 ? " minus " : " plus ") + digits(distance)
        }
        func digits(_ distance: PlaceDistance) -> String { String(PlaceText.signed(distance).dropFirst()) }
        switch place.base {
        case .number(let number): return PlaceText.hex(number) + steps(place.offset) + steps(place.added)
        case .library(let library):
            let name = switch library {
            case .program: "the program"
            case .named(let name): ScanWords.shown(PlaceLibraries.lastPart(name))
            }
            return (name.isEmpty ? "library without a name" : name) + steps(place.offset) + steps(place.added)
        case .parent:
            return digits(place.offset) + (place.offset.value < 0 ? " before" : " after") + " the row above"
                + steps(place.added)
        }
    }

    /// Above the preview of a shift.
    public static func shift(_ shift: KeptShift, locale: Locale) -> String {
        let moving = shift.rows.count { [.shifted, .withParent, .lost].contains($0.outcome) }
        func rows(_ count: Int) -> String { count == 1 ? "1 row" : "\(count.formatted(.number.locale(locale))) rows" }
        let all = "\(rows(moving)) of \(shift.rows.count.formatted(.number.locale(locale))) will move."
        return all + (shift.along == 0 ? "" : " So will \(rows(shift.along)) counted from them.")
            + (shift.lost == 0 ? "" : " Then \(rows(shift.lost)) will have no address.")
    }

    /// Beside a row of the preview; nil where the new text says it all.
    public static func outcome(_ outcome: KeptShift.Outcome) -> String? {
        switch outcome {
        case .shifted: nil
        case .withParent: "Moves with the row above it."
        case .lost: "Moves with the row above it, to outside of all possible addresses."
        case .refused: "Stays: it would be outside of all possible addresses."
        case .group: "A group has no address."
        }
    }
}
