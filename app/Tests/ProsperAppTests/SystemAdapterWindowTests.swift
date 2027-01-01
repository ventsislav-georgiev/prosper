import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3578: the window about one network adapter. None is shown, every number is made up, no adapter of this Mac is read.
@MainActor
final class SystemAdapterWindowTests: XCTestCase {
    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var _answer = NetworkDetailAnswer.there(SystemAdapterWindowTests.detail), _asked: [String] = [], _held = false
        var answer: NetworkDetailAnswer { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var asked: [String] { lock.withLock { _asked } }
        func read(_ name: String) -> NetworkDetailAnswer {
            lock.withLock { _asked.append(name) }
            while held { usleep(1_000) }
            return answer
        }
    }
    nonisolated private static let detail = NetworkDetail(
        link: NetworkLink(name: "Wi-Fi", isConnected: true, speed: 800_000_000), kind: "Wi-Fi", largestPacket: 1_500, packetsReceived: 5_000_000_000, packetsSent: 12,
        multicastReceived: 7, multicastSent: 0, lostIn: 0, errorsIn: 3, errorsOut: 4, collisions: 0)

    @MainActor private final class Rig {
        let mac = FakeMac(), wire = Wire(), history: MacHistory, main = ProcessInspectorWindow()
        var windows: SystemAdapterWindows { main.adapters }
        var presented: [NSWindow] = [], covered = false
        let wifi = SystemAdapterAsked(id: "en0", name: "Wi-Fi"), tunnel = SystemAdapterAsked(id: "utun4", name: "utun4")

        init() {
            history = mac.history()
            let wire = wire
            (windows.ways.history, windows.ways.read) = (history, { wire.read($0) })
            windows.present = { [unowned self] in presented.append($0) }
            windows.rememberFrame = { _, _ in }
            windows.keepFrame = { _ in }
            windows.isOnTop = { false }
            windows.isCovered = { [unowned self] _ in covered }
            main.extLive = true
        }
        func cover(_ isOn: Bool, _ window: NSWindow?) {
            covered = isOn
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
    }
    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.wire.held = false; r.main.extLive = false }
        return r
    }
    private func key(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func line(_ groups: [SystemAdapterModel.Group], _ group: Int, _ title: String) -> String? {
        groups.indices.contains(group) ? groups[group].lines.first { $0.title == title }?.text : nil
    }

    // MARK: the kernel's list

    /// As macOS writes it: a head, and behind it addresses, which nobody reads.
    private func message(_ index: UInt16, type: Int32 = RTM_IFINFO2, flags: Int32 = IFF_UP, _ fill: (inout if_data64) -> Void = { _ in }) -> [UInt8] {
        var head = if_msghdr2()
        let addresses = [UInt8](repeating: 0xAA, count: 20)
        head.ifm_msglen = UInt16(MemoryLayout<if_msghdr2>.size + addresses.count)
        (head.ifm_type, head.ifm_index, head.ifm_flags) = (UInt8(type), index, flags)
        fill(&head.ifm_data)
        return withUnsafeBytes(of: head) { Array($0) } + addresses
    }

    func testTheHeadsOfTheListAreRead() throws {
        let names: [UInt32: String] = [1: "lo0", 4: "en0", 9: "utun4"]
        let bytes = message(1) + message(4) {
            ($0.ifi_type, $0.ifi_mtu, $0.ifi_baudrate) = (UInt8(IFT_ETHER), 1_500, 10_000_000_000)
            ($0.ifi_ipackets, $0.ifi_opackets, $0.ifi_imcasts, $0.ifi_omcasts) = (5_000_000_000, 6_000_000_000, 7, 8)
            ($0.ifi_iqdrops, $0.ifi_ierrors, $0.ifi_oerrors, $0.ifi_collisions) = (1, 2, 3, 4)
        } + message(9, type: RTM_NEWADDR) + message(9) + message(77)
        let found = NetworkLinks.interfaces(in: bytes, bytes.count) { names[$0] }
        XCTAssertEqual(found.map(\.name), ["en0", "utun4"], "no loopback, no address, none without a name")
        let data = try XCTUnwrap(found.first).data, link = NetworkLink(isConnected: true)
        XCTAssertEqual(NetworkDetail(link: link, kind: "Ethernet", data), NetworkDetail(
            link: link, kind: "Ethernet", largestPacket: 1_500, packetsReceived: 5_000_000_000, packetsSent: 6_000_000_000, multicastReceived: 7, multicastSent: 8,
            lostIn: 1, errorsIn: 2, errorsOut: 3, collisions: 4))
        XCTAssertTrue(NetworkDetail(link: link, kind: nil, try XCTUnwrap(found.last).data).largestPacket == nil, "0 is not told")
        XCTAssertEqual(NetworkLinks.interfaces(in: bytes, bytes.count - 200) { names[$0] }.map(\.name), ["en0"], "a list that is cut off")
        XCTAssertEqual(NetworkLinks.interfaces(in: [1, 0, 0, 0, 0], 5) { _ in "en0" }.count, 0, "no length: it ends")
    }

    func testTheKinds() {
        func kind(_ type: String?, _ name: String, _ code: Int32 = IFT_ETHER) -> String? { NetworkLinks.kind(type, name: name, code: UInt8(code)) }
        XCTAssertEqual(kind("IEEE80211", "en0"), "Wi-Fi", "its number says Ethernet")
        XCTAssertEqual(kind("Ethernet", "en5"), "Ethernet")
        XCTAssertEqual(kind(nil, "en9"), "Ethernet")
        XCTAssertEqual(kind(nil, "utun4", 1), "Tunnel, as of a VPN")
        XCTAssertEqual(kind("Bridge", "bridge0"), "Bridge between adapters")
        XCTAssertTrue(kind(nil, "xyz0", 1) == nil, "not guessed")
    }

    // MARK: the lines

    func testTheLinesAndWhatIsNotTold() throws {
        let asked = SystemAdapterAsked(id: "en0", name: "Wi-Fi"), soon = ProcessColumnSpec.tooEarly
        var now = SystemAdapterModel.Reading()
        let empty = SystemAdapterModel.groups(asked, now)
        XCTAssertEqual(empty.map(\.lines.count), [5, 6, 8])
        XCTAssertTrue(empty.flatMap(\.lines).dropFirst().allSatisfy { $0.text == soon }, "before the first answer")
        now.detail = Self.detail
        now.bytes = NetworkAdapter(name: "en0", receive: 10_000_000, send: 50_000_000, received: 5 << 30, sent: 8 << 20)
        (now.since, now.at) = (Date(timeIntervalSince1970: 1_000_000), Date(timeIntervalSince1970: 1_000_060))
        let full = SystemAdapterModel.groups(asked, now)
        XCTAssertEqual(full[0].lines.map(\.text), ["Wi-Fi (en0)", "Up: connected", "800 Mbps", "Wi-Fi", "\(1_500.formatted()) bytes"])
        XCTAssertEqual(full[1].lines.map(\.text), ["5.0 GB", "8 MB", "5.0 GB", "80 Mbps", "400 Mbps", "50.0%"], "the busier direction counts")
        XCTAssertTrue(full[1].title.hasPrefix("Bytes since "), full[1].title)
        XCTAssertEqual(full[2].lines.map(\.text), [5_000_000_000.formatted(), "12", "7", "None, or not counted here", "0", "3", "4", "0"])
        now.detail = NetworkDetail()
        now.bytes?.receive = nil
        let bare = SystemAdapterModel.groups(asked, now), untold = SystemAdapterModel.untold
        XCTAssertEqual(bare[0].lines.dropFirst().map(\.text), [untold, untold, untold, untold])
        XCTAssertEqual(line(bare, 1, "Receiving Now"), soon, "no reading before it: not 0")
        XCTAssertEqual(line(bare, 1, "Use of the Link"), "Not known without a link speed")
        now.detail?.link.speed = 1_000
        XCTAssertEqual(line(SystemAdapterModel.groups(asked, now), 1, "Use of the Link"), soon)
        now.bytes?.receive = 1_000_000
        XCTAssertEqual(line(SystemAdapterModel.groups(asked, now), 1, "Use of the Link"), "100.0%", "never more")
    }

    /// The rule at the top of NetworkLinks.swift.
    func testNoAddressOfAnyKind() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for file in ["StatsCore/NetworkLinks.swift", "ProsperApp/ProcessWindow/SystemAdapterWindow.swift"] {
            let text = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)
            XCTAssertGreaterThan(text.count, 1_000)
            for word in ["sockaddr", "ssid", "SSID", "getnameinfo", "inet_nt", "HardwareAddress", "getifaddrs(", "ifa_addr", "CoreWLAN", "CWWiFi", "State:/Network/Global", "/IPv4", "/IPv6", "NWConnection", "URLSession", "Logger(", "NSLog(", "print("] {
                XCTAssertFalse(text.contains(word), "\(file) has \(word)")
            }
        }
        XCTAssertEqual(Mirror(reflecting: Self.detail).children.compactMap(\.label), ["link", "kind", "largestPacket", "packetsReceived", "packetsSent", "multicastReceived",
                                                                                 "multicastSent", "lostIn", "errorsIn", "errorsOut", "collisions"])
        XCTAssertEqual(Mirror(reflecting: Self.detail.link).children.compactMap(\.label), ["name", "isConnected", "speed"])
    }

    // MARK: the windows

    func testOneWindowForEachAdapter() async throws {
        let r = rig()
        XCTAssertTrue(r.windows.open(r.wifi) == nil)
        let window = try XCTUnwrap(r.windows.window("en0"))
        XCTAssertEqual(window.title, "Adapter Wi-Fi (en0)")
        XCTAssertFalse(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isRestorable)
        r.windows.open(r.tunnel)
        XCTAssertEqual(r.windows.window("utun4")?.title, "Adapter utun4")
        r.windows.open(r.wifi)
        XCTAssertEqual(r.windows.count, 2)
        XCTAssertTrue(r.presented.count == 3 && r.presented.last === window, "the same one comes forward")
        AppDelegate.applyThemedWindowSizing([window], scale: 1.25)
        XCTAssertEqual(window.contentMinSize, SystemAdapterWindows.contentMinSize(scale: 1.25))
        window.sendEvent(try key(53))
        XCTAssertTrue(r.windows.window("en0") == nil, "Escape")
        XCTAssertTrue(window.watchers.isEmpty)
        XCTAssertEqual(r.windows.window("utun4")?.performKeyEquivalent(with: try key(13, "w", .command)), true)
        XCTAssertEqual(r.windows.count, 0, "Command-W")
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 1], "nothing is read any more")
        r.windows.open(r.wifi)
        r.main.extLive = false
        XCTAssertEqual(r.windows.count, 0)
        XCTAssertEqual(r.windows.open(r.wifi), "The Process Inspector is off.")
    }

    func testItReadsOnlyWhileItIsSeen() async throws {
        let r = rig()
        r.windows.open(r.wifi)
        let window = r.windows.window("en0"), model = try XCTUnwrap(r.windows.model("en0"))
        r.mac.tick()
        await eventually("read") { model.reading.detail != nil }
        XCTAssertEqual(r.wire.asked, ["en0"])
        XCTAssertEqual(line(model.groups, 1, "Receiving Now"), "24 Mbps")
        r.cover(true, window)
        XCTAssertEqual(r.mac.stops, 1, "the timer goes")
        r.mac.tick()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(r.wire.asked.count, 1)
        XCTAssertTrue(model.reading.detail != nil, "what was read stays")
        r.cover(false, window)
        XCTAssertEqual(r.mac.starts, 2)
        r.mac.tick()
        await eventually("again") { r.wire.asked.count == 2 }
        window?.close()
        XCTAssertEqual(r.mac.stops, 2)
    }

    /// An answer that comes after the window was hidden is dropped, and the next one counts.
    func testALateAnswerIsDropped() async throws {
        let r = rig()
        r.windows.open(r.wifi)
        let window = r.windows.window("en0"), model = try XCTUnwrap(r.windows.model("en0"))
        r.wire.held = true
        r.mac.tick()
        await eventually("asked") { r.wire.asked.count == 1 }
        r.cover(true, window)
        r.wire.held = false
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(model.reading.detail == nil)
        r.cover(false, window)
        r.mac.tick()
        await eventually("read") { model.reading.detail != nil }
    }

    func testGoneItKeepsItsLastValuesAndGoesOnWhenItIsBack() async throws {
        let r = rig()
        r.windows.open(r.wifi)
        let model = try XCTUnwrap(r.windows.model("en0"))
        r.mac.tick()
        await eventually("read") { model.reading.detail != nil }
        XCTAssertEqual(model.status, "")
        let before = model.groups, adapters = r.mac.adapters
        r.wire.answer = .gone
        r.mac.adapters = []
        r.mac.tick()
        await eventually("gone") { model.reading.isGone }
        XCTAssertEqual(model.status, "This adapter is gone.")
        XCTAssertEqual(model.groups, before)
        XCTAssertEqual(r.windows.count, 1)
        r.wire.answer = .unread
        r.mac.tick()
        await eventually("no list") { model.reading.isUnread }
        XCTAssertEqual(model.groups, before, "nor does a failure take them away")
        var back = Self.detail
        back.packetsSent = 1
        (r.wire.answer, r.mac.adapters) = (.there(back), adapters)
        r.mac.tick()
        await eventually("back") { !model.reading.isGone }
        XCTAssertEqual(model.status, "")
        XCTAssertEqual(line(model.groups, 2, "Sent"), "1")
    }

    func testEveryLineCanBeCopied() async throws {
        let r = rig()
        r.windows.open(r.wifi)
        let model = try XCTUnwrap(r.windows.model("en0")), content = try XCTUnwrap(r.windows.window("en0")?.contentView)
        r.mac.tick()
        await eventually("read") { model.reading.detail != nil }
        for _ in 0..<6 { content.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        func fields(_ view: NSView) -> [ProcessValueField] { (view as? ProcessValueField).map { [$0] } ?? view.subviews.flatMap(fields) }
        XCTAssertEqual(fields(content).count, 19)
        XCTAssertTrue(fields(content).allSatisfy(\.isSelectable))
        defer { Pasteboard.general.clearContents() }        // a board of the tests' own
        model.copy()
        let text = try XCTUnwrap(Pasteboard.general.string(forType: .string))
        XCTAssertTrue(text.hasPrefix("Wi-Fi (en0)\n\nAdapter\nName: Wi-Fi (en0)\nState: Up: connected\n"), text)
        for line in model.groups.flatMap(\.lines) { XCTAssertTrue(text.contains("\(line.title): \(line.text)")) }
    }

    // MARK: the ways to it, from the table

    private func lines(_ view: NSView?) -> SystemAdapterLinesView? { (view as? SystemAdapterLinesView) ?? view?.subviews.lazy.compactMap { self.lines($0) }.first }
    private func click(_ view: NSView, line: Int, count: Int = 1, _ type: NSEvent.EventType = .leftMouseDown) throws -> NSEvent {
        let place = view.convert(NSPoint(x: 20, y: (CGFloat(line) + 0.5) * SystemAdapterTable.line), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
    }

    func testDoubleClickReturnAndMenuOpenTheSameWindow() async throws {
        let r = rig(), system = r.main.system, history = r.history, detail = FakeDetail()
        system.present = { _ in }
        system.rememberFrame = { _ in }
        system.isCovered = { _ in false }
        system.isOnTop = { false }
        system.makeModel = { SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) }, page: "Network") }
        XCTAssertTrue(system.open())
        let window = try XCTUnwrap(system.window)
        r.mac.tick()
        r.mac.tick()
        await eventually("the links") { system.model?.reading.detail.links != nil && system.model?.reading.latest.network != nil }
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        let table = try XCTUnwrap(lines(window.contentView))
        XCTAssertEqual(table.rows.map(\.id), ["en0", "utun4"])
        XCTAssertEqual(table.view(table, stringForToolTip: 0, point: NSPoint(x: 20, y: 2), userData: nil), "Wi-Fi (en0)")
        table.mouseDown(with: try click(table, line: 1))
        XCTAssertEqual(table.chosen, "utun4")
        XCTAssertEqual(r.windows.count, 0, "one click only chooses")
        XCTAssertTrue(window.firstResponder === table)
        table.mouseDown(with: try click(table, line: 1, count: 2))
        XCTAssertTrue(r.windows.window("utun4") != nil)
        window.sendEvent(try key(126))
        XCTAssertEqual(table.chosen, "en0", "up goes through the lines, not through the sections")
        XCTAssertEqual(system.model?.page, "Network")
        window.sendEvent(try key(36, "\r"))
        XCTAssertEqual(r.windows.window("en0")?.title, "Adapter Wi-Fi (en0)")
        window.sendEvent(try key(125))
        XCTAssertEqual(table.chosen, "utun4")
        let menu = try XCTUnwrap(table.menu(for: try click(table, line: 0, .rightMouseDown)))
        XCTAssertEqual(menu.items.map(\.title), ["Details\u{2026}"])
        (menu.items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.windows.count, 2)
        XCTAssertTrue(r.presented.last === r.windows.window("en0"))
        XCTAssertTrue(table.menu(for: try click(table, line: 5, .rightMouseDown)) == nil, "no line there")
        // By Tab alone: one stop of all.
        window.makeFirstResponder(nil)
        for _ in 0..<20 where window.firstResponder !== table { window.sendEvent(try key(48, "\t")) }
        XCTAssertTrue(window.firstResponder === table)
        window.close()
        XCTAssertEqual(r.windows.count, 2, "they stay without System Information")
    }

    func testTwoOfOneNameHaveTheirOwnNameOnce() {
        func row(_ name: String) -> SystemAdapter { SystemAdapter(id: "en9", name: name, state: "", speed: "", receive: "", send: "", received: "", sent: "") }
        XCTAssertEqual([row("Wi-Fi (en9)"), row("Wi-Fi"), row("en9")].map(\.ownName), ["Wi-Fi", "Wi-Fi", "en9"])
    }

    // MARK: the look

    /// All of it at the smallest window and each size of the interface.
    func testItFitsItsSmallestWindow() async throws {
        _ = ThemeStore.shared   // its first use sets the scale
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let r = rig()
            r.windows.open(r.wifi)
            let model = try XCTUnwrap(r.windows.model("en0")), least = SystemAdapterWindows.contentMinSize(scale: CGFloat(size))
            r.mac.tick()
            await eventually("read") { model.reading.detail != nil }
            r.wire.answer = .gone           // one line more at the top
            r.mac.tick()
            await eventually("gone") { model.reading.isGone }
            for still in [false, true] {
                let host = NSHostingView(rootView: SystemAdapterView(model: model).frame(width: least.width).environment(\._accessibilityReduceMotion, still))
                XCTAssertLessThanOrEqual(host.fittingSize.height, least.height, "\(size)")
            }
            let room = least.width - 2 * sz(10) - 2 * sz(10) - sz(112) - sz(6)
            for text in model.groups.flatMap(\.lines).map(\.text) + [ProcessColumnSpec.tooEarly, SystemAdapterModel.untold, "Not known without a link speed", "Wi-Fi between Apple devices"] {
                let field = ProcessValueField()
                field.look(1, isBold: false, isPath: false)
                field.show(text)
                XCTAssertLessThan(field.intrinsicContentSize.width + 1, room, "\(text) at \(size)")
            }
            r.main.extLive = false
        }
    }

    func testPictures() async throws {
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3578w"), cacheDir: tempDir("3578w-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: folder.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let r = rig()
            r.windows.open(r.wifi)
            let model = try XCTUnwrap(r.windows.model("en0"))
            r.mac.tick()
            await eventually("read") { model.reading.detail != nil }
            if theme == "light" {
                r.wire.answer = .gone
                r.mac.tick()
                await eventually("gone") { model.reading.isGone }
            }
            var table = SystemReading(machine: FakeMac.machine)
            table.take(r.history.samples(), nil)
            table.detail.links = FakeMac.links
            let scale = ThemeRuntime.scale
            for (name, view, size) in [("window", AnyView(SystemAdapterView(model: model)), SystemAdapterWindows.usualSize(scale: scale)),
                                       ("page", AnyView(SystemNetworkPage(reading: table).environment(\.openAdapter, { _ in }).background(SettingsBackground())), NSSize(width: 620 * scale, height: 560 * scale))] {
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(origin: .zero, size: size)
                host.appearance = NSApp?.appearance
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
                lines(host)?.move(by: 0)
                let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: picture)
                XCTAssertGreaterThan(picture.pixelsWide, 300)
                try keepPicture(picture, "adapter-\(name)-\(theme)")
            }
            r.main.extLive = false
        }
    }
}
