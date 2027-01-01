/// What a program or a person gave as a text, on one line: for the questions of the tool, and for the output of a script (#3546).
package enum LabText {
    /// - Parameter keepsSpaces: only for what nobody decides by, such as the output of a script: runs of spaces stay, and a tab goes to the
    ///   next stop of eight. In a question they could push its end out of sight.
    package static func clean(_ text: String, most: Int, keepsSpaces: Bool = false) -> String {
        var scalars = String.UnicodeScalarView(), column = 0
        for scalar in text.unicodeScalars.prefix(4096) {
            if column >= 4096 { break }
            switch scalar.properties.generalCategory {
            case .control where keepsSpaces && scalar == "\t":
                scalars.append(contentsOf: repeatElement(" ", count: 8 - column % 8))
                column += 8 - column % 8
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                scalars.append(" ")
                column += 1
            case .format, .privateUse, .surrogate, .unassigned: continue
            // Heaps of marks on one letter would paint over what stands beside it.
            case .nonspacingMark, .enclosingMark: if scalars.suffix(2).contains(where: { !$0.properties.isDiacriticOrMark }) { scalars.append(scalar) }
            default:
                scalars.append(scalar)
                column += 1
            }
        }
        let line = keepsSpaces ? String(scalars) : String(scalars).split(separator: " ").joined(separator: " ")
        return line.count <= most ? line : String(line.prefix(max(0, most - 1))) + "…"
    }
}

private extension Unicode.Scalar.Properties {
    var isDiacriticOrMark: Bool { [.nonspacingMark, .enclosingMark].contains(generalCategory) }
}
