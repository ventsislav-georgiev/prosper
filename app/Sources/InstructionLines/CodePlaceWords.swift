import Foundation

/// What a person is told of a kept place in code.
public enum CodePlaceWords {
    public static func text(_ found: CodeFound, locale: Locale = .current) -> String {
        switch found {
        case .found: "Found."
        case .changed: "The place is there, but its code is not what it was. Something has changed it."
        case .none: "Not found. This version of the library no longer has this code, or it was rewritten."
        case .several(_, let count, let isMore):
            "Found in \(isMore ? "more than " : "")\(count.formatted(.number.locale(locale))) places. Choose the right one."
        case .noPattern(let lack): "The library has changed, and the place was kept for the old version only. " + text(lack)
        case .otherProcessor: "The place was kept for another processor. Its code is different there."
        case .unread: "Not all code of the library could be read, so the place is not known for certain."
        case .stopped: "Stopped."
        }
    }

    /// Why a place is good for one version only.
    public static func text(_ lack: CodePatternLack) -> String {
        switch lack {
        case .severalPlaces: "The same code stands in several places, so it cannot be told apart after an update."
        case .unread: "Not all code of the library could be read when the place was kept."
        }
    }

    public static func text(_ refusal: CodePlaceRefusal) -> String {
        switch refusal {
        case .noBuild: "The library does not say which version it is, so a place in it cannot be kept."
        case .otherProcessor: "Code for this processor cannot be read."
        case .notCode: "This address is not in the code of the library."
        case .noInstruction: "No instruction begins at this address."
        case .unread: "The code at this address could not be read."
        case .stopped: "Stopped."
        }
    }
}
