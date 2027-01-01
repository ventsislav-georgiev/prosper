import AppKit
import ProcessMemoryCore

/// #3573: the types of one's own in the settings, and the open lists whose rows follow them. One for the app.
@MainActor
final class ProcessLabOwnTypes {
    static let live = ProcessLabOwnTypes(load: { Preferences.processLabOwnTypes }, save: { Preferences.processLabOwnTypes = $0 })

    private struct Open { weak var list: KeptTableModel? }
    private let load: () -> String?, save: (String) -> Void
    private var open: [Open] = []
    /// What was read last, and out of which text.
    private var last: (text: String, kept: OwnTypesKept)?

    /// Without these two nothing outlives the window.
    init(load: @escaping () -> String?, save: @escaping (String) -> Void) { (self.load, self.save) = (load, save) }
    convenience init() {
        final class Text { var text: String? }
        let held = Text()
        self.init(load: { held.text }, save: { held.text = $0 })
    }

    /// As the settings have them now: another Prosper may have saved meanwhile. Read anew only when the text is another one.
    var kept: OwnTypesKept {
        guard let text = load() else { return OwnTypesKept() }
        if let last, last.text == text { return last.kept }
        let kept = OwnTypesKept(reading: text)
        last = (text, kept)
        return kept
    }

    // MARK: the open lists

    var lists: [KeptTableModel] { open.compactMap(\.list) }
    func join(_ list: KeptTableModel) {
        open.removeAll { $0.list == nil || $0.list === list }
        open.append(Open(list: list))
        list.types = self
    }

    /// How many rows of all open lists have each type.
    var counts: [OwnType: Int] { lists.reduce(into: [:]) { $0.merge($1.list.ownTypeCounts, uniquingKeysWith: +) } }

    /// The rows that have another version of these take this one: one act in each list.
    func follow(_ types: [OwnType]) { for list in lists { list.follow(types) } }

    enum Refusal: Error, Equatable { case fault(OwnTypeFault), tooLong }

    /// Into the settings as they are now, and then into the rows. Refused: nothing of it.
    func change(delete: Set<UUID>, put: [OwnType]) throws(Refusal) {
        guard !delete.isEmpty || !put.isEmpty else { return }
        var new = kept
        let text: String
        do throws(OwnTypeFault) { try new.change(delete: delete, put: put) } catch { throw .fault(error) }
        do throws(OwnTypesKept.TooLong) { text = try new.written() } catch { throw .tooLong }
        save(text)
        if !put.isEmpty { follow(put) }
        for list in lists { list.onTypes() }
    }

    func sheet(_ locale: Locale) -> ProcessLabTypesWindow { ProcessLabTypesWindow(ProcessLabTypesForm(self, locale: locale)) }
}

extension KeptTableModel {
    /// The types for the menu of a row, each once: those of the rows, then those of the settings. Two that would read the same, as two
    /// versions of one type do, have their formula behind them.
    var offeredTypes: [(type: OwnType, title: String)] {
        let rows = list.ownTypes, known = Set(rows), all = rows + (types?.kept.types.all ?? []).filter { !known.contains($0) }
        let titles = all.map { KeptTableWords.clean(KeptWords.kind(.ownType($0), locale: locale)) }
        let counts = Dictionary(titles.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(all, titles).map { type, title in (type, counts[title] == 1 ? title : "\(title): \(KeptTableWords.clean(type.formula))") }
    }
}

extension KeptTableController {
    func editTypes() {
        if let window = outline.window, let types = model.types { present(types.sheet(model.locale), window) }
    }
}
