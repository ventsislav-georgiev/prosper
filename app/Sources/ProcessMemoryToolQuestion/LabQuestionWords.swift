import Foundation
import ProcessMemoryToolCore
import ProtectedPrograms

/// #3392: the texts of the question. Both names and the path came through LabText.clean; they stand on lines of their own.
package struct LabQuestionWords: Equatable, Sendable {
    package struct Answer: Equatable, Sendable { package let title: String, right: LabYes.Right }

    package let title: String
    package let asker: String, program: String, path: String
    /// Who made it, then one sentence for each line of the verdict, then what a yes means.
    package let sentences: [String]
    /// nil: there is no box.
    package let ownBuildBox: String?
    /// The answers that allow something, beside `no`. #3418: while the program is read already, changing alone is asked for.
    package let answers: [Answer]
    package static let no = "Don't Allow", read = "Allow Reading", change = "Allow Reading and Changing", changeToo = "Allow Changing"

    package init(_ question: LabQuestion) {
        asker = Self.quoted(question.asker)
        program = Self.quoted(question.program)
        path = question.path
        let isVouchedFor = question.maker != nil && !question.lines.contains(.noMaker)
        let maker = isVouchedFor ? "It is signed by its maker, the team \(Self.quoted(question.maker ?? ""))." : "Nobody vouches for this program: it has no maker's signature."
        let risk = "Prosper can change values in the memory of this program. The program can crash or lose what is not saved."
        let means: [String]
        switch (question.reach, question.wish) {
        // #3559: whatever the wish is, this question has no yes for changing.
        case (.onlyReading, _):
            title = "Allow reading the memory of this program?"
            answers = [Answer(title: Self.read, right: .read)]
            means = [
                "Memory can hold passwords, keys and messages. Whoever sees your screen sees them too. An agent that may look at your screen sees what the windows with this memory show.",
                "Prosper can only read this program here, not change it. It keeps nothing unless you save a piece to a file.",
                "This lasts until the program ends, you close the windows with its memory, your screen locks, or nothing was read for ten minutes.",
                "macOS may ask for your password next. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.",
            ]
        case (.lab, .read):
            title = "Allow reading the memory of this program?"
            answers = [Answer(title: Self.read, right: .read), Answer(title: Self.change, right: .change)]
            means = [
                "Memory can hold passwords, keys and messages.",
                "If you allow changing too: \(risk)",
                "This lasts until the program ends, or until Process Lab is done with it.",
                "macOS may ask for your password next. If you allow changing too, it may ask twice: again at the first change. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.",
            ]
        case (.lab, .change):
            title = "Allow changing the memory of this program?"
            answers = [Answer(title: Self.changeToo, right: .change)]
            means = [
                risk,
                "If you don't allow it, the program stays open for reading.",
                "This lasts until the program ends, until you press Stop Changing, or until Process Lab is done with it.",
                "macOS may ask for your password at the first change.",
            ]
        }
        sentences = [maker] + question.lines.compactMap(Self.sentence) + means
        ownBuildBox = question.ownBuildBox ? "This is my own build of \(program)" : nil
    }

    /// #3407: whose windows lie over the question, the one in front first; a nil name: not known. nil: nobody's.
    package static func cover(_ names: [String?]) -> String? {
        guard let first = names.first else { return nil }
        let name = first.map(quoted) ?? "another program"
        guard names.count > 1 else {
            return "A window of \(name) lies over this question. Move this window or quit \(first == nil ? "that program" : name) to go on."
        }
        return "Windows of \(name) and \(names.count - 1) more lie over this question. Move this window or quit them to go on."
    }

    // #3425: a press that did not come from the mouse or the keyboard. Two lines at most, in the place of the line about a cover.
    package static let checking = "This press may not have come from your mouse or keyboard. macOS now asks for Touch ID or your password, to make sure that it is you."
    package static let notConfirmed = "macOS did not confirm that it is you, so nothing is allowed. Click the button, or go to it with Tab and press Space."
    // #3483: the first two for a press of a device.
    package static let checkingTouched = "Another program may be able to change your clicks or keys. macOS now asks for Touch ID or your password, to make sure that it is you."
    package static let notConfirmedTouched = "macOS did not confirm that it is you, so nothing is allowed. Another program may change your clicks or keys: press again and macOS asks again."
    package static let cannotAsk = "macOS cannot ask for Touch ID or your password now, so nothing is allowed. Click the button, or go to it with Tab and press Space."
    package static let changed = "The question was moved, changed or covered while macOS asked, so nothing is allowed yet. Press again."

    /// macOS writes it behind "is trying to". `program` has its quotes.
    package static func reason(_ right: LabYes.Right, _ program: String) -> String {
        "make sure that it is you who allows \(right == .change ? "reading and changing" : "reading") the memory of \(program). The button may not have been pressed with your mouse or keyboard"
    }

    /// The quotes around a name are ours: none inside it can end them.
    static func quoted(_ name: String) -> String {
        let marks: Set<Character> = ["\"", "“", "”", "„", "‟", "«", "»", "＂", "〝", "〞", "〟"]
        let inside = String(name.map { marks.contains($0) ? "'" : $0 })
        return inside.isEmpty ? "(no name)" : "“\(inside)”"
    }

    /// nil: said with the maker.
    static func sentence(_ line: ProgramVerdict.Line) -> String? {
        switch line {
        case .noMaker: nil
        case .protection: "It can switch off protection."
        case .runsCommands: "It can run commands without the agent's own checks."
        case .production: "It may be connected to production."
        case .accounts: "It is signed in to your accounts and can fill in your passwords."
        case .sends: "It can send in your name and may show sign-in codes."
        case .otherComputer: "It can control another computer."
        case .erases: "It can erase or move your data."
        case .secrets: "It holds secret keys."
        }
    }
}
