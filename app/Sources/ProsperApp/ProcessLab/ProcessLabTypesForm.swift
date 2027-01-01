import AppKit
import Combine
import ProcessMemoryCore

/// #3573: what is typed in the sheet of the own types. All of it is kept by Save, and nothing before.
@MainActor
final class ProcessLabTypesForm: ObservableObject {
    enum Field { case name, formula, back }
    struct Draft: Equatable, Identifiable {
        let id: UUID
        var name = "", type = ValueType.int32, isTurned = false, formula = "", back = ""
        /// As the settings have it; nil: a new one.
        var old: OwnType?

        init() { id = UUID() }
        init(_ type: OwnType) {
            (id, name, self.type, isTurned, formula, old) = (type.id, type.name, type.type, type.isTurned, type.formula, type)
            back = type.isBackWorkedOut ? "" : type.back ?? ""
        }
        var isEdited: Bool { old.map { self != Draft($0) } ?? true }
    }
    /// A draft as far as it can be read, and what is wrong with each field.
    struct Look {
        var type: OwnType?
        var faults: [Field: String] = [:]
    }

    @Published private(set) var drafts: [Draft]
    @Published var chosen: UUID? { didSet { if chosen != oldValue { refusal = nil } } }
    /// The number that is tried.
    @Published var number = "100"
    /// Why Save did not save, where that belongs to no field.
    @Published private(set) var refusal: String?
    @Published private(set) var deleted: [OwnType] = []
    /// How many rows of the open lists have each type.
    @Published private(set) var counts: [OwnType: Int]
    /// An empty field is called wrong only after Save was pressed.
    @Published private var told: Set<UUID> = []
    private(set) var kept: OwnTypesKept
    let locale: Locale
    private let types: ProcessLabOwnTypes
    var onClose: () -> Void = {}
    private var views: [Field: ProcessLabModel.Field] = [:]
    /// The field that gets the keys once it is made; at first the name.
    private var wanted: Field? = .name

    init(_ types: ProcessLabOwnTypes, locale: Locale) {
        (self.types, self.locale, kept, counts) = (types, locale, types.kept, types.counts)
        drafts = kept.types.all.map(Draft.init)
        chosen = drafts.first?.id
    }

    // MARK: the keys

    func made(_ view: NSTextField, _ field: Field) {
        views[field] = ProcessLabModel.Field(view)
        if wanted == field { focus(field) }
    }
    /// A moment later: while a field is made it is in no window, and the one of a type just chosen may not be made yet.
    private func focus(_ field: Field) {
        wanted = field
        DispatchQueue.main.async { [weak self] in
            guard let self, wanted == field, let view = views[field]?.view, let window = view.window else { return }
            wanted = nil
            window.makeFirstResponder(view)
        }
    }

    // MARK: the chosen one

    var draft: Draft? { drafts.first { $0.id == chosen } }
    func set<Value>(_ path: WritableKeyPath<Draft, Value>, _ value: Value) {
        guard let at = drafts.firstIndex(where: { $0.id == chosen }) else { return }
        refusal = nil
        drafts[at][keyPath: path] = value
    }

    func look(_ draft: Draft) -> Look {
        var look = Look(), name: String?
        func fault(_ field: Field, _ fault: OwnTypeFault) { look.faults[field] = OwnTypeWords.fault(fault, locale: locale) }
        do throws(OwnNameRefusal) {
            let rule = try OwnNameRule(draft.name)
            name = rule.name
            if drafts.contains(where: { $0.id != draft.id && OwnTypes.areSame($0.name, rule.name) }) { fault(.name, .taken) }
        } catch { fault(.name, .name(error)) }
        do throws(OwnTypeFault) {
            // So that the formula is read also while the name is wrong.
            look.type = try OwnType(id: draft.id, name: name ?? "x", type: draft.type, isTurned: draft.isTurned, formula: draft.formula, back: draft.back)
        } catch { if case .back = error { fault(.back, error) } else { fault(.formula, error) } }
        return look
    }

    /// What stands at the fields.
    func faults(_ draft: Draft, _ look: Look) -> [Field: String] {
        guard !told.contains(draft.id) else { return look.faults }
        return look.faults.filter { field, _ in !(field == .name ? draft.name : draft.formula).isEmpty || field == .back }
    }

    func check(_ type: OwnType) -> Result<OwnTypeCheck, KeptMiss> {
        do throws(KeptMiss) { return .success(try type.check(number, locale: locale)) } catch { return .failure(error) }
    }

    /// Rows with another version of it, and how many.
    func others(_ draft: Draft) -> Int {
        draft.old.map { old in counts.reduce(0) { $1.key.id == old.id && $1.key != old ? $0 + $1.value : $0 } } ?? 0
    }
    func useMine() {
        guard let draft, !draft.isEdited, let old = draft.old else { return }
        types.follow([old])
        counts = types.counts
        // The list says why it did not.
        if others(draft) > 0 { refusal = types.lists.lazy.compactMap(\.problem).first }
    }

    // MARK: add, delete, save

    var mayAdd: Bool { drafts.count < OwnTypes.limit && !kept.isTooLong }
    func add() {
        guard mayAdd else { return refusal = OwnTypeWords.fault(.tooMany(limit: OwnTypes.limit), locale: locale) }
        let new = Draft()
        drafts.append(new)
        chosen = new.id
        focus(.name)
    }

    func delete() {
        guard let at = drafts.firstIndex(where: { $0.id == chosen }) else { return }
        if let old = drafts.remove(at: at).old { deleted.append(old) }
        chosen = drafts.indices.contains(at) ? drafts[at].id : drafts.last?.id
    }

    /// What goes with Save, and that its rows stay as they are.
    var farewell: String? {
        guard !deleted.isEmpty else { return nil }
        let ids = Set(deleted.map(\.id)), rows = counts.reduce(0) { ids.contains($1.key.id) ? $0 + $1.value : $0 }
        return ProcessLabTypesWords.farewell(deleted.map(\.name), rows: rows, locale: locale)
    }

    func save() {
        follow(types.kept)
        for draft in drafts where draft.isEdited {
            let faults = look(draft).faults
            guard let first = [Field.name, .formula, .back].first(where: { faults[$0] != nil }) else { continue }
            told.insert(draft.id)
            chosen = draft.id
            return focus(first)
        }
        let put = drafts.filter(\.isEdited).compactMap { look($0).type }
        do throws(ProcessLabOwnTypes.Refusal) {
            try types.change(delete: Set(deleted.map(\.id)), put: put)
        } catch {
            refusal = switch error {
            case .fault(let fault): OwnTypeWords.fault(fault, locale: locale)
            case .tooLong: ProcessLabTypesWords.tooLong
            }
            return
        }
        onClose()
    }

    /// Another Prosper saved while the sheet was open: what was not touched here is as it is there.
    private func follow(_ now: OwnTypesKept) {
        guard now != kept else { return }
        kept = now
        let gone = Set(deleted.map(\.id))
        drafts.removeAll { !$0.isEdited && now.types[$0.id] == nil }
        for type in now.types.all where !gone.contains(type.id) {
            guard let at = drafts.firstIndex(where: { $0.id == type.id }) else {
                drafts.append(Draft(type))
                continue
            }
            if drafts[at].isEdited { drafts[at].old = type } else { drafts[at] = Draft(type) }
        }
        if draft == nil { chosen = drafts.first?.id }
    }
}

enum ProcessLabTypesWords {
    static let tooLong = "The types in the settings take up too much room to be read or changed. Nothing was saved, and they are as they were."
    static let none = "Add a type to see numbers your way, such as health that is kept times 8."
    static let noName = "No name"

    static func number(_ value: Int, _ locale: Locale) -> String { value.formatted(.number.locale(locale)) }
    private static func rows(_ count: Int, _ locale: Locale) -> String { count == 1 ? "1 row" : "\(number(count, locale)) rows" }

    static func farewell(_ names: [String], rows: Int, locale: Locale) -> String {
        let what = names.count == 1 ? "\u{201C}\(names.first ?? "")\u{201D} goes when you save." : "\(number(names.count, locale)) types go when you save."
        if rows == 0 { return what + " No row in the list uses \(names.count == 1 ? "it" : "them")." }
        let has = names.count == 1 ? (rows == 1 ? "uses it and keeps" : "use it and keep") : (rows == 1 ? "uses them and keeps" : "use them and keep")
        return what + " \(self.rows(rows, locale)) \(has) what \(rows == 1 ? "it" : "they") had."
    }

    /// `isEdited`: Save does it.
    static func others(_ count: Int, isEdited: Bool, locale: Locale) -> String {
        "\(rows(count, locale)) in the list \(count == 1 ? "has" : "have") another version of this type." + (isEdited ? " Save puts yours there." : "")
    }

    static func left(_ count: Int, locale: Locale) -> String {
        count == 1 ? "1 entry in the settings cannot be read. It stays there as it is." : "\(number(count, locale)) entries in the settings cannot be read. They stay there as they are."
    }

    static func miss(_ miss: OwnTypeMiss) -> String { OwnTypeWords.miss(miss) }
    static func more(_ count: Int, locale: Locale) -> String { count == 1 ? "1 more number does not come back either." : "\(number(count, locale)) more numbers do not come back either." }
}
