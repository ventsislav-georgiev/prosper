import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProsperApp
@testable import StatsCore

/// #3400: the window of Process Lab over a made-up tool, in a window that is never on screen.
@MainActor
final class ProcessLabWindowTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private static let locale = Locale(identifier: "en_US")
    nonisolated private static let libraries = PlaceLibraries([
        PlaceEntry(name: "Shop", path: "/Applications/Shop.app/Contents/MacOS/Shop", start: 0x1000, size: 0x8, isProgram: true),
        PlaceEntry(name: "libshop.dylib", path: "/opt/example/libshop.dylib", start: 0x1008, size: 0x10),
    ], number: 1)

    private final class Hands { var isCovered = false, sheets: [NSWindow] = [], ended = 0, copied: [String] = [], heights: [Double] = [] }
    private struct Stage {
        let rig: Rig, picker: LabRig, model: ProcessLabModel, lab: ProcessLabWindow, window: NSWindow, hands: Hands, center: NotificationCenter
        var session: ProcessLabSession { rig.session }
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func stage(_ size: NSSize? = nil, _ programs: [ProcessLabSeen] = []) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = Rig(), picker = LabRig(programs), hands = Hands(), center = NotificationCenter(), kept = KeptTableModel(locale: Self.locale)
        kept.clipboard = KeptTableClipboard(read: { nil }, write: { hands.copied.append($0) })
        let model = ProcessLabModel(session: rig.session, picker: picker.picker, kept: kept, icons: ProcessIcons(fetch: { _, _ in nil }),
                                    libraries: { _, _ in Self.libraries }, keepHeight: { hands.heights.append($0) })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in hands.isCovered }
        lab.begin = { sheet, _ in hands.sheets.append(sheet) }
        lab.end = { _, _ in hands.ended += 1 }
        lab.quitting = center
        lab.show()
        let window = try XCTUnwrap(lab.window)
        window.setContentSize(size ?? ProcessLabView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in lab.close() }
        let stage = Stage(rig: rig, picker: picker, model: model, lab: lab, window: window, hands: hands, center: center)
        await draw(stage)
        for pane in Self.views(ProcessLabHitsPane.self, in: window.contentView) { pane.isSeen = { _ in !hands.isCovered } }
        return stage
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<6 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    private func pane(_ s: Stage) throws -> ProcessLabHitsPane { try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: s.window.contentView).first) }
    private func field(_ s: Stage, _ voice: String) -> NSTextField? { Self.views(NSTextField.self, in: s.window.contentView).first { $0.accessibilityLabel() == voice } }
    private func type(_ text: String, _ field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    private func key(_ letters: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letters,
                                       charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code))
    }
    /// Answers what is asked for rows, until nothing but values is.
    private func feed(_ s: Stage) async {
        for _ in 0..<8 {
            guard case .rows(let from, let count, _, _)? = s.rig.tool.open.first?.ask else { break }
            await s.rig.answer(Rig.rows(from..<from + count, now: from == 0 ? nil : 0))
            await draw(s)
        }
    }
    private func hits(_ s: Stage, _ count: Int) async {
        await s.rig.open()
        await s.rig.search(count)
        await draw(s)
        await feed(s)
    }

    // MARK: sec-1, W1

    func testTheToolIsMadeForTheChosenProgramOnly() {
        let chosen = Rig.program(7), started: UInt64 = 10_000_005
        final class Order: @unchecked Sendable { var all: [String] = [] }       // one thread
        func check(numbers: MemoryToolStart.Numbers? = .init(unique: 9, version: 3), start: UInt64?, path: String?) -> (MemoryToolStart.Numbers?, [String]) {
            let order = Order()
            let calls = ProcessLabToolCalls(numbers: { order.all.append("numbers \($0)"); return numbers }, start: { _ in order.all.append("start"); return start },
                                            path: { _ in order.all.append("path"); return path })
            return (calls.check(chosen), order.all)
        }
        XCTAssertEqual(chosen.id.startedMicroseconds, started)
        let good = check(start: started, path: chosen.path)
        XCTAssertEqual(good.0, .init(unique: 9, version: 3))
        XCTAssertEqual(good.1, ["numbers 7", "start", "path"], "the numbers first")
        XCTAssertNil(check(start: started + 1, path: chosen.path).0, "the pid is another program's")
        XCTAssertNil(check(start: started, path: "/opt/example/other").0, "it has started another file")
        XCTAssertNil(check(numbers: nil, start: nil, path: nil).0, "it is gone")
        XCTAssertNil(check(start: nil, path: nil).0, "it went in between")
        XCTAssertNil(check(numbers: nil, start: started, path: chosen.path).0)
        let maker = ProcessLabToolCalls.maker(ProcessLabToolCalls(numbers: { _ in nil }, start: { _ in started }, path: { _ in chosen.path }), program: "/opt/example/none")
        XCTAssertTrue(maker(chosen) { _ in } == nil)
    }

    func testTheWindowSaysThatItIsNotTheChosenProgram() async throws {
        let s = try await stage()
        s.rig.isThere = false
        s.session.open(Rig.program(7))
        XCTAssertEqual(s.session.status, ProcessLabSession.notTheChosen)
        XCTAssertEqual(s.session.state, .over)
    }

    func testTheLibrariesOfAMap() {
        func region(_ at: UInt64, _ size: UInt64, _ path: String?) -> StatsCore.MemoryRegion {
            var one = StatsCore.MemoryRegion(address: at, size: size)
            one.file = path.map { StatsCore.MemoryRegion.File(path: $0) }
            return one
        }
        let found = ProcessLabLibraries.of([region(0x1000, 0x10, "/x/Game"), region(0x2000, 0x10, "/x/liba"), region(0x3000, 5, nil), region(0x4000, 0x10, "/x/liba"),
                                            region(.max - 1, 9, "/x/last")], program: "/x/Game", number: 4)
        XCTAssertEqual(found.entries.map(\.name), ["Game", "liba", "last"])
        XCTAssertEqual(found.entries.map(\.size), [0x10, 0x2010, 1])
        XCTAssertEqual(found.entries.map(\.isProgram), [true, false, false])
    }

    // MARK: sec-1, W2

    func testTheToolIsStoppedWheneverTheSessionIsLetGo() async throws {
        for way in ["another", "window", "quit"] {
            let s = try await stage()
            await s.rig.open()
            let tool = s.rig.tool
            XCTAssertEqual(tool.said, ["start"], way)
            switch way {
            case "another": s.picker.picker.onPick(Rig.program(8))
            case "window": s.lab.close()
            default: s.center.post(name: NSApplication.willTerminateNotification, object: nil)
            }
            XCTAssertEqual(tool.said, ["start", "stop"], way)
            XCTAssertEqual(s.rig.tools.count, way == "another" ? 2 : 1, way)
            if way == "window" { XCTAssertTrue(s.lab.window == nil && s.lab.model == nil) }
        }
    }

    // MARK: the panel

    private static let phases = ["none", "refused", "ended", "before", "searching", "between"]
    private func panel(_ phase: String, _ shape: ValueShape) -> ScanPanel {
        var panel = ScanPanel(locale: Self.locale)
        _ = panel.handle(.program(.opened))
        _ = panel.handle(.shape(shape))
        _ = panel.handle(.value(shape == .bytes ? "48 8B" : shape == .bits ? "1?0" : shape == .together ? "4:5 F:1.5" : "5"))
        switch phase {
        case "none": _ = panel.handle(.program(.closed))
        case "refused": _ = panel.handle(.program(.refused))
        case "ended": _ = panel.handle(.program(.ended))
        case "searching": _ = panel.handle(.search)
        case "between":
            _ = panel.handle(.search)
            _ = panel.handle(.finished(1, .done(found: 3)))
        default: break
        }
        return panel
    }

    func testEachControlSendsItsEventAndShowsHowItStands() {
        let buttons: [ScanControl: ScanEvent] = [.search: .search, .next: .next, .undo: .undo, .cancel: .cancel, .allMemory: .allMemory, .usualPages: .usualPages, .allPages: .allPages]
        let fields: [ScanControl: ScanEvent] = [.value: .value("7"), .secondValue: .secondValue("7"), .start: .start("7"), .end: .end("7"), .ending: .ending("7"),
                                                  .bitCount: .bitCount("7"), .stretch: .stretch("7"), .spacing: .spacing("7")]
        let ticks: [ScanControl: (Bool) -> ScanEvent] = [.hex: { .hex($0) }, .not: { .not($0) }, .percent: { .percent($0) }, .ignoreCase: { .ignoreCase($0) }, .asNumber: { .asNumber($0) }, .repeats: { .repeats($0) }, .changedOnly: { .changedOnly($0) }]
        let pages: [ScanControl: (PageNeed) -> ScanEvent] = [.writable: { .writable($0) }, .executable: { .executable($0) }, .copied: { .copied($0) }]
        let model = ProcessLabModel(session: Rig().session, picker: LabRig().picker, libraries: { _, _ in nil })
        for phase in Self.phases {
            for shape in [ValueShape.whole4, .double, .text, .bytes, .allNumbers, .bits, .together] {
                let panel = panel(phase, shape)
                for control in ScanControl.allCases {
                    let item = ProcessLabItem(control, panel), name = "\(control), \(phase), \(shape)"
                    XCTAssertEqual(item.look, panel.look(control), name)
                    XCTAssertFalse(item.look.voice.isEmpty || item.hint.isEmpty, name)
                    if let why = item.look.reason { XCTAssertEqual(item.hint, why, name) }
                    let size = NSHostingView(rootView: ProcessLabControl(item: item, model: model)).fittingSize
                    XCTAssertEqual(size.height > 0, item.look.isThere, "\(name): drawn when it is there, no room when not")
                    switch item.form {
                    case .button(let event, _): XCTAssertEqual(event, buttons[control], name)
                    case .field(_, let event): XCTAssertEqual(event("7"), fields[control], name)
                    case .tick(_, let event): XCTAssertEqual([event(true), event(false)], ticks[control].map { [$0(true), $0(false)] }, name)
                    case .table: XCTAssertEqual(control, .table, name)
                    case .choice(let options):
                        XCTAssertEqual(options.filter(\.isOn).count, 1, name)
                        let wanted: [ScanEvent] = switch control {
                        case .rule: panel.rules.map { .rule($0) }
                        case .kind: ValueShape.allCases.map { .shape($0) }
                        case .sign: [.sign(true), .sign(false)]
                        case .step: [.everyByte(false), .everyByte(true)]
                        case .rounding: DecimalRounding.allCases.map { .rounding($0) }
                        case .base: panel.bases.map { .base($0) }
                        case .order: ScanTogether.Order.allCases.map { .order($0) }
                        default: pages[control].map { PageNeed.allCases.map($0) } ?? []
                        }
                        XCTAssertEqual(options.map(\.event), wanted, name)
                    }
                }
            }
        }
    }

    func testTheFieldsAndTheKeysOfTheDrawnPanel() async throws {
        let s = try await stage()
        await s.rig.open()
        await draw(s)
        let value = try XCTUnwrap(field(s, "Value to search for"))
        for name in ["First address", "Address to stop at", "Last digits of the address, in hex", ProcessLabLibraryRow.voice] { XCTAssertNotNil(field(s, name), name) }
        type("12x", value)
        await draw(s)
        XCTAssertEqual(s.session.panel.fields.value, "12x")
        XCTAssertNotNil(s.session.panel.note(.value))
        type("12", value)
        value.sendAction(value.action, to: value.target)
        guard case .first(let search, _, _)? = s.rig.tool.asked.last else { return XCTFail("Return did not search") }
        XCTAssertEqual(search.first, "12")
        await s.rig.answer(.success(.started))
        s.window.cancelOperation(nil)
        XCTAssertEqual(s.rig.tool.said, ["start", "cancel"], "Escape")
        await s.rig.say(.done(found: 2))
        await draw(s)
        await feed(s)
        s.session.send(.next)
        await s.rig.answer(.success(.started))
        await s.rig.say(.done(found: 1))
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("z", 6, [.command, .option])))
        XCTAssertTrue(s.rig.tool.asked.contains(.undo()))
        XCTAssertFalse(s.model.key(try key("z", 6, [.command])), "the text's own undo")
        // With no field in use Return still searches.
        let before = s.rig.tool.asked.count
        await feed(s)
        s.window.keyDown(with: try key("\r", 36))
        XCTAssertGreaterThan(s.rig.tool.asked.count, before)
    }

    func testEscapeEndsTheOpening() async throws {
        let s = try await stage()
        s.session.open(Rig.program(7))
        XCTAssertTrue(s.model.escape())
        XCTAssertEqual(s.rig.tool.said, ["start", "cancel"])
        await s.rig.say(.over(MemoryOver(.cancelled, "")))
        XCTAssertFalse(s.model.escape(), "nothing to cancel")
    }

    func testALibraryIsTheRange() async throws {
        let s = try await stage()
        await s.rig.open()
        await s.rig.settle()
        XCTAssertEqual(s.model.libraryNames, ["Shop", "libshop.dylib"])
        s.model.takeLibrary("nolib")
        XCTAssertEqual(s.model.libraryFault, .notLoaded)
        XCTAssertFalse(s.model.findsOnlyData)
        s.model.takeLibrary("libshop.dylib")
        XCTAssertEqual([s.session.panel.fields.start, s.session.panel.fields.end], ["1008", "1018"])
        XCTAssertTrue(s.model.libraryFault == nil && s.model.findsOnlyData)
        s.session.send(.allPages)
        XCTAssertFalse(s.model.findsOnlyData, "its code is looked at too")
        s.session.send(.usualPages)
        s.session.send(.allMemory)
        XCTAssertFalse(s.model.findsOnlyData)
        s.session.close()
        XCTAssertTrue(s.model.libraryNames.isEmpty && s.model.libraryText.isEmpty)
    }

    // MARK: sec-1, K3

    func testWhatIsSearchedForStaysInThePanel() async throws {
        let secret = "hunter2-correct-horse", s = try await stage()
        await s.rig.open()
        s.session.send(.shape(.text))
        s.session.send(.value(secret))
        s.session.send(.search)
        await s.rig.answer(.success(.started))
        await s.rig.say(.done(found: 2))
        await draw(s)
        XCTAssertTrue(s.rig.tool.asked.contains { if case .first(let search, _, _) = $0 { search.first == secret } else { false } })
        s.model.keep([0])
        for text in [s.window.title, s.window.frameAutosaveName, s.session.status, s.model.note, s.model.kept.problem, s.model.libraryText] { XCTAssertFalse(text?.contains(secret) == true) }
        for control in ScanControl.allCases where control != .value {
            let item = ProcessLabItem(control, s.session.panel)
            XCTAssertFalse("\(item.look) \(String(describing: item.note)) \(item.hint)".contains(secret), "\(control)")
        }
        XCTAssertFalse(ProcessLabItem(.value, s.session.panel).hint.contains(secret))
        s.lab.close()
        XCTAssertTrue(s.hands.heights.isEmpty && s.hands.copied.isEmpty, "nothing is written")
    }

    // MARK: the hits

    func testTenMillionHitsMakeOnlyTheRowsOnScreenAndNothingIsReadWhileCovered() async throws {
        let s = try await stage()
        await hits(s, 10_000_000)
        let pane = try pane(s)
        XCTAssertEqual(pane.table.numberOfRows, 10_000_000)
        pane.table.scrollRowToVisible(5_000_000)
        await draw(s)
        await feed(s)
        XCTAssertTrue(s.session.hits.contains { $0.id == 5_000_000 })
        XCTAssertLessThan(pane.made, 200)
        for case .rows(_, let count, _, _) in s.rig.tool.asked { XCTAssertLessThanOrEqual(count, MemorySearch.most) }
        XCTAssertEqual(s.rig.ticks.count, 1)
        s.hands.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await s.rig.settle()
        XCTAssertEqual(s.rig.ticks.count, 0, "no timer while nobody can see it")
        XCTAssertFalse(s.model.isVisible)
        let asked = s.rig.tool.asked.count
        await s.rig.beat()
        XCTAssertEqual(s.rig.tool.asked.count, asked)
    }

    func testARowSaysWhatChangedAndWhatCannotBeRead() async throws {
        let s = try await stage()
        await s.rig.open()
        await s.rig.search(3)
        await draw(s)
        let old = Rig.bytes(5)
        await s.rig.answer(.success(.rows([MemoryRow(address: 0x1000, old: old, now: old), MemoryRow(address: 0x100C, old: old, now: Rig.bytes(6)), MemoryRow(address: 0x9000, old: old, now: nil)])))
        await draw(s)
        let pane = try pane(s)
        XCTAssertEqual((0..<3).map(pane.spoken), ["program, 5, at the search 5", "libshop.dylib+4, 6, changed, at the search 5", "0x9000, cannot be read, at the search 5"])
        XCTAssertEqual((0..<3).map { pane.text($0, .now).isChanged }, [false, true, false])
        let cell = try XCTUnwrap(pane.table.view(atColumn: 1, row: 1, makeIfNecessary: true) as? ProcessLabHitCell)
        XCTAssertEqual(cell.label.stringValue, ProcessLabHitCell.mark + "6", "a mark beside the colour")
    }

    func testTheFirstHitIsNotUnderTheHeader() async throws {
        let s = try await stage()
        await hits(s, 5_000)
        let pane = try pane(s), scroll = try XCTUnwrap(pane.table.enclosingScrollView), header = try XCTUnwrap(pane.table.headerView)
        func gap() -> CGFloat { pane.table.convert(pane.table.rect(ofRow: 0), to: scroll).minY - header.convert(header.bounds, to: scroll).maxY }
        XCTAssertEqual(gap(), 0, accuracy: 1)
        pane.table.scrollRowToVisible(4_000)
        XCTAssertLessThan(gap(), -1_000)
        await draw(s)
        await feed(s)
        s.session.send(.search)         // New Search
        await draw(s)
        XCTAssertTrue(s.rig.tool.open.isEmpty)
        await s.rig.search(4_000, value: "6")
        await draw(s)
        XCTAssertEqual(gap(), 0, accuracy: 1, "other hits begin at the top")
    }

    func testHitsAreCopiedAndKept() async throws {
        let s = try await stage()
        await hits(s, 3)
        clearClipboard()
        let copy = s.model.copy([0, 2])
        await s.rig.settle()
        await s.rig.answer(Rig.rows(0..<3))
        await copy?.value
        XCTAssertEqual(clipboard, "program\t0\nlibshop.dylib\t2")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true, "nobody should keep it")
        XCTAssertEqual(s.hands.copied, [], "the hits do not go the way of places and names")
        let keep = s.model.keep([2])
        await s.rig.settle()
        await s.rig.answer(Rig.rows(2..<3))
        await keep?.value
        let kept = s.model.kept.list, row = kept.shown.first.flatMap { kept[$0.id]?.data }
        XCTAssertEqual(row, KeptData(place: .library(.named("libshop.dylib"), .zero), kind: .int32))
        XCTAssertEqual(s.model.note, "Kept 1.")
        s.session.send(.search)
        await s.rig.settle()
        XCTAssertNil(s.model.keep([0]), "New Search: there are none")
    }

    /// The test process's own clipboard, never that of the person.
    private var clipboard: String? { Pasteboard.general.string(forType: .string) }
    private func clearClipboard() {
        Pasteboard.general.clearContents()
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
    }

    func testSomethingCopiedWhileTheHitsAreReadStays() async throws {
        let s = try await stage()
        await hits(s, 3)
        clearClipboard()
        let copy = s.model.copy([0, 2])
        await s.rig.settle()
        Pasteboard.general.clearContents()
        Pasteboard.general.setString("other", forType: .string)
        await s.rig.answer(Rig.rows(0..<3))
        await copy?.value
        XCTAssertEqual(clipboard, "other")
    }

    func testTheLaterOfTwoCopiesIsTheOneCopied() async throws {
        let s = try await stage()
        await hits(s, 3)
        clearClipboard()
        let first = s.model.copy([0])
        await s.rig.settle()
        let second = s.model.copy([2])
        await s.rig.settle()
        await s.rig.answer(Rig.rows(0..<1))
        await s.rig.answer(Rig.rows(2..<3))
        await first?.value
        await second?.value
        XCTAssertEqual(clipboard, "libshop.dylib\t2")
    }

    func testTheWindowIsNotSavedByMacOS() async throws {
        let s = try await stage()
        XCTAssertFalse(s.window.isRestorable)
        await s.rig.open()
        s.model.open(.add)
        XCTAssertEqual(s.hands.sheets.last?.isRestorable, false)
    }

    func testTheAddSheetOpensWithTheAddressFieldAndItsKeys() async throws {
        let s = try await stage()
        await s.rig.open()
        /// The sheet as the window makes it, never on screen.
        func sheet() async throws -> (window: NSWindow, field: NSTextField, editor: NSTextView) {
            s.model.open(.add)
            let window = try XCTUnwrap(s.hands.sheets.last)
            for _ in 0..<6 {
                window.contentView?.layoutSubtreeIfNeeded()
                await s.rig.settle()
            }
            let field = try XCTUnwrap(Self.views(NSTextField.self, in: window.contentView).first { $0.accessibilityLabel() == "Address" })
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "the keyboard is in a field")
            XCTAssertTrue(editor.delegate === field, "in the address field")
            return (window, field, editor)
        }
        let added = try await sheet()
        type("libshop.dylib+4", added.field)
        added.editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(s.model.kept.list.count, 1, "Return adds")
        XCTAssertEqual(s.hands.ended, 1)
        let left = try await sheet()
        type("libshop.dylib+8", left.field)
        left.editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(s.model.kept.list.count, 1, "Escape adds nothing")
        XCTAssertEqual(s.hands.ended, 2)
        XCTAssertNil(s.model.sheet)
    }

    func testTheKeptListTakesAsManyAsItCan() async throws {
        let s = try await stage()
        await hits(s, 3)
        s.model.kept.add((0..<9_999).map { KeptContent(data: KeptData(place: .address($0), kind: .uint8)) })
        let keep = s.model.keep([0, 1, 2])
        await s.rig.settle()
        await s.rig.answer(Rig.rows(0..<1))
        await keep?.value
        XCTAssertEqual(s.model.kept.list.count, 10_000)
        XCTAssertEqual(s.model.note, "Kept 1 of 3. The kept list is full.")
        XCTAssertNil(s.model.keep([0]))
        XCTAssertEqual(s.model.note, "The kept list is full: 10,000 rows is the most.")
    }

    // MARK: sheets

    func testAnAddressIsAddedByHand() async throws {
        let s = try await stage()
        await s.rig.open()
        s.model.open(.add)
        XCTAssertEqual(s.hands.sheets.count, 1)
        let add = ProcessLabAdd(s.model)
        XCTAssertNil(add.refusal, "nothing is said before anything is typed")
        add.add()
        XCTAssertEqual(add.refusal?.reason, .empty)
        add.address = "libshap.dylib"
        XCTAssertEqual(add.refusal?.suggestion, "libshop.dylib")
        (add.address, add.name, add.kind) = ("libshop.dylib+4", "coins", .number(.uint16))
        add.add()
        let kept = s.model.kept.list
        XCTAssertEqual(kept.shown.first.flatMap { kept[$0.id] }, KeptContent(name: "coins", data: KeptData(place: .library(.named("libshop.dylib"), PlaceDistance(4)), kind: .uint16)))
        XCTAssertEqual(s.hands.ended, 1)
        XCTAssertNil(s.model.sheet)
    }

    func testASheetStaysWhileTheProgramEndsAndTheSameOneIsOfferedAgain() async throws {
        let path = "/Applications/Shop.app/Contents/MacOS/Shop"
        let s = try await stage(nil, [labSeen(7, "Shop", path: path)])
        s.picker.mac.set(7, flags: LabMac.plain)
        await s.rig.open(Rig.program(7, path, bundleID: nil))
        XCTAssertFalse(s.model.picker.isSeen, "nothing reads the list while nobody looks at it")
        s.model.open(.picker)
        XCTAssertTrue(s.model.picker.isSeen)
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        XCTAssertEqual(s.model.sheet, .picker)
        XCTAssertEqual(s.hands.ended, 0)
        s.model.close(.picker)
        XCTAssertTrue(s.model.picker.isSeen, "for Open Again")
        s.hands.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await s.rig.settle()
        XCTAssertFalse(s.model.picker.isSeen)
        s.model.open(.add)
        s.lab.close()
        XCTAssertEqual(s.hands.ended, 2, "no sheet outlives the window")
    }

    // MARK: sizes

    func testTheBorderKeepsRoomOnBothSidesAndIsRemembered() async throws {
        XCTAssertEqual(ProcessLabSplit.shown(180, in: 500), 180)
        XCTAssertEqual(ProcessLabSplit.shown(900, in: 500), 350)
        XCTAssertEqual(ProcessLabSplit.shown(5, in: 500), 110)
        let s = try await stage()
        s.model.move(kept: 200, isDone: false)
        XCTAssertEqual(s.hands.heights, [])
        s.model.move(kept: 220, isDone: true)
        XCTAssertEqual(s.hands.heights, [220])
    }

    func testAllFitsIntoTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let smallest = ProcessLabView.smallestSize(scale: size), s = try await stage(smallest)
            await hits(s, 3)
            let page = try XCTUnwrap(s.window.contentView), pane = try pane(s)
            XCTAssertEqual(page.bounds.width, smallest.width, accuracy: 0.5)
            XCTAssertEqual(page.bounds.height, smallest.height, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(pane.frame.width, 300 * size)
            XCTAssertGreaterThan(pane.frame.height, 60 * size)
            for view in Self.views(NSTextField.self, in: page) + Self.views(NSScrollView.self, in: page) where view.window != nil && !view.isHiddenOrHasHiddenAncestor {
                let frame = view.convert(view.bounds, to: page)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(view.className)")
            }
            s.lab.close()
        }
    }

    /// #3418: the bar at its narrowest, where the name is cut to nothing. A name and what is said beside it keep a good room, so the
    /// words "Changing allowed" never have to go for the button.
    func testTheProgramBarFitsTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let smallest = ProcessLabView.smallestSize(scale: size), s = try await stage(smallest)
            await s.rig.open()
            func narrowest(_ what: String) async -> CGFloat {
                await draw(s)
                let wide = NSHostingController(rootView: ProcessLabView(model: s.model)).sizeThatFits(in: NSSize(width: 1, height: smallest.height)).width
                XCTAssertLessThanOrEqual(wide, smallest.width - 240 * size, "\(what) at \(size)")
                return wide
            }
            let before = await narrowest("before")
            s.session.pressChanging()
            _ = await narrowest("asked")
            await s.rig.answer(.success(.asking))
            await s.rig.say(.mayChange(.yes))
            XCTAssertEqual(ProcessLabChanging(s.session)?.isAllowed, true)
            let allowed = await narrowest("allowed")
            XCTAssertGreaterThan(allowed, before + 40 * size, "the words are in it")
            // #3451: the word beside the name takes of its room, and leaves some.
            s.session.pressPause()
            await s.rig.answer(.success(.paused(true)))
            await draw(s)
            let paused = NSHostingController(rootView: ProcessLabView(model: s.model)).sizeThatFits(in: NSSize(width: 1, height: smallest.height)).width
            XCTAssertGreaterThan(paused, allowed + 20 * size, "the word is in it")
            XCTAssertLessThanOrEqual(paused, smallest.width - 150 * size, "paused at \(size)")
            s.lab.close()
        }
    }

    /// #3485: of a hit and of a kept row, over the window.
    func testAHitAndAKeptRowSayWhoUsesThem() async throws {
        let s = try await stage()
        await hits(s, 3)
        let pane = try pane(s)
        var sheets: [ProcessLabUsesWindow] = []
        pane.present = { sheet, _ in if let sheet = sheet as? ProcessLabUsesWindow { sheets.append(sheet) } }
        func item() throws -> ProcessMenuItem { try XCTUnwrap(pane.menu(at: 1)?.items.first { $0.title == "Used By\u{2026}" } as? ProcessMenuItem) }
        XCTAssertTrue(try item().isEnabled, "the loaded files were not read yet")
        try item().press()
        XCTAssertEqual(sheets.map(\.list.address), [0x1004])
        XCTAssertEqual(sheets.first?.list.way, .users)
        sheets.first?.close()
        XCTAssertTrue(s.model.kept.uses === s.model.uses)
        XCTAssertTrue(s.model.uses.onGo != nil && s.model.uses.onShowBytes != nil)
        s.session.close()
        XCTAssertTrue(s.model.uses.sheet(for: 0x1004, .users) == nil)
    }

    /// #3434
    func testAResultIsTypedOver() async throws {
        let s = try await stage()
        await hits(s, 3)
        s.session.pressChanging()
        while s.rig.tool.open.contains(where: { if case .values = $0.ask { true } else { false } }) { await s.rig.answer(.failure(.unreadable)) }
        await s.rig.answer(.success(.asking))
        await s.rig.say(.mayChange(.yes))
        await draw(s)
        let pane = try pane(s), now = try XCTUnwrap(ProcessLabHitsPane.Column.allCases.firstIndex(of: .now))
        XCTAssertEqual(pane.menu(at: 1)?.items.first?.isEnabled, true)
        var shown: [UInt64?] = []
        s.model.showBytes = { shown.append($0) }     // #3445
        (pane.menu(at: 1)?.items.first { $0.title == "Show Bytes" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(shown, [0x1004])
        s.model.showCode = { shown.append($0) }      // #3481
        (pane.menu(at: 1)?.items.first { $0.title == "Show Code Here" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(shown, [0x1004, 0x1004])
        pane.beginChange([1])
        let cell = try XCTUnwrap(pane.table.view(atColumn: now, row: 1, makeIfNecessary: true) as? ProcessLabHitCell)
        XCTAssertTrue(cell.label.isEditable)
        cell.label.stringValue = "77"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: cell.label, userInfo: ["NSTextMovement": NSTextMovement.return.rawValue]))
        await draw(s)
        XCTAssertEqual(pane.text(1, .now).text, "1" + KeptTableWords.going, "the old one until the tool has answered")
        await s.rig.answer(.success(.values([Rig.bytes(1)])))
        XCTAssertEqual(s.rig.tool.open.first?.ask, .change([MemoryChange(address: 0x1004, new: Rig.bytes(77), expected: Rig.bytes(1))]))
        await draw(s)
        XCTAssertEqual(pane.text(1, .now).text, "1" + KeptTableWords.going, "asked is not written")
        await s.rig.answer(.success(.changed([.written(old: Rig.bytes(1))])))
        await draw(s)
        XCTAssertEqual(pane.text(1, .now).text, "77")
        XCTAssertTrue(s.window.undoManager?.undoActionName == "Change Value of Row")
        s.session.close()
        await draw(s)
        XCTAssertNotNil(s.model.whyNotChange)
        XCTAssertNotNil(s.model.kept.choiceObstacle)
    }

    /// #3529: the sheet stays open while another program is opened, and that one has as many results.
    func testTheSheetForSeveralResultsIsOnlyForThese() async throws {
        let s = try await stage()
        await hits(s, 3)
        let pane = try pane(s)
        var sheets: [KeptValueWindow] = []
        pane.present = { sheet, _ in (sheet as? KeptValueWindow).map { sheets.append($0) } }
        pane.beginChange([0, 1])
        let sheet = try XCTUnwrap(sheets.last)
        await s.rig.open(Rig.program(8, start: 30))
        await s.rig.search(3)
        await draw(s)
        await feed(s)
        XCTAssertTrue(s.model.whyNotChange == nil, "others could be changed")
        sheet.field.stringValue = "77"
        sheet.take()
        await draw(s)
        XCTAssertEqual(s.model.note, "The results are others by now, so nothing was changed.")
        XCTAssertFalse(s.rig.tool.open.contains { if case .rows = $0.ask { true } else { false } }, "not even asked for")
    }

    /// #3496: typed in the window, as small as it goes.
    func testAFormulaInTheWindow() async throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1; ThemeRuntime.scale = saved.2 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            NSApp?.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            for size in [1, 1.15] {
                ThemeRuntime.scale = size
                let s = try await stage(ProcessLabView.smallestSize(scale: size))
                s.window.appearance = NSApp?.appearance
                await s.rig.open()
                s.session.send(.rule(.formula))
                await draw(s)
                XCTAssertNil(field(s, "Value to search for"), "one field in place of the other")
                for text in ["value > 100 and valu < 5", "value > 100 and value % 5 = 0"] {
                    type(text, try XCTUnwrap(field(s, "Formula to search by")))
                    await draw(s)
                    let panel = s.session.panel, isRead = !text.contains("valu ")
                    XCTAssertEqual(panel.fields.typed, text)
                    XCTAssertEqual(panel.look(.search).isOn, isRead)
                    XCTAssertEqual(panel.note(.value) == nil, isRead)
                    let drawn = NSHostingView(rootView: ProcessLabControl(item: ProcessLabItem(.value, panel), model: s.model)).fittingSize
                    XCTAssertTrue(drawn.height > 0 && drawn.width < ProcessLabPanelView.width * size, "\(drawn) at \(size)")
                }
                XCTAssertEqual(try XCTUnwrap(s.window.contentView).bounds.width, ProcessLabView.smallestSize(scale: size).width, accuracy: 0.5)
                s.session.send(.search)
                guard case .first(let search, _, _)? = s.rig.tool.open.first?.ask else { return XCTFail("no search") }
                XCTAssertEqual(search.first, "value > 100 and value % 5 = 0")
                s.lab.close()
            }
        }
    }

    func testPictures() async throws {
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        guard let dir else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.increaseContrast)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1; ThemeRuntime.increaseContrast = saved.2 }
        for (isDark, isStrong) in [(true, false), (false, false), (true, true), (false, true)] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            ThemeRuntime.increaseContrast = isStrong
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for isSmall in [true, false] {
                let s = try await stage(isSmall ? ProcessLabView.smallestSize(scale: ThemeRuntime.scale) : nil)
                s.window.appearance = look
                func take(_ name: String) async throws {
                    await draw(s)
                    try save(name, s.window)
                }
                func save(_ name: String, _ window: NSWindow) throws {
                    let page = try XCTUnwrap(window.contentView)
                    page.wantsLayer = true
                    page.layoutSubtreeIfNeeded()
                    page.displayIfNeeded()
                    let size = page.bounds.size
                    let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    ctx.translateBy(x: 0, y: size.height * 2)
                    ctx.scaleBy(x: 2, y: -2)   // the hosting layers are flipped
                    try XCTUnwrap(page.layer).render(in: ctx)
                    try write(name, NSBitmapImageRep(cgImage: XCTUnwrap(ctx.makeImage())))
                    // The same by the views: one that draws more than its place would paint over the others here.
                    for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                    let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                    page.cacheDisplay(in: page.bounds, to: picture)
                    try write("views-" + name, picture)
                }
                func write(_ name: String, _ picture: NSBitmapImageRep) throws {
                    let png = try XCTUnwrap(picture.representation(using: .png, properties: [:])), file = "\(name)-\(isDark ? "dark" : "light")\(isStrong ? "-contrast" : "")-\(isSmall ? "small" : "usual").png"
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
                }
                try await take("1-none")
                await s.rig.open()
                try await take("2-before")
                s.session.pressChanging()
                await s.rig.answer(.success(.asking))
                try await take("2-asking")
                await s.rig.say(.mayChange(.yes))
                try await take("2-changing")
                await s.rig.say(.mayChange(.takenBack))
                for (sheet, name) in [(ProcessLabModel.Sheet.picker, "7-picker"), (.add, "8-add")] {
                    s.model.open(sheet)
                    let window = try XCTUnwrap(s.hands.sheets.last)
                    window.appearance = look
                    await s.rig.settle()
                    try save(name, window)
                    s.model.close(sheet)
                }
                s.session.send(.value("12x"))
                try await take("3-refusal")
                s.session.send(.value("5"))
                s.model.takeLibrary("libshop.dylib")
                try await take("9-library")
                s.session.send(.search)
                await s.rig.answer(.success(.started))
                await s.rig.say(.progress(done: 40, all: 100))
                try await take("4-searching")
                await s.rig.say(.done(found: 1_234))
                await draw(s)
                let old = Rig.bytes(5)
                let rows = (0..<1_000).map { (row: Int) -> MemoryRow in
                    let now: [UInt8]? = row % 7 == 3 ? nil : row % 3 == 1 ? Array(Rig.bytes(1_250_000)) : Array(old)
                    return MemoryRow(address: UInt64(0x1000 + row * 4), old: old, now: now.map { .init($0) })
                }
                await s.rig.answer(.success(.rows(rows)))
                try await take("5-hits")
                await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
                try await take("6-ended")
                s.lab.close()
            }
        }
    }
}
