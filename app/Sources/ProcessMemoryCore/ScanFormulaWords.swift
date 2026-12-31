import Foundation

extension ScanWords {
    /// What is wrong with a formula, beside the place in `FormulaMistake.range`.
    public static func formula(_ reason: FormulaMistake.Reason, locale: Locale) -> String {
        func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
        return switch reason {
        case .empty: "Type a formula, such as value > 100."
        case .tooLong(let limit): "A formula can have \(number(limit)) characters at most."
        case .tooDeep(let limit): "Brackets can lie inside each other \(number(limit)) deep at most."
        case .tooManySteps(let limit): "A formula can have \(number(limit)) steps at most."
        case .hiddenSign: "There is a character here that cannot be seen. Delete it."
        case .unknownSign: "This sign has no meaning in a formula."
        case .unknownWord: "This word is not known. Use value, before, and, or, not, or a function such as abs."
        case .valueMissing: "A number, value or before is missing here."
        case .signMissing: "A sign or a word such as and is missing here."
        case .openBracket: "This bracket is not closed."
        case .strayBracket: "This bracket closes nothing."
        case .strayComma: "A comma stands only between the numbers of a function. A decimal number has a point."
        case .bracketMissing: "The function needs its numbers in round brackets here."
        case .takes(let count): count == 1 ? "This function takes one number." : "This function takes \(number(count)) numbers, with a comma between them."
        case .notANumber: "This is not a number."
        case .unfinishedNumber: "The digits are missing here."
        case .tooLarge: "This number is too large for the chosen type."
        case .tooSmall: "This number is too close to zero for the chosen type."
        case .belowZero: "The chosen type has no numbers below zero."
        case .comparedTwice: "Compare two numbers at a time, with and between the comparisons."
        case .notAQuestion: "This gives a number, not yes or no. Compare it with something, such as > 100."
        case .numberNeeded: "This gives yes or no, and a number belongs here."
        case .wholeNeeded: "This function takes whole numbers only."
        case .asksNothing: "The formula must use value or before."
        case .nothingBefore: "A first search has nothing before it. Use before in the next search."
        case .oneTypeOnly: "A formula works only in a search for one type of number."
        }
    }
}
