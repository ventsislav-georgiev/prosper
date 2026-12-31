import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3137: the network and the GPU of the Mac: the readers, the history, the two pages. No window is shown, all numbers
/// are made up; one row reads this Mac and asserts only that the readers answer.
@MainActor
final class SystemInfoNetworkGPUTests: XCTestCase {
    /// Counters as the kernel would give them.
    private final class Wire: @unchecked Sendable {
        var time = 100.0, all: [NetworkCounter]? = []
        func set(_ adapters: [(String, UInt32, UInt32, UInt32)]) {
            all = adapters.map { NetworkCounter(id: .init(name: $0.0, index: $0.1), received: $0.2, sent: $0.3) }
        }
        func reader(longest: Double = 5) -> NetworkReader {
            NetworkReader(now: { self.time }, link: false, longest: longest, counters: { self.all })
        }
    }

    // MARK: the counters

    func testEachAdapterIsRatedAndTheSumIsTheirs() throws {
        let wire = Wire()
        var reader = wire.reader()
        wire.set([("en0", 4, 1_000, 500), ("en8", 9, 100, 100)])
        let first = try reader.read()
        XCTAssertFalse(first.isKnown, "nothing before it")
        XCTAssertTrue(first.adapters.allSatisfy { $0.receive == nil && $0.send == nil && $0.hasMoved })
        wire.time += 2
        wire.set([("en0", 4, 5_000, 1_500), ("en8", 9, 300, 100)])
        let next = try reader.read()
        XCTAssertTrue(next.isKnown)
        XCTAssertEqual([next.downloadBytesPerSec, next.uploadBytesPerSec], [2_100, 500])
        XCTAssertEqual(next.adapters.compactMap(\.receive), [2_000, 100])
        XCTAssertEqual(next.adapters.compactMap(\.receive).reduce(0, +), next.downloadBytesPerSec)
        XCTAssertEqual(next.adapters.map(\.received).reduce(0, +), next.totalDownloaded)
    }

    func testATurnOverIsRightAndANewStartIsAGap() throws {
        let wire = Wire()
        var reader = wire.reader()
        wire.set([("en0", 4, .max - 999, 3_000_000_000)])
        _ = try reader.read()
        wire.time += 1
        wire.set([("en0", 4, 1_000, 3_000_000_010)])
        var now = try reader.read()
        XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [2_000, 10])
        wire.time += 1
        wire.set([("en0", 4, 500, 20)])
        now = try reader.read()
        XCTAssertFalse(now.isKnown, "it began again: no gigabytes")
        XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [0, 0])
        XCTAssertTrue(now.adapters.last?.send == nil && now.adapters.last?.receive == nil)
        XCTAssertEqual([now.totalDownloaded, now.totalUploaded], [2_000, 10])
    }

    /// 10 Gbps read each second, and 1 Gbps read each 10 seconds: 1.25 GB between two readings, a turn-over every fourth.
    func testATurnOverWithManyBytesIsNoGap() throws {
        for seconds in [1.0, 10] {
            let wire = Wire()
            var reader = wire.reader(longest: .infinity), received: UInt32 = 0, sent: UInt32 = 0
            for turn in 0..<12 {
                wire.set([("en0", 4, received, sent)])
                let now = try reader.read()
                if turn > 0 { XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [1_250_000_000 / seconds, 2_000_000 / seconds], "\(turn)") }
                wire.time += seconds
                (received, sent) = (received &+ 1_250_000_000, sent &+ 2_000_000)
            }
        }
    }

    func testAnAdapterThatComesGoesAndComesBackIsNoPeak() throws {
        let wire = Wire()
        var reader = wire.reader()
        func read(_ adapters: [(String, UInt32, UInt32, UInt32)]) throws -> NetworkSample {
            wire.time += 1
            wire.set(adapters)
            return try reader.read()
        }
        _ = try read([("en0", 4, 1_000, 0)])
        XCTAssertEqual(try read([("en0", 4, 2_000, 0), ("en8", 9, 3_500_000_000, 7)]).downloadBytesPerSec, 1_000, "it counts from here on")
        XCTAssertEqual(try read([("en0", 4, 3_000, 0), ("en8", 9, 3_500_000_100, 7)]).downloadBytesPerSec, 1_100)
        XCTAssertEqual(try read([("en0", 4, 4_000, 0)]).downloadBytesPerSec, 1_000)
        let back = try read([("en0", 4, 5_000, 0), ("en8", 12, 50, 0)])
        XCTAssertEqual(back.downloadBytesPerSec, 1_000)
        XCTAssertEqual(back.adapters.last?.received, 100, "its bytes go on")
        // Made again within a second: another index, though the name is the same.
        XCTAssertEqual(try read([("en0", 4, 6_000, 0), ("en8", 13, 10, 0)]).downloadBytesPerSec, 1_000)
        XCTAssertEqual(try read([]).downloadBytesPerSec, 0, "no adapter")
        wire.all = nil
        XCTAssertThrowsError(try reader.read())
    }

    func testASleepIsNotCounted() throws {
        let wire = Wire()
        var reader = wire.reader()
        wire.set([("en0", 4, 0, 0)])
        _ = try reader.read()
        wire.time += 3_600
        wire.set([("en0", 4, 2_000_000_000, 0)])
        let after = try reader.read()
        XCTAssertFalse(after.isKnown)
        XCTAssertEqual(after.totalDownloaded, 0)
        wire.time += 1
        wire.set([("en0", 4, 2_000_000_300, 0)])
        XCTAssertEqual(try reader.read().downloadBytesPerSec, 300)
    }

    // MARK: #3139: what travels inside another adapter

    func testATunnelIsNotCountedTwice() throws {
        let wire = Wire()
        var reader = wire.reader()
        wire.set([("utun3", 20, 500, 70), ("en0", 4, 900, 80)])
        _ = try reader.read()
        wire.time += 1
        wire.set([("utun3", 20, 1_000_500, 10_070), ("en0", 4, 1_100_900, 11_080)])
        let now = try reader.read()
        XCTAssertTrue(now.isKnown)
        XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [1_100_000, 11_000])
        XCTAssertEqual([now.totalDownloaded, now.totalUploaded], [1_100_000, 11_000])
        XCTAssertEqual(now.adapters, [
            NetworkAdapter(name: "utun3", receive: 1_000_000, send: 10_000, received: 1_000_000, sent: 10_000, isInside: true),
            NetworkAdapter(name: "en0", receive: 1_100_000, send: 11_000, received: 1_100_000, sent: 11_000),
        ], "each line keeps its own")
    }

    func testABridgeIsCountedByItsMembers() throws {
        let wire = Wire()
        var reader = wire.reader()
        wire.set([("bridge0", 8, 0, 0), ("en1", 5, 0, 0), ("en2", 6, 0, 0)])
        _ = try reader.read()
        wire.time += 1
        wire.set([("bridge0", 8, 700, 50), ("en1", 5, 400, 30), ("en2", 6, 300, 20)])
        let now = try reader.read()
        XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [700, 50])
        XCTAssertEqual(now.adapters.map(\.isInside), [true, false, false])
    }

    func testATunnelNeverMakesTheSumUnknown() throws {
        let wire = Wire()
        var reader = wire.reader(), received: UInt32 = 0
        func read(_ tunnel: (index: UInt32, received: UInt32, sent: UInt32)?, en0 fixed: UInt32? = nil) throws -> NetworkSample {
            wire.time += 1
            received = fixed ?? received + 1_000
            wire.set([("en0", 4, received, received)] + (tunnel.map { [("utun3", $0.index, $0.received, $0.sent)] } ?? []))
            return try reader.read()
        }
        func sum(_ now: NetworkSample, _ what: String) {
            XCTAssertTrue(now.isKnown, what)
            XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [1_000, 1_000], what)
        }
        _ = try read(nil, en0: 3_000_000_000)
        sum(try read((9, 3_000_000_000, 3_000_000_000)), "it comes")
        sum(try read(nil), "it goes")
        sum(try read((10, 3_000_000_000, 3_000_000_000)), "it comes back")
        let again = try read((10, 20, 20))
        sum(again, "it begins again")
        XCTAssertTrue(again.adapters.last?.name == "utun3" && again.adapters.last?.receive == nil, "its own speed is not known")
        sum(try read((10, .max - 99, 40)), "4 GB in a second")
        let over = try read((10, 100, 60))
        sum(over, "it turns over")
        XCTAssertEqual(over.adapters.last?.receive, 200)
        XCTAssertFalse(try read((10, 200, 80), en0: 5).isKnown, "en0 begins again")
    }

    func testOnlyATunnelIsAKnownZero() throws {
        let wire = Wire()
        var reader = wire.reader()
        wire.set([("utun3", 9, 0, 0)])
        _ = try reader.read()
        wire.time += 1
        wire.set([("utun3", 9, 5_000, 600)])
        let now = try reader.read()
        XCTAssertTrue(now.isKnown)
        XCTAssertEqual([now.downloadBytesPerSec, now.uploadBytesPerSec], [0, 0])
        XCTAssertEqual([now.totalDownloaded, now.totalUploaded], [0, 0])
        XCTAssertEqual(now.adapters.last?.receive, 5_000)
    }

    func testWhichAdaptersAreInsideAnother() {
        for name in ["utun0", "utun12", "ipsec0", "ppp0", "gif0", "stf0", "bridge0", "bridge100", "bond0", "vlan0", "vmenet0", "feth0", "tun0", "tap1", "utun"] {
            XCTAssertTrue(NetworkAdapter.isInside(name), name)
        }
        for name in ["en0", "en12", "awdl0", "llw0", "ap1", "anpi0", "pdp_ip0", "tunnel0", "entun1", "tapes0", "xyz3", "0utun", "7", ""] {
            XCTAssertFalse(NetworkAdapter.isInside(name), name)
        }
    }

    func testALinkIsUpOnlyWithItsCable() {
        let up = IFF_UP | IFF_RUNNING
        XCTAssertEqual(NetworkLinks.link(name: "Ethernet", flags: up, bits: 10_000_000_000, isActive: false), NetworkLink(name: "Ethernet", isConnected: false))
        XCTAssertEqual(NetworkLinks.link(name: "Ethernet", flags: up, bits: 10_000_000_000, isActive: true).speed, 10_000_000_000)
        XCTAssertEqual(NetworkLinks.link(name: nil, flags: up, bits: 0, isActive: nil), NetworkLink(isConnected: true), "a tunnel")
        XCTAssertEqual(NetworkLinks.link(name: nil, flags: IFF_UP, bits: 0, isActive: nil).isConnected, false)
    }

    // MARK: the history

    func testOnlyWhoAsksIsReadFor() {
        let mac = FakeMac(), history = mac.history(), main = history.hold()
        mac.tick()
        mac.tick()
        XCTAssertEqual([mac.networkReads, mac.gpuReads], [0, 0], "the main window")
        XCTAssertTrue(history.samples().latest.hasGPU == nil)
        let system = history.hold([.network, .gpu])
        XCTAssertEqual(mac.starts, 1)
        mac.tick()
        XCTAssertEqual([mac.networkReads, mac.gpuReads], [1, 1])
        XCTAssertTrue(history.samples().samples.last?.netReceived == nil, "#3429: it would be over the time that nobody asked")
        mac.tick()
        XCTAssertEqual(history.samples().samples.last?.netReceived, 3_000_000)
        XCTAssertEqual(history.samples().samples.last?.gpuMemory, Double(2 << 30))
        system.release()
        mac.tick()
        XCTAssertEqual([mac.networkReads, mac.gpuReads], [2, 2])
        let now = history.samples()
        XCTAssertTrue(now.samples.last?.cpuUser != nil && now.samples.last?.netReceived == nil && now.samples.last?.gpu == nil, "a gap, no 0")
        XCTAssertTrue(now.latest.network?.adapters.count == 3 && now.latest.gpu != nil && now.latest.networkSince != nil, "#3147: the last known table stays")
        main.release()
    }

    func testOneReaderFailsAndTheOthersGoOn() {
        let mac = FakeMac(), history = mac.history(), token = history.hold([.network, .gpu])
        mac.tick()
        mac.networkFails = true
        mac.tick()
        var last = history.samples().samples.last
        XCTAssertTrue(last?.netReceived == nil && last?.gpu == 0.4 && last?.diskRead != nil)
        (mac.networkFails, mac.hasGPU) = (false, false)
        mac.tick()
        last = history.samples().samples.last
        XCTAssertTrue(last?.gpu == nil && last?.gpuMemory == nil && last?.netSent == 250_000)
        (mac.hasGPU, mac.gpu) = (true, GPUSample(utilization: 0, name: "x", usedMemory: 0, isUseKnown: false, isMemoryKnown: false))
        mac.tick()
        last = history.samples().samples.last
        XCTAssertTrue(last?.gpu == nil && last?.gpuMemory == nil, "a GPU that does not say is no 0")
        token.release()
    }

    // MARK: the pages

    private func reading(_ mac: FakeMac = FakeMac(), ticks: Int = 2) -> SystemReading {
        let history = mac.history(), token = history.hold([.network, .gpu])
        for _ in 0..<ticks { mac.tick() }
        var reading = SystemReading(machine: FakeMac.machine)
        reading.take(history.samples(), nil)
        reading.detail.links = FakeMac.links
        token.release()
        return reading
    }
    private func values(_ groups: [SystemFigures]) -> [String] { groups.flatMap(\.rows).map { "\($0.name) \($0.value)" } }

    func testTheNewestSampleStandsBesideTheGraphs() throws {
        let reading = reading()
        XCTAssertEqual(SystemSection.network.values(reading), ["R: 3.0 MB/s", "S: 250 KB/s"])
        XCTAssertEqual(SystemSection.network.series(reading).samples.last?.first, 3_000_000)
        let network = SystemNetworkPage.graphs(reading)
        XCTAssertEqual([network.send.corner, network.receive.corner], ["250 KB/s", "3.0 MB/s"])
        XCTAssertEqual(network.send.samples.last?.first, 250_000)
        XCTAssertEqual(values(SystemFigures.network(reading)), ["Receive 24 Mbps", "Send 2 Mbps", "Bytes received 5.0 GB", "Bytes sent 9 MB"])
        XCTAssertEqual(SystemFigures.network(reading).last?.title.hasPrefix("Since "), true)
        XCTAssertEqual(SystemSection.gpu.values(reading), ["40.0%", "2.0 GB / 16 GB"])
        XCTAssertEqual(SystemGPUPage.graphs(reading).memory.scale, .fixed(Double(16 << 30)))
        XCTAssertEqual(values(SystemFigures.gpu(reading)), ["Use 40.0%", "Renderer 35.0%", "Tiler 10.0%", "In use 2.0 GB", "Allocated 5.0 GB"])
        XCTAssertEqual(SystemGPUPage.name(reading.latest.gpu), "Example M9 Pro, 20 cores")
    }

    func testWhatIsNotGivenIsADashOrLeftOut() {
        let mac = FakeMac(), dash = ProcessCellContent.dash
        mac.gpu = GPUSample(utilization: 0, name: "Example", usedMemory: 0, isUseKnown: false, isMemoryKnown: false)
        mac.networkFails = true
        let reading = reading(mac)
        XCTAssertEqual(values(SystemFigures.gpu(reading)), ["Use \(dash)", "In use \(dash)"])
        XCTAssertEqual(SystemGPUPage.name(reading.latest.gpu), "Example")
        XCTAssertEqual(SystemFigures.network(reading).flatMap(\.rows).map(\.value), Array(repeating: dash, count: 4))
        XCTAssertTrue(SystemAdapter.all(reading).isEmpty)
        let bits = [nil, .nan, 0, 999, 1_000, 358_560_000, 1e9, 2.5e9] as [Double?]
        XCTAssertEqual(bits.map { SystemText.bits($0) }, [dash, dash, "0 bps", "999 bps", "1 Kbps", "358.6 Mbps", "1 Gbps", "2.5 Gbps"])
    }

    func testTheTableOfAdapters() {
        let mac = FakeMac(), dash = ProcessCellContent.dash
        let rows = SystemAdapter.all(reading(mac))
        XCTAssertEqual(rows.map(\.name), ["Wi-Fi", "utun4"], "one that is off and moved nothing is left out")
        XCTAssertEqual(rows.first, SystemAdapter(id: "en0", name: "Wi-Fi", state: "Up", speed: "866.7 Mbps", receive: "24 Mbps", send: "2 Mbps",
                                                 received: "5.0 GB", sent: "8 MB"))
        XCTAssertEqual(rows.last?.speed, dash)
        mac.adapters.append(NetworkAdapter(name: "en10"))
        mac.adapters.append(NetworkAdapter(name: "en9"))
        var two = reading(mac)
        two.detail.links?["en9"] = NetworkLink(name: "Wi-Fi", isConnected: true)
        XCTAssertEqual(SystemAdapter.all(two).map(\.name), ["Wi-Fi (en0)", "Wi-Fi (en9)", "utun4", "en10"], "two of one name")
        XCTAssertEqual(SystemAdapter.all(two).last?.state, dash, "it came after the links were read")
        two.detail.links = nil
        XCTAssertTrue(SystemAdapter.all(two).isEmpty)
    }

    func testTheLineOfATunnelSaysThatTheSumLeavesItOut() {
        let mac = FakeMac(), says = "Not in the sum: what it carries usually passes through another adapter too."
        mac.adapters = [NetworkAdapter(name: "utun4", receive: 0, send: 0, isInside: true), NetworkAdapter(name: "en0", receive: 0, send: 0)]
        let rows = SystemAdapter.all(reading(mac))
        XCTAssertEqual(rows.map(\.tip), ["Wi-Fi (en0)", "utun4\n\(says)"])
        XCTAssertEqual(rows.map { $0.spoken.hasSuffix(". \(says)") }, [false, true])
        XCTAssertTrue(rows.allSatisfy { $0.spoken.hasPrefix("Link state Up, Link speed ") })
        XCTAssertEqual(rows.first?.spoken.contains(says), false)
    }

    func testAMacWithoutAGPULeavesItOut() async {
        let mac = FakeMac(), history = mac.history()
        mac.hasGPU = false
        let model = SystemInfoModel(history: history, machine: FakeMac.machine, read: { _ in SystemDetail() }, page: "GPU")
        XCTAssertEqual(model.shown.count, 8, "not known yet")
        model.start()
        mac.tick()
        await eventually("told") { model.reading.taken == 1 }
        XCTAssertFalse(model.reading.hasGPU)
        XCTAssertEqual(model.shown.map(\.name), ["CPU", "Memory", "Disk", "Network", "GPU"], "its open page says so")
        model.turn(to: nil)
        XCTAssertEqual(model.shown.map(\.name), ["CPU", "Memory", "Disk", "Network"])
        mac.hasGPU = true
        mac.tick()
        await eventually("told") { model.shown.count == 5 }
        mac.hasGPU = false
        mac.tick()
        await eventually("told") { model.reading.taken == 3 }
        XCTAssertEqual(model.shown.count, 5, "one failure is a gap")
        // The main window reads on while this one is covered, for more than the graphs keep.
        let main = history.hold()
        model.isCovered = true
        for _ in 0...MacHistory.length { mac.tick() }
        model.isCovered = false
        XCTAssertEqual(model.shown.count, 5, "seen again, before the GPU is read")
        main.release()
        model.stop()
    }

    private func views(_ view: NSView) -> [NSView] { view is ProcessGraphView || view is SystemRowView ? [view] : view.subviews.flatMap(views) }

    /// #3141
    func testSinceSaysTheDayWhenItIsNotToday() throws {
        func calendar(_ hours: Int) throws -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: hours * 3_600))
            return calendar
        }
        let utc = try calendar(0), german = Locale(identifier: "de_DE")
        func date(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int) throws -> Date {
            try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second)))
        }
        let begin = try date(27, 15, 46, 41)
        XCTAssertEqual(SystemText.since(begin, now: try date(27, 23, 59, 59), calendar: utc, locale: german), "Since 15:46:41")
        XCTAssertEqual(SystemText.since(begin, now: try date(28, 0, 0, 0), calendar: utc, locale: german), "Since 27.12.26, 15:46:41", "over midnight")
        XCTAssertEqual(SystemText.since(begin, now: try date(26, 9, 0, 0), calendar: utc, locale: german), "Since 27.12.26, 15:46:41", "the clock was set back")
        XCTAssertEqual(SystemText.since(begin, now: try date(28, 0, 0, 0), calendar: try calendar(-2), locale: german), "Since 13:46:41", "still the same day there")
        XCTAssertTrue(SystemText.since(begin, now: try date(28, 9, 0, 0), calendar: utc, locale: Locale(identifier: "en_US")).hasPrefix("Since 12/27/26, 3:46:41"))

        var reading = SystemReading()
        reading.samples = [MacSample(time: Date(timeIntervalSince1970: 1_000_000))]
        reading.latest.networkSince = Date(timeIntervalSince1970: 1_000_000)
        let today = SystemFigures.network(reading).last?.title ?? ""
        reading.samples.append(MacSample(time: Date(timeIntervalSince1970: 1_000_000 + 3 * 86_400)))
        let later = SystemFigures.network(reading).last?.title ?? ""
        XCTAssertEqual(today, "Since \(ProcessGraphData.clock.string(from: Date(timeIntervalSince1970: 1_000_000)))")
        XCTAssertGreaterThan(later.count, today.count, "the page asks with its newest sample")
    }

    /// #3141: with the day too, at the smallest window and each size of the interface, as regions with long forms write it.
    func testSinceWithTheDayFitsItsBox() async throws {
        _ = ThemeStore.shared   // its first use sets the scale
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let begin = Date(timeIntervalSince1970: 1_798_411_601)       // 2026-12-27 22:46:41
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let mac = FakeMac()
            let model = SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { FakeDetail().read($0) }, page: "Network")
            let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, true))
            host.frame = NSRect(origin: .zero, size: SystemInfoWindow.contentMinSize(scale: CGFloat(size)))
            model.start()
            mac.tick()
            await eventually("told") { model.reading.taken == 1 }
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            let page = views(host).filter { ($0 as? ProcessGraphView)?.style == .large }.map(\.frame.width).max() ?? 0
            let room = min(sz(210), (page - sz(6)) / 2) - 2 * sz(6)
            for region in ["en_US", "en_GB", "de_DE", "bg_BG", "hu_HU", "sq_AL", "pt_BR", "ko_KR", "ja_JP", "zh_Hant_TW", "th_TH", "vi_VN", "fa_IR", "ar_EG"] {
                let text = SystemText.since(begin, now: begin + 86_400, calendar: calendar, locale: Locale(identifier: region))
                let width = NSHostingView(rootView: Text(text).font(Neon.font(11, weight: .semibold)).fixedSize()).fittingSize.width
                XCTAssertTrue(width > 0 && width <= room, "\(region) at \(size): \(text) is \(width) of \(room)")
            }
            model.stop()
        }
    }

    /// With four and with five sections, at the smallest window, each size of the interface, with and without motion.
    func testTheSummaryFitsWithFourAndWithFive() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            for (hasGPU, still) in [(true, false), (true, true), (false, false), (false, true)] {
                let mac = FakeMac()
                mac.hasGPU = hasGPU
                let model = SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { _ in SystemDetail() })
                let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
                host.frame = NSRect(origin: .zero, size: SystemInfoWindow.contentMinSize(scale: CGFloat(size)))
                model.start()
                mac.tick()
                await eventually("told") { model.reading.taken == 1 }
                for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                let heights = views(host).map(\.frame.height)
                XCTAssertEqual(heights.count, hasGPU ? 5 : 4)
                XCTAssertGreaterThanOrEqual(heights.min() ?? 0, SystemLabel.height(2) + sz(8))
                XCTAssertLessThanOrEqual((heights.max() ?? 0) - (heights.min() ?? 0), 1)
                model.stop()
            }
            func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: SystemAdapterTable.font]).width }
            for column in SystemAdapterTable.columns {
                let widest = column.width == 34 ? "Down" : column.width == 56 ? "1023 MB" : "999.9 Mbps"
                XCTAssertLessThanOrEqual(width(widest), sz(column.width), "\(column.id) at \(size)")
            }
        }
    }

    /// Also what the real readers cost, for the report.
    func testTheRealReadersAnswer() {
        let readers = MacReaders.real(), links = NetworkLinks()
        func cost(_ name: String, _ run: () -> Void) {
            run()
            let start = NetworkReader.monotonicSeconds()
            for _ in 0..<10 { run() }
            print("COST \(name) \(Int((NetworkReader.monotonicSeconds() - start) * 100_000)) us each")
        }
        cost("network") { _ = try? readers.network() }
        cost("gpu") { _ = try? readers.gpu() }
        cost("links") { _ = links.read() }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3137"), cacheDir: tempDir("3137-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for (theme, isSmall) in [("dark", false), ("light", false), ("dark", true)] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let mac = FakeMac(), detail = FakeDetail(), scale = ThemeRuntime.scale
            mac.adapters += (5...10).map { NetworkAdapter(name: "utun\($0)", receive: 0, send: 0, received: 0, sent: 12_000) }
            let model = SystemInfoModel(history: mac.history(), machine: FakeMac.machine, read: { detail.read($0) })
            let size = isSmall ? SystemInfoWindow.contentMinSize(scale: scale) : NSSize(width: 900 * scale, height: 590 * scale)
            let host = NSHostingView(rootView: SystemInfoView(model: model))
            host.frame = NSRect(origin: .zero, size: size)
            host.appearance = NSApp?.appearance
            model.start()
            for n in 0..<400 {
                let wave = max(0, sin(Double(n) / 7) + sin(Double(n) / 2.3) / 2)
                (mac.received, mac.sent) = (wave * 4_000_000 + 60_000, n % 23 < 4 ? 2_000_000 : 90_000)
                mac.gpu = GPUSample(utilization: 0.1 + wave * 0.45, name: "Example M9 Pro", usedMemory: UInt64((1.5 + wave) * Double(1 << 30)),
                                    renderUtil: 0.35, tilerUtil: 0.1, coreCount: 20, allocatedMemory: 5 << 30)
                mac.tick()
            }
            await eventually("told") { model.reading.taken == 400 }
            for page in [nil, "Network", "GPU"] as [String?] {
                model.turn(to: page)
                if page == "Network" { await eventually("links") { model.reading.detail.links != nil } }
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = size
                host.cacheDisplay(in: host.bounds, to: picture)
                let name = "look-\(theme)-\((page ?? "summary").lowercased())\(isSmall ? "-small" : "").png"
                try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
            }
            model.stop()
        }
    }
}
