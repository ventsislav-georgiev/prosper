import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3143: the temperatures and the fans: the history, the section and its page; the left column with more sections; the
/// battery's temperature and the change of the power source. No window is shown, all numbers are made up; one row reads this
/// Mac, never writes, and also passes on one that tells nothing.
@MainActor
final class SystemInfoTemperatureTests: XCTestCase {
    private let dash = ProcessCellContent.dash

    private func mac(_ heat: MacHeat = FakeMac.heat()) -> FakeMac {
        let mac = FakeMac()
        (mac.hasHeat, mac.heat) = (true, heat)
        return mac
    }
    private func reading(_ history: MacHistory) -> SystemReading {
        var reading = SystemReading(machine: FakeMac.machine)
        reading.take(history.samples(), nil)
        return reading
    }
    private func reading(_ mac: FakeMac, ticks: Int = 2) -> SystemReading {
        let history = mac.history(), token = history.hold([.temperatures, .sensors])
        for _ in 0..<ticks { mac.tick() }
        defer { token.release() }
        return reading(history)
    }
    private func model(_ mac: FakeMac, page: String = "", sections: [SystemSection]? = nil) -> SystemInfoModel {
        SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail() }, page: page, sections: sections)
    }
    private func plot(_ data: ProcessGraphData) -> ProcessGraphPlot { data.plot(CGSize(width: 200, height: 111)) }
    private func values(_ groups: [SystemFigures]) -> [String] { groups.flatMap(\.rows).map { "\($0.name) \($0.value)" } }

    // MARK: the rhythm

    func testReadAtEachFifthTickAndEverySensorOnlyWhileAskedFor() {
        let mac = mac(), history = mac.history(), main = history.hold([.network, .gpu, .power, .battery])
        for _ in 0..<7 { mac.tick() }
        XCTAssertEqual(mac.heatReads.count, 0, "the main window")
        XCTAssertTrue(history.samples().latest.hasHeat == nil && history.samples().latest.heat == nil)
        let system = history.hold([.temperatures])
        for _ in 0..<11 { mac.tick() }
        XCTAssertEqual(mac.heatReads.map(\.all), [false, false, false], "the 1st, 6th and 11th tick, and only the hottest")
        XCTAssertEqual(history.samples().samples.suffix(11).compactMap(\.hottestCPU).count, 11, "the line goes on between two readings")
        let page = history.hold([.temperatures, .sensors])
        for _ in 0..<5 { mac.tick() }
        XCTAssertEqual(mac.heatReads.map(\.all), [false, false, false, true], "at once for the table")
        mac.tick()
        XCTAssertEqual(mac.heatReads.map(\.all).last, true)
        XCTAssertEqual(mac.heatReads.count, 5)
        page.release()
        for _ in 0..<5 { mac.tick() }
        XCTAssertEqual(mac.heatReads.map(\.all).suffix(1), [false])
        XCTAssertEqual(mac.heatReads.count, 6)
        system.release()
        for _ in 0..<7 { mac.tick() }
        XCTAssertEqual(mac.heatReads.count, 6)
        let last = history.samples()
        XCTAssertTrue(last.samples.last?.hottestCPU == nil && last.samples.last?.fan1 == nil && last.latest.heat == nil && last.latest.hasHeat == true, "a gap, no 0")
        main.release()
        mac.tick()
        XCTAssertEqual(mac.heatReads.count, 6, "closed")
    }

    func testABreakIsAGapAndTheReaderForgetsWhatItHeld() {
        let mac = mac(), history = mac.history(), token = history.hold([.temperatures])
        mac.tick()
        XCTAssertEqual(history.samples().samples.last?.hottestCPU, 58, "the first reading is known at once")
        mac.tick()
        mac.tick(after: 60)
        XCTAssertEqual(mac.heatReads.map(\.isNew), [true, true])
        XCTAssertEqual(history.samples().samples.map { $0.hottestCPU == nil }, [false, false, true, false])
        for _ in 0..<5 { mac.tick() }
        XCTAssertEqual(mac.heatReads.map(\.isNew), [true, true, false])
        mac.fails = true
        for _ in 0..<5 { mac.tick() }
        XCTAssertTrue(history.samples().samples.last?.hottestCPU == nil && history.samples().latest.hasHeat == true, "one failure is a gap")
        token.release()
    }

    func testTheWindowReadsTheTableOnlyOnItsPage() async {
        let mac = mac(), model = model(mac)
        model.start()
        mac.tick()
        XCTAssertEqual(mac.heatReads.map(\.all), [false])
        model.turn(to: "Temperatures")
        mac.tick()
        XCTAssertEqual(mac.heatReads.map(\.all), [false, true])
        model.turn(to: "Battery")
        for _ in 0..<5 { mac.tick() }
        XCTAssertEqual(mac.heatReads.map(\.all), [false, true, false])
        model.turn(to: "Temperatures")
        model.isCovered = true
        mac.tick()
        XCTAssertEqual(mac.heatReads.count, 3, "covered")
        XCTAssertEqual(mac.stops, 1)
        model.isCovered = false
        mac.tick()
        XCTAssertEqual(mac.heatReads.map(\.all).last, true)
        model.stop()
        XCTAssertEqual(mac.stops, 2, "neither of the two tokens is left")
        mac.tick()
        XCTAssertEqual(mac.heatReads.count, 4)
    }

    // MARK: what is told

    func testTheHottestIsThatOfSystemStats() {
        func sample(_ sensors: [TempSensor]) -> MacSample? { self.reading(self.mac(MacHeat(sensors: sensors))).newest }
        let two = [TempSensor(name: "CPU performance core 1", celsius: 41), TempSensor(name: "GPU 1", celsius: 39)]
        XCTAssertTrue(sample(two)?.hottestCPU == 41 && sample(two)?.hottestGPU == 39, "one of each is the hottest too")
        let dozens = FakeMac.heat().sensors, stats = tempAggregates(dozens)
        XCTAssertGreaterThan(dozens.count, 24)
        XCTAssertEqual(sample(dozens)?.hottestCPU, stats.first { $0.name == "Hottest CPU" }?.celsius)
        XCTAssertEqual(sample(dozens)?.hottestGPU, stats.first { $0.name == "Hottest GPU" }?.celsius)
        let bad = [Double.nan, -5, 0, 400, .infinity].map { TempSensor(name: "CPU performance core 1", celsius: $0) }
        XCTAssertTrue(sample(bad)?.hottestCPU == nil && MacHeat(sensors: bad).sensors.isEmpty, "none of it is told")
        XCTAssertEqual(sample(bad + two)?.hottestCPU, 41)
        XCTAssertTrue(sample([])?.hottestCPU == nil && sample([TempSensor(name: "Airport", celsius: 40)])?.hottestCPU == nil)
        // The HID system is asked only where the SMC names no processor.
        var asked = 0
        let hid = { () -> [TempSensor] in asked += 1; return [TempSensor(name: "PMU tcal", celsius: 51)] }
        XCTAssertEqual(TempSensor.all(smc: two, hid: hid), two)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(TempSensor.all(smc: [], hid: hid).map(\.name), ["PMU tcal"])
    }

    func testTheRangeOfAFanIsThatOfSystemStats() {
        for rpm in [0, 1_200, 19_999, 20_000, -1, .nan, .infinity] as [Double] { XCTAssertTrue(FanSpeed(id: 0, rpm: rpm).rpm == FanInfo.current(rpm), "\(rpm)") }
        XCTAssertTrue(FanSpeed(id: 0, rpm: nil).rpm == nil)
        XCTAssertTrue(FanSpeed(id: 0, rpm: 0, lowest: 5_000, highest: 1_000).highest == nil)
        XCTAssertTrue(FanSpeed(id: 0, rpm: 0, lowest: .nan, highest: 1_000).lowest == nil)
    }

    func testNoFanOneTwoAndFour() {
        func reading(_ fans: [FanSpeed]) -> SystemReading { self.reading(self.mac(MacHeat(sensors: FakeMac.heat().sensors, fans: fans))) }
        let none = reading([])
        XCTAssertFalse(none.hasFans)
        XCTAssertEqual(SystemFigures.fans(none).flatMap(\.rows).map(\.name), ["This Mac has no fan"])
        let one = reading([FanSpeed(id: 0, rpm: 0, lowest: 1_200, highest: 4_900)])
        XCTAssertTrue(one.hasFans && one.newest?.fan1 == 0 && one.newest?.fan2 == nil && one.fanGraph.whole == nil && !one.fanGraph.areLines)
        XCTAssertEqual(values(SystemFigures.fans(one)), ["Fan 1 0 RPM"], "it stands still, that is no dash")
        XCTAssertEqual(plot(one.fanGraph).runs.first?.count, 2)
        XCTAssertEqual(plot(one.fanGraph).top, 4_900)
        let two = reading([FanSpeed(id: 0, rpm: 1_371), FanSpeed(id: 1, rpm: nil)])
        XCTAssertEqual(values(SystemFigures.fans(two)), ["Fan 1 1371 RPM", "Fan 2 \(dash)"])
        XCTAssertEqual(plot(two.fanGraph).top, 2_000, "no limit: the peak")
        XCTAssertTrue(SystemFigures.fans(two).flatMap(\.rows).allSatisfy { $0.tip.contains("does not tell its limits") })
        let four = reading((0..<4).map { FanSpeed(id: $0, rpm: 500 + 100 * Double($0), lowest: 500, highest: 1_000 + 500 * Double($0)) })
        XCTAssertEqual(values(SystemFigures.fans(four)), ["Fan 1 500 RPM", "Fan 2 600 RPM", "Fan 3 700 RPM", "Fan 4 800 RPM"])
        XCTAssertTrue(four.newest?.fan1 == 500 && four.newest?.fan2 == 600 && four.fanGraph.areLines)
        XCTAssertEqual(plot(four.fanGraph).top, 2_500, "the highest limit of all")
        XCTAssertTrue(SystemFigures.fans(four).first?.rows.last?.tip.contains("500 RPM to 2500 RPM") == true)
    }

    func testTheSectionIsThereWhereATemperatureOrAFanIsTold() async {
        for (heat, isThere) in [(FakeMac.heat(), true), (MacHeat(fans: [FanSpeed(id: 0, rpm: 0)]), true), (MacHeat(fans: [FanSpeed(id: 0, rpm: nil)]), false), (MacHeat(), false)] {
            let mac = mac(heat), model = model(mac)
            (mac.hasPower, mac.hasBattery) = (true, true)
            model.start()
            mac.tick()
            await eventually("told") { model.reading.taken == 1 }
            XCTAssertEqual(model.shown.map(\.name).suffix(isThere ? 3 : 2), isThere ? ["Power", "Temperatures", "Battery"] : ["Power", "Battery"])
            model.stop()
        }
    }

    func testTheValuesAndTheTable() {
        let mac = mac(), history = mac.history(), token = history.hold([.temperatures, .sensors])
        mac.tick()
        var now = SystemReading()
        now.take(history.samples(), nil)
        XCTAssertEqual(SystemSection.temperatures.values(now), ["CPU 58 °C", "GPU 51 °C"])
        XCTAssertEqual(SystemBigValues.temperatures(now).map { "\($0.name): \($0.value)" }, ["Hottest CPU sensor: 58 °C", "Hottest GPU sensor: 51 °C"])
        mac.heat = MacHeat(sensors: [TempSensor(name: "CPU performance core 1", celsius: 40.25), TempSensor(name: "Sensor", celsius: 30), TempSensor(name: "Sensor", celsius: 31)])
        for _ in 0..<5 { mac.tick() }
        now.take(history.samples(), nil)
        let rows = SystemSensor.all(now)
        XCTAssertEqual(rows.map(\.name), ["CPU performance core 1", "Sensor", "Sensor (2)"], "each line has its own name")
        XCTAssertEqual(rows.first?.now, StatsFormat.tempWhole(40.25), "written as in System Stats")
        XCTAssertEqual(rows.first?.highest, StatsFormat.tempWhole(58))
        XCTAssertEqual(rows.first?.spoken, "Now \(StatsFormat.tempWhole(40.25)), Highest \(StatsFormat.tempWhole(58))")
        XCTAssertEqual(rows.last?.highest, StatsFormat.tempWhole(31))
        token.release()
        let none = SystemReading()
        XCTAssertEqual(SystemSection.temperatures.values(none), ["CPU \(dash)", "GPU \(dash)"])
        XCTAssertEqual(values(SystemFigures.fans(none)), ["Speed \(dash)"], "nothing is known yet")
        for one in SystemBigValues.temperatures(now) { XCTAssertTrue(one.tip.contains("Apple does not describe them") && !one.spoken.isEmpty) }
        XCTAssertTrue(SystemSensorTable.columns.allSatisfy { $0.tip.count > 10 })
    }

    // MARK: two lines

    func testTheTwoLinesDoNotStandOnEachOther() throws {
        func data(_ all: [(Double?, Double?)]) -> ProcessGraphData {
            var reading = SystemReading()
            reading.samples = all.enumerated().map { MacSample(time: Date(timeIntervalSince1970: Double($0)), hottestCPU: $1.0, hottestGPU: $1.1) }
            return reading.temperatureGraph
        }
        let crossed = data([(50, 40), (60, 80), (55, 45)]), shape = plot(crossed)
        XCTAssertEqual(shape.top, 110)
        XCTAssertEqual(try XCTUnwrap(shape.outline(1)).total, 51, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(shape.point(1)).total, 31, accuracy: 0.001)
        XCTAssertEqual(shape.highest?.value, 80, "also of the line that is not the first")
        XCTAssertEqual(shape.highest.map { crossed.upper(at: $0) }, .chipGPU)
        XCTAssertEqual(shape.lowest?.value, 40)
        let usual = data([(70, 40), (60, 50)])
        XCTAssertEqual(plot(usual).highest.map { usual.upper(at: $0) }, .chipCPU)
        XCTAssertEqual(crossed.lines(1).prefix(2).map(\.text), ["CPU 60 °C", "GPU 80 °C"])
        XCTAssertEqual(crossed.lines(1).compactMap(\.color), [.cpuUser, .graphics])
        XCTAssertEqual(crossed.lines(1).count, 3, "no sum and no rest")
        let gap = data([(50, 40), (nil, 80), (55, nil), (nil, nil)])
        XCTAssertEqual(gap.lines(1).first?.text, "GPU 80 °C")
        XCTAssertEqual(gap.lines(2).first?.text, "CPU 55 °C")
        XCTAssertEqual(gap.lines(3).first?.text, "No reading")
        XCTAssertEqual([plot(gap).outline?.count, plot(gap).runs.count], [2, 1], "each has its own gaps")
        let view = ProcessGraphView(usual, style: .large)
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 111)
        let says = view.accessibilityValue() as? String ?? ""
        XCTAssertTrue(says.hasPrefix("CPU 60 °C, GPU 50 °C") && says.contains("lowest 40 °C, highest 70 °C"), says)
    }

    // MARK: the page and the column

    private func all(_ view: NSView) -> [NSView] { view is ProcessGraphView || view is SystemRowView ? [view] : view.subviews.flatMap(all) }
    private func sections(_ count: Int) -> [SystemSection] {
        let more = SystemSection(name: "A ninth", series: { $0.temperatureGraph }, values: { _ in ["one", "two"] }, page: { _ in AnyView(Color.clear) })
        return Array((SystemSection.all + [more]).prefix(count))
    }

    /// Seven, eight and nine sections, on a page and in the summary.
    func testEveryRowHasRoomForItsTextAtTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 0.75, 1, 1.25, Preferences.uiScaleRange.upperBound] {
            for count in [7, 8, 9] {
                ThemeRuntime.scale = CGFloat(size)
                let mac = mac(), model = model(mac, sections: sections(count))
                (mac.hasPower, mac.hasBattery) = (true, true)
                let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, count == 8))
                host.frame = NSRect(origin: .zero, size: SystemInfoWindow.contentMinSize(scale: CGFloat(size)))
                model.start()
                for _ in 0..<3 { mac.tick() }
                await eventually("told") { model.reading.taken == 3 }
                XCTAssertEqual(model.shown.count, count)
                for page in [nil, "Temperatures"] as [String?] {
                    model.turn(to: page)
                    for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                    let what = "\(count) at \(size), \(page ?? "summary")", views = all(host).filter { page == nil || $0 is SystemRowView }
                    XCTAssertEqual(views.count, page == nil ? count : count + 1, what)
                    let frames = views.map { $0.convert($0.bounds, to: host) }
                    for (view, frame) in zip(views, frames) {
                        XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(what): \(frame)")
                        let isBack = (view as? SystemRowView).map { $0.graph == nil } ?? false
                        XCTAssertGreaterThanOrEqual(frame.height, SystemLabel.height(isBack ? 0 : 2), what)
                    }
                    for (one, next) in zip(frames, frames.dropFirst()) { XCTAssertLessThanOrEqual(min(one.maxY, next.maxY) - max(one.minY, next.minY), 0.5, "\(what): on each other") }
                }
                model.stop()
            }
        }
    }

    func testUpAndDownGoThroughEightAndNine() async throws {
        for count in [8, 9] {
            let mac = mac(), model = model(mac, page: "CPU", sections: sections(count))
            (mac.hasPower, mac.hasBattery) = (true, true)
            let window = SystemInfoNSWindow(contentRect: NSRect(origin: .zero, size: SystemInfoWindow.contentMinSize(scale: ThemeRuntime.scale)), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, true))
            (window.contentView, window.model) = (host, model)
            defer { model.stop(); window.contentView = nil }
            model.start()
            mac.tick()
            await eventually("told") { model.reading.taken == 1 }
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            func press(_ code: UInt16, _ text: String = "") {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                                 charactersIgnoringModifiers: text, isARepeat: false, keyCode: code).map(window.sendEvent)
            }
            var seen: [String] = []
            for _ in 0...count {
                press(125)
                seen.append((window.firstResponder as? any SystemStop)?.name ?? "none")
            }
            XCTAssertEqual(seen, model.shown.map(\.name) + ["Back"])
            press(126)
            XCTAssertEqual((window.firstResponder as? any SystemStop)?.name, model.shown.last?.name)
            press(count == 8 ? 28 : 25, "\(count)")
            XCTAssertEqual(model.page, model.shown.last?.name)
        }
    }

    /// The page in the smallest window: the most fans, the longest names, three sizes, permanent scroll bars or not.
    func testNothingIsCutOnThePage() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let hot = FakeMac.heat().sensors.map { TempSensor(name: $0.name, celsius: 110) }
        let four = (0..<4).map { FanSpeed(id: $0, rpm: 19_999, lowest: 500, highest: 19_999) }
        for (size, fans) in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound].flatMap({ size in [[], Array(four.prefix(2)), four].map { (size, $0) } }) {
            ThemeRuntime.scale = CGFloat(size)
            let mac = mac(MacHeat(sensors: hot, fans: fans)), model = model(mac, page: "Temperatures"), what = "\(fans.count) fans at \(size)"
            (mac.hasPower, mac.hasBattery) = (true, true)
            let least = SystemInfoWindow.contentMinSize(scale: CGFloat(size)), room = least.width - SystemRowView.width - 2 * sz(3) - 2 - 2 * sz(7)
            let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, fans.isEmpty))
            // Never ordered in: a scroll view has its lines only in a window.
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: least), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }
            model.start()
            for _ in 0..<2 { mac.tick() }
            await eventually("told") { model.reading.taken == 2 }
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            let graphs = all(host).filter { $0 is ProcessGraphView }
            XCTAssertEqual(graphs.count, fans.isEmpty ? 1 : 2, what)
            for graph in graphs {
                XCTAssertGreaterThanOrEqual(graph.frame.height, sz(60), what)
                XCTAssertTrue(host.bounds.contains(graph.convert(graph.bounds, to: host)), what)
            }
            func scrolls(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
            let table = try XCTUnwrap(scrolls(host).first, what)
            XCTAssertTrue(host.bounds.contains(table.convert(table.bounds, to: host)), what)
            XCTAssertEqual(table.documentView?.frame.height ?? 0, SystemAdapterTable.line * CGFloat(hot.count), accuracy: 1, "every sensor can be scrolled to")
            func width(_ view: some View) -> CGFloat { NSHostingView(rootView: view).fittingSize.width }
            XCTAssertLessThanOrEqual(width(SystemFigureBoxes(groups: SystemFigures.fans(model.reading)).fixedSize()), SystemTemperaturesPage.boxWidth, what)
            XCTAssertLessThanOrEqual(width(SystemBigValues(all: SystemBigValues.temperatures(model.reading))), room, what)
            XCTAssertLessThanOrEqual(width(HStack(spacing: sz(12)) {
                Text("Temperatures").font(Neon.font(19, weight: .semibold))
                Text(SystemTemperaturesPage.side).font(Neon.font(15))
            }), room, what)
            func text(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: SystemAdapterTable.font]).width }
            let columns = SystemSensorTable.columns, bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            for row in SystemSensor.all(model.reading) { for column in columns { XCTAssertLessThanOrEqual(text(column.value(row)), sz(column.width), what) } }
            for column in columns { XCTAssertLessThanOrEqual(width(Text(column.id).font(Neon.font(11, weight: .semibold)).fixedSize()), sz(column.width), what) }
            let name = room - SystemTemperaturesPage.boxWidth - sz(6) - sz(12) - bar - columns.reduce(0) { $0 + sz($1.width + SystemSensorTable.gap) }
            for one in hot.map(\.name) + ["Image signal processor 12", "Power management unit dev 28"] { XCTAssertLessThanOrEqual(text(one), name, "\(one): \(what)") }
            model.stop()
        }
        ThemeRuntime.scale = 1
        XCTAssertEqual([100, 450, 484, 590, .nan].map { SystemSensorTable.lines($0) }, [4, 4, 5, 8, 4], "a higher window shows more of it")
    }

    // MARK: the battery

    func testTheTemperatureOfTheBatteryFromEachPlace() {
        func celsius(_ d: [String: Any], _ smc: [String: Double] = [:]) -> Double { BatteryReader.temperature(d) { smc[$0] } }
        let pack = ["TB1T": 30.4, "TB2T": 31.1]
        XCTAssertEqual(celsius(["Temperature": 3_046, "BatteryData": ["Temperature": 2_900]], pack), 30.46)
        XCTAssertEqual(celsius(["BatteryData": ["Temperature": 2_900]], pack), 29)
        XCTAssertEqual(celsius(["Temperature": 0, "BatteryData": ["AvgTimeToEmpty": 65_535]], pack), 30.4, "macOS 27")
        XCTAssertEqual(celsius([:], ["TB1T": 0, "TB2T": 31.1]), 31.1)
        XCTAssertEqual(celsius(["Temperature": -300], pack), 30.4)
        XCTAssertTrue(celsius([:]).isNaN && celsius(["Temperature": 40_000], ["TB1T": .nan, "TB2T": 400]).isNaN)
        var asked = 0
        _ = BatteryReader.temperature(["Temperature": 3_046]) { _ in asked += 1; return nil }
        XCTAssertEqual(asked, 0, "the SMC only where it is needed")
    }

    func testPluggingInIsReadAtOnce() async {
        let mac = FakeMac(), model = model(mac)
        mac.hasBattery = true
        XCTAssertEqual(mac.watches, 0)
        model.start()
        XCTAssertEqual(mac.watches, 1)
        mac.powerChanges()
        XCTAssertEqual(mac.batteryReads, 0, "the first tick reads it anyway")
        mac.tick()
        mac.tick()
        XCTAssertEqual(mac.batteryReads, 1)
        mac.battery = FakeMac.battery(0.5, watts: 40, isPluggedIn: true, full: 45, adapter: 96)
        mac.powerChanges()
        XCTAssertEqual(mac.batteryReads, 2)
        await eventually("told without a tick") { model.reading.latest.battery?.isPluggedIn == true }
        XCTAssertEqual(model.reading.taken, 2, "no sample beside the rhythm")
        mac.powerChanges()
        XCTAssertEqual(mac.batteryReads, 3, "twice")
        mac.tick()
        XCTAssertEqual(mac.batteryReads, 4, "and for the next sample")
        await eventually("told") { model.reading.newest?.batteryWatts == 40 }
        for _ in 0..<9 { mac.tick() }
        XCTAssertEqual(mac.batteryReads, 4, "then the rhythm of before")
        let late = mac.changed
        model.stop()
        XCTAssertEqual([mac.watches, mac.unwatches], [1, 1])
        late?()
        mac.powerChanges()
        XCTAssertEqual(mac.batteryReads, 4, "after closing")
    }

    func testNobodyListensForAHolderWithoutTheBattery() {
        let mac = FakeMac(), history = mac.history(), main = history.hold([.network, .gpu])
        mac.hasBattery = true
        mac.tick()
        XCTAssertEqual(mac.watches, 0)
        let one = history.hold([.battery]), two = history.hold([.battery])
        XCTAssertEqual([mac.watches, mac.unwatches], [1, 0])
        one.release()
        XCTAssertEqual(mac.unwatches, 0)
        let late = mac.changed
        two.release()
        XCTAssertEqual([mac.watches, mac.unwatches], [1, 1], "while the main window reads on")
        late?()
        mac.tick()
        XCTAssertEqual(mac.batteryReads, 0)
        let again = history.hold([.battery])
        XCTAssertEqual(mac.watches, 2)
        again.release()
        main.release()
    }

    // MARK: this Mac

    /// Sane or none: a Mac of CI has no sensors. Only reading; the costs are for the report.
    func testTheRealReadersAreSaneOrSayNothing() {
        let reader = TemperatureReader(), first = reader.read(all: true, isNew: true)
        XCTAssertTrue(first.sensors.allSatisfy { TempSensor.isSane($0.celsius) && !$0.name.isEmpty })
        XCTAssertTrue(first.fans.count <= 10 && first.fans.allSatisfy { $0.rpm.map { (0..<20_000).contains($0) } ?? true })
        let few = reader.read(all: false, isNew: false)
        if first.sensors.contains(where: { $0.name.hasPrefix("CPU ") }) {
            XCTAssertTrue(few.sensors.allSatisfy { $0.name.hasPrefix("CPU ") || $0.name.hasPrefix("GPU ") })
        }
        for all in [true, false] {
            let start = NetworkReader.monotonicSeconds()
            for _ in 0..<10 { _ = reader.read(all: all, isNew: false) }
            print("COST heat all=\(all) \(Int((NetworkReader.monotonicSeconds() - start) * 100_000)) us each, \(first.sensors.count) sensors, \(first.fans.count) fans")
        }
        var battery = BatteryReader()
        if let celsius = try? battery.read().temperature {
            XCTAssertTrue(celsius.isNaN || TempSensor.isSane(celsius))
            print("BATTERY \(celsius) degrees")
        }
    }

    /// The window starts and ends one each time it is covered, so none may leave a port behind. Of 100 that do, 100 stay.
    func testAListenerThatEndedLeavesNothing() {
        func ports() -> Int {
            var names: mach_port_name_array_t?, types: mach_port_type_array_t?, count: mach_msg_type_number_t = 0, other: mach_msg_type_number_t = 0
            guard mach_port_names(mach_task_self_, &names, &count, &types, &other) == KERN_SUCCESS else { return 0 }
            for (list, length) in [(names.map { vm_address_t(UInt(bitPattern: $0)) }, count), (types.map { vm_address_t(UInt(bitPattern: $0)) }, other)] {
                if let list { vm_deallocate(mach_task_self_, list, vm_size_t(length) * 4) }
            }
            return Int(count)
        }
        PowerSourceWatch.start {}()
        let before = ports()
        XCTAssertGreaterThan(before, 0)
        for _ in 0..<100 { autoreleasepool { PowerSourceWatch.start {}() } }
        XCTAssertLessThan(ports() - before, 50)
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3143"), cacheDir: tempDir("3143-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for (theme, isSmall, hasFan) in [("dark", false, true), ("light", false, true), ("dark", true, true), ("dark", false, false)] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let mac = mac(), scale = ThemeRuntime.scale, model = model(mac)
            (mac.hasPower, mac.hasBattery) = (true, true)
            let size = isSmall ? SystemInfoWindow.contentMinSize(scale: scale) : NSSize(width: 900 * scale, height: 590 * scale)
            let host = NSHostingView(rootView: SystemInfoView(model: model))
            host.frame = NSRect(origin: .zero, size: size)
            host.appearance = NSApp?.appearance
            model.start()
            for n in 0..<420 {
                let wave = max(0, sin(Double(n) / 31) + sin(Double(n) / 9) / 4), other = max(0, sin(Double(n) / 47 + 1))
                mac.heat = FakeMac.heat(cpu: 47 + wave * 33, gpu: 43 + other * 29, fans: hasFan ? [1_350 + wave * 2_400, 1_420 + wave * 2_520] : [])
                (mac.system, mac.user) = (0.05 + wave / 10, 0.1 + wave / 4)
                mac.power = FakeMac.power(3 + wave * 14, 1 + other * 9, 0.1, 1.2 + wave, whole: 24 + wave * 24 + other * 9)
                mac.tick()
            }
            await eventually("told") { model.reading.taken == 420 }
            for page in (hasFan ? [nil, "Temperatures"] : ["Temperatures"]) as [String?] {
                model.turn(to: page)
                mac.tick()
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = size
                host.cacheDisplay(in: host.bounds, to: picture)
                let name = "look-\(theme)-\(!hasFan ? "no-fan" : page == nil ? "summary-8" : "temperatures")\(isSmall ? "-small" : "").png"
                try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
            }
            model.stop()
        }
    }
}
