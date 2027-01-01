import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3568: rows of the kept list with a type of one's own: shown, typed, sorted, held, in a file and as copied text. A made-up program.
@MainActor
final class KeptOwnTypeTests: XCTestCase {
    private static let us = Locale(identifier: "en_US")
    private static let id = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!

    private func type(_ name: String = "Health", _ type: ValueType = .int32, _ formula: String = "value / 8", back: String? = nil, turned: Bool = false, id: UUID = id) throws -> OwnType {
        try OwnType(id: id, name: name, type: type, isTurned: turned, formula: formula, back: back)
    }
    private func row(_ name: String, _ kind: KeptKind, at address: UInt64 = 0x2000) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .address(address), kind: kind))
    }
    private func list(_ rows: [(KeptKind, [UInt8])]) throws -> (KeptList, [KeptID]) {
        var list = KeptList()
        let ids = try list.add(rows.enumerated().map { row("row \($0.offset)", $0.element.0, at: 0x2000 + UInt64($0.offset) * 16) })
        list.take(rows.map(\.1), for: list.reads(for: ids))
        return (list, ids)
    }
    private func text(_ file: KeptFile) throws -> String { String(decoding: try file.written(), as: UTF8.self) }
    private func read(_ text: String) throws -> KeptFile { try KeptFile(reading: Array(text.utf8)) }
    private func opened(_ file: KeptFile) throws -> KeptList {
        var list = KeptList()
        try list.open(file)
        return list
    }

    // MARK: shown and typed

    func testARowShowsTakesAndRefusesTheShownNumber() throws {
        let (list, ids) = try list([(.ownType(try type()), [96, 0, 0, 0]), (.ownType(try type("Turned", turned: true)), [0, 0, 0, 96]),
                                    (.ownType(try type("Eighth", .int32, "value * 8")), [2, 0, 0, 0]), (.ownType(try type("Share", .int32, "100 / value")), [0, 0, 0, 0])])
        XCTAssertEqual(ids.map { list.text(of: $0, locale: Self.us) }, ["12", "12", "16", nil])
        XCTAssertEqual(ids.map { list.whyNoText(of: $0) }, [nil, nil, nil, OwnTypeWords.miss(.noAnswer)])
        func change(_ at: Int, _ text: String) throws -> [UInt8]? { try KeptValue.change(text, own: [[96, 0, 0, 0], [0, 0, 0, 96], [2, 0, 0, 0], [0, 0, 0, 0]][at], kind: try XCTUnwrap(list[ids[at]]?.data?.kind), show: .usual, locale: Self.us) }
        XCTAssertEqual(try change(0, "+5"), [136, 0, 0, 0])
        XCTAssertEqual(try change(1, "+5"), [0, 0, 0, 136])
        XCTAssertEqual(try change(2, "24"), [3, 0, 0, 0])
        for (at, text, miss) in [(2, "12", OwnTypeMiss.neverShown), (3, "+5", .noAnswer)] {
            XCTAssertThrowsError(try change(at, text)) {
                XCTAssertEqual($0 as? KeptMiss, .ownType(miss))
                XCTAssertEqual(($0 as? KeptMiss).map(KeptWords.miss), OwnTypeWords.miss(miss))
            }
        }
        XCTAssertThrowsError(try change(0, "x")) { XCTAssertEqual($0 as? KeptMiss, .typed(.notANumber)) }
        XCTAssertEqual(KeptWords.spoken(ids[0], in: list, locale: Self.us), "row 0, 12, Health, own type, 4 bytes")
        XCTAssertEqual(KeptWords.spoken(ids[3], in: list, locale: Self.us), "row 3, The formula of this type gives no number here, Share, own type, 4 bytes")
    }

    func testARowHasOneLookAndIsSortedByTheShownNumber() throws {
        var data = KeptData(place: .address(0x10), kind: .uint8, show: .hex)
        data.kind = .ownType(try type())
        XCTAssertEqual(data.show, .usual)
        data.show = .binary
        XCTAssertEqual(data.show, .usual)
        let made = try self.list([(.ownType(try type("Down", .uint8, "100 - value")), [10]), (.number(.uint8), [50]), (.ownType(try type("Down", .uint8, "100 - value")), [90])])
        var list = made.0
        let ids = made.1
        list.order(by: .value, locale: Self.us)
        XCTAssertEqual(list.children(of: nil), [ids[2], ids[1], ids[0]], "10, 50, 90")
    }

    func testAStepThatNeverWorksIsSaidBeforeItIsTried() throws {
        func tries(_ text: String, _ type: OwnType) throws -> Bool { try KeptList.tries(text, for: KeptData(place: .address(0x10), kind: .ownType(type)), locale: Self.us) }
        XCTAssertFalse(try tries("+5", try type()))
        XCTAssertTrue(try tries("+0", try type()), "nought stays nought")
        XCTAssertFalse(try tries("+-5", try type("Small", .uint8, "value / 2")), "fits elsewhere")
        XCTAssertThrowsError(try tries("+3", try type("Eighth", .int32, "value * 8"))) { XCTAssertEqual($0 as? KeptMiss, .ownType(.neverShown)) }
        XCTAssertThrowsError(try tries("+5", try type("Size", .int32, "abs(value)"))) { XCTAssertEqual($0 as? KeptMiss, .ownType(.noWayBack)) }
    }

    func testAStepIsReckonedAgainOverWhatLiesThere() throws {
        let made = try list([(.ownType(try type()), [96, 0, 0, 0])])
        var list = made.0
        let write = try XCTUnwrap(try list.plan("+5", for: Set(made.1), locale: Self.us).writes.first)
        XCTAssertEqual(write.bytes, [136, 0, 0, 0])
        XCTAssertEqual(try list.again(write, typed: "+5", over: [8, 0, 0, 0], locale: Self.us).bytes, [48, 0, 0, 0])
    }

    // MARK: a type that changes or goes

    func testAChangedTypeReachesItsRowsByItsIDAsOneAct() throws {
        let other = UUID()
        let made = try self.list([(.ownType(try type()), [96, 0, 0, 0]), (.ownType(try type("Other", id: other)), [96, 0, 0, 0]), (.ownType(try type()), [8, 0, 0, 0]), (.number(.int32), [1, 0, 0, 0])])
        var list = made.0
        let ids = made.1
        let new = try type("Life", .int16, "value / 4"), acts = list.acts
        try list.follow(new)
        XCTAssertEqual(ids.map { list[$0]?.data?.kind }, [.ownType(new), .ownType(try type("Other", id: other)), .ownType(new), .number(.int32)])
        XCTAssertEqual(list.acts, acts + 1)
        XCTAssertEqual(list.undoAct?.rows, 2)
        XCTAssertEqual(list.state(of: ids[0]), .notRead, "another size: read again")
        XCTAssertEqual(list.text(of: ids[1], locale: Self.us), "12")
        try list.follow(new)
        try list.follow(try type("Nobody has it", id: UUID()))
        XCTAssertEqual(list.acts, acts + 1, "nothing was different")
        list.undo()
        XCTAssertEqual(list[ids[0]]?.data?.kind, .ownType(try type()))
    }

    /// The row needs no list of types, so a deleted one goes on, through a file too.
    func testARowKeepsATypeThatNobodyHasAnyMore() throws {
        let (list, _) = try list([(.ownType(try type("Gone", back: nil)), [96, 0, 0, 0])])
        var back = try opened(try read(try text(KeptFile(list))))
        let id = try XCTUnwrap(back.children(of: nil).first)
        back.take([[96, 0, 0, 0]], for: back.reads(for: [id]))
        XCTAssertEqual(back.text(of: id, locale: Self.us), "12")
        XCTAssertEqual(back.ownTypes.map(\.name), ["Gone"])
    }

    // MARK: files

    func testAFileBringsTheTypesBack() throws {
        let typed = try type("Size", .int32, "abs(value)", back: "value", id: UUID())
        let (list, _) = try list([(.ownType(try type(turned: true)), [0, 0, 0, 96]), (.ownType(typed), [7, 0, 0, 0]), (.ownType(try type(turned: true)), [0, 0, 0, 8]), (.number(.uint8), [1])])
        let file = KeptFile(list, values: .numbers), written = try text(file)
        XCTAssertTrue(written.contains("\"version\": 3"))
        let again = try read(written)
        XCTAssertEqual(again, file, "rows, types and values")
        XCTAssertEqual(again.values[0], [0, 0, 0, 96])
        XCTAssertTrue(again.frame.types.isEmpty)
        XCTAssertEqual(try text(again), written)
    }

    func testAListWithoutAnOwnTypeStaysAsOldAsItWas() throws {
        let (plain, _) = try list([(.number(.uint8), [1])]), (bytes, _) = try list([(.bytes(try XCTUnwrap(KeptLength(2))), [1, 2])])
        XCTAssertTrue(try text(KeptFile(plain)).contains("\"version\": 1"))
        XCTAssertTrue(try text(KeptFile(bytes)).contains("\"version\": 2"))
        // In an older file these are fields that nobody knows, and they stay.
        let old = """
            { "format": "Process Lab list", "version": 2, "types": [1], "rows": [{ "name": "a", "type": "uint8", "place": "10", "own": "x", "value": "7" }] }
            """
        let file = try read(old)
        XCTAssertEqual(file.lines.first?.content.data?.kind, .number(.uint8))
        XCTAssertEqual(file.values[0], [7])
        XCTAssertEqual(file.frame.types, OwnTypesPart())
        XCTAssertTrue(try text(file).contains("\"types\""))
        XCTAssertThrowsError(try read(old.replacingOccurrences(of: "\"version\": 2", with: "\"version\": 4"))) {
            XCTAssertEqual($0 as? KeptFileFault, KeptFileFault(spot: .file, reason: .newer(version: 4)))
        }
    }

    private func entry(_ id: UUID, _ name: String, _ formula: String = "value / 8", more: String = "") -> String {
        "{ \"version\": 1, \"id\": \"\(id.uuidString)\", \"name\": \"\(name)\", \"type\": \"int32\", \"formula\": \"\(formula)\"\(more) }"
    }
    private func file(_ types: [String], own: [UUID]) -> String {
        let rows = own.map { "{ \"name\": \"a\", \"type\": \"int32\", \"place\": \"10\", \"own\": \"\($0.uuidString)\", \"value\": \"60 00 00 00\" }" }
        return "{ \"format\": \"Process Lab list\", \"version\": 3, \"types\": [\(types.joined(separator: ","))], \"rows\": [\(rows.joined(separator: ","))] }"
    }

    func testABrokenTypeCostsNoRowAndGoesBackIntoTheFile() throws {
        let good = UUID(), newer = UUID(), idle = UUID()
        let all = [entry(Self.id, "Broken", "value /"), entry(good, "Good"), "{ \"version\": 2, \"id\": \"\(newer.uuidString)\", \"name\": \"Newer\", \"way\": [1] }", "null",
                   entry(good, "Twice"), entry(UUID(), "Odd", more: ", \"turned\": \"yes\""), entry(idle, "Idle")]
        let file = try read(file(all, own: [Self.id, good, newer]))
        XCTAssertEqual(file.lines.map { $0.content.data?.kind }, [.number(.int32), .ownType(try type("Good", id: good)), .number(.int32)])
        XCTAssertEqual(file.values, [0: [96, 0, 0, 0], 1: [96, 0, 0, 0], 2: [96, 0, 0, 0]])
        let left = file.frame.types.left
        XCTAssertEqual(left.map(\.number), [1, 3, 4, 5, 6])
        XCTAssertEqual(left.map(\.name), ["Broken", "Newer", nil, "Twice", "Odd"])
        XCTAssertEqual(left.dropFirst().map(\.reason), [.version(2), .broken, .broken, .broken])
        XCTAssertTrue(ProcessLabSavedWords.came(file, locale: Self.us).contains("5 own types that cannot be read (kept in the file)"))

        // Through the list, and once more: nothing is lost, not even the one that no row has.
        let back = try read(try text(KeptFile(try opened(file))))
        XCTAssertEqual(back.frame.types.raw, file.frame.types.raw)
        XCTAssertEqual(back.frame.types.unused, file.frame.types.unused)
        XCTAssertEqual(back.frame.types.unused.count, 1)
        XCTAssertEqual(back.lines, file.lines, "each row still names its type")

        // Another type is chosen: the old name goes.
        var list = try opened(file)
        let first = try XCTUnwrap(list.children(of: nil).first)
        try list.setKind([first], .number(.int32))
        XCTAssertNil(list[first]?.extra.fields["own"])
    }

    func testOneTypeMoreThanTheLimitIsKeptAsItIs() throws {
        let ids = (0...OwnTypesPart.limit).map { _ in UUID() }
        let file = try read(file(ids.enumerated().map { entry($0.element, "T\($0.offset)") }, own: ids))
        XCTAssertEqual(file.lines.count { $0.content.data?.kind.asOwnType != nil }, OwnTypesPart.limit)
        XCTAssertEqual(file.lines.last?.content.data?.kind, .number(.int32))
        XCTAssertEqual(file.frame.types.left.map(\.reason), [.rest])
        XCTAssertEqual(file.frame.types.leftCount, 1)
        var list = try opened(file)
        let again = try read(try text(KeptFile(list)))
        XCTAssertEqual(again.lines, file.lines)
        XCTAssertEqual(again.frame, file.frame)
        // A list that has one more in its rows is not written with one missing.
        XCTAssertThrowsError(try list.add([row("more", .ownType(try type("More", id: UUID())))])) { XCTAssertEqual($0 as? KeptRefusal, .tooManyTypes(limit: OwnTypesPart.limit)) }
        // As the menu of a row can still do it.
        try list.setKind(Set(try list.add([row("more", .number(.int32))])), .ownType(try type("More", id: UUID())))
        XCTAssertThrowsError(try KeptFile(list).written()) { XCTAssertEqual(($0 as? KeptFileFault)?.reason, .tooManyTypes(limit: OwnTypesPart.limit)) }
    }

    func testTwoTypesWithOneIDAreTwoInTheFile() throws {
        let (list, _) = try list([(.ownType(try type()), [8, 0, 0, 0]), (.ownType(try type("Older", .int32, "value / 4")), [8, 0, 0, 0])])
        let back = try opened(try read(try text(KeptFile(list))))
        XCTAssertEqual(back.ownTypes.map(\.formula), ["value / 8", "value / 4"])
        XCTAssertEqual(Set(back.ownTypes.map(\.id)).count, 2)
    }

    func testAMergeKeepsWhatItCouldNotRead() throws {
        let file = try read(file([entry(Self.id, "Broken", "value /")], own: [Self.id]))
        var list = KeptList()
        try list.merge(try list.merged(with: file), .mine)
        XCTAssertEqual(list.frame.types, file.frame.types)
        try list.merge(try list.merged(with: file), .mine)
        XCTAssertEqual(list.frame.types, file.frame.types, "not twice")
    }

    // MARK: copied rows

    func testCopiedRowsCarryTheTypeIntoAnotherWindow() throws {
        let a = KeptTableRig(), b = KeptTableRig()
        let kinds: [KeptKind] = [.ownType(try type("Turned_one", turned: true)), .ownType(try type("Size", .int32, "abs(value)", back: "value", id: UUID()))]
        let ids = a.event { a.model.add(kinds.map { row("a; \"b\"", $0) }) }
        a.model.copy(Set(ids))
        b.clipboard = a.clipboard
        let new = b.event { b.model.paste(after: []) }
        XCTAssertEqual(new.map { b.model.list[$0]?.data?.kind }, kinds)
        XCTAssertEqual(b.model.list.ownTypes.count, 2)
    }

    func testABrokenTypeInCopiedRowsPastesNothing() throws {
        let id = Self.id.uuidString
        for own in ["own x \"A\" \"value\"", "own \(id) \"A\"", "own \(id) \"A\" \"value /\"", "own \(id) round \"A\" \"value\"", "own \(id) \"A\" \"value\" \"value\" \"value\"", "own \(id) \"A\" \"value\" turned",
                    "own \(id)", "hex; own \(id) \"A\" \"value\"", "own \(id) \"A\" \"value\"; own \(id) \"A\" \"value\""] {
            XCTAssertThrowsError(try KeptText.read("Process Lab rows, version 1\n\"a\"; 10; int32; \(own)\n"), own) {
                XCTAssertEqual($0 as? KeptTextFault, KeptTextFault(line: 2, reason: .ownType), own)
            }
        }
        XCTAssertEqual(try KeptText.read("Process Lab rows, version 1\n\"a\"; 10; int32; own \(id) \"Health\" \"value / 8\"; red\n").first?.content.data?.kind, .ownType(try type()))
    }

    // MARK: held, typed and by keys

    private func put(_ rig: LabHandRig, _ type: OwnType, _ bytes: [UInt8]) throws -> KeptID {
        rig.memory[0x2000] = bytes
        let id = try XCTUnwrap(rig.kept.add([row("own", .ownType(type))]).first)
        rig.end()
        rig.kept.edit { $0.take([bytes], for: $0.reads(for: [id])) }
        return id
    }

    func testATurnedTypeIsHeldChangedAndPutBack() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try put(rig, try type(turned: true), [0, 0, 0, 96])
        rig.kept.hold([id], .up)
        await rig.serve()
        XCTAssertEqual(rig.holds.count, 0)
        XCTAssertEqual(rig.kept.problem, ProcessLabHand.noUpOrDown)
        rig.kept.hold([id], .still)
        await rig.serve()
        XCTAssertEqual(rig.holds.joined().map(\.way), [.exactly])
        rig.kept.change([id], to: "+5")
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0, 0, 0, 136])
        XCTAssertEqual(rig.shown(id), "17")
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0, 0, 0, 96])
    }

    func testUpAndDownFollowTheShownNumber() throws {
        let rises = KeptKind.ownType(try type()), falls = KeptKind.ownType(try type("Down", .int32, "100 - value")), neither = KeptKind.ownType(try type("Size", .int32, "abs(value)"))
        XCTAssertEqual([rises, falls, neither].map(KeptHoldWay.up.way), [.onlyGrows(.int32), .onlyFalls(.int32), nil])
        XCTAssertEqual([rises, falls, neither].map(KeptHoldWay.down.way), [.onlyFalls(.int32), .onlyGrows(.int32), nil])
        XCTAssertEqual([rises, falls, neither].map(KeptHoldWay.still.way), [.exactly, .exactly, .exactly])
    }

    func testARefusedNumberIsSaidAndNothingIsAsked() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try put(rig, try type("Eighth", .int32, "value * 8"), [2, 0, 0, 0])
        rig.kept.change([id], to: "12")
        await rig.serve()
        XCTAssertEqual(rig.changes.count, 0)
        XCTAssertEqual(rig.kept.problem, OwnTypeWords.miss(.neverShown))
    }

    func testAKeyRaisesTheShownNumber() async throws {
        let s = LabKeysRig()
        await s.open()
        let id = try put(s.rig, try type(), [96, 0, 0, 0])
        let line = s.add(.row(id), .raise, LabKeysRig.k, "5")
        XCTAssertNil(s.hotkeys.faults[line])
        XCTAssertTrue(s.down())
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [136, 0, 0, 0])
    }

    // MARK: in the table

    func testTheTableShowsAndOffersTheType() throws {
        _ = ThemeStore.shared
        let rig = KeptTableRig(), share = try type("Share", .int32, "100 / value", id: UUID())
        let ids = rig.event { rig.model.add([row("a", .ownType(try! type())), row("b", .number(.int32), at: 0x2010), row("c", .ownType(share), at: 0x2020)]) }
        rig.model.edit { $0.take([[96, 0, 0, 0], [96, 0, 0, 0], [0, 0, 0, 0]], for: $0.reads(for: ids)) }
        XCTAssertEqual(rig.model.content(ids[0], .kind).text, "Health, own type, 4 bytes")
        XCTAssertEqual(rig.model.content(ids[0], .value).text, "12")
        XCTAssertEqual(rig.model.content(ids[2], .value).text, KeptTableWords.noNumber)
        XCTAssertEqual(rig.model.content(ids[2], .value).hint, OwnTypeWords.miss(.noAnswer))
        let pane = KeptTablePane(model: rig.model)
        pane.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        // The window has one of its own.
        rig.model.undoManager = { [unowned rig] in rig.undo.groupingLevel > 0 || rig.undo.isUndoing || rig.undo.isRedoing ? rig.undo : nil }
        let controller = pane.controller
        let menu = controller.menu(at: 0)
        let kinds = try XCTUnwrap(menu.items.first { $0.title == "Type" }?.submenu), shows = try XCTUnwrap(menu.items.first { $0.title == "Show Value" }?.submenu)
        let health = try XCTUnwrap(kinds.items.first { $0.title == "Health, own type, 4 bytes" })
        XCTAssertEqual(health.state, .on)
        XCTAssertEqual(health.toolTip, "value / 8")
        XCTAssertEqual(shows.items.map(\.isEnabled), [true, false, false, false, false])
        XCTAssertEqual(shows.items.last?.toolTip, KeptTableWords.oneLook)
        let second = try XCTUnwrap(controller.menu(at: 1).items.first { $0.title == "Type" }?.submenu?.items.first { $0.title == health.title } as? ProcessMenuItem)
        XCTAssertEqual(second.state, .off)
        rig.event { second.press() }
        XCTAssertEqual(rig.model.list[ids[1]]?.data?.kind, .ownType(try type()))
        rig.event { rig.model.follow(try! type("Life")) }
        XCTAssertEqual(rig.model.content(ids[1], .kind).text, "Life, own type, 4 bytes")
        rig.undo.undo()
        XCTAssertEqual(rig.model.content(ids[1], .kind).text, "Health, own type, 4 bytes")
    }
}
