import Foundation
import ProcessMemoryCore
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
    /// What a yes to it is for.
    package let about: LabAbout
    /// #3559: with `onlyReading` the one yes there is, is for reading.
    package let reach: LabReach
    /// #3411: what Prosper wishes for: to read, or while it reads, to change too. Then only a yes to that counts, and a no
    /// leaves the program open for reading.
    package var wish = LabYes.Right.read
}

/// #3392: one start of one program (LabTarget: the number and version of its audit token, and the number the kernel never
/// uses twice), and what Prosper said of its place in the sessions. Which session asks is not on the wire yet.
package struct LabAbout: Equatable, Sendable {
    package let target: LabTarget
    package let session: LabSession
    package init(target: LabTarget, session: LabSession) { (self.target, self.session) = (target, session) }
}

/// #3392 (sec-1, M8): the yes of the person. What asks macOS for a port takes nothing else, so there is no way to one without it. In
/// a release only the one handler of the buttons in LabQuestionWindow makes it; ProcessMemoryToolTargetTests holds that.
package struct LabYes: Equatable, Sendable {
    /// Reading is in `change`.
    package enum Right: Sendable { case read, change }
    package let about: LabAbout
    package let right: Right
    package init(_ about: LabAbout, _ right: Right) { (self.about, self.right) = (about, right) }
}

package enum LabAnswer: Equatable, Sendable { case no, yes(LabYes) }

/// Asks the person. `answer` counts once.
package protocol LabAsking: Sendable {
    func ask(_ question: LabQuestion, answer: @escaping @Sendable (LabAnswer) -> Void)
    /// Nobody needs the answer any more: the question goes, and no answer comes.
    func withdraw()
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

// #3410: the question carries names and a path of another program.
extension LabQuestion: SizesOnly { package var sizes: String { "path of \(path.count) characters, asker of \(asker.count), \(lines.count) lines" } }
