import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3444: the kept list as a file, with made-up answers, a clock that runs when the row says so, and a folder of the row's own.
@MainActor
final class LabSavedRig {
    final class Said {
        var questions: [ProcessLabSavedQuestion] = [], answers: [ProcessLabSavedQuestion.Answer] = []
        var names: [String] = [], places: [ProcessLabSavedHands.Place?] = [], files: [URL?] = [], words: [String] = []
        var clocks: [(seconds: Double, run: @MainActor () -> Void)] = [], stopped = 0, recents: [String] = [], sheets = 0, closed = 0
        /// Work on the names while it is held.
        var isHeld = false, blocks: [@Sendable () -> Void] = [], fault: SavedListFault?
    }
    let said = Said(), folder: URL, kept: KeptTableModel, saved: ProcessLabSaved, copy: ProcessLabSavedCopy
    /// #3454: only with `hasNames`. No program is open, so all of them are nowhere.
    let own: ProcessLabOwnNames?
    private let lab = LabSessionRig()

    init(_ folder: URL, recents: [String] = [], hasNames: Bool = false, write: (@Sendable (KeptFile, URL) -> SavedListFault?)? = nil) {
        self.folder = folder
        let said = said, copy = ProcessLabSavedCopy(folder: folder.appendingPathComponent("own", isDirectory: true))
        said.recents = recents
        var hands = ProcessLabSavedHands()
        hands.ask = { _, question, answer in
            said.questions.append(question)
            if !said.answers.isEmpty { answer(said.answers.removeFirst()) }
        }
        hands.askWhere = { _, name, answer in
            said.names.append(name)
            answer(said.places.isEmpty ? nil : said.places.removeFirst())
        }
        hands.askWhich = { _, _, answer in answer(said.files.isEmpty ? nil : said.files.removeFirst()) }
        if let write { hands.write = write }
        hands.copy = copy
        hands.later = { seconds, run in
            said.clocks.append((seconds, run))
            return { said.stopped += 1 }
        }
        (hands.loadRecents, hands.saveRecents) = ({ said.recents }, { said.recents = $0 })
        hands.announce = { said.words.append($0) }
        self.copy = copy
        kept = KeptTableModel(locale: Locale(identifier: "en_US"))
        saved = ProcessLabSaved(kept, hands)
        saved.isVisible = true
        saved.showSheet = { said.sheets += 1 }
        saved.closeWindow = { said.closed += 1 }
        own = hasNames ? ProcessLabOwnNames(session: lab.session, run: { said.isHeld ? said.blocks.append($0) : $0() }, names: { _ in nil }) : nil
        saved.own = own
        own?.onEdit = { [weak saved] in saved?.changed() }
    }

    func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    static func row(_ name: String, _ address: UInt64 = 0x1000) -> KeptContent { KeptContent(name: name, data: KeptData(place: .address(address), kind: .int32)) }
    /// A file with these names, one address after the other.
    @discardableResult
    func file(_ name: String, _ rows: [String], notes: String = "", at address: UInt64 = 0x1000) throws -> URL {
        var list = KeptList()
        try list.add(rows.enumerated().map { Self.row($1, address + UInt64($0) * 8) })
        try list.setNotes(notes)
        let url = url(name)
        try SavedListFile.write(KeptFile(list), to: url)
        return url
    }
    var names: [String] { kept.list.children(of: nil).compactMap { kept.list[$0]?.name } }
}
