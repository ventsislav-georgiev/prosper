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
        XCTAssertTrue(last?.cores?[12] == nil && last?.cores?[-1] == nil)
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
        token.release()
    }

    func testAnotherNumberOfCoresBreaksTheLines() async {
        let r = rig()
        r.system.open()
        await r.tick(3)
        XCTAssertEqual(r.grid?.cells.count, 12)
        XCTAssertEqual(r.grid?.cells.first?.data.samples.last?.first ?? -1, 0.2, accuracy: 0.001, "P1 is the fifth of the list")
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
            XCTAssertEqual(cell.data.samples.last?.first, sample?[cell.core.place])
            XCTAssertTrue(cell.lines.joined(separator: " ").contains(SystemText.text(use, .percent)), "\(cell.core.short): \(cell.lines)")
            XCTAssertEqual(cell.data.newest, r.model?.reading.taken)
            XCTAssertEqual(cell.data.scale, .fixed(1))
            XCTAssertTrue(cell.data.second == nil)
            XCTAssertEqual(cell.accessibilityLabel(), cell.core.name)
            XCTAssertTrue((cell.accessibilityValue() as? String ?? "").hasPrefix("Use \(SystemText.text(use, .percent))"))
        }
        r.mac.fails = true
        await r.tick()
        XCTAssertTrue(r.grid?.cells.allSatisfy { $0.lines.last?.hasSuffix(ProcessCellContent.dash) == true } == true, "a gap is no 0")
    }

    func testTheHoverTextHasUseTimeCoreAndKind() async throws {
        let r = rig()
        r.system.open()
        await r.tick(3)
        let grid = try XCTUnwrap(r.grid), cell = try XCTUnwrap(grid.cells.first), second = try XCTUnwrap(grid.cells.dropFirst().first)
        XCTAssertTrue(grid.plate.isHidden)
        let time = ProcessGraphData.clock.string(from: try XCTUnwrap(r.model?.reading.newest?.time))
        cell.set(.pointer(cell.bounds.width - 1))
        XCTAssertEqual(grid.plate.lines.map(\.text), ["Use 20.0%", time, "Core 1, performance"])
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
        try await press(48, "\t")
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
        for _ in 0..<2 { try await press(48, "\t") }
        XCTAssertEqual(r.focus, "switch")
        XCTAssertEqual(r.grid?.plate.isHidden, true, "the mark went with the keys")
        try await press(48, "\u{19}", .shift)
        XCTAssertEqual(r.focus, "E4")
        try await press(1, "s")
        XCTAssertTrue(r.grid == nil)
        XCTAssertEqual(r.focus, "CPU", "the cell is gone, the keys are not")
        try await press(1, "s")
        XCTAssertEqual(r.focus, "CPU")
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
        XCTAssertEqual([clock.made, clock.reads], [1, 4])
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
                return MacSample(time: Date(timeIntervalSince1970: Double(n)), cpuSystem: use.first.map { $0 / 3 }, cpuUser: use.first.map { $0 / 2 }, cores: MacCores(use))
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
        cost("cpu") { _ = try? readers.cpu() }
        let use = Array(repeating: 0.5, count: 32)
        cost("32 cores packed", 1_000) { _ = MacCores(use) }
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
