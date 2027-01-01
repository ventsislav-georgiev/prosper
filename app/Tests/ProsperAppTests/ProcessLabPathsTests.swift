import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3497: the window of the ways to an address over a made-up tool, in a window that is never on screen.
@MainActor
final class ProcessLabPathsTests: XCTestCase {
    private final class Hands {
        var isCovered = false, presented = 0, beats: [() -> LabSessionRig.Beat?] = [], stored: [Data] = [], names: NamesRig?
        /// What the tool has: so many ways, and how each looks. Each page that was asked for, and with how many bytes.
        var total = 3, way: (Int) -> MemoryPath = { ProcessLabPathsTests.way($0) }, libraries = ProcessLabPathsTests.libraries
        var pages: [Range<Int>] = [], sizes: [Int] = []
        var ticks: [LabSessionRig.Beat] { beats.compactMap { $0() } }
    }
    private struct Stage {
        let rig: LabSessionRig, held: ProcessLabPathsWindow, kept: KeptTableRig, own: ProcessLabOwnNames, hands: Hands
        @MainActor var model: ProcessLabPaths { held.model }
        @MainActor var tool: LabMadeUpTool { rig.tool }
    }

    private nonisolated static let target: UInt64 = 0x77AB0, start: UInt64 = 0x6000_0000_1000
    private nonisolated static let libraries = [MemoryPathsLibrary(name: "/Applications/Shop.app/Contents/MacOS/Shop", isProgram: true), MemoryPathsLibrary(name: "libone.dylib", isProgram: false)]
    private nonisolated static func way(_ number: Int, library: Int = 0, offsets: [Int64] = [0x10, -8], value: Int32? = nil) -> MemoryPath {
        MemoryPath(library: library, distance: 0x4000 + UInt64(number) * 8, offsets: offsets, now: .at(start + UInt64(number) * 16, bytes(value ?? Int32(number))))
    }
    private nonisolated static func bytes(_ number: Int32) -> [UInt8] { withUnsafeBytes(of: number.littleEndian) { Array($0) } }
    private static let made = MemoryMapMade(pointers: 1200, size: 1 << 20, hasGaps: false, hasLoaded: false)
    private static let question = MemoryPathsAsk(number: 4, why: .paths, limit: 2000, paths: 2000)

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func make(_ rig: LabSessionRig, _ own: ProcessLabOwnNames, _ hands: Hands) -> ProcessLabPathsWindow {
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let held = ProcessLabPathsWindow(ProcessLabPaths(session: rig.session, own: own, clock: clock, memory: ProcessLabPathsMemory(load: { hands.stored }, save: { hands.stored = $0 })))
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        return held
    }
    private func stage(size: NSSize? = nil, _ hands: Hands = Hands(), kept list: KeptList = KeptList(), opens choice: ProcessLabChoice? = LabSessionRig.program(7)) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), own = ProcessLabOwnNames(session: rig.session, now: { 100 }, run: { $0() }, names: { _ in hands.names?.names() })
        let kept = KeptTableRig(list), held = make(rig, own, hands)
        ProcessLabPathsWindow.connect(held.model, kept.model)
        held.show()
        try XCTUnwrap(held.window).setContentSize(size ?? ProcessLabPathsView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in held.end() }
        let s = Stage(rig: rig, held: held, kept: kept, own: own, hands: hands)
        if let choice { await rig.open(choice) }
        await draw(s)
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<3 {
            s.held.window?.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    /// What the tool says to the page that was asked for.
    private func page(_ s: Stage, from: Int, _ count: Int) -> LabMadeUpTool.Answer {
        let end = min(s.hands.total, from + count)
        return .success(.paths(MemoryPathsPage(count: s.hands.total, libraries: s.hands.libraries, rows: from < end ? (from..<end).map(s.hands.way) : [])))
    }
    /// Answers for pages until nobody asks any more.
    private func serve(_ s: Stage) async {
        var quiet = 0, left = 200
        while quiet < 2, left > 0 {
            left -= 1
            await draw(s)
            guard case .paths(let from, let count, let bytes)? = s.tool.open.first?.ask else { quiet += 1; continue }
            quiet = 0
            s.hands.pages.append(from..<from + count)
            s.hands.sizes.append(bytes)
            await s.rig.answer(page(s, from: from, count))
        }
        XCTAssertGreaterThan(left, 0, "the pages never end")
    }
    private func isMap(_ ask: MemoryAsk?) -> Bool { if case .makeMap? = ask { true } else { false } }
    private func isSearch(_ ask: MemoryAsk?) -> Bool { if case .findPaths? = ask { true } else { false } }

    /// Types the address, presses, and waits for the question to the tool.
    private func press(_ s: Stage, _ address: UInt64 = target, asksTool: Bool = true) async {
        s.model.goTo.type("0x" + PlaceText.hex(address))
        XCTAssertTrue(s.model.whyNotSearch == nil, s.model.whyNotSearch ?? "")
        let before = s.tool.asked.count
        s.model.search()
        if asksTool { await eventually("the tool is asked") { s.tool.asked.count > before } } else { await draw(s) }
    }
    private func map(_ s: Stage) async {
        await press(s)
        XCTAssertTrue(isMap(s.tool.asked.last))
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapMade(Self.made))
    }
    private func find(_ s: Stage, _ count: Int? = nil, end: MemoryPathsFound.End = .done) async {
        if let count { s.hands.total = count }
        XCTAssertTrue(isSearch(s.tool.asked.last))
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsFound(MemoryPathsFound(count: UInt64(s.hands.total), end: end)))
        await serve(s)
    }
    /// From nothing to a list.
    private func list(_ s: Stage, _ count: Int = 3) async {
        await map(s)
        await find(s, count)
    }
    private func beat(_ s: Stage) async {
        s.hands.ticks.forEach { $0.body() }
        await serve(s)
    }
    private func cover(_ s: Stage, _ isCovered: Bool) async {
        s.hands.isCovered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.held.window)
        await draw(s)
    }
    private func pane(_ s: Stage) throws -> ProcessLabPathsPane { try XCTUnwrap(Self.views(ProcessLabPathsPane.self, in: s.held.window?.contentView).first) }
    private func label(_ s: Stage, _ row: Int, _ column: ProcessLabPaths.Column) throws -> NSTextField {
        let pane = try pane(s), at = try XCTUnwrap(s.model.columns.firstIndex(of: column))
        guard row < pane.table.numberOfRows, at < pane.table.numberOfColumns else {
            XCTFail("no row \(row) of \(pane.table.numberOfRows)")
            throw CancellationError()
        }
        return try XCTUnwrap(pane.table.view(atColumn: at, row: row, makeIfNecessary: true) as? ProcessLabHitCell).label
    }
    private func text(_ s: Stage, _ row: Int, _ column: ProcessLabPaths.Column) throws -> String {
        let pane = try pane(s)
        guard row < pane.table.numberOfRows else {
            XCTFail("no row \(row) of \(pane.table.numberOfRows)")
            return ""
        }
        return try label(s, row, column).stringValue
    }
    private func decoded(_ s: Stage) -> String { s.hands.stored.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") }

    // MARK: one press

    func testOnePressMakesTheMapAndThenTheList() async throws {
        let s = try await stage(), model = s.model
        XCTAssertEqual(model.instead?.contains("Type an address"), true)
        XCTAssertEqual(model.mapWords, "There is no map of pointers yet. Search makes one first.")
        await press(s)
        XCTAssertEqual(s.tool.asked, [.makeMap(MemoryMapWish())])
        XCTAssertEqual(model.progress, "Making the map of pointers\u{2026}")
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapProgress(MemoryMapProgress(done: 1, all: 4, pointers: 1200)))
        XCTAssertEqual(model.progress, "Making the map of pointers: 25%, 1,200 pointers")
        XCTAssertEqual(model.share, 0.25)
        await s.rig.say(.mapMade(Self.made))
        XCTAssertEqual(s.tool.asked.dropFirst(), [.findPaths(MemoryPathsWish(target: Self.target))], "by itself, with the usual options")
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsProgress(MemoryPathsProgress(addresses: 5, paths: 1200, share: 500)))
        XCTAssertEqual(model.progress, "Searching for ways: about 50%, 1,200 found")
        s.hands.way = { number in
            switch number {
            case 0: Self.way(0, value: -7)
            case 1: MemoryPath(library: 1, distance: 0x20, offsets: [0x1F], now: .at(Self.start, nil))
            default: MemoryPath(library: 0, distance: 0x30, offsets: [1, 2, 3], now: .broken(step: 2))
            }
        }
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 3, end: .done)))
        await serve(s)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.countWords, "3 ways")
        XCTAssertEqual(model.columns, [.start, .step(1), .step(2), .step(3), .step(4), .step(5), .leads, .value], "as many steps as were searched for")
        XCTAssertEqual(try pane(s).table.tableColumns.map(\.title), ["Start", "Step 1", "Step 2", "Step 3", "Step 4", "Step 5", "Leads To", "Value"])
        XCTAssertEqual(try [.start, .step(1), .step(2), .step(3), .leads, .value].map { try text(s, 0, $0) }, ["program+4000", "+10", "-8", "", "0x600000001000", "-7"])
        XCTAssertEqual(try [.start, .step(1), .leads, .value].map { try text(s, 1, $0) }, ["libone.dylib+20", "+1F", "0x600000001000", ProcessLabPaths.unreadable])
        XCTAssertEqual(try [.leads, .value].map { try text(s, 2, $0) }, [ProcessLabPaths.nowhere, ""])
        XCTAssertEqual(try label(s, 2, .leads).toolTip, "The pointer of step 2 cannot be read, or it leads past the last address")
        XCTAssertEqual(ProcessLabPaths.foot, "Libraries are taken as they lay when the search ended.")
        // The map is there: the next press only searches.
        let asked = s.tool.asked.count
        await press(s, 0x88000)
        XCTAssertEqual(s.tool.asked.dropFirst(asked), [.findPaths(MemoryPathsWish(target: 0x88000))])
    }

    func testAMapIsMadeAnewOnlyWhenAskedOrForTheLibrariesOfMacOS() async throws {
        let s = try await stage(), model = s.model
        await list(s)
        XCTAssertTrue(model.mapWords.hasPrefix("Map made at ") && model.mapWords.hasSuffix(", 1,200 pointers."), model.mapWords)
        let asked = s.tool.asked.count
        model.newMap()
        XCTAssertEqual(s.tool.asked.dropFirst(asked), [.makeMap(MemoryMapWish())])
        XCTAssertEqual(model.found?.count, 3, "the list stays until the next search")
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapMade(Self.made))
        XCTAssertFalse(s.tool.asked.dropFirst(asked).contains { isSearch($0) }, "no search was wanted")
        await serve(s)
        model.form.inApple = true
        await press(s)
        XCTAssertEqual(s.tool.asked.last, .makeMap(MemoryMapWish(systemLibraries: true)), "the map has no data of macOS' libraries")
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapMade(Self.made))
        await find(s)
        await press(s)
        XCTAssertTrue(isSearch(s.tool.asked.last), "now it has")
    }

    // MARK: refusals

    func testEachRefusalIsShownAsItIs() async throws {
        let s = try await stage(), model = s.model, session = s.rig.session
        session.send(.value("5"))
        session.send(.search)
        let asked = s.tool.asked.count
        await press(s, asksTool: false)
        await eventually("the refusal") { model.trouble != nil }
        XCTAssertEqual(model.instead, ProcessLabSession.searchRuns)
        XCTAssertEqual(s.tool.asked.count, asked)
        XCTAssertFalse(model.isBusy)
        await s.rig.answer(.success(.started))
        await s.rig.say(.done(found: 0))

        let busy = try XCTUnwrap(MemoryNo.busy.words)
        await press(s)
        await s.rig.answer(.failure(.busy))
        XCTAssertEqual(model.instead, busy, "no map")
        await press(s)
        await s.rig.answer(.success(.started))
        await s.rig.say(.mapStopped(words: "The disk is full."))
        XCTAssertEqual(model.instead, "The disk is full.")
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(s.tool.asked.contains { isSearch($0) }, "without a map there is no search")

        await map(s)
        XCTAssertTrue(isSearch(s.tool.asked.last))
        await s.rig.answer(.failure(.busy))
        XCTAssertEqual(model.instead, busy, "no search")
        await press(s)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsStopped(words: "It could not be written."))
        XCTAssertEqual(model.instead, "It could not be written.")
        await press(s)
        await find(s)

        // With a list there: it stays, and so does what is chosen in it.
        try pane(s).table.selectRowIndexes([1], byExtendingSelection: false)
        await draw(s)
        XCTAssertEqual(model.chosen, [1])
        await press(s)
        await s.rig.answer(.failure(.busy))
        await serve(s)
        XCTAssertEqual(model.found?.count, 3)
        XCTAssertEqual(model.status, busy)
        XCTAssertEqual(try text(s, 2, .start), "program+4010")
        XCTAssertEqual(model.chosen, try pane(s).table.selectedRowIndexes)
        model.newMap()
        await s.rig.answer(.failure(.busy))
        XCTAssertEqual(model.status, busy)
        XCTAssertEqual(model.made?.map, Self.made, "the map before is still there")
    }

    // MARK: Cancel

    func testCancelInTheMapInTheSearchAndAtTheQuestion() async throws {
        let s = try await stage(), model = s.model
        await press(s)
        await s.rig.answer(.success(.started))
        model.cancel()
        XCTAssertEqual(s.tool.said.last, "cancel")
        await s.rig.say(.mapStopped(words: nil))
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.instead?.contains("Type an address"), true, "no mistake")
        // The map was done before the tool heard of it.
        await press(s)
        await s.rig.answer(.success(.started))
        model.cancel()
        await s.rig.say(.mapMade(Self.made))
        XCTAssertFalse(s.tool.asked.contains { isSearch($0) }, "cancelled is the search too")
        XCTAssertFalse(model.isBusy)

        await press(s)
        await s.rig.answer(.success(.started))
        let said = s.tool.said.count
        model.cancel()
        XCTAssertEqual(s.tool.said.dropFirst(said), ["cancel"])
        s.hands.total = 2
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 2, end: .cancelled)))
        await serve(s)
        XCTAssertEqual(model.countWords, "2 ways, cancelled: there may be more")
        XCTAssertEqual(try text(s, 1, .start), "program+4008")

        await press(s)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsAsk(Self.question))
        XCTAssertEqual(model.work, .asks(Self.question))
        s.held.window.map { ($0 as? ProcessLabNSWindow)?.onEscape?() }
        XCTAssertEqual(s.tool.said.dropFirst(said), ["cancel", "cancel"], "Escape")
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 0, end: .cancelled)))
        XCTAssertEqual(model.instead, "The search ended before it found a way.")
        model.cancel()
        XCTAssertEqual(s.tool.said.dropFirst(said).count, 2, "nothing runs")
    }

    // MARK: the question

    func testTheQuestionSurvivesClosingAndOpening() async throws {
        let s = try await stage(), model = s.model
        await map(s)
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsAsk(Self.question))
        XCTAssertEqual(model.progress, "The search has reached its limit. 2,000 paths found so far.")
        s.held.window?.close()
        XCTAssertTrue(s.held.window == nil)
        await draw(s)
        XCTAssertFalse(s.tool.said.contains("cancel"), "closing ends no search")
        s.held.show()
        await draw(s)
        XCTAssertEqual(model.work, .asks(Self.question))
        XCTAssertEqual(model.goTo.text, "0x77AB0")
        let asked = s.tool.asked.count
        model.answer(goOn: true)
        model.answer(goOn: true)
        XCTAssertEqual(s.tool.asked.dropFirst(asked), [.answerPaths(number: 4, goOn: true)], "once")
        await s.rig.answer(.failure(.busy))
        XCTAssertEqual(model.work, .asks(Self.question), "the tool did not hear it")
        XCTAssertEqual(model.status, MemoryNo.busy.words)
        model.answer(goOn: true)
        await s.rig.answer(.success(.heard))
        XCTAssertEqual(model.work, .search(nil))
        let next = MemoryPathsAsk(number: 5, why: .paths, limit: 4000, paths: 4000)
        await s.rig.say(.pathsAsk(next))
        s.held.window?.close()
        s.held.show()
        await draw(s)
        model.answer(goOn: false)
        XCTAssertEqual(s.tool.asked.last, .answerPaths(number: 5, goOn: false))
        await s.rig.answer(.success(.heard))
        s.hands.total = 4000
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 4000, end: .paths)))
        await serve(s)
        XCTAssertEqual(model.countWords, "4,000 ways, stopped at a limit: there may be more")
        XCTAssertEqual(try text(s, 0, .start), "program+4000")
    }

    /// #3625: the window is made with the press, and hears of the program only after it.
    // MARK: #3628

    private static let part = MemoryPathsFound(count: 3, end: .cancelled, restAt: 400)
    /// A search that was cancelled at two fifths.
    private func part(_ s: Stage) async {
        await map(s)
        await s.rig.answer(.success(.started))
        s.model.cancel()
        XCTAssertEqual(s.tool.said.last, "cancel")
        s.hands.total = 3
        await s.rig.say(.pathsFound(Self.part))
        await serve(s)
    }

    func testAStoppedSearchGoesOnFromTheWindow() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let s = try await stage(size: ProcessLabPathsView.smallestSize(scale: ThemeRuntime.scale)), model = s.model, page = try XCTUnwrap(s.held.window?.contentView)
        func button(_ isThere: Bool) -> AXTreeNode? {
            func found(_ tree: [AXTreeNode]) -> AXTreeNode? { tree.first { !$0.ignored && $0.named("Go On") && $0.help == model.goOnHint } }
            return found(AXTreeSupport.poll(page) { (found($0) != nil) == isThere })
        }
        await part(s)
        XCTAssertTrue(model.canGoOn)
        let frame = try XCTUnwrap(button(true)).frame, window = try XCTUnwrap(page.window).convertToScreen(page.convert(page.bounds, to: nil))
        XCTAssertTrue(window.contains(frame) && frame.width > 20, "\(frame)")
        XCTAssertEqual(model.goOnHint, "Searches on from where it stopped, for the same address and with the same options. About 40% is done.")
        XCTAssertEqual(model.countWords, "3 ways, cancelled: there may be more")
        // Whatever stands in the field: it is the same search.
        model.goTo.type("nonsense")
        let asked = s.tool.asked.count
        model.goOn()
        model.goOn()
        XCTAssertEqual(s.tool.asked.dropFirst(asked), [.goOnPaths()], "once")
        XCTAssertFalse(model.canGoOn, "it runs")
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsProgress(MemoryPathsProgress(addresses: 5, paths: 4, share: 410)))
        XCTAssertEqual(model.progress, "Searching for ways: about 41%, 4 found")
        s.hands.total = 9
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 9, end: .paths, restAt: 700)))
        await serve(s)
        XCTAssertEqual(model.count, 9)
        XCTAssertTrue(model.canGoOn, "as often as one likes")
        XCTAssertEqual(try text(s, 0, .start), "program+4000", "its rows are read anew")
        model.goOn()
        await s.rig.answer(.success(.started))
        s.hands.total = 12
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 12, end: .done)))
        await serve(s)
        XCTAssertEqual(model.countWords, "12 ways")
        XCTAssertFalse(model.canGoOn)
        XCTAssertTrue(button(false) == nil)
    }

    /// Whatever keeps it from going on, the list stands there as before.
    func testAGoOnThatComesToNothingLeavesTheListAndItself() async throws {
        let s = try await stage(), model = s.model, depth = model.depth
        await part(s)
        model.goOn()
        await s.rig.answer(.failure(.busy))
        await serve(s)
        XCTAssertEqual(model.found, Self.part)
        XCTAssertEqual(model.status, MemoryNo.busy.words)
        XCTAssertTrue(model.canGoOn)
        model.goOn()
        await s.rig.answer(.success(.started))
        await s.rig.say(.pathsStopped(words: "No room."))
        await serve(s)
        XCTAssertEqual(model.found, Self.part)
        XCTAssertEqual(model.status, "No room.")
        XCTAssertEqual(model.depth, depth)
        XCTAssertEqual(try text(s, 0, .start), "program+4000")
        XCTAssertTrue(model.canGoOn)
        model.goOn()
        await s.rig.answer(.failure(.restGone))
        await serve(s)
        XCTAssertEqual(model.count, 3)
        XCTAssertEqual(model.status, "This search cannot go on: the map it was begun on is gone. Search again.")
        XCTAssertFalse(model.canGoOn)
    }

    func testTheRestGoesWithTheMapTheNextSearchAndTheProgram() async throws {
        for end in 0..<3 {
            let s = try await stage(), model = s.model
            await part(s)
            switch end {
            case 0:
                // Only once the tool has begun it: until then the old map is there.
                model.newMap()
                await s.rig.answer(.failure(.busy))
                XCTAssertTrue(model.canGoOn)
                model.newMap()
                await s.rig.answer(.success(.started))
                await s.rig.say(.mapMade(Self.made))
                XCTAssertEqual(model.count, 3, "the ways stay")
            case 1:
                await press(s)
                XCTAssertTrue(isSearch(s.tool.asked.last), "from the beginning")
                await s.rig.answer(.success(.started))
                await s.rig.say(.pathsFound(MemoryPathsFound(count: 3, end: .done)))
            default: await s.rig.open(LabSessionRig.program(8))
            }
            await serve(s)
            XCTAssertFalse(model.canGoOn, "\(end)")
            let asked = s.tool.asked.count
            model.goOn()
            XCTAssertEqual(s.tool.asked.count, asked)
        }
    }

    func testTheAddressOfTheFirstPressStays() async throws {
        let s = try await stage(), new = make(s.rig, s.own, s.hands), model = new.model
        addTeardownBlock { @MainActor in new.end() }
        new.show()
        XCTAssertNotEqual(model.stand, .open, "it has not heard of it yet")
        model.show(0x99000)
        XCTAssertEqual(model.goTo.text, "0x99000")
        // What was sent to the main queue before this has run then.
        for _ in 0..<3 { await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } } }
        await draw(s)
        XCTAssertEqual(model.stand, .open)
        XCTAssertEqual(model.goTo.text, "0x99000")
        XCTAssertFalse(model.program.isEmpty)
        model.show(0x98000)
        await draw(s)
        XCTAssertEqual(model.goTo.text, "0x98000")
    }

    func testAnotherAddressDoesNotReplaceASearchThatRuns() async throws {
        let s = try await stage(), model = s.model
        for stands in ["map", "search", "question"] {
            switch stands {
            case "map": await press(s); await s.rig.answer(.success(.started))
            case "search": await s.rig.say(.mapMade(Self.made)); await s.rig.answer(.success(.started))
            default: await s.rig.say(.pathsAsk(Self.question))
            }
            let asked = s.tool.asked.count
            model.show(0x99000)
            XCTAssertEqual(model.goTo.text, "0x77AB0", stands)
            XCTAssertEqual(model.status, ProcessLabPaths.stillRuns, stands)
            model.search()
            model.newMap()
            await draw(s)
            XCTAssertEqual(s.tool.asked.count, asked, stands)
            XCTAssertTrue(model.isBusy, stands)
        }
        await s.rig.say(.pathsFound(MemoryPathsFound(count: 3, end: .done)))
        await serve(s)
        model.show(0x99000)
        XCTAssertEqual(model.goTo.text, "0x99000")
        XCTAssertEqual(model.status, "")
        XCTAssertEqual(model.found?.count, 3, "until the next search")
    }

    // MARK: pages

    func testOnlyTheRowsInSightAreRead() async throws {
        let s = try await stage(), table = try pane(s).table
        await list(s, 100_000)
        let high = table.visibleRect.height / table.rowHeight
        XCTAssertEqual(table.numberOfRows, 100_000)
        XCTAssertFalse(s.hands.pages.isEmpty)
        for page in s.hands.pages { XCTAssertLessThan(Double(page.upperBound), high + 4, "\(page)") }
        s.hands.pages = []
        table.scrollRowToVisible(50_000)
        await serve(s)
        let seen = table.rows(in: table.visibleRect)
        XCTAssertFalse(s.hands.pages.isEmpty)
        for page in s.hands.pages { XCTAssertTrue(page.lowerBound >= seen.location - 2 && page.upperBound <= seen.location + seen.length + 2, "\(page) of \(seen)") }
        XCTAssertEqual(try text(s, 50_000, .start), "program+" + PlaceText.hex(0x4000 + 50_000 * 8))
        XCTAssertLessThan(try pane(s).made, 400, "rows that were made")
    }

    func testALatePageOfAnotherListIsThrownAway() async throws {
        let s = try await stage(), model = s.model
        await list(s)
        // Another type while a page is under way.
        s.hands.ticks.forEach { $0.body() }
        await eventually("a page is asked for") { s.tool.open.count == 1 }
        model.form.type = ValueType.int64.rawValue
        XCTAssertTrue(model.row(0) == nil)
        s.hands.way = { Self.way($0, value: 99) }
        await s.rig.answer(page(s, from: 0, 3))
        XCTAssertTrue(model.row(0) == nil, "of four bytes")
        s.hands.way = { MemoryPath(library: 0, distance: 0x4000, offsets: [1], now: .at(Self.start, [UInt8](repeating: 0, count: 7) + [UInt8($0)])) }
        s.hands.sizes = []
        await serve(s)
        XCTAssertEqual(Set(s.hands.sizes), [8])
        XCTAssertEqual(try text(s, 1, .value), (Int64(1) << 56).formatted(.number.grouping(.never).locale(Locale(identifier: "en_US"))))

        // Another search.
        s.hands.ticks.forEach { $0.body() }
        await eventually("a page is asked for") { s.tool.open.count == 1 }
        await press(s)
        XCTAssertTrue(model.found == nil)
        XCTAssertEqual(try pane(s).table.numberOfRows, 0)
        await s.rig.answer(page(s, from: 0, 3))
        XCTAssertTrue(model.row(0) == nil, "of the search before")
        s.hands.way = { MemoryPath(library: 1, distance: UInt64($0), offsets: [2], now: .broken(step: 0)) }
        await find(s)
        XCTAssertEqual(try text(s, 1, .start), "libone.dylib+1")
    }

    func testValuesComeAnewOnlyWhileTheWindowIsSeen() async throws {
        let s = try await stage(), model = s.model
        await list(s)
        XCTAssertEqual(try text(s, 1, .value), "1")
        s.hands.way = { Self.way($0, value: 500) }
        XCTAssertEqual(s.hands.ticks.map(\.seconds), [ProcessLabSession.beat])
        await beat(s)
        XCTAssertEqual(try text(s, 1, .value), "500")
        await cover(s, true)
        XCTAssertEqual(s.hands.ticks.count, 0, "no timer")
        let asked = s.tool.asked.count
        model.look(at: 0..<1)
        model.look(at: 0..<3)
        model.form.type = ValueType.float.rawValue
        await draw(s)
        XCTAssertEqual(s.tool.asked.count, asked, "nothing is read while it is hidden")
        model.form.type = ValueType.int32.rawValue
        s.hands.way = { Self.way($0, value: 600) }
        await cover(s, false)
        await serve(s)
        XCTAssertEqual(try text(s, 1, .value), "600")
        XCTAssertEqual(s.hands.ticks.count, 1)
        s.held.window?.close()
        await draw(s)
        XCTAssertEqual(s.hands.ticks.count, 0)
    }

    // MARK: Keep and Copy

    private func rows(_ s: Stage) -> [KeptData?] { s.kept.model.list.children(of: nil).map { s.kept.model.list[$0]?.data } }

    func testKeptRowsFollowTheWay() async throws {
        let s = try await stage(), model = s.model, pane = try pane(s)
        s.hands.way = { $0 == 2 ? MemoryPath(library: 1, distance: 0x20, offsets: [1], now: .broken(step: 1)) : Self.way($0) }
        await list(s)
        let asked = s.tool.asked.count
        pane.table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertEqual(pane.table.onOpen?(1), true, "Return")
        await serve(s)
        await eventually("one is kept") { s.kept.model.list.count == 1 }
        let way = try XCTUnwrap(KeptPath([PlaceDistance(0x10), PlaceDistance(-8)]))
        XCTAssertTrue(rows(s) == [KeptData(place: .library(.program, PlaceDistance(0x4008)), kind: .number(.int32), show: .usual, path: way)])
        XCTAssertEqual(model.status, "Kept 1.")
        model.form.type = ValueType.double.rawValue
        s.hands.way = { $0 == 2 ? MemoryPath(library: 1, distance: 0x20, offsets: [1], now: .broken(step: 1)) : MemoryPath(library: 0, distance: 0x4000, offsets: [0x10, -8], now: .at(Self.start, [UInt8](repeating: 0, count: 8))) }
        await serve(s)
        pane.table.selectRowIndexes([0, 2], byExtendingSelection: false)
        let item = try XCTUnwrap(pane.menu(row: 2).items.first as? ProcessMenuItem)
        XCTAssertEqual(item.title, "Keep")
        item.press()
        await serve(s)
        await eventually("all are kept") { s.kept.model.list.count == 3 }
        let last = try XCTUnwrap(KeptPath([PlaceDistance(1)]))
        XCTAssertTrue(rows(s).last == KeptData(place: .library(.named("libone.dylib"), PlaceDistance(0x20)), kind: .number(.double), show: .usual, path: last), "one that leads nowhere now too")
        XCTAssertEqual(model.status, "Kept 2.")
        XCTAssertFalse(s.tool.asked.dropFirst(asked).contains { if case .paths = $0 { false } else { true } }, "only read")
    }

    func testTheListTakesNoMoreThanItCanHold() async throws {
        var limits = KeptLimits()
        limits.rows = 3
        var full = KeptList(limits: limits)
        _ = try full.add([KeptTableRig.row("a", 0x1000)])
        let s = try await stage(kept: full), model = s.model
        await list(s, 5)
        let keep = model.keep(IndexSet(0..<5))
        await serve(s)
        await keep?.value
        XCTAssertEqual(s.kept.model.list.count, 3)
        XCTAssertEqual(model.status, "Kept 2 of 5. The kept list is full.")
        XCTAssertTrue(model.keep([0]) == nil)
        XCTAssertEqual(model.status, "The kept list is full: 3 rows is the most.")
        XCTAssertEqual(s.kept.model.list.count, 3)
    }

    func testCopyTakesTheChosenRowsAsText() async throws {
        let s = try await stage(), model = s.model
        await list(s, 5)
        defer { Pasteboard.general.clearContents() }
        let copy = model.copy([1, 3])
        await serve(s)
        await copy?.value
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "program+4008 \u{2192} +10 \u{2192} -8\t0x600000001010\t1\nprogram+4018 \u{2192} +10 \u{2192} -8\t0x600000001030\t3")
        XCTAssertEqual(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)), true, "nobody should keep it")
    }

    /// Neither ends the other. A program that goes ends all, and nothing is said of it at the next one.
    func testACopyAfterAKeepDoesNotEndIt() async throws {
        for goes in [false, true] {
            let s = try await stage(), model = s.model
            await list(s, 5)
            defer { Pasteboard.general.clearContents() }
            Pasteboard.general.clearContents()
            let acts = [try XCTUnwrap(model.keep([0, 2])), try XCTUnwrap(model.keep([4])), try XCTUnwrap(model.copy([1]))]
            if goes { await s.rig.open(LabSessionRig.program(8, "/Applications/Other.app/Contents/MacOS/Other", bundleID: "com.example.other", name: "Other")) }
            await serve(s)
            for act in acts { await act.value }
            XCTAssertEqual(s.kept.model.list.count, goes ? 0 : 3)
            XCTAssertEqual(Pasteboard.general.string(forType: .string) != nil, !goes)
            if goes { XCTAssertTrue(model.note == nil, model.note ?? "") } else { XCTAssertEqual(model.status, "Kept 1.") }
        }
    }

    func testTheLastOfTwoCopiesIsOnTheClipboard() async throws {
        let s = try await stage(), model = s.model
        await list(s, 5)
        defer { Pasteboard.general.clearContents() }
        let first = model.copy([1]), last = model.copy([3])
        await serve(s)
        await first?.value
        await last?.value
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "program+4018 \u{2192} +10 \u{2192} -8\t0x600000001030\t3")
    }

    /// A Keep that waits takes nothing from the list that came meanwhile.
    func testAKeepThatWaitsTakesNothingFromAnotherList() async throws {
        let s = try await stage(), model = s.model
        await list(s, 5)
        let acts = [try XCTUnwrap(model.keep([0])), try XCTUnwrap(model.keep([2]))]
        model.form.type = ValueType.double.rawValue
        await serve(s)
        for act in acts { await act.value }
        XCTAssertEqual(s.kept.model.list.count, 0)
        XCTAssertEqual(model.status, ProcessLabPaths.others)
    }

    /// An address that is worked out after another program was opened is not searched for there.
    func testAnAddressOfTheProgramBeforeIsNotSearchedFor() async throws {
        let s = try await stage(), model = s.model, first = s.tool
        func waits() -> Bool { if case .values? = first.open.first?.ask { true } else { false } }
        let pointer: LabMadeUpTool.Answer = .success(.values([withUnsafeBytes(of: UInt64(0x2000).littleEndian) { Array($0) }]))
        model.goTo.type("[0x1000]+8")
        await eventually("the pointer is read") { waits() }
        await s.rig.answer(pointer, first)
        await eventually("Search can be pressed") { model.whyNotSearch == nil }
        model.search()
        await eventually("it is read anew") { waits() }
        await s.rig.open(LabSessionRig.program(8, "/Applications/Other.app/Contents/MacOS/Other", bundleID: "com.example.other", name: "Other"))
        XCTAssertTrue(waits(), "the answer comes late")
        await s.rig.answer(pointer, first)
        await draw(s)
        XCTAssertEqual(model.program, "Other")
        XCTAssertTrue(model.work == .none)
        XCTAssertFalse(s.rig.tools.contains { $0.asked.contains { isMap($0) || isSearch($0) } })
    }

    // MARK: foreign text

    func testNamesOfTheProgramAreCleaned() async throws {
        let sign = "\u{202E}", marks = String(repeating: "\u{301}", count: 40), path = "/opt/\(sign)lib/lib\(sign)\u{7}\na\(marks)" + String(repeating: "long", count: 20) + "one.dylib"
        let s = try await stage(opens: LabSessionRig.program(7, name: "Sh\(sign)o\(marks)p")), model = s.model
        s.hands.libraries = [MemoryPathsLibrary(name: path, isProgram: false)]
        await list(s)
        let title = try label(s, 0, .start), whole = try XCTUnwrap(title.toolTip)
        XCTAssertTrue(title.stringValue.contains("\u{2026}") && title.stringValue.hasSuffix("+4000"), title.stringValue)
        XCTAssertLessThan(title.stringValue.count, 50)
        XCTAssertTrue(whole.contains("longlonglonglong") && whole.contains("one.dylib") && whole.contains("+4000"), "the whole name")
        XCTAssertEqual((title.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.lineBreakMode, .byTruncatingMiddle, "the distance stays in sight")
        defer { Pasteboard.general.clearContents() }
        let copy = model.copy([0])
        await serve(s)
        await copy?.value
        let copied = try XCTUnwrap(Pasteboard.general.string(forType: .string))
        XCTAssertTrue(copied.contains("one.dylib"))
        let texts = Self.views(NSTextField.self, in: s.held.window?.contentView).flatMap { [$0.stringValue, $0.toolTip ?? ""] } + [model.program, model.status, copied, model.row(0).map(model.spoken) ?? "", s.held.window?.title ?? ""]
        for text in texts {
            XCTAssertFalse(text.unicodeScalars.contains { $0.value == 0x202E || $0.value < 0x20 && $0 != "\t" }, String(text.prefix(40)))
            XCTAssertFalse(text.unicodeScalars.reduce(into: (run: 0, most: 0)) { $0.run = $1 == "\u{301}" ? $0.run + 1 : 0; $0.most = max($0.most, $0.run) }.most > 3, "a heap of marks")
        }
        XCTAssertEqual(s.held.window?.title, ProcessLabPathsWindow.title)
        XCTAssertEqual("\(try XCTUnwrap(model.row(0)))", "ProcessLabPath(2 steps)", "a log would get no more")
    }

    /// With the files of the program the segment is known.
    func testTheSegmentIsSaidOnceTheFilesAreKnown() async throws {
        let hands = Hands()
        hands.names = NamesRig([NamesRig.Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1)])
        hands.way = { _ in MemoryPath(library: 0, distance: 0x10, offsets: [1], now: .broken(step: 1)) }
        let s = try await stage(hands)
        await list(s, 1)
        await eventually("the files are read") { s.own.knownModules != nil }
        await beat(s)
        XCTAssertEqual(try text(s, 0, .start), "program+10 (__TEXT)")
        XCTAssertEqual(try label(s, 0, .start).toolTip, "program+10\nSegment __TEXT")
    }

    // MARK: the program

    func testTheProgramEndsInEachState() async throws {
        for state in ["nothing", "map", "search", "question", "list"] {
            let s = try await stage(), model = s.model
            switch state {
            case "nothing": model.goTo.type("0x1000")
            case "map": await press(s); await s.rig.answer(.success(.started))
            case "search": await map(s); await s.rig.answer(.success(.started))
            case "question": await map(s); await s.rig.answer(.success(.started)); await s.rig.say(.pathsAsk(Self.question))
            default: await list(s)
            }
            model.form.known = "+10"
            await s.rig.say(.over(MemoryOver(.ended, "Shop ended.")))
            await draw(s)
            XCTAssertEqual(model.stand, .over, state)
            XCTAssertEqual(model.work, .none, state)
            XCTAssertTrue(model.found == nil && model.made == nil && model.row(0) == nil, state)
            XCTAssertEqual(try pane(s).table.numberOfRows, 0, state)
            XCTAssertEqual(model.instead, s.rig.session.words ?? "The program has ended.", state)
            XCTAssertTrue(s.held.window != nil, "the window stays")
            XCTAssertEqual(s.hands.ticks.count, 0, state)
            XCTAssertEqual(model.goTo.text + model.form.known, "", "\(state): addresses of a program that is gone")
            XCTAssertTrue(model.whyNotSearch != nil, state)
            await s.rig.open(LabSessionRig.program(8, "/Applications/Other.app/Contents/MacOS/Other", bundleID: "com.example.other", name: "Other"))
            await draw(s)
            XCTAssertEqual(model.stand, .open, state)
            XCTAssertEqual(model.program, "Other", state)
            XCTAssertTrue(model.made == nil && !model.isBusy, state)
            s.held.end()
        }
    }

    // MARK: the options

    func testMistakesAreSaidAtTheirField() {
        typealias Form = ProcessLabPathsForm
        let locale = Locale(identifier: "en_US")
        func wrong(_ change: (inout Form) -> Void) -> [Form.Field: String] {
            var form = Form()
            change(&form)
            return form.read(locale).wrong
        }
        // #3625
        for (text, name, want) in [("1.000.000", "de_DE", 1_000_000), ("1.000", "de_DE", 1_000), ("1,000,000", "en_US", 1_000_000), ("1\u{A0}000", "bg_BG", 1_000),
                                   ("1.5", "de_DE", nil), ("1.000", "en_US", nil), (".000", "de_DE", nil)] as [(String, String, Int?)] {
            var form = Form()
            form.most = text
            let read = form.read(Locale(identifier: name))
            XCTAssertEqual(read.wrong[.most] == nil ? read.settings.mostPaths : nil, want.map { .init($0) }, "\(text) in \(name)")
        }
        for name in ["en_US", "de_DE", "de_CH", "fr_FR", "bg_BG", "es_ES", "en_IN"] {
            var form = Form()
            form.most = 1_234_567.formatted(.number.locale(Locale(identifier: name)))
            let read = form.read(Locale(identifier: name))
            XCTAssertEqual(read.settings.mostPaths, 1_234_567, "\(form.most) in \(name)")
            XCTAssertNil(read.wrong[.most], name)
        }
        XCTAssertEqual(Form().read(locale), Form.Read(settings: PointerSearchSettings(), wrong: [:]), "the usual options are those of the search")
        XCTAssertEqual(wrong { ($0.inProgram, $0.inOwn) = (false, false) }, [.starts: PointerSearchWords.fault(.noStart)])
        XCTAssertEqual(wrong { $0.depth = 11 }, [.depth: PointerSearchWords.fault(.depth)])
        XCTAssertEqual(wrong { $0.largest = "FFFFFFFFFF" }, [.largest: PointerSearchWords.fault(.largestOffset)])
        XCTAssertEqual(wrong { $0.each = "0" }, [.each: PointerSearchWords.fault(.offsetsPerStep)])
        XCTAssertEqual(wrong { $0.known = "+10 -3" }, [.known: PointerSearchWords.fault(.lastOffsetOffStep)])
        XCTAssertEqual(wrong { ($0.depth, $0.known) = (1, "8 8") }, [.known: PointerSearchWords.fault(.tooManyLastOffsets)])
        XCTAssertEqual(wrong { $0.known = "FFFFFFFFFFFFFFFF" }, [.known: PointerSearchWords.fault(.lastOffset)])
        XCTAssertEqual(wrong { ($0.lowest, $0.highest) = ("20", "10") }, [.lowest: PointerSearchWords.fault(.startRange)])
        XCTAssertEqual(wrong { $0.most = "0" }, [.most: PointerSearchWords.fault(.mostPaths)])
        XCTAssertEqual(wrong { $0.most = "999,999,999" }, [.most: "At most 67,108,864 ways can be found."])
        XCTAssertEqual(Set(wrong { ($0.largest, $0.each, $0.known, $0.difference, $0.lowest, $0.highest, $0.most) = ("zz!", "-1", "zz!", "zz!", "zz!", "zz!", "99999999999999999999999") }.keys),
                       [.largest, .each, .known, .difference, .lowest, .highest, .most])
        var form = Form()
        for text in ["zz!", "program"] { XCTAssertEqual(wrong { $0.largest = text }, [.largest: "Type a number in hex, or # and a decimal number."], text) }
        (form.known, form.each, form.most) = ("+10, \u{2212}8 #16", " ", "2,000")
        let read = form.read(locale)
        XCTAssertEqual(read.settings.lastOffsets, [0x10, -8, 16])
        XCTAssertTrue(read.settings.offsetsPerStep == nil && read.settings.mostPaths == 2000 && read.wrong.isEmpty)
    }

    func testTheOptionsAreKeptForTheProgramAndNoAddressIs() async throws {
        let hands = Hands(), s = try await stage(hands), model = s.model
        (model.form.depth, model.form.goesBack, model.form.largest, model.form.known) = (3, true, "400", "+10")
        (model.form.lowest, model.form.highest, model.form.type) = ("100000000", "7FFFFFFFFFFF", ValueType.double.rawValue)
        XCTAssertTrue(hands.stored.isEmpty, "only what was used")
        model.form.showsMore = true
        XCTAssertEqual(hands.stored.count, 1, "whether More is open, at once")
        XCTAssertFalse(decoded(s).contains("400"), "the rest is not used yet")
        model.form.largest = "zz!"
        model.goTo.type("0x77AB0")
        XCTAssertEqual(model.whyNotSearch, "Something in the options is wrong")
        model.form.largest = "400"
        await list(s)
        guard case .findPaths(let wish, _)? = s.tool.asked.first(where: { isSearch($0) }) else { return XCTFail("no search") }
        XCTAssertEqual(wish.settings.lastOffsets, [0x10], "the search has them")
        XCTAssertEqual(wish.settings.lowestStart, 0x1_0000_0000)
        XCTAssertEqual(model.columns.count, 6)
        let text = decoded(s)
        XCTAssertEqual(hands.stored.count, 1)
        for word in ["77AB0", "77ab0", "\(Self.target)", "+10", "100000000", "7FFFFFFFFFFF", "shop", "Shop", "/Applications"] { XCTAssertFalse(text.contains(word), word) }

        func form(_ choice: ProcessLabChoice) async throws -> ProcessLabPathsForm { try await stage(hands, opens: choice).model.form }
        let again = try await form(LabSessionRig.program(9)), other = try await form(LabSessionRig.program(9, "/opt/other", bundleID: nil, name: "other"))
        XCTAssertEqual([again.largest, again.known, again.lowest, again.highest], ["400", "", "", ""])
        XCTAssertTrue(again.depth == 3 && again.goesBack && again.showsMore && again.valueType == .double)
        XCTAssertEqual(other, ProcessLabPathsForm(), "another program")
        // The fiftieth of the others pushes the first one out, and what cannot be read is as if nothing was there.
        let memory = ProcessLabPathsMemory(load: { hands.stored }, save: { hands.stored = $0 })
        for number in 0..<60 { memory.keep(ProcessLabPathsForm(), LabSessionRig.program(1, "/opt/\(number)", bundleID: nil)) }
        XCTAssertEqual(hands.stored.count, ProcessLabPathsMemory.most)
        XCTAssertTrue(memory.form(LabSessionRig.program(9)) == nil)
        hands.stored = [Data("no".utf8)]
        XCTAssertTrue(memory.form(LabSessionRig.program(1, "/opt/59", bundleID: nil)) == nil)
    }

    // MARK: the window

    func testTheWindowOpensFromTheMenusOfTheLab() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands()
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.quitting = NotificationCenter()
        lab.makeWays = { self.make(rig, $0.own, hands) }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        await rig.open()
        lab.window?.contentView?.layoutSubtreeIfNeeded()
        await rig.settle()
        for pane in Self.views(ProcessLabHitsPane.self, in: lab.window?.contentView) { pane.isSeen = { _ in true } }
        await rig.search(3)
        for _ in 0..<4 {
            lab.window?.contentView?.layoutSubtreeIfNeeded()
            await rig.settle()
            for _ in 0..<20 {
                guard let ask = rig.tool.open.first?.ask else { break }
                if case .rows(let from, let count, _, _) = ask { await rig.answer(LabSessionRig.rows(min(3, from)..<min(3, from + count))) } else { await rig.answer(.failure(.unreadable)) }
            }
        }
        model.run(.ways)
        let first = try XCTUnwrap(lab.ways), window = try XCTUnwrap(first.window)
        XCTAssertEqual(first.model.goTo.text, "")
        XCTAssertFalse(window.isRestorable)
        XCTAssertTrue(window.isExcludedFromWindowsMenu)

        // From a hit: the last item but one.
        let hits = try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: lab.window?.contentView).first), menu = try XCTUnwrap(hits.menu(at: 1))
        XCTAssertEqual(menu.items.suffix(3).map(\.title), ["Find Ways to This Address\u{2026}", "Name This Address\u{2026}", "Used By\u{2026}"])
        (menu.items.suffix(3).first as? ProcessMenuItem)?.press()
        XCTAssertEqual(first.model.goTo.text, "0x1004")
        XCTAssertEqual(hands.presented, 2)

        // From a kept row.
        let row = KeptContent(name: "coins", data: KeptData(place: .address(0x2008), kind: .int32))
        XCTAssertEqual(model.kept.add([row, KeptContent(name: "a group", data: nil)]).count, 2)
        await rig.settle()
        let pane = KeptTablePane(model: model.kept)
        pane.frame = NSRect(x: 0, y: 0, width: 700, height: 200)
        pane.layoutSubtreeIfNeeded()
        let kept = pane.controller.menu(at: 0)
        let titles = kept.items.map(\.title), name = try XCTUnwrap(titles.firstIndex(of: "Name This Address\u{2026}")), ways = try XCTUnwrap(titles.firstIndex(of: "Find Ways to This Address\u{2026}"))
        XCTAssertEqual(ways, name - 1)
        XCTAssertEqual(titles[name...].dropFirst().filter { !$0.isEmpty }, ["Used By\u{2026}", "Copy", "Paste", "Delete"])
        (kept.items[ways] as? ProcessMenuItem)?.press()
        XCTAssertEqual(first.model.goTo.text, "0x2008")
        pane.controller.outline.deselectAll(nil)
        XCTAssertEqual(pane.controller.menu(at: 1).items.first { $0.title == "Find Ways to This Address\u{2026}" }?.isEnabled, false, "a group is nowhere")
        XCTAssertTrue(lab.ways === first, "one window")

        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, ProcessLabPathsView.smallestSize(scale: 1))
        window.close()
        XCTAssertTrue(lab.ways === first, "closed and opened again it is the same")
        model.run(.ways)
        XCTAssertTrue(lab.ways === first && first.window != nil)
        XCTAssertEqual(first.model.goTo.text, "0x2008")
        lab.close()
        XCTAssertTrue(lab.ways == nil && first.window == nil)
        XCTAssertEqual(first.model.stand, .none)
        XCTAssertEqual(hands.ticks.count, 0)
    }

    func testAllFitsIntoTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let smallest = ProcessLabPathsView.smallestSize(scale: size), s = try await stage(size: smallest), page = try XCTUnwrap(s.held.window?.contentView), pane = try pane(s)
            s.model.form.showsMore = true
            await list(s)
            XCTAssertEqual(page.bounds.width, smallest.width, accuracy: 0.5)
            XCTAssertEqual(page.bounds.height, smallest.height, accuracy: 0.5)
            let fields = Self.views(NSTextField.self, in: page).filter { $0.isEditable && !$0.isDescendant(of: pane) }
            XCTAssertGreaterThanOrEqual(fields.count, 8, "the address and each option")
            for field in fields {
                let frame = field.convert(field.bounds, to: page)
                XCTAssertTrue(page.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(frame)")
                XCTAssertGreaterThan(frame.width, 24 * size, "there is room to type")
            }
            let frame = pane.convert(pane.bounds, to: page)
            XCTAssertGreaterThan(frame.height, 120 * size, "rows can be seen with More open")
            XCTAssertTrue(page.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(frame)")
            let digits = [NSAttributedString.Key.font: ProcessTableLook(generation: 0).digits]
            func wide(_ text: String) -> Double { (text as NSString).size(withAttributes: digits).width.rounded(.up) + sz(12) + 1 }
            for (column, one) in zip(s.model.columns, pane.table.tableColumns) {
                XCTAssertLessThanOrEqual(ProcessHeaderCell.text(one.title, isOn: true).size().width.rounded(.up) + sz(12) + 1, one.minWidth, one.title)
                let longest = switch column {
                case .start: "program+FFFFFFF"
                case .step: "-FFFFF"
                case .leads: ProcessLabPaths.nowhere
                case .value: ProcessLabPaths.unreadable
                }
                XCTAssertLessThanOrEqual(wide(longest), one.minWidth, one.title)
                if column == .leads { XCTAssertLessThanOrEqual(wide("0x7FFFFFFFFFFF"), one.minWidth) }
            }
            s.held.end()
        }
    }

    func testPictures() async throws {
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        guard dir != nil else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for isSmall in [false, true] {
                let s = try await stage(size: isSmall ? ProcessLabPathsView.smallestSize(scale: ThemeRuntime.scale) : nil)
                s.held.window?.appearance = look
                if !isDark, let window = s.held.window {       // the theme itself stays dark here and would draw the controls so
                    let size = window.contentRect(forFrameRect: window.frame).size, plain = NSHostingController(rootView: ProcessLabPathsView(model: s.model))
                    plain.sizingOptions = []
                    window.contentViewController = plain
                    window.setContentSize(size)
                }
                func take(_ name: String) async throws {
                    await draw(s)
                    let page = try XCTUnwrap(s.held.window?.contentView)
                    for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                    let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                    page.cacheDisplay(in: page.bounds, to: picture)
                    let png = try XCTUnwrap(picture.representation(using: .png, properties: [:])), file = "\(name)-\(isDark ? "dark" : "light")-\(isSmall ? "small" : "usual").png"
                    if let dir { try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file)) }
                }
                try await take("1-empty")
                await press(s)
                await s.rig.answer(.success(.started))
                await s.rig.say(.mapProgress(MemoryMapProgress(done: 3, all: 4, pointers: 12_345_678)))
                try await take("2-map")
                await s.rig.say(.mapMade(MemoryMapMade(pointers: 12_345_678, size: 1 << 30, hasGaps: true, hasLoaded: false)))
                await s.rig.answer(.success(.started))
                await s.rig.say(.pathsProgress(MemoryPathsProgress(addresses: 5, paths: 123_456, share: 400)))
                try await take("3-search")
                await s.rig.say(.pathsAsk(MemoryPathsAsk(number: 1, why: .freeSpace, limit: 10 << 30, paths: 1_234_567)))
                s.model.form.showsMore = true
                try await take("4-question")
                s.hands.libraries = Self.libraries + [MemoryPathsLibrary(name: "/Applications/Shop.app/Contents/Frameworks/libgame-with-a-long-name.1.2.3.dylib", isProgram: false)]
                s.hands.way = { number in
                    number % 7 == 3 ? MemoryPath(library: 2, distance: 0x12_3450 + UInt64(number), offsets: [0x7F8, -0x10, 0x20], now: .broken(step: 2))
                        : number % 7 == 5 ? MemoryPath(library: 1, distance: 0x88, offsets: [8], now: .at(Self.start, nil))
                        : Self.way(number, library: number % 3, offsets: [0x10, 0x7F8, Int64(number * 8), -0x18, 0], value: Int32(number * 1_234_567 % 2_000_000_000))
                }
                s.hands.total = 1_234_567
                await s.rig.say(.pathsFound(MemoryPathsFound(count: 1_234_567, end: .paths, restAt: 300)))
                await serve(s)
                try pane(s).table.selectRowIndexes([1, 2], byExtendingSelection: false)
                s.model.form.showsMore = !isSmall
                try await take("5-list")
                await serve(s)      // the rows that came into sight when the options closed
                s.model.goOn()
                await s.rig.answer(.success(.started))
                await s.rig.say(.pathsFound(MemoryPathsFound(count: 1_234_567, end: .cancelled, restAt: 400)))
                await serve(s)
                try await take("5b-go-on")
                s.model.form.showsMore = true
                (s.model.form.largest, s.model.form.inProgram, s.model.form.inOwn, s.model.form.most) = ("zz!", false, false, "0")
                s.model.goTo.type("zz + 8")
                try await take("6-mistakes")
                await s.rig.say(.over(MemoryOver(.ended, "The program ended.")))
                try await take("7-ended")
                s.held.end()
            }
        }
    }
}
