import Foundation
import ProtectedPrograms

/// #3053: what the person is asked before a program is opened. All texts are cleaned: one line, nothing that hides or
/// turns the words around it.
package struct LabQuestion: Equatable, Sendable {
    /// As Prosper named it; the tool cannot check it.
    package let asker: String
    /// From here on found out by the tool itself.
    package let program: String, path: String
    /// The team that vouches for the program; nil: nobody does.
    package let maker: String?
    package let lines: [ProgramVerdict.Line]
    package let ownBuildBox: Bool
}

/// Reading and changing is a third answer, and comes with the calls that change (part B, #3363).
package enum LabAnswer: Sendable { case no, read }

/// Asks the person. `answer` counts once; the tool ends when nobody needs the question any more, and the question with it.
package protocol LabAsking: Sendable {
    func ask(_ question: LabQuestion, answer: @escaping @Sendable (LabAnswer) -> Void)
}

package enum LabText {
    package static func clean(_ text: String, most: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(4096) {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: scalars.append(" ")
            case .format, .privateUse, .surrogate, .unassigned: continue
            // Heaps of marks on one letter would paint over what stands beside it.
            case .nonspacingMark, .enclosingMark: if scalars.suffix(2).contains(where: { !$0.properties.isDiacriticOrMark }) { scalars.append(scalar) }
            default: scalars.append(scalar)
            }
        }
        let line = String(scalars).split(separator: " ").joined(separator: " ")
        return line.count <= most ? line : String(line.prefix(max(0, most - 1))) + "…"
    }
}

private extension Unicode.Scalar.Properties {
    var isDiacriticOrMark: Bool { [.nonspacingMark, .enclosingMark].contains(generalCategory) }
}
