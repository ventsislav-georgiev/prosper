import AppKit
import ProcessMemoryCore

/// #3453: the line in which something is typed.
struct ProcessLabStructureForm: Equatable {
    enum Kind: Equatable {
        case address, object(Int), group(Int), newGroup(Int)
        case newStructure, rename(StructureID)
        case fields(Set<StructureFieldID>), newField, move(StructureFieldID)
        /// #3472: how far the search along pointers goes.
        case ways
    }
    let kind: Kind
    var text = "", offset = ""
    var fault: String?

    var hasOffset: Bool {
        switch kind {
        case .newField, .move, .ways: true
        case .fields(let ids): ids.count == 1
        default: false
        }
    }
    var hasText: Bool { if case .move = kind { false } else { true } }
    var title: String {
        switch kind {
        case .address: "Address"
        case .object: "Name of the address"
        case .group, .newGroup: "Name of the group"
        case .newStructure, .rename: "Name of the structure"
        case .fields, .newField: "Name of the field"
        case .move: "Move this field and all below it by"
        case .ways: "Bytes of each object"
        }
    }
    static let offsetTitle = "Offset"
    var secondTitle: String { kind == .ways ? "Pointers in a row" : Self.offsetTitle }
}
extension ProcessLabStructureForm: SizesOnly { var sizes: String { "\(text.count) and \(offset.count) characters" } }

extension ProcessLabStructures {
    // MARK: addresses and groups

    /// These addresses instead of those that are there, with a structure guessed from what lies there. "Back" brings the others back.
    @discardableResult
    func open(_ addresses: [UInt64]) -> Task<Void, Never>? {
        guard stand == .open, !addresses.isEmpty else { return nil }
        keepView()
        var seen = Set<UInt64>()
        objects = addresses.filter { seen.insert($0).inserted }.prefix(StructureCells.mostColumns).map { newObject($0) }
        (root, opened, note) = (nil, StructureOpened(), nil)
        changed()
        return guessStructure(named: freeName())
    }

    func add(_ addresses: [UInt64]) {
        guard stand == .open else { return }
        guard !objects.isEmpty else { return _ = open(addresses) }
        note = nil
        var known = Set(objects.map(\.address))
        let new = addresses.filter { known.insert($0).inserted }, room = StructureCells.mostColumns - objects.count, group = objects.last?.group ?? 0
        if new.count < addresses.count { note = StructureCompareWords.refusal(.sameColumnTwice, locale: locale) }
        if new.count > room { note = StructureCompareWords.refusal(.tooManyColumns(limit: StructureCells.mostColumns), locale: locale) }
        objects += new.prefix(room).map { newObject($0, group: group) }
        changed()
        if root == nil, !isGuessing { guessStructure(named: freeName()) }
    }

    /// The last one stays.
    func remove(_ id: Int) {
        guard objects.count > 1 else { return }
        objects.removeAll { $0.id == id }
        dropEmptyGroups()
        changed()
    }

    func move(_ id: Int, to group: Int) {
        guard let at = objects.firstIndex(where: { $0.id == id }), groups.contains(where: { $0.id == group }) else { return }
        objects[at].group = group
        dropEmptyGroups()
        changed()
    }

    private func newGroup(_ object: Int, _ name: String) {
        guard let id = (0..<StructureCells.mostGroups).first(where: { id in !groups.contains { $0.id == id } }) else {
            return note = StructureCompareWords.refusal(.tooManyGroups(limit: StructureCells.mostGroups), locale: locale)
        }
        groups.append(Group(id: id, name: name.isEmpty ? "Group \(id + 1)" : name))
        move(object, to: id)
    }
    private func dropEmptyGroups() {
        let used = Set(objects.map(\.group)), left = groups.filter { used.contains($0.id) }
        if !left.isEmpty, left != groups { groups = left }
    }

    // MARK: the way back

    private func keepView() {
        guard !objects.isEmpty, root != nil else { return }
        past.append(View(root: root, objects: objects, opened: opened))
        if past.count > 100 { past.removeFirst() }
    }
    func back() {
        guard let last = past.popLast() else { return }
        // Groups can have gone since.
        let groups = Set(groups.map(\.id)), first = self.groups.first?.id ?? 0
        objects = last.objects.map { object in
            var object = object
            if !groups.contains(object.group) { object.group = first }
            return object
        }
        (root, opened, note) = (last.root, last.opened, nil)
        changed()
    }

    // MARK: structures

    func freeName() -> String {
        var number = list.shared.count + 1
        while !list.shared(named: "Structure \(number)").isEmpty { number += 1 }
        return "Structure \(number)"
    }

    /// Of what lies at the addresses now; empty when there are none.
    @discardableResult
    func guessStructure(named name: String) -> Task<Void, Never> {
        let start = startGuessing(), addresses = objects.map(\.address)
        return Task { [weak self] in
            let guesses = addresses.isEmpty ? [] : await self?.guess(at: addresses)
            guard let self, start.turn == turn else { return }
            endGuessing(start)
            guard start.number == lastGuess, let guesses else { return }
            guard start.edition == edition else {
                // An address came or went meanwhile. A structure chosen meanwhile stays.
                if root == nil, !objects.isEmpty { guessStructure(named: name) }
                return
            }
            var new: StructureID?
            act { list throws(StructureRefusal) in new = try list.addStructure(named: name, guesses.map(\.field)) }
            if let new { choose(new) }
        }
    }

    func choose(_ id: StructureID) {
        guard list.name(of: id) != nil else { return }
        (root, opened) = (id, StructureOpened())
        changed()
    }
    func delete(_ id: StructureID) { act { list throws(StructureRefusal) in try list.delete(id) } }
    func structureName(_ id: StructureID) -> String {
        let name = ProcessText.shown(list.name(of: id) ?? "")
        return name.isEmpty ? "Structure of a field" : name.count > 20 ? name.prefix(19) + "\u{2026}" : name
    }

    // MARK: fields, each act one step of the undo

    /// `steps`: how many of the core it takes at most.
    @discardableResult
    func act(named name: String? = nil, _ body: (inout StructureList) throws(StructureRefusal) -> Void) -> Bool {
        var new = list, steps = 0
        // Counted by what can be undone: an act without a difference is none.
        do throws(StructureRefusal) { try body(&new) } catch {
            note = StructureWords.refusal(error, locale: locale)
            return false
        }
        note = nil
        steps = Self.steps(from: list, to: new)
        // Nothing differs: the steps it may have made are not kept, or a later undo would take them back in place of its own.
        guard steps > 0 else { return true }
        list = new
        actNames[undoSizes.count] = name
        undoSizes.append(steps)
        redoSizes = []
        changed()
        return true
    }

    /// The structures say no number of their steps: they are taken back in a copy until the fields are those from before.
    private static func steps(from old: StructureList, to new: StructureList) -> Int {
        var copy = new, count = 0
        while count < 16, !isSame(copy, old), copy.undo() { count += 1 }
        return count
    }
    private static func isSame(_ a: StructureList, _ b: StructureList) -> Bool { a.saved == b.saved }

    func undo() {
        guard let count = undoSizes.popLast(), step(count, { $0.undo() }) else { return }
        redoSizes.append(count)
        changed()
    }
    func redo() {
        guard let count = redoSizes.popLast(), step(count, { $0.redo() }) else { return }
        undoSizes.append(count)
        changed()
    }
    private func step(_ count: Int, _ go: (inout StructureList) -> Bool) -> Bool {
        var new = list
        for _ in 0..<count { guard go(&new) else { return false } }
        (list, note) = (new, nil)
        return true
    }
    var undoTitle: String? { undoSizes.last.flatMap { $0 > 1 ? actNames[undoSizes.count - 1] ?? "Guess Again" : list.undoAct.map { StructureWords.act($0, locale: locale) } } }
    var redoTitle: String? { redoSizes.last.flatMap { $0 > 1 ? actNames[undoSizes.count] ?? "Guess Again" : list.redoAct.map { StructureWords.act($0, locale: locale) } } }

    func ids(_ rows: IndexSet) -> Set<StructureFieldID> { Set(rows.compactMap { row($0)?.id.fields.last }) }
    func change(_ ids: Set<StructureFieldID>, _ edit: StructureEdit) { act { list throws(StructureRefusal) in try list.change(ids, edit) } }
    func delete(_ ids: Set<StructureFieldID>) { act { list throws(StructureRefusal) in try list.delete(ids) } }
    func addBehind(_ id: StructureFieldID) { act { list throws(StructureRefusal) in _ = try list.add(behind: id) } }

    /// Behind the last byte of the structure.
    func end(of id: StructureID, _ depth: Int = 0) -> Int64 {
        guard depth < list.limits.depth else { return 0 }
        return list.fields(of: id).compactMap { list[$0] }.map { field in
            let size: Int64 = if case .inner(let inner) = field.type { end(of: inner, depth + 1) } else { Int64(field.type.size) }
            let (sum, isOver) = field.offset.addingReportingOverflow(size)
            return isOver ? .max : sum
        }.max().map { max($0, 0) } ?? 0
    }

    /// The next bytes behind the structure.
    @discardableResult
    func more() -> Task<Void, Never>? {
        guard let root, case .more = tail else { return nil }
        return guessInto(root, from: end(of: root), length: Self.length) { list, guesses throws(StructureRefusal) in try list.addGuesses(guesses, to: root) }
    }
    @discardableResult
    func fillGaps() -> Task<Void, Never>? {
        guard let root, let first = list.gaps(in: root).first else {
            note = StructureWords.refusal(.noGaps, locale: locale)
            return nil
        }
        let length = Int(clamping: Int128(end(of: root)) - Int128(first.offset))
        return guessInto(root, from: first.offset, length: min(max(length, 1), StructureGuessLimits().length)) { list, guesses throws(StructureRefusal) in
            try list.fillGaps(in: root, with: guesses)
        }
    }
    /// The types of these fields of the structure that is shown, from what lies there now.
    @discardableResult
    func guessAgain(_ ids: Set<StructureFieldID>) -> Task<Void, Never>? {
        guard let root else { return nil }
        let own = ids.filter { list.structure(of: $0) == root }, fields = own.compactMap { list[$0] }.filter { $0.type.size > 0 }
        guard let low = fields.map(\.offset).min(), let high = fields.map({ Int128($0.offset) + Int128($0.type.size) }).max() else {
            note = "Choose fields of the structure itself."
            return nil
        }
        // What lies between the chosen fields and is not chosen stays.
        var without = list
        guard (try? without.delete(own)) != nil else { return nil }
        let length = min(Int(clamping: high - Int128(low)), StructureGuessLimits().length)
        return guessInto(root, from: low, length: length, taken: without.taken(in: root, from: low, length: length)) { list, guesses throws(StructureRefusal) in
            try list.delete(own)
            try list.addGuesses(guesses, to: root)
        }
    }

    private func guessInto(_ id: StructureID, from: Int64, length: Int, taken: [Range<Int64>]? = nil,
                           _ body: @escaping (inout StructureList, [StructureGuess]) throws(StructureRefusal) -> Void) -> Task<Void, Never>? {
        guard stand == .open, !isGuessing, !objects.isEmpty else { return nil }
        let start = startGuessing(), addresses = objects.map(\.address), taken = taken ?? list.taken(in: id, from: from, length: length)
        return Task { [weak self] in
            let guesses = await self?.guess(at: addresses, from: from, length: length, taken: taken)
            guard let self, start.turn == turn else { return }
            endGuessing(start)
            guard let guesses else { return }
            // Fields that came meanwhile stay: the core looks at them again.
            act { list throws(StructureRefusal) in try body(&list, guesses) }
        }
    }

    // MARK: pointers

    /// Opens or closes what lies below a row, in all columns. Where nothing is known, it is guessed from all of them.
    @discardableResult
    func toggle(_ number: Int) -> Task<Void, Never>? {
        guard let row = row(number), canOpen(row) else { return nil }
        note = nil
        if row.isOpen {
            opened.close(row.id)
            changed()
            return nil
        }
        if row.canOpen {
            open(row.id)
            return nil
        }
        return follow(row, number) { model, _ in model.open(row.id) }
    }
    private func open(_ id: StructureRowID) {
        do throws(StructureRefusal) { try opened.open(id, limits: list.limits) } catch { return note = StructureWords.refusal(error, locale: locale) }
        changed()
    }

    /// What a row leads to, or holds, instead of what is shown. Addresses from which it leads nowhere are left out.
    @discardableResult
    func openHere(_ number: Int) -> Task<Void, Never>? {
        guard let row = row(number), canOpen(row) else { return nil }
        note = nil
        return follow(row, number) { model, targets in
            guard let field = row.id.fields.last.flatMap({ model.list[$0] }), let new = field.type.structure else { return }
            var into: Int128 = 0
            if case .pointer(let link?) = field.type { into = Int128(link.into) }
            let left = model.objects.compactMap { old -> ProcessLabObject? in
                guard let target = targets[old.id], let at = ProcessLabStructureReads.address(target, -into) else { return nil }
                return model.newObject(at, name: old.name, group: old.group)
            }
            guard !left.isEmpty else { return }
            let lost = model.objects.count - left.count
            model.keepView()
            (model.objects, model.root, model.opened) = (left, new, StructureOpened())
            model.changed()
            if lost > 0 { model.note = lost == 1 ? "1 address is left out: its pointer leads nowhere." : "\(model.number(lost)) addresses are left out: their pointers lead nowhere." }
        }
    }

    /// Where the row leads in each object. A pointer without a structure gets one, guessed.
    private func follow(_ row: StructureRow, _ number: Int, _ done: @escaping @MainActor (ProcessLabStructures, [Int: UInt64]) -> Void) -> Task<Void, Never>? {
        guard stand == .open, !isGuessing, let field = row.id.fields.last else { return nil }
        let start = startGuessing()
        return Task { [weak self] in
            let reads = await self?.look(at: row, number: number)
            var targets: [Int: UInt64] = [:], numbers: [UInt64] = []
            if let reads, let columns = reads.pages.first.map({ _ in reads.columns(of: 0) }), let page = reads.pages.first {
                for (object, column) in zip(reads.objects, columns) {
                    if case .inner = row.field.type { targets[object.id] = reads.address(of: row, in: object) } else {
                        let bytes = page.bytes(of: 0, in: column.pieces)
                        targets[object.id] = bytes.flatMap(ProcessLabStructureReads.pointer)
                        if let number = ProcessLabKinds.number(bytes) { numbers.append(number) }
                    }
                }
            }
            var guesses: [StructureGuess]?
            if !row.canOpen, !targets.isEmpty {
                guesses = await self?.guess(at: reads?.objects.compactMap { targets[$0.id] } ?? [], length: self?.length(behind: numbers) ?? Self.length)
                // Nothing there can be read, in no object.
                if let all = guesses, all.allSatisfy({ $0.reason == .unreadable }) { targets = [:] }
            }
            guard let self, start.turn == turn else { return }
            endGuessing(start)
            guard reads != nil, start.edition == edition else { return }
            guard !targets.isEmpty else { return note = "This pointer leads nowhere." }
            if !row.canOpen {
                guard let guesses else { return }
                guard act({ list throws(StructureRefusal) in _ = try list.addLocal(guesses.map(\.field), to: field) }) else { return }
            }
            done(self, targets)
        }
    }

    // MARK: into the kept list

    /// Why a row cannot be kept; nil: it can.
    func whyNotKeep(_ row: StructureRow) -> String? {
        if case .value = row.field.type { return nil }
        if case .pointer = row.field.type { return nil }
        return "The kept list holds numbers only."
    }
    @discardableResult
    func keepIt(_ number: Int, _ object: Int) -> Task<Void, Never>? {
        guard let row = row(number), let object = objects.first(where: { $0.id == object }), whyNotKeep(row) == nil else { return nil }
        let mine = turn
        return Task { [weak self] in
            // A place behind a pointer needs to know where it leads now.
            let reads = row.path.pointers.isEmpty ? nil : await self?.look(at: row, number: number)
            guard let self, mine == turn else { return }
            let followed = reads?.leads[.init(object: object.id, pointers: row.path.pointers)] ?? nil
            do throws(StructureRefusal) {
                let place = try row.path.place(from: libraries()?.place(of: object.address) ?? .address(object.address), followed: followed)
                var kind = ValueType.uint64, show = KeptShow.hex
                if case .value(let own) = row.field.type { (kind, show) = (own, row.field.show) }
                note = keep([KeptContent(name: row.field.name, data: KeptData(place: place, kind: kind, show: show))]) ? "Kept 1." : "The kept list did not take it."
            } catch { note = StructureWords.refusal(error, locale: locale) }
        }
    }

    // MARK: the line to type in

    func ask(_ kind: ProcessLabStructureForm.Kind) {
        var new = ProcessLabStructureForm(kind: kind)
        switch kind {
        case .object(let id): new.text = objects.first { $0.id == id }?.name ?? ""
        case .group(let id): new.text = groups.first { $0.id == id }?.name ?? ""
        case .rename(let id): new.text = list.name(of: id) ?? ""
        case .newStructure: new.text = freeName()
        case .fields(let ids):
            let fields = ids.compactMap { list[$0] }, names = Set(fields.map(\.name))
            guard let first = fields.first else { return }
            new.text = names.count == 1 ? first.name : ""
            if fields.count == 1 { new.offset = StructureWords.offset(first.offset) }
        case .newField: new.offset = root.map { StructureWords.offset(end(of: $0)) } ?? ""
        case .move: new.offset = "+8"
        case .ways: (new.text, new.offset) = ("\(waysWork.settings.bytes)", "\(waysWork.settings.steps)")
        case .address, .newGroup: break
        }
        form = new
    }
    func leaveForm() { form = nil }

    func enterForm() {
        guard let now = form else { return }
        if now.kind == .ways {
            if let why = startWays(bytes: now.text, steps: now.offset) { return fail(why) }
            return form = nil
        }
        let text = now.text.trimmingCharacters(in: .whitespacesAndNewlines), offset = now.hasOffset ? ProcessLabStructureText.offset(now.offset) : nil
        if now.hasOffset, offset == nil { return fail("Type the offset as a hexadecimal number, as in +18.") }
        if text.unicodeScalars.count > list.limits.name { return fail(StructureWords.refusal(.nameTooLong(limit: list.limits.name), locale: locale)) }
        var isDone = true
        switch now.kind {
        case .address:
            let (found, why) = readAddress(text)
            guard let found else { return fail(why ?? "") }
            add([found])
        case .object(let id): if let at = objects.firstIndex(where: { $0.id == id }) { objects[at].name = text; onRows() }
        case .group(let id): if let at = groups.firstIndex(where: { $0.id == id }), !text.isEmpty { groups[at].name = text; onRows() }
        case .newGroup(let object): newGroup(object, text)
        case .newStructure:
            guard !text.isEmpty else { return fail(StructureWords.refusal(.nameMissing, locale: locale)) }
            guessStructure(named: text)
        case .rename(let id): isDone = act { list throws(StructureRefusal) in try list.rename(id, to: text) }
        case .fields(let ids):
            var edit = StructureEdit(offset: offset)
            // An untouched name does not go to the other fields.
            if ids.count == 1 || !text.isEmpty { edit.name = text }
            isDone = act { list throws(StructureRefusal) in try list.change(ids, edit) }
        case .newField:
            guard let root, let offset else { return }
            isDone = act { list throws(StructureRefusal) in _ = try list.add([StructureField(offset: offset, name: text, type: .value(.int32))], to: root) }
        case .ways: break       // above
        case .move(let id):
            guard let offset else { return }
            isDone = act { list throws(StructureRefusal) in try list.moveOffsets(from: id, by: offset) }
        }
        if isDone { form = nil } else { form?.fault = note }
    }

    private func fail(_ why: String) { form?.fault = why }

    /// Typed as everywhere in the lab.
    func readAddress(_ text: String) -> (address: UInt64?, fault: String?) {
        do throws(PlaceRefusal) {
            let place = try PlaceReader(libraries: libraries(), hasParent: false).read(text).place
            if case .at(let address) = place.workedOut(in: libraries(), parent: nil) { return (address, nil) }
            return (nil, "This address is not there now.")
        } catch { return (nil, PlaceWords.refusal(error.reason, locale: locale)) }
    }

    // MARK: menus, made when they are opened

    private static func menu(_ items: [NSMenuItem] = []) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.items = items
        return menu
    }
    private func item(_ title: String, isOn: Bool = false, isEnabled: Bool = true, hint: String? = nil, _ run: @escaping @MainActor (ProcessLabStructures) -> Void) -> NSMenuItem {
        let item = ProcessMenuItem(title: title) { [weak self] in if let self { run(self) } }
        (item.state, item.isEnabled, item.toolTip) = (isOn ? .on : .off, isEnabled, hint)
        return item
    }
    private func below(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        (item.submenu, item.isEnabled) = (Self.menu(items), !items.isEmpty)
        return item
    }

    func structuresMenu() -> NSMenu {
        var items = list.shared.map { id in item(structureName(id), isOn: id == root) { $0.choose(id) } }
        if !items.isEmpty { items.append(.separator()) }
        items.append(item("New Structure\u{2026}", isEnabled: stand == .open) { $0.ask(.newStructure) })
        if let root, list.owner(of: root) == nil {
            items.append(item("Rename\u{2026}") { $0.ask(.rename(root)) })
            items.append(item("Delete", hint: StructureWords.delete(uses: list.uses(of: root), locale: locale)) { $0.delete(root) })
        }
        return Self.menu(items + steps)
    }
    private var steps: [NSMenuItem] {
        [.separator(), item("Undo" + (undoTitle.map { " " + $0 } ?? ""), isEnabled: undoTitle != nil) { $0.undo() },
         item("Redo" + (redoTitle.map { " " + $0 } ?? ""), isEnabled: redoTitle != nil) { $0.redo() }]
    }

    func objectsMenu() -> NSMenu {
        let addresses = ordered.map { object in
            let to = groups.map { group in item(groupName(group.id), isOn: group.id == object.group) { $0.move(object.id, to: group.id) } }
            return below(title(object), [item("Name\u{2026}") { $0.ask(.object(object.id)) },
                                         below("Group", to + [.separator(), item("New Group\u{2026}") { $0.ask(.newGroup(object.id)) }]),
                                         item(Self.belowTitle, isEnabled: whyNoBelow == nil, hint: whyNoBelow) { $0.askBelow(object.id) },
                                         item("Remove", isEnabled: objects.count > 1, hint: objects.count > 1 ? nil : "The last address stays") { $0.remove(object.id) }])
        }
        let named = groups.map { group in item("Rename \(groupName(group.id))\u{2026}") { $0.ask(.group(group.id)) } }
        return Self.menu([item("Add Address\u{2026}", isEnabled: stand == .open) { $0.ask(.address) }, .separator()] + addresses + (named.isEmpty ? [] : [.separator()] + named))
    }

    static let types: [StructureType] = ValueType.allCases.map { .value($0) } + [.pointer(nil), .text(16), .text(32), .text(64), .wideText(32), .bytes(8), .bytes(16), .bytes(64)]

    /// `object`: the column that was clicked; nil: the first one, for the fields themselves.
    func rowMenu(_ rows: IndexSet, _ object: Int?) -> NSMenu {
        let ids = ids(rows), chosen = rows.compactMap { row($0) }, one = chosen.count == 1 ? chosen.first : nil, number = rows.first ?? 0
        guard !chosen.isEmpty, let column = object.flatMap({ id in objects.first { $0.id == id } }) ?? ordered.first else { return Self.menu([item("New Field\u{2026}", isEnabled: root != nil) { $0.ask(.newField) }] + steps) }
        var items: [NSMenuItem] = []
        if let one, canOpen(one) {
            items += [item(one.isOpen ? "Close" : "Open", isEnabled: one.isOpen || one.canOpen || stand == .open) { _ = $0.toggle(number) },
                      item("Open in This Window", isEnabled: stand == .open) { _ = $0.openHere(number) }, .separator()]
        }
        items.append(item("Change Field\(ids.count == 1 ? "" : "s")\u{2026}") { $0.ask(.fields(ids)) })
        let kinds = Self.types.map { type in item(StructureWords.type(type, locale: locale), isOn: chosen.allSatisfy { $0.field.type == type }) { $0.change(ids, StructureEdit(type: type)) } }
        if one != nil { preview(number, column.id, kinds) }
        items.append(below("Type", kinds))
        let values = chosen.compactMap { row -> ValueType? in if case .value(let kind) = row.field.type { kind } else { nil } }
        items.append(below("Show Value", values.count != chosen.count ? [] : KeptShow.allCases.map { show in
            item(KeptWords.show(show), isOn: chosen.allSatisfy { $0.field.show == show }, isEnabled: values.allSatisfy(show.fits)) { $0.change(ids, StructureEdit(show: show)) }
        }))
        items.append(item("Guess Again", isEnabled: stand == .open) { _ = $0.guessAgain(ids) })
        items += [.separator(), item("New Field\u{2026}") { $0.ask(.newField) }]
        if let id = one?.id.fields.last {
            items += [item("Add Field Behind") { $0.addBehind(id) }, item("Move This and All Below\u{2026}") { $0.ask(.move(id)) }]
        }
        items += [item("Fill Gaps", isEnabled: stand == .open) { _ = $0.fillGaps() }, item("Delete") { $0.delete(ids) }, .separator()]
        let why = one.map(whyNotKeep) ?? "Choose one field."
        items += [item("Keep It", isEnabled: why == nil, hint: why ?? "Puts this field of \(title(column)) into the kept list") { _ = $0.keepIt(number, column.id) },
                  item("Copy") { _ = $0.copy(rows) }, .separator(),
                  item(Self.belowTitle, isEnabled: whyNoBelow == nil, hint: whyNoBelow ?? "Looks for a text, a number or an address in \(title(column)) and behind its pointers") { $0.askBelow(column.id) }]
        return Self.menu(items + steps)
    }

    /// Each type with how the bytes would read. They come a moment after the menu.
    @discardableResult
    func preview(_ number: Int, _ object: Int, _ items: [NSMenuItem]) -> Task<Void, Never>? {
        guard stand == .open, let row = row(number), let object = objects.first(where: { $0.id == object }) else { return nil }
        let mine = turn
        return Task { [weak self] in
            guard let reads = await self?.look(at: row, number: number), let at = reads.address(of: row, in: object), at <= UInt64.max - 64,
                  let self, mine == turn else { return }
            let bytes = (await session.values((0..<64).map { MemorySpot(address: at + $0, count: 1) }) ?? []).prefix { $0?.count == 1 }.compactMap { $0?.first }
            guard mine == turn else { return }
            for (item, type) in zip(items, Self.types) {
                let text = bytes.count >= type.size ? ProcessLabStructureText.value(Array(bytes.prefix(type.size)), type, .usual, locale) : KeptTableWords.unread
                item.title = "\(StructureWords.type(type, locale: locale)):  \(text.count > 40 ? text.prefix(40) + "\u{2026}" : text)"
            }
        }
    }
}
