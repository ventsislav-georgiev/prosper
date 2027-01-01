import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3590: a row becomes a text or a row of bytes: the small window for both, an address typed by hand, what is said of a text that
/// does not fill its row, and types that come with pasted rows. A made-up program.
@MainActor
final class ProcessLabTextRowsTests: XCTestCase {
    private static let us = Locale(identifier: "en_US")
    private func text(_ form: TextForm, _ length: Int, ended: Bool = false) throws -> KeptKind { .text(form, try XCTUnwrap(KeptLength(length)), isEnded: ended) }
    private func bytes(_ length: Int) throws -> KeptKind { .bytes(try XCTUnwrap(KeptLength(length))) }
    private func row(_ name: String, _ address: UInt64, _ kind: KeptKind) -> KeptContent { KeptContent(name: name, data: KeptData(place: .address(address), kind: kind)) }

    private func table(_ model: KeptTableModel) -> KeptTableController {
        _ = ThemeStore.shared
        let controller = KeptTableController(model: model)
        controller.present = { _, _ in }
        return controller
    }
    private func rig(_ rows: [KeptContent], _ memory: [UInt64: [UInt8]]) throws -> (KeptTableRig, [KeptID]) {
        var list = KeptList()
        let ids = try list.add(rows), rig = KeptTableRig(list)
        rig.model.undoManager = { [undo = rig.undo] in undo }
        rig.source.values = memory
        rig.model.setTarget(rig.source)
        return (rig, ids)
    }
    private func pane(_ rig: LabHandRig, _ size: NSSize = NSSize(width: 700, height: 220)) -> (KeptTablePane, NSWindow) {
        _ = ThemeStore.shared
        let pane = KeptTablePane(model: rig.kept)
        pane.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: pane.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.controller.present = { _, _ in }
        rig.kept.show()
        pane.layoutSubtreeIfNeeded()
        return (pane, window)
    }

    // MARK: the small window

    func testTheWindowMakesANumberATextAndShowsWhatStandsThere() async throws {
        let (rig, ids) = try rig([row("sign", 0x1000, .number(.int32))], [0x1000: Array("caf\u{E9}".utf8)]), table = table(rig.model)
        let sheet = table.textSheet([ids[0]], .text)
        XCTAssertEqual([sheet.length.stringValue, sheet.form.titleOfSelectedItem, "\(sheet.ends.state.rawValue)"], ["32", "UTF-8", "1"])
        await sheet.looking?.value
        XCTAssertEqual(sheet.now.stringValue, "There now: it cannot be read.", "32 bytes are not there")
        sheet.length.stringValue = "5"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        await sheet.looking?.value
        XCTAssertEqual(sheet.now.stringValue, "There now: \u{201C}caf\u{E9}\u{201D}")
        XCTAssertEqual(rig.source.asked.map { $0.map(\.size) }, [[32], [5]], "one look for each change")
        // The last letter has two bytes: one of them is no letter.
        rig.source.values = [0x1000: Array("caf\u{E9}".utf8.prefix(4))]
        sheet.length.stringValue = "4"
        sheet.ends.performClick(nil)
        await sheet.looking?.value
        XCTAssertEqual(sheet.now.stringValue, "There now: \u{201C}caf\u{FFFD}\u{201D}")
        rig.event { sheet.take() }
        XCTAssertEqual(rig.model.list[ids[0]]?.data?.kind, try text(.utf8, 4))
        rig.undo.undo()
        XCTAssertEqual(rig.model.list[ids[0]]?.data?.kind, .number(.int32))
    }

    func testTheWindowTakesOnlyALengthThatARowCanHave() async throws {
        let (rig, ids) = try rig([row("a", 0x1000, try text(.utf16, 16)), row("b", 0x2000, .number(.double))], [:]), table = table(rig.model)
        let sheet = table.textSheet([ids[0]], .text)
        XCTAssertEqual([sheet.length.stringValue, sheet.form.titleOfSelectedItem, "\(sheet.ends.state.rawValue)"], ["16", "UTF-16", "0"])
        for wrong in ["0", "65537", "", "-1", "x", "99999999999999999999"] {
            sheet.fault.stringValue = ""
            sheet.length.stringValue = wrong
            sheet.take()
            XCTAssertEqual(sheet.fault.stringValue, "The length is a number from 1 to 65,536.", wrong)
        }
        XCTAssertEqual(rig.model.list[ids[0]]?.data?.kind, try text(.utf16, 16))
        XCTAssertEqual(table.textSheet([ids[1]], .bytes).length.stringValue, "8", "the bytes of the number")
        // Both rows, the largest; looked at are only its first bytes.
        rig.source.values = [0x1000: [UInt8](repeating: 0xAB, count: 256)]
        let both = table.textSheet(Set(ids), .bytes)
        await both.looking?.value       // the one it begins with, so that the next is the last
        both.length.stringValue = " 65536"
        both.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        await both.looking?.value
        XCTAssertEqual(rig.source.asked.last?.map(\.size), [256])
        XCTAssertTrue(both.now.stringValue.hasSuffix("AB\u{2026}"), both.now.stringValue)
        rig.event { both.take() }
        XCTAssertEqual(ids.map { rig.model.list[$0]?.data?.kind }, [try bytes(65_536), try bytes(65_536)])
    }

    /// An answer for the length of before, and one after the program has gone.
    func testALateAnswerIsPassedOver() async throws {
        let (rig, ids) = try rig([row("a", 0x1000, try bytes(2))], [:]), sheet = table(rig.model).textSheet([ids[0]], .bytes)
        await sheet.looking?.value
        rig.source.isHeld = true
        sheet.length.stringValue = "3"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        let old = sheet.looking
        await rig.eventually("it is asked") { rig.source.isWaitedFor }
        rig.source.isHeld = false
        rig.source.values = [0x1000: [1, 2]]
        sheet.length.stringValue = "2"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        await sheet.looking?.value
        rig.source.answer(.values([[9, 9, 9]]))
        await old?.value
        XCTAssertEqual(sheet.now.stringValue, "There now: 01 02")
        rig.model.programEnded()
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        await sheet.looking?.value
        XCTAssertEqual(sheet.now.stringValue, KeptTableWords.gone)
    }

    func testTheControlsHaveNamesAndBytesHaveNoForm() throws {
        let (rig, ids) = try rig([row("a", 0x1000, .number(.int32))], [:]), table = table(rig.model)
        let text = table.textSheet([ids[0]], .text), bytes = table.textSheet([ids[0]], .bytes)
        XCTAssertEqual([text.form.accessibilityLabel(), text.length.accessibilityLabel(), text.now.accessibilityLabel()], ["Form of the letters", "Length in bytes", "What stands there now"])
        XCTAssertNotNil(text.form.superview)
        XCTAssertNil(bytes.form.superview)
        XCTAssertNil(bytes.ends.superview)
        for sheet in [text, bytes] {
            let all = sheet.contentView?.subviews ?? []
            for (at, one) in all.enumerated() {
                XCTAssertTrue(sheet.contentView?.bounds.contains(one.frame) == true, "\(one)")
                for other in all.dropFirst(at + 1) { XCTAssertFalse(one.frame.insetBy(dx: 1, dy: 1).intersects(other.frame.insetBy(dx: 1, dy: 1)), "\(one.frame) \(other.frame)") }
            }
        }
    }

    func testTheMenuOffersBothBehindTheNumbers() throws {
        let rig = LabHandRig()
        rig.kept.add([row("t", 0x1000, try text(.utf8, 4)), KeptContent(name: "g", data: nil)])
        let (pane, _) = pane(rig)
        func type(_ at: Int) throws -> NSMenuItem { try XCTUnwrap(pane.controller.menu(at: at).items.first { $0.title == "Type" }) }
        let items = try XCTUnwrap(try type(0).submenu).items
        XCTAssertEqual(items.map(\.title).dropFirst(ValueType.allCases.count).prefix(3), ["Bits\u{2026}", "Text\u{2026}", "Bytes\u{2026}"])
        XCTAssertEqual(items.filter { $0.state == .on }.map(\.title), ["Text\u{2026}"])
        let group = try type(1)
        XCTAssertFalse(group.isEnabled)
        XCTAssertEqual(group.toolTip, "A group has no value of its own.")
    }

    // MARK: a text and the room of its row

    func testWhatDoesNotFillTheRowIsSaid() throws {
        let longer = "This is longer than the row, which has 6 bytes, so it will not be written. Type in the menu of the row makes it longer."
        let rows: [(String, KeptKind, String?)] = [
            ("opened", try text(.utf8, 6), nil), ("opened!", try text(.utf8, 6), longer), ("\u{E9}\u{E9}\u{E9}\u{E9}", try text(.utf8, 6), longer),
            ("open", try text(.utf8, 6), "This is shorter than the row. The last 2 bytes stay as they are."),
            ("opens", try text(.utf8, 6), "This is shorter than the row. The last byte stays as it is."),
            ("open", try text(.utf8, 6, ended: true), "This is shorter than the row. A zero is written behind it. The last byte stays as it is."),
            ("opens", try text(.utf8, 6, ended: true), nil),
            ("opened", try text(.utf8, 6, ended: true), "There is no room for the zero that ends the text, so none is written behind it."),
            ("abc", try text(.utf16, 7, ended: true), "There is no room for the zero that ends the text, so none is written behind it."),
            ("01 02", try bytes(6), "This is shorter than the row. The last 4 bytes stay as they are."), ("01 0", try bytes(6), nil), ("", try bytes(6), nil),
            ("1", .number(.int32), nil),
        ]
        for (typed, kind, want) in rows { XCTAssertEqual(KeptWords.room(typed, kind, locale: Self.us), want, "\(typed) in \(kind)") }
    }

    func testItIsSaidWhileItIsTypedAndGoneWithTheField() async throws {
        let rig = LabHandRig()
        await rig.open()
        rig.memory[0x2000] = Array("closed".utf8)
        let id = try XCTUnwrap(rig.kept.add([row("sign", 0x2000, try text(.utf8, 6))]).first), (pane, window) = pane(rig), table = pane.controller
        rig.end()
        rig.kept.edit { $0.take([Array("closed".utf8)], for: $0.reads(for: [id])) }
        rig.kept.show()
        func type(_ typed: String) throws -> NSTextField {
            table.beginChange([id])
            XCTAssertNil(rig.kept.problem, "what stands there fills its row")
            let column = try XCTUnwrap(KeptColumn.allCases.firstIndex(of: .value))
            let cell = try XCTUnwrap(table.outline.view(atColumn: column, row: 0, makeIfNecessary: true) as? KeptCell)
            if let editor = cell.label.currentEditor() { editor.string = typed }
            cell.label.stringValue = typed
            table.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: cell.label))
            return cell.label
        }
        let field = try type("open")
        XCTAssertEqual(rig.kept.problem, "This is shorter than the row. The last 2 bytes stay as they are.")
        XCTAssertEqual(field.stringValue, "open", "what is typed stays")
        _ = table.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(rig.kept.problem)
        let again = try type("opened!")
        XCTAssertTrue(rig.kept.problem?.hasPrefix("This is longer than the row") == true)
        table.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: again, userInfo: ["NSTextMovement": NSTextMovement.return.rawValue]))
        await rig.serve()
        XCTAssertEqual(rig.changes.count, 0)
        XCTAssertEqual(rig.kept.problem, KeptWords.miss(.longerThanRow))
        // #3625: other rows come while it is typed: the value is given up, and what was said of it goes too.
        rig.kept.say(nil)
        _ = try type("open")
        XCTAssertNotNil(rig.kept.problem)
        rig.kept.setFilter("sig")
        XCTAssertNil(rig.kept.problem)
        // Another word stays.
        rig.kept.setFilter("")
        _ = try type("open")
        rig.kept.say("Another word.")
        rig.kept.setFilter("sig")
        XCTAssertEqual(rig.kept.problem, "Another word.")
        window.contentView = nil
    }

    func testTheSmallPanelSaysItToo() throws {
        let s = LabKeysRig(), kept = s.rig.kept, id = try XCTUnwrap(kept.add([row("sign", 0x2000, try text(.utf8, 6))]).first)
        let model = ProcessLabSmallPanelModel(s.rig.session, kept, s.hotkeys)
        addTeardownBlock { @MainActor in model.stop() }
        model.type(id, "open")
        XCTAssertEqual(kept.problem, KeptWords.room("open", try text(.utf8, 6), locale: kept.locale))
        XCTAssertNotNil(kept.problem)
        model.type(id, "")
        XCTAssertNil(kept.problem)
    }

    func testTheSheetForTextsHasNothingToAdd() throws {
        func hint(_ kinds: Set<KeptKind>) -> (String, Bool) {
            let sheet = KeptValueWindow(count: 2, kinds: kinds, locale: Self.us) { _ in }
            return (sheet.contentView?.subviews.compactMap { $0 as? NSTextField }.map(\.stringValue).first { $0.hasPrefix("+5") || $0.hasPrefix("A text") } ?? "", sheet.choice.isEnabled)
        }
        let texts = hint([try text(.utf8, 4), try bytes(2)]), both = hint([try text(.utf8, 4), .number(.int32)]), numbers = hint([.number(.int32)])
        XCTAssertEqual(texts.0, KeptWords.textHint)
        XCTAssertEqual(both.0, KeptWords.changeHint + " " + KeptWords.textHint)
        XCTAssertEqual(numbers.0, KeptWords.changeHint)
        // #3625: with a text among them nothing is added, also not to the numbers.
        XCTAssertEqual([texts.1, both.1, numbers.1], [false, false, true])
    }

    /// #3625: one rule, and the reason of it where the pointer rests and for VoiceOver.
    func testAddIsGreyAsSoonAsOneChosenRowIsATextOrBytes() throws {
        let number = KeptKind.number(.int32)
        for (kinds, why) in [([number, try text(.utf8, 4)], KeptValueWindow.noAddingToText), ([number, try bytes(2)], KeptValueWindow.noAddingToText), ([try bytes(2)], KeptValueWindow.noAddingToText),
                             ([number, .number(.double)], nil), ([], nil)] as [([KeptKind], String?)] {
            var taken: [String] = []
            let sheet = KeptValueWindow(count: 2, kinds: Set(kinds), locale: Self.us) { taken.append($0) }
            XCTAssertEqual(sheet.choice.isEnabled, why == nil)
            XCTAssertEqual(sheet.choice.toolTip, why)
            XCTAssertEqual(sheet.choice.accessibilityHelp() ?? "", why ?? "")
            XCTAssertEqual(sheet.choice.indexOfSelectedItem, KeptValueWindow.Act.set.rawValue)
            sheet.field.stringValue = "5"
            sheet.take()
            XCTAssertEqual(taken, ["5"])
        }
    }

    /// #3625: a formula that is typed for both: the numbers take "+5" as one, the text takes the letters, and "value + 5" is no number.
    func testAFormulaTypedForNumbersAndTextsTogether() async throws {
        let rig = LabHandRig()
        await rig.open()
        (rig.memory[0x2000], rig.memory[0x3000]) = (Array("closed".utf8), LabSessionRig.bytes(10))
        let ids = rig.kept.add([row("sign", 0x2000, try text(.utf8, 6)), row("coins", 0x3000, .number(.int32))])
        rig.end()
        rig.kept.change(Set(ids), to: "+5")
        await rig.serve()
        // The made-up tool has at an address only what was written last, so the rest of the text is not there.
        XCTAssertEqual(rig.memory[0x2000], Array("+5".utf8))
        XCTAssertEqual(rig.memory[0x3000], LabSessionRig.bytes(15))
        rig.memory[0x2000] = Array("closed".utf8)
        rig.kept.change(Set(ids), to: "v + 5")
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], Array("v + 5".utf8))
        XCTAssertEqual(rig.memory[0x3000], LabSessionRig.bytes(15))
    }

    func testATextRowIsChangedPutBackHeldAndSaved() async throws {
        let rig = LabHandRig()
        await rig.open()
        rig.memory[0x2000] = Array("closed".utf8)
        let id = try XCTUnwrap(rig.kept.add([row("sign", 0x2000, try text(.utf8, 6)), row("raw", 0x3000, try bytes(3))]).first)
        rig.end()
        rig.kept.change([id], to: "opened")
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], Array("opened".utf8))
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], Array("closed".utf8))
        rig.kept.hold([id], .still)
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 1)
        XCTAssertEqual(rig.held.values.map(\.bytes), [Array("closed".utf8)])
        let file = try KeptFile(reading: try KeptFile(rig.kept.list).written())
        XCTAssertEqual(file.lines.map(\.content.data?.kind), [try text(.utf8, 6), try bytes(3)])
    }

    // MARK: an address typed by hand

    func testAnAddressTypedByHandCanBeATextOrBytesOrAnOwnType() throws {
        let health = try OwnType(id: UUID(), name: "Health", type: .int32, formula: "value / 8"), types = ProcessLabOwnTypes()
        try types.change(delete: [], put: [health])
        let rig = LabSessionRig(), model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Self.us),
                                                           icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil }, types: types)
        func add(_ kind: ProcessLabAdd.Kind, _ length: String) -> ProcessLabAdd {
            let add = ProcessLabAdd(model)
            (add.address, add.kind, add.length) = ("1000", kind, length)
            return add
        }
        XCTAssertEqual(ProcessLabAdd.lengths.map { $0.title(Self.us) }, ["Text, UTF-8, ends at a zero", "Text, UTF-16, ends at a zero", "Row of bytes"])
        XCTAssertEqual((ProcessLabAdd.kinds.map(ProcessLabAdd.Kind.number) + ProcessLabAdd.lengths + [.own(health)]).filter(\.hasLength), ProcessLabAdd.lengths)
        XCTAssertEqual(add(.bytes, "4").own, [health])
        let wrong = add(.bytes, "")
        XCTAssertNil(wrong.lengthFault, "nothing is said before Add")
        wrong.add()
        XCTAssertEqual(wrong.lengthFault, "The length is a number from 1 to 65,536.")
        XCTAssertNotNil(add(.text(.utf8), "0").lengthFault)
        XCTAssertEqual(model.kept.list.count, 0)
        for (kind, length) in [(.text(.utf16), "12"), (.bytes, "65536"), (.own(health), "x"), (.number(.int8), "0")] as [(ProcessLabAdd.Kind, String)] { add(kind, length).add() }
        let kept = model.kept.list
        XCTAssertEqual(kept.shown.map { kept[$0.id]?.data?.kind }, [try text(.utf16, 12, ended: true), try bytes(65_536), .ownType(health), .number(.int8)])
    }

    // MARK: types that come with rows

    private func types(_ count: Int) throws -> [OwnType] { try (0..<count).map { try OwnType(id: UUID(), name: "Type \($0)", type: .int32, formula: "value / \($0 + 2)") } }
    private func pasted(_ types: [OwnType], rows: Int) -> String {
        KeptText.write((0..<rows).map { KeptLine(depth: 0, content: row("r\($0)", UInt64($0) * 4, .ownType(types[$0 % types.count]))) })
    }

    func testMoreTypesThanAListCanSaveAreRefusedBeforeARowComes() throws {
        let types = try types(65), words = "A list can have 64 types of your own at most.", rig = KeptTableRig()
        rig.undo.beginUndoGrouping()
        defer { rig.undo.endUndoGrouping() }
        rig.clipboard = pasted(types, rows: 200)
        XCTAssertEqual(rig.model.paste(after: []), [])
        XCTAssertEqual(rig.model.problem, "Nothing was pasted. Line 66: " + words)
        XCTAssertEqual(rig.model.list.count, 0)
        rig.clipboard = pasted(Array(types.prefix(64)), rows: 200)
        XCTAssertEqual(rig.model.paste(after: []).count, 200)
        XCTAssertEqual(rig.model.paste(after: []).count, 200, "the same ones again")
        rig.clipboard = pasted([types[64]], rows: 1)
        XCTAssertEqual(rig.model.paste(after: []), [], "one more than the list has")
        XCTAssertEqual(rig.model.problem, words)
        XCTAssertEqual(rig.model.list.count, 400)
        XCTAssertNoThrow(try KeptFile(rig.model.list).written())
    }

    func testAFileThatWouldBringTooManyTypesIsRefused() throws {
        let types = try types(65)
        var list = KeptList(), other = KeptList(), same = KeptList()
        try list.add(types.prefix(64).enumerated().map { row("r\($0.offset)", UInt64($0.offset) * 4, .ownType($0.element)) })
        try other.add([row("new", 0x9000, .ownType(types[64]))])
        XCTAssertThrowsError(try list.merged(with: KeptFile(other))) { XCTAssertEqual($0 as? KeptRefusal, .tooManyTypes(limit: 64)) }
        // The same place with another type: refused only when theirs is taken and the own type does not go with it.
        try same.add([row("r0", 0, .ownType(types[64]))])
        let plan = try list.merged(with: KeptFile(same))
        XCTAssertEqual(plan.other, 1)
        var taken = list
        XCTAssertNoThrow(try taken.merge(plan, .theirs), "one goes, one comes")
        try list.add([row("again", 0x5000, .ownType(types[0]))])
        let more = try list.merged(with: KeptFile(same)), before = list
        XCTAssertThrowsError(try list.merge(more, .theirs)) { XCTAssertEqual($0 as? KeptRefusal, .tooManyTypes(limit: 64)) }
        XCTAssertEqual(list.count, before.count)
        XCTAssertNoThrow(try list.merge(more, .mine))
    }

    /// Each type is made once. The times are for the report: the same rows one by one are as all of them were read before.
    func testATypeIsReadOnceHoweverManyRowsHaveIt() throws {
        for count in [1, 64] {
            let text = pasted(try types(count), rows: 10_000), made = KeptText.TypesRead(), clock = ContinuousClock()
            var lines: [KeptLine] = []
            let now = try clock.measure { lines = try KeptText.read(text, limits: KeptLimits(), types: made) }
            XCTAssertEqual(lines.count, 10_000)
            XCTAssertEqual(made.made, count)
            let before = try clock.measure {
                for line in text.split(separator: "\n").dropFirst() { _ = try KeptText.read(KeptText.title + "1\n" + line) }
            }
            print("#3590 measured: 10,000 rows with \(count) types: \(now), each row by itself \(before)")
        }
    }

    // MARK: for the eye

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            func put(_ view: NSView, _ name: String) throws {
                view.appearance = look
                view.layoutSubtreeIfNeeded()
                let back = NSView(frame: view.bounds), picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: back.bounds))
                view.cacheDisplay(in: view.bounds, to: picture)
                let whole = NSImage(size: view.bounds.size, flipped: false) { rect in
                    (isDark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                    rect.fill()
                    return picture.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                }
                let png = try XCTUnwrap(whole.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("3590-\(name)-\(isDark ? "dark" : "light").png"))
            }
            let (small, ids) = try rig([row("sign", 0x1000, try text(.utf8, 6)), row("raw", 0x2000, try bytes(4))], [0x1000: Array("closed".utf8), 0x2000: [0x0A, 0xFF, 0, 0x1B]])
            let table = table(small.model), texts = table.textSheet([ids[0]], .text), raw = table.textSheet([ids[1]], .bytes)
            await texts.looking?.value
            await raw.looking?.value
            try put(try XCTUnwrap(texts.contentView), "text")
            try put(try XCTUnwrap(raw.contentView), "bytes")
            raw.length.stringValue = "0"
            raw.take()
            try put(try XCTUnwrap(raw.contentView), "bytes-fault")
            try put(try XCTUnwrap(KeptValueWindow(count: 2, kinds: [try text(.utf8, 4)], locale: Self.us) { _ in }.contentView), "values-text")
            try put(try XCTUnwrap(KeptValueWindow(count: 2, kinds: [try text(.utf8, 4), .number(.int8)], locale: Self.us) { _ in }.contentView), "values-both")
            let rig = LabHandRig()
            await rig.open()
            rig.kept.add([row("sign", 0x1000, try text(.utf8, 6)), row("raw", 0x2000, try bytes(4)), row("points", 0x3000, .number(.int32))])
            rig.kept.edit { $0.take([Array("closed".utf8), [0x0A, 0xFF, 0, 0x1B], [7, 0, 0, 0]], for: $0.reads(for: $0.shown.map(\.id))) }
            rig.kept.say(KeptWords.room("open", try text(.utf8, 6), locale: Self.us))
            let (pane, window) = pane(rig, NSSize(width: 860, height: 220))
            window.appearance = look
            try put(pane, "list")
            let lab = ProcessLabModel(session: LabSessionRig().session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Self.us),
                                      icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil }, types: ProcessLabOwnTypes())
            let add = ProcessLabAdd(lab)
            (add.address, add.kind, add.length) = ("zz", .text(.utf8), "0")
            let sheet = NSHostingView(rootView: ProcessLabAddSheet(add: add))
            sheet.frame = NSRect(origin: .zero, size: ProcessLabAddSheet.size(scale: ThemeRuntime.scale))
            try put(sheet, "add")
        }
    }
}
