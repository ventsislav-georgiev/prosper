import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3147: made-up answers of a disk, as the 512 bytes it gives.
final class FakeHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var _reads = 0, _onMain = 0, _held = false, _smart: DiskSMART?
    var time = 1_000.0
    init(_ smart: DiskSMART? = FakeHealth.smart()) { _smart = smart }
    var reads: Int { lock.withLock { _reads } }
    var onMain: Int { lock.withLock { _onMain } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var smart: DiskSMART? { get { lock.withLock { _smart } } set { lock.withLock { _smart = newValue } } }
    func read() -> DiskSMART? {
        lock.withLock { _reads += 1; if Thread.isMainThread { _onMain += 1 } }
        while held { usleep(1_000) }
        return smart
    }

    static func page(warning: UInt8 = 0, kelvin: UInt16 = 309, spare: UInt8 = 100, limit: UInt8 = 99, used: UInt8 = 2, read: UInt64 = 190_000_000,
                     written: UInt64 = 120_000_000, cycles: UInt32 = 431, hours: UInt32 = 5_112, unsafe: UInt32 = 12, errors: UInt32 = 0) -> [UInt8] {
        var page = [UInt8](repeating: 0, count: 512)
        (page[0], page[3], page[4], page[5]) = (warning, spare, limit, used)
        func put(_ value: UInt64, _ at: Int, _ count: Int) { for n in 0..<count { page[at + n] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(n))) } }
        put(UInt64(kelvin), 1, 2)
        put(read, 32, 8); put(written, 48, 8)
        for (value, at) in [(cycles, 112), (hours, 128), (unsafe, 144), (errors, 160)] { put(UInt64(value), at, 4) }
        return page
    }
    static func smart(warning: UInt8 = 0) -> DiskSMART? { DiskSMART.decode(logPage: page(warning: warning)) }
}

/// #3147: the health of the disk: what the page of bytes says, when it is read, the box and System Stats. No window is shown,
/// nothing is written; one row reads this Mac and also passes on one whose disk tells nothing.
@MainActor
final class SystemInfoDiskTests: XCTestCase {
    private let dash = ProcessCellContent.dash
    private func model(_ mac: FakeMac, _ health: FakeHealth, page: String = "Disk") -> SystemInfoModel {
        SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail() }, page: page, health: { health.read() }, clock: { health.time })
    }
    private func smart(_ page: [UInt8]) throws -> DiskSMART { try XCTUnwrap(DiskSMART.decode(logPage: page)) }

    // MARK: the bytes

    func testAHealthyPage() throws {
        let healthy = try smart(FakeHealth.page())
        XCTAssertTrue(healthy.warning.isEmpty && healthy.spare == 100 && healthy.spareLimit == 99 && healthy.percentUsed == 2)
        XCTAssertTrue(SystemHealthText.warning(healthy) == nil)
        XCTAssertEqual(SystemFigures.health(healthy).map { "\($0.name): \($0.value)" }, [
            "Health: 98%", "Spare: 100%", "Temperature: \(StatsFormat.tempDetail(36))", "Written in its life: \(StatsFormat.bytes(120_000_000 * 512_000))",
            "Read in its life: \(StatsFormat.bytes(190_000_000 * 512_000))", "Hours on: 5112 h", "Times switched on: 431", "Not shut down properly: 12", "Errors: 0",
        ])
        XCTAssertTrue(SystemFigures.health(healthy).allSatisfy { $0.tip.contains("as the disk itself tells it") })
        XCTAssertTrue(SystemFigures.health(healthy).dropFirst().first?.tip.contains("Its limit is 99%") == true)
        XCTAssertEqual(SystemFigures.health(nil).map(\.value), Array(repeating: dash, count: 9), "not read yet")
    }

    func testEveryWarningIsSaidInWords() {
        let words: [(UInt8, String)] = [(1, "spare below its limit"), (2, "temperature out of range"), (4, "less reliable"),
                                        (8, "can only be read"), (16, "backup of memory failed"), (32, "of a kind not known")]
        for (bit, text) in words {
            XCTAssertEqual(FakeHealth.smart(warning: bit).flatMap(SystemHealthText.warning), "Warning: \(text). Make sure you have a backup.")
        }
        let all = FakeHealth.smart(warning: 0xFF).flatMap(SystemHealthText.warning) ?? ""
        XCTAssertTrue(words.allSatisfy { all.contains($0.1) }, all)
    }

    func testOddPages() throws {
        let worn = try smart(FakeHealth.page(warning: 1, spare: 7, limit: 10, used: 104))
        XCTAssertTrue(worn.healthPercent == 0 && worn.percentUsed == 104 && worn.spare == 7 && worn.spareLimit == 10 && worn.warning == .spare)
        XCTAssertTrue(SystemFigures.health(worn).first?.tip.contains("104%") == true)
        XCTAssertTrue(SystemHealthText.warning(try smart(FakeHealth.page(spare: 7, limit: 10))) == nil, "only the disk itself warns")
        XCTAssertTrue(DiskSMART.decode(logPage: Array(FakeHealth.page().prefix(511))) == nil, "cut short")
        XCTAssertTrue(DiskSMART.decode(logPage: [UInt8](repeating: 0, count: 512)) == nil, "all 0 is not a healthy disk")
        let strange = SystemFigures.health(try smart(FakeHealth.page(kelvin: 0, written: .max)))
        XCTAssertEqual(strange.filter { $0.value == dash }.map(\.name), ["Temperature", "Written in its life"])
    }

    // MARK: the rhythm

    func testReadOnOpeningAndThenEachMinuteWhileSeen() async throws {
        let mac = FakeMac(), health = FakeHealth(), model = model(mac, health, page: "")
        func pause() async throws { try await Task.sleep(for: .milliseconds(20)) }
        func tick(isTold: Bool = true) async throws {
            let before = model.reading.taken
            mac.tick()
            if isTold { await eventually("told") { model.reading.taken > before } }
            try await pause()
        }
        model.start()
        try await tick()
        XCTAssertEqual(health.reads, 0, "the summary")
        model.turn(to: "CPU")
        try await tick()
        XCTAssertEqual(health.reads, 0, "another page")
        model.turn(to: "Disk")
        await eventually("read at once, without a tick") { model.reading.health?.smart != nil }
        XCTAssertEqual([health.reads, health.onMain], [1, 0])
        for _ in 0..<3 { health.time += 19; try await tick() }
        XCTAssertEqual(health.reads, 1, "57 seconds")
        model.turn(to: "CPU")
        model.turn(to: "Disk")
        try await pause()
        XCTAssertEqual(health.reads, 1, "back within the minute")
        XCTAssertTrue(model.reading.health?.smart != nil, "and what was told is there")
        // Another answer each time: when it is there, the reading is over and the next one can begin.
        health.smart = FakeHealth.smart(warning: 1)
        health.time += 3
        try await tick()
        await eventually("a minute later") { model.reading.health?.smart?.warning == .spare }
        XCTAssertEqual(health.reads, 2)
        model.turn(to: "Memory")
        health.time += 100
        try await tick()
        XCTAssertEqual(health.reads, 2, "on another page")
        health.smart = FakeHealth.smart(warning: 2)
        model.turn(to: "Disk")
        await eventually("read") { model.reading.health?.smart?.warning == .temperature }
        XCTAssertEqual(health.reads, 3)
        model.isCovered = true
        health.time += 100
        try await tick(isTold: false)
        XCTAssertEqual(health.reads, 3, "hidden")
        model.isCovered = false
        await eventually("seen again") { health.reads == 4 }
        try await pause()
        model.stop()
        health.time += 100
        try await tick(isTold: false)
        XCTAssertEqual([health.reads, health.onMain], [4, 0], "closed")
    }

    func testASlowOneIsNotAskedTwiceAndOneClosedMeanwhileIsDropped() async throws {
        let mac = FakeMac(), health = FakeHealth(), model = model(mac, health)
        defer { health.held = false }
        health.held = true
        model.start()
        await eventually("asked") { health.reads == 1 }
        health.time += 100
        for _ in 0..<3 { mac.tick() }
        await eventually("told") { model.reading.taken == 3 }
        XCTAssertEqual(health.reads, 1)
        model.stop()
        health.held = false
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(model.reading.health == nil)
    }

    func testOneFailureLeavesWhatWasTold() async throws {
        let mac = FakeMac(), health = FakeHealth(), model = model(mac, health)
        model.start()
        await eventually("told") { model.reading.health?.smart != nil }
        health.smart = nil
        health.time += 60
        mac.tick()
        await eventually("asked again") { health.reads == 2 }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(model.reading.health?.smart != nil)
        health.smart = FakeHealth.smart(warning: 4)
        health.time += 60
        mac.tick()
        await eventually("the new one") { model.reading.health?.smart?.warning == .reliability }
        model.stop()
    }

    func testADiskThatTellsNothing() async {
        let mac = FakeMac(), health = FakeHealth(nil), model = model(mac, health)
        XCTAssertTrue(model.reading.health == nil)
        model.start()
        await eventually("asked") { model.reading.health != nil }
        XCTAssertTrue(model.reading.health == SystemHealth(smart: nil))
        model.stop()
    }

    // MARK: the network page after a long time hidden

    func testTheAdaptersAreThereAtOnceWhenTheWindowIsSeenAgain() async throws {
        let mac = FakeMac(), history = mac.history(), main = history.hold()
        let model = SystemInfoModel(history: history, machine: FakeMac.machine, read: { _ in SystemDetail(links: FakeMac.links) }, page: "Network")
        model.start()
        for _ in 0..<2 { mac.tick() }
        await eventually("told") { model.reading.taken == 2 && !SystemAdapter.all(model.reading).isEmpty }
        let before = SystemAdapter.all(model.reading), bytes = SystemFigures.network(model.reading).last?.rows
        model.isCovered = true
        for _ in 0..<600 { mac.tick() }
        model.isCovered = false
        await eventually("the links, without a tick") { model.reading.detail.links != nil }
        XCTAssertEqual(model.reading.taken, 602)
        XCTAssertEqual(SystemAdapter.all(model.reading), before)
        XCTAssertEqual(SystemFigures.network(model.reading).last?.rows, bytes)
        XCTAssertFalse(bytes?.contains { $0.value == dash } ?? true)
        model.stop()
        main.release()
    }

    // MARK: the page

    private func host(_ model: SystemInfoModel, _ size: NSSize, still: Bool = true) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        host.sizingOptions = []         // as in the real window: a text of two lines makes it no higher
        window.contentView = host
        return (window, host)
    }
    private func graphs(_ view: NSView) -> [ProcessGraphView] { (view as? ProcessGraphView).map { [$0] } ?? (view is SystemRowView ? [] : view.subviews.flatMap(graphs)) }

    func testNothingIsCutInTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let worst = FakeHealth.page(warning: 0xFF, kelvin: 383, spare: 255, limit: 255, used: 255, read: 200_000_000_000, written: 200_000_000_000,
                                    cycles: 9_999_999, hours: 999_999, unsafe: 999_999, errors: 999_999_999)
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let least = SystemInfoWindow.contentMinSize(scale: CGFloat(size)), room = least.width - SystemRowView.width - 2 * sz(3) - 2 - 2 * sz(7)
            func width(_ view: some View) -> CGFloat { NSHostingView(rootView: view).fittingSize.width }
            XCTAssertLessThanOrEqual(SystemHealthBox.width + 1, room, "\(size)")
            for rows in SystemHealthBox.columns(try smart(worst)) {
                for row in rows { XCTAssertLessThanOrEqual(width(SystemFigureLine(row: row).fixedSize()) + 1, SystemHealthBox.columnWidth, "\(row.name) at \(size)") }
            }
            let inside = SystemHealthBox.width - 2 * sz(6)
            for text in [SystemHealthText.none, SystemHealthText.calm] { XCTAssertLessThanOrEqual(width(Text(text).font(Neon.font(11)).fixedSize()) + 1, inside) }
            // One warning is one line.
            for bit in [1, 2, 4, 8, 16, 32] as [UInt8] {
                let text = FakeHealth.smart(warning: bit).flatMap(SystemHealthText.warning) ?? ""
                XCTAssertLessThanOrEqual(width(SystemHealthWarning(text: text).fixedSize()) + 1, inside, "\(text) at \(size)")
            }
            for (health, still) in [(FakeHealth(), true), (FakeHealth(try smart(worst)), false), (FakeHealth(nil), true)] {
                let mac = FakeMac(), model = model(mac, health), (window, view) = host(model, least, still: still)
                (mac.hasPower, mac.hasBattery, mac.hasHeat) = (true, true, true)
                defer { window.contentView = nil }
                model.start()
                mac.tick()
                await eventually("told") { model.reading.taken == 1 && model.reading.health != nil }
                for _ in 0..<6 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(view.bounds.width, least.width, accuracy: 1, "a long text makes the window no wider")
                XCTAssertEqual(view.bounds.height, least.height, accuracy: 1, "and no higher")
                let all = graphs(view)
                XCTAssertEqual(all.count, 2)
                for graph in all {
                    let frame = graph.convert(graph.bounds, to: view)
                    XCTAssertGreaterThanOrEqual(frame.height, sz(60), "\(size)")
                    XCTAssertTrue(view.bounds.contains(frame), "\(size): \(frame)")
                }
                let box = NSHostingView(rootView: SystemHealthBox(health: model.reading.health).frame(width: SystemHealthBox.width)).fittingSize.height
                let lowest = all.map { $0.convert($0.bounds, to: view) }.map { view.isFlipped ? view.bounds.height - $0.maxY : $0.minY }.min() ?? 0
                XCTAssertGreaterThanOrEqual(lowest, box + sz(7), "the box has all its height at \(size)")
                model.stop()
            }
        }
    }

    func testSystemStatsSaysTheWarningOnlyWhenThereIsOne() {
        func height(_ smart: DiskSMART?) -> CGFloat {
            let store = StatsStore(style: .default)
            store.snapshot.disk = DiskSample(readBytesPerSec: 0, writeBytesPerSec: 0, totalRead: 0, totalWritten: 0, volumes: [], smart: smart)
            return NSHostingView(rootView: StatsPopupView(module: .disk, store: store)).fittingSize.height
        }
        XCTAssertGreaterThan(height(FakeHealth.smart(warning: 4)), height(FakeHealth.smart()) + 5)
        XCTAssertGreaterThan(height(FakeHealth.smart()), height(nil))
    }

    // MARK: this Mac

    /// Sane or none: the Macs of CI are virtual. Only reading; the costs are for the report.
    func testTheRealDiskIsSaneOrSaysNothing() {
        let start = NetworkReader.monotonicSeconds(), first = NVMeSMART.readStartDisk(), once = NetworkReader.monotonicSeconds() - start
        let again = NetworkReader.monotonicSeconds()
        for _ in 0..<10 { _ = NVMeSMART.readStartDisk() }
        print("COST smart first \(Int(once * 1_000_000)) us, then \(Int((NetworkReader.monotonicSeconds() - again) * 100_000)) us each, told \(first != nil)")
        XCTAssertEqual(SystemInfoWindow().makeModel().readHealth() != nil, first != nil, "the window's own reader")
        guard let first else { return }
        XCTAssertTrue((0...100).contains(first.healthPercent) && (0...100).contains(first.spare) && (0...100).contains(first.spareLimit) && first.percentUsed >= 0)
        XCTAssertGreaterThan(first.totalWritten, 0)
        print("SMART spare \(first.spare) limit \(first.spareLimit) used \(first.percentUsed) warning \(first.warning.rawValue)")
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3147"), cacheDir: tempDir("3147-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for (theme, name, smart) in [("dark", "disk-health", FakeHealth.smart()), ("light", "disk-health", FakeHealth.smart()), ("dark", "disk-health-small", FakeHealth.smart()),
                                     ("dark", "disk-warning", DiskSMART.decode(logPage: FakeHealth.page(warning: 5, spare: 7, limit: 10, used: 104))), ("dark", "disk-none", nil), ("dark", "moving", FakeHealth.smart())] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let mac = FakeMac(), scale = ThemeRuntime.scale, model = model(mac, FakeHealth(smart))
            (mac.hasPower, mac.hasBattery, mac.hasHeat) = (true, true, true)
            let size = name.hasSuffix("small") ? SystemInfoWindow.contentMinSize(scale: scale) : NSSize(width: 900 * scale, height: 590 * scale)
            let (window, view) = host(model, size)
            view.appearance = NSApp?.appearance
            defer { window.contentView = nil }
            model.start()
            for n in 0..<420 {
                let wave = max(0, sin(Double(n) / 31) + sin(Double(n) / 9) / 4), other = max(0, sin(Double(n) / 47 + 1))
                (mac.read, mac.written) = (2e6 + wave * 9e7, 5e5 + other * 6e7)
                (mac.system, mac.user) = (0.05 + wave / 10, 0.1 + wave / 4)
                mac.tick()
            }
            await eventually("told") { model.reading.taken == 420 && model.reading.health != nil }
            if name == "moving", model.begin("Disk") { model.drag(down: 148, to: 3) }
            for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = size
            view.cacheDisplay(in: view.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-\(theme)-\(name).png"))
            model.stop()
        }
    }
}
