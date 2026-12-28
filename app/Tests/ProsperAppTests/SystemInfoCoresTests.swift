import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// Counts what asks for a drawing.
private final class CountingCore: SystemCoreView {
    var asked = 0
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            if newValue { asked += 1 }
            super.needsDisplay = newValue
        }
    }
}

/// #3138: the CPU page with one graph per core, and the speeds. No window is shown, all numbers are made up; one row reads
/// this Mac and asserts only that the readers answer.
@MainActor
final class SystemInfoCoresTests: XCTestCase {
    @MainActor private final class Rig {
        let mac = FakeMac(), detail = FakeDetail(), history: MacHistory, system = SystemInfoWindow()
        var machine = FakeMac.machine, page = "CPU", isPerCore = true, covered = false, kept: [Bool] = []
        var model: SystemInfoModel? { system.model }
        var window: SystemInfoNSWindow? { system.window }

        init() {
            history = mac.history()
            system.present = { _ in }
            system.rememberFrame = { _ in }
            system.isOnTop = { false }
            system.isCovered = { [unowned self] _ in covered }
            system.makeModel = { [unowned self] in
                let detail = detail
                return SystemInfoModel(history: history, machine: machine, read: { detail.read($0) }, page: page, isPerCore: isPerCore,
                                       keepPerCore: { [weak self] in self?.kept.append($0) })
            }
            system.extLive = true
        }
        func settle() async {
            for _ in 0..<6 {
                window?.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func tick(_ times: Int = 1) async {
            for _ in 0..<times { mac.tick() }
            let taken = history.samples().taken
            await eventually("told") { model == nil || model?.isCovered == true || model?.reading.taken == taken }
            await settle()
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window?.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var grid: SystemCoreGridView? { views(SystemCoreGridView.self).first }
        var button: SystemSwitchView? { views(SystemSwitchView.self).first }
        var focus: String? {
            (window?.firstResponder as? SystemCoreView)?.core.short ?? (window?.firstResponder as? any SystemStop)?.name
                ?? (window?.firstResponder as? SystemSwitchView).map { _ in "switch" } ?? (window?.firstResponder as? ProcessGraphView)?.data.title
        }
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.detail.held = false; r.system.extLive = false }
        return r
    }
    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }

    // MARK: the rule of the grid

    func testTheShapeForEachNumberOfCores() {
        for count in 1...32 {
            let (rows, columns) = SystemCoreGridView.shape(count), root = Int(Double(count).squareRoot())
            let divisor = (1...count).filter { count % $0 == 0 && $0 * $0 <= count }.max() ?? 1
            XCTAssertEqual(rows, divisor > 1 ? divisor : root, "\(count)")
            XCTAssertTrue(rows * columns >= count && (rows - 1) * columns < count, "\(count): no line is empty")
            for size in [CGSize(width: 455, height: 263), CGSize(width: 710.5, height: 391.5)] {
                let frames = SystemCoreGridView.frames(count, in: size)
                XCTAssertEqual(frames.count, count)
                XCTAssertEqual(frames.map(\.maxX).max() ?? 0, size.width, accuracy: 0.001, "\(count)")
                XCTAssertEqual(frames.map(\.maxY).max() ?? 0, size.height, accuracy: 0.001, "\(count)")
                for (place, frame) in frames.enumerated() {
                    XCTAssertTrue(frame.width > 20 && frame.height > 20)
                    if place % columns > 0 { XCTAssertEqual(frame.minX - frames[place - 1].maxX, 5) }
                    if place >= columns { XCTAssertEqual(frame.minY - frames[place - columns].maxY, 5) }
                }
            }
        }
        let known = [8: [2, 4], 10: [2, 5], 11: [3, 4], 12: [3, 4], 14: [2, 7], 16: [4, 4], 24: [4, 6], 32: [4, 8]]
        for (count, shape) in known { XCTAssertEqual([SystemCoreGridView.shape(count).rows, SystemCoreGridView.shape(count).columns], shape) }
        XCTAssertTrue(SystemCoreGridView.frames(0, in: CGSize(width: 9, height: 9)).isEmpty)
        XCTAssertTrue(SystemCoreGridView.frames(14, in: .zero).allSatisfy { $0.width == 0 && $0.height == 0 }, "no room is no crash")
    }

    // MARK: which core is which

    func testTheFastCoresComeFirstWhereverTheReaderHasThem() {
        func cores(_ eFirst: Bool, count: Int = 6) -> [SystemCore] {
            SystemCore.all(count: count, kinds: CPUReader.kinds(count: count, performance: 4, efficiency: 2, eFirst: eFirst))
        }
        XCTAssertEqual(cores(true).map(\.short), ["P1", "P2", "P3", "P4", "E1", "E2"])
        XCTAssertEqual(cores(true).map(\.place), [2, 3, 4, 5, 0, 1])
        XCTAssertEqual(cores(false).map(\.short), ["P1", "P2", "P3", "P4", "E1", "E2"])
        XCTAssertEqual(cores(false).map(\.place), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual([cores(true).first?.name, cores(true).last?.name], ["Core 1, performance", "Core 2, efficiency"])
        XCTAssertEqual(cores(true, count: 7).last, SystemCore(place: 6, kind: nil, number: 1), "one the Mac says nothing about")
        XCTAssertEqual(cores(false, count: 7).last?.place, 4)
        for (performance, efficiency) in [(0, 0), (4, 0), (0, 4), (5, 4)] {
            let plain = SystemCore.all(count: 8, kinds: CPUReader.kinds(count: 8, performance: performance, efficiency: efficiency, eFirst: true))
            XCTAssertEqual(plain.map(\.name), (1...8).map { "Core \($0)" }, "a Mac without kinds")
            XCTAssertEqual(plain.map(\.place), Array(0..<8))
        }
        XCTAssertEqual(SystemCore.all(count: 3, kinds: [.efficiency]).map(\.short), ["Core 1", "Core 2", "Core 3"], "kinds of another number of cores")
    }

    // MARK: the history

    func testOnlyWhoAsksHasTheCoresKept() {
        let mac = FakeMac(), history = mac.history(), main = history.hold()
        mac.tick()
        XCTAssertTrue(history.samples().samples.last?.cores == nil && history.samples().latest.coreKinds.isEmpty, "the main window")
        let system = history.hold([.cores])
        mac.tick()
        let last = history.samples().samples.last
        XCTAssertEqual(last?.cores?.count, 12)
        for place in 0..<12 { XCTAssertEqual(last?.cores?[place] ?? -1, mac.cores[place], accuracy: 0.00001) }
        for place in 0..<12 { XCTAssertEqual(last?.cores?.system(place) ?? -1, mac.cores[place] / 4, accuracy: 0.00001) }
        XCTAssertTrue(last?.cores?[12] == nil && last?.cores?[-1] == nil)
        XCTAssertTrue(last?.cores?.system(12) == nil && last?.cores?.system(-1) == nil)
        XCTAssertEqual(history.samples().latest.coreKinds.count, 12)
        XCTAssertEqual([mac.networkReads, mac.gpuReads], [0, 0], "only what was asked for")
        system.release()
        mac.tick()
        XCTAssertTrue(history.samples().samples.last?.cores == nil)
        main.release()
    }

    func testWhatIsNotReadIsAGapAndNoZero() {
        let mac = FakeMac(), history = mac.history(), token = history.hold([.cores])
        func newest() -> MacCores? { history.samples().samples.last?.cores }
        mac.tick()
        XCTAssertTrue(newest() == nil, "nothing before it")
        mac.tick()
        XCTAssertTrue(newest() != nil)
        mac.fails = true
        mac.tick()
        XCTAssertTrue(newest() == nil, "the reading failed")
        XCTAssertEqual(history.samples().latest.coreKinds.count, 12, "which core is which is still known")
        mac.fails = false
        mac.tick(after: 600)
        XCTAssertTrue(newest() == nil, "asleep")
        mac.tick()
        XCTAssertTrue(newest() != nil)
        mac.isLoadKnown = false
        mac.tick()
        XCTAssertTrue(newest() == nil, "another number of cores, or counters that went back")
        (mac.isLoadKnown, mac.cores) = (true, [])
        mac.tick()
        XCTAssertTrue(newest() == nil)
        mac.cores = [.nan, 0, 1.5, -1]
        mac.tick()
        XCTAssertEqual((0..<4).map { newest()?[$0] }, [nil, 0, 1, nil])
        XCTAssertEqual((0..<4).map { newest()?.system($0) == nil }, [true, false, false, true], "no part of what is not known")
        token.release()
    }

    // MARK: system and user (#3141)

    func testTheTicksOfEachCoreGiveBothShares() throws {
        let top = UInt32.max
        let before: [CPUReader.Ticks] = [(100, 200, 300, 400), (top - 9, top - 19, 100, 0), (7, 7, 7, 7)]
        let now: [CPUReader.Ticks] = [(130, 210, 350, 410), (10, 10, 140, 10), (7, 7, 7, 7)]
        let load = CPUReader.load(from: before, to: now)
        XCTAssertEqual(load.perCore, [0.5, 0.6, 0], "the second one's counters began again at 0, the third did not move")
        XCTAssertEqual(load.perCoreSystem, [0.1, 0.3, 0])
        XCTAssertEqual([load.user, load.system, load.idle, load.all], [50, 40, 90, 200])
    }

    func testBothSharesComeBackWithinOneStep() {
        let step = 1.0 / 65_534, use = (0...200).map { Double($0) / 200 }, system = use.map { $0 * $0 }
        let cores = MacCores(use, system: system)
        XCTAssertEqual(cores?.count, use.count)
        for place in use.indices {
            XCTAssertEqual(cores?[place] ?? -1, use[place], accuracy: step)
            XCTAssertEqual(cores?.system(place) ?? -1, system[place], accuracy: step)
            XCTAssertLessThanOrEqual(cores?.system(place) ?? 2, cores?[place] ?? -1)
        }
        let odd = MacCores([0.5, 0.5, .nan, 0.5], system: [0.7, .nan, 0.2, -1])
        XCTAssertEqual(odd?.system(0), odd?[0], "never more than the whole")
        XCTAssertEqual((1..<4).map { odd?.system($0) == nil }, [true, true, true])
        XCTAssertEqual((0..<4).map { odd?[$0] == nil }, [false, false, true, false])
        let short = MacCores([0.5, 0.5], system: [0.1])
        XCTAssertEqual(short?.count, 2)
        XCTAssertTrue(short?[1] != nil && short?.system(0) == nil, "of another number of cores")
        XCTAssertTrue(MacCores([], system: []) == nil)
    }

    func testACellHasTheSeriesOfTheLargeGraph() async throws {
        let r = rig()
        r.system.open()
        await r.tick(3)
        let reading = try XCTUnwrap(r.model?.reading), large = SystemSection.cpu.series(reading), cells = r.grid?.cells ?? []
        XCTAssertEqual(cells.count, 12)
        XCTAssertEqual([large.first.color, large.second?.color], [.cpuSystem, .cpuUser])
        func heads(_ data: ProcessGraphData) -> [String] { data.lines(data.samples.count - 1).prefix(3).compactMap { $0.text.split(separator: " ").first.map(String.init) } }
        XCTAssertEqual(heads(large), ["CPU", "User", "System"])
        for cell in cells {
            XCTAssertEqual(cell.data.first, large.first)
            XCTAssertEqual(cell.data.second, large.second)
            XCTAssertEqual(heads(cell.data), heads(large))
            XCTAssertEqual(cell.data.lines(2).map(\.color).prefix(3), large.lines(2).map(\.color).prefix(3))
            let use = r.mac.cores[cell.core.place]
            XCTAssertEqual(cell.data.samples.last?.first ?? -1, use / 4, accuracy: 0.0001, "the system's part is below")
            XCTAssertEqual(cell.data.samples.last?.second ?? -1, use * 3 / 4, accuracy: 0.0001)
        }
    }

    func testWithoutTheSystemsPartTheWholeIsDrawn() async {
        let r = rig()
        r.mac.coreSystem = []
        r.system.open()
        await r.tick(3)
        let cell = r.grid?.cells.first
        XCTAssertEqual(cell?.data.first, .init(name: "Use", color: .cpuUser))
        XCTAssertTrue(cell != nil && cell?.data.second == nil)
        XCTAssertEqual(cell?.data.lines(2).first?.text, "Use 20.0%")
        XCTAssertEqual(cell?.use ?? -1, 0.2, accuracy: 0.0001)
        XCTAssertEqual(cell?.data.samples.map { $0.first == nil }, [true, false, false])
        r.mac.coreSystem = nil
        await r.tick()
        XCTAssertTrue(cell?.data.second == nil, "while one without it is seen, no part is shown as 0")
        XCTAssertEqual(cell?.use ?? -1, 0.2, accuracy: 0.0001)
    }

    /// The colours of a cell with both parts are those of one that is all system below and of one that is all user above.
    func testACellIsDrawnInBothColours() throws {
        func pixels(system: Double, user: Double) throws -> (upper: NSColor, lower: NSColor) {
            var reading = SystemReading()
            reading.samples = (0..<80).map { MacSample(time: Date(timeIntervalSince1970: Double($0)), cores: MacCores([system + user], system: [system])) }
            reading.taken = 80
            let cell = SystemCoreView(reading.graph(of: SystemCore(place: 0, kind: nil, number: 1), among: 1, last: 80))
            cell.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
                                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            cell.cacheDisplay(in: cell.bounds, to: picture)
            return (try XCTUnwrap(picture.colorAt(x: 53, y: 36)), try XCTUnwrap(picture.colorAt(x: 53, y: 76)))
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
        }
        let both = try pixels(system: 0.4, user: 0.4), system = try pixels(system: 0.8, user: 0), user = try pixels(system: 0, user: 0.8)
        XCTAssertGreaterThan(distance(system.lower, user.lower), 0.1)
        XCTAssertGreaterThan(distance(system.upper, user.upper), 0.1)
        XCTAssertLessThan(distance(both.lower, system.lower), 0.03)
        XCTAssertLessThan(distance(both.upper, user.upper), 0.03)
    }

    func testAnotherNumberOfCoresBreaksTheLines() async {
        let r = rig()
        r.system.open()
        await r.tick(3)
        XCTAssertEqual(r.grid?.cells.count, 12)
        XCTAssertEqual(r.grid?.cells.first?.use ?? -1, 0.2, accuracy: 0.001, "P1 is the fifth of the list")
        r.mac.cores = (0..<10).map { _ in 0.5 }
        r.mac.kinds = CPUReader.kinds(count: 10, performance: 8, efficiency: 2, eFirst: true)
        await r.tick()
        XCTAssertEqual(r.grid?.cells.map(\.core.short), (1...8).map { "P\($0)" } + ["E1", "E2"])
        XCTAssertEqual(r.grid?.cells.first?.data.samples.map { $0.first == nil }, [true, true, true, false], "before it these places were other cores")
        r.mac.fails = true
        await r.tick()
        XCTAssertEqual(r.grid?.cells.count, 10, "a failed reading takes no graph away")
        r.mac.fails = false
        (r.mac.cores, r.mac.kinds) = ((0..<14).map { _ in 0.5 }, [])
        await r.tick()
        XCTAssertEqual(r.grid?.cells.count, 14)
        XCTAssertEqual(r.grid?.cells.last?.core.name, "Core 14")
        XCTAssertEqual(r.grid?.subviews.last, r.grid?.plate, "the hover text stays above new cells")
    }

    // MARK: the newest value

    func testTheValueInEachCellIsThatOfTheSample() async {
        let r = rig()
        r.system.open()
        await r.tick(3)
        r.mac.cores = (0..<12).map { Double($0) / 12 }
        await r.tick()
        let cells = r.grid?.cells ?? [], sample = r.model?.reading.newest?.cores
        XCTAssertEqual(cells.count, 12)
        for cell in cells {
            let use = r.mac.cores[cell.core.place]
            XCTAssertEqual(cell.use ?? -1, sample?[cell.core.place] ?? -2, accuracy: 0.000001)
            XCTAssertTrue(cell.lines.joined(separator: " ").contains(SystemText.text(use, .percent)), "\(cell.core.short): \(cell.lines)")
            XCTAssertEqual(cell.data.newest, r.model?.reading.taken)
            XCTAssertEqual(cell.data.scale, .fixed(1))
            XCTAssertEqual(cell.accessibilityLabel(), cell.core.name)
            XCTAssertTrue((cell.accessibilityValue() as? String ?? "").hasPrefix("CPU \(SystemText.text(use, .percent)), User "))
        }
        r.mac.fails = true
        await r.tick()
        XCTAssertTrue(r.grid?.cells.allSatisfy { $0.lines.last?.hasSuffix(ProcessCellContent.dash) == true } == true, "a gap is no 0")
    }

    func testTheHoverTextHasBothPartsTimeCoreAndKind() async throws {
        let r = rig()
        r.system.open()
        await r.tick(3)
        let grid = try XCTUnwrap(r.grid), cell = try XCTUnwrap(grid.cells.first), second = try XCTUnwrap(grid.cells.dropFirst().first)
        XCTAssertTrue(grid.plate.isHidden)
        let time = ProcessGraphData.clock.string(from: try XCTUnwrap(r.model?.reading.newest?.time))
        cell.set(.pointer(cell.bounds.width - 1))
        XCTAssertEqual(grid.plate.lines.map(\.text), ["CPU 20.0%", "User 15.0%", "System 5.0%", time, "Core 1, performance"])
        XCTAssertFalse(grid.plate.isHidden)
        XCTAssertTrue(grid.bounds.contains(grid.plate.frame), "\(grid.plate.frame)")
        second.set(.pointer(second.bounds.width - 1))       // entered before the other one is left
        cell.set(nil)
        XCTAssertEqual(grid.plate.lines.last?.text, "Core 2, performance")
        second.set(.pointer(0))
        XCTAssertEqual(grid.plate.lines.map(\.text), ["Core 2, performance"], "no sample there yet")
        XCTAssertTrue(grid.hitTest(grid.convert(NSPoint(x: 3, y: 3), to: grid.superview)) is SystemCoreView, "the text takes no click")
        second.set(nil)
        XCTAssertTrue(grid.plate.isHidden)
    }

    // MARK: the switch

    func testTheSwitchByKeyByClickAndByVoiceOver() async throws {
        let r = rig()
        r.isPerCore = false
        r.system.open()
        await r.tick(2)
        let window = try XCTUnwrap(r.window)
        XCTAssertTrue(r.grid == nil && r.button?.state == .off)
        XCTAssertEqual(r.views(ProcessGraphView.self).filter { $0.style == .large }.count, 1)
        for (code, text, flags, held) in [(1, "s", [], true), (1, "s", .command, false), (1, "o", [], false)] as [(UInt16, String, NSEvent.ModifierFlags, Bool)] {
            window.sendEvent(try key(code, text, flags, held: held))
            XCTAssertEqual(r.kept, [], "\(text) \(held)")
        }
        window.sendEvent(try key(1, "s"))
        await r.settle()
        XCTAssertEqual(r.grid?.cells.count, 12)
        XCTAssertEqual(r.grid?.cells.first?.data.samples.count, 2, "what was read before is there at once")
        XCTAssertTrue(r.button?.state == .on)
        XCTAssertTrue(r.views(ProcessGraphView.self).filter { $0.style == .large }.isEmpty, "in the place of the large one")
        window.sendEvent(try key(1, "\u{44F}"))     // a keyboard without Latin letters
        await r.settle()
        XCTAssertTrue(r.grid == nil)
        XCTAssertEqual(r.button?.accessibilityPerformPress(), true)
        await r.settle()
        XCTAssertTrue(r.grid != nil && r.button?.state == .on)
        r.button?.performClick(nil)
        await r.settle()
        XCTAssertTrue(r.grid == nil && r.button?.state == .off)
        XCTAssertEqual(r.kept, [true, false, true, false])
        XCTAssertEqual(r.button?.title, "Show one graph per core")
        XCTAssertFalse((r.button?.toolTip ?? "").isEmpty)
    }

    func testAPageTurnedMeanwhileKeepsTheSwitch() async throws {
        let r = rig()
        r.isPerCore = false
        r.system.open()
        await r.tick(2)
        let button = try XCTUnwrap(r.button)
        r.model?.turn(to: "Memory")
        button.performClick(nil)            // pressed as the page went
        await r.settle()
        XCTAssertEqual(r.kept, [true])
        XCTAssertTrue(r.grid == nil)
        r.window?.sendEvent(try key(1, "s"))
        XCTAssertEqual(r.kept, [true], "S is of the CPU page only")
        r.model?.turn(to: "CPU")
        await r.settle()
        XCTAssertEqual(r.grid?.cells.count, 12)
        let model = try XCTUnwrap(r.model)
        r.window?.close()
        XCTAssertFalse(model.turnCores(), "closed")
        XCTAssertEqual(r.kept, [true])
    }

    func testAMacWithOneCoreHasItGrey() async throws {
        let r = rig()
        (r.machine.logical, r.machine.performance, r.machine.efficiency) = (1, 0, 0)
        (r.mac.cores, r.mac.kinds) = ([0.5], [nil])
        r.system.open()
        await r.tick(2)
        XCTAssertTrue(r.grid == nil, "kept on from another Mac")
        XCTAssertTrue(r.button?.isEnabled == false && r.button?.state == .off && r.button?.acceptsFirstResponder == false)
        XCTAssertEqual(r.button?.toolTip, "This Mac has only one core")
        r.window?.sendEvent(try key(1, "s"))
        XCTAssertEqual(r.kept, [])
    }

    func testTheSwitchIsKept() {
        let key = "processInspectorSystemCores", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, isOn) in [(nil, false), ("from-the-future", false), (true, true), (false, false)] as [(Any?, Bool)] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(SystemInfoWindow().makeModel().reading.isPerCore, isOn)      // never started: it reads nothing
        }
        let model = SystemInfoWindow().makeModel()
        guard model.reading.canBePerCore else { return }
        XCTAssertTrue(model.turnCores())
        XCTAssertTrue(Preferences.processInspectorSystemCores)
        model.turnCores()
        XCTAssertFalse(Preferences.processInspectorSystemCores)
    }

    func testTheKeysGoThroughTheCells() async throws {
        let r = rig()
        r.system.open()
        await r.tick(4)
        let window = try XCTUnwrap(r.window), arrows: [UInt16: Int] = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey]
        func press(_ code: UInt16, _ typed: String = "", _ flags: NSEvent.ModifierFlags = []) async throws {
            let text = arrows[code].flatMap { UnicodeScalar(UInt32($0)) }.map { String(Character($0)) } ?? typed
            if arrows[code] != nil || code == 36 { window.firstResponder?.keyDown(with: try key(code, text, flags)) } else { window.sendEvent(try key(code, text, flags)) }
            await r.settle()
        }
        try await press(125)
        XCTAssertEqual(r.focus, "CPU")
        for _ in 0..<5 { try await press(125) }
        XCTAssertEqual(r.focus, "Back")
        try await press(48, "\t")
        XCTAssertEqual(r.focus, "P1")
        try await press(125)
        XCTAssertEqual(r.focus, "P2", "along the line, not down")
        for _ in 0..<20 { try await press(125) }
        XCTAssertEqual(r.focus, "E4", "it stops at the last")
        try await press(126)
        XCTAssertEqual(r.focus, "E3")
        try await press(123)
        let cell = try XCTUnwrap(window.firstResponder as? SystemCoreView)
        XCTAssertEqual(cell.marked, cell.data.samples.count - 1)
        try await press(123)
        XCTAssertEqual(cell.marked, cell.data.samples.count - 2)
        XCTAssertEqual(r.grid?.plate.lines.last?.text, "Core 3, efficiency")
        try await press(36, "\r")
        XCTAssertEqual(r.model?.page, "CPU", "Return opens nothing")
        try await press(48, "\t")
        XCTAssertEqual(r.focus, "switch")
        XCTAssertEqual(r.grid?.plate.isHidden, true, "the mark went with the keys")
        try await press(48, "\u{19}", .shift)
        XCTAssertEqual(r.focus, "E3", "back to the one it left")
        try await press(1, "s")
        XCTAssertTrue(r.grid == nil)
        XCTAssertEqual(r.focus, "CPU", "the cell is gone, the keys are not")
        try await press(1, "s")
        XCTAssertEqual(r.focus, "CPU")
    }

    /// #3141
    func testTheCoresAreOneStopForTab() async throws {
        for count in [1, 8, 32] {
            let r = rig()
            (r.mac.cores, r.mac.kinds) = (Array(repeating: 0.5, count: count), [])
            r.system.open()
            await r.tick(2)
            let window = try XCTUnwrap(r.window)
            func tab(_ isBack: Bool = false) throws { window.sendEvent(try key(48, isBack ? "\u{19}" : "\t", isBack ? .shift : [])) }
            func down(_ times: Int) throws { for _ in 0..<times { window.sendEvent(try key(125, "")) } }
            XCTAssertEqual(r.grid?.cells.count, count)
            try tab()
            var way: [String?] = [r.focus]
            for _ in 0..<8 { try tab(); way.append(r.focus) }
            XCTAssertEqual(way, ["CPU", "Memory", "Disk", "Network", "GPU", "Back", "Core 1", "switch", "CPU"], "\(count)")
            way = []
            for _ in 0..<8 { try tab(true); way.append(r.focus) }
            XCTAssertEqual(way, ["switch", "Core 1", "Back", "GPU", "Network", "Disk", "Memory", "CPU"], "\(count)")
            for _ in 0..<6 { try tab() }
            try down(2)
            let stood = "Core \(min(3, count))"
            XCTAssertEqual(r.focus, stood)
            try tab()
            XCTAssertEqual(r.focus, "switch", "\(count)")
            try tab(true)
            XCTAssertEqual(r.focus, stood, "the one it left")
            try tab(true)
            XCTAssertEqual(r.focus, "Back", "\(count)")
            try tab()
            XCTAssertEqual(r.focus, stood, "from the other side too")
            XCTAssertTrue(r.grid?.cells.allSatisfy { $0.isAccessibilityElement() && $0.accessibilityHelp()?.contains("Tab leaves the cores") == true } == true)
            r.window?.close()
        }
    }

    func testTabAfterTheNumberOfCoresChanged() async throws {
        let r = rig()
        func have(_ count: Int) async {
            (r.mac.cores, r.mac.kinds) = (Array(repeating: 0.5, count: count), [])
            await r.tick()
            XCTAssertEqual(r.grid?.cells.count, count)
        }
        r.system.open()
        await r.tick(2)
        await have(32)
        let window = try XCTUnwrap(r.window)
        func press(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = [], times: Int = 1) throws {
            for _ in 0..<times { window.sendEvent(try key(code, text, flags)) }
        }
        try press(48, "\t", times: 7)
        XCTAssertEqual(r.focus, "Core 1")
        try press(125, times: 40)
        XCTAssertEqual(r.focus, "Core 32")
        try press(48, "\t")
        await have(8)
        XCTAssertEqual(r.focus, "switch")
        try press(48, "\u{19}", .shift)
        XCTAssertEqual(r.focus, "Core 1", "the one it left is gone")
        try press(125, times: 7)
        await have(32)
        XCTAssertEqual(r.focus, "Core 8", "more of them move nothing")
        try press(48, "\t")
        XCTAssertEqual(r.focus, "switch")
        try press(48, "\u{19}", .shift)
        XCTAssertEqual(r.focus, "Core 8")
        await have(4)       // under the keys
        try press(48, "\t")
        XCTAssertEqual(r.focus, "CPU", "Tab begins at the page's row")
        try press(48, "\t", times: 6)
        XCTAssertEqual(r.focus, "Core 1")
    }

    // MARK: who reads what

    func testAClosedOrCoveredWindowReadsNothingOfIt() async throws {
        let r = rig()
        r.system.open()
        await r.tick(2)
        await eventually("the speed") { r.model?.reading.detail.speed == FakeDetail.speed }
        r.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.window)
        let asked = r.detail.asked.count, main = r.history.hold()
        await r.tick(3)
        XCTAssertTrue(r.history.samples().samples.last?.cores == nil, "the main window alone does not keep them")
        XCTAssertEqual(r.detail.asked.count, asked)
        XCTAssertTrue(r.model?.reading.detail.speed == nil, "no longer of now")
        r.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.window)
        await r.tick(2)
        XCTAssertTrue(r.model?.reading.newest?.cores != nil)
        await eventually("answered") { r.model?.reading.detail.speed != nil }
        r.detail.held = true
        let before = r.detail.asked.count
        await r.tick()
        await eventually("reading") { r.detail.asked.count == before + 1 }
        let model = try XCTUnwrap(r.model)
        r.window?.close()
        r.detail.held = false
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(model.reading.detail == SystemDetail(), "closed during a reading")
        XCTAssertEqual(r.detail.asked.count, before + 1)
        main.release()
        XCTAssertEqual(r.mac.starts, r.mac.stops)
    }

    // MARK: the speeds

    func testASpeedNeedsAReadingShortlyBefore() {
        final class Clock: @unchecked Sendable { var time = 100.0, made = 0, reads = 0, value: (e: Double, p: Double) = (2.1, 3.92) }
        let clock = Clock()
        let reader = CPUSpeedReader(now: { clock.time }, make: {
            clock.made += 1
            return .init(top: (2.75, 4.51), read: { clock.reads += 1; return clock.value })
        })
        XCTAssertEqual(clock.made, 0, "nothing is opened before it is asked for")
        XCTAssertEqual(reader.read(), CPUSpeed(performance: .init(top: 4.51), efficiency: .init(top: 2.75)), "the first one")
        clock.time += 1
        XCTAssertEqual(reader.read(), FakeDetail.speed)
        clock.time += 60
        XCTAssertTrue(reader.read().performance.now == nil, "the page was away")
        XCTAssertEqual(clock.reads, 3, "read all the same: the next one is measured from it")
        clock.time += 1
        clock.value = (.nan, 0)
        XCTAssertEqual(reader.read(), CPUSpeed(performance: .init(top: 4.51), efficiency: .init(top: 2.75)), "no number is no 0")
        XCTAssertEqual([clock.made, clock.reads], [2, 4], "a new one after the break")
    }

    /// #3141: a source as `CPUFrequency` is: the first reading gives nothing, a parked cluster keeps its last speed.
    func testAfterABreakAParkedClusterHasNoOldSpeed() {
        final class Mac: @unchecked Sendable { var time = 100.0, made = 0, fast = 3.92 }
        final class Clock: @unchecked Sendable { var isSeeded = false, kept = (e: Double.nan, p: Double.nan) }
        let mac = Mac()
        let reader = CPUSpeedReader(now: { mac.time }, make: {
            mac.made += 1
            let clock = Clock()
            return .init(top: (2.75, 4.51), read: {
                if clock.isSeeded { clock.kept = (2.1, mac.fast.isNaN ? clock.kept.p : mac.fast) }
                clock.isSeeded = true
                return clock.kept
            })
        })
        func next(after seconds: Double, fast: Double) -> CPUSpeed {
            mac.time += seconds
            mac.fast = fast
            return reader.read()
        }
        XCTAssertTrue(next(after: 0, fast: .nan).performance.now == nil)
        XCTAssertTrue(next(after: 1, fast: .nan).performance.now == nil, "parked since the first reading")
        XCTAssertEqual(next(after: 1, fast: 3.92).performance.now, 3.92)
        XCTAssertEqual(next(after: 1, fast: .nan).performance.now, 3.92, "parked while it is looked at, as in the menu bar")
        XCTAssertEqual(mac.made, 1)
        for pause in [60, 5.5, -30] {
            XCTAssertTrue(next(after: pause, fast: .nan) == CPUSpeed(performance: .init(top: 4.51), efficiency: .init(top: 2.75)), "\(pause)")
            let parked = next(after: 1, fast: .nan)
            XCTAssertTrue(parked.performance.now == nil, "\(pause): the one from before")
            XCTAssertEqual(parked.efficiency.now, 2.1)
            XCTAssertEqual(next(after: 1, fast: 3).performance.now, 3)
        }
        XCTAssertEqual(mac.made, 4)
    }

    func testTheSpeedsAsText() {
        let dash = ProcessCellContent.dash
        var reading = SystemReading(machine: FakeMac.machine)
        XCTAssertEqual(SystemSpeed.all(reading).map(\.value), [dash, dash])
        reading.detail.speed = FakeDetail.speed
        XCTAssertEqual(SystemSpeed.all(reading).map { "\($0.short) \($0.value)" }, ["P 3.92 / 4.51 GHz", "E 2.10 / 2.75 GHz"])
        reading.detail.speed = CPUSpeed(performance: .init(top: 4.51), efficiency: .init(now: 2.1))
        XCTAssertEqual(SystemSpeed.all(reading).map(\.value), ["\(dash) / 4.51 GHz", "2.10 GHz"])
        (reading.machine.performance, reading.machine.efficiency) = (0, 0)
        reading.detail.speed = FakeDetail.speed
        XCTAssertEqual(SystemSpeed.all(reading).map(\.value), ["3.92 / 4.51 GHz"], "one line where no kinds are known")
        reading.detail.speed = CPUSpeed()
        XCTAssertEqual(SystemSpeed.all(reading).map(\.value), [dash], "an Intel Mac")
    }

    // MARK: look

    /// At the smallest window, each size of the interface, with and without motion.
    func testAllCellsFitAtTheSmallestWindow() async throws {
        _ = ThemeStore.shared       // its first use sets the size, also when this row runs alone
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(Preferences.uiScaleRange.lowerBound, false), (1, true), (1, false), (Preferences.uiScaleRange.upperBound, true)] {
            ThemeRuntime.scale = CGFloat(size)
            let least = SystemInfoWindow.contentMinSize(scale: CGFloat(size))
            for count in [8, 10, 12, 14, 16, 24, 32] {
                let mac = FakeMac(), slow = count / 4, what = "\(count) at \(size)"
                mac.cores = Array(repeating: 1, count: count)
                mac.kinds = CPUReader.kinds(count: count, performance: count - slow, efficiency: slow, eFirst: true)
                var machine = FakeMac.machine
                (machine.logical, machine.performance, machine.efficiency) = (count, count - slow, slow)
                let model = SystemInfoModel(history: mac.history(), machine: machine, read: { FakeDetail().read($0) }, page: "CPU", isPerCore: true)
                let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
                host.frame = NSRect(origin: .zero, size: least)
                model.start()
                for _ in 0..<3 { mac.tick() }
                await eventually("read") { model.reading.detail.speed != nil && model.reading.taken == 3 }
                for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                func all<V: NSView>(_ view: NSView, _ type: V.Type) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { all($0, type) } }
                let grid = try XCTUnwrap(all(host, SystemCoreGridView.self).first), button = try XCTUnwrap(all(host, SystemSwitchView.self).first)
                let place = grid.convert(grid.bounds, to: host), below = button.convert(button.bounds, to: host)
                let boxes = NSHostingView(rootView: SystemFigureBoxes(groups: SystemFigures.cpu(model.reading))).fittingSize
                XCTAssertTrue(host.bounds.contains(place) && host.bounds.contains(below), "\(what): \(place) \(below)")
                XCTAssertGreaterThan(below.minY - place.maxY, boxes.height, "\(what): the numbers stand between them")
                XCTAssertGreaterThanOrEqual(button.frame.width, button.intrinsicContentSize.width - 0.5, "\(what)")
                XCTAssertEqual(grid.cells.count, count)
                for (n, cell) in grid.cells.enumerated() {
                    XCTAssertTrue(grid.bounds.contains(cell.frame), "\(what): \(cell.frame)")
                    XCTAssertTrue(grid.cells.dropFirst(n + 1).allSatisfy { !$0.frame.intersects(cell.frame) }, "\(what)")
                    let text = SystemCoreText.size(cell.lines, SystemCoreText.font)
                    XCTAssertTrue(cell.lines.last?.contains("100") == true, "\(what): \(cell.lines)")
                    XCTAssertLessThanOrEqual(text.width + 2 * SystemCoreText.margin, cell.bounds.width, what)
                    XCTAssertLessThanOrEqual(text.height + 2 * SystemCoreText.margin, cell.bounds.height, what)
                }
                if count == 14 || count == 8 { XCTAssertEqual(grid.cells.first?.lines.first?.hasPrefix("P1"), true, "\(what): the kind has room") }
                let line = NSHostingView(rootView: HStack(spacing: sz(14)) {
                    Text("Utilization: 100.0%").font(Neon.font(15)).monospacedDigit().fixedSize()
                    SystemSpeedLine(speeds: SystemSpeed.all(model.reading), isShort: true)
                }).fittingSize.width
                XCTAssertLessThanOrEqual(line + sz(4), place.width, "the speeds at \(size)")
                model.stop()
            }
        }
    }

    func testANewSizeAndThemeChangeTheCellsInPlace() async {
        let store = ThemeStore.shared, scale = store.scale
        defer { store.setScale(scale) }
        let r = rig()
        r.system.open()
        await r.tick(2)
        let cells = r.grid?.cells ?? [], button = r.button
        store.setScale(scale == 1.2 ? 1.1 : 1.2)
        await r.settle()
        XCTAssertEqual(cells.count, 12)
        XCTAssertTrue(zip(r.grid?.cells ?? [], cells).allSatisfy { $0 === $1 })
        XCTAssertTrue(cells.allSatisfy { $0.look.generation == store.generation })
        XCTAssertTrue(button != nil && r.button === button)
    }

    /// Also what a tick costs the main thread, for the report.
    func testATickAsksEachCellForOneDrawing() throws {
        let size = NSSize(width: 710, height: 390)
        func cost(_ name: String, _ view: NSView, _ show: (Int) -> Void) throws {
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = size
            var data = 0.0, drawing = 0.0
            for n in 0..<21 {
                let start = NetworkReader.monotonicSeconds()
                show(n)
                let shown = NetworkReader.monotonicSeconds()
                view.cacheDisplay(in: view.bounds, to: picture)
                if n > 0 { (data, drawing) = (data + shown - start, drawing + NetworkReader.monotonicSeconds() - shown) }
            }
            print("COST tick \(name): data \(Int(data * 50_000)) us, drawing \(Int(drawing * 50_000)) us")
        }
        for count in [14, 32] {
            var reading = SystemReading(machine: FakeMac.machine, isPerCore: true)
            func sample(_ n: Int) -> MacSample {
                let use = (0..<count).map { (sin(Double(n + $0 * 9) / 7) + 1) / 2 }
                return MacSample(time: Date(timeIntervalSince1970: Double(n)), cpuSystem: use.first.map { $0 / 3 }, cpuUser: use.first.map { $0 / 2 },
                                 cores: MacCores(use, system: use.map { $0 / 3 }))
            }
            reading.samples = (0..<512).map(sample)
            reading.taken = 512
            let grid = SystemCoreGridView { CountingCore($0) }
            grid.frame = NSRect(origin: .zero, size: size)
            grid.show(reading, 1)
            let cells = grid.cells.compactMap { $0 as? CountingCore }
            XCTAssertEqual(cells.count, count)
            func asked(_ change: () -> Void) -> [Int] {
                let before = cells.map(\.asked)
                change()
                grid.layoutSubtreeIfNeeded()
                return zip(cells, before).map { $0.asked - $1 }
            }
            func next(_ n: Int) {
                reading.samples = Array(reading.samples.dropFirst()) + [sample(512 + n)]
                reading.taken += 1
                grid.show(reading, 1)
            }
            _ = asked {}
            XCTAssertEqual(asked { next(-1) }, Array(repeating: 1, count: count))
            XCTAssertEqual(asked { reading.detail.speed = FakeDetail.speed; grid.show(reading, 1) }, Array(repeating: 0, count: count), "the rest of the page")
            XCTAssertEqual(asked { cells.first?.set(.pointer(20)) }, Array(repeating: 0, count: count), "the mark is a view of its own")
            cells.first?.set(nil)
            try cost("\(count) cells", grid, next)
            if count == 14 {
                let graph = ProcessGraphView(SystemSection.cpu.series(reading), style: .large)
                graph.frame = grid.frame
                try cost("one large graph", graph) {
                    reading.samples = Array(reading.samples.dropFirst()) + [sample(600 + $0)]
                    reading.taken += 1
                    graph.show(SystemSection.cpu.series(reading))
                }
            }
        }
    }

    /// Also what it costs, for the report.
    func testTheRealReadersAnswer() {
        let speed = CPUSpeedReader(), readers = MacReaders.real()
        func cost(_ name: String, _ times: Int = 10, _ run: () -> Void) {
            let start = NetworkReader.monotonicSeconds()
            for _ in 0..<times { run() }
            print("COST \(name) \(Int((NetworkReader.monotonicSeconds() - start) * 1_000_000) / times) us each")
        }
        cost("speed, first", 1) { _ = speed.read() }
        _ = try? readers.cpu()
        usleep(1_000_000)
        cost("speed, next", 1) { print("SPEED", speed.read()) }
        usleep(1_000_000)
        cost("speed, next", 1) { _ = speed.read() }
        let cpu = try? readers.cpu()
        XCTAssertEqual(cpu?.kinds.count, cpu?.perCore.count)
        XCTAssertEqual(cpu?.perCoreSystem.count, cpu?.perCore.count)
        XCTAssertTrue(cpu.map { zip($0.perCoreSystem, $0.perCore).allSatisfy { $0 >= 0 && $0 <= $1 } } == true)
        cost("cpu") { _ = try? readers.cpu() }
        let use = Array(repeating: 0.5, count: 32)
        cost("32 cores packed", 1_000) { _ = MacCores(use, system: use) }
        let mac = FakeMac(), history = mac.history(), token = history.hold([.cores])
        mac.cores = use
        for _ in 0..<513 { mac.tick() }
        XCTAssertEqual(history.samples().samples.count, 512)
        cost("512 readings of 32 cores handed over", 100) { _ = history.samples() }
        token.release()
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let app = NSApplication.shared, saved = (ThemeRuntime.palette, app.appearance)
        defer { ThemeRuntime.palette = saved.0; app.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3138"), cacheDir: tempDir("3138-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for (name, count, slow, isSmall) in [("dark-cores", 14, 4, false), ("light-cores", 14, 4, false), ("dark-cores-small", 14, 4, true), ("dark-cores-8", 8, 4, false),
                                             ("dark-cores-32", 32, 8, true), ("dark-cores-32-usual", 32, 8, false), ("dark-cpu", 14, 4, false), ("light-cpu", 14, 4, false)] {
            store.select(id: name.hasPrefix("dark") ? "dark" : "light")
            app.appearance = NSAppearance(named: name.hasPrefix("dark") ? .darkAqua : .aqua)
            let mac = FakeMac(), detail = FakeDetail(), scale = ThemeRuntime.scale
            mac.kinds = CPUReader.kinds(count: count, performance: count - slow, efficiency: slow, eFirst: true)
            let machine = SystemMachine(chip: "Example M9 Max", cores: count, performance: count - slow, efficiency: slow, logical: count, memory: Double(16 << 30))
            let model = SystemInfoModel(history: mac.history(), machine: machine, read: { detail.read($0) }, page: "CPU", isPerCore: !name.hasSuffix("cpu"))
            let size = isSmall ? SystemInfoWindow.contentMinSize(scale: scale) : NSSize(width: 900 * scale, height: 590 * scale)
            let host = NSHostingView(rootView: SystemInfoView(model: model))
            host.frame = NSRect(origin: .zero, size: size)
            host.appearance = app.appearance
            model.start()
            for n in 0..<400 {
                mac.cores = (0..<count).map { core in
                    let wave = max(0, sin(Double(n) / (5 + Double(core % 5)) + Double(core)) + sin(Double(n) / 2.3 + Double(core * 3)) / 3)
                    return min(1, core < slow ? 0.25 + wave * 0.3 : 0.03 + wave * 0.7 / Double(1 + core % 4))
                }
                let use = mac.cores.reduce(0, +) / Double(count)
                mac.coreSystem = mac.cores.enumerated().map { $1 * (0.25 + 0.1 * Double($0 % 3)) }
                (mac.system, mac.user) = (use * 0.3, use * 0.7)
                mac.tick()
            }
            await eventually("told") { model.reading.taken == 400 && model.reading.detail.speed != nil }
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = size
            host.cacheDisplay(in: host.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-\(name).png"))
            model.stop()
        }
    }
}
