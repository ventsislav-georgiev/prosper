import AppKit
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3440: the Process Inspector's item in the menu bar. Under XCTest its bar is a private one; no menu opens and no window comes.
@MainActor
final class ProcessMenuBarTests: XCTestCase {
    /// Counts the readings and the waits. A wait ends when the row says so.
    private final class Feed: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [Set<ProcessMenuBarPart>] = [], paused: [Duration] = [], goes = 0, held = false, made = 0
        private var next = ProcessMenuBarSample(MacSample(time: .distantPast, cpuSystem: 0.1, cpuUser: 0.2))

        var reads: [Set<ProcessMenuBarPart>] { lock.withLock { asked } }
        var waits: [Duration] { lock.withLock { paused } }
        var readers: Int { lock.withLock { made } }
        func set(_ sample: ProcessMenuBarSample) { lock.withLock { next = sample } }
        func hold(_ on: Bool) { lock.withLock { held = on } }
        func go() { lock.withLock { goes += 1 } }

        func make() -> @Sendable (Set<ProcessMenuBarPart>) async -> ProcessMenuBarSample {
            lock.withLock { made += 1 }
            return { [self] parts in
                lock.withLock { asked.append(parts) }
                while lock.withLock({ held }) { try? await Task.sleep(for: .milliseconds(2)) }     // a reading hears no cancel
                return lock.withLock { next }
            }
        }
        func pause(_ time: Duration) async throws {
            lock.withLock { paused.append(time) }
            while !lock.withLock({ if goes > 0 { goes -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
        }
    }

    @MainActor private final class Rig {
        let bar = ProcessMenuBar(), feed = Feed(), center = NotificationCenter(), signals: FakeSignals
        var kept: ProcessMenuBarChoice, screen = ScreenGate(), interval = ProcessInterval.two
        var menus: [NSMenu] = [], said: [String] = [], notes: [EndNote] = [], opened: [ProcessIdentity] = []
        let known: ProcessActions, asking: ProcessActions

        init(_ rows: [ProcessRow] = [], isOn: Bool = true, meters: [ProcessMenuBarMeter] = ProcessMenuBarChoice.usual) {
            kept = ProcessMenuBarChoice(isOn: isOn, meters: meters)
            signals = FakeSignals(rows)
            known = ProcessActions(signals: signals.signals, pause: { try await Task.sleep(for: $0) })
            asking = ProcessActions(signals: signals.signals, pause: { try await Task.sleep(for: $0) })
            asking.take(rows, [])
            bar.load = { [unowned self] in kept }
            bar.keep = { [unowned self] in kept = $0 }
            bar.interval = { [unowned self] in interval }
            bar.makeRead = { [feed] in feed.make() }
            bar.pause = { [feed] in try await feed.pause($0) }
            bar.memory = 16
            bar.isStrong = { false }
            bar.screenCenter = { [center] _ in center }
            bar.screenNow = { [unowned self] in screen }
            bar.popUp = { [unowned self] menu, _ in menus.append(menu) }
            let programs = bar.programs
            programs.fed = { nil }
            programs.read = { rows }
            programs.makeActions = { [known] in known }
            programs.isShown = { false }
            programs.show = { [unowned self] in said.append("show") }
            programs.hide = { [unowned self] in said.append("hide") }
            programs.openSystem = { [unowned self] in said.append("system") }
            programs.openSettings = { [unowned self] in said.append("settings") }
            programs.open = { [unowned self] in opened.append($0.id); return nil }
            programs.actions = { [asking] _ in asking }
            programs.tell = { [unowned self] in notes.append($0) }
        }
        func post(_ event: ScreenGate.Event) {
            for (name, one) in ScreenGate.notifications where one == event { center.post(name: name, object: nil) }
        }
    }

    private func rig(_ rows: [ProcessRow] = [], isOn: Bool = true, meters: [ProcessMenuBarMeter] = ProcessMenuBarChoice.usual, live: Bool = true) -> Rig {
        let r = Rig(rows, isOn: isOn, meters: meters)
        addTeardownBlock { @MainActor in
            r.feed.hold(false)
            r.bar.pointerWent()
            r.bar.extLive = false
        }
        r.bar.extLive = live
        return r
    }

    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async {
        for _ in 0..<6000 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), what, file: file, line: line)
    }

    private func meter(_ kind: ProcessMenuBarMeter.Kind, _ form: ProcessMenuBarMeter.Form) -> ProcessMenuBarMeter { .init(kind: kind, form: form) }

    // MARK: on and off

    func testNothingIsReadWhileItIsOff() async {
        let r = rig(isOn: false)
        XCTAssertFalse(ProcessMenuBarChoice().isOn, "off at first")
        XCTAssertTrue(r.bar.item == nil)
        XCTAssertFalse(r.bar.isReading)
        XCTAssertEqual(r.feed.readers, 0)
        r.post(.sleep)
        r.post(.wake)
        XCTAssertFalse(r.bar.isReading, "nothing listens")
        r.bar.change { $0.isOn = true }
        XCTAssertTrue(r.bar.item != nil)
        await until("it reads") { r.feed.waits.count == 1 }
        XCTAssertEqual(r.feed.reads, [[.cpu]], "only what the meter shows")
    }

    func testTheItemGoesWithTheExtensionAndALateReadingDrawsNothing() async {
        let r = rig()
        r.feed.hold(true)
        await until("a reading runs") { r.feed.reads.count == 1 }
        let drawn = r.bar.drawn
        r.bar.extLive = false
        XCTAssertTrue(r.bar.item == nil, "the item is gone")
        XCTAssertFalse(r.bar.isReading)
        r.feed.hold(false)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(r.bar.drawn, drawn)
        XCTAssertTrue(r.bar.samples.isEmpty)
        r.bar.extLive = true
        await until("on again") { r.bar.samples.count == 1 }
        XCTAssertEqual(r.feed.readers, 2, "a reader of its own, whatever became of the first")
    }

    func testThePlainIconReadsNothing() {
        let r = rig(meters: [])
        XCTAssertEqual(r.bar.item?.button?.image?.isTemplate, true)
        XCTAssertFalse(r.bar.isReading)
        XCTAssertEqual(r.feed.readers, 0)
    }

    // MARK: the pace

    func testItReadsNeverMoreOftenThanEveryTwoSeconds() async {
        XCTAssertEqual(ProcessInterval.allCases.map(ProcessMenuBar.wait).min(), .seconds(2))
        XCTAssertEqual(ProcessMenuBar.wait(.ten), .seconds(10), "a slower window is a slower item")
        let r = rig()
        r.interval = .half
        await until("one wait") { r.feed.waits.count == 1 }
        XCTAssertEqual(r.feed.waits.last, .seconds(2))
        r.interval = .five
        r.feed.go()
        await until("two waits") { r.feed.waits.count == 2 }
        XCTAssertEqual(r.feed.waits.last, .seconds(5), "the window's pace is asked each time")
        XCTAssertEqual(r.feed.reads.count, 2)
    }

    func testAnotherFormOfTheSameValueReadsNothingMore() async {
        let r = rig()
        await until("one") { r.feed.waits.count == 1 }
        r.bar.change { $0.toggle(self.meter(.cpu, .number)) }
        XCTAssertEqual(r.feed.readers, 1)
        r.bar.change { $0.toggle(self.meter(.memory, .number)) }
        await until("more is read") { r.feed.reads.last == [.cpu, .memory] }
        XCTAssertEqual(r.feed.readers, 2)
    }

    func testNothingIsReadWhileTheScreenIsLockedOrAsleep() async {
        let r = rig()
        await until("one") { r.feed.waits.count == 1 }
        for (gone, back) in [(ScreenGate.Event.lock, ScreenGate.Event.unlock), (.sleep, .wake)] {
            r.post(gone)
            XCTAssertFalse(r.bar.isReading)
            let reads = r.feed.reads.count
            r.bar.reload()
            XCTAssertFalse(r.bar.isReading, "a change of the settings wakes nothing")
            XCTAssertTrue(r.bar.samples.last?.mac.cpuUser == nil, "a gap in the graph")
            r.post(back)
            XCTAssertTrue(r.bar.isReading)
            await until("at once again") { r.feed.reads.count == reads + 1 && r.bar.samples.last?.mac.cpuUser != nil }
        }
    }

    func testAnItemThatIsMadeWhileTheScreenIsLockedWaits() {
        let r = rig(live: false)
        r.screen.screenLocked = true
        r.bar.extLive = true
        XCTAssertTrue(r.bar.item != nil)
        XCTAssertFalse(r.bar.isReading)
        r.post(.unlock)
        XCTAssertTrue(r.bar.isReading)
    }

    // MARK: the picture

    func testTheSamePictureIsNotDrawnAgain() async {
        let r = rig(meters: [meter(.cpu, .number)])
        await until("one") { r.feed.waits.count == 1 }
        let drawn = r.bar.drawn, image = r.bar.item?.button?.image
        r.feed.go()
        await until("two") { r.feed.waits.count == 2 }
        XCTAssertEqual(r.bar.samples.count, 2)
        XCTAssertEqual(r.bar.drawn, drawn)
        XCTAssertTrue(r.bar.item?.button?.image === image)
        r.feed.set(ProcessMenuBarSample(MacSample(time: .distantPast, cpuSystem: 0.4, cpuUser: 0.2)))
        r.feed.go()
        await until("three") { r.feed.waits.count == 3 }
        XCTAssertEqual(r.bar.drawn, drawn + 1)
        XCTAssertEqual(r.bar.item?.button?.accessibilityValue() as? String, "CPU 60%")
    }

    private let half = ProcessMenuBarSample(MacSample(time: .distantPast, cpuSystem: 0.25, cpuUser: 0.25, memoryUsed: 8, diskRead: 2_000_000, diskWrite: 0,
                                                      netReceived: 10, netSent: 5, gpu: 1, gpuMemory: 4, hottestCPU: 55, hottestGPU: 61), pressure: 0.2)

    func testEachMeterSaysItsValueAndADashWithoutOne() {
        func number(_ kind: ProcessMenuBarMeter.Kind) -> String { meter(kind, .number).number(half, memory: 16) }
        XCTAssertEqual(ProcessMenuBarMeter.Kind.allCases.map(number), ["50%", "50%", "2.0 MB/s", "15 B/s", "100%", "25%", "20%", "61\u{B0}"])
        for one in ProcessMenuBarMeter.all {
            XCTAssertEqual(one.number(.init(), memory: 16), ProcessCellContent.dash, one.title)
            XCTAssertEqual(one.line(.init(), memory: 16), "\(one.kind.title): \(ProcessCellContent.dash)")
            XCTAssertTrue(one.line(half, memory: 16).hasPrefix("\(one.kind.title): "))
            let odd = ProcessMenuBarSample(MacSample(time: .distantPast, cpuSystem: .nan, cpuUser: 1, memoryUsed: .infinity, diskRead: -1, diskWrite: 1,
                                                     netReceived: .infinity, netSent: 1, gpu: .nan, gpuMemory: -4, hottestCPU: .nan), pressure: .nan)
            XCTAssertEqual(one.number(odd, memory: 16), ProcessCellContent.dash, "\(one.title): no number is made up")
        }
    }

    func testTheWidthStaysWhateverTheNumbersAre() {
        let small = ProcessMenuBarSample(MacSample(time: .distantPast, cpuSystem: 0, cpuUser: 0, memoryUsed: 0, diskRead: 0, diskWrite: 0,
                                                   netReceived: 999_900_000, netSent: 0, gpu: 0, gpuMemory: 0, hottestCPU: 100))
        for one in ProcessMenuBarMeter.all {
            let widths = Set([[], [half], [small]].map { ProcessMenuBarPicture([one], $0, memory: 16, isStrong: false).width })
            XCTAssertEqual(widths.count, 1, one.title)
            for sample in [half, small] where one.form == .number {
                XCTAssertLessThanOrEqual(ProcessMenuBarPicture.room(one.number(sample, memory: 16)), widths.first ?? 0, one.title)
            }
        }
    }

    /// Reads the pixels of the picture as drawn for a bar with so many pixels a point.
    private func pixels(_ picture: ProcessMenuBarPicture, _ fine: Int, isDark: Bool) throws -> (at: (Int, Int) -> [UInt8], width: Int, height: Int) {
        let width = picture.width * fine, height = ProcessMenuBarPicture.height * fine
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: CGFloat(fine), y: CGFloat(fine))
        picture.draw(in: context, isDark: isDark)
        let bytes = Array(UnsafeRawBufferPointer(start: try XCTUnwrap(context.data), count: width * height * 4))
        return ({ x, up in Array(bytes[((height - 1 - up) * width + x) * 4..<((height - 1 - up) * width + x) * 4 + 4]) }, width, height)
    }

    func testTheGraphIsSharpAtOneAndTwoPixelsAPoint() throws {
        let some = (0..<14).map { ProcessMenuBarSample(MacSample(time: .distantPast, cpuSystem: Double($0) / 41, cpuUser: Double($0) / 37)) }
        let picture = ProcessMenuBarPicture([meter(.cpu, .graph)], some, memory: 16, isStrong: false)
        for fine in [1, 2] {
            for isDark in [true, false] {
                let (at, width, height) = try pixels(picture, fine, isDark: isDark)
                var colours: Set<[UInt8]> = []
                for x in 0..<width { for y in 0..<height { colours.insert(at(x, y)) } }
                XCTAssertEqual(colours.count, 3, "the ground and the two parts, no half colour at an edge: \(fine), \(isDark)")
                XCTAssertEqual(at(width - 1, 0)[3], 255, "the newest stands at the right")
            }
        }
    }

    /// The bar draws the image in its own look, whatever the theme is.
    func testTheImageTakesTheLookOfTheBar() throws {
        let picture = ProcessMenuBarPicture([meter(.cpu, .bar)], [half], memory: 16, isStrong: false), image = picture.image()
        for (name, isDark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: picture.width, pixelsHigh: ProcessMenuBarPicture.height, bitsPerSample: 8,
                                                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                image.draw(in: NSRect(x: 0, y: 0, width: picture.width, height: ProcessMenuBarPicture.height))
                NSGraphicsContext.restoreGraphicsState()
            }
            // The empty upper half: a weak ground of the colour of the text.
            let ground = try XCTUnwrap(bitmap.colorAt(x: 3, y: 1))
            XCTAssertGreaterThan(ground.alphaComponent, 0.05)
            XCTAssertEqual(ground.redComponent > 0.5, isDark, name.rawValue)
        }
    }

    func testTheColoursReadOnALightAndOnADarkBar() {
        func color(_ paint: ProcessMenuBarPicture.Paint) -> Color { Color(.sRGB, red: paint.red, green: paint.green, blue: paint.blue) }
        for isStrong in [false, true] {
            let picture = ProcessMenuBarPicture(ProcessMenuBarMeter.all, [half], memory: 16, isStrong: isStrong)
            XCTAssertEqual(picture.parts.count, ProcessMenuBarMeter.all.count)
            for (part, meter) in zip(picture.parts, ProcessMenuBarMeter.all) {
                for (inks, ground) in [(part.onDark, Color.black), (part.onLight, Color.white)] {
                    for paint in [inks.first, inks.second] {
                        XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(color(paint), ground), isStrong ? 6.99 : 4.49, meter.title)
                    }
                }
            }
        }
    }

    // MARK: the choice

    func testTheChoiceIsKeptInItsOrderAndRubbishIsLeftOut() {
        let keys = ["processInspectorMenuBar", "processInspectorMenuBarMeters"], before = keys.map { Preferences.defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { Preferences.defaults.set(value, forKey: key) } }
        for key in keys { Preferences.defaults.removeObject(forKey: key) }
        XCTAssertEqual(Preferences.processInspectorMenuBar, ProcessMenuBarChoice())
        var choice = ProcessMenuBarChoice(isOn: true)
        choice.toggle(meter(.memory, .number))
        choice.toggle(meter(.network, .graph))
        choice.move(meter(.network, .graph), by: -1)
        choice.move(meter(.memory, .number), by: 1)      // is the last one
        Preferences.processInspectorMenuBar = choice
        XCTAssertEqual(Preferences.processInspectorMenuBar, choice)
        XCTAssertEqual(choice.meters.map(\.stored), ["cpu.graph", "network.graph", "memory.number"])
        XCTAssertEqual(ProcessMenuBarChoice.meters(stored: ["gpu.number", "x.graph", "memory.bar", "gpu.number", ""]), [meter(.gpu, .number)])
        XCTAssertEqual(ProcessMenuBarChoice.meters(stored: 7), ProcessMenuBarChoice.usual)
        XCTAssertEqual(ProcessMenuBarChoice.meters(stored: [String]()), [], "only an icon")
        XCTAssertEqual(Set(ProcessMenuBarMeter.all.map(\.stored)).count, ProcessMenuBarMeter.all.count)
    }

    // MARK: the tip

    func testTheTipLooksAtTheProgramsOnlyWhileThePointerIsThere() async {
        let r = rig([fakeProcess(1, cpu: 0.1), fakeProcess(2, name: "busy", cpu: ProcessFormat.cores / 2)], meters: [meter(.cpu, .graph), meter(.cpu, .number)])
        let lists = Counter(), rows = [fakeProcess(2, name: "busy", cpu: Double(SystemFacts.current.logicalCores) / 2)]
        r.bar.programs.read = { lists.add(); return rows }
        await until("a value") { r.feed.waits.count == 1 }
        XCTAssertEqual(lists.count, 0)
        r.bar.pointerCame()
        r.bar.pointerCame()
        XCTAssertTrue(r.bar.tipText.hasSuffix("\nBusiest program: reading\u{2026}"), r.bar.tipText)
        await until("the busiest") { r.bar.busiest != nil }
        XCTAssertEqual(lists.count, 1)
        let lines = r.bar.tipText.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2, "one line for CPU, though two meters show it")
        XCTAssertEqual(lines.first, "CPU: \(SystemText.text(0.3, .percent))")
        XCTAssertEqual(lines.last, "Busiest program: busy, \(SystemText.text(0.5, .percent))")
        r.bar.pointerWent()
        XCTAssertTrue(r.bar.busiest == nil)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }

    // MARK: a press

    private func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
    }

    func testAClickOpensTheMainWindowWhileThereIsNoSmallOne() throws {
        let r = rig(meters: [meter(.memory, .number)]), before = ProcessMenuBar.openSmall, button = try XCTUnwrap(r.bar.item?.button)
        defer { ProcessMenuBar.openSmall = before }
        r.bar.press(click(.leftMouseUp), button)
        XCTAssertEqual(r.said, ["show"])
        var sections: [ProcessMenuBarSection] = []
        ProcessMenuBar.openSmall = { sections.append($1); return true }
        r.bar.press(nil, button)        // Space, Return, VoiceOver
        XCTAssertEqual(sections, [.memory])
        XCTAssertEqual(r.said, ["show"], "the small one is enough")
        XCTAssertTrue(r.menus.isEmpty)
        r.bar.press(click(.rightMouseUp), button)
        r.bar.press(click(.leftMouseUp, .control), button)
        XCTAssertEqual(r.menus.count, 2)
        XCTAssertEqual(sections.count, 1)
    }

    func testEachPartOfTheItemHasItsPartOfTheSmallWindow() {
        for section in ProcessMenuBarSection.allCases { XCTAssertNotNil(ProcessSmallSection(rawValue: section.rawValue), "\(section)") }
    }

    func testTheMeterUnderThePointerIsMeant() {
        let r = rig(meters: [meter(.cpu, .graph), meter(.disk, .graph)]), width = CGFloat(2 * ProcessMenuBarPicture.graphWidth + ProcessMenuBarPicture.gap)
        XCTAssertEqual(r.bar.section(at: 5, in: width), .cpu)
        XCTAssertEqual(r.bar.section(at: width - 5, in: width), .disk)
        XCTAssertEqual(r.bar.section(at: width + 50, in: width), .disk)
        XCTAssertEqual(r.bar.section(at: nil, in: width), .cpu)
        XCTAssertEqual(rig(meters: []).bar.section(at: 5, in: width), .graphs)
    }

    // MARK: the menu

    private func press(_ menu: NSMenu, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let item = menu.items.first(where: { $0.title == title }) as? ProcessMenuItem else { return XCTFail("no entry \(title)", file: file, line: line) }
        XCTAssertTrue(item.isEnabled, title, file: file, line: line)
        item.press()
    }

    func testTheMenuHasItsEntriesInOrder() throws {
        let r = rig()
        let menu = r.bar.menu()
        XCTAssertEqual(menu.items.map(\.title), ["Show Process Inspector", "System Information", "", "Processes", "Meters", "", "Process Inspector Settings\u{2026}"])
        for title in ["Show Process Inspector", "System Information", "Process Inspector Settings\u{2026}"] { press(menu, title) }
        r.bar.programs.isShown = { true }
        press(r.bar.menu(), "Hide Process Inspector")
        XCTAssertEqual(r.said, ["show", "system", "settings", "hide"])
        let meters = try XCTUnwrap(menu.items.first { $0.title == "Meters" }?.submenu)
        XCTAssertEqual(meters.items.filter { $0.state == .on }.map(\.title), ["CPU Graph"])
        press(meters, "Memory Number")
        XCTAssertEqual(r.kept.meters, [meter(.cpu, .graph), meter(.memory, .number)])
        press(try XCTUnwrap(r.bar.menu().items.first { $0.title == "Meters" }?.submenu), "Only an Icon")
        XCTAssertEqual(r.kept.meters, [])
    }

    func testTheFifteenBusiestStandByName() {
        var rows = (1...20).map { fakeProcess(Int32($0), name: "p\(100 - $0)", cpu: Double($0) / 100) }
        rows += [fakeProcess(0, name: "kernel", cpu: 9), fakeProcess(50, name: "rests", cpu: 0), fakeProcess(51, name: "odd", cpu: .nan)]
        let shown = ProcessMenuBarPrograms.busiest(rows, user: 501)
        XCTAssertEqual(shown.map(\.id.pid), (6...20).reversed().map { Int32($0) }, "by name, and the five that do least are not there")
        XCTAssertEqual(ProcessMenuBarPrograms.busiest(rows, user: 7).count, 0, "of many, those of other users go")
        XCTAssertEqual(ProcessMenuBarPrograms.busiest(Array(rows.suffix(3)), user: 7).map(\.name), ["odd", "rests"], "of few, they stay")
    }

    func testTheListComesWhenItIsReadAndSaysSoUntilThen() async throws {
        let app = fakeProcess(7, name: "api", cpu: 0.5), r = rig([app])
        let below = NSMenu(), task = r.bar.programs.fill(below)
        XCTAssertEqual(below.items.map(\.title), ["Reading\u{2026}"])
        XCTAssertEqual(below.items.first?.isEnabled, false)
        await task.value
        XCTAssertEqual(below.items.map(\.title), ["api (7)"])
        XCTAssertTrue(below.items.first?.image != nil)
        let one = try XCTUnwrap(below.items.first?.submenu)
        XCTAssertEqual(one.numberOfItems, 0, "nothing is asked about a program before its menu opens")
        one.delegate?.menuNeedsUpdate?(one)
        one.delegate?.menuNeedsUpdate?(one)
        XCTAssertEqual(one.items.map(\.title), ["End\u{2026}", "Force End\u{2026}", "Suspend\u{2026}", "Priority", "", "Properties\u{2026}"], "it is no app: no Restart")
        r.bar.programs.read = { nil }
        await r.bar.programs.fill(below).value
        XCTAssertEqual(below.items.last?.title, "The programs could not be read")
    }

    func testAnActionAsksInTheWindowOfTheProgram() {
        let app = fakeProcess(7, name: "api", cpu: 0.5), r = rig([app])
        r.known.take([app], [])
        let menu = NSMenu()
        r.bar.programs.fill(menu, app, r.known)
        press(menu, "End\u{2026}")
        XCTAssertEqual(r.opened, [app.id])
        XCTAssertTrue(r.asking.question != nil, "the same question as in the list")
        XCTAssertEqual(r.signals.sent, [], "nothing is sent before the answer")
        press(menu, "Properties\u{2026}")
        XCTAssertEqual(r.opened, [app.id, app.id])
        r.bar.programs.open = { _ in "20 windows are open" }
        press(menu, "Properties\u{2026}")
        XCTAssertEqual(r.notes.map(\.text), ["20 windows are open"])
    }

    func testAnotherProgramWithTheSameNumberIsLeftAlone() {
        let app = fakeProcess(7, name: "api", cpu: 0.5), r = rig([app])
        r.known.take([app], [])
        let menu = NSMenu()
        r.bar.programs.fill(menu, app, r.known)
        r.signals.add(fakeProcess(7, start: 99, name: "other"))
        press(menu, "End\u{2026}")
        XCTAssertEqual(r.opened, [])
        XCTAssertTrue(r.asking.question == nil)
        XCTAssertEqual(r.notes, [.refused(EndTarget(id: app.id, name: "api"), "it has ended")])
    }

    // MARK: the reader

    private final class Calls {
        var made: [String: Int] = [:], read: [String: Int] = [:], now = 100.0, had: MacSample?
        func maker<T>(_ name: String, _ value: T?) -> () -> () throws -> T {
            { [self] in
                made[name, default: 0] += 1
                return { [self] in
                    read[name, default: 0] += 1
                    guard let value else { throw CancellationError() }
                    return value
                }
            }
        }
    }

    private func reader(_ calls: Calls) -> ProcessMenuBarReader {
        var sources = ProcessMenuBarSources()
        sources.cpu = calls.maker("cpu", nil)
        sources.memory = calls.maker("memory", nil)
        sources.disk = calls.maker("disk", DiskSample(readBytesPerSec: 3, writeBytesPerSec: 4, totalRead: 0, totalWritten: 0, volumes: [], isWriteKnown: false))
        sources.network = calls.maker("network", nil)
        sources.gpu = calls.maker("gpu", GPUSample(utilization: 0.5, name: "GPU", usedMemory: 9, isMemoryKnown: false))
        sources.heat = calls.maker("heat", MacHeat())
        sources.pressure = { calls.read["pressure", default: 0] += 1; return 0.25 }
        return ProcessMenuBarReader(sources, history: { calls.had }, clock: { calls.now })
    }

    func testOnlyWhatIsAskedForIsReadAndNotWhatAWindowHasJustRead() {
        let calls = Calls(), reader = reader(calls)
        let first = reader.take([.disk, .gpu])
        XCTAssertEqual(calls.read, ["disk": 1, "gpu": 1])
        XCTAssertEqual(first.mac.diskRead, 3)
        XCTAssertTrue(first.mac.diskWrite == nil && first.mac.gpuMemory == nil && first.pressure == nil, "not known is no 0")
        XCTAssertEqual(first.mac.gpu, 0.5)
        calls.had = MacSample(time: .distantPast, cpuSystem: 0.1, cpuUser: 0.2, memoryUsed: 5, diskRead: 6, diskWrite: 7)
        let second = reader.take([.cpu, .memory, .disk, .gpu, .pressure])
        XCTAssertEqual([second.mac.cpuSystem, second.mac.cpuUser, second.mac.memoryUsed, second.mac.diskRead, second.mac.diskWrite], [0.1, 0.2, 5, 6, 7])
        XCTAssertEqual(calls.read, ["disk": 1, "gpu": 2, "pressure": 1], "the window has no GPU: that is read here")
        calls.had = nil
        XCTAssertTrue(reader.take([.cpu, .memory, .network]).mac.cpuUser == nil, "a reader that fails is a gap")
    }

    func testAReaderStartsAnewAfterALongRestAndTheSensorsAreAskedSeldom() {
        let calls = Calls(), reader = reader(calls)
        _ = reader.take([.disk, .temperature])
        calls.now += 2
        _ = reader.take([.disk, .temperature])
        XCTAssertEqual(calls.made["disk"], 1)
        XCTAssertEqual(calls.read["disk"], 2)
        XCTAssertEqual(calls.read["heat"], 1)
        calls.now += ProcessMenuBarReader.longest + 1
        _ = reader.take([.disk, .temperature])
        XCTAssertEqual(calls.made["disk"], 2, "no rate over the time the Mac slept")
        XCTAssertEqual(calls.read["heat"], 2)
        calls.now = 0
        _ = reader.take([.disk])
        XCTAssertEqual(calls.made["disk"], 3, "the clock went back")
    }

    /// Prints what one update costs here: the four totals of this Mac, the picture, and its pixels. No limit: a busy Mac is no fault.
    func testWhatOneUpdateCosts() throws {
        let reader = ProcessMenuBarReader(ProcessMenuBarSources(), history: { nil }), clock = ContinuousClock()
        let meters = [meter(.cpu, .graph), meter(.memory, .number), meter(.disk, .graph), meter(.network, .number)]
        let parts = Set(meters.map(\.kind.part))
        var samples = [reader.take(parts)]
        let rounds = 50
        let read = clock.measure { for _ in 0..<rounds { samples.append(reader.take(parts)) } }
        XCTAssertTrue(samples.last?.mac.memoryUsed != nil)
        var picture = ProcessMenuBarPicture(meters, samples, memory: 16e9, isStrong: false)
        let made = clock.measure { for _ in 0..<rounds { picture = ProcessMenuBarPicture(meters, samples, memory: 16e9, isStrong: false) } }
        let drawn = try clock.measure { for _ in 0..<rounds { _ = try pixels(picture, 2, isDark: true) } }
        print("MENU BAR UPDATE, mean of \(rounds): read (off main) \(read / rounds), picture \(made / rounds), draw \(drawn / rounds)")
    }
}
