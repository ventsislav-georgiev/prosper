import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3569: the switches of all graphs, and the swap of System Information. Nothing is shown and no menu is opened.
@MainActor
final class ProcessGraphSwitchTests: XCTestCase {
    private func usualAfter() {
        addTeardownBlock { @MainActor in ProcessGraphStyle.take(.init()) }
    }
    private func data(_ values: [Double?], corner: String = "42.0%", most: Double? = nil) -> ProcessGraphData {
        var data = ProcessGraphData(title: "CPU", first: .init(name: "System", color: .cpuSystem), scale: .peak(floor: 1), samples: values.enumerated().map {
            ProcessGraphSample(time: Date(timeIntervalSince1970: Double($0.offset)), first: $0.element)
        }, newest: values.count, corner: corner, showsSpan: true)
        data.most = most
        return data
    }
    private let wave: [Double?] = (0..<80).map { $0 == 30 ? 0.9 : 0.3 }

    private func pixels(_ view: NSView, _ size: NSSize = NSSize(width: 240, height: 120)) throws -> Data {
        view.frame = NSRect(origin: .zero, size: size)
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: picture)
        return Data(bytes: try XCTUnwrap(picture.bitmapData), count: picture.bytesPerRow * picture.pixelsHigh)
    }
    private func large(_ data: ProcessGraphData) -> ProcessGraphView {
        let view = ProcessGraphView(data, style: .large)
        view.frame = NSRect(x: 0, y: 0, width: 240, height: 120)        // VoiceOver says what is visible
        return view
    }

    // MARK: text and peak

    func testTheTextGoesAndComesBackAndVoiceOverSaysTheSame() throws {
        usualAfter()
        var bare = data(wave, corner: "")
        bare.showsSpan = false
        let usual = try pixels(large(data(wave))), without = try pixels(large(bare))
        let said = large(data(wave)).accessibilityValue() as? String
        XCTAssertNotEqual(usual, without)
        ProcessGraphStyle.take(.init(graphsHaveText: false))
        XCTAssertEqual(try pixels(large(data(wave))), without, "only the line, the grid and the peak")
        XCTAssertEqual(large(data(wave)).accessibilityValue() as? String, said)
        XCTAssertTrue(said?.contains("System 30.0%") == true, said ?? "nothing")
        ProcessGraphStyle.take(.init())
        XCTAssertEqual(try pixels(large(data(wave))), usual)
    }

    func testAGraphWithoutAValueStillSaysWhy() throws {
        usualAfter()
        let refused = data([nil, nil], corner: "Not told: macOS refuses"), usual = try pixels(large(refused))
        ProcessGraphStyle.take(.init(graphsHaveText: false))
        XCTAssertEqual(try pixels(large(refused)), usual)
    }

    /// #3575: older values are drawn, and no new ones come.
    func testASentenceAboutOlderValuesStaysAndAValueGoes() throws {
        usualAfter()
        let old = Array(wave.prefix(60)) + [nil, nil]
        func picture(_ corner: String, isWhy: Bool, hasSpan: Bool = true) throws -> Data {
            var data = data(old, corner: corner)
            (data.cornerSaysWhy, data.showsSpan) = (isWhy, hasSpan)
            return try pixels(large(data))
        }
        let sentence = try picture("Not told: macOS refuses", isWhy: true, hasSpan: false), empty = try picture("", isWhy: false, hasSpan: false)
        XCTAssertNotEqual(sentence, empty)
        ProcessGraphStyle.take(.init(graphsHaveText: false))
        XCTAssertEqual(try picture("Not told: macOS refuses", isWhy: true), sentence, "it stays, the time goes")
        XCTAssertEqual(try picture("42.0%", isWhy: false), empty, "a value goes")
    }

    func testTheHighestValueGoesAndComesBack() throws {
        usualAfter()
        let usual = try pixels(large(data(wave)))
        ProcessGraphStyle.take(.init(graphsHavePeak: false))
        let without = try pixels(large(data(wave)))
        XCTAssertNotEqual(without, usual)
        ProcessGraphStyle.take(.init(graphsHaveText: false, graphsHavePeak: false))
        XCTAssertNotEqual(try pixels(large(data(wave))), without, "the text is a switch of its own")
        XCTAssertTrue((large(data(wave)).accessibilityValue() as? String)?.contains("highest 90.0%") == true)
        ProcessGraphStyle.take(.init())
        XCTAssertEqual(try pixels(large(data(wave))), usual)
    }

    func testTheSummaryAndACoreKeepTheirNamesAndLoseTheirValues() throws {
        usualAfter()
        let size = NSSize(width: 400, height: 90)
        func summary(_ lines: [String]) throws -> Data {
            let view = SystemGraphView(data(wave, corner: ""), style: .large)
            view.show(data(wave, corner: ""), lines)
            return try pixels(view, size)
        }
        func view(_ text: SystemCoreText, number: Int, _ values: [Double?]) -> SystemCoreView {
            let view = SystemCoreView(data(values))
            view.show(data(values), SystemCore(place: 0, kind: nil, number: number), text)
            view.frame = NSRect(x: 0, y: 0, width: 240, height: 120)        // VoiceOver says what is visible
            return view
        }
        func core(_ text: SystemCoreText, number: Int = 1, _ values: [Double?]? = nil) throws -> Data { try pixels(view(text, number: number, values ?? wave)) }
        func said() -> [String?] { [view(.line, number: 1, wave).accessibilityLabel(), view(.line, number: 1, wave).accessibilityValue() as? String] }
        let voice = said()
        ProcessGraphStyle.take(.init(graphsHaveText: false))
        let named = try summary([]), empty = try core(.none)
        XCTAssertEqual(try summary(["30.0%", "9.0 GB"]), named)
        // #3575: which core it is stays, where it stood before.
        let name = try core(.line)
        XCTAssertNotEqual(name, empty)
        XCTAssertNotEqual(name, try core(.line, number: 2), "its own name")
        XCTAssertEqual(try core(.stack), name, "no value under it")
        for text in [SystemCoreText.use, .whole] { XCTAssertEqual(try core(text), empty, "\(text): no room for a name, so nothing new") }
        XCTAssertEqual(said(), voice)
        XCTAssertEqual(voice.first, "Core 1")
        ProcessGraphStyle.take(.init())
        XCTAssertNotEqual(try summary(["30.0%", "9.0 GB"]), named)
        XCTAssertNotEqual(try core(.line), empty)
        XCTAssertNotEqual(try core(.line), name, "with its value")
        XCTAssertNotEqual(try core(.use), empty)
    }

    // MARK: the scale

    func testAFixedScaleGoesToTheWholeAndAValueAboveItStaysInside() {
        usualAfter()
        let size = CGSize(width: 200, height: 101), high = data([2, 6], most: 4)
        XCTAssertEqual(high.plot(size).top, 10, "by itself")
        let plot = high.plot(size, isFixed: true)
        XCTAssertEqual(plot.top, 4)
        XCTAssertEqual(plot.runs.joined().map(\.total), [51, 1], "at the upper edge, not over it")
        XCTAssertEqual(plot.highest?.value, 6, "its number is the true one")
        for most in [nil, 0, -1, .nan, .infinity] as [Double?] {
            XCTAssertEqual(data([2, 6], most: most).plot(size, isFixed: true).top, 10, "\(String(describing: most))")
        }
        let view = large(high)
        view.frame = NSRect(origin: .zero, size: size)
        XCTAssertEqual(view.plot.top, 10)
        ProcessGraphStyle.take(.init(graphsAreFixed: true))
        view.look(at: ThemeStore.shared.generation)
        XCTAssertEqual(view.plot.top, 4, "the same view")
        ProcessGraphStyle.take(.init())
        view.look(at: ThemeStore.shared.generation)
        XCTAssertEqual(view.plot.top, 10)
    }

    func testTheGraphsOfOneProgramAndTheNumberAtTheirEdge() {
        let all = ProcessPerformance().all
        XCTAssertEqual(all.map(\.title), ["CPU per Core", "Memory", "Disk", "Network", "GPU"])
        XCTAssertEqual(all.map(\.most), [ProcessFormat.cores, Double(SystemFacts.current.physicalMemory), nil, nil, nil])
        XCTAssertEqual(all.first?.edge(width: 400), "100%")
        XCTAssertEqual(all.first?.edge(width: 400, isFixed: true), StatsFormat.percent(ProcessFormat.cores))
        XCTAssertEqual(all.dropFirst(2).first?.edge(width: 400, isFixed: true), "1.0 MB/s")
    }

    func testWhereTheScaleHasNothingToChangeTheEntryIsGreyAndSaysWhy() throws {
        usualAfter()
        var turned: [ProcessGraphSwitch] = []
        ProcessGraphStyle.turn = { turned.append($0) }
        addTeardownBlock { @MainActor in ProcessGraphStyle.turn = ProcessGraphStyle.usualTurn }
        var reading = SystemReading(machine: FakeMac.machine)
        reading.latest.swapTotal = 1_024
        func scale(_ section: SystemSection) -> NSMenuItem? { ProcessGraphSwitch.menu(section.series(reading)).items.last }
        XCTAssertEqual([SystemSection.cpu, .memory, .gpu].map { scale($0)?.toolTip }, Array(repeating: ProcessGraphSwitch.isAlways, count: 3))
        XCTAssertEqual([SystemSection.disk, .network].map { scale($0)?.toolTip }, Array(repeating: ProcessGraphSwitch.hasNone, count: 2))
        XCTAssertEqual([SystemSection.cpu, .disk, .swap].map { scale($0)?.isEnabled }, [false, false, true])
        XCTAssertEqual(scale(.cpu)?.state, .off)
        ProcessGraphStyle.take(.init(graphsAreFixed: true))
        XCTAssertEqual([scale(.cpu)?.state, scale(.swap)?.state], [.on, .on], "one setting, also where it is grey")
        let menu = ProcessGraphSwitch.menu(SystemSection.swap.series(reading))
        XCTAssertEqual(menu.items.map(\.title), ["Text in Graphs", "Highest Value", "Fixed Scale"])
        XCTAssertEqual(menu.items.map(\.state), [.on, .on, .on])
        for item in menu.items { (item as? ProcessMenuItem)?.press() }
        XCTAssertEqual(turned, [.text, .peak, .fixed])
    }

    // MARK: the setting

    func testWithoutTheMainWindowTheChoiceIsKeptForTheNextOne() {
        let keys = ["processInspectorGraphText", "processInspectorGraphPeak", "processInspectorGraphFixed"]
        let before = keys.map { Preferences.defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { Preferences.defaults.set(value, forKey: key) } }
        for key in keys { Preferences.defaults.removeObject(forKey: key) }
        usualAfter()
        let main = ProcessInspectorWindow(), generation = ThemeStore.shared.generation
        for one in ProcessGraphSwitch.allCases { main.turn(one) }
        XCTAssertEqual(ProcessGraphStyle.shown, .init(hasText: false, hasPeak: false, isFixed: true))
        XCTAssertEqual(ThemeStore.shared.generation, generation + 3, "drawn anew once for each")
        let next = main.makeModel()         // the app's own; never started
        XCTAssertEqual(ProcessGraphSwitch.allCases.map { next.frame.settings[keyPath: $0.path] }, [false, false, true])
        XCTAssertEqual(ThemeStore.shared.generation, generation + 3, "the same choice draws nothing")
        next.stop()
        for one in ProcessGraphSwitch.allCases { main.turn(one) }
        XCTAssertEqual(ProcessGraphStyle.shown, .init())
        XCTAssertEqual(Preferences.processInspectorFrame.graphsAreFixed, false)
    }

    // MARK: the swap

    func testTheSwapSaysOfHowMuch() {
        var reading = SystemReading(machine: FakeMac.machine)
        func texts() -> [String] {
            let rows = SystemFigures.memory(reading).last?.rows ?? []
            return rows.prefix(2).map { "\($0.name) \($0.value)" } + [SystemMemoryPage.graphs(reading).swap.corner]
        }
        let dash = ProcessCellContent.dash
        XCTAssertEqual(texts(), ["Swap used \(dash)", "Swap size \(dash)", dash], "not read")
        reading.samples = [MacSample(time: Date(timeIntervalSince1970: 0), memoryUsed: 1, swapUsed: 0)]
        reading.latest.swapTotal = 0
        XCTAssertEqual(texts(), ["Swap used 0 KB", "Swap size None", "0 KB"], "a Mac without swap")
        XCTAssertTrue(SystemSection.swap.series(reading).most == nil)
        reading.latest.swapTotal = 2 * 1_073_741_824
        XCTAssertEqual(texts(), ["Swap used 0 KB", "Swap size 2 GB", "0 KB / 2 GB"])
        reading.samples = [MacSample(time: Date(timeIntervalSince1970: 0), memoryUsed: 1, swapUsed: 1.5 * 1_073_741_824)]
        XCTAssertEqual(texts(), ["Swap used 1.5 GB", "Swap size 2 GB", "1.5 GB / 2 GB"])
        XCTAssertEqual(SystemSection.swap.series(reading).most, 2 * 1_073_741_824)
    }
}
