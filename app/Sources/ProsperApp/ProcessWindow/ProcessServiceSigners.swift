import Foundation
import StatsCore

// #3236: the column "Signed by" of the tab Services, and why a row is red.

extension LaunchJob {
    /// nil: not checked yet. What its property list says of a program that is not there needs no check.
    func signer(in known: [String: LaunchSigner]) -> LaunchSigner? {
        plist?.isProgramMissing == true ? .missing : signedPath.flatMap { known[$0] }
    }

    func signerCell(_ signer: LaunchSigner?) -> PlainListCell {
        switch signer {
        case .missing: PlainListCell("Not there", hint: "The file of its program is not there.")
        case .signed(.notRead(let why)): PlainListCell(unknown: ProcessGeneralContent.text(.notRead(why)))
        case .signed(let signature): PlainListCell(ProcessGeneralContent.text(signature))
        case nil: PlainListCell(unknown: program == nil ? "Its program is not told." : signedPath == nil ? "It is not told where its program is." : "Not checked yet.")
        }
    }
}

extension LaunchSigner {
    /// Why its row is red: a line in the tooltip, and what VoiceOver says. nil: it is not.
    var fault: (line: String, spoken: String)? {
        switch self {
        case .missing: ("Its program is not there.", "its program is not there")
        case .signed(.notSigned): ("Its program is not signed.", "its program is not signed")
        case .signed(.notValid(let why)): ("The signature of its program is not valid: \(ProcessText.shown(why))", "the signature of its program is not valid")
        case .signed: nil
        }
    }
}

/// Asks for the signers of the services in the list, from its top, one after another and behind all other work. Those that a
/// search or the View menu hides are not asked for; during a search those in closed groups are, after the others (#3489). It begins no new one once the tab is not seen.
@MainActor
final class ServiceSigners {
    /// How long new ones are gathered before the rows are made again.
    static let gathering = Duration.milliseconds(250)
    /// nil: nothing is checked.
    var store: LaunchSignerStore?
    var isSeen: () -> Bool = { false }
    /// The files of the rows in sight, from the top, and then of others that are wanted.
    var paths: () -> [String] = { [] }
    var onNew: () -> Void = {}
    private(set) var known: [String: LaunchSigner] = [:]
    /// The turn each file was looked at in: Refresh looks at all once more, and what is known stays until then.
    private var looked: [String: Int] = [:], turn = 0
    /// `isListNew`: other rows are in sight. `isNew`: something is known that the rows do not show.
    private var visit = ProcessWanted(), isListNew = false, isNew = false
    private(set) var isChecking = false

    /// The files can have changed.
    func renew() { turn += 1 }

    /// Other rows are in sight, or others may be.
    func check() {
        isListNew = true
        guard !isChecking, let store, isSeen() else { return }
        isChecking = true
        let visit = visit
        Task { [weak self] in
            var shown = ContinuousClock.now
            while let path = self?.next(), let turn = self?.turn {
                let found = await ProcessDetailWork.line.run(isLast: true, isWanted: { visit.isOn }) { store.signer(path) }
                // Left meanwhile: the store has it for the next visit.
                guard let self, let found, visit.isOn else { break }
                looked[path] = turn
                if known[path] != found { (known[path], isNew) = (found, true) }
                if isNew, shown.duration(to: .now) > Self.gathering {
                    isNew = false
                    onNew()
                    shown = .now
                }
            }
            guard let self else { return }
            isChecking = false
            guard visit.isOn else { return check() }        // left, and perhaps back already
            guard isNew else { return }
            isNew = false
            onNew()
        }
    }

    private var line: ArraySlice<String> = []
    private func next() -> String? {
        if isListNew { (line, isListNew) = (paths()[...], false) }
        while let path = line.popFirst() { if looked[path] != turn { return path } }
        return nil
    }

    /// The tab is not seen any more.
    func rest() {
        visit.stop()
        visit = ProcessWanted()
    }

    /// Only what still belongs to a service is kept.
    func keep(_ paths: Set<String>) {
        guard !known.keys.allSatisfy(paths.contains) else { return }
        (known, looked) = (known.filter { paths.contains($0.key) }, looked.filter { paths.contains($0.key) })
    }

    func stop() {
        rest()
        (store, isSeen, paths, onNew) = (nil, { false }, { [] }, {})
        (known, looked, line) = ([:], [:], [])
    }
}
