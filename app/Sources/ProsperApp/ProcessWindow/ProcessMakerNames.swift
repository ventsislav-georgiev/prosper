import Foundation
import StatsCore

// #3402: the name of a team in the column "Signed by" and for signer:.

extension ProcessMakerStore {
    static let live = ProcessMakerStore(isRemote: { FileWatcher.onAutomountOrNetwork($0) }, clean: { ProcessFormat.maker($0, team: $1) })
}

extension ProcessFormat {
    /// "Developer ID Application: Example Ltd (EXAMPLE123)": the name alone. nil: nothing is left of it.
    @Sendable static func maker(_ certificate: String, team: String) -> String? {
        let kind = "Developer ID Application: ", mark = " (\(team))"
        var name = ProcessText.shown(certificate)
        if name.hasPrefix(kind) { name.removeFirst(kind.count) }
        if name.hasSuffix(mark) { name.removeLast(mark.count) }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// The column's text: the name with the team, or what the kernel alone says.
    @Sendable static func signedBy(_ row: ProcessRow) -> String? {
        guard let signing = row.facts.signing.value else { return nil }
        if signing.signer == .developer, let team = signing.team, case .known(let maker)? = row.maker { return "\(maker.name) (\(ProcessText.shown(team)))" }
        return signer(signing).map(ProcessText.shown)
    }

    /// What signer: looks through: a developer whose name is known is found as a developer too.
    static func signerSearched(_ row: ProcessRow) -> String? {
        guard case .known? = row.maker, row.facts.signing.value?.signer == .developer else { return signedBy(row) }
        return signedBy(row).map { $0 + " Developer" }
    }

    @Sendable static func signerNote(_ row: ProcessRow) -> String? {
        guard let signing = row.facts.signing.value else { return nil }
        if signing.isBroken { return ProcessColumnSpec.broken }       // #3232
        guard signing.signer == .developer else { return nil }
        return switch row.maker {
        case .known(let maker): "The name of the developer team, from the certificate in the file of one of its programs: \(ProcessText.shown(maker.path))"
        case .awaited: "The name of this developer team is still being read."
        case .untold: "Prosper found no name for this developer team in the files of its running programs."
        case nil: nil
        }
    }
}

extension RowSearch {
    /// It looks at names, which nobody else may have asked for. "Hide Signed Processes" needs none.
    var asksNames: Bool { signerWords?.isEmpty == false }
}
