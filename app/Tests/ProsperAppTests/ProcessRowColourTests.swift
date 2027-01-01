import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private func program(_ pid: Int32, parent: Int32 = 500, start: Int = 10, name: String? = nil, path: String? = "/opt/tools/x", user: uid_t = geteuid(),
                     state: ProcessState? = .running, isTraced: Bool = false, isBackground: Bool? = false, cpu: Double = 0) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: user,
               user: user == 0 ? "root" : "example", state: state, nice: 0, name: name ?? "p\(pid)", path: path,
               numbers: ProcessNumbers(cpuSeconds: 1, memory: 1 << 20, diskRead: 0, diskWritten: 0),
               rates: ProcessRates(cpu: cpu, diskRead: 0, diskWritten: 0), isTraced: isTraced, isBackground: isBackground)
}

/// Rows of every kind that a reading alone can say.
private let everyKind = [
    program(1, parent: 0, name: "launchd", path: "/sbin/launchd", user: 0),
    program(20, parent: 1, name: "toold", path: "/opt/tools/toold", user: 0),
    program(30, parent: 1, name: "syncer", path: "/Users/example/bin/syncer"),
    program(40, parent: 1, name: "Editor", path: "/Applications/Editor.app/Contents/MacOS/Editor"),
    program(41, parent: 40, name: "language-server", path: "/Applications/Editor.app/Contents/Resources/ls"),
    program(42, parent: 40, name: "build", state: .stopped),
    program(43, parent: 40, name: "app-under-test", isTraced: true),
    program(50, parent: 1, name: "indexer", path: "/Applications/Editor.app/Contents/Library/indexer", isBackground: true),
    program(60, parent: 1, name: "WindowServer", path: "/System/Library/WindowServer", user: 88),
    program(70, parent: 500, name: "database", path: "/opt/tools/database", user: 70),
]

/// #3091: which colour a row has.
@MainActor
final class ProcessRowColourTests: XCTestCase {
    private func kind(_ row: ProcessRow, off: Set<ProcessRowKind> = []) -> ProcessRowKind? {
        ProcessRowKind.first(ProcessRowTraits(row, ownUser: geteuid()), off: off)
    }

    func testTheRule() {
        XCTAssertEqual(everyKind.map { kind($0) }, [.system, .root, .job, .own, .own, .suspended, .debugged, .background, .system, nil])
        XCTAssertEqual(ProcessRowKind.allCases, [.new, .ended, .debugged, .suspended, .notResponding, .background, .root, .system, .job, .own], "the order that wins")
        let all = program(9, parent: 1, path: "/opt/x", user: 0, state: .stopped, isTraced: true, isBackground: true)
        var off: Set<ProcessRowKind> = [], seen: [ProcessRowKind] = []
        while let next = kind(all, off: off) { seen.append(next); off.insert(next) }
        XCTAssertEqual(seen, [.debugged, .suspended, .background, .root, .job], "a switch off gives the next one")
        XCTAssertEqual(kind(program(9, parent: 1, path: "/usr/libexec/x"), off: [.system]), .job)
        XCTAssertEqual(kind(program(9, parent: 1, path: "/usr/libexec/x"), off: [.system, .job]), .own)
        // What is not known is not guessed.
        XCTAssertEqual(kind(program(9, parent: 1, path: nil, isBackground: nil)), .own)
        XCTAssertNil(kind(program(9, parent: 1, path: nil, user: 0, state: nil)))
        XCTAssertEqual(kind(program(0, parent: 0, path: nil, user: 0)), .system, "the kernel")
        XCTAssertEqual(kind(program(9, state: .sleeping)), .own)
    }

    func testThePlacesOfMacOSAndTheAppsOfThePerson() {
        for path in ["/System/Library/x", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari", "/usr/sbin/x",
                     "/usr/libexec/x", "/bin/zsh", "/sbin/launchd", "/Library/Apple/usr/x"] { XCTAssertTrue(ProcessRowTraits.isOfMacOS(path), path) }
        for path in ["/usr/local/bin/x", "/System/Volumes/Data/Users/example/x", "/Library/x", "/opt/bin/x", "/Users/example/usr/bin/x", "/binary/x"] {
            XCTAssertFalse(ProcessRowTraits.isOfMacOS(path), path)
        }
        for path in ["/Applications/A.app/Contents/MacOS/A", "/Applications/A.app/Wrapper/B.app/B", "/private/var/containers/Bundle/Application/1/B.app/B"] {
            XCTAssertTrue(ProcessRowTraits.isApp(path), path)
        }
        for path in ["/Applications/A.app/Contents/Library/LoginItems/B.app/Contents/MacOS/B", "/Applications/A.app/Contents/Helpers/b", "/opt/x",
                     "/Applications/A.app/Contents/MacOS/sub/b", "/Applications/A.app/Wrapper/B.app/PlugIns/c.appex/c"] { XCTAssertFalse(ProcessRowTraits.isApp(path), path) }
    }

    func testTheKernelsFlagAndRole() {
        var info = kinfo_proc()
        XCTAssertFalse(ProcessSource.record(info).isTraced)
        info.kp_proc.p_flag = P_TRACED
        XCTAssertTrue(ProcessSource.record(info).isTraced)
        XCTAssertNil(ProcessSource.liveIsBackground(0), "0 would ask about this program")
        XCTAssertNotNil(ProcessSource.liveIsBackground(getpid()))
        let record = ProcessSource.record(info)
        var source = ProcessSource.live
        source.list = { [record] }
        source.usage = { _ in nil }
        source.path = { _ in nil }
        source.isBackground = { _ in true }
        var table = ProcessTable(source: source)
        let row = table.read()?.first
        XCTAssertEqual(row?.isTraced, true)
        XCTAssertEqual(row?.isBackground, true)
    }

    func testTheSwitchesAreKept() {
        for damaged in [nil, "root", 5, ["a": 1], Data()] as [Any?] { XCTAssertEqual(ProcessRowKind.off(stored: damaged), []) }
        XCTAssertEqual(ProcessRowKind.off(stored: ["root", 5, "from-the-future", "own"] as [Any]), [.root, .own])
        let key = "processInspectorColoursOff", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.defaults.set(["root"], forKey: key)
        let model = ProcessInspectorWindow().makeModel()        // never started: it reads no real process
        XCTAssertEqual(model.coloursOff, [.root])
        model.toggleColour(.job)
        XCTAssertEqual(Preferences.defaults.stringArray(forKey: key), ["job", "root"])
        model.setColoursOff([])
        XCTAssertEqual(Preferences.defaults.stringArray(forKey: key), [])
        model.stop()
        model.toggleColour(.job)
        XCTAssertEqual(Preferences.processInspectorColoursOff, [], "a closed window keeps nothing")
    }

    // MARK: colours

    /// Every bundled theme, with and without Increase Contrast.
    private func eachTheme(_ body: @MainActor (_ name: String, _ isDark: Bool, _ paints: [ProcessRowKind: ProcessRowPaint]) -> Void) throws {
        let palette = ThemeRuntime.palette, contrast = ThemeRuntime.increaseContrast
        defer { ThemeRuntime.palette = palette; ThemeRuntime.increaseContrast = contrast }
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions", isDirectory: true)
        let bundled = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        XCTAssertGreaterThan(bundled.count, 20)
        var palettes = [("built in", ThemePalette.default)]
        for folder in bundled {
            let spec = try ThemeSpec.decode(Data(contentsOf: folder.appendingPathComponent("theme.json")))
            palettes.append((folder.lastPathComponent, ThemePalette.resolve(spec)))
        }
        for (name, palette) in palettes {
            for more in [false, true] {
                ThemeRuntime.palette = palette
                ThemeRuntime.increaseContrast = more
                let isDark = ProcessRowPaint.luminance(NSColor(Neon.textPrimary)) > ProcessRowPaint.luminance(NSColor(Neon.card))
                body(name + (more ? ", more contrast" : ""), isDark, ProcessRowPaint.all())
            }
        }
    }

    private func lab(_ color: NSColor) -> [Double] {
        let c = color.usingColorSpace(.sRGB) ?? color
        func linear(_ v: CGFloat) -> Double { v <= 0.03928 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
        let (r, g, b) = (linear(c.redComponent), linear(c.greenComponent), linear(c.blueComponent))
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16 / 116 }
        let x = f((0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.9505), y = f(0.2126 * r + 0.7152 * g + 0.0722 * b), z = f((0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.089)
        return [116 * y - 16, 500 * (x - y), 200 * (y - z)]
    }

    /// #3158: as seen without red (protan) or green (deutan) cones: Machado, Oliveira and Fernandes 2009, severity 1.
    private func seenWithout(_ color: NSColor, _ m: [[Double]]) -> NSColor {
        let c = color.usingColorSpace(.sRGB) ?? color
        let l = [c.redComponent, c.greenComponent, c.blueComponent].map { v in v <= 0.04045 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
        let o = m.map { row -> CGFloat in
            let v = min(max(zip(row, l).map(*).reduce(0, +), 0), 1)
            return CGFloat(v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055)
        }
        return NSColor(srgbRed: o[0], green: o[1], blue: o[2], alpha: 1)
    }

    /// #3158: no two kinds of program look the same to someone who does not tell red from green. Before, the least was 1.3.
    func testTheColoursAreApartWithoutRedAndGreen() throws {
        let sights = [[[0.367322, 0.860646, -0.227968], [0.280085, 0.672501, 0.047413], [-0.011820, 0.042940, 0.968881]],
                      [[0.152286, 1.052583, -0.204868], [0.114503, 0.786281, 0.099216], [-0.003882, -0.048116, 1.051998]]]
        var least = (Double.infinity, "")
        try eachTheme { name, _, paints in
            for (n, sight) in sights.enumerated() {
                let seen = ProcessRowKind.allCases.compactMap { kind in paints[kind].map { (kind, lab(seenWithout($0.fill, sight))) } }
                for (i, a) in seen.enumerated() {
                    for b in seen[..<i] {
                        let apart = zip(a.1, b.1).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot()
                        if apart < least.0 { least = (apart, "\(name) \(n == 0 ? "deutan" : "protan") \(a.0) \(b.0)") }
                    }
                }
            }
        }
        print("ROW COLOURS least distance without red and green \(least)")
        XCTAssertGreaterThan(least.0, 5, least.1)
    }

    func testTheTextIsReadableOnEachColourAndTheColoursAreApart() throws {
        var seen = Set<Bool>(), least = (Double.infinity, "")
        try eachTheme { name, isDark, paints in
            seen.insert(isDark)
            XCTAssertEqual(paints.count, 22, "the ten of a program, that of an unsigned library, the three of memory, the two of a thread, and the six of the person")
            for (kind, paint) in paints {
                XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: paint.text), Color(nsColor: paint.fill)), 4.5, "\(name) \(kind)")
                XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: paint.dim), Color(nsColor: paint.fill)), 4.5, "\(name) \(kind)")
                let light = [kind.rgb >> 16 & 0xFF, kind.rgb >> 8 & 0xFF, kind.rgb & 0xFF].map { Int($0) }
                let fill = [paint.fill.redComponent, paint.fill.greenComponent, paint.fill.blueComponent].map { Int(($0 * 255).rounded()) }
                if isDark {
                    XCTAssertEqual(paint.text, NSColor(Neon.textPrimary), "\(name) \(kind): the theme's own text")
                    let pure = NSColor(srgbRed: CGFloat(light[0]) / 255, green: CGFloat(light[1]) / 255, blue: CGFloat(light[2]) / 255, alpha: 1)
                    if kind != .suspended { XCTAssertEqual(paint.fill.hueComponent, pure.hueComponent, accuracy: 0.01, "\(name) \(kind)") }
                } else {
                    XCTAssertEqual(fill, light, "\(name) \(kind)")
                }
                if isDark, kind != .system, ProcessRowKind.allCases.contains(kind), let system = paints[.system] {   // #3158
                    XCTAssertLessThan(ProcessRowPaint.luminance(system.fill), ProcessRowPaint.luminance(paint.fill), "\(name) \(kind): macOS is the quiet one")
                }
                for (other, second) in paints where other.rawValue < kind.rawValue {
                    let apart = zip(lab(paint.fill), lab(second.fill)).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot()
                    if apart < least.0 { least = (apart, "\(name) \(kind) \(other)") }
                }
            }
        }
        XCTAssertEqual(seen, [true, false], "light and dark themes")
        print("ROW COLOURS least distance \(least)")
        XCTAssertGreaterThan(least.0, 12, least.1)
    }

    // MARK: the tooltip

    func testTheTooltipSaysWhatIsKnown() {
        var row = program(7, path: "/opt/a\nb", user: 0)
        XCTAssertEqual(ProcessNameTip.text(row, .root), "Path: /opt/a b\nUser: root\nRoot: Runs as root and is not part of macOS")
        var facts = ProcessFacts()
        facts.responsible = .given(ProcessResponsible(pid: 40, name: "Editor"))
        facts.bundle = .given(ProcessBundle(name: "Tool", version: "1.2", identifier: "com.example.tool"))
        row.facts = facts
        XCTAssertEqual(ProcessNameTip.text(row, nil), "Path: /opt/a b\nUser: root\nResponsible app: Editor (40)\nBundle: Tool 1.2 (com.example.tool)")
        facts.responsible = .given(ProcessResponsible(pid: 7, name: "p7"))
        facts.bundle = .given(ProcessBundle(problem: .noBundle))
        row.facts = facts
        XCTAssertEqual(ProcessNameTip.text(row, nil), "Path: /opt/a b\nUser: root", "itself and no bundle say nothing")
    }

    /// Printed, not asserted: a debug build on a shared machine.
    func testThirteenHundredRowsPrintTheirTime() {
        let rows = (1...1_300).map { program(Int32($0), parent: $0 % 3 == 0 ? 1 : 2, path: "/Applications/A\($0).app/Contents/MacOS/a") }
        let next = rows.dropFirst(20) + (2_000...2_020).map { program($0) }
        func time(_ body: () -> Void) -> Double {
            (0..<21).map { _ in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                body()
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
            }.sorted()[10]
        }
        let traits = time { _ = ProcessRowTraits.of(rows) }
        let marks = time { _ = ProcessRowPast(last: rows, isGap: false, round: 1).marks(for: Array(next)) }
        print("ROW COLOURS 1300 rows, off the main thread: kinds \(traits) ms, new and ended \(marks) ms")
        XCTAssertEqual(ProcessRowPast(last: rows, isGap: false, round: 1).marks(for: Array(next)).ended.count, 20)
    }
}

/// The marks' own waits, which end only by `go`.
private final class MarkClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _waits: [Duration] = [], _going = 0, _running = 0, _most = 0
    var waits: [Duration] { lock.withLock { _waits } }
    var running: Int { lock.withLock { _running } }
    var most: Int { lock.withLock { _most } }
    func go() { lock.withLock { _going += 1 } }

    func wait(_ time: Duration) async throws {
        lock.withLock { _waits.append(time); _running += 1; _most = max(_most, _running) }
        defer { lock.withLock { _running -= 1 } }
        while !lock.withLock({ if _going > 0 { _going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }
}

/// #3091: colours, new and ended rows in the table, in a window that is never ordered in.
@MainActor
final class ProcessRowColourTableTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed, marks = MarkClock(), model: ProcessInspectorModel, controller: ProcessTableController, window: NSWindow
        var table: ProcessNSTableView { controller.table }

        init(_ rows: [ProcessRow], columns: [ProcessColumn], width: CGFloat) async {
            feed = ProcessFeed(rows)
            model = feed.model(columns: columns, coloursOff: [], highlighting: { [marks] in try await marks.wait($0) })
            controller = ProcessTableController(model: model)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 604), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = controller.scroll
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            lay()
        }
        func lay() { window.contentView?.layoutSubtreeIfNeeded() }
        func next(_ rows: [ProcessRow]) async {
            let waits = feed.waits.count
            feed.rows = rows
            feed.go()
            await eventually("reading \(waits + 1)") { feed.waits.count == waits + 1 }
            lay()
        }
        /// The second is over.
        func pass() async {
            let round = model.marks.oldest
            marks.go()
            await eventually("the marks go") { model.marks.oldest != round }
            lay()
        }
        func pids() -> [Int32] { controller.shown.map(\.id.pid) }
        func place(_ pid: Int32) -> Int { controller.shown.firstIndex { $0.id.pid == pid } ?? -1 }
        func kinds() -> [ProcessRowKind?] { controller.shown.map { model.kind(of: $0.id) } }
        func row(_ pid: Int32) -> ProcessRowView? { table.rowView(atRow: place(pid), makeIfNecessary: false) as? ProcessRowView }
        func cell(_ pid: Int32, _ column: ProcessColumn = .name) -> ProcessCell? {
            table.view(atColumn: table.column(withIdentifier: .init(column.rawValue)), row: place(pid), makeIfNecessary: false) as? ProcessCell
        }
        func select(_ pids: Int32...) { table.selectRowIndexes(IndexSet(pids.map { place($0) }), byExtendingSelection: false) }
        func selected() -> [Int32] { table.selectedRowIndexes.compactMap { controller.shown.indices.contains($0) ? controller.shown[$0].id.pid : nil } }
        func acts() -> [Int32] { model.actions.selected.map(\.pid) }
    }

    private func stage(_ rows: [ProcessRow], columns: [ProcessColumn] = ProcessColumn.usual, width: CGFloat = 800) async -> Stage {
        let s = await Stage(rows, columns: columns, width: width)
        addTeardownBlock { @MainActor in s.model.stop(); s.window.contentView = nil }
        return s
    }
    private func flat(_ pids: ClosedRange<Int32>, start: Int = 10) -> [ProcessRow] { pids.map { program($0, start: start) } }

    // MARK: how long, and bold (#3543)

    func testEachRoundKeepsTheTimeItBeganWith() async {
        defer { ProcessMarkTime.set(1) }
        let s = await stage(flat(1...4))
        XCTAssertEqual(ProcessMarkTime.now, .seconds(1), "as it was")
        let entry = ProcessCommand.markTime(5)
        XCTAssertEqual(ProcessMenu.menu([ProcessMenu.markTimes], in: s.model).items.first?.submenu?.items.map(\.title), ["1 Second", "2 Seconds", "5 Seconds", "10 Seconds"])
        XCTAssertEqual(entry.look(in: s.model).isOn, false)
        await s.next(flat(1...3))
        await eventually("one waits") { s.marks.waits == [.seconds(1)] }
        entry.run(in: s.model)
        XCTAssertEqual(entry.look(in: s.model).isOn, true)
        XCTAssertEqual(s.model.frame.settings.markSeconds, 5)
        await s.next(flat(1...2))
        XCTAssertEqual(s.marks.waits, [.seconds(1)], "the first one is not asked to wait longer")
        await s.pass()
        XCTAssertEqual(s.pids(), [1, 2, 3])
        await eventually("the next one has the new time") { s.marks.waits == [.seconds(1), .seconds(5)] }
        for (stored, wanted) in [(2, 2), (3, 1), (-1, 1), (Int.max, 1), ("5", 1), (nil, 1)] as [(Any?, Int)] { XCTAssertEqual(ProcessMarkTime.known(stored), wanted) }
    }

    private func isBold(_ cell: ProcessCell?) -> Bool? { cell?.label.font?.fontDescriptor.symbolicTraits.contains(.bold) }

    func testAKindOfRowInBold() async throws {
        let s = await stage(everyKind), root = try XCTUnwrap(s.cell(20)), numbers = try XCTUnwrap(s.cell(20, .pid)), mine = try XCTUnwrap(s.cell(40))
        XCTAssertEqual([isBold(root), isBold(numbers), isBold(mine)], [false, false, false], "none at first")
        let widths = s.table.tableColumns.map(\.width), plain = root.label.intrinsicContentSize.width
        s.model.toggleBold(.root)
        s.lay()
        XCTAssertEqual(s.feed.said.last, "Root, bold")
        XCTAssertEqual([isBold(s.cell(20)), isBold(s.cell(20, .pid)), isBold(s.cell(40))], [true, true, false])
        XCTAssertEqual(s.table.tableColumns.map(\.width), widths, "no column jumps")
        let bold = root.label.intrinsicContentSize.width
        XCTAssertGreaterThan(bold, plain)
        root.label.setFrameSize(NSSize(width: (plain + bold) / 2, height: root.label.frame.height))
        XCTAssertTrue(root.label.isCut, "by the width it has in bold")
        s.model.setColoursOff([.root])
        XCTAssertEqual(isBold(s.cell(20)), true, "also without its colour")
        s.model.toggleBold(.root)
        XCTAssertEqual(isBold(s.cell(20)), false)
        XCTAssertFalse(root.label.isCut)
        XCTAssertEqual(ProcessRowKind.bold(stored: ["root", "unsigned", "of a newer version", 3]), [.root])
        XCTAssertEqual(ProcessRowKind.bold(stored: "root"), [])
    }

    // MARK: new and ended

    func testANewRowIsGreenAndAnEndedOneStaysRedForASecond() async {
        let s = await stage([program(1), program(2, cpu: 0.5), program(3)])
        XCTAssertEqual(s.kinds(), [.own, .own, .own], "the first list is not green")
        XCTAssertEqual(s.marks.waits, [])
        await s.next([program(1), program(3), program(4)])
        XCTAssertEqual(s.pids(), [1, 2, 3, 4], "it stays in its place")
        XCTAssertEqual(s.kinds(), [.own, .ended, .own, .new])
        XCTAssertEqual(s.row(2)?.kind, .ended)
        XCTAssertEqual(s.row(4)?.kind, .new)
        XCTAssertEqual(s.cell(2, .cpuOfMac)?.label.stringValue, ofMac(0.5), "its last values")
        XCTAssertEqual(s.row(2)?.accessibilityLabel(), "p2, PID 2, CPU \(ofMac(0.5)), ended")
        XCTAssertEqual(s.row(4)?.accessibilityLabel(), "p4, PID 4, CPU 0.00%, new")
        XCTAssertEqual(s.cell(4)?.label.toolTip?.contains("New: Has just started"), true)
        await eventually("one timer") { s.marks.waits == [.seconds(1)] }
        await s.next([program(1), program(3), program(4)])
        XCTAssertEqual(s.pids(), [1, 2, 3, 4], "a reading within the second keeps both")
        XCTAssertEqual(s.kinds(), [.own, .ended, .own, .new])
        await s.pass()
        XCTAssertEqual(s.pids(), [1, 3, 4])
        XCTAssertEqual(s.kinds(), [.own, .own, .own])
        XCTAssertEqual(s.row(4)?.kind, .own)
        XCTAssertEqual(s.row(4)?.accessibilityLabel(), "p4, PID 4, CPU 0.00%, yours")
        XCTAssertTrue(s.model.marking == nil, "no timer without such a row")
        XCTAssertEqual(s.marks.most, 1)
    }

    func testTwoRoundsShareOneTimer() async {
        let s = await stage(flat(1...4))
        await s.next(flat(1...3))
        await s.next(flat(1...2))
        XCTAssertEqual(s.kinds(), [.own, .own, .ended, .ended])
        await s.pass()
        XCTAssertEqual(s.pids(), [1, 2, 3], "the later one has its own second")
        await eventually("the next wait") { s.marks.waits.count == 2 }
        await s.pass()
        XCTAssertEqual(s.pids(), [1, 2])
        XCTAssertEqual(s.marks.most, 1)
    }

    func testASearchABranchAndAPauseMakeNothingGreen() async {
        let s = await stage([program(1), program(2, parent: 1), program(3)])
        s.model.setOpen(s.controller.shown[0].id, false)
        XCTAssertEqual(s.pids(), [1, 3])
        s.model.setOpen(s.controller.shown[0].id, true)
        XCTAssertEqual(s.kinds(), [.own, .job, .own])
        s.model.type("p3")
        await eventually("found") { s.pids() == [3] }
        s.model.type("")
        XCTAssertEqual(s.kinds(), [.own, .job, .own])
        s.model.togglePause()
        s.feed.rows = [program(3), program(4)]
        s.model.togglePause()
        await eventually("read again") { s.pids() == [3, 4] }
        XCTAssertEqual(s.kinds(), [.own, .own], "neither green nor red")
        await eventually("wait") { s.feed.waits.count == 2 }
        s.model.isCovered = true
        await s.next([program(3), program(5)])
        XCTAssertEqual(s.kinds(), [.own, .own], "nor while nobody can see it")
        XCTAssertEqual(s.marks.waits, [])
    }

    func testAParentThatDoesNotFitStaysGreyAndAnEndedHitStaysRed() async {
        let s = await stage([program(1, name: "launcher"), program(2, parent: 1, name: "worker"), program(3, name: "worker")])
        s.model.type("worker")
        await eventually("found") { s.model.status.shown == 2 }
        s.lay()
        XCTAssertTrue(s.row(1)?.kind == nil)
        XCTAssertEqual(s.cell(1)?.label.textColor, NSColor(Neon.textSecondary))
        XCTAssertEqual(s.row(2)?.kind, .job)
        await s.next([program(1, name: "launcher"), program(2, parent: 1, name: "worker")])
        XCTAssertEqual(s.pids(), [1, 2, 3])
        XCTAssertEqual(s.row(3)?.kind, .ended)
        XCTAssertEqual(s.model.status.count, "1 of 2 shown", "an ended one is not counted")
    }

    // MARK: what cannot be done with an ended row

    func testTheSelectionStaysForTheSecondAndNoActionTakesIt() async {
        let s = await stage(flat(1...5))
        s.select(2)
        XCTAssertEqual(s.acts(), [2])
        await s.next([1, 3, 4].map { program($0) })
        XCTAssertEqual(s.selected(), [2])
        XCTAssertEqual(s.acts(), [])
        XCTAssertEqual(s.model.actions.selection.canEnd, false)
        XCTAssertEqual(s.table.onEndKey?(true), false)
        XCTAssertTrue(s.controller.menu(at: s.place(2)) == nil)
        s.model.actions.ask(force: true, [s.controller.shown[s.place(2)].id])
        XCTAssertTrue(s.model.actions.question == nil)
        func proposed(_ pids: Int32...) -> [Int32] {
            s.controller.tableView(s.table, selectionIndexesForProposedSelection: IndexSet(pids.map { s.place($0) })).map { s.controller.shown[$0].id.pid }
        }
        XCTAssertEqual(proposed(5), [2], "a click on another ended row changes nothing")
        XCTAssertEqual(proposed(1, 2, 3, 4, 5), [1, 2, 3, 4], "Select All")
        XCTAssertEqual(proposed(3), [3])
        XCTAssertEqual(proposed(), [])
        XCTAssertTrue(s.controller.tableView(s.table, typeSelectStringFor: s.table.tableColumns.first, row: s.place(5)) == nil)
        await s.pass()
        XCTAssertEqual(s.selected(), [])
        XCTAssertEqual(s.pids(), [1, 3, 4])

        s.select(1, 3)
        await s.next([3, 4].map { program($0) })
        XCTAssertEqual(s.selected(), [1, 3])
        XCTAssertEqual(s.acts(), [3], "only the one that runs")
        await s.pass()
        XCTAssertEqual(s.selected(), [3])
    }

    func testTheScrollPlaceStays() async {
        let s = await stage(flat(1...300)), clip = s.controller.scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: s.table.rect(ofRow: 150).minY))
        s.controller.scroll.reflectScrolledClipView(clip)
        s.lay()
        func top() -> Int32? { let n = s.table.row(at: NSPoint(x: 1, y: clip.bounds.minY + clip.contentInsets.top + 1)); return s.controller.shown.indices.contains(n) ? s.controller.shown[n].id.pid : nil }
        let before = top()
        XCTAssertNotNil(before)
        await s.next(flat(100...300))
        XCTAssertEqual(top(), before)
        await s.pass()
        XCTAssertEqual(s.pids().count, 201)
        XCTAssertEqual(top(), before)
    }

    // MARK: lifecycle

    func testClosedOrPausedWhileARowIsRed() async {
        let closed = await stage(flat(1...2))
        await closed.next(flat(1...1))
        await eventually("waits") { closed.marks.running == 1 }
        closed.model.stop()
        await eventually("no timer") { closed.marks.running == 0 }
        XCTAssertTrue(closed.model.marks.isEmpty && closed.model.marking == nil)

        for isPause in [true, false] {
            let s = await stage(flat(1...2))
            await s.next([program(1), program(3)])
            await eventually("waits") { s.marks.running == 1 }
            if isPause { s.model.togglePause() } else { s.model.isCovered = true }
            XCTAssertEqual(s.pids(), [1, 3], "it goes at once")
            XCTAssertEqual(s.kinds(), [.own, .own])
            await eventually("no timer") { s.marks.running == 0 }
        }
    }

    func testAPauseDuringAReadingMarksNothing() async {
        let s = await stage(flat(1...2))
        s.feed.held = true
        s.feed.go()
        await eventually("reading") { s.feed.running == 1 }
        s.model.togglePause()
        s.feed.rows = [program(1), program(3)]
        s.feed.held = false
        await eventually("shown") { s.pids() == [1, 3] }
        XCTAssertEqual(s.kinds(), [.own, .own])
        XCTAssertTrue(s.model.marking == nil)
    }

    func testTheSecondEndsDuringAReading() async {
        let s = await stage(flat(1...3))
        await s.next(flat(1...2))
        await eventually("waits") { s.marks.running == 1 }
        s.feed.held = true
        s.feed.go()
        await eventually("reading") { s.feed.running == 1 }
        await s.pass()
        XCTAssertEqual(s.pids(), [1, 2])
        s.feed.held = false
        await eventually("read") { s.feed.waits.count == 3 }
        XCTAssertEqual(s.pids(), [1, 2], "the reading does not bring it back")
        XCTAssertTrue(s.model.marks.isEmpty)
    }

    func testTheSamePIDAgainIsAnotherRow() async {
        let s = await stage(flat(1...2))
        s.select(2)
        await s.next([program(1), program(2, start: 20)])
        XCTAssertEqual(s.pids(), [1, 2, 2])
        XCTAssertEqual(s.kinds(), [.own, .ended, .new])
        XCTAssertEqual(s.table.selectedRowIndexes, [1], "the old one")
        XCTAssertEqual(s.acts(), [])
        await s.pass()
        XCTAssertEqual(s.controller.shown.map(\.id.startSeconds), [10, 20])
        XCTAssertEqual(s.selected(), [])

        await s.next([program(1)])
        await s.next([program(1), program(2, start: 20)])
        XCTAssertEqual(s.kinds(), [.own, .own], "the very same one, left out of one list")
    }

    func testANewOneEndsWithinTheSecondAndThreeHundredAtOnce() async {
        let s = await stage(flat(1...1))
        await s.next(flat(1...2))
        XCTAssertEqual(s.kinds(), [.own, .new])
        await s.next(flat(1...1))
        XCTAssertEqual(s.kinds(), [.own, .ended])
        s.marks.go()                                    // the second it had as a new one
        await s.pass()
        XCTAssertEqual(s.pids(), [1])

        await s.next(flat(1...301))
        await s.pass()
        await s.next(flat(1...1))
        XCTAssertEqual(s.kinds().filter { $0 == .ended }.count, 300)
        await eventually("waits") { s.marks.running == 1 }
        let waits = s.marks.waits.count
        await s.pass()
        XCTAssertEqual(s.pids(), [1])
        XCTAssertEqual(s.marks.waits.count, waits, "one timer for all")
    }

    func testSwitchedOffAnEndedRowGoesAtOnce() async {
        let s = await stage(flat(1...2))
        await s.next([program(1), program(3)])
        s.model.toggleColour(.new)
        s.lay()
        XCTAssertEqual(s.kinds(), [.own, .ended, .own])
        XCTAssertEqual(s.row(3)?.kind, .own, "the next rule")
        s.model.toggleColour(.ended)
        XCTAssertEqual(s.pids(), [1, 3])
        XCTAssertTrue(s.model.marking == nil)
        await s.next([program(1), program(4)])
        XCTAssertEqual(s.kinds(), [.own, .own])
        s.model.toggleColour(.own)
        s.lay()
        XCTAssertTrue(s.row(1)?.kind == nil)
        XCTAssertEqual(s.cell(1)?.label.textColor, NSColor(Neon.textPrimary))
    }

    // MARK: drawing

    func testOnlyRowsThatChangedAreDrawn() async {
        let s = await stage(everyKind)
        let rows = everyKind.map { s.row($0.id.pid) }, before = rows.map { $0?.changes ?? -1 }, cells = s.controller.changedCells
        XCTAssertEqual(rows.map { $0?.kind }, [.system, .root, .job, .own, .own, .suspended, .debugged, .background, .system, nil])
        await s.next(everyKind)
        XCTAssertEqual(rows.map { $0?.changes ?? -1 }, before)
        XCTAssertEqual(s.controller.changedCells, cells)
        await s.next(everyKind.map { $0.id.pid == 42 ? program(42, parent: 40, name: "build") : $0 })
        XCTAssertEqual(zip(rows, before).filter { $0.0?.changes != $0.1 }.map { $0.0 === s.row(42) }, [true], "one row")
        XCTAssertEqual(s.row(42)?.kind, .own)
        XCTAssertEqual(s.controller.changedCells - cells, ProcessColumn.usual.count, "and its cells")
    }

    func testTheHeldNameHasTheColourOfItsRow() async throws {
        let s = await stage(everyKind, columns: ProcessColumn.usual + [.threads, .path, .started], width: 420)
        s.select(20)
        let clip = s.controller.scroll.contentView, look = ProcessTableLook(generation: 0)
        func pixels(_ pid: Int32, x: CGFloat) throws -> [NSColor?] {
            let row = try XCTUnwrap(s.row(pid)), part = NSRect(x: x, y: 0, width: s.table.rect(ofColumn: 0).width - 2, height: row.bounds.height)
            let picture = try XCTUnwrap(row.bitmapImageRepForCachingDisplay(in: part))
            row.cacheDisplay(in: part, to: picture)
            return stride(from: 0, to: picture.pixelsWide, by: 3).flatMap { x in stride(from: 0, to: picture.pixelsHigh, by: 2).map { picture.colorAt(x: x, y: $0) } }
        }
        let before = try everyKind.map { try pixels($0.id.pid, x: 0) }
        clip.scroll(to: NSPoint(x: 150, y: clip.bounds.minY))
        s.controller.scroll.reflectScrolledClipView(clip)
        s.lay()
        for (n, row) in everyKind.enumerated() {
            XCTAssertEqual(s.cell(row.id.pid)?.ground?.isHidden, false)
            XCTAssertEqual(try pixels(row.id.pid, x: 150), before[n], "\(row.name)")
        }
        // colorAt gives the numbers of the picture, which are in the colour space of the display.
        let row = try XCTUnwrap(s.row(30)), space = try XCTUnwrap(row.bitmapImageRepForCachingDisplay(in: row.bounds)?.colorSpace)
        let job = try XCTUnwrap(look.paint(.job)?.fill.usingColorSpace(space)), seen = try XCTUnwrap(pixels(30, x: 150).dropFirst(5).first ?? nil)
        for (a, b) in [(job.redComponent, seen.redComponent), (job.greenComponent, seen.greenComponent), (job.blueComponent, seen.blueComponent)] {
            XCTAssertEqual(a, b, accuracy: 0.03)
        }
        XCTAssertNotEqual(before[1], before[2], "selected or not, and another colour")
    }

    // MARK: the legend and the panels

    private func host(_ s: Stage, _ size: NSSize = NSSize(width: 560, height: 360)) async -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProcessInspectorView(model: s.model).environment(\._accessibilityReduceMotion, true))
        addTeardownBlock { @MainActor in window.contentView = nil }
        await settle(window)
        return window
    }
    private func settle(_ window: NSWindow) async {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func key(_ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                       characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
    }

    func testTheLegendSwitchesTheColours() async throws {
        let s = await stage(everyKind), window = await host(s)
        s.controller.columnMenu(at: 0)?.items.first { $0.title == "Row Colours\u{2026}" }.map { ($0 as? ProcessMenuItem)?.press() }
        XCTAssertTrue(s.model.choice.panel == .colours && s.model.isAsking)
        await settle(window)
        let list = try XCTUnwrap(views(ProcessColourListView.self, in: window.contentView).first)
        await eventually("it has the keys") { window.firstResponder === list }
        XCTAssertEqual(list.rows.map(\.kind), ProcessRowKind.allCases.filter { $0 != .notResponding }, "#3369: this one has nobody who tells it")
        XCTAssertEqual(list.rows.map(\.tick.state), Array(repeating: .on, count: 9))
        XCTAssertEqual(list.bounds.height, list.wantedHeight, accuracy: 1)
        XCTAssertEqual(window.contentView?.bounds.contains(list.convert(list.bounds, to: nil)), true, "in the smallest window")
        for row in list.rows {
            XCTAssertLessThanOrEqual(row.meaning.intrinsicContentSize.width, row.meaning.frame.width + 0.5, "\(row.kind) is not cut")
            XCTAssertEqual(row.tick.accessibilityLabel(), "\(row.kind.name): \(row.kind.meaning)")
        }
        for _ in 0..<5 { list.keyDown(with: try key(125)) }
        XCTAssertEqual(s.feed.said.last, "Root, on")
        list.keyDown(with: try key(49))
        XCTAssertEqual(s.model.coloursOff, [.root])
        XCTAssertEqual(s.feed.said.last, "Root, off")
        await settle(window)
        XCTAssertEqual(list.rows.filter { $0.tick.state == .off }.map(\.kind), [.root])
        XCTAssertEqual(s.model.kind(of: everyKind[1].id), .job, "the next one that is true")
        list.rows.last?.tick.performClick(nil)
        XCTAssertEqual(s.model.coloursOff, [.root, .own])
        // #3543
        let b = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "b",
                                               charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11))
        list.keyDown(with: b)
        list.rows.last?.bold.performClick(nil)
        XCTAssertEqual(s.model.frame.settings.boldKinds, [.root, .own])
        await settle(window)
        XCTAssertEqual(list.rows.filter { $0.bold.state == .on }.map(\.kind), [.root, .own])
        XCTAssertEqual(list.rows.last?.bold.accessibilityLabel(), "Mine in bold")
        s.model.setBold([])
        s.model.setColoursOff([])
        await settle(window)
        XCTAssertEqual(list.rows.map(\.tick.state), Array(repeating: .on, count: 9))
        list.keyDown(with: try key(53))
        XCTAssertTrue(s.model.choice.panel == nil)
    }

    /// A click beside the card gives the keys to the shade; Tab brings them back to the first field.
    func testTabGoesFromTheShadeToTheFirstField() async throws {
        let s = await stage(everyKind), window = await host(s, NSSize(width: 980, height: 640))
        for (open, label) in [({ s.model.choice.openChooser() }, "Find a column"), ({ s.model.choice.askName() }, "Name of the set"),
                              ({ s.model.choice.openColours() }, nil)] as [(() -> Void, String?)] {
            open()
            await settle(window)
            let shade = try XCTUnwrap(views(QuestionKeysView.self, in: window.contentView).first)
            func hasKeys() -> Bool {
                guard let label else { return window.firstResponder is ProcessColourListView }
                return ((window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.accessibilityLabel() == label
            }
            await eventually("it opens with the keys") { hasKeys() }
            XCTAssertTrue(window.makeFirstResponder(shade))
            XCTAssertFalse(hasKeys())
            shade.keyDown(with: try key(48))
            XCTAssertTrue(hasKeys(), label ?? "the legend")
            s.model.choice.close()
            await settle(window)
        }
    }
}
