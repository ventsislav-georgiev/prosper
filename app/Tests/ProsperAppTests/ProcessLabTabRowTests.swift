import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3603: the row of searches, its menu, its keys and what VoiceOver is told. Over a made-up tool, in a window that is never on screen.
@MainActor
final class ProcessLabTabRowTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private final class Hands { var isCovered = false, said: [String] = [], closed = 0, mayClose = true, memory: [UInt64: [UInt8]] = [:], changes: [MemoryChange] = [] }
    private struct Stage {
        let rig: Rig, model: ProcessLabModel, lab: ProcessLabWindow, window: NSWindow, hands: Hands
        var session: ProcessLabSession { rig.session }
    }
    private static let small = ProcessLabView.smallestSize(scale: 1)

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func stage(_ size: NSSize = small) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = Rig(), hands = Hands()
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")),
                                    icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        model.announceTab = { hands.said.append($0) }
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in hands.isCovered }
        lab.begin = { _, _ in }
        lab.end = { _, _ in }
        lab.quitting = NotificationCenter()
        lab.show()
        let window = try XCTUnwrap(lab.window)
        window.setContentSize(size)
        addTeardownBlock { @MainActor in lab.close() }
        let stage = Stage(rig: rig, model: model, lab: lab, window: window, hands: hands)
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
    private static let value = "Value to search for"
    private func type(_ text: String, _ field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    private func key(_ letters: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = [], again: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letters,
                                       charactersIgnoringModifiers: letters, isARepeat: again, keyCode: code))
    }

    /// The made-up program: the results of set 1 lie at 0x1000 and are 100, 101..., those of set 2 at 0x5000 and are 200, 201...
    private static func at(_ row: Int, _ set: Int) -> UInt64 { (set == 1 ? 0x1000 : 0x5000) + UInt64(row) * 4 }
    private func serve(_ s: Stage) async {
        for _ in 0..<40 {
            await draw(s)
            guard let ask = s.rig.tool.open.first?.ask else { return }
            switch ask {
            case .rows(let from, let count, _, let set):
                await s.rig.answer(.success(.rows((from..<from + count).map { row in
                    let bytes = Rig.bytes(Int32((set == 1 ? 100 : 200) + row)), at = Self.at(row, set)
                    return MemoryRow(address: at, old: bytes, now: s.hands.memory[at] ?? bytes)
                })))
            case .values(let spots):
                await s.rig.answer(.success(.values(spots.map { spot in
                    s.hands.memory[spot.address] ?? Rig.bytes(Int32((spot.address < 0x5000 ? 100 : 200) + Int(spot.address & 0xFFF) / 4))
                })))
            case .change(let list):
                s.hands.changes += list
                for one in list { s.hands.memory[one.address] = one.new }
                await s.rig.answer(.success(.changed(list.map { .written(old: $0.expected) })))
            default: await s.rig.answer(.failure(.unreadable))
            }
        }
    }
    /// Two tabs made by `addTab`, three results in each. The first is shown, and the program may be changed.
    private func two(_ size: NSSize = small) async throws -> (s: Stage, a: ProcessLabTab, b: ProcessLabTab) {
        let s = try await stage(size), a = s.session.shown
        await s.rig.open()
        await s.rig.say(.mayChange(.yes))
        await s.rig.search(3)
        await serve(s)
        let b = try XCTUnwrap(s.session.addTab())
        await s.rig.search(3, set: 2)
        await serve(s)
        s.session.show(tab: a)
        await serve(s)
        return (s, a, b)
    }

    // MARK: what #3602 left: presses across a switch

    func testAHotkeyPressedInOneTabIsAnsweredThere() async throws {
        let s = LabKeysRig(), lab = s.rig.lab, session = lab.session
        await s.open()
        let a = session.shown
        await lab.search(9)
        let b = try XCTUnwrap(session.addTab())
        await lab.search(4, set: 2)
        session.show(tab: a)
        s.add(.search, .next, LabKeysRig.k)
        XCTAssertTrue(s.down())
        session.show(tab: b)
        await lab.answer(.success(.started))
        await lab.say(.done(found: 2, set: 1))
        XCTAssertEqual([a.count, b.count], [2, 4])
        XCTAssertEqual(session.look(of: a).dot, .done)
        XCTAssertNil(session.look(of: b).dot)
        XCTAssertNil(b.words)
    }

    func testAValueTypedOverIsWrittenOnlyAfterReturnAndOnlyForItsTab() async throws {
        enum Way: CaseIterable { case noReturn, before, beforeItIsDrawn, wrong }
        for way in Way.allCases {
            let (s, a, b) = try await two(), pane = try pane(s), now = try XCTUnwrap(ProcessLabHitsPane.Column.allCases.firstIndex(of: .now))
            pane.beginChange([1])
            let cell = try XCTUnwrap(pane.table.view(atColumn: now, row: 1, makeIfNecessary: true) as? ProcessLabHitCell)
            XCTAssertTrue(cell.label.isEditable, "\(way)")
            cell.label.stringValue = way == .wrong ? "x" : "77"
            func end() {
                pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: cell.label, userInfo: ["NSTextMovement": NSTextMovement.return.rawValue]))
            }
            if way == .before || way == .wrong { end() }
            s.session.show(tab: b)
            if way == .beforeItIsDrawn { end() }
            await serve(s)
            let isWritten = way == .before || way == .beforeItIsDrawn
            XCTAssertEqual(s.hands.changes, isWritten ? [MemoryChange(address: 0x1004, new: Rig.bytes(77), expected: Rig.bytes(101))] : [], "\(way)")
            XCTAssertEqual(s.session.hits.map(\.now), ["200", "201", "202"], "\(way)")
            XCTAssertNil(b.desk.note, "\(way)")
            XCTAssertEqual(a.desk.note != nil, way == .wrong, "a Return that wrote nothing says so in its tab: \(way) \(a.desk.note ?? "")")
            for one in Self.views(ProcessLabHitCell.self, in: pane) { XCTAssertFalse(one.label.isEditable, "no cell of the other tab takes the keys: \(way)") }
            XCTAssertFalse(cell.label.isEditable, "\(way)")
            XCTAssertFalse(Self.views(ProcessLabHitCell.self, in: pane).contains { $0.label.stringValue == "77" }, "\(way)")
            s.session.show(tab: a)
            await serve(s)
            XCTAssertEqual(s.session.hits.map(\.now), ["100", isWritten ? "77" : "101", "102"], "\(way)")
            s.lab.close()
        }
    }

    func testCopyKeepAndChangeTakeTheirOwnTabAcrossASwitch() async throws {
        let (s, _, b) = try await two()
        defer { Pasteboard.general.clearContents() }
        Pasteboard.general.clearContents()
        let copying = s.model.copy([0, 1])
        s.session.show(tab: b)
        await serve(s)
        await copying?.value
        let copied = try XCTUnwrap(Pasteboard.general.string(forType: .string)).split(separator: "\n").map { $0.split(separator: "\t").last.map(String.init) }
        XCTAssertEqual(copied, ["100", "101"])

        // And the other way round.
        let changing = s.model.change([2], to: "55")
        s.session.show(tab: try XCTUnwrap(s.session.tabs.first))
        await serve(s)
        await changing?.value
        await serve(s)
        XCTAssertEqual(s.hands.changes, [MemoryChange(address: 0x5008, new: Rig.bytes(55), expected: Rig.bytes(202))])
        XCTAssertEqual(s.hands.memory, [0x5008: Rig.bytes(55)], "nothing else in the program")
    }

    func testKeepAsAcrossASwitchKeepsTheChosenKindOfItsOwnResult() async throws {
        let s = try await stage(), a = s.session.shown
        await s.rig.open()
        s.session.send(.shape(.allNumbers))
        await s.rig.search(1)
        await draw(s)
        func answer() async {
            for _ in 0..<12 {
                await draw(s)
                guard let ask = s.rig.tool.open.first?.ask else { return }
                let bytes: [UInt8] = [5, 0, 0, 0], types = ScanTypes(bits: [.int16, .int32].reduce(0) { $0 | ScanTypes.bit($1) }).map(ScanDetail.types)
                if case .rows = ask { await s.rig.answer(.success(.rows([MemoryRow(address: 0x1000, old: bytes, now: bytes, detail: types)]))) } else { await s.rig.answer(.failure(.unreadable)) }
            }
        }
        await answer()
        let item = try XCTUnwrap(try pane(s).menu(at: 0)?.items.last { $0.title.hasPrefix("Keep as ") } as? ProcessMenuItem)
        let b = try XCTUnwrap(s.session.addTab())
        await draw(s)
        item.press()
        await answer()
        let kinds = s.model.kept.list.shown.map { s.model.kept.list[$0.id]?.data?.kind }
        guard kinds.count == 1, case .number(let type)?? = kinds.first else { return XCTFail("\(kinds) \(a.desk.note ?? "")") }
        XCTAssertEqual("Keep as \(ScanWords.name(type))", item.title)
        XCTAssertEqual(a.desk.note, "Kept 1.")
        XCTAssertNil(b.desk.note)
    }

    /// The field on screen is one and the same view for all tabs, and the switch can come before the last key was drawn.
    func testTheFieldsShowTheirOwnTab() async throws {
        let (s, a, b) = try await two()
        type("41", try XCTUnwrap(field(s, Self.value)))
        s.session.show(tab: b)
        await draw(s)
        let field = try XCTUnwrap(field(s, Self.value))
        XCTAssertEqual(field.stringValue, "5")
        type("42", field)
        XCTAssertEqual([a.panel.fields.value, b.panel.fields.value], ["41", "42"])
    }

    // MARK: the row

    private func tabs(_ tree: [AXTreeNode]) -> [AXTreeNode] { tree.filter { !$0.ignored && $0.label.hasPrefix("Search ") && $0.label.contains(": ") } }

    func testTheRowIsThereFromTheSecondTabOnAndAllTabsAreEquallyWide() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let s = try await stage(), page = try XCTUnwrap(s.window.contentView)
        await s.rig.open()
        await draw(s)
        func tree() -> [AXTreeNode] { AXTreeSupport.poll(page) { $0.contains { $0.reads(ProcessLabView.pick) } } }
        XCTAssertFalse(tree().contains { $0.named(ProcessLabTabRow.voice) || $0.named(ProcessLabTabRow.new) }, "with one tab all is as it was")
        for (count, wide) in [(2, 180.0), (3, 180), (8, 104)] {
            while s.session.tabs.count < count { s.model.pressNewTab() }
            await draw(s)
            let found = tabs(tree())
            XCTAssertEqual(found.map(\.label), (1...count).map { "Search \($0): 4 bytes" })
            XCTAssertEqual(found.filter(\.selected).map(\.label), ["Search \(count): 4 bytes"])
            let left = found.map(\.frame.minX)
            for (one, next) in zip(left, left.dropFirst()) { XCTAssertEqual(next - one, wide, accuracy: 0.5, "\(count)") }
            XCTAssertTrue(tree().contains { $0.named(ProcessLabTabRow.voice) })
        }
        XCTAssertEqual(tree().first { $0.named(ProcessLabTabRow.new) }?.enabled, false, "eight are the most")
        XCTAssertEqual(page.bounds.width, Self.small.width, accuracy: 0.5)
        while s.session.tabs.count > 1 { s.model.pressClose(s.session.shown) }
        await draw(s)
        XCTAssertFalse(tree().contains { $0.named(ProcessLabTabRow.voice) })
    }

    /// The number stays whatever is cut, at each size of the texts.
    func testTheNumberFitsInTheNarrowestTab() {
        for scale in [0.85, 1, 1.15, 1.3] as [CGFloat] {
            let wide = ProcessLabTabRow.wide(ProcessLabView.smallestSize(scale: scale).width, ProcessLabSession.mostTabs, scale: scale)
            let text = ("Search 8:\u{2026}" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12 * scale, weight: .semibold)]).width.rounded(.up) + 1
            XCTAssertLessThanOrEqual(text, wide - 31 * scale, "\(scale)")
        }
        XCTAssertEqual(ProcessLabTabRow.wide(0, 8, scale: 1), 0)
    }

    /// A high list below gives way, not the results.
    func testTheRowTakesNothingFromTheResultsOfASmallWindow() async throws {
        let s = try await stage(), pane = try pane(s)
        await s.rig.open()
        s.model.move(kept: 900, isDone: false)
        await draw(s)
        let high = pane.frame.height
        XCTAssertGreaterThan(high, 80)
        for _ in 0..<7 { s.model.pressNewTab() }
        await draw(s)
        XCTAssertEqual(try self.pane(s).frame.height, high, accuracy: 1)
    }

    // MARK: the menu

    func testTheMenusSayWhatCanBeDone() async throws {
        let (s, a, b) = try await two()
        func menu(_ tab: ProcessLabTab) -> ProcessLabTabMenu { ProcessLabTabMenu(s.session, s.session.look(of: tab)) }
        XCTAssertEqual(menu(a).canCancel, false)
        XCTAssertEqual(menu(a).whyNotReopen, ProcessLabSession.noClosedTab)
        s.session.send(.next)
        await s.rig.answer(.success(.started))
        s.model.run(.new, a)
        XCTAssertEqual(s.session.tabs.count, 3)
        XCTAssertTrue(menu(a).canCancel, "also of one that is not on screen")
        s.model.run(.cancel, b)
        XCTAssertEqual(s.rig.tool.cancels, [])
        s.model.run(.cancel, a)
        XCTAssertEqual(s.rig.tool.cancels, [1])
        await s.rig.say(.stopped(.cancelled, set: 1))
        // The one that was clicked, not the one on screen.
        s.model.run(.close, b)
        XCTAssertEqual(s.session.tabs.map(\.number), [1, 3])
        XCTAssertEqual(s.session.shown.number, 3)
        XCTAssertNil(menu(a).whyNotReopen)
        s.model.run(.reopenTab)
        XCTAssertEqual(s.session.tabs.map(\.number), [1, 2, 3])
        while s.session.whyNotAddTab == nil { s.model.run(.newTab) }
        XCTAssertEqual(ProcessLabBarMenu(s.session, s.model.practice).whyNotAdd, ProcessLabSession.noMoreTabs)
        XCTAssertEqual(menu(a).whyNotAdd, ProcessLabSession.noMoreTabs)
    }

    // MARK: a name in its place

    func testANameIsKeptByReturnOnlyAndCleaned() async throws {
        let (s, a, b) = try await two()
        func begin(_ line: UInt = #line) async throws -> NSTextField {
            s.model.run(.rename, b)
            await draw(s)
            let new = try XCTUnwrap(self.field(s, ProcessLabTabRow.fieldVoice), "naming: \(s.model.naming?.tab === b), shown: \(s.session.shown === b)", line: line)
            XCTAssertTrue((s.window.firstResponder as? NSTextView)?.delegate === new, "it has the keys")
            return new
        }
        var field = try await begin()
        XCTAssertEqual(field.stringValue, "Search 2: 4 bytes")
        XCTAssertTrue(s.session.shown === a, "a name is given without showing the tab")
        type("  Go\u{202E}ld\n\u{7} ", field)
        field.sendAction(field.action, to: field.target)
        await draw(s)
        XCTAssertEqual(b.name, "Gold")
        XCTAssertFalse(ProcessLabTabCell.tip(s.session.look(of: b)).unicodeScalars.contains("\u{202E}"))
        XCTAssertTrue(self.field(s, ProcessLabTabRow.fieldVoice) == nil)
        XCTAssertTrue((s.window.firstResponder as? NSTextView)?.delegate === self.field(s, Self.value), "the keys go back")
        let kept = b.name

        field = try await begin()
        type("Other", field)
        XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        await draw(s)
        XCTAssertEqual(b.name, kept, "Escape")

        // The keys go elsewhere, and another tab comes.
        for isTurned in [false, true] {
            field = try await begin()
            type("Other", field)
            if isTurned { XCTAssertTrue(s.model.turnTab(back: false)) } else { s.window.makeFirstResponder(nil) }
            await draw(s)
            XCTAssertTrue(s.model.naming == nil, "turned: \(isTurned)")
            XCTAssertEqual(b.name, kept)
        }

        field = try await begin()
        type("Half", field)
        s.model.run(.rename, b)
        await draw(s)
        XCTAssertEqual(self.field(s, ProcessLabTabRow.fieldVoice)?.stringValue, "Half", "asked for once more")
        type("", field)
        field.sendAction(field.action, to: field.target)
        XCTAssertEqual(b.name, "Search 2: 4 bytes")
        await draw(s)       // the keys go back first
        // Asked for another tab meanwhile: the field that goes does not take the new one with it.
        field = try await begin()
        type("Other", field)
        s.model.run(.rename, a)
        await draw(s)
        XCTAssertTrue(s.model.naming?.tab === a)
        XCTAssertEqual(self.field(s, ProcessLabTabRow.fieldVoice)?.stringValue, a.name)
        XCTAssertEqual(b.name, "Search 2: 4 bytes")
        s.model.leaveNaming()
        await draw(s)
        // Return without a change gives it no name: the kind in it still follows.
        field = try await begin()
        field.sendAction(field.action, to: field.target)
        XCTAssertNil(b.given)
    }

    // MARK: the keys

    func testTheKeysOfTheTabs() async throws {
        let s = try await stage(), session = s.session
        await s.rig.open()
        await draw(s)
        // What is typed into a field is no key of a tab.
        for letter in ["t", "w", "T", "\t"] { XCTAssertFalse(s.model.key(try key(letter))) }
        XCTAssertFalse(s.model.key(try key("t", 17, [.command, .option])))
        XCTAssertEqual(session.tabs.count, 1)

        let search = try XCTUnwrap(field(s, Self.value))
        s.window.makeFirstResponder(search)
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("t", 17, .command)))
        await draw(s)
        XCTAssertEqual(session.shown.number, 2)
        XCTAssertTrue((s.window.firstResponder as? NSTextView)?.delegate === field(s, Self.value), "the new one can be typed into")
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("t", 17, .command, again: true)))
        XCTAssertEqual(session.tabs.count, 2, "held down it makes one")
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("t", 17, .command)))

        // From a text field too.
        for (flags, wanted) in [(NSEvent.ModifierFlags.control, [1, 2, 3]), ([.control, .shift], [2, 1, 3])] {
            for number in wanted {
                s.window.sendEvent(try key("\t", 48, flags))
                XCTAssertEqual(session.shown.number, number)
            }
        }

        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("w", 13, .command)))
        XCTAssertEqual(session.tabs.map(\.number), [1, 2])
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("w", 13, .command, again: true)))
        XCTAssertEqual(session.tabs.map(\.number), [1, 2], "held down it closes one")
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("T", 17, [.command, .shift])))
        XCTAssertEqual(session.tabs.map(\.number), [1, 2, 3])
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("T", 17, [.command, .shift])))
        XCTAssertEqual(s.model.note, ProcessLabSession.noClosedTab, "it says why not")
        while session.tabs.count < 8 { s.model.pressNewTab() }
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key("t", 17, .command)))
        XCTAssertEqual(s.model.note, ProcessLabSession.noMoreTabs)
    }

    func testCommandWClosesTheWindowOnlyWithOneTabAndAsksFirst() async throws {
        let s = try await stage(), window = try XCTUnwrap(s.window as? ProcessLabNSWindow), hands = s.hands
        await s.rig.open()
        window.mayClose = { hands.closed += 1; return false }
        s.model.pressNewTab()
        XCTAssertTrue(window.performKeyEquivalent(with: try key("w", 13, .command)))
        XCTAssertEqual([s.session.tabs.count, hands.closed], [1, 0])
        XCTAssertTrue(window.performKeyEquivalent(with: try key("w", 13, .command, again: true)))
        XCTAssertEqual(hands.closed, 0, "still held")
        XCTAssertFalse(s.model.keyClosesTab(isRepeat: false))
        XCTAssertFalse(s.model.turnTab(back: false), "AppKit has Control-Tab")
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertEqual(hands.closed, 1)
    }

    func testUnderASheetTheKeysDoNothing() async throws {
        let s = try await stage(), session = s.session
        await s.rig.open()
        s.model.pressNewTab()
        s.model.pressNewTab()
        s.model.pressClose(session.shown)
        s.model.open(.add)
        XCTAssertTrue(s.model.key(try key("t", 17, .command)))
        XCTAssertTrue(s.model.key(try key("T", 17, [.command, .shift])))
        XCTAssertTrue(s.model.keyClosesTab(isRepeat: false))
        XCTAssertFalse(s.model.turnTab(back: false))
        XCTAssertEqual(session.tabs.map(\.number), [1, 2])
        XCTAssertEqual(session.shown.number, 2)
    }

    // MARK: VoiceOver

    /// A node and its acts as VoiceOver finds them.
    private func acts(_ label: String, in e: Any, depth: Int = 0) -> [NSAccessibilityCustomAction] {
        guard depth < 60, let o = e as? NSObject else { return [] }
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == label, o.responds(to: Selector(("accessibilityCustomActions"))),
           let found = o.value(forKey: "accessibilityCustomActions") as? [NSAccessibilityCustomAction], !found.isEmpty { return found }
        for child in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] {
            let found = acts(label, in: child, depth: depth + 1)
            if !found.isEmpty { return found }
        }
        return []
    }

    func testEachTabSaysItsNameItsStateAndWhatCanBeDone() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (s, a, b) = try await two(), page = try XCTUnwrap(s.window.contentView)
        s.session.send(.next)
        await s.rig.answer(.success(.started))
        s.session.show(tab: b)
        await draw(s)
        let found = tabs(AXTreeSupport.poll(page) { self.tabs($0).count == 2 })
        XCTAssertEqual(found.map(\.label), ["Search 1: 4 bytes", "Search 2: 4 bytes"])
        XCTAssertEqual(found.map(\.value), ["searching", "3 results"])
        XCTAssertEqual(found.map(\.selected), [false, true])
        XCTAssertEqual(acts("Search 1: 4 bytes", in: page).map(\.name).sorted(), [ProcessLabTabRow.cancel, "Close", "Rename"])
        XCTAssertEqual(acts("Search 2: 4 bytes", in: page).map(\.name).sorted(), ["Close", "Rename"])
        await s.rig.say(.done(found: 1_234, set: 1))
        await draw(s)
        XCTAssertEqual(tabs(AXTreeSupport.poll(page) { self.tabs($0).first?.value == "1,234 results" }).first?.value, "1,234 results")
        XCTAssertEqual(s.session.look(of: a).dot, .done)
        s.model.pressShow(a)
        XCTAssertNil(s.session.look(of: a).dot, "it was seen")
        s.model.pressShow(b)
        XCTAssertNil(s.session.look(of: a).dot)
    }

    func testTheEndOfAHiddenSearchIsSaidOnceAndNotWhileTheWindowIsHidden() async throws {
        let (s, a, b) = try await two()
        func next(_ found: MemoryNews) async {
            s.session.show(tab: a)
            await serve(s)
            s.session.send(.next)
            await s.rig.answer(.success(.started))
            XCTAssertTrue(a.isSearching, "control")
            s.session.show(tab: b)
            await s.rig.say(found)
            await serve(s)
        }
        await next(.done(found: 1, set: 1))
        XCTAssertEqual(s.hands.said, ["Search 1: 4 bytes has ended: 1 result"])
        s.session.show(tab: a)
        s.session.show(tab: b)
        await draw(s)
        XCTAssertEqual(s.hands.said.count, 1, "once")
        await next(.stopped(.cancelled, set: 1))
        XCTAssertEqual(s.hands.said.count, 1, "the person ended it")
        // On screen the panel says it.
        s.session.show(tab: a)
        await serve(s)
        s.session.send(.next)
        await s.rig.answer(.success(.started))
        await s.rig.say(.done(found: 1, set: 1))
        XCTAssertEqual(s.hands.said.count, 1)

        s.hands.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        XCTAssertFalse(s.model.isVisible)
        await next(.done(found: 1, set: 1))
        XCTAssertEqual(s.hands.said.count, 1, "nobody sees the window")
        XCTAssertEqual(s.session.look(of: a).dot, .done, "the dot says it later")
        s.hands.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await draw(s)
        XCTAssertEqual(s.hands.said.count, 1)
    }

    func testWhatWasTypedStandsOnlyInItsFields() async throws {
        let secret = "73819265", off = AXTreeSupport.axOn()
        defer { off() }
        let (s, a, b) = try await two()
        s.session.send(.value(secret))
        s.session.send(.next)
        s.session.show(tab: b)
        XCTAssertEqual(a.panel.fields.value, secret, "control")
        let (window, row) = AXTreeSupport.hosted(ProcessLabTabRow(model: s.model, session: s.session, room: 860), CGSize(width: 860, height: 24))
        defer { window.close() }
        let tree = AXTreeSupport.poll(row) { self.tabs($0).count == 2 }
        XCTAssertEqual(tabs(tree).count, 2)
        for one in tree { XCTAssertFalse("\(one)".contains(secret.prefix(4)), "\(one)") }
        for look in s.session.looks { XCTAssertFalse(ProcessLabTabCell.tip(look).contains(secret.prefix(4))) }
        XCTAssertTrue(ProcessLabTabCell.tip(s.session.look(of: a)).hasPrefix(a.name + "\n"), "the whole name")
        XCTAssertFalse(s.window.title.contains(secret.prefix(4)))
        for _ in 0..<2 where s.rig.tool.open.first != nil { await s.rig.answer(.success(.started)) }
        await s.rig.say(.done(found: 1, set: 1))
        XCTAssertEqual(s.hands.said.count, 1)
        XCTAssertFalse("\(s.hands.said)".contains(secret.prefix(4)))
    }

    // MARK: who may

    /// The button, the menus and the keys make, close, bring back and name a tab. No agent, script or command does.
    /// A script cancels the one search of its own seat (#3611), no tab's.
    func testOnlyTheRowTheMenusAndTheKeysDoAnythingWithTabs() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let row = "ProcessLabTabRow.swift"
        // The calls of the session stand in the one file; those of the model where a person presses.
        let inLab = [".newTab(": [String](), ".addTab(": [row], ".reopen(": [row], ".close(tab:": [row], "session.rename(": [row], ".cancelSearch(of:": [row, "ProcessLabScriptSeat.swift"]]
        let anywhere = ["pressNewTab(": [row, "ProcessLabOwnNamesGoTo.swift"], "pressReopen(": [row, "ProcessLabOwnNamesGoTo.swift"], "pressClose(": [row], "keepName(": [row],
                        "keyOfTabs(": [row, "ProcessLabModel.swift"], "keyClosesTab(": [row, "ProcessLabWindow.swift"]]
        var found: [String: Set<String>] = [:], count = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8), isLab = file.path.contains("/ProcessLab/")
            count += isLab ? 1 : 0
            for call in anywhere.keys.map({ $0 }) + (isLab ? inLab.keys.map { $0 } : []) where text.contains(call) { found[call, default: []].insert(file.lastPathComponent) }
        }
        XCTAssertGreaterThan(count, 20)
        for (call, files) in inLab.merging(anywhere, uniquingKeysWith: { first, _ in first }) { XCTAssertEqual(found[call] ?? [], Set(files), call) }
        // The live window speaks.
        let window = try String(contentsOf: sources.appendingPathComponent("ProsperApp/ProcessLab/ProcessLabWindow.swift"), encoding: .utf8)
        XCTAssertTrue(window.contains("model.announceTab = { ProcessListSaver.shared.announce($0) }"))
    }

    // MARK: for the eye

    func testLooks() async throws {
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        try await looks { name, png in
            if let dir { try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name)) }
        }
    }
    private func looks(_ take: (String, Data) throws -> Void) async throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            for (name, size) in [("small", Self.small), ("usual", ProcessLabView.usualSize(scale: 1)), ("wide", NSSize(width: 1_600, height: 800))] {
                let s = try await stage(size), page = try XCTUnwrap(s.window.contentView)
                s.window.appearance = NSApp?.appearance
                await s.rig.open()
                await s.rig.search(3)
                await serve(s)
                for count in [1, 3, 8] {
                    while s.session.tabs.count < count { s.model.pressNewTab() }
                    if count == 3 {
                        // The second ended unseen, the first searches.
                        s.session.show(tab: s.session.tabs[1])
                        s.session.send(.value("5"))
                        s.session.send(.search)
                        await s.rig.answer(.success(.started))
                        s.session.show(tab: s.session.tabs[2])
                        await s.rig.say(.done(found: 1_234, set: 2))
                        s.session.show(tab: s.session.tabs[0])
                        await serve(s)
                        s.session.send(.next)
                        await s.rig.answer(.success(.started))
                        s.session.show(tab: s.session.tabs[2])
                    }
                    if count == 8 {
                        s.session.rename(s.session.tabs[4], to: "Gold in the second level of the game")
                        s.model.beginNaming(s.session.tabs[5])
                    }
                    await draw(s)
                    for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                    // One pixel for each point, as on the Macs of CI.
                    let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width), pixelsHigh: Int(page.bounds.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    picture.size = page.bounds.size
                    page.cacheDisplay(in: page.bounds, to: picture)
                    try take("\(name)-\(count)-\(isDark ? "dark" : "light").png", try XCTUnwrap(picture.representation(using: .png, properties: [:])))
                }
                s.lab.close()
            }
        }
    }
}
