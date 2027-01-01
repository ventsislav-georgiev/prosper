import Foundation
import PracticeValues

/// #3556: what the buttons and lists of Process Lab are called. This program links nothing of the lab, so a row compares each with the
/// lab's own word, and each word that a text puts in quotes has to stand here.
enum PracticeLabWords {
    static let exactly = "Exactly", unknown = "Not known yet", down = "Went down", up = "Went up", same = "Not changed"
    static let first = "First Search", next = "Next Search", new = "New Search"
    static let kind = "Kind", hex = "Hex", rounding = "Rounding"
    static let float = "Decimal, 4 bytes (Float)", double = "Decimal, 8 bytes (Double)", whole8 = "Whole number, 8 bytes"
    static let several = "Several Values", text = "Text"
    static let keep = "Keep", change = "Change Value\u{2026}", hold = "Hold", still = "Hold Still"
    static let address = "Change Address\u{2026}", follow = "Follow Pointers", addStep = "Add Step", showValue = "Show Value", asType = "As Its Type"
    static let structure = "Add to Structures", addresses = "Addresses", group = "Group", newGroup = "New Group\u{2026}", differences = "Only Differences"
    static let all = [exactly, unknown, down, up, same, first, next, new, kind, hex, rounding, float, double, whole8, several, text, keep, change,
                      hold, still, address, follow, addStep, showValue, asType, structure, addresses, group, newGroup, differences]
}

/// #3556: every text of the practice program. Short sentences. A word of the lab stands in quotes, a button of this window does not.
struct PracticeWords {
    let locale: Locale

    static let program = "Process Lab Practice"
    static let happened = "What happened", again = "Start This Step Again", showHint = "Show a Hint", hideHint = "Hide the Hint"
    static let done = "Done", notDone = "Not done", bar = "Bar", sign = "Sign"
    static let figures = ["Ada", "Bo", "Cleo", "Dan"]   // as the values have them

    // MARK: the steps

    static func title(_ step: Int) -> String {
        switch step {
        case 1: "A number you can see"
        case 2: "A number you cannot see"
        case 3: "Decimals"
        case 4: "Keep it still"
        case 5: "Values that stand together"
        case 6: "A text"
        case 7: "A value with a guard"
        case 8: "A value that moves"
        default: "Two groups"
        }
    }

    static func buttons(_ step: Int) -> [PracticeButton] {
        switch step {
        case 1: [.spend]
        case 2: [.hit, .rest, .nothing]
        case 3: [.heat, .fuel]
        case 7: [.check]
        case 8: [.move, .moveFive]
        case 9: [.round]
        default: []
        }
    }

    static func name(_ button: PracticeButton) -> String {
        switch button {
        case .spend: "Spend"
        case .hit: "Hit"
        case .rest: "Rest"
        case .nothing: "Nothing"
        case .heat: "Heat Up"
        case .fuel: "Fill Up"
        case .check: "Check"
        case .move: "Move"
        case .moveFive: "Move Five Times"
        case .round: "Round"
        }
    }

    func task(_ step: Int) -> String {
        switch step {
        case 1: "These are your points. \(Self.name(.spend)) takes 7 of them. Make it \(number(1_000)) points."
        case 2: "This bar stands for a whole number, and you are not told which. \(Self.name(.hit)) makes it lower, \(Self.name(.rest)) makes it higher, \(Self.name(.nothing)) leaves it. Set the number to \(number(5_000))."
        case 3: "Two decimals. Heat takes 4 bytes, fuel takes 8. Set both to \(number(500))."
        case 4: "The air loses 1 each second. Keep it at \(number(60)) until it was there ten times in a row."
        case 5: "These three stand side by side. Each of them also lies in many other places. Make the middle one \(number(99))."
        case 6: "The sign says closed. Make it say opened."
        case 7: "The program keeps your coins twice. \(Self.name(.check)) compares the two. If they differ, the old number comes back. Have \(number(9_000)) coins after \(Self.name(.check))."
        case 8: "Each \(Self.name(.move)) puts the key at a new place, and it is \(number(731_900)) again. Then press \(Self.name(.moveFive)). The key has to be \(number(777)) after each of the five moves."
        default: "Four figures, each with its energy. Ada and Bo are yours. Make Cleo yours too. \(Self.name(.round)) takes energy from all four."
        }
    }

    /// One line for each thing to do.
    func hint(_ step: Int) -> [String] {
        typealias Lab = PracticeLabWords
        func lab(_ word: String) -> String { "\u{201C}\(word)\u{201D}" }
        return switch step {
        case 1: ["Look for \(lab(Lab.exactly)) \(number(100)) and press \(lab(Lab.first)).",
                 "Press \(Self.name(.spend)) here. Type the new number there and press \(lab(Lab.next)).",
                 "Two are left: the points, and a copy that is only shown. Choose \(lab(Lab.keep)) for both.",
                 "Change one of them to \(number(1_000)). If it was the copy, change the other one."]
        case 2: ["Look for \(lab(Lab.unknown)) and press \(lab(Lab.first)).",
                 "Press \(Self.name(.hit)) here, then look for \(lab(Lab.down)) with \(lab(Lab.next)).",
                 "After \(Self.name(.rest)) it is \(lab(Lab.up)), after \(Self.name(.nothing)) it is \(lab(Lab.same)).",
                 "Go on until few are left. Keep them, and change the one that moves with the bar."]
        case 3: ["Set \(lab(Lab.kind)) to \(lab(Lab.float)) and look for the heat.",
                 "Press \(Self.name(.heat)), then search for the new number.",
                 "Start a \(lab(Lab.new)) with \(lab(Lab.double)) for the fuel.",
                 "Nothing found? \(lab(Lab.rounding)) says how near a decimal has to be."]
        case 4: ["Look for \(lab(Lab.exactly)) the number you see, and search again when it is lower.",
                 "Choose \(lab(Lab.keep)) for it and change it to \(number(60)).",
                 "Tick \(lab(Lab.hold)) in its row. Then watch this window: it counts only while it can be seen."]
        case 5: ["Set \(lab(Lab.kind)) to \(lab(Lab.several)).",
                 "Type 12, 30 and 7 as whole numbers of 4 bytes, in this order.",
                 "One place is left. Change its middle value to \(number(99))."]
        case 6: ["Set \(lab(Lab.kind)) to \(lab(Lab.text)) and look for closed.",
                 "There may be more than one. Choose \(lab(Lab.keep)) for it, then \(lab(Lab.change)) in its row, and type opened. Look at the sign here.",
                 "Both words have six letters, so nothing behind them has to change."]
        case 7: ["Look for \(lab(Lab.exactly)) \(number(184_250)).",
                 "Two of the results belong together. Choose \(lab(Lab.keep)) for both.",
                 "Select both rows, choose \(lab(Lab.change)) and type \(number(9_000)).",
                 "Then press \(Self.name(.check)) here."]
        case 8: ["Look for \(lab(Lab.exactly)) \(number(731_900)), press \(Self.name(.move)) and search for it anew. The place is another one. From now on do not press \(Self.name(.move)).",
                 "Search for the address of the key: \(lab(Lab.kind)) \(lab(Lab.whole8)), with \(lab(Lab.hex)). The result is a pointer to the key. If there are more, one of them leads on.",
                 "Search for the address of that pointer in the same way. The new result never moves.",
                 "Keep it. Choose \(lab(Lab.address)) for its row, tick \(lab(Lab.follow)) and press \(lab(Lab.addStep)) once, so that there are two steps of +0.",
                 "Set the type of the row back to 4 bytes and \(lab(Lab.showValue)) to \(lab(Lab.asType)), since a search in hex is kept in hex. Change it to \(number(777)) and choose \(lab(Lab.still)) under \(lab(Lab.hold)).",
                 "Now press \(Self.name(.moveFive))."]
        default: ["Look for the four energies, one after the other, as \(lab(Lab.float)).",
                  "Choose \(lab(Lab.structure)) for each of them.",
                  "Under \(lab(Lab.addresses)) put Ada and Bo into one \(lab(Lab.group)), and Cleo and Dan into another one. \(lab(Lab.newGroup)) makes it.",
                  "Press \(lab(Lab.differences)). One number is the same inside each group: 1 for yours, 2 for the others.",
                  "Change that number of Cleo to 1."]
        }
    }

    // MARK: what happened

    /// What the program did itself at the last press.
    func did(_ button: PracticeButton) -> String {
        switch button {
        case .spend: "The program changed the points."
        case .hit, .rest, .nothing: "The program did it. Look at the bar."
        case .heat: "The program changed the heat."
        case .fuel: "The program changed the fuel."
        case .check: "Both are the same. Nothing was changed from outside."
        case .move: "The key has a new place."
        case .moveFive: "It moves five times, every two seconds."
        case .round: "All four lost energy."
        }
    }

    static let nothing = "Nothing yet.", moving = "It is still moving. Wait for the end.", noStart = "This step could not be started. Choose \(again)."

    func happened(_ it: PracticeHappened, step: Int, isDone: Bool) -> String {
        switch it {
        case .nothing: return Self.nothing
        case .right: return right(step, isDone: isDone)
        case .wrongValue:
            switch step {
            case 1: return "Changed from outside, but not to \(number(1_000))."
            case 2: return "Changed from outside, but not to \(number(5_000))."
            case 3: return "Changed from outside, but not to \(number(500))."
            case 4: return "Changed from outside, but not to \(number(60))."
            case 5: return "You found the middle one. It has to be \(number(99))."
            case 6: return "You changed the sign, but it does not say opened."
            case 7: return "Changed from outside, but both have to be \(number(9_000))."
            case 8: return "You changed the key, but not to \(number(777))."
            default: return "You changed the group of Cleo, but not to yours."
            }
        case .wrongEnd: return "It begins with opened, but more letters follow. Write opened and a zero byte."
        case .onlyCopy:
            switch step {
            case 5: return "You changed a single number somewhere else. Look for the three together."
            case 6: return "You changed another copy of the word. The sign does not read that one."
            default: return "You changed a copy that is only shown. The points lie somewhere else."
            }
        case .oneOfTwo:
            return step == 7 ? "Only one of the two was changed. The old number came back." : "One of the two is right. The other one is still missing."
        case .other:
            return step == 5 ? "You changed a number beside it. Only the middle one counts." : "You changed something else. Only the group of Cleo counts."
        case .notHeld:
            return step == 4 ? "It went down again. Counting starts anew." : "After a move the key was not \(number(777)). Hold the row that follows the pointers, then try again."
        case .broken: return "The way to the value is broken. Choose \(Self.again)."
        }
    }

    private func right(_ step: Int, isDone: Bool) -> String {
        switch step {
        case 1: "Changed from outside. You have \(number(1_000)) points."
        case 2: "Changed from outside. That is the number."
        case 3: "Changed from outside. Both are \(number(500))."
        case 4: isDone ? "It was held ten times in a row." : "Changed from outside. Keep holding it."
        case 5: "Changed from outside. The middle one is \(number(99))."
        case 6: "Changed from outside. The sign says opened."
        case 7: "Both agree. You have \(number(9_000)) coins."
        case 8: isDone ? "The key was \(number(777)) after all five moves." : "The key is \(number(777)). It has to be so after each of five moves."
        default: "Changed from outside. Cleo is yours."
        }
    }

    // MARK: values

    enum Bar: String { case new = "not changed yet", lower = "lower than before", higher = "higher than before", same = "same as before" }

    func number(_ value: Int64) -> String { value.formatted(.number.locale(locale)) }

    /// Any decimal can stand there.
    func decimal(_ value: Double) -> String {
        if value.isNaN { return "not a number" }
        if value.isInfinite { return value < 0 ? "minus endless" : "endless" }
        let size = abs(value)
        return size == 0 || (size >= 0.001 && size < 1_000_000_000)
            ? value.formatted(.number.precision(.fractionLength(0...3)).locale(locale))
            : value.formatted(.number.notation(.scientific).precision(.significantDigits(1...4)).locale(locale))
    }

    /// Any bytes, up to the first zero. What has no picture, or would turn the line around, shows as a sign of its own.
    static func text(_ bytes: [UInt8]) -> String {
        var result = String.UnicodeScalarView(), marks = 0
        for scalar in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self).unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark:
                marks += 1
                if marks > 2 { continue }
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
                marks = 0
                result.append("\u{FFFD}")
                continue
            default: marks = 0
            }
            result.append(scalar.properties.isDefaultIgnorableCodePoint ? "\u{FFFD}" : scalar)
        }
        let text = String(result)
        return text.allSatisfy(\.isWhitespace) ? "(empty)" : text
    }

    func times(_ count: Int64, of all: Int64) -> String { "\(number(count)) of \(number(all))" }

    /// 1 and 2 are the two groups; any number can stand there.
    func group(_ number: Int64) -> String { number == 1 ? "Yours" : number == 2 ? "Not yours" : "Group \(self.number(number))" }
}
