import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3142: the power of the chip and the battery: the history, the two sections and their pages. No window is shown, all
/// numbers are made up; one row reads this Mac and also passes on one without a battery.
@MainActor
final class SystemInfoPowerTests: XCTestCase {
    private static let parts: Set<MacPart> = [.power, .battery]
    private let dash = ProcessCellContent.dash

    private func mac(power: Bool = true, battery: Bool = true) -> FakeMac {
        let mac = FakeMac()
        (mac.hasPower, mac.hasBattery) = (power, battery)
        return mac
    }
    private func reading(_ history: MacHistory) -> SystemReading {
        var reading = SystemReading(machine: FakeMac.machine)
        reading.take(history.samples(), nil)
        return reading
    }
    private func reading(_ mac: FakeMac, ticks: Int = 2) -> SystemReading {
        let history = mac.history(), token = history.hold(Self.parts)
        for _ in 0..<ticks { mac.tick() }
        defer { token.release() }
        return reading(history)
    }
    private func model(_ mac: FakeMac, page: String = "") -> SystemInfoModel {
        SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail() }, page: page)
    }
    private func names(_ model: SystemInfoModel) -> [String] { model.shown.map(\.name) }
    private func values(_ groups: [SystemFigures]) -> [String] { groups.flatMap(\.rows).map { "\($0.name) \($0.value)" } }

    // MARK: the history

    func testNothingIsReadWhileNobodyAsksAndTheBatteryAtEachTenthTick() {
        let mac = mac(), history = mac.history(), main = history.hold([.network, .gpu])
        for _ in 0..<12 { mac.tick() }
        XCTAssertEqual([mac.powerReads, mac.batteryReads], [0, 0], "the main window")
        XCTAssertTrue(history.samples().latest.hasPower == nil && history.samples().latest.hasBattery == nil)
        let system = history.hold(Self.parts)
        for _ in 0..<10 { mac.tick() }
        XCTAssertEqual([mac.powerReads, mac.batteryReads], [10, 1])
        XCTAssertEqual(history.samples().samples.suffix(10).compactMap(\.charge).count, 10, "the line goes on between two readings")
        mac.tick()
        XCTAssertEqual([mac.powerReads, mac.batteryReads], [11, 2])
        system.release()
        mac.tick()
        XCTAssertEqual([mac.powerReads, mac.batteryReads], [11, 2])
        let now = history.samples(), last = now.samples.last
        XCTAssertTrue(last?.powerTotal == nil && last?.charge == nil && last?.batteryWatts == nil && last?.cpuUser != nil, "a gap, no 0")
        XCTAssertTrue(now.latest.power == nil && now.latest.battery == nil && now.latest.hasPower == true && now.latest.hasBattery == true)
        let again = history.hold(Self.parts)
        mac.tick()
        XCTAssertEqual(mac.batteryReads, 3, "at once, not at the next tenth")
        again.release()
        main.release()
    }

    /// The reader answers 0 W at first, and after a break with the average over all of it.
    func testTheFirstPowerAndOneOverABreakAreGaps() {
        let mac = mac(), history = mac.history(), token = history.hold(Self.parts)
        func total() -> Double? { history.samples().samples.last?.powerTotal }
        let usual = mac.power
        mac.power = FakeMac.power(0, 0, 0)
        mac.tick()
        XCTAssertTrue(total() == nil && history.samples().latest.power == nil && history.samples().latest.hasPower == nil, "it says nothing yet")
        mac.power = usual
        mac.tick()
        XCTAssertEqual(total(), 14.2)
        XCTAssertEqual(history.samples().latest.power, usual)
        let reads = mac.batteryReads
        mac.tick(after: 60)
        XCTAssertTrue(total() == nil && history.samples().latest.power == nil, "the average of a minute away")
        XCTAssertEqual(mac.batteryReads, reads + 1, "the battery is read anew")
        XCTAssertEqual(history.samples().samples.last?.charge, 0.84)
        mac.tick()
        XCTAssertEqual(total(), 14.2)
        // The window was covered for longer than that, while the main window read on.
        let main = history.hold()
        token.release()
        for _ in 0..<8 { mac.tick() }
        let back = history.hold(Self.parts)
        mac.tick()
        XCTAssertTrue(total() == nil)
        mac.tick()
        XCTAssertEqual(total(), 14.2)
        back.release()
        main.release()
    }

    func testWhatIsNoNumberIsAGap() {
        let mac = mac(), history = mac.history(), token = history.hold(Self.parts)
        func last() -> MacSample? { history.samples().samples.last }
        mac.tick()
        mac.tick()
        mac.power = PowerSample(cpuWatts: .nan, gpuWatts: -1, aneWatts: .infinity)
        mac.tick()
        XCTAssertTrue(history.samples().latest.hasPower == true, "it gave some before")
        mac.tick()
        XCTAssertTrue(last()?.powerCPU == nil && last()?.powerGPU == nil && last()?.powerANE == nil && last()?.powerTotal == nil)
        mac.power = PowerSample(cpuWatts: 3, gpuWatts: -1, aneWatts: 0, wholeMacWatts: .nan)
        mac.tick()
        XCTAssertTrue(last()?.powerCPU == 3 && last()?.powerGPU == nil && last()?.powerANE == 0 && last()?.powerTotal == 3 && last()?.powerWhole == nil)
        XCTAssertTrue(SystemText.text(last()?.powerWhole, .watts) == dash && SystemPowerText.signed(.nan, "%.1f") == dash)

        func battery(_ charge: Double, volts: Double, amps: Double) -> MacSample? {
            mac.battery = BatterySample(charge: charge, isCharging: false, isPluggedIn: false, timeToEmpty: -1, timeToFull: -1, cycleCount: 0, health: .nan,
                                        powerWatts: 0, temperature: .nan, voltage: volts, amperage: amps, maxCapacity: 5_000)
            mac.tick(after: 60)     // read at once
            return last()
        }
        XCTAssertTrue(battery(.nan, volts: .nan, amps: .nan)?.charge == nil && last()?.batteryWatts == nil, "the reader's 0 W is not known")
        XCTAssertTrue(battery(1.2, volts: 12, amps: .nan)?.charge == nil && last()?.batteryWatts == nil)
        XCTAssertTrue(battery(0, volts: 12, amps: 0)?.charge == 0 && last()?.batteryWatts == 0)
        token.release()
    }

    func testReleasedWhileAReadingIsOut() {
        let mac = mac(), history = mac.history()
        var token: MacHistory.Token? = history.hold(Self.parts)
        mac.tick()
        mac.during = { token?.release() }
        mac.tick()
        mac.during = nil
        XCTAssertEqual(history.samples().taken, 1, "nothing of it is kept")
        XCTAssertTrue(history.samples().latest.hasPower == nil)
        token = history.hold(Self.parts)
        mac.tick()
        XCTAssertTrue(history.samples().samples.last?.powerTotal == nil, "nor compared with")
        token?.release()
    }

    func testTheSizeInTheCommentIsRight() {
        XCTAssertEqual(MemoryLayout<MacSample>.stride, 376)
        XCTAssertEqual(MemoryLayout<MacSample>.stride * MacHistory.length / 1_000, 192)
    }

    // MARK: the sections

    func testASectionIsThereOnlyOnAMacThatHasIt() async {
        let first = ["CPU", "Memory", "Disk", "Network", "GPU"]
        for (power, battery) in [(true, true), (true, false), (false, true), (false, false)] {
            let mac = mac(power: power, battery: battery), model = model(mac)
            XCTAssertEqual(names(model), first + ["Power", "Temperatures", "Battery"], "not known yet")
            model.start()
            mac.tick()
            await eventually("told") { model.reading.taken == 1 }
            XCTAssertEqual(names(model), first + (power ? ["Power"] : []) + (battery ? ["Battery"] : []))
            mac.tick()
            await eventually("told") { model.reading.taken == 2 }
            XCTAssertEqual(names(model), first + (power ? ["Power"] : []) + (battery ? ["Battery"] : []))
            mac.fails = true
            mac.tick(after: 60)
            await eventually("told") { model.reading.taken == 4 }
            XCTAssertEqual(names(model), first + (power ? ["Power"] : []) + (battery ? ["Battery"] : []), "one failure is a gap")
            model.stop()
        }
        // A chip whose processor only ever says 0 W while its GPU says some, and a UPS beside a Mac without a battery.
        let mac = mac(), quiet = model(mac)
        mac.power = FakeMac.power(0, 0.01, 0)
        mac.battery = BatterySample(charge: 1, isCharging: false, isPluggedIn: true, timeToEmpty: -1, timeToFull: -1, cycleCount: 0, health: .nan,
                                    powerWatts: 0, temperature: .nan)
        quiet.start()
        mac.tick()
        mac.tick()
        await eventually("told") { quiet.reading.taken == 2 }
        XCTAssertEqual(names(quiet), first)
        for _ in 0..<5 { mac.tick() }
        XCTAssertEqual(mac.powerReads, 2, "it is not asked on and on")
        mac.power = FakeMac.power(8, 4, 0)
        mac.tick(after: 60)
        mac.tick()
        XCTAssertEqual(mac.powerReads, 4, "but anew after a break")
        await eventually("told") { quiet.reading.hasPower }
        quiet.stop()
    }

    func testAnOpenPageSaysThatTheMacHasNone() async {
        for (page, power, battery) in [("Power", false, true), ("Battery", true, false)] {
            let mac = mac(power: power, battery: battery), model = model(mac, page: page)
            model.start()
            mac.tick()
            await eventually("told") { model.reading.taken == 1 }
            XCTAssertEqual(model.page, page)
            XCTAssertTrue(names(model).contains(page))
            XCTAssertEqual([model.reading.hasPower, model.reading.hasBattery], [power, battery])
            model.turn(to: nil)
            XCTAssertFalse(names(model).contains(page))
            model.stop()
        }
        XCTAssertTrue(model(mac(), page: "from-the-future").page == nil, "a stored name that is no section is the summary")
        XCTAssertEqual(model(mac(), page: "Battery").page, "Battery")
    }

    // MARK: numbers

    func testTheValuesOfPower() {
        let reading = reading(mac())
        XCTAssertEqual(SystemSection.power.values(reading), ["14.2 W"])
        XCTAssertEqual(SystemBigValues.power(reading).map { "\($0.name) \($0.value)" }, ["All of the chip 14.2 W", "Highest 14.2 W"])
        XCTAssertEqual(values(SystemFigures.power(reading)), ["CPU 8.0 W", "GPU 4.2 W", "Neural engine 0.5 W", "Memory 1.5 W", "All of the chip 14.2 W", "Of All of the chip",
                                                              "Average 14.2 W", "Highest 14.2 W", "Energy used 4 mWh"])
        let mac = mac()
        mac.power = FakeMac.power(8, 4.2, 0.5)
        XCTAssertFalse(values(SystemFigures.power(self.reading(mac))).contains { $0.hasPrefix("Memory") }, "a chip that does not tell it")
        let none = SystemReading()
        XCTAssertEqual(Set(SystemFigures.power(none).flatMap(\.rows).map(\.value)), [dash, SystemPowerText.all])
        XCTAssertEqual(SystemFigures.power(none).last?.title, "Since the start")
        XCTAssertEqual(SystemBigValues.power(none).map(\.value), [dash, dash])
        XCTAssertTrue(SystemPowerText.allTip.contains("a meter at the plug shows more"))
    }

    func testTheValuesOfTheBattery() {
        let mac = mac(), us = Locale(identifier: "en_US"), german = Locale(identifier: "de_DE")
        let own = reading(mac)
        XCTAssertEqual(SystemSection.battery.values(own), ["84%", "3:12 left"])
        XCTAssertEqual(SystemBigValues.battery(own).map(\.value), ["84%", "3:12 left"])
        XCTAssertEqual(values(SystemFigures.battery(own, locale: us)), [
            "Power -15.0 W", "Voltage 12.00 V", "Current -1.25 A", "Temperature \(StatsFormat.tempDetail(30.46))",
            "Health 91%", "Cycles 1,123", "Full charge 6,068 mAh", "As designed 6,669 mAh", "Power Not connected"])
        XCTAssertTrue(values(SystemFigures.battery(own, locale: german)).contains("Full charge 6.068 mAh"))
        XCTAssertEqual(SystemBatteryPage.side(own.latest.battery), "On battery")
        XCTAssertEqual(SystemBatteryPage.graphs(own).watts.corner, "-15.0 W")

        let none = SystemReading()
        XCTAssertEqual(Set(SystemFigures.battery(none).flatMap(\.rows).map(\.value)), [dash])
        XCTAssertEqual(SystemBigValues.battery(none).map(\.value), [dash, dash])
        mac.battery = BatterySample(charge: 0.5, isCharging: false, isPluggedIn: true, timeToEmpty: 0, timeToFull: 0, cycleCount: 0, health: .nan,
                                    powerWatts: 0, temperature: .nan, voltage: 12)
        XCTAssertEqual(values(SystemFigures.battery(reading(mac))), [
            "Power \(dash)", "Voltage 12.00 V", "Current \(dash)", "Temperature \(dash)", "Health \(dash)", "Cycles \(dash)", "Full charge \(dash)",
            "As designed \(dash)", "Power Connected"])
        XCTAssertEqual(SystemPowerText.signed(-0.04, "%.1f W"), "0.0 W")
        XCTAssertEqual(SystemPowerText.signed(-0.06, "%.1f W"), "-0.1 W")
    }

    func testTheTimeInWords() {
        func text(_ charge: Double = 0.5, _ watts: Double = 0, _ isPluggedIn: Bool = false, left: Int = -1, full: Int = -1) -> String {
            SystemPowerText.state(FakeMac.battery(charge, watts: watts, isPluggedIn: isPluggedIn, left: left, full: full))
        }
        XCTAssertEqual(text(left: 192), "3:12 left")
        XCTAssertEqual(text(left: 5), "0:05 left")
        for unknown in [-1, 0, 65_535, .max, .min] {
            XCTAssertEqual(text(left: unknown), "Calculating\u{2026}")
            XCTAssertEqual(text(0.5, 40, true, full: unknown), "Calculating\u{2026}")
        }
        XCTAssertEqual(text(0.5, 40, true, full: 45), "0:45 until full")
        XCTAssertEqual(text(1, 1, true, full: 0), "Full")
        XCTAssertEqual(text(1, 0, true, left: 0, full: 0), "Full")
        XCTAssertEqual(text(0.8, 0, true, left: 0), "Not charging")
        XCTAssertEqual(SystemPowerText.state(nil), dash)
    }

    func testFromTheAdapterToItsOwnPowerAndBack() {
        let mac = mac(), history = mac.history(), token = history.hold(Self.parts)
        mac.battery = FakeMac.battery(0.5, watts: 60, isPluggedIn: true, left: 0, full: 45, adapter: 96)
        mac.tick()
        var now = reading(history)
        XCTAssertEqual(SystemSection.battery.values(now), ["50%", "0:45 until full"])
        XCTAssertEqual(SystemFigures.battery(now).last?.rows.first?.value, "96 W")
        XCTAssertEqual([now.batteryWattsGraph.samples.last?.first, now.batteryWattsGraph.samples.last?.second], [60, 0])
        mac.battery = FakeMac.battery(0.5, watts: -20, left: -1)
        for _ in 0..<10 { mac.tick() }
        now = reading(history)
        XCTAssertEqual(SystemSection.battery.values(now), ["50%", "Calculating\u{2026}"])
        XCTAssertEqual(SystemFigures.battery(now).last?.rows.first?.value, "Not connected")
        XCTAssertEqual([now.batteryWattsGraph.samples.last?.first, now.batteryWattsGraph.samples.last?.second], [0, 20], "out, not below the graph")
        XCTAssertEqual(now.batteryWattsGraph.lines(now.samples.count - 1).prefix(3).map(\.text), ["Battery power 20.0 W", "Out 20.0 W", "In 0.0 W"])
        mac.battery = FakeMac.battery(0.49, watts: 0, isPluggedIn: true, left: 0)
        for _ in 0..<10 { mac.tick() }
        now = reading(history)
        XCTAssertEqual(SystemSection.battery.values(now), ["49%", "Not charging"])
        XCTAssertEqual(now.samples.compactMap(\.batteryWatts).count, 21, "no gap at either change")
        token.release()
    }

    func testTheEnergyLeavesOutWhatNobodyRead() {
        let mac = mac(), history = mac.history(), main = history.hold()
        for _ in 0..<20 { mac.tick() }
        let token = history.hold(Self.parts)
        mac.power = FakeMac.power(20, 10, 6)
        for _ in 0..<100 { mac.tick() }
        mac.tick(after: 3_600)
        for _ in 0..<99 { mac.tick() }
        let now = reading(history), covered = now.covered(\.powerTotal)
        XCTAssertEqual(covered?.seconds ?? 0, 198, accuracy: 0.001, "99 seconds on each side of the hour away")
        XCTAssertEqual((covered?.sum ?? 0) / 3_600, 1.98, accuracy: 0.0001)
        XCTAssertEqual(values(SystemFigures.power(now)).suffix(3), ["Average 36.0 W", "Highest 36.0 W", "Energy used 2.0 Wh"])
        let begin = now.samples.first { $0.powerTotal != nil }?.time ?? .distantPast
        XCTAssertGreaterThan(begin, now.samples.first?.time ?? .distantFuture)
        XCTAssertEqual(SystemFigures.power(now).last?.title, SystemText.since(begin, now: now.newest?.time ?? begin), "since the first power, not the first sample")
        token.release()
        main.release()
    }

    // MARK: the graph

    private func plot(_ data: ProcessGraphData) -> ProcessGraphPlot {
        data.plot(CGSize(width: 200, height: 101))
    }

    func testTheScaleFollowsThePeakInSteps() {
        func top(_ watts: [Double]) -> Double {
            var reading = SystemReading()
            reading.samples = watts.enumerated().map { MacSample(time: Date(timeIntervalSince1970: Double($0)), powerCPU: $1, powerGPU: 0, powerANE: 0, powerTotal: $1) }
            return plot(reading.powerGraph).top
        }
        XCTAssertEqual(top([0.2, 1]), 5, "never below 5 W")
        XCTAssertEqual(top([4, 5]), 5)
        XCTAssertEqual([6, 7.5, 9.9].map { top([1, $0]) }, [10, 10, 10], "it stands still while the peak moves a little")
        XCTAssertEqual(top([1, 43, 1]), 50, "the highest seen, not the last")
        XCTAssertEqual(top([]), 5)
    }

    func testTheFourPartsStandOnEachOther() throws {
        let mac = mac()
        mac.power = FakeMac.power(2, 1, 1, 0.5)
        let data = reading(mac).powerGraph, points = plot(data).runs.flatMap { $0 }
        XCTAssertEqual(points.count, 1)
        let point = try XCTUnwrap(points.last)
        for (y, wanted) in zip([point.first, point.second, point.third, point.total], [61, 41, 21, 11] as [CGFloat]) { XCTAssertEqual(y, wanted, accuracy: 0.001) }
        XCTAssertEqual(data.upper(at: point), .chipMemory)
        mac.power = FakeMac.power(2, 1, 0)
        let calm = reading(mac).powerGraph
        XCTAssertEqual(plot(calm).highest.map { calm.upper(at: $0) }, .chipGPU, "the neural engine rests: the line is that of the GPU")
        mac.battery = FakeMac.battery(0.5, watts: 40, isPluggedIn: true)
        let filling = reading(mac).batteryWattsGraph
        XCTAssertEqual(plot(filling).highest.map { filling.upper(at: $0) }, .batteryIn)
        XCTAssertEqual(data.lines(1).map(\.text).filter { $0.hasSuffix("W") },
                       ["All of the chip 4.5 W", "Memory 0.5 W", "Neural engine 1.0 W", "GPU 1.0 W", "CPU 2.0 W"])
        XCTAssertEqual(data.lines(1).compactMap(\.color), [.memory, .neural, .graphics, .cpuUser])
        XCTAssertEqual(data.lines(0).first?.text, "No reading")
        var gap = data
        gap.samples[1].third = nil
        XCTAssertTrue(plot(gap).runs.isEmpty, "part of a sum is no sum")
        // Drawn: from the bottom up four colours.
        let view = ProcessGraphView(data, style: .small)
        view.frame = NSRect(x: 0, y: 0, width: 20, height: 101)
        let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        let part = CGFloat(picture.pixelsHigh) / 101
        let inks = [90, 51, 31, 16, 5].map { picture.colorAt(x: picture.pixelsWide - 2, y: Int(CGFloat($0) * part)) }
        XCTAssertEqual(Set(inks.map { $0.map { "\($0)" } ?? "" }).count, 5, "four parts and nothing above them: \(inks)")
    }

    func testVoiceOverSaysTheNewestValueWithNameAndUnit() {
        let reading = reading(mac())
        func says(_ data: ProcessGraphData) -> String {
            let view = ProcessGraphView(data, style: .large)
            view.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
            return "\(view.accessibilityLabel() ?? ""): \(view.accessibilityValue() as? String ?? "")"
        }
        let power = says(reading.powerGraph), graphs = SystemBatteryPage.graphs(reading)
        for part in ["Power: All of the chip 14.2 W", "Memory 1.5 W", "Neural engine 0.5 W", "GPU 4.2 W", "CPU 8.0 W", "highest 14.2 W"] {
            XCTAssertTrue(power.contains(part), power)
        }
        XCTAssertTrue(says(graphs.charge).hasPrefix("Battery: Charge 84%"))
        XCTAssertTrue(says(graphs.watts).hasPrefix("Battery power: Battery power 15.0 W, Out 15.0 W"))
    }

    // MARK: the pages

    private func graphs(_ view: NSView) -> [NSView] { view is ProcessGraphView || view is SystemRowView ? [view] : view.subviews.flatMap(graphs) }

    func testEveryValueHasATooltip() {
        let reading = reading(mac()), figures = SystemFigures.power(reading) + SystemFigures.battery(reading)
        XCTAssertTrue(figures.flatMap(\.rows).allSatisfy { $0.tip.count > 10 })
        for group in figures { XCTAssertEqual(Set(group.rows.map(\.id)).count, group.rows.count, group.title) }
        for one in SystemBigValues.power(reading) + SystemBigValues.battery(reading) { XCTAssertTrue(one.tip.count > 10 && !one.spoken.isEmpty) }
    }

    /// Both pages and the summary of all eight, at the smallest window, three sizes of the interface, with and without motion.
    func testNothingIsCutAtTheSmallestWindow() async throws {
        _ = ThemeStore.shared       // its first use sets the size, also when this row runs alone
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        // Only the chip; everything told; this Mac: the whole and the GPU.
        let told = [FakeMac.power(100, 80, 8.8, 9.9), FakeMac.power(100, 80, 8.8, 9.9, whole: 288.8, adapter: 299.9), FakeMac.power(0, 80, 0, whole: 288.8, adapter: 299.9)]
        for (size, still, power) in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound]
            .flatMap({ size in told.enumerated().map { (size, $0.offset == 1, $0.element) } + [(size, false, told[1])] }) {
            ThemeRuntime.scale = CGFloat(size)
            let mac = mac(), least = SystemInfoWindow.contentMinSize(scale: CGFloat(size)), room = least.width - SystemRowView.width - 2 * sz(3) - 2 - 2 * sz(7)
            mac.power = power
            mac.hasHeat = true
            mac.battery = FakeMac.battery(1, watts: -100, left: 1_439)
            let model = model(mac)
            let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
            host.frame = NSRect(origin: .zero, size: least)
            model.start()
            for _ in 0..<3 { mac.tick() }
            await eventually("told") { model.reading.taken == 3 }
            for (page, count) in [(nil, 8), ("Power", 10), ("Battery", 11)] as [(String?, Int)] {
                model.turn(to: page)
                for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                let views = graphs(host), what = "\(page ?? "summary") at \(size)"
                XCTAssertEqual(views.count, count, what)
                for view in views {
                    let frame = view.convert(view.bounds, to: host)
                    XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(what): \(frame)")
                    if let row = view as? SystemRowView {
                        if row.graph != nil { XCTAssertGreaterThanOrEqual(frame.height, SystemLabel.height(2), what) }
                    } else {
                        XCTAssertGreaterThanOrEqual(frame.height, page == nil ? SystemLabel.height(2) : sz(60), what)
                    }
                }
            }
            func width(_ view: some View) -> CGFloat { NSHostingView(rootView: view).fittingSize.width }
            let reading = model.reading
            for region in ["en_US", "de_DE"] {
                let locale = Locale(identifier: region)
                for groups in [SystemFigures.power(reading, locale: locale), SystemFigures.battery(reading, locale: locale)] {
                    // The boxes share the room: one that needs more than its third gets it from the others.
                    XCTAssertLessThanOrEqual(width(SystemFigureBoxes(groups: groups)), room, "\(region) at \(size)")
                }
            }
            var calculating = FakeMac.battery(1, watts: 100, isPluggedIn: true, full: 1_439)
            for values in [SystemBigValues.power(reading), SystemBigValues.battery(reading)] {
                XCTAssertLessThanOrEqual(width(SystemBigValues(all: values)), room, "\(size)")
            }
            func column(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: SystemLabel.value]).width }
            XCTAssertLessThanOrEqual(column(SystemPowerText.state(calculating)), SystemRowView.textWidth)
            calculating = FakeMac.battery(0.5, watts: 1, isPluggedIn: true)
            XCTAssertLessThanOrEqual(column(SystemPowerText.state(calculating)), SystemRowView.textWidth)
            let title = Text("Battery").font(Neon.font(19, weight: .semibold))
            XCTAssertLessThanOrEqual(width(HStack(spacing: sz(12)) { title; Text(SystemPowerText.side(reading)).font(Neon.font(15)) }), room, "\(size)")
            XCTAssertLessThanOrEqual(width(HStack(spacing: sz(12)) {
                Text(SystemPowerText.used(reading)).font(Neon.font(12))
                Spacer(minLength: 0)
                ForEach(reading.powerLegend, id: \.name) { SystemLegendItem(series: $0) }
            }), room, "\(size)")
            model.stop()
        }
    }

    // MARK: this Mac

    /// As ioreg gives them: macOS 27 on Apple silicon, an older macOS there, an Intel Mac, and one that tells nothing of use.
    func testTheCapacitiesOfEachKindOfMac() {
        func all(_ d: [String: Any]) -> [Int] { let now = BatteryReader.capacities(d); return [now.design, now.full, now.now] }
        let inner: [String: Any] = ["DesignCapacity": 8_579, "NominalChargeCapacity": 8_294, "AppleRawMaxCapacity": 8_050, "AppleRawCurrentCapacity": 8_039,
                                    "MaxCapacity": 100, "CurrentCapacity": 100]
        XCTAssertEqual(all(["MaxCapacity": 100, "CurrentCapacity": 100, "BatteryData": inner]), [8_579, 8_294, 8_039])
        XCTAssertEqual(all(["MaxCapacity": 100, "CurrentCapacity": 84, "DesignCapacity": 6_669, "AppleRawMaxCapacity": 6_068, "AppleRawCurrentCapacity": 5_000]), [6_669, 6_068, 5_000])
        XCTAssertEqual(all(["MaxCapacity": 7_000, "CurrentCapacity": 3_500, "DesignCapacity": 7_336]), [7_336, 7_000, 3_500])
        XCTAssertEqual(all(["MaxCapacity": 100, "CurrentCapacity": 84]), [0, 0, 0], "100 percent is not 100 mAh")
    }

    /// Sane or none: a Mac of CI has no battery and may give no power. Also what a reading costs, for the report.
    func testTheRealReadersAreSaneOrSayNothing() async throws {
        let readers = MacReaders.real()
        func cost(_ name: String, _ times: Int = 10, _ run: () -> Void) {
            let start = NetworkReader.monotonicSeconds()
            for _ in 0..<times { run() }
            print("COST \(name) \(Int((NetworkReader.monotonicSeconds() - start) * 1_000_000) / times) us each")
        }
        cost("power, the first", 1) { _ = try? readers.power() }
        try await Task.sleep(for: .milliseconds(200))
        if let power = try? readers.power() {
            for watts in [power.cpuWatts, power.gpuWatts, power.aneWatts, power.dramWatts, power.chipWatts, power.wholeMacWatts, power.adapterWatts].compactMap({ $0 }) {
                XCTAssertTrue(watts.isFinite && watts >= 0 && watts < 2_000, "\(watts)")
            }
            print("POWER \(power)")
        }
        if let battery = try? readers.battery() {
            XCTAssertTrue((0...1).contains(battery.charge))
            XCTAssertTrue(!battery.powerWatts.isNaN && abs(battery.powerWatts) < 500)
            XCTAssertTrue(battery.designCapacity >= 0 && (battery.maxCapacity == 0 || battery.maxCapacity > 100), "\(battery.maxCapacity) mAh")
        }
        cost("power") { _ = try? readers.power() }
        cost("battery") { _ = try? readers.battery() }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3142"), cacheDir: tempDir("3142-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        // "whole": the whole Mac and the GPU, as an M4 Pro tells; "all": the parts of the chip too.
        for (theme, isSmall, kind) in [("dark", false, "whole"), ("light", false, "whole"), ("dark", true, "whole"), ("dark", false, "all"), ("dark", false, "chip")] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let mac = mac(), scale = ThemeRuntime.scale, model = model(mac)
            let size = isSmall ? SystemInfoWindow.contentMinSize(scale: scale) : NSSize(width: 900 * scale, height: 590 * scale)
            let host = NSHostingView(rootView: SystemInfoView(model: model))
            host.frame = NSRect(origin: .zero, size: size)
            host.appearance = NSApp?.appearance
            model.start()
            for n in 0..<420 {
                let wave = max(0, sin(Double(n) / 9) + sin(Double(n) / 2.7) / 3)
                let gpu = 1 + max(0, sin(Double(n) / 23)) * 9, neural = n % 90 < 12 ? 4 : 0.1, all = 24.8 + wave * 21 + gpu * 1.2 + neural
                mac.power = switch kind {
                case "whole": FakeMac.power(0, gpu / 6, 0, whole: all, adapter: all + 1.4)
                case "all": FakeMac.power(3 + wave * 14, gpu, neural, 1.2 + wave, whole: all, adapter: all + 1.4)
                default: FakeMac.power(3 + wave * 14, gpu, neural, 1.2 + wave)
                }
                (mac.system, mac.user) = (0.05 + wave / 10, 0.1 + wave / 4)
                let isIn = n > 230, charge = isIn ? min(1, 0.52 + Double(n - 230) / 900) : 0.7 - Double(n) / 1_280
                mac.battery = FakeMac.battery(charge, watts: isIn ? 58 - Double(n - 230) / 6 : -12 - wave * 9, isPluggedIn: isIn, left: 192, full: 45, adapter: isIn ? 96 : 0)
                mac.tick()
            }
            await eventually("told") { model.reading.taken == 420 }
            for page in (kind == "whole" ? [nil, "Power", "Battery"] : ["Power"]) as [String?] {
                model.turn(to: page)
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = size
                host.cacheDisplay(in: host.bounds, to: picture)
                let isKind = page == "Power" && !isSmall
                let name = "look-\(theme)-\(page?.lowercased() ?? "summary-7")\(isKind ? "-\(kind)" : "")\(isSmall ? "-small" : "").png"
                try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
            }
            model.stop()
        }
    }
}
