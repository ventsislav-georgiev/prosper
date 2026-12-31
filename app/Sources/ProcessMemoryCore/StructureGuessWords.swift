import Foundation

/// #3404: the texts of the guesses. None carries an offset or a value.
public extension StructureWords {
    /// One word, for a tooltip.
    static func reason(_ reason: StructureGuess.Reason) -> String {
        switch reason {
        case .readable: "Pointer"
        case .address: "Address"
        case .letters: "Letters"
        case .decimal: "Decimal"
        case .small: "Small"
        case .number: "Number"
        case .zero: "Zero"
        case .mixed: "Mixed"
        case .rest: "Rest"
        case .unreadable: "Unreadable"
        }
    }

    static func certainty(_ certainty: StructureGuess.Certainty) -> String {
        switch certainty {
        case .unsure: "Unsure"
        case .likely: "Likely"
        case .sure: "Sure"
        }
    }

    /// "Sure: leads to memory that can be read. Seen in 2 of 3 objects, 1 has 0 here."
    static func guess(_ guess: StructureGuess, locale: Locale) -> String {
        let why = switch guess.reason {
        case .readable: "leads to memory that can be read"
        case .address: "looks like an address, but where it leads was not checked"
        case .letters: "readable letters"
        case .decimal: "a decimal number of a usual size"
        case .small: "a small whole number"
        case .number: "a whole number, nothing else fits"
        case .zero: "only 0 here, so it can be anything"
        case .mixed: "the objects do not agree on a type"
        case .rest: "too few bytes for a number"
        case .unreadable: "these bytes could not be read"
        }
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        let line = "\(certainty(guess.certainty)): \(why)."
        guard guess.objects > 1, guess.filled > 0 else { return line }
        if guess.filled == guess.objects { return "\(line) Seen in all \(number(guess.objects)) objects." }
        let zero = switch guess.empty {
        case 0: ""
        case 1: ", 1 has 0 here"
        default: ", \(number(guess.empty)) have 0 here"
        }
        return "\(line) Seen in \(number(guess.filled)) of \(number(guess.objects)) objects\(zero)."
    }

    static func guessRefusal(_ refusal: StructureGuessRefusal, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        return switch refusal {
        case .noObject: "Add the address of an object first."
        case .tooManyObjects(let limit): "Types can be guessed from \(number(limit)) objects at most."
        case .length(let limit): "The length can be 1 to \(number(limit)) bytes."
        case .outside: "The bytes would lie outside of all possible offsets."
        }
    }
}
