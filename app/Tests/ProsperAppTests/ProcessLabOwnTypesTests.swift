import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3573: the sheet of the own types, their text in the settings, and the rows that follow them. Nothing of a real program.
@MainActor
final class ProcessLabOwnTypesTests: XCTestCase {
    private static let us = Locale(identifier: "en_US"), id = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!
    private final class Settings { var text: String?, saves = 0 }

    private func type(_ name: String = "Health", _ kind: ValueType = .int32, _ formula: String = "value / 8", back: String? = nil, turned: Bool = false, id: UUID = id) throws -> OwnType {
        try OwnType(id: id, name: name, type: kind, isTurned: turned, formula: formula, back: back)
    }
    private func store(_ settings: Settings, _ all: [OwnType] = []) throws -> ProcessLabOwnTypes {
        let store = ProcessLabOwnTypes(load: { settings.text }, save: { settings.text = $0; settings.saves += 1 })
        try store.change(delete: [], put: all)
        settings.saves = 0
        return store
    }
    private func form(_ store: ProcessLabOwnTypes, _ locale: Locale = us) -> ProcessLabTypesForm { ProcessLabTypesForm(store, locale: locale) }
    private func rig(_ store: ProcessLabOwnTypes, _ types: [OwnType]) -> (KeptTableRig, [KeptID]) {
        let rig = KeptTableRig()
        store.join(rig.model)
        rig.model.undoManager = { [unowned rig] in rig.undo }
        let ids = rig.event { rig.model.add(types.enumerated().map { KeptContent(name: "r\($0.offset)", data: KeptData(place: .address(0x2000 + UInt64($0.offset) * 16), kind: .ownType($0.element))) }) }
        return (rig, ids)
    }
    private func kinds(_ rig: KeptTableRig, _ ids: [KeptID]) -> [OwnType?] { ids.map { rig.model.list[$0]?.data?.kind.asOwnType } }
    private func faults(_ form: ProcessLabTypesForm) -> [ProcessLabTypesForm.Field: String] { form.draft.map { form.faults($0, form.look($0)) } ?? [:] }

    // MARK: make, change, delete

    func testATypeIsMadeChangedAndDeleted() throws {
        let settings = Settings(), store = try store(settings), new = form(store)
        var closed = 0
        new.onClose = { closed += 1 }
        XCTAssertNil(new.draft)
        new.add()
        new.set(\.name, "Health")
        new.set(\.formula, "value / 8")
        XCTAssertNil(settings.text, "nothing before Save")
        new.save()
        XCTAssertEqual(closed, 1)
        let made = try XCTUnwrap(store.kept.types.all.first)
        XCTAssertEqual([made.name, made.formula, made.back], ["Health", "value / 8", "value * 8"])
        XCTAssertEqual(made.type, .int32)

        let change = form(store)
        change.set(\.type, .uint16)
        change.set(\.isTurned, true)
        change.set(\.formula, "abs(value)")
        change.set(\.back, "value + 0")
        change.save()
        let changed = try XCTUnwrap(store.kept.types.all.last)
        XCTAssertEqual(changed, try type("Health", .uint16, "abs(value)", back: "value + 0", turned: true, id: made.id))
        XCTAssertEqual(store.kept.types.all.count, 1)

        let gone = form(store)
        gone.delete()
        XCTAssertEqual(store.kept.types.all.count, 1, "nothing before Save")
        gone.save()
        XCTAssertEqual(store.kept.types.all, [])
        XCTAssertEqual(settings.saves, 3)
        form(store).save()
        XCTAssertEqual(settings.saves, 3, "nothing was changed")
    }

    func testNothingIsSavedWhileAFieldHasAFault() throws {
        let settings = Settings(), store = try store(settings, [type(), type("Mana", id: UUID())]), form = form(store)
        var closed = 0
        form.onClose = { closed += 1 }
        let before = settings.text
        form.set(\.name, " mana ")
        XCTAssertEqual(faults(form), [.name: OwnTypeWords.fault(.taken, locale: Self.us)])
        form.set(\.formula, "value >")
        XCTAssertEqual(Set(faults(form).keys), [.name, .formula], "each at its field")
        form.set(\.name, "Life")
        form.set(\.formula, "abs(value)")
        form.set(\.back, "valu")
        XCTAssertEqual(Set(faults(form).keys), [.back])
        form.add()
        XCTAssertEqual(faults(form), [:], "an empty field is no fault before Save")
        let new = form.chosen
        form.save()
        XCTAssertNotEqual(form.chosen, new, "the first that is wrong is shown")
        form.set(\.back, "")
        form.save()
        XCTAssertEqual(form.chosen, new)
        XCTAssertEqual(Set(faults(form).keys), [.name, .formula])
        XCTAssertEqual(settings.text, before)
        XCTAssertEqual(closed, 0)
        form.delete()
        form.save()
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(store.kept.types.all.map(\.name), ["Life", "Mana"])
    }

    func testTwoTypesMayChangeTheirNamesAndThereAre64AtMost() throws {
        let settings = Settings(), all = try (1...64).map { try type("Type \($0)", id: UUID()) }, store = try store(settings, all), form = form(store)
        XCTAssertFalse(form.mayAdd)
        form.add()
        XCTAssertEqual(form.drafts.count, 64)
        XCTAssertEqual(form.refusal, OwnTypeWords.fault(.tooMany(limit: 64), locale: Self.us))
        XCTAssertThrowsError(try store.change(delete: [], put: [type("More", id: UUID())])) { XCTAssertEqual($0 as? ProcessLabOwnTypes.Refusal, .fault(.tooMany(limit: 64))) }
        form.set(\.name, "Type 2")
        form.chosen = all[1].id
        form.set(\.name, "Type 1")
        form.chosen = all[63].id
        form.delete()
        XCTAssertTrue(form.mayAdd)
        form.add()
        form.set(\.name, "New")
        form.set(\.formula, "value")
        form.save()
        let names = store.kept.types.all.map(\.name)
        XCTAssertEqual(names.count, 64)
        XCTAssertEqual(names.prefix(3) + names.suffix(1), ["Type 2", "Type 1", "Type 3", "New"])
    }

    // MARK: the check

    func testOneNumberIsTriedThereAndBack() throws {
        func words(_ type: OwnType, _ text: String, _ locale: Locale = Self.us) throws -> String { ProcessLabTypesView.words(try type.check(text, locale: locale)) }
        XCTAssertEqual(try words(type(), "96"), "is shown as 12, and back: 96")
        XCTAssertEqual(try words(type(turned: true), "96"), "is shown as 12, and back: 96", "the number, whatever way its bytes lie")
        XCTAssertEqual(try words(type(), "100"), "is shown as 12, and back: 96, another number")
        XCTAssertEqual(try words(type("Size", .int32, "abs(value)"), "-5"), "is shown as 5")
        XCTAssertEqual(try words(type("Share", .int32, "100 / value"), "0"), OwnTypeWords.miss(.noAnswer))
        let german = Locale(identifier: "de_DE"), half = try type("Half", .double, "value / 2")
        XCTAssertEqual(try words(half, "2,5", german), "is shown as 1,25, and back: 2,5")
        XCTAssertEqual(try words(half, "2.5"), "is shown as 1.25, and back: 2.5")
        XCTAssertThrowsError(try half.check("x", locale: german))
        let form = form(try store(Settings(), [type()]))
        form.number = "x"
        guard case .failure(let miss) = form.check(try type()) else { return XCTFail("x is no number") }
        XCTAssertEqual(miss, .typed(.notANumber))
    }

    // MARK: the rows

    func testRowsOfADeletedTypeKeepIt() throws {
        let health = try type(), store = try store(Settings(), [health]), (rig, ids) = rig(store, [health, health]), form = form(store)
        form.delete()
        XCTAssertEqual(form.farewell, "\u{201C}Health\u{201D} goes when you save. 2 rows use it and keep what they had.")
        form.save()
        XCTAssertEqual(store.kept.types.all, [])
        XCTAssertEqual(kinds(rig, ids), [health, health])
        XCTAssertEqual(ProcessLabTypesWords.farewell(["a", "b"], rows: 1, locale: Self.us), "2 types go when you save. 1 row uses them and keeps what it had.")
        XCTAssertEqual(ProcessLabTypesWords.farewell(["a"], rows: 0, locale: Self.us), "\u{201C}a\u{201D} goes when you save. No row in the list uses it.")
    }

    func testChangedTypesReachEveryOpenListAsOneActEach() throws {
        let health = try type(), mana = try type("Mana", id: UUID()), store = try store(Settings(), [health, mana])
        let (a, inA) = rig(store, [health, mana, health]), (b, inB) = rig(store, [mana, health]), form = form(store)
        form.set(\.name, "Life")
        form.chosen = mana.id
        form.set(\.formula, "value / 4")
        a.event { b.event { form.save() } }
        let life = try type("Life"), newMana = try type("Mana", .int32, "value / 4", id: mana.id)
        XCTAssertEqual(kinds(a, inA), [life, newMana, life])
        XCTAssertEqual(kinds(b, inB), [newMana, life])
        a.undo.undo()
        XCTAssertEqual(kinds(a, inA), [health, mana, health], "one step for both types")
        XCTAssertEqual(kinds(b, inB), [newMana, life], "each list for itself")
        b.undo.undo()
        XCTAssertEqual(kinds(b, inB), [mana, health])
        a.undo.redo()
        XCTAssertEqual(kinds(a, inA), [life, newMana, life])
        XCTAssertEqual(store.kept.types.all, [life, newMana], "an undo in a list leaves the settings")
    }

    func testRowsWithAnotherVersionWaitForThePerson() throws {
        let health = try type(), older = try type("Health", .int32, "value / 4"), store = try store(Settings(), [health])
        let (rig, ids) = rig(store, [older, health]), form = form(store), draft = try XCTUnwrap(form.draft)
        XCTAssertEqual(form.others(draft), 1)
        XCTAssertEqual(ProcessLabTypesWords.others(1, isEdited: false, locale: Self.us), "1 row in the list has another version of this type.")
        XCTAssertEqual(kinds(rig, ids), [older, health], "opening changes nothing")
        rig.event { form.useMine() }
        XCTAssertEqual(kinds(rig, ids), [health, health])
        XCTAssertEqual(form.others(draft), 0)
        rig.undo.undo()
        XCTAssertEqual(kinds(rig, ids), [older, health])
        XCTAssertEqual(rig.model.offeredTypes.map(\.title), ["Health, own type, 4 bytes: value / 4", "Health, own type, 4 bytes: value / 8"], "told apart")
    }

    func testAListThatIsGoneIsNotHeld() throws {
        let store = try store(Settings())
        try autoreleasepool { _ = rig(store, [try type()]) }
        XCTAssertEqual(store.lists.count, 0)
        XCTAssertEqual(store.counts, [:])
    }

    // MARK: the settings

    func testWhatCannotBeReadStaysInTheSettings() throws {
        let newer = #"{"version": 2, "id": "x", "name": "Later", "more": [1.50, null]}"#
        let settings = Settings(), store = try store(settings)
        settings.text = #"[\#(newer), {"version": 1, "id": "\#(Self.id.uuidString)", "name": "Health", "type": "int32", "formula": "value / 8"}, 7]"#
        let form = form(store)
        XCTAssertEqual(form.drafts.map(\.name), ["Health"])
        XCTAssertEqual(form.kept.leftCount, 2)
        XCTAssertEqual(ProcessLabTypesWords.left(2, locale: Self.us), "2 entries in the settings cannot be read. They stay there as they are.")
        form.delete()
        form.save()
        let limits = KeptFileLimits(), now = try KeptJSONReader.read(Array(try XCTUnwrap(settings.text).utf8), limits: limits)
        XCTAssertEqual(now, .array([try KeptJSONReader.read(Array(newer.utf8), limits: limits), .number("7")]))
    }

    func testATextThatIsNoListIsKeptAsOneEntry() throws {
        for rubbish in ["not a list", #"{"a": 1}"#, "[1, 2", "[{\"a\": 1, \"a\": 2}]"] {
            let settings = Settings(), store = try store(settings)
            settings.text = rubbish
            XCTAssertEqual(store.kept.leftCount, 1, rubbish)
            for name in ["Health", "Life"] { try store.change(delete: [], put: [type(name)]) }
            XCTAssertEqual(store.kept.types.all.map(\.name), ["Life"])
            XCTAssertEqual(store.kept.raw, [.text(rubbish)], "once, however often is saved")
        }
        XCTAssertEqual(OwnTypesKept(reading: " \n").leftCount, 0)
    }

    func testEntriesBehindTheLimitStay() throws {
        let all = try (1...70).map { KeptJSON.object(["version": .number("1"), "id": .text(UUID().uuidString), "name": .text("Type \($0)"), "type": .text("int32"), "formula": .text("value")]) }
        let text = String(decoding: try KeptJSONWriter.write(.array(all), limits: KeptFileLimits()), as: UTF8.self), kept = OwnTypesKept(reading: text)
        XCTAssertEqual(kept.types.all.count, 64)
        XCTAssertEqual(kept.leftCount, 6)
        XCTAssertEqual(OwnTypesKept(reading: try kept.written()), kept)
    }

    func testATextThatIsTooLongIsLeftAlone() throws {
        let settings = Settings(), store = try store(settings), long = String(repeating: "x", count: OwnTypesKept.limit + 1)
        settings.text = long
        XCTAssertThrowsError(try store.change(delete: [], put: [type()])) { XCTAssertEqual($0 as? ProcessLabOwnTypes.Refusal, .tooLong) }
        XCTAssertFalse(form(store).mayAdd)
        // Read, but with one more type it is too long.
        settings.text = String(repeating: "x", count: OwnTypesKept.limit - 20)
        XCTAssertThrowsError(try store.change(delete: [], put: [type()])) { XCTAssertEqual($0 as? ProcessLabOwnTypes.Refusal, .tooLong) }
        XCTAssertEqual(settings.saves, 0)
    }

    func testWhatAnotherProsperSavedMeanwhileStays() throws {
        let settings = Settings(), health = try type(), mana = try type("Mana", id: UUID()), store = try store(settings, [health, mana]), form = form(store)
        form.set(\.formula, "value / 2")
        let other = ProcessLabOwnTypes(load: { settings.text }, save: { settings.text = $0 })
        try other.change(delete: [mana.id], put: [type("Food", id: UUID())])
        form.save()
        XCTAssertEqual(store.kept.types.all.map(\.name), ["Health", "Food"])
        XCTAssertEqual(store.kept.types.all.first?.formula, "value / 2")
        // A name that is taken there by now is said at the field.
        let late = self.form(store)
        late.set(\.name, "Gold")
        try other.change(delete: [], put: [type("Gold", id: UUID())])
        late.save()
        XCTAssertEqual(faults(late), [.name: OwnTypeWords.fault(.taken, locale: Self.us)])
        XCTAssertEqual(store.kept.types.all.map(\.name), ["Health", "Food", "Gold"])
    }

    func testTheKeyOfTheSettings() {
        let key = "processLabOwnTypes", saved = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(saved, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertNil(Preferences.processLabOwnTypes)
        Preferences.processLabOwnTypes = "[]"
        XCTAssertEqual(Preferences.defaults.string(forKey: key), "[]")
        Preferences.defaults.set(["a": 1], forKey: key)
        XCTAssertEqual(Preferences.processLabOwnTypes.map { OwnTypesKept(reading: $0).leftCount }, 1, "not taken for nothing")
        XCTAssertThrowsError(try ControlSettings.setting(key), "no command writes it")
    }

    // MARK: names for values

    /// QA on #3568: a type without a way back.
    func testNamesForValuesGoByTheShownNumber() throws {
        for (type, bytes) in [(try type("Size", .int32, "abs(value)"), [UInt8]([0xFB, 0xFF, 0xFF, 0xFF])), (try type("Fifth", .int32, "value / 10"), [53, 0, 0, 0])] {
            var data = KeptData(place: .address(0x10), kind: .ownType(type))
            data.choices = try data.readChoices("4 = Four\n5 = Five")
            XCTAssertEqual(data.choices.map(\.name), ["Four", "Five"])
            XCTAssertEqual(data.choice(for: bytes)?.name, "Five", type.name)
        }
        let size = KeptData(place: .address(0x10), kind: .ownType(try type("Size", .int32, "abs(value)")))
        XCTAssertThrowsError(try size.readChoices("x = Odd"))
        XCTAssertThrowsError(try size.readChoices("5 = a\n5 = b")) { XCTAssertEqual(($0 as? KeptChoiceFault)?.reason, .twice) }
    }

    // MARK: menu and sheet

    private func pane(_ rig: KeptTableRig) -> (KeptTablePane, NSWindow) {
        _ = ThemeStore.shared
        let pane = KeptTablePane(model: rig.model)
        pane.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        rig.model.undoManager = { [unowned rig] in rig.undo.groupingLevel > 0 ? rig.undo : nil }
        return (pane, window)
    }

    func testTheMenuHasEachTypeOnceAndOpensTheSheet() throws {
        let health = try type(), mana = try type("Mana", id: UUID()), store = try store(Settings(), [health, mana]), (rig, ids) = rig(store, [health]), (pane, window) = pane(rig)
        defer { window.contentView = nil }
        var sheets: [NSWindow] = []
        pane.controller.present = { sheet, _ in sheets.append(sheet) }
        let kinds = try XCTUnwrap(pane.controller.menu(at: 0).items.first { $0.title == "Type" }?.submenu)
        XCTAssertEqual(kinds.items.suffix(5).map(\.title), ["", "Health, own type, 4 bytes", "Mana, own type, 4 bytes", "", "Own Types\u{2026}"])
        XCTAssertEqual(kinds.items.suffix(4).first?.state, .on)
        rig.event { (kinds.items.first { $0.title.hasPrefix("Mana") } as? ProcessMenuItem)?.press() }
        XCTAssertEqual(self.kinds(rig, ids), [mana])
        (kinds.items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual((sheets.first as? ProcessLabTypesWindow)?.form.drafts.map(\.name), ["Health", "Mana"])
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func draw(_ window: NSWindow) async {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    private func key(_ code: UInt16, _ text: String) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func testTheSheetHasNamesKeysAndRoom() async throws {
        _ = ThemeStore.shared
        let settings = Settings(), store = try store(settings, [type("Size", .int32, "abs(value)"), type("Mana", id: UUID())]), window = store.sheet(Self.us)
        let smallest = ProcessLabView.smallestSize(scale: 1), size = ProcessLabTypesView.size(scale: 1)
        XCTAssertLessThan(size.width, smallest.width)
        XCTAssertLessThan(size.height + 40, smallest.height)
        XCTAssertTrue(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isRestorable)
        await draw(window)
        func fields() -> [String] { Self.views(NSTextField.self, in: window.contentView).filter(\.isEditable).compactMap { $0.accessibilityLabel() } }
        XCTAssertEqual(Set(fields()), ["Name", "Formula for the shown number", "Formula back to the number in memory", "A number in memory to try"])
        let table = try XCTUnwrap(Self.views(ProcessLabForeignTable.self, in: window.contentView).first)
        XCTAssertEqual(table.accessibilityLabel(), "Own types")
        XCTAssertEqual(table.selectedRow, 0)
        table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertEqual(window.form.draft?.name, "Mana")
        await draw(window)
        XCTAssertFalse(fields().contains("Formula back to the number in memory"), "worked out: nobody is asked")
        window.form.set(\.name, "Gold")
        var closed = 0
        let leave = window.form.onClose
        window.form.onClose = { closed += 1; leave() }
        table.keyDown(with: try key(53, "\u{1B}"))
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(settings.saves, 0, "Escape keeps nothing")
        window.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(closed, 2)
        XCTAssertEqual(store.kept.types.all.map(\.name), ["Size", "Gold"])
    }

    func testTheMenuOfTheLabOpensTheSheetOverItsWindow() throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), store = try store(Settings(), [type()])
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Self.us), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil }, types: store)
        let lab = ProcessLabWindow { model }
        var sheets: [NSWindow] = []
        (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, NotificationCenter())
        lab.begin = { sheet, _ in sheets.append(sheet) }
        lab.show()
        defer { lab.close() }
        model.run(.types)
        XCTAssertEqual((sheets.first as? ProcessLabTypesWindow)?.form.drafts.map(\.name), ["Health"])
        XCTAssertTrue(store.lists.contains { $0 === model.kept })
    }

    /// #3589: as the window begins, after each change, and when it is seen again, as another Prosper may have saved meanwhile.
    func testTheSearchOffersTheTypesOfTheSettings() throws {
        let rig = LabSessionRig(), settings = Settings(), store = try store(settings, [type()])
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Self.us), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil }, types: store)
        func offered() -> [String] { rig.session.panel.ownTypes.map(\.name) }
        XCTAssertEqual(offered(), ["Health"])
        try store.change(delete: [], put: [type("Gold", id: UUID())])
        XCTAssertEqual(offered(), ["Health", "Gold"])
        let gold = try XCTUnwrap(store.kept.types.all.last)
        try store.change(delete: [gold.id], put: [])
        XCTAssertEqual(offered(), ["Health"])
        model.isVisible = true
        model.isVisible = false
        try self.store(settings).change(delete: [], put: [type("Mana", id: UUID())])
        XCTAssertEqual(offered(), ["Health"], "nothing is read while the window is hidden")
        model.isVisible = true
        XCTAssertEqual(offered(), ["Health", "Mana"])
        model.close()
    }

    // MARK: many rows

    /// Printed for the report. The row stands and falls with the types, not with the time.
    func testTenThousandPastedRowsThatEachCarryAFormula() throws {
        let store = try store(Settings()), (rig, _) = rig(store, []), (other, _) = self.rig(store, [])
        // #3590: 64 types, as many as a list can save; before that each row had one of its own.
        let types = try (0..<64).map { try type("Type \($0)", .int32, "value / \($0 + 2)", id: UUID()) }
        let rows = (0..<10_000).map { KeptContent(name: "r\($0)", data: KeptData(place: .address(0x2000 + UInt64($0) * 16), kind: .ownType(types[$0 % 64]))) }
        let ids = rig.event { rig.model.add(rows) }
        rig.model.copy(Set(ids))
        XCTAssertNotNil(rig.clipboard)
        other.clipboard = rig.clipboard
        let start = ContinuousClock.now, new = other.event { other.model.paste(after: []) }
        print("3573 paste of 10000 rows with formulas: \(ContinuousClock.now - start)")
        XCTAssertEqual(new.count, 10_000)
        // The limit of every list, older than these types: a full one takes no more.
        XCTAssertEqual(rig.event { rig.model.paste(after: []) }, [])
        XCTAssertEqual(rig.model.problem, KeptWords.refusal(.tooManyRows(limit: 10_000), locale: Self.us))
        XCTAssertEqual(new.last.flatMap { other.model.list[$0]?.data?.kind.asOwnType?.formula }, rows.last?.data?.kind.asOwnType?.formula)
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            func take(_ name: String, _ window: NSWindow) async throws {
                window.appearance = look
                await draw(window)
                let page = try XCTUnwrap(window.contentView)
                page.wantsLayer = true
                page.layoutSubtreeIfNeeded()
                page.displayIfNeeded()
                let size = page.bounds.size
                let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.translateBy(x: 0, y: size.height)
                ctx.scaleBy(x: 1, y: -1)
                try XCTUnwrap(page.layer).render(in: ctx)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(ctx.makeImage())).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("types-\(name)-\(isDark ? "dark" : "light").png"))
            }
            try await take("1-empty", try store(Settings()).sheet(Self.us))
            let health = try type(), size = try type("Size", .int32, "abs(value)", id: UUID()), share = try type("Share", .int32, "100 / value", id: UUID())
            let settings = Settings(), store = try store(settings, [health, size, share])
            settings.text = settings.text.map { $0.replacingOccurrences(of: "\n]", with: ",\n  {\"version\": 9, \"name\": \"Later\"}\n]") }
            let (rig, ids) = rig(store, [try type("Health", .int32, "value / 4"), health, size, share])
            try await take("2-filled", store.sheet(Self.us))
            let wrong = store.sheet(Self.us)
            wrong.form.delete()
            wrong.form.set(\.name, "share")
            wrong.form.set(\.formula, "value >")
            try await take("3-fault", wrong)
            let back = store.sheet(Self.us)
            back.form.chosen = size.id
            try await take("4-no-way-back", back)
            rig.model.edit { $0.take([[96, 0, 0, 0], [96, 0, 0, 0], [0xFB, 0xFF, 0xFF, 0xFF], [0, 0, 0, 0]], for: $0.reads(for: ids)) }
            let (_, window) = pane(rig)
            try await take("5-list", window)
            window.contentView = nil
        }
    }
}
