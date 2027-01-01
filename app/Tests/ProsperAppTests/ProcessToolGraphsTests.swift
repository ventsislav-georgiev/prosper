import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3133: the small graphs in the Process Inspector's toolbar, and the program that led on every graph. No window is
/// ordered in, no menu is opened, no real program is read.
@MainActor
final class ProcessToolGraphsTests: XCTestCase {
    @MainActor private final class Rig {
        let mac = FakeMac(), history: MacHistory, main = ProcessInspectorWindow(), feed: ProcessFeed, fake = DetailFake()
        var covered = false, kept: [ProcessFrame.Settings] = [], menus: [NSMenu] = [], opened: [NSWindow] = [], asked = 0
        private var ticks = 0
        var window: NSWindow? { main.window }
        var model: ProcessInspectorModel? { main.model }
        var system: SystemInfoWindow { main.system }

        init(_ rows: [ProcessRow], width: CGFloat) {
            (feed, history) = (ProcessFeed(rows), mac.history())
            let history = history, detail = FakeDetail()
            main.history = history
            main.machine = FakeMac.machine
            main.present = { _ in }
            main.rememberFrame = { $0.setContentSize(NSSize(width: width, height: 420)) }
            main.isCovered = { [unowned self] _ in covered }
            main.makeModel = { [unowned self] in feed.model() }
            main.look = { [unowned self] in fake.source.look($0) }
            system.present = { _ in }
            system.rememberFrame = { _ in }
            system.isCovered = { _ in false }
            system.isOnTop = { false }
            system.makeModel = { SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) }) }
            main.details.present = { [unowned self] in opened.append($0) }
            main.details.rememberFrame = { _, _ in }
            main.details.keepFrame = { _ in }
            main.details.isCovered = { _ in true }
            main.details.makeModel = { [unowned self] row, reading in
                ProcessDetailModel(row: row, reading: reading, source: fake.source, icon: { _, _ in nil },
                                   signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil }),
                                   pause: { _ in try await Task.sleep(for: .seconds(3_600)) }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            main.extLive = true
        }
        func show() async {
            main.show()
            await eventually("first") { feed.waits.count == 1 }
            model?.frame.keep = { [unowned self] in kept.append($0) }
            model?.frame.popUp = { [unowned self] menu, _ in menus.append(menu) }
            main.leaders.take(ProcessLeaders(time: .distantPast, steady: 100))
            await settle()
        }
        func settle() async {
            for _ in 0..<6 {
                window?.contentView?.layoutSubtreeIfNeeded()
                system.window?.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        /// A second of the Mac, and a reading of the list with these leaders.
        func tick(cpu: ProcessLeader? = nil, disk: ProcessLeader? = nil, isRead: Bool = true) async {
            ticks += 1
            if isRead { main.leaders.take(ProcessLeaders(time: .distantPast, steady: 100 + Double(ticks), cpu: cpu, disk: disk)) }
            mac.tick()
            let taken = history.samples().taken
            await eventually("told") { covered || seen.isEmpty || seen.allSatisfy { $0.data.newest == taken } }
            await eventually("told") { system.model.map { $0.reading.taken == taken } ?? true }
            await settle()
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
            guard let view else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var strip: ProcessStripView? { views(ProcessStripView.self, in: window?.contentView).first { $0.accessibilityLabel() == "Toolbar" } }
        var seen: [ProcessToolGraphView] { (strip?.graphs ?? []).filter { !$0.isHidden } }
        var names: [String] { seen.map(\.item.title) }
        func graph(_ name: String) throws -> ProcessToolGraphView { try XCTUnwrap(seen.first { $0.item.title == name }, name) }
        var hover: [String]? { model?.frame.hover.shown?.lines.map(\.text) }
        /// The graphs of the open page.
        var page: [ProcessGraphView] { views(ProcessGraphView.self, in: system.window?.contentView).filter { $0.style == .large } }
    }

    private let compiler = ProcessLeader(id: ProcessIdentity(pid: 42, startSeconds: 10, startMicroseconds: 0), name: "compiler", value: 0.125)
    private let backup = ProcessLeader(id: ProcessIdentity(pid: 77, startSeconds: 10, startMicroseconds: 0), name: "backup", value: 3_100_000)

    private func rig(_ width: CGFloat = 980) async -> Rig {
        let r = Rig([fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell")], width: width)
        addTeardownBlock { @MainActor in r.main.extLive = false }
        await r.show()
        return r
    }
    private func mouse(_ type: NSEvent.EventType, _ view: NSView, x: CGFloat, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: x, y: 5), to: nil), modifierFlags: flags, timestamp: 0,
                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }
    private func key(_ code: UInt16, _ text: String = "") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func arrow(_ key: Int) -> String { UnicodeScalar(UInt32(key)).map { String(Character($0)) } ?? "" }
    private func below(_ menu: NSMenu?) -> [NSMenuItem] { menu?.items.first { $0.title == "Toolbar Graphs" }?.submenu?.items ?? [] }

    // MARK: the room

    func testTheNamesAreThoseOfSystemInformation() {
        XCTAssertEqual(ProcessToolGraph.names, SystemSection.all.prefix(3).map(\.name))
    }

    func testEachWidthInNumbers() {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let strip = sz(430), status = sz(6)
            for graphs in 0...3 {
                var before = 0
                for room in stride(from: sz(300), through: sz(1_400), by: 7) {
                    let old = ProcessBarLayout.widths(room: room, strip: strip, status: status)
                    let new = ProcessBarLayout.widths(room: room, strip: strip, status: status, graphs: graphs)
                    let count = ProcessToolGraph.fitting(graphs, room: new.strip - strip)
                    XCTAssertGreaterThanOrEqual(count, before, "\(room)")
                    before = count
                    XCTAssertLessThanOrEqual(new.strip + new.field + status, max(room, old.strip + old.field + status) + 0.01)
                    if count == 0 {
                        XCTAssertTrue(new == old, "without a graph all is as before: \(room)")
                    } else {
                        XCTAssertGreaterThanOrEqual(new.strip, strip, "all buttons")
                        XCTAssertGreaterThanOrEqual(new.field, ProcessToolGraph.field, "the name of a mode has its place")
                    }
                }
                XCTAssertEqual(before, graphs)
            }
        }
    }

    /// #3151: the count of a search takes its room from the field.
    func testACountTakesNoGraphAway() async throws {
        let r = Rig((1...1_200).map { fakeProcess($0, name: "program \($0)") }, width: 980)
        addTeardownBlock { @MainActor in r.main.extLive = false }
        await r.show()
        XCTAssertEqual(r.names, ProcessToolGraph.names)
        for text in ["p", "pr", "program 1", "program 11", ""] {
            r.model?.type(text)
            await eventually(text) { r.model?.status.isOn == !text.isEmpty }
            await r.settle()
            XCTAssertEqual(r.names, ProcessToolGraph.names, text)
            if text == "pr", let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"], let page = r.window?.contentView {
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("look-dark-toolbar-typing.png"))
            }
        }
        let strip = sz(430)
        for room in stride(from: sz(560), through: sz(1_400), by: 20) {
            func seen(_ status: CGFloat) -> Int { ProcessToolGraph.fitting(3, room: ProcessBarLayout.widths(room: room, strip: strip, status: status, graphs: 3).strip - strip) }
            XCTAssertEqual(seen(sz(6)), seen(sz(110)), "\(room)")
        }
    }

    /// #3170: at the usual width, in the window: the names of the modes stay in the field beside a long count, for one graph.
    func testTheNamesOfTheModesStayBesideALongCount() async throws {
        _ = ThemeStore.shared
        let r = Rig((1...1_234).map { fakeProcess($0, name: "program \($0)") }, width: 980)
        addTeardownBlock { @MainActor in r.main.extLive = false }
        await r.show()
        let model = try XCTUnwrap(r.model), page = try XCTUnwrap(r.window?.contentView)
        func field() throws -> NSRect {
            let field = try XCTUnwrap(r.views(NSTextField.self, in: page).first { $0.isEditable })
            return field.convert(field.bounds, to: nil)
        }
        /// Right of the text there are the names, the cross and the menu; without the names less than 60 points.
        func hasNames() throws -> Bool { page.bounds.maxX - (try field().maxX) > 90 }
        func say(_ what: String) throws { print("3170 \(what): graphs \(r.names.count), text field \(try field().width), right of it \(page.bounds.maxX - (try field().maxX)), strip \(r.strip?.fullWidth ?? 0) of \(r.strip?.bounds.width ?? 0)") }
        try say("no mode")
        let before = (r.strip?.bounds.width, try field())
        model.type("program")
        await eventually("counted") { model.status.count == "1234 of 1234 shown" }
        await r.settle()
        try say("no mode, a count")
        XCTAssertEqual(r.names, ProcessToolGraph.names, "no mode is on: as it was")
        model.type("")
        await r.settle()
        XCTAssertEqual(before.0, r.strip?.bounds.width)
        XCTAssertEqual(before.1, try field())
        model.toggle(.exclude)
        model.toggle(.regex)
        await r.settle()
        try say("Regex, Exclude")
        let graphs = ["CPU", "Memory"]
        XCTAssertEqual(r.names, graphs, "the last one gives way when the mode is chosen")
        XCTAssertTrue(try hasNames())
        for text in ["z", "zz", "zz9", "[", "program 1", ""] {
            model.type(text)
            await eventually(text) { model.status.isOn == !text.isEmpty && (text != "zz9" || model.status.count == "1234 of 1234 shown") }
            await r.settle()
            XCTAssertEqual(r.names, graphs, "typing moves no graph: \(text)")
            XCTAssertTrue(try hasNames(), text)
            if text == "zz9" {
                try say("Regex, Exclude, a count")
                if let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] {
                    for _ in 0..<60 { r.mac.tick() }
                    await r.settle()
                    try ProcessToolbarTests.picture(page, height: 200, to: URL(fileURLWithPath: dir).appendingPathComponent("look-dark-search-980.png"))
                }
            }
        }
        for room in stride(from: sz(700), through: sz(1_400), by: 10) {
            func seen(_ status: CGFloat) -> Int {
                let widths = ProcessBarLayout.widths(room: room, strip: sz(430), status: status, graphs: 3, isNamed: true)
                return ProcessToolGraph.fitting(3, room: widths.strip - sz(430))
            }
            XCTAssertEqual(seen(sz(6)), seen(ProcessBarLayout.count), "\(room)")
        }
        model.toggle(.exclude)
        model.toggle(.regex)
        await r.settle()
        XCTAssertEqual(r.names, ProcessToolGraph.names, "and comes back")
        XCTAssertEqual(before.0, r.strip?.bounds.width)
        XCTAssertEqual(before.1, try field())
    }

    func testWholeGraphsOnlyAtEachWidth() async throws {
        let r = await rig()
        let strip = try XCTUnwrap(r.strip), field = try XCTUnwrap(r.views(NSTextField.self, in: r.window?.contentView).first { $0.isEditable })
        var counts: [Int] = []
        for text in ["", "l"] {
            r.model?.type(text)
            if !text.isEmpty { await eventually("searched") { r.model?.status.isOn == true } }
            for width in Array(stride(from: CGFloat(560), through: 1_400, by: 40)) {
                r.window?.setContentSize(NSSize(width: width, height: 420))
                await r.settle()
                let seen = r.seen
                XCTAssertEqual(r.names, Array(ProcessToolGraph.names.prefix(seen.count)), "\(width): the last goes first")
                if text.isEmpty { counts.append(seen.count) }
                if !seen.isEmpty { XCTAssertTrue(strip.hiddenItems.isEmpty, "\(width): no button lost for a graph") }
                var left = strip.buttons.filter { !$0.isHidden }.map(\.frame.maxX).max() ?? 0
                for graph in seen {
                    XCTAssertGreaterThan(graph.frame.minX, left, "\(width)")
                    XCTAssertTrue((ProcessToolGraph.least...ProcessToolGraph.most).contains(graph.frame.width), "\(width): \(graph.frame.width)")
                    XCTAssertEqual(graph.frame.height, strip.buttons.first?.frame.height)
                    left = graph.frame.maxX
                }
                XCTAssertLessThanOrEqual(left, strip.bounds.maxX + 0.5, "\(width)")
                XCTAssertLessThan(strip.convert(strip.bounds, to: nil).maxX, field.convert(field.bounds, to: nil).minX, "\(width)")
            }
        }
        XCTAssertEqual(counts.first, 0, "at the least width")
        XCTAssertEqual(counts.last, 3)
        XCTAssertEqual(Set(counts), [0, 1, 2, 3])
        XCTAssertEqual(counts, counts.sorted())
        r.window?.setContentSize(NSSize(width: 980, height: 420))
        r.model?.type("")
        await r.settle()
        XCTAssertEqual(r.names, ProcessToolGraph.names, "all at the usual width")
    }

    /// The whole view on its own, as CI's Macs have it.
    func testTheWholeViewWithAndWithoutReduceMotion() async throws {
        for still in [false, true] {
            let feed = ProcessFeed([fakeProcess(1)]), model = feed.model()
            let host = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 420), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { model.stop(); window.contentView = nil }
            var reading = SystemReading(machine: FakeMac.machine)
            reading.samples = [MacSample(time: Date(timeIntervalSince1970: 0), cpuSystem: 0.1, cpuUser: 0.2)]
            model.frame.system = { reading }
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { all($0) } }
            let graphs = all(host).compactMap { $0 as? ProcessToolGraphView }
            XCTAssertEqual(graphs.filter { !$0.isHidden }.count, 3)
            XCTAssertEqual(graphs.first?.data.samples.count, 1, "drawn at once, not at the next second")
            let graph = try XCTUnwrap(graphs.first)
            graph.mouseEntered(with: try mouse(.mouseMoved, graph, x: graph.bounds.maxX - 1))
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            let plate = try XCTUnwrap(all(host).compactMap { $0 as? ProcessHoverPlateView }.first)
            let frame = plate.convert(plate.bounds, to: host), own = graph.convert(graph.bounds, to: host)
            XCTAssertEqual(frame.minY, own.maxY + 4, accuracy: 1, "right under the graph")
            XCTAssertTrue(host.bounds.contains(frame))
            XCTAssertTrue((frame.minX...frame.maxX).contains(own.maxX - 1))
            XCTAssertGreaterThan(frame.height, 40)
            XCTAssertTrue(plate.hitTest(NSPoint(x: frame.midX, y: frame.midY)) == nil)
        }
    }

    /// #3160: without the groups only the person's own programs could lead.
    func testTheGroupsAreReadWhileAGraphNamesWhoLed() async throws {
        let r = await rig(1_200), model = try XCTUnwrap(r.model)
        model.frame.change { $0.fields = [] }
        model.show([.name, .memory])            // the usual columns need the groups themselves
        func next() async -> ProcessReads? {
            let before = r.feed.waits.count
            r.feed.go()
            await eventually("the next reading") { r.feed.waits.count > before }
            await r.settle()
            return r.feed.asked.last
        }
        var reads = await next()
        XCTAssertEqual(reads?.contains(.coalitions), true)
        model.frame.change { $0.graphsOff = ["CPU", "Disk"] }
        await r.settle()
        XCTAssertEqual(r.names, ["Memory"])
        reads = await next()
        XCTAssertEqual(reads?.contains(.coalitions), false, "Memory names nobody")
        let before = r.feed.reads
        model.frame.change { $0.graphsOff = ["CPU"] }
        await r.settle()
        await eventually("it does not wait for the next reading") { r.feed.reads > before }
        XCTAssertEqual(r.feed.asked.last?.contains(.coalitions), true)
        model.frame.change { $0.showsToolbar = false }
        await r.settle()
        reads = await next()
        XCTAssertEqual(reads?.contains(.coalitions), false)
    }

    // MARK: on and off

    func testEachIsSwitchedOffAloneAndTheTwoMenusSayTheSame() async throws {
        let r = await rig(1_200), model = try XCTUnwrap(r.model), strip = try XCTUnwrap(r.strip)
        func both() throws -> [[String]] {
            r.menus = []
            r.views(ProcessStripView.self, in: r.window?.contentView).flatMap(\.buttons).first { $0.title == "View" }?.performClick(nil)
            let right = strip.menu(for: try mouse(.rightMouseDown, strip, x: 5))
            return [below(r.menus.first), Array(right?.items.prefix { !$0.isSeparatorItem } ?? [])].map { $0.map { "\($0.title) \($0.state == .on)" } }
        }
        for name in ProcessToolGraph.names {
            let others = ProcessToolGraph.names.filter { $0 != name }, stays = try r.graph(try XCTUnwrap(others.first))
            let menu = try XCTUnwrap(strip.menu(for: try mouse(.rightMouseDown, strip, x: 5)))
            (menu.items.first { $0.title == name } as? ProcessMenuItem)?.press()
            await r.settle()
            XCTAssertEqual(r.names, others)
            XCTAssertTrue(r.seen.contains { $0 === stays }, "one that stays is the same view")
            XCTAssertEqual(r.kept.last?.graphsOff, [name])
            let said = try both(), wanted = ProcessToolGraph.names.map { "\($0) \($0 != name)" } + ["Swap false", "GPU false"]
            XCTAssertEqual(said, [wanted, wanted])
            (below(r.menus.first).first { $0.title == name } as? ProcessMenuItem)?.press()
            await r.settle()
            XCTAssertEqual(r.names, ProcessToolGraph.names, "back in its place")
        }
        for name in ProcessToolGraph.names { ProcessCommand.graph(name).run(in: model) }
        await r.settle()
        XCTAssertEqual(strip.graphs.count, 0)
        XCTAssertTrue(strip.hiddenItems.isEmpty)
        XCTAssertEqual(try both().last?.count, 5, "the menu is still there to switch them on")
        await r.tick()
        model.choice.openChooser()
        await r.settle()
        XCTAssertTrue(strip.menu(for: try mouse(.rightMouseDown, strip, x: 5)) == nil, "nothing under a panel")
    }

    func testTheyAreKeptByNameAndAnUnknownOneIsIgnored() {
        let key = "processInspectorGraphsOff", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, off) in [(nil, []), (5, []), (["from-the-future", "Disk"], ["Disk"]), (["CPU", "Memory", "Disk"], ["CPU", "Memory", "Disk"])]
            as [(Any?, Set<String>)] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(Preferences.processInspectorFrame.graphsOff, off)
        }
        Preferences.processInspectorFrame = .init(graphsOff: ["Memory"])
        XCTAssertEqual(Preferences.defaults.stringArray(forKey: key), ["Memory"])
    }

    // MARK: #3429, Swap and GPU

    func testSwapAndGPUAreOffUntilSwitchedOnAndTheGPUIsReadOnlyWhileItsGraphIsSeen() async throws {
        let r = await rig(1_600), model = try XCTUnwrap(r.model)
        await r.tick()
        XCTAssertEqual(r.names, ProcessToolGraph.names)
        XCTAssertEqual(r.mac.gpuReads, 0, "nobody looks at it")
        ProcessCommand.graph("Swap").run(in: model)
        await r.settle()
        await r.tick()
        XCTAssertEqual(r.names, ProcessToolGraph.names + ["Swap"])
        XCTAssertEqual(r.kept.last?.graphsOn, ["Swap"])
        XCTAssertEqual(r.kept.last?.graphsOff, [])
        XCTAssertEqual(r.mac.gpuReads, 0, "Swap is no reason to read it")
        ProcessCommand.graph("GPU").run(in: model)
        await r.settle()
        let taken = r.history.samples().taken
        await r.tick()
        await r.tick()
        XCTAssertEqual(r.names, ProcessToolGraph.names + ["Swap", "GPU"])
        XCTAssertEqual(r.mac.gpuReads, 2)
        XCTAssertEqual(r.history.samples().taken, taken + 2)
        XCTAssertTrue(r.history.samples().samples.last?.cpuSystem != nil, "no gap by the change")
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 0], "still the one timer")
        XCTAssertEqual(try r.graph("GPU").accessibilityValue() as? String, "40.0%, 2.0 GB / 16 GB")
        XCTAssertEqual(try r.graph("Swap").accessibilityValue() as? String, "0 KB used")
        XCTAssertEqual(try r.graph("GPU").data.samples.last?.first, 0.4)
        model.frame.change { $0.showsToolbar = false }
        await r.settle()
        await r.tick()
        XCTAssertEqual(r.mac.gpuReads, 2, "no toolbar, no graph")
        model.frame.change { $0.showsToolbar = true }
        await r.settle()
        await r.tick()
        XCTAssertEqual(r.mac.gpuReads, 3)
        ProcessCommand.graph("GPU").run(in: model)
        await r.settle()
        await r.tick()
        XCTAssertEqual(r.names, ProcessToolGraph.names + ["Swap"])
        XCTAssertEqual(r.mac.gpuReads, 3)
        r.window?.close()
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 1])
    }

    func testAPressOpensThePageThatHasTheGraph() async throws {
        let r = await rig(1_600), model = try XCTUnwrap(r.model)
        model.frame.change { $0.graphsOn = ["Swap", "GPU"] }
        await r.settle()
        for (name, page) in [("Swap", "Memory"), ("GPU", "GPU"), ("CPU", "CPU")] {
            let graph = try r.graph(name)
            graph.mouseDown(with: try mouse(.leftMouseDown, graph, x: 5))
            XCTAssertEqual(r.system.model?.page, page)
            XCTAssertEqual(graph.accessibilityLabel(), name)
        }
    }

    func testSwapAndGPUAreKeptByName() {
        let key = "processInspectorGraphsOn", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, on) in [(nil, []), (5, []), (["from-the-future", "CPU", "GPU"], ["GPU"])] as [(Any?, Set<String>)] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(Preferences.processInspectorFrame.graphsOn, on)
        }
        Preferences.processInspectorFrame = .init(graphsOn: ["Swap"])
        XCTAssertEqual(Preferences.defaults.stringArray(forKey: key), ["Swap"])
    }

    // MARK: the hover text

    func testTheHoverTextIsThereAtOnceWithAndWithoutALeader() async throws {
        let r = await rig()
        await r.tick(cpu: compiler, disk: backup)
        await r.tick(cpu: compiler, disk: backup)
        await r.tick(isRead: false)
        let cpu = try r.graph("CPU"), disk = try r.graph("Disk"), memory = try r.graph("Memory")
        func text(_ graph: ProcessToolGraphView, back: Int) throws -> [String]? {
            graph.mouseMoved(with: try mouse(.mouseMoved, graph, x: graph.bounds.maxX - 1 - 2 * CGFloat(back)))
            return r.hover
        }
        func clock(_ back: Int) -> String {
            let samples = r.history.samples().samples
            return samples.dropLast(back).last.map { ProcessGraphData.clock.string(from: $0.time) } ?? ""
        }
        XCTAssertEqual(try text(cpu, back: 1), ["CPU 30.0%", "User 20.0%", "System 10.0%", "compiler (42): 12.5%", clock(1)])
        XCTAssertEqual(try text(cpu, back: 0), ["CPU 30.0%", "User 20.0%", "System 10.0%", clock(0)], "not read yet: no guess")
        XCTAssertEqual(try text(cpu, back: 2), ["No reading", clock(2)], "a gap has no leader")
        XCTAssertEqual(try text(disk, back: 1), ["Disk 2.5 MB/s", "Write 500 KB/s", "Read 2.0 MB/s", "backup (77): 3.1 MB/s", clock(1)])
        XCTAssertEqual(try text(memory, back: 1), ["Used 9.0 GB", clock(1)])
        XCTAssertEqual(try text(memory, back: 9), ["Memory", "No reading yet"])
        cpu.mouseExited(with: try mouse(.mouseMoved, cpu, x: -5))
        XCTAssertTrue(r.hover != nil, "another graph's text stays")
        _ = try text(cpu, back: 0)
        XCTAssertTrue(disk.mark == nil && memory.mark == nil, "one pointer, one mark, also when AppKit did not say that it left")
        await r.tick(cpu: compiler)
        XCTAssertEqual(r.hover?.count, 5, "the pointer stands still, the samples move")
        let plate = try XCTUnwrap(r.views(ProcessHoverPlateView.self, in: r.window?.contentView).first)
        XCTAssertEqual(plate.convert(plate.bounds, to: nil).maxY, cpu.convert(cpu.bounds, to: nil).minY - 4, accuracy: 1,
                       "under the graph, also in a window with a title bar")
        cpu.mouseExited(with: try mouse(.mouseMoved, cpu, x: -5))
        XCTAssertTrue(r.hover == nil)
        XCTAssertTrue(cpu.markView.shown == nil)
    }

    func testTheHoverTextGoesWithItsGraph() async throws {
        let r = await rig(), model = try XCTUnwrap(r.model)
        await r.tick()
        func point(_ name: String) throws {
            let graph = try r.graph(name)
            graph.mouseEntered(with: try mouse(.mouseMoved, graph, x: graph.bounds.maxX - 1))
            XCTAssertTrue(r.hover != nil, name)
        }
        try point("Disk")
        r.window?.setContentSize(NSSize(width: 840, height: 420))
        await r.settle()
        XCTAssertFalse(r.names.contains("Disk"))
        XCTAssertTrue(r.hover == nil, "it gave way")
        try point("CPU")
        ProcessCommand.graph("CPU").run(in: model)
        await r.settle()
        XCTAssertTrue(r.hover == nil, "switched off")
        try point("Memory")
        model.choice.openChooser()
        await r.settle()
        XCTAssertTrue(r.hover == nil, "under a panel")
        let memory = try r.graph("Memory")
        memory.mouseMoved(with: try mouse(.mouseMoved, memory, x: 20))
        XCTAssertTrue(r.hover == nil)
        model.choice.close()
        await r.settle()
        try point("Memory")
        ProcessCommand.toolbar.run(in: model)
        await r.settle()
        XCTAssertTrue(r.hover == nil, "the toolbar went")
        ProcessCommand.toolbar.run(in: model)
        await r.settle()
        XCTAssertEqual(try r.graph("Memory").data.samples.count, 1, "back with its samples at once")
        try point("Memory")
        weak var graph = try r.graph("Memory")
        r.window?.close()
        XCTAssertTrue(model.frame.hover.shown == nil)
        XCTAssertEqual(r.mac.starts, r.mac.stops)
        await eventually("nothing is left") { graph == nil }
    }

    // MARK: a press, the keys

    func testAClickOpensItsPageAndAControlClickDoesNot() async throws {
        let r = await rig(), strip = try XCTUnwrap(r.strip)
        // AppKit opens the menu it gets for a Control-click, on the screen, and waits for a person. Here it gets none.
        var menus = 0
        strip.menuOf = { menus += 1; return nil }
        for name in ProcessToolGraph.names {
            let graph = try r.graph(name)
            r.system.window?.close()
            menus = 0
            graph.mouseDown(with: try mouse(.leftMouseDown, graph, x: 5, .control))
            XCTAssertGreaterThan(menus, 0, "\(name): AppKit asks the row for its menu")
            XCTAssertTrue(r.system.window == nil)
            graph.mouseDown(with: try mouse(.leftMouseDown, graph, x: 5))
            XCTAssertEqual(r.system.model?.page, name)
            XCTAssertFalse(graph.acceptsFirstResponder)
            XCTAssertEqual(graph.accessibilityRole(), .button)
            XCTAssertEqual([graph.accessibilityLabel(), graph.accessibilityHelp()], [name, "Opens System Information"])
        }
        r.model?.choice.openChooser()
        await r.settle()
        let graph = try r.graph("CPU")
        graph.mouseDown(with: try mouse(.leftMouseDown, graph, x: 5))
        XCTAssertEqual(r.system.model?.page, "Disk", "nothing under a panel")
    }

    func testTheArrowsGoThroughButtonsAndGraphsAndReturnOpens() async throws {
        let r = await rig(), strip = try XCTUnwrap(r.strip)
        await r.tick()
        await r.tick()
        r.window?.makeFirstResponder(strip)
        strip.keyDown(with: try key(123))
        XCTAssertEqual(r.seen.filter(\.hasRing).map(\.item.title), ["Disk"], "round, to the right end")
        XCTAssertEqual(r.feed.said.last, "Disk, R: 2.0 MB/s, W: 500 KB/s. Opens System Information")
        strip.keyDown(with: try key(123))
        strip.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(r.system.model?.page, "Memory")
        strip.keyDown(with: try key(123))
        XCTAssertEqual(r.feed.said.last, "CPU, 30.0%. Opens System Information")
        XCTAssertEqual(try r.graph("CPU").accessibilityValue() as? String, "30.0%")
        strip.keyDown(with: try key(123))
        XCTAssertEqual(strip.buttons.filter(\.hasRing).map(\.title), ["Pause"])
        XCTAssertTrue(r.seen.allSatisfy { !$0.hasRing })
        for _ in 0..<3 { strip.keyDown(with: try key(124)) }
        XCTAssertEqual(r.seen.filter(\.hasRing).map(\.item.title), ["Disk"])
        XCTAssertTrue(try r.graph("CPU").accessibilityPerformPress())
        XCTAssertEqual(r.system.model?.page, "CPU", "VoiceOver's press")
        r.window?.setContentSize(NSSize(width: 560, height: 420))
        await r.settle()
        XCTAssertEqual(strip.current, "refresh", "the graph with the ring gave way")
    }

    /// #3569: from the right click in System Information and from the View menu: the same setting, at once in both windows.
    func testTheSwitchesAreOneSettingForTheToolbarAndSystemInformation() async throws {
        let r = await rig(1_400)
        ProcessGraphStyle.turn = { [unowned main = r.main] in main.turn($0) }
        addTeardownBlock { @MainActor in
            ProcessGraphStyle.turn = ProcessGraphStyle.usualTurn
            ProcessGraphStyle.take(.init())
        }
        let model = try XCTUnwrap(r.model), gigabyte = 1_073_741_824.0
        r.mac.swap = 1 << 29
        model.frame.change { $0.graphsOn = ["Swap"] }
        r.system.open("Memory")
        await r.tick()
        await r.tick()
        let small = try r.graph("Swap"), page = try XCTUnwrap(r.page.last)
        XCTAssertEqual(page.data.title, "Swap used")
        func item(_ title: String) throws -> ProcessMenuItem {
            let menu = page.menu(for: try mouse(.rightMouseDown, page, x: 9))
            return try XCTUnwrap(menu?.items.first { $0.title == title } as? ProcessMenuItem)
        }
        let said = [small.accessibilityValue() as? String, page.accessibilityValue() as? String]
        XCTAssertEqual(said.first, "512 MB used")
        for one in ProcessGraphSwitch.allCases {
            let isOn = try item(one.title).state == .on, command = ProcessCommand.graphs(one)
            XCTAssertEqual(command.look(in: model).isOn, isOn)
            try item(one.title).press()
            await r.settle()
            XCTAssertEqual(r.kept.last?[keyPath: one.path], !isOn, one.title)
            XCTAssertEqual(command.look(in: model).isOn, !isOn)
            XCTAssertEqual([small.look.generation, page.look.generation], Array(repeating: ThemeStore.shared.generation, count: 2), "both are drawn anew")
            XCTAssertEqual([small.plot.top, page.plot.top], Array(repeating: one == .fixed ? 2 * gigabyte : gigabyte, count: 2), one.title)
            XCTAssertEqual([small.accessibilityValue() as? String, page.accessibilityValue() as? String], said, "VoiceOver says the value")
            command.run(in: model)
            await r.settle()
            XCTAssertEqual(try item(one.title).state == .on, isOn)
            XCTAssertEqual([small.plot.top, page.plot.top], [gigabyte, gigabyte])
        }
        let under = ProcessMenu.menu(ProcessMenu.ofToolbar, in: model).items.first { $0.title == "Graphs" }?.submenu?.items
        XCTAssertEqual(under?.map(\.title), ProcessGraphSwitch.allCases.map(\.title), "a right click on the toolbar has them too")
        model.frame.change { $0.graphsOn = [] }
        r.system.open("from-the-future")        // the summary
        await r.settle()
        let summary = try XCTUnwrap(r.page.first)
        XCTAssertEqual(summary.menu(for: try mouse(.rightMouseDown, summary, x: 9))?.items.map(\.title),
                       ["Move Up", "Move Down", "", "Usual Order", "", "Text in Graphs", "Highest Value", "Fixed Scale"])
    }

    // MARK: covered, and a new look

    func testCoveredNothingIsHeldOrDrawn() async throws {
        let r = await rig(), model = try XCTUnwrap(r.model)
        await r.tick()
        let graph = try r.graph("CPU"), system = model.frame.system
        model.frame.system = { r.asked += 1; return system() }
        graph.mouseEntered(with: try mouse(.mouseMoved, graph, x: graph.bounds.maxX - 1))
        r.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.window)
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 1])
        XCTAssertTrue(r.hover == nil)
        let newest = graph.data.newest
        await r.tick()
        XCTAssertEqual(r.asked, 0)
        XCTAssertEqual(graph.data.newest, newest)
        r.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.window)
        await r.tick()
        XCTAssertEqual(r.asked, 1, "once a second for all three")
        XCTAssertGreaterThan(graph.data.newest, newest)
        ProcessCommand.toolbar.run(in: model)
        await r.settle()
        await r.tick()
        XCTAssertEqual(r.asked, 1, "nor without the toolbar")
    }

    func testANewSizeAndThemeKeepTheViews() async throws {
        let store = ThemeStore.shared, scale = store.scale
        defer { store.setScale(scale) }
        let r = await rig(1_400)
        await r.tick()
        let graphs = r.seen
        XCTAssertEqual(graphs.count, 3)
        store.setScale(scale == 1.2 ? 1.1 : 1.2)
        await r.settle()
        XCTAssertEqual(r.seen.count, 3)
        XCTAssertTrue(zip(r.seen, graphs).allSatisfy { $0 === $1 })
        XCTAssertTrue(graphs.allSatisfy { $0.look.generation == store.generation })
    }

    // MARK: on the graphs of System Information

    func testEveryGraphOfCPUAndDiskNamesTheLeader() async throws {
        let r = await rig()
        r.system.open()
        await r.tick(cpu: compiler, disk: backup)
        await r.tick(cpu: compiler, disk: backup)
        func led(_ graphs: [ProcessGraphView]) -> [String] {
            graphs.map { graph in graph.data.lines(graph.data.samples.count - 1).map(\.text).first { $0.contains("(") } ?? "-" }
        }
        XCTAssertEqual(led(r.page), ["compiler (42): 12.5%", "-", "backup (77): 3.1 MB/s", "-", "-"])
        for (page, wanted) in [("CPU", ["compiler (42): 12.5%"]), ("Memory", ["-", "-"]), ("Disk", ["backup (77): 3.1 MB/s", "backup (77): 3.1 MB/s"])] {
            r.system.model?.turn(to: page)
            await r.settle()
            XCTAssertEqual(led(r.page), wanted, page)
        }
    }

    func testADoubleClickOpensTheProgramThatLed() async throws {
        let r = await rig()
        r.system.open("CPU")
        await r.tick(cpu: compiler)
        await r.tick(cpu: compiler)
        await r.tick(isRead: false)
        let graph = try XCTUnwrap(r.page.first), newest = graph.bounds.maxX - 1
        func click(back: Int, clicks: Int = 2) throws {
            graph.mouseDown(with: try mouse(.leftMouseDown, graph, x: newest - 2 * CGFloat(back), clicks: clicks))
        }
        r.fake.look = .there(fakeProcess(42, name: "compiler"), parent: nil)
        try click(back: 1, clicks: 1)
        try click(back: 0)
        try click(back: 2)
        XCTAssertEqual([r.opened.count, r.fake.count("look")], [0, 0], "one click, no leader yet, a gap")
        try click(back: 1)
        XCTAssertEqual(r.opened.count, 1)
        XCTAssertTrue(r.main.details.window(compiler.id) != nil)
        XCTAssertTrue(graph.word == nil)

        r.fake.look = .ended
        try click(back: 1)
        XCTAssertEqual(r.opened.count, 1, "not the window of a program that runs")
        XCTAssertEqual(r.main.ended.model(compiler.id)?.name, "compiler", "what is known of it (#3430)")
        r.fake.look = .failed
        try click(back: 1)
        XCTAssertEqual(graph.markView.shown?.lines.map(\.text), ["compiler could not be read"])
        XCTAssertEqual(graph.accessibilityValue() as? String, "compiler could not be read")
        graph.mouseMoved(with: try mouse(.mouseMoved, graph, x: newest - 4))
        await r.tick(cpu: compiler)
        XCTAssertEqual(graph.markView.shown?.lines.count, 1, "a hand that shakes, and the next second")
        graph.mouseMoved(with: try mouse(.mouseMoved, graph, x: newest - 40))
        graph.mouseMoved(with: try mouse(.mouseMoved, graph, x: newest))
        XCTAssertEqual(graph.markView.shown?.lines.count, 5)

        r.fake.look = .there(ProcessRow(id: compiler.id, parentPID: 1, userID: 501, user: nil, state: .zombie, nice: 0, name: "compiler", path: nil, numbers: nil, rates: nil), parent: nil)

        r.main.extLive = false
        r.main.extLive = true
        XCTAssertTrue(r.main.open(compiler) == nil)
        XCTAssertTrue(r.main.ended.window(compiler.id) != nil, "one that waits for its parent has ended too")
        r.fake.look = .failed
        XCTAssertEqual(r.main.open(compiler), "compiler could not be read")
    }

    func testReturnOpensTheMarkedOneAlsoWithoutTheMainWindow() async throws {
        let r = await rig()
        r.system.open("Disk")
        await r.tick(disk: backup)
        await r.tick(disk: backup)
        r.window?.close()
        r.fake.look = .there(fakeProcess(77, name: "backup"), parent: nil)
        let graph = try XCTUnwrap(r.page.last)
        XCTAssertTrue(graph.accessibilityHelp()?.hasSuffix("Return opens the program that led.") == true)
        r.system.window?.makeFirstResponder(graph)
        graph.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(r.opened.count, 0, "no mark")
        graph.keyDown(with: try key(123, arrow(NSLeftArrowFunctionKey)))
        graph.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(r.opened.count, 1)
        r.fake.look = .ended
        graph.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(r.main.ended.model(backup.id)?.name, "backup")
        r.fake.look = .failed
        graph.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(graph.markView.shown?.lines.map(\.text), ["backup could not be read"])
        graph.keyDown(with: try key(53, "\u{1B}"))
        XCTAssertTrue(graph.markView.shown == nil && graph.word == nil)

        r.system.model?.turn(to: nil)
        await r.settle()
        let summary = try XCTUnwrap(r.page.first { ($0 as? SystemGraphView)?.name == "Disk" })
        summary.mouseDown(with: try mouse(.leftMouseDown, summary, x: summary.bounds.maxX - 1, clicks: 2))
        summary.mouseUp(with: try mouse(.leftMouseUp, summary, x: summary.bounds.maxX - 1, clicks: 2))
        XCTAssertEqual(r.system.model?.page, "Disk", "a graph of the summary opens its page")
        XCTAssertEqual(r.opened.count, 1)
    }

    /// Each reading of the list, also of a covered window; none from a closed one; nothing stays without the extension.
    func testTheListsReadingsSayWhoLed() async throws {
        let r = await rig()
        XCTAssertEqual(r.main.leaders.count, 1)
        r.main.leaders.removeAll()
        r.feed.rows = [fakeProcess(5, name: "renderer", cpu: 2)]
        for n in 1...3 {
            r.feed.go()
            await eventually("read") { r.feed.waits.count == n + 1 }
        }
        XCTAssertEqual(r.main.leaders.count, 3)
        let now = NetworkReader.monotonicSeconds()
        XCTAssertTrue(r.main.leaders.leaders(of: stride(from: now + 0.4, to: now + 0.6, by: 0.001).map { MacSample(time: Date(), steady: $0) })
            .allSatisfy { $0 == nil || $0?.cpu?.name == "renderer" })
        r.window?.close()
        XCTAssertEqual(r.main.leaders.count, 3, "it stays for System Information")
        r.main.extLive = false
        XCTAssertEqual(r.main.leaders.count, 0)
    }

    // MARK: what it costs, how it looks

    func testWhatASecondCosts() async throws {
        let r = await rig(), strip = try XCTUnwrap(r.strip)
        for _ in 0..<520 { r.mac.tick() }
        for n in 1...520 { r.main.leaders.take(ProcessLeaders(time: .distantPast, steady: 100 + Double(n), cpu: compiler, disk: backup)) }
        await eventually("told") { r.seen.allSatisfy { $0.data.newest == 520 } }
        let picture = try XCTUnwrap(strip.bitmapImageRepForCachingDisplay(in: strip.bounds))
        var data: [Double] = [], all: [Double] = []
        for _ in 0..<21 {
            r.mac.tick()
            let start = NetworkReader.monotonicSeconds()
            strip.renewGraphs()
            data.append((NetworkReader.monotonicSeconds() - start) * 1_000)
            for graph in r.seen { graph.cacheDisplay(in: graph.bounds, to: picture) }
            all.append((NetworkReader.monotonicSeconds() - start) * 1_000)
        }
        print("TOOLBAR GRAPHS, one second, three graphs, 512 samples, main thread: data \(data.sorted()[10]) ms, with drawing \(all.sorted()[10]) ms (medians of 21)")
        XCTAssertLessThan(all.sorted()[10], 200)
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3133"), cacheDir: tempDir("3133-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)     // as ThemeStore.apply does
            for (width, name) in [(980, "usual"), (560, "least"), (880, "between")] as [(CGFloat, String)] {
                let r = await rig(width), page = try XCTUnwrap(r.window?.contentView)
                page.appearance = NSApp?.appearance     // Themed takes that of ThemeStore.shared, which is not this store
                for n in 0..<120 {
                    let wave = sin(Double(n) / 7) + sin(Double(n) / 2.3) / 2
                    (r.mac.system, r.mac.user) = (0.08 + 0.03 * wave, 0.25 + 0.12 * wave)
                    (r.mac.read, r.mac.written) = (max(0, wave) * 4_000_000, n % 17 < 3 ? 6_000_000 : 300_000)
                    r.mac.used = UInt64(9 << 30) + UInt64(max(0, wave) * Double(1 << 30))
                    r.main.leaders.take(ProcessLeaders(time: .distantPast, steady: 101 + Double(n), cpu: compiler, disk: backup))
                    r.mac.tick()
                }
                await eventually("told") { r.seen.allSatisfy { $0.data.newest == 120 } }
                func save(_ kind: String, _ view: NSView, _ part: NSRect) throws {
                    view.layoutSubtreeIfNeeded()
                    let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(part.width) * 2, pixelsHigh: Int(part.height) * 2,
                                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    picture.size = part.size
                    view.cacheDisplay(in: part, to: picture)
                    try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-\(theme)-\(kind).png"))
                }
                await r.settle()
                let upper = NSRect(x: 0, y: page.isFlipped ? 0 : page.bounds.maxY - 220, width: page.bounds.width, height: 220)
                try save(name, page, upper)
                guard name == "usual" else { continue }
                let graph = try r.graph("CPU")
                graph.mouseEntered(with: try mouse(.mouseMoved, graph, x: graph.bounds.midX))
                await r.settle()
                try save("hover", page, upper)
                r.system.open("CPU")
                await r.settle()
                let large = try XCTUnwrap(r.page.first)
                large.mouseMoved(with: try mouse(.mouseMoved, large, x: large.bounds.maxX - 61))
                let whole = try XCTUnwrap(r.system.window?.contentView)
                try save("page", whole, whole.bounds)
            }
        }
    }
}
