import AppKit
import Combine
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3540: the search below an object in the window of structures, over a made-up tool.
@MainActor
final class ProcessLabStructuresBelowTests: XCTestCase {
    private typealias Rig = LabStructuresRig
    private static let object = Rig.first + 0x100_0000, other = object + 0x1000, far: UInt64 = 0x10_0000

    /// A name lies behind the pointer at 18 of each object, and 77 in the object itself.
    private func rig(_ objects: [UInt64] = [object]) async throws -> Rig {
        let rig = Rig()
        for (at, address) in objects.enumerated() {
            rig.put([UInt8](repeating: 0, count: 512), at: address)
            rig.put([UInt8](repeating: 0, count: 512), at: address + Self.far)
            rig.put(Int32(77), at: address + 8)
            rig.put(address + Self.far, at: address + 0x18)
            rig.put(Array((at == 0 ? "Mira the otter" : "Kelp the otter").utf8), at: address + Self.far + 0x40)
        }
        try await rig.start([StructureField(offset: 8, name: "health", type: .value(.int32))], objects)
        return rig
    }
    private func type(_ rig: Rig, _ word: String, _ kind: StructureBelowWish.Kind = .word) {
        rig.model.askBelow()
        rig.model.belowForm?.kind = kind
        rig.model.belowForm?.first = word
    }
    private func searched(_ word: String = "otter") async throws -> Rig {
        let rig = try await rig()
        type(rig, word)
        rig.model.enterBelow()
        await rig.feedWays()
        return rig
    }
    private func otter() throws -> StructureBelowWish { try StructureBelowWish(word: "otter", ignoresCase: true, locale: Locale(identifier: "en_US")) }
    private func path(_ rig: Rig) -> [String]? { rig.model.foundBelow?.found.map { StructureWords.path($0.path) } }

    /// What each list that came was of, in their order.
    @MainActor private final class Shown { var all: [String] = [], watch: AnyCancellable? }
    private func shown(_ rig: Rig) -> Shown {
        let shown = Shown()
        shown.watch = rig.model.$ways.sink { [weak shown] ways in
            switch ways {
            case .none, .running: break
            case .done: shown?.all.append("ways")
            case .below(let search): shown?.all.append(search.found.map { StructureWords.path($0.path) }.joined(separator: ", "))
            }
        }
        return shown
    }
    /// Answers until both have ended, whichever is shown.
    private func finish(_ rig: Rig, _ tasks: [Task<Void, Never>?]) async {
        let left = Shown()
        for task in tasks { Task { await task?.value; left.all.append("ended") } }
        while left.all.count < tasks.count {
            await rig.feed()
            await Task.yield()
        }
    }

    func testTheLineSaysWhatIsWrong() async throws {
        let empty = Rig()
        XCTAssertEqual(empty.model.whyNoBelow, "Open a program first")
        empty.model.askBelow()
        XCTAssertTrue(empty.model.belowForm == nil)
        await empty.lab.open()
        XCTAssertEqual(empty.model.whyNoBelow, "Add an address first")

        let rig = try await rig()
        XCTAssertTrue(rig.model.whyNoBelow == nil)
        func fault(_ change: (inout ProcessLabBelowForm) -> Void) throws -> String? {
            rig.model.askBelow()
            var form = try XCTUnwrap(rig.model.belowForm)
            change(&form)
            rig.model.belowForm = form
            rig.model.enterBelow()
            XCTAssertFalse(rig.model.isFindingWays)
            return rig.model.belowForm?.fault
        }
        XCTAssertEqual(try fault { _ in }, "Type the text to look for.")
        XCTAssertEqual(try fault { ($0.kind, $0.least) = (.anyText, "1") }, "Type 3 to 64 characters.")
        XCTAssertEqual(try fault { ($0.kind, $0.type, $0.first) = (.number, .uint8, "300") }, "This kind holds 0 to 255.")
        XCTAssertEqual(try fault { ($0.kind, $0.first) = (.between, "3") }, "Type a number.")
        XCTAssertEqual(try fault { ($0.kind, $0.first, $0.second) = (.address, "0x20", "0x10") }, "The end must come after the start.")
        XCTAssertNotNil(try fault { ($0.kind, $0.first, $0.second) = (.address, "0x20", "nowhere at all") })
        XCTAssertEqual(try fault { ($0.first, $0.bytes) = ("otter", "8") }, "Type 16 to 4,096 bytes, without a sign between the digits.")
        XCTAssertEqual(try fault { ($0.first, $0.steps) = ("otter", "5") }, "Type 1 to 4 pointers in a row.")
        XCTAssertEqual(try fault { ($0.first, $0.object) = ("otter", 99) }, "This address is not here any more. Choose another one.")
        // One line to type in at a time.
        rig.model.ask(.ways)
        XCTAssertTrue(rig.model.belowForm == nil)
        rig.model.askBelow()
        XCTAssertTrue(rig.model.form == nil && rig.model.belowForm?.fault == nil)
        rig.model.leaveBelow()
        XCTAssertTrue(rig.model.belowForm == nil)
    }

    func testEachKindIsFound() async throws {
        let rig = try await rig(), target = PlaceText.hex(Self.object + Self.far)
        for (kind, first, second, paths) in [(StructureBelowWish.Kind.word, "MIRA", "", ["+18 → +40"]), (.anyText, "", "", ["+18 → +40"]), (.number, "77", "", ["+8"]), (.between, "70", "80", ["+8"]), (.address, target, target, ["+18"])] {
            type(rig, first, kind)
            rig.model.belowForm?.second = second
            rig.model.enterBelow()
            XCTAssertTrue(rig.model.belowForm == nil && rig.model.isFindingWays, "\(first) \(rig.model.belowForm?.fault ?? "")")
            await rig.feedWays()
            XCTAssertEqual(path(rig), paths, first)
        }
        rig.model.askBelow()
        XCTAssertEqual(rig.model.belowForm?.kind, .address, "as it was typed last")
        rig.model.belowForm?.kind = .word
        rig.model.belowForm?.first = "MIRA"
        rig.model.belowForm?.ignoresCase = false
        rig.model.enterBelow()
        await rig.feedWays()
        XCTAssertEqual(path(rig), [])
    }

    func testAFindIsShownKeptAndCopied() async throws {
        let rig = try await searched(), model = rig.model, find = try XCTUnwrap(model.foundBelow?.found.first)
        XCTAssertEqual(path(rig), ["+18 → +40"])
        XCTAssertEqual(model.belowTexts(find), ["Text, 14 bytes", "\u{201C}Mira the otter\u{201D}", PlaceText.hex(Self.object + Self.far + 0x40)])
        XCTAssertEqual(model.foundTitle, "Below \(PlaceText.hex(Self.object))")
        var revealed: [Int] = []
        model.onReveal = { revealed.append($0) }
        model.showWay(0)
        await rig.feed()
        XCTAssertEqual(revealed, [2])
        XCTAssertEqual(try rig.cell(2).text, "\u{201C}Mira the otter\u{201D}")
        model.showWay(0)
        XCTAssertEqual(model.fieldRows, 3, "nothing is added twice")
        XCTAssertTrue(model.foundBelow != nil, "the list stays")

        model.keepWay(0)
        XCTAssertEqual(rig.kept.map(\.name), ["+18 → +40"])
        XCTAssertEqual(rig.kept.map(\.data?.place), [.address(Self.object + 0x18)])
        XCTAssertEqual(rig.kept.map(\.data?.path), [KeptPath([PlaceDistance(0x40)])])
        XCTAssertEqual(rig.kept.map(\.data?.kind), [.text(.utf8, try XCTUnwrap(KeptLength(14)), isEnded: true)])
        XCTAssertEqual(model.note, "Kept 1.")
        model.copyWay(0)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), (["+18 → +40"] + model.belowTexts(find)).joined(separator: "\t"))
        XCTAssertNotNil(Pasteboard.general.data(forType: NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)))
        model.showWay(7)
        model.keepWay(-1)
        model.copyWay(7)
        XCTAssertEqual(rig.kept.count, 1)
    }

    /// An answer to the first one comes when the second one runs.
    func testAnOlderAnswerIsNeverShown() async throws {
        let rig = try await rig(), id = try XCTUnwrap(rig.model.objects.first?.id), shown = shown(rig)
        let old = rig.model.findBelow(id, try otter(), .usual)
        await rig.lab.settle()
        XCTAssertTrue(rig.model.findBelow(id, try otter(), .usual) == nil, "it is looking already")
        XCTAssertEqual(rig.model.whyNoBelow, "It is looking already")
        rig.model.endWays()
        let new = rig.model.findBelow(id, try StructureBelowWish(number: "77", type: .int32, locale: rig.model.locale), .usual)
        await finish(rig, [old, new])
        XCTAssertEqual(shown.all, ["+8"])
        XCTAssertEqual(path(rig), ["+8"])
        rig.model.endWays()
        XCTAssertTrue(rig.model.foundBelow == nil && rig.model.foundWays == nil)
    }

    /// Also while both would wait for the window.
    func testOneSearchEndsTheOther() async throws {
        let rig = try await rig([Self.object, Self.other]), model = rig.model, id = try XCTUnwrap(model.objects.first?.id)
        model.groups = [.init(id: 0, name: "Group 1"), .init(id: 1, name: "Group 2")]
        model.objects[1].group = 1
        model.changed()
        await rig.feed()
        let shown = shown(rig)
        for isSeen in [true, false] {
            shown.all = []
            model.isVisible = isSeen
            let ways = model.findWays(.usual)
            await rig.lab.settle()
            if !isSeen { while model.waysWork.waiting == nil { await Task.yield() } }
            XCTAssertTrue(ways != nil && model.whyNoBelow == nil)
            let below = model.findBelow(id, try otter(), .usual)
            XCTAssertTrue(below != nil && model.waysWork.isBelow)
            model.isVisible = true
            await finish(rig, [ways, below])
            // Not further: with both at once one of them could wait for good.
            guard shown.all == ["+18 → +40"] else { return XCTFail("\(shown.all), \(isSeen)") }

            let first = model.findBelow(id, try otter(), .usual)
            await rig.lab.settle()
            XCTAssertTrue(model.whyNoWays == nil)
            let second = model.findWays(.usual)
            await finish(rig, [first, second])
            guard shown.all == ["+18 → +40", "ways"] else { return XCTFail("\(shown.all), \(isSeen)") }
            XCTAssertTrue(model.foundBelow == nil && model.foundWays != nil, "\(isSeen)")
        }
    }

    func testNothingIsReadWhileCovered() async throws {
        let rig = try await rig(), id = try XCTUnwrap(rig.model.objects.first?.id)
        rig.model.isVisible = false
        await rig.feed()
        rig.forgetQuestions()
        rig.model.findBelow(id, try otter(), .usual)
        while rig.model.waysWork.waiting == nil, rig.lab.tool.open.isEmpty { await Task.yield() }
        await rig.feed()
        XCTAssertEqual(rig.questions.count, 0)
        XCTAssertTrue(rig.model.isFindingWays)
        rig.model.isVisible = true
        await rig.feedWays()
        XCTAssertEqual(path(rig), ["+18 → +40"])
    }

    func testAProgramThatGoesEndsTheSearch() async throws {
        let ended = try await rig(), task = ended.model.findBelow(try XCTUnwrap(ended.model.objects.first?.id), try otter(), .usual)
        await ended.lab.settle()
        await ended.lab.say(.over(MemoryOver(.ended, "gone")))
        await ended.feed()
        await task?.value
        XCTAssertEqual(ended.model.note, "The program ended, so the search ended too.")
        XCTAssertFalse(ended.model.isFindingWays)
        XCTAssertEqual(ended.model.whyNoBelow, "Open a program first")

        let closed = try await searched()
        closed.model.askBelow()
        XCTAssertEqual(closed.model.belowForm?.first, "otter")
        closed.lab.session.close()
        await closed.lab.settle()
        XCTAssertTrue(closed.model.foundBelow == nil && closed.model.belowForm == nil && closed.model.waysWork.below == nil, "another program knows nothing of it")
    }

    /// The column says which one is meant, and the line has all of them.
    func testWhichOfSeveralObjects() async throws {
        let rig = try await rig([Self.object, Self.other]), model = rig.model
        guard let first = model.objects.first?.id, let second = model.objects.last?.id, first != second else { return XCTFail("two objects") }
        let row = model.rowMenu([0], second).items.first { $0.title == ProcessLabStructures.belowTitle } as? ProcessMenuItem
        XCTAssertEqual(row?.isEnabled, true)
        row?.press()
        XCTAssertEqual(model.belowForm?.object, second)
        model.belowForm?.first = "the otter"
        model.enterBelow()
        await rig.feedWays()
        XCTAssertEqual(model.foundBelow?.found.map(\.address), [Self.other + Self.far + 0x40])
        model.askBelow()
        XCTAssertEqual(model.belowForm?.object, second, "that of the last time")
        let address = model.objectsMenu().items.first { $0.title == model.title(model.objects[0]) }?.submenu?.items.first { $0.title == ProcessLabStructures.belowTitle } as? ProcessMenuItem
        address?.press()
        XCTAssertEqual(model.belowForm?.object, first)

        model.remove(first)
        XCTAssertTrue(model.foundBelow != nil, "another address says nothing about it")
        model.add([Self.object])
        await rig.feed()
        model.remove(second)
        XCTAssertTrue(model.foundBelow == nil)
        XCTAssertEqual(model.note, "The address is not here any more, so what was found below it is gone.")
        model.askBelow()
        XCTAssertEqual(model.belowForm?.object, model.objects.first?.id)
    }

    // MARK: the window, never on screen

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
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
    private func draw(_ window: NSWindow, _ rig: Rig) async {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            await rig.feed()
        }
    }

    func testTheListHasItsColumnsAndItsName() async throws {
        let rig = try await searched(), window = try await window(rig).window
        let list = try XCTUnwrap(Self.views(ProcessLabWaysPane.self, in: window.contentView).first)
        XCTAssertEqual(list.table.tableColumns.map(\.headerCell.stringValue), ["Way", "Type", "Value", "Address"])
        XCTAssertEqual(list.table.accessibilityLabel(), "Places below the object")
        XCTAssertEqual(list.table.numberOfRows, 1)
        let find = try XCTUnwrap(rig.model.foundBelow?.found.first)
        XCTAssertEqual((0..<4).map { list.content(0, $0).text }, ["+18 → +40"] + rig.model.belowTexts(find))
        XCTAssertEqual(rig.model.spokenBelow(find), (["+18 → +40"] + rig.model.belowTexts(find)).joined(separator: "; "))
        XCTAssertEqual(list.menu(0)?.items.map(\.title), ["Show in Structure", "Keep", "Copy"])
        XCTAssertTrue(list.menu(1) == nil)
        rig.model.endWays()
        await draw(window, rig)
        XCTAssertEqual(Self.views(ProcessLabWaysPane.self, in: window.contentView).count, 0)

        rig.model.askBelow()
        rig.model.belowForm?.kind = .between
        rig.model.belowForm?.fault = "Type a number."
        await draw(window, rig)
        let said = Self.views(NSTextField.self, in: window.contentView).compactMap { $0.accessibilityLabel() }
        for name in ["Lowest number", "Highest number", "Bytes of each thing", "Pointers in a row"] { XCTAssertTrue(said.contains(name), "\(name) is not in \(said)") }
    }

    /// While it runs, with a list, and while something is typed, in the smallest window and each text size.
    func testItFitsIntoTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale, rig = try await rig([Self.object, Self.other])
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
        rig.model.ways = .running("Looked at 200,000 places\u{2026}")
        check("running")
        rig.model.ways = .none
        for kind in StructureBelowWish.Kind.allCases {
            type(rig, "", kind)
            rig.model.belowForm?.fault = "Type a number."
            check("typed, \(ProcessLabBelowForm.title(kind))")
        }
        type(rig, "otter")
        rig.model.enterBelow()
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
            for isSmall in [false, true] {
                for state in ["full", "empty", "working", "refused"] {
                    let rig = try await rig([Self.object, Self.other]), (held, window) = try await window(rig)
                    window.appearance = NSApplication.shared.appearance
                    if isSmall { window.setContentSize(ProcessLabStructuresView.smallestSize(scale: ThemeRuntime.scale)) }
                    type(rig, state == "empty" ? "heron" : "otter")
                    switch state {
                    case "working": (rig.model.belowForm, rig.model.ways) = (nil, .running("Looked at 12,345 places\u{2026}"))
                    case "refused":
                        rig.model.belowForm?.kind = .between
                        rig.model.belowForm?.second = "12"
                        rig.model.enterBelow()
                        XCTAssertEqual(rig.model.belowForm?.fault, "This is not a number.")
                    default:
                        rig.model.enterBelow()
                        await rig.feedWays()
                    }
                    await draw(window, rig)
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
                    if let folder { try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("structures-below-\(state)-\(isSmall ? "small" : "usual")-\(isDark ? "dark" : "light").png")) }
                    held.end()
                }
            }
        }
    }
}
