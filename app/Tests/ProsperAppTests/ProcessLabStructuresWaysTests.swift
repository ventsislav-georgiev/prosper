import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3472: the search along pointers in the window of structures, over a made-up tool.
@MainActor
final class ProcessLabStructuresWaysTests: XCTestCase {
    private typealias Rig = LabStructuresRig
    private static let four = (0..<4).map { Rig.first + 0x100_0000 + UInt64($0) * 0x1000 }, far: UInt64 = 0x100000

    /// Two groups of two: the team lies behind the pointer at 18.
    private func rig(groups: [Int] = [0, 0, 1, 1]) async throws -> Rig {
        let rig = Rig()
        for (at, address) in Self.four.enumerated() {
            rig.put([UInt8](repeating: 0, count: 256), at: address)
            rig.put([UInt8](repeating: 0, count: 256), at: address + Self.far)
            rig.put(Int32(100), at: address + 8)
            rig.put(address + Self.far, at: address + 0x18)
            rig.put(Int32(at < 2 ? 3 : 4), at: address + Self.far + 0x40)
        }
        try await rig.start([StructureField(offset: 8, name: "health", type: .value(.int32))], Self.four, groups: groups)
        return rig
    }
    private func searched() async throws -> Rig {
        let rig = try await rig()
        rig.model.findWays(.usual)
        await rig.feedWays()
        return rig
    }

    func testTheButtonSaysWhatIsMissing() async throws {
        let rig = Rig()
        XCTAssertEqual(rig.model.whyNoWays, "Open a program first")
        rig.put([UInt8](repeating: 0, count: 256), at: Rig.first)
        try await rig.start([StructureField(offset: 0, type: .value(.int32))], [Rig.first])
        XCTAssertEqual(rig.model.whyNoWays, "Add a second address first")
        rig.model.add([Rig.first + 8])
        await rig.feed()
        XCTAssertEqual(rig.model.whyNoWays, "Put the addresses into two groups first: Addresses, then Group")
        XCTAssertTrue(rig.model.findWays(.usual) == nil)
        let two = try await self.rig()
        XCTAssertTrue(two.model.whyNoWays == nil)
        two.model.findWays(.usual)
        XCTAssertEqual(two.model.whyNoWays, "It is looking already")
        XCTAssertTrue(two.model.findWays(.usual) == nil)
        two.model.endWays()
        await two.feed()
    }

    func testTheLineTakesBytesAndSteps() async throws {
        let rig = try await rig()
        rig.model.ask(.ways)
        XCTAssertEqual([rig.model.form?.text, rig.model.form?.offset], ["256", "2"])
        for (text, steps, fault) in [("8", "2", "Type 16 to 4,096 bytes, without a sign between the digits."), ("9999999999999999999999", "2", "Type 16 to 4,096 bytes, without a sign between the digits."), ("64", "5", "Type 1 to 4 pointers in a row.")] {
            rig.model.form?.text = text
            rig.model.form?.offset = steps
            rig.model.enterForm()
            XCTAssertEqual(rig.model.form?.fault, fault)
            XCTAssertFalse(rig.model.isFindingWays)
        }
        rig.model.form?.text = "64"
        rig.model.form?.offset = "1"
        rig.model.enterForm()
        XCTAssertTrue(rig.model.form == nil && rig.model.isFindingWays)
        await rig.feedWays()
        XCTAssertEqual(rig.model.foundWays?.found.count, 0, "64 bytes do not reach it")
        rig.model.ask(.ways)
        XCTAssertEqual([rig.model.form?.text, rig.model.form?.offset], ["64", "1"])
    }

    func testAFoundWayIsShownInTheStructureAndKept() async throws {
        let rig = try await searched(), model = rig.model
        let found = try XCTUnwrap(model.foundWays?.found), way = try XCTUnwrap(found.first)
        XCTAssertEqual(found.map { StructureWords.path($0.path) }, ["+18 → +40"])
        XCTAssertEqual(model.wayTexts(way), ["3", "4"])
        XCTAssertEqual(model.spokenWay(way), "+18 → +40; \(StructureWords.type(.value(.int32), locale: Locale(identifier: "en_US"))); Group 1: 3; Group 2: 4")
        var revealed: [Int] = []
        model.onReveal = { revealed.append($0) }
        model.showWay(0)
        await rig.feed()
        XCTAssertEqual(model.fieldRows, 3)
        XCTAssertEqual(revealed, [2])
        XCTAssertEqual(model.row(1)?.isOpen, true)
        XCTAssertEqual(try rig.cell(2, 0).text, "3")
        XCTAssertEqual(try rig.cell(2, 3), .init(text: "4", mark: .between, hint: StructureCompareWords.answer(.groupsDiffer)))
        XCTAssertEqual(rig.names.first, "health", "the fields of the person stay")

        model.showWay(0)
        XCTAssertEqual(model.fieldRows, 3, "nothing is added twice")
        XCTAssertEqual(revealed, [2, 2])
        XCTAssertEqual(model.undoTitle, "Show Way")
        model.undo()
        XCTAssertEqual(model.fieldRows, 1, "one step of the undo")
        XCTAssertEqual(model.redoTitle, "Show Way")
        model.redo()
        XCTAssertTrue(model.foundWays != nil, "the list stays")

        model.keepWay(0)
        XCTAssertEqual(rig.kept.map(\.name), Array(repeating: "+18 → +40", count: 4))
        XCTAssertEqual(rig.kept.map(\.data?.place), Self.four.map { .address($0 + 0x18) })
        XCTAssertEqual(rig.kept.map(\.data?.path), Array(repeating: KeptPath([PlaceDistance(0x40)]), count: 4))
        XCTAssertEqual(rig.kept.map(\.data?.kind), Array(repeating: .number(.int32), count: 4))
        XCTAssertEqual(model.note, "Kept 4.")
        model.keep = { _ in false }
        model.keepWay(0)
        XCTAssertEqual(model.note, "The kept list did not take them.")
        model.showWay(7)
        model.keepWay(-1)
        XCTAssertEqual(model.chosenWay, 0)
    }

    /// The row is there only after the next reading of all rows.
    func testAWayIsShownWhileOnlyDifferencesAre() async throws {
        let rig = try await searched()
        rig.model.switchDifferences()
        await rig.feed()
        var revealed: [StructureType?] = []
        rig.model.onReveal = { [weak model = rig.model] in revealed.append(model?.row($0)?.field.type) }
        rig.model.showWay(0)
        XCTAssertEqual(revealed, [])
        await rig.feed()
        XCTAssertEqual(revealed, [.value(.int32)])
        XCTAssertEqual(rig.model.fieldRows, 2, "the pointer and the value")
    }

    func testCancelLeavesNothingAndALateAnswerCountsForNothing() async throws {
        let rig = try await rig()
        rig.model.findWays(.usual)
        await rig.lab.settle()
        rig.model.endWays()
        await rig.feedWays()
        XCTAssertTrue(rig.model.foundWays == nil && !rig.model.isFindingWays)
        rig.model.findWays(.usual)
        await rig.feedWays()
        XCTAssertEqual(rig.model.foundWays?.found.count, 1, "a second search is on its own")
        rig.model.endWays()
        XCTAssertTrue(rig.model.foundWays == nil)
    }

    func testNothingIsReadWhileCoveredAndItGoesOnAfterwards() async throws {
        let rig = try await rig()
        rig.model.isVisible = false
        await rig.feed()
        rig.forgetQuestions()
        rig.model.findWays(.usual)
        while rig.model.waysWork.waiting == nil, rig.lab.tool.open.isEmpty { await Task.yield() }
        await rig.feed()
        XCTAssertEqual(rig.questions.count, 0)
        XCTAssertTrue(rig.model.isFindingWays)
        rig.model.isVisible = true
        await rig.feedWays()
        XCTAssertEqual(rig.model.foundWays?.found.count, 1)
        // Cancelled while it waits: nobody is left waiting.
        rig.model.isVisible = false
        rig.model.endWays()
        let task = rig.model.findWays(.usual)
        while rig.model.waysWork.waiting == nil, rig.lab.tool.open.isEmpty { await Task.yield() }
        rig.model.endWays()
        await rig.feed()
        await task?.value
        XCTAssertTrue(rig.model.waysWork.waiting == nil && rig.model.foundWays == nil)
    }

    func testAProgramThatGoesEndsTheSearchAndSaysSo() async throws {
        let ended = try await rig(), task = ended.model.findWays(.usual)
        await ended.lab.settle()
        await ended.lab.say(.over(MemoryOver(.ended, "gone")))
        await ended.feed()
        await task?.value
        XCTAssertEqual(ended.model.note, "The program ended, so the search ended too.")
        XCTAssertFalse(ended.model.isFindingWays)
        XCTAssertEqual(ended.model.whyNoWays, "Open a program first")

        let closed = try await rig()
        closed.model.findWays(.usual)
        await closed.lab.settle()
        closed.lab.session.close()
        await closed.lab.settle()
        XCTAssertEqual(closed.model.note, "The program was closed, so the search ended.")
        XCTAssertTrue(closed.model.foundWays == nil && !closed.model.isFindingWays)

        let done = try await searched()
        await done.lab.say(.over(MemoryOver(.ended, "gone")))
        XCTAssertEqual(done.model.foundWays?.found.count, 1, "stays to look at, as the values do")
        XCTAssertTrue(done.model.note == nil)
    }

    func testOtherAddressesOrGroupsEndWhatWasFound() async throws {
        let rig = try await searched(), first = try XCTUnwrap(rig.model.objects.first)
        rig.model.objects[0].name = "Otter"
        rig.model.changed()
        XCTAssertTrue(rig.model.foundWays != nil, "a name changes nothing")
        rig.model.move(first.id, to: 1)
        XCTAssertTrue(rig.model.foundWays == nil)
        XCTAssertEqual(rig.model.note, "The addresses changed: search again for what differs along the pointers.")
        rig.model.move(first.id, to: 0)
        rig.model.findWays(.usual)
        rig.model.remove(first.id)
        XCTAssertFalse(rig.model.isFindingWays)
        XCTAssertEqual(rig.model.note, "The addresses changed, so the search ended.")
        await rig.feed()
    }

    // MARK: the window, never on screen

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func draw(_ window: NSWindow, _ rig: Rig) async {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            await rig.feed()
        }
    }
    private func window(_ rig: Rig) async throws -> (held: ProcessLabStructuresWindow, window: NSWindow) {
        _ = ThemeStore.shared
        let held = ProcessLabStructuresWindow(rig.model)
        (held.present, held.rememberFrame, held.isCovered, held.isKey) = ({ _ in }, { _ in }, { _ in false }, { _ in true })
        held.show()
        addTeardownBlock { @MainActor in held.end() }
        let window = try XCTUnwrap(held.window)
        window.setContentSize(ProcessLabStructuresView.usualSize(scale: ThemeRuntime.scale))
        await draw(window, rig)
        return (held, window)
    }

    func testTheListOpensAWayAndGoesWithClose() async throws {
        let rig = try await searched(), window = try await window(rig).window
        let list = try XCTUnwrap(Self.views(ProcessLabWaysPane.self, in: window.contentView).first), tree = try XCTUnwrap(Self.views(ProcessLabStructuresPane.self, in: window.contentView).first)
        XCTAssertEqual(list.table.tableColumns.map(\.headerCell.stringValue), ["Way", "Type", "Group 1", "Group 2"])
        XCTAssertEqual(list.table.numberOfRows, 1)
        XCTAssertEqual((0..<4).map { list.content(0, $0).text }, ["+18 → +40", StructureWords.type(.value(.int32), locale: rig.model.locale), "3", "4"])
        XCTAssertEqual(list.content(0, 1).hint, "Small")
        XCTAssertGreaterThan(tree.bounds.height, 200)
        list.table.selectRowIndexes([0], byExtendingSelection: false)
        await draw(window, rig)
        XCTAssertEqual(rig.model.chosenWay, 0)
        XCTAssertEqual(rig.model.fieldRows, 1, "an arrow key alone opens nothing")
        XCTAssertTrue(list.table.onOpen?(nil) == true)
        await draw(window, rig)
        XCTAssertEqual(tree.table.selectedRowIndexes, [2])
        XCTAssertEqual(list.menu(0)?.items.map(\.title), ["Show in Structure", "Keep", "Copy"])
        XCTAssertTrue(list.menu(5) == nil)
        rig.model.endWays()
        await draw(window, rig)
        XCTAssertEqual(Self.views(ProcessLabWaysPane.self, in: window.contentView).count, 0)
    }

    /// While it runs, and with a list, in the smallest window and each text size.
    func testItFitsIntoTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale, rig = try await rig()
        defer { ThemeRuntime.scale = scale }
        func check(_ what: String) {
            for size in [0.85, 1, 1.15] {
                ThemeRuntime.scale = size
                let host = NSHostingView(rootView: Themed(keepsViews: true) { ProcessLabStructuresView(model: rig.model) })
                host.frame.size = ProcessLabStructuresView.smallestSize(scale: size)
                host.layoutSubtreeIfNeeded()
                let tree = Self.views(ProcessLabStructuresPane.self, in: host).first
                XCTAssertGreaterThan(tree?.bounds.height ?? 0, 40 * size, "\(what), \(size)")
                XCTAssertLessThanOrEqual(tree?.bounds.width ?? .infinity, 720 * size + 1, "\(what), \(size)")
            }
        }
        rig.model.ways = .running("Looked at 200,000 ways\u{2026}")
        check("running")
        rig.model.ways = .none
        rig.model.findWays(.usual)
        await rig.feedWays()
        check("a list")
    }

    func testPictures() async throws {
        _ = ThemeStore.shared
        let folder = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"], before = (ThemeRuntime.palette, NSApplication.shared.appearance)
        defer { (ThemeRuntime.palette, NSApplication.shared.appearance) = before }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? before.0 : ProcessThreadsPageTests.theme("daylight")
            let rig = try await searched(), (held, window) = try await window(rig)
            window.appearance = NSApplication.shared.appearance
            rig.model.showWay(0)
            for pane in Self.views(ProcessLabStructuresPane.self, in: window.contentView) { pane.look(at: isDark ? 900 : 901) }
            if let list = Self.views(ProcessLabWaysPane.self, in: window.contentView).first, let found = ProcessLabWaysFound(rig.model) {
                list.show(found, isDark ? 900 : 901)
                list.table.selectRowIndexes([0], byExtendingSelection: false)
            }
            await draw(window, rig)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5_000)
            if let folder { try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("structures-ways-\(isDark ? "dark" : "light").png")) }
            held.end()
        }
    }
}
