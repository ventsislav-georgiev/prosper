import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3146: the watts of the whole Mac beside those of the chip: the reader, System Stats, the answer of ctl and System
/// Information. Counters, keys and the clock are made up; one row reads this Mac and passes on one that tells nothing.
@MainActor
final class StatsPowerTests: XCTestCase {
    private let dash = "—"

    private final class Rig {
        var time = 100.0, energy: ChipEnergy? = ChipEnergy(cpu: 8, gpu: 4, ane: 0.5, dram: 1.5), reads = 0
        var keys: [String: (type: String, value: Double)] = [:]
        lazy var reader = PowerReader(chip: { self.reads += 1; return self.energy }, key: { self.keys[$0] }, now: { self.time })
        func read(after seconds: Double = 1) -> PowerSample {
            time += seconds
            return reader.read()
        }
        /// The first reading only begins to count.
        func second(_ energy: ChipEnergy?, whole: Double? = nil, adapter: Double? = nil) -> PowerSample {
            keys["PSTR"] = whole.map { (type: "flt ", value: $0) }
            keys["PDTR"] = adapter.map { (type: "flt ", value: $0) }
            self.energy = ChipEnergy()
            _ = read()
            self.energy = energy
            return read()
        }
    }
    private let working = ChipEnergy(cpu: 8, gpu: 4, ane: 0.5, dram: 1.5)

    // MARK: the reader

    func testWhatIsToldAndWhatIsNot() {
        XCTAssertEqual(Rig().second(working, whole: 40, adapter: 42),
                       PowerSample(cpuWatts: 8, gpuWatts: 4, aneWatts: 0.5, dramWatts: 1.5, wholeMacWatts: 40, adapterWatts: 42))
        let still = Rig().second(ChipEnergy(cpu: 0, gpu: 0.25, ane: 0, dram: 0), whole: 64)
        XCTAssertEqual(still, PowerSample(gpuWatts: 0.25, wholeMacWatts: 64), "an M4 Pro: only the counter of the GPU moves")
        XCTAssertTrue(still.chipWatts == nil && still.watts == 64)
        let gpu = Rig().second(ChipEnergy(cpu: 0, gpu: 3, ane: 0, dram: 0))
        XCTAssertTrue(gpu.gpuWatts == 3 && gpu.chipWatts == nil && gpu.watts == nil, "the GPU alone is no total")
        XCTAssertEqual(Rig().second(nil, whole: 64), PowerSample(wholeMacWatts: 64))
        let chip = Rig().second(working)
        XCTAssertTrue(chip.watts == 14 && chip.chipWatts == 14 && chip.wholeMacWatts == nil && chip.adapterWatts == nil)
        XCTAssertEqual(Rig().second(nil), PowerSample())
        XCTAssertTrue(PowerSample().watts == nil)
    }

    func testRestIsZeroOnlyWhereTheCountersWork() {
        let rest = Rig().second(ChipEnergy(cpu: 2, gpu: 0, ane: 0, dram: 0))
        XCTAssertEqual(rest, PowerSample(cpuWatts: 2, gpuWatts: 0, aneWatts: 0), "but the memory never rests")
        XCTAssertEqual(rest.chipWatts, 2)
        XCTAssertEqual(Rig().second(ChipEnergy(cpu: 2, gpu: 1)), PowerSample(cpuWatts: 2, gpuWatts: 1), "a counter that is not there")
        let rig = Rig()
        XCTAssertTrue(rig.second(ChipEnergy(cpu: 0, gpu: 0, ane: 0, dram: 0)).gpuWatts == nil, "nothing ever moved")
        rig.energy = ChipEnergy(cpu: 0, gpu: 2, ane: 0, dram: 0)
        XCTAssertEqual(rig.read().gpuWatts, 2)
        rig.energy = ChipEnergy(cpu: 0, gpu: 0, ane: 0, dram: 0)
        XCTAssertEqual(rig.read(), PowerSample(gpuWatts: 0), "it works, so it rests")
        XCTAssertEqual(Rig().second(ChipEnergy(cpu: -5, gpu: -1, ane: .nan, dram: .infinity)), PowerSample(), "counters that began anew")
    }

    func testTheFirstReadingAndTheTimeBetweenTwo() {
        let rig = Rig()
        rig.keys["PSTR"] = (type: "flt ", value: 40)
        XCTAssertEqual(rig.read(), PowerSample(wholeMacWatts: 40), "no rate yet, but the whole Mac")
        XCTAssertEqual(rig.read(after: 2).cpuWatts, 4, "8 J in 2 s")
        rig.keys["PSTR"] = (type: "flt ", value: 50)
        let soon = rig.read(after: 0.05)
        XCTAssertTrue(soon.cpuWatts == 4 && soon.wholeMacWatts == 50 && rig.reads == 2, "a popup right after a tick")
        rig.energy = nil
        XCTAssertEqual(rig.read(), PowerSample(wholeMacWatts: 50), "a reading that failed")
        rig.energy = ChipEnergy(cpu: 8)
        XCTAssertEqual(rig.read(after: 0.95).cpuWatts ?? 0, 4, accuracy: 0.0001, "the counters went on: 8 J in the 2 s since the last good one")
        XCTAssertTrue(rig.read(after: -50).cpuWatts == nil, "a clock that went back")
        XCTAssertEqual(rig.read().cpuWatts, 8)
    }

    func testOnlyASaneNumberIsTheWholeMac() {
        for (type, value) in [("flt ", .nan), ("flt ", -3), ("flt ", 0), ("flt ", 5_000), ("flt ", .infinity), ("ui16", 60)] as [(String, Double)] {
            let rig = Rig()
            for key in ["PSTR", "PDTR"] { rig.keys[key] = (type: type, value: value) }
            XCTAssertEqual(rig.read(), PowerSample(), "\(type) \(value)")
        }
        XCTAssertEqual(Rig().second(nil, whole: 1_000).wholeMacWatts, 1_000)
        let rig = Rig()
        XCTAssertEqual(rig.second(nil, whole: 40, adapter: 42).adapterWatts, 42)
        rig.keys["PDTR"] = (type: "flt ", value: 0)
        let unplugged = rig.read()
        XCTAssertTrue(unplugged.adapterWatts == nil && unplugged.wholeMacWatts == 40)
        XCTAssertFalse(PowerRows.details(unplugged).contains { $0.name == "From the adapter" })
    }

    func testTheWholeIsNeverLessThanItsParts() {
        XCTAssertEqual(Rig().second(working, whole: 10).wholeMacWatts, 14)
    }

    /// `SMC` closes its connection when it goes; the reader is all that holds it.
    func testTheConnectionGoesWithTheReader() {
        final class Connection {}
        weak var gone: Connection?
        var reader: PowerReader?
        autoreleasepool {
            let connection = Connection()
            gone = connection
            reader = PowerReader(chip: { nil }, key: { _ in withExtendedLifetime(connection) { (type: "flt ", value: 40) } }, now: { 1 })
        }
        XCTAssertEqual(reader?.read().wholeMacWatts, 40)
        XCTAssertTrue(gone != nil)
        reader = nil
        XCTAssertTrue(gone == nil)
    }

    func testTheRealReaderIsSaneOrSaysNothing() async throws {
        let reader = PowerReader()
        let first = reader.read()
        XCTAssertTrue(first.cpuWatts == nil && first.gpuWatts == nil && first.aneWatts == nil && first.dramWatts == nil)
        try await Task.sleep(for: .milliseconds(400))
        let now = reader.read()
        for watts in [now.cpuWatts, now.gpuWatts, now.aneWatts, now.dramWatts, now.wholeMacWatts, now.adapterWatts].compactMap({ $0 }) {
            XCTAssertTrue(watts.isFinite && watts >= 0 && watts <= 1_000, "\(watts)")
        }
        XCTAssertTrue(PowerReader(whole: false).read() == PowerSample())
        print("REAL \(now)")
    }

    // MARK: the channels

    private func group(_ names: [Any]) -> CFMutableDictionary {
        let channels = names.enumerated().map { ["DriverID": $0.offset, "LegendChannel": [$0.offset, 1, $0.element]] as NSDictionary }
        return NSMutableDictionary(dictionary: ["QueryOpts": 0, "IOReportChannels": channels]) as CFMutableDictionary
    }
    private func names(_ group: CFMutableDictionary) -> [String] {
        ((group as NSMutableDictionary)["IOReportChannels"] as? [NSDictionary] ?? []).compactMap { ($0["LegendChannel"] as? [Any])?.last as? String }
    }

    func testOnlyTheUsedChannelsAreAskedFor() {
        let used = ["CPU Energy", "GPU Energy", "ANE", "DRAM"], other = (0..<273).map { "EACC_CPU\($0)" }
        let every: [String] = Array(other.prefix(100)) + used + ["CPU Energy"] + Array(other.suffix(173)), all = group(every)
        XCTAssertEqual(names(all).count, 278)
        let few = IOReportKit.onlyUsed(all)
        XCTAssertEqual(names(few), used + ["CPU Energy"], "an Ultra has a name twice, and both count")
        XCTAssertEqual((few as NSMutableDictionary)["QueryOpts"] as? Int, 0, "the rest of it stays")
        XCTAssertEqual(names(all).count, 278)
        XCTAssertEqual(names(IOReportKit.onlyUsed(group(["ANE Energy", "DRAM Energy", "GPU", "DRAM0"]))), ["ANE Energy", "DRAM Energy"])
    }

    func testAListOfAnotherShapeStaysAsItIs() {
        XCTAssertEqual(names(IOReportKit.onlyUsed(group(["EACC_CPU0", "GPU"]))).count, 2, "none of the used")
        XCTAssertEqual(names(IOReportKit.onlyUsed(group([]))), [])
        for value in ["text", ["CPU Energy"], [["LegendChannel": "CPU Energy"]], [["LegendChannel": ["CPU Energy"]]], [["Name": "CPU Energy"]]] as [Any] {
            let odd = NSMutableDictionary(dictionary: ["IOReportChannels": value])
            XCTAssertEqual(IOReportKit.onlyUsed(odd as CFMutableDictionary) as NSMutableDictionary, odd)
        }
        XCTAssertEqual((IOReportKit.onlyUsed(NSMutableDictionary() as CFMutableDictionary) as NSMutableDictionary).count, 0)
    }

    // MARK: System Stats

    private func snapshot(_ power: PowerSample?) -> StatsSnapshot {
        var snapshot = StatsSnapshot()
        snapshot.power = power
        return snapshot
    }
    private let whole = PowerSample(gpuWatts: 0.4, wholeMacWatts: 64.2, adapterWatts: 65.1), chip = PowerSample(cpuWatts: 8, gpuWatts: 4, aneWatts: 0.5)

    func testTheMenuBarSaysTheWholeMacElseTheChipElseNothing() {
        func text(_ power: PowerSample?) -> String { StatsModule.power.primaryText(snapshot(power), showUnit: true) }
        XCTAssertEqual([whole, chip, PowerSample(gpuWatts: 3), PowerSample(), nil].map(text), ["64.2W", "12.5W", dash, dash, dash])
        XCTAssertEqual([9.9, 99.94, 99.96, 123.4].map { text(PowerSample(wholeMacWatts: $0)) }, ["9.9W", "99.9W", "100W", "123W"])
    }

    func testTheChartNeverMixesTheTwo() {
        var had = false
        XCTAssertEqual(StatsPoller.charted(chip, &had), 12.5)
        XCTAssertTrue(StatsPoller.charted(PowerSample(gpuWatts: 3), &had) == nil && !had)
        XCTAssertEqual(StatsPoller.charted(whole, &had), 64.2)
        XCTAssertTrue(StatsPoller.charted(chip, &had) == nil, "one reading without the whole Mac")
        XCTAssertEqual(StatsPoller.charted(whole, &had), 64.2)
    }

    func testThePopupSaysWhatIsTold() {
        func rows(_ power: PowerSample) -> [String] { PowerRows.details(power).map { "\($0.name) \($0.value)" } }
        XCTAssertEqual(rows(whole), ["Whole Mac 64.2W", "From the adapter 65.1W", "GPU 0.4W"])
        XCTAssertTrue(PowerRows.details(whole).contains { $0.tip.contains("about a second later") }, "#3143")
        XCTAssertEqual(rows(chip), ["CPU 8.0W", "GPU 4.0W", "Neural engine 0.5W", "Chip 12.5W"])
        XCTAssertEqual(rows(PowerSample(cpuWatts: 8, gpuWatts: 4, aneWatts: 0, dramWatts: 1.5, wholeMacWatts: 123.4)),
                       ["Whole Mac 123.4W", "CPU 8.0W", "GPU 4.0W", "Neural engine 0.0W", "Memory 1.5W", "Chip 13.5W"])
        XCTAssertEqual(rows(PowerSample()), [])
        XCTAssertEqual([whole, chip, PowerSample(gpuWatts: 3), nil].map { PowerRows.headline($0) }.map { "\($0.name) \($0.value)" }, ["Whole Mac 64.2W", "Chip 12.5W", " \(dash)", " \(dash)"])
        XCTAssertTrue((PowerRows.details(PowerSample(cpuWatts: 1, gpuWatts: 1, aneWatts: 1, dramWatts: 1, wholeMacWatts: 9, adapterWatts: 9))
            + [PowerRows.headline(whole), PowerRows.headline(chip), PowerRows.headline(nil)]).allSatisfy { $0.tip.count > 10 })
        XCTAssertEqual([chip, PowerSample(aneWatts: 80), PowerSample(aneWatts: 0), whole, nil].map(PowerRows.neuralUse), [0.0625, 1, nil, nil, nil])
    }

    func testTheWidthsHold() {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            func width(_ power: PowerSample?, popup: Bool) -> CGFloat {
                let store = StatsStore(style: .default)
                store.snapshot = snapshot(power)
                store.snapshot.histories = ["power": [9, 40, 20]]
                return popup ? NSHostingView(rootView: StatsPopupView(module: .power, store: store)).fittingSize.width
                    : NSHostingView(rootView: StatsMenuWidget(module: .power, store: store)).fittingSize.width
            }
            let all = PowerSample(cpuWatts: 100, gpuWatts: 99.9, aneWatts: 20, dramWatts: 20, wholeMacWatts: 288.8, adapterWatts: 299.9)
            XCTAssertEqual(width(all, popup: true), width(nil, popup: true), "\(size)")
            XCTAssertGreaterThan(width(nil, popup: false), 10)
            for watts in [9.9, 123.4] { XCTAssertEqual(width(PowerSample(wholeMacWatts: watts), popup: false), width(nil, popup: false), "\(watts) at \(size)") }
        }
    }

    // MARK: ctl

    func testTheAnswerOfCtl() {
        let saved = ControlInfo.snapshot
        defer { ControlInfo.snapshot = saved }
        func power(_ power: PowerSample) -> ControlJSON? {
            let now = snapshot(power)
            ControlInfo.snapshot = { now }
            guard case .object(let all) = ControlInfo.stats() else { return nil }
            return all["power"]
        }
        XCTAssertEqual(power(whole), .object(["totalWatts": .number(64.2), "wholeMacWatts": .number(64.2)]))
        XCTAssertEqual(power(chip), .object(["totalWatts": .number(12.5), "chipWatts": .number(12.5)]))
        XCTAssertEqual(power(PowerSample(cpuWatts: 8, gpuWatts: 4, wholeMacWatts: 40)),
                       .object(["totalWatts": .number(40), "chipWatts": .number(12), "wholeMacWatts": .number(40)]))
        XCTAssertEqual(power(PowerSample(gpuWatts: 3)), .object(["totalWatts": .null]), "not told is not 0")
    }

    // MARK: System Information

    private func reading(_ power: PowerSample, ticks: Int = 3) -> SystemReading {
        let mac = FakeMac(), history = mac.history(), token = history.hold([.power])
        defer { token.release() }
        (mac.hasPower, mac.power) = (true, power)
        for _ in 0..<ticks { mac.tick() }
        return reading(history)
    }
    private func reading(_ history: MacHistory) -> SystemReading {
        var reading = SystemReading(machine: FakeMac.machine)
        reading.take(history.samples(), nil)
        return reading
    }
    private func rows(_ reading: SystemReading) -> [String] { SystemFigures.power(reading).flatMap(\.rows).map { "\($0.name) \($0.value)" } }
    private let everything = FakeMac.power(8, 4.2, 0.5, 1.5, whole: 41.2, adapter: 43)

    func testTheSectionWithTheWholeMac() {
        let mine = reading(whole)
        XCTAssertEqual(rows(mine), ["Whole Mac 64.2 W", "From the adapter 65.1 W", "GPU 0.4 W", "Other parts Not told by this Mac", "Of Whole Mac",
                                    "Average 64.2 W", "Highest 64.2 W", "Energy used 36 mWh"])
        XCTAssertEqual(rows(reading(PowerSample(wholeMacWatts: 20))).prefix(2), ["Whole Mac 20.0 W", "Its parts Not told by this Mac"])
        XCTAssertEqual(rows(reading(everything)).prefix(7), ["Whole Mac 41.2 W", "From the adapter 43.0 W", "CPU 8.0 W", "GPU 4.2 W", "Neural engine 0.5 W",
                                                            "Memory 1.5 W", "Of Whole Mac"])
        XCTAssertEqual(SystemSection.power.values(mine), ["64.2 W"])
        XCTAssertEqual(SystemBigValues.power(mine).map { "\($0.name) \($0.value)" }, ["Whole Mac 64.2 W", "Highest 64.2 W"])
        XCTAssertEqual(mine.powerLegend.map(\.name), ["Whole Mac", "GPU"])
        XCTAssertEqual(reading(everything).powerLegend.map(\.name), ["Whole Mac", "CPU", "GPU", "Neural engine", "Memory"])
        XCTAssertEqual(Set([whole, everything, chip].map { SystemPowerText.side(reading($0)) }).count, 3)
        for one in [whole, everything, chip].map({ reading($0) }) { XCTAssertTrue(SystemFigures.power(one).flatMap(\.rows).allSatisfy { $0.tip.count > 10 }) }
    }

    func testTheFirstReadingABreakAndOneThatFailed() {
        let mac = FakeMac(), history = mac.history(), token = history.hold([.power])
        (mac.hasPower, mac.power) = (true, everything)
        mac.tick()
        var now = reading(history)
        XCTAssertTrue(now.hasPower && now.newest?.powerWhole == 41.2 && now.newest?.powerTotal == nil && now.newest?.powerCPU == nil)
        XCTAssertFalse(rows(now).contains { $0.hasSuffix("Not told by this Mac") }, "it does not know yet")
        mac.tick()
        XCTAssertTrue(history.samples().samples.last?.powerTotal == 14.2)
        mac.tick(after: 60)
        now = reading(history)
        XCTAssertTrue(now.newest?.powerWhole == 41.2 && now.newest?.powerTotal == nil, "an average of a minute away is not now")
        XCTAssertTrue(rows(now).contains("CPU \(ProcessCellContent.dash)") && !rows(now).contains { $0.hasSuffix("Not told by this Mac") }, "its rows stay")
        XCTAssertTrue(now.powerGraph.lines(now.samples.count - 1).contains { $0.text == "Whole Mac 41.2 W" })
        // The key fails once: a gap, not the chip alone.
        mac.power = FakeMac.power(8, 4.2, 0.5, 1.5)
        mac.tick()
        now = reading(history)
        XCTAssertEqual(SystemSection.power.values(now), [ProcessCellContent.dash])
        XCTAssertEqual(now.powerGraph.lines(now.samples.count - 1).first?.text, "No reading")
        token.release()
    }

    func testNothingToldIsNoSection() {
        for power in [PowerSample(), PowerSample(gpuWatts: 3), PowerSample(adapterWatts: 60)] { XCTAssertFalse(reading(power).hasPower, "\(power)") }
        for power in [whole, chip, everything, PowerSample(wholeMacWatts: 5)] { XCTAssertTrue(reading(power).hasPower, "\(power)") }
    }

    /// 100 s at 36 W and, after an hour away, 100 s more.
    func testTheEnergyOfTheWholeMac() {
        let mac = FakeMac(), history = mac.history(), token = history.hold([.power])
        (mac.hasPower, mac.power) = (true, PowerSample(cpuWatts: 1, wholeMacWatts: 36))
        for _ in 0...100 { mac.tick() }
        mac.tick(after: 3_600)
        for _ in 0..<100 { mac.tick() }
        XCTAssertEqual(rows(reading(history)).suffix(4), ["Of Whole Mac", "Average 36.0 W", "Highest 36.0 W", "Energy used 2.0 Wh"])
        token.release()
    }

    func testTheHighestInTheGraphAndUnderItAreOneNumber() throws {
        for (kind, all) in [("whole", 30.0), ("chip", nil)] as [(String, Double?)] {
            let mac = FakeMac(), history = mac.history(), token = history.hold([.power])
            mac.hasPower = true
            for wave in [1, 5, 9, 4, 2] as [Double] {
                mac.power = FakeMac.power(wave, 2, 0.3, 1.1, whole: all.map { $0 + wave })
                mac.tick()
            }
            let now = reading(history), wanted = kind == "whole" ? 39 : 12.4
            let drawn = try XCTUnwrap(now.powerGraph.plot(CGSize(width: 200, height: 100)).highest)
            XCTAssertEqual(drawn.value, wanted, accuracy: 0.0001, kind)
            XCTAssertEqual(now.powerGraph.upper(at: drawn), kind == "whole" ? .wholeMac : .chipMemory)
            let text = ProcessGraphUnit.watts.text(drawn.value)
            XCTAssertEqual(SystemBigValues.power(now).last?.value, text, kind)
            XCTAssertTrue(rows(now).contains("Highest \(text)"), kind)
            token.release()
        }
    }

    func testTheLineAroundThePartsAndTheRoomBetween() throws {
        let data = reading(everything).powerGraph, plot = data.plot(CGSize(width: 200, height: 101)), last = data.samples.count - 1
        XCTAssertEqual(plot.top, 50)
        XCTAssertEqual(plot.outline.map { $0.flatMap { $0 }.count }, 3, "from the first reading on")
        XCTAssertEqual(plot.runs.flatMap { $0 }.count, 2, "the parts from the second on")
        XCTAssertEqual(try XCTUnwrap(plot.outline(last)).total, 1 + 100 * (1 - 41.2 / 50), accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(plot.point(last)).total, 1 + 100 * (1 - 14.2 / 50), accuracy: 0.001)
        func texts(_ power: PowerSample) -> [String] {
            let data = reading(power).powerGraph
            return data.lines(data.samples.count - 1).map(\.text).filter { $0.hasSuffix("W") }
        }
        XCTAssertEqual(texts(everything), ["Whole Mac 41.2 W", "Everything else 27.0 W", "Memory 1.5 W", "Neural engine 0.5 W", "GPU 4.2 W", "CPU 8.0 W"])
        XCTAssertEqual(texts(whole), ["Whole Mac 64.2 W", "Everything else 63.8 W", "GPU 0.4 W"])
        XCTAssertEqual(texts(PowerSample(wholeMacWatts: 20)), ["Whole Mac 20.0 W"])
        XCTAssertEqual(texts(FakeMac.power(8, 4, 0.5, whole: 10)), ["Whole Mac 12.5 W", "Neural engine 0.5 W", "GPU 4.0 W", "CPU 8.0 W"], "the parts are more than the whole")
        // Drawn: the parts, the quiet room above them, nothing above the line.
        let view = ProcessGraphView(data, style: .small)
        view.frame = NSRect(x: 0, y: 0, width: 20, height: 101)
        let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        let part = CGFloat(picture.pixelsHigh) / 101
        let clear: [CGFloat] = [95, 45, 8].map { (line: CGFloat) -> CGFloat in
            picture.colorAt(x: picture.pixelsWide - 2, y: Int(line * part))?.alphaComponent ?? 0
        }
        XCTAssertTrue(clear[0] > clear[1] && clear[1] > 0.02 && clear[2] == 0, "\(clear)")
        let spoken = view.accessibilityValue() as? String ?? ""
        XCTAssertTrue(spoken.hasPrefix("Whole Mac 41.2 W, Everything else 27.0 W") && spoken.contains("highest 41.2 W"), spoken)
    }

    /// The popup for a person, only with PROSPER_RENDER_DIR.
    func testPictureOfThePopup() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let store = StatsStore(style: .default)
        store.snapshot = snapshot(PowerSample(gpuWatts: 0.4, wholeMacWatts: 41.2, adapterWatts: 42.6))
        let wave: [Double] = (0..<120).map { (place: Int) -> Double in
            let time = Double(place), slow: Double = 9 * sin(time / 9), quick: Double = 5 * sin(time / 2.7)
            return 34 + slow + quick
        }
        store.snapshot.histories = ["power": wave]
        let host = NSHostingView(rootView: StatsPopupView(module: .power, store: store).environment(\.colorScheme, .dark))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let size = host.frame.size
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = size
        host.cacheDisplay(in: host.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-dark-stats-popup.png"))
    }
}
