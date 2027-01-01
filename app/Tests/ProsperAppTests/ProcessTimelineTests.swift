import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// A program of made-up times: `start` in seconds since 1970, 0: not known.
private func program(_ pid: Int32, start: Int, age: Double?, user: uid_t = geteuid()) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: 500, userID: user, user: user == 0 ? "root" : "example", state: .running,
               nice: 0, name: "p\(pid)", path: "/opt/tools/x", numbers: ProcessNumbers(cpuSeconds: 1, memory: 1 << 20, diskRead: 0, diskWritten: 0),
               rates: ProcessRates(cpu: 0, diskRead: 0, diskWritten: 0), age: age)
}

/// #3578: the column Timeline. Every time is made up, no window is ordered in.
@MainActor
final class ProcessTimelineTests: XCTestCase {
    private func time(_ row: ProcessRow, boot: Double? = 1_000, ended now: Double? = nil) -> ProcessTimeline? {
        ProcessTimeline(row, boot: boot, isEnded: now != nil) { now ?? { XCTFail("one that runs asks no clock"); return 0 }() }
    }

    func testTheBarStandsInTheTimeOfTheMac() {
        func bar(_ time: ProcessTimeline?, _ width: CGFloat = 400, scale: CGFloat = 1) -> [CGFloat] { time?.bar(width, scale: scale).map { [$0.lowerBound, $0.upperBound] } ?? [] }
        XCTAssertEqual(bar(time(program(1, start: 2_000, age: 3_000))), [100, 400], "from its start to now")
        XCTAssertEqual(bar(time(program(1, start: 2_000, age: 3_000), ended: 9_000)), [50, 200], "one that has ended stops where it ended")
        XCTAssertEqual(bar(time(program(1, start: 5_000, age: 0))), [398, 400], "of this second: still two points")
        XCTAssertEqual(bar(time(program(1, start: 1_000, age: 0), ended: 9_000)), [0, 2], "at the other edge too")
        XCTAssertEqual(bar(time(program(1, start: 900, age: 4_100))), [0, 400], "before the Mac: from the edge")
        XCTAssertEqual(bar(time(program(1, start: 2_003, age: 2_997))), [100, 400], "whole points")
        XCTAssertEqual(bar(time(program(1, start: 2_005, age: 2_995)), scale: 2), [100.5, 400], "whole pixels")
        XCTAssertEqual(bar(time(program(1, start: 2_000, age: 3_000)), 1), [], "no room")
    }

    func testWithoutATimeThereIsNoBar() {
        XCTAssertTrue(time(program(1, start: 2_000, age: 10)) != nil)
        XCTAssertTrue(time(program(1, start: 0, age: 10)) == nil, "no start")
        XCTAssertTrue(time(program(1, start: 2_000, age: nil)) == nil, "the clock stands before it")
        XCTAssertTrue(time(program(1, start: 2_000, age: .nan)) == nil)
        XCTAssertTrue(time(program(1, start: 2_000, age: 10), boot: nil) == nil)
        XCTAssertTrue(time(program(1, start: 500, age: 10)) == nil, "over before the Mac began: the clock was set")
    }

    func testTheWords() {
        XCTAssertEqual(time(program(1, start: 43_000, age: 7_200))?.words, "Started 2 h 0 min ago, 15% of the time this Mac runs")
        XCTAssertEqual(time(program(1, start: 99_999, age: 3))?.words, "Started 3 s ago, less than 1% of the time this Mac runs")
        XCTAssertEqual(time(program(1, start: 900, age: 4_100))?.words, "Started 1 h 8 min ago, 100% of the time this Mac runs")
        XCTAssertEqual(time(program(1, start: 2_000, age: 2_000), ended: 9_000)?.words, "Ran for 33 min 20 s, 25% of the time this Mac runs. It has ended.")
    }

    func testItIsTheStartInAnotherPicture() {
        let rows = [program(1, start: 30, age: 5), program(2, start: 0, age: nil), program(3, start: 10, age: 25), program(4, start: 20, age: 15)]
        let spec = ProcessColumn.timeline.spec, started = ProcessColumn.started.spec
        for ascending in [true, false] { XCTAssertEqual(spec.sorted(rows, ascending).map(\.id.pid), started.sorted(rows, ascending).map(\.id.pid)) }
        XCTAssertEqual(spec.sorted(rows, false).map(\.id.pid), [1, 4, 3, 2])
        XCTAssertTrue(spec.text(rows[0]) != nil && spec.text(rows[0]) == started.text(rows[0]), "Copy has the start time")
        XCTAssertEqual(spec.missing(rows[1], isOwn: true), ProcessColumnSpec.noStart)
        XCTAssertTrue(spec.isCode && !ProcessColumn.timeline.addsUp)
        XCTAssertEqual(spec.reads, [], "nothing more is read for it")
        XCTAssertFalse(ProcessColumn.usual.contains(.timeline), "off at first")
        let group = ProcessColumnGroup.process.columns
        XCTAssertEqual(group.firstIndex(of: .timeline), group.firstIndex(of: .age).map { $0 + 1 })
        let title = ProcessHeaderCell.text(spec.title + " \u{2193}", isOn: true).size().width
        XCTAssertLessThanOrEqual(title, sz(spec.width) - sz(12), "the title with its arrow")
    }

    // MARK: in the table

    @MainActor private final class Stage {
        let feed: ProcessFeed, w = ProcessInspectorWindow(), window: NSWindow, model: ProcessInspectorModel, controller: ProcessTableController
        var boots = 0, now = 0.0

        init(_ rows: [ProcessRow], boot: Double?, columns: [ProcessColumn], off: Set<ProcessRowKind>) throws {
            let feed = ProcessFeed(rows)
            self.feed = feed
            w.present = { _ in }
            w.rememberFrame = { _ in }
            w.isCovered = { _ in false }
            w.makeModel = { feed.model(columns: columns, coloursOff: off) }
            w.extLive = true
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            window.contentView?.layoutSubtreeIfNeeded()
            func find(_ view: NSView?) -> ProcessNSTableView? { (view as? ProcessNSTableView) ?? view?.subviews.lazy.compactMap { find($0) }.first }
            controller = try XCTUnwrap(find(window.contentView)?.delegate as? ProcessTableController)
            controller.bootTime = { [weak self] in
                self?.boots += 1
                return boot
            }
            controller.clock = { [weak self] in self?.now ?? 0 }
        }
        func lay() { window.contentView?.layoutSubtreeIfNeeded() }
        func next(_ rows: [ProcessRow]) async {
            let waits = feed.waits.count
            feed.rows = rows
            feed.go()
            await eventually("next") { feed.waits.count == waits + 1 }
            lay()
        }
        func cell(_ pid: Int32) -> ProcessTimelineCell? {
            let n = controller.table.column(withIdentifier: .init(ProcessColumn.timeline.rawValue))
            guard n >= 0, let row = controller.shown.firstIndex(where: { $0.id.pid == pid }) else { return nil }
            return controller.table.view(atColumn: n, row: row, makeIfNecessary: false) as? ProcessTimelineCell
        }
        func drawings(_ pid: Int32) -> Int { cell(pid)?.drawings ?? -1 }
        func picture() throws -> NSBitmapImageRep {
            let view = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: picture)
            return picture
        }
    }
    private func stage(_ rows: [ProcessRow], boot: Double?, columns: [ProcessColumn] = [.name, .started, .timeline], off: Set<ProcessRowKind> = Set(ProcessRowKind.allCases)) async throws -> Stage {
        let s = try Stage(rows, boot: boot, columns: columns, off: off)
        addTeardownBlock { @MainActor in s.window.close() }
        await eventually("first") { s.feed.waits.count == 1 }
        s.lay()
        return s
    }

    /// In a Mac of a week a reading moves no bar; in one of an hour it does.
    func testItIsDrawnAgainOnlyWhenItMoves() async throws {
        func rows(_ now: Int) -> [ProcessRow] { [program(1, start: 1_500_000, age: Double(now - 1_500_000))] }
        for (boot, isMoving) in [(900_000.0, false), (1_499_000, true)] {
            let s = try await stage(rows(1_501_000), boot: boot)
            await eventually("drawn") { s.drawings(1) > 0 }
            try? await Task.sleep(for: .milliseconds(100))
            let before = s.drawings(1), bar = try XCTUnwrap(s.cell(1)?.bar), changed = s.controller.changedCells
            await s.next(rows(isMoving ? 1_501_500 : 1_501_002))
            if isMoving {
                await eventually("drawn again") { s.drawings(1) > before }
                XCTAssertNotEqual(s.cell(1)?.bar, bar)
            } else {
                try? await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(s.drawings(1), before, "the same pixels")
                XCTAssertEqual(s.controller.changedCells, changed)
                XCTAssertEqual(s.cell(1)?.bar, bar)
            }
        }
    }

    func testHiddenItAsksNothing() async throws {
        let rows = [program(1, start: 2_000, age: 3_000)], s = try await stage(rows, boot: 1_000, columns: [.name, .started])
        await s.next(rows)
        XCTAssertEqual(s.boots, 0)
        XCTAssertTrue(s.cell(1) == nil)
        s.model.setShown(.timeline, true)
        s.lay()
        XCTAssertGreaterThan(s.boots, 0)
        XCTAssertTrue(s.cell(1)?.bar != nil)
    }

    func testTooltipAndVoiceOver() async throws {
        let s = try await stage([program(1, start: 2_000, age: 3_000), program(2, start: 0, age: nil)], boot: 1_000)
        let cell = try XCTUnwrap(s.cell(1)), said = "Started 50 min 0 s ago, 75% of the time this Mac runs"
        XCTAssertEqual(cell.view(cell, stringForToolTip: 0, point: .zero, userData: nil), said)
        XCTAssertEqual(cell.accessibilityValue() as? String, said)
        XCTAssertEqual(cell.accessibilityRole(), .staticText)
        XCTAssertTrue(cell.isAccessibilityElement())
        XCTAssertTrue(s.cell(2) != nil && s.cell(2)?.bar == nil, "nothing is drawn")
        XCTAssertEqual(s.cell(2)?.accessibilityValue() as? String, ProcessColumnSpec.noStart)
        let other = try await stage([program(1, start: 2_000, age: 3_000)], boot: nil)
        XCTAssertEqual(other.cell(1)?.accessibilityValue() as? String, "macOS does not tell when this Mac started.")
    }

    func testAnEndedProgramStopsWhereItEnded() async throws {
        let one = program(1, start: 1_000, age: 4_000), two = program(2, start: 2_000, age: 3_000), s = try await stage([one, two], boot: 1_000, off: [])
        s.now = 9_000
        await s.next([program(1, start: 1_000, age: 8_000)])
        XCTAssertTrue(s.model.isEnded(two.id))
        let cell = try XCTUnwrap(s.cell(2)), width = cell.bounds.width - 8, bar = try XCTUnwrap(cell.bar)
        XCTAssertEqual(bar.lowerBound, width / 8, accuracy: 1)
        XCTAssertEqual(bar.upperBound, width / 2, accuracy: 1)
        XCTAssertEqual(s.cell(1)?.bar?.upperBound ?? 0, width, accuracy: 0.01, "the other goes on to now")
        XCTAssertEqual((cell.accessibilityValue() as? String)?.hasSuffix("It has ended."), true)
    }

    private func themes(_ name: String) throws -> ThemeStore {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults(name), cacheDir: tempDir("\(name)-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: folder.appendingPathComponent("\($0.1)/theme.json"))
        })
        return store
    }

    /// New, old, a system program and a chosen row, in both themes: the filled part is seen on its ground and beside the rest of the line.
    func testItIsSeenOnEveryRow() async throws {
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let store = try themes("3578")
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let rows = [program(1, start: 1_000, age: 99_000, user: 0), program(2, start: 50_000, age: 50_000), program(3, start: 70_000, age: 30_000), program(4, start: 99_999, age: 1)]
            let s = try await stage(rows, boot: 1_000, off: [])
            s.window.appearance = NSApp?.appearance
            s.controller.table.selectRowIndexes([2], byExtendingSelection: false)
            s.lay()
            for pid in [1, 2, 3, 4] as [Int32] {
                let cell = try XCTUnwrap(s.cell(pid)), row = try XCTUnwrap(cell.superview), bar = try XCTUnwrap(cell.bar)
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(cell.frame.width), pixelsHigh: Int(cell.frame.height), bitsPerSample: 8,
                                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                row.cacheDisplay(in: cell.frame, to: picture)
                let middle = picture.pixelsHigh / 2, x = 4 + Int(bar.upperBound) - 1
                let ink = try XCTUnwrap(picture.colorAt(x: x, y: middle)), ground = try XCTUnwrap(picture.colorAt(x: x, y: 3))
                XCTAssertGreaterThan(ProcessRowPaint.contrast(ink, ground), 2, "\(theme) \(pid)")
                if bar.lowerBound > 3 {
                    XCTAssertGreaterThan(ProcessRowPaint.contrast(ink, try XCTUnwrap(picture.colorAt(x: 5, y: middle))), 1.5, "\(theme) \(pid): the rest of the line")
                }
            }
            let whole = try s.picture()
            try keepPicture(whole, "timeline-\(theme)")
        }
    }
}

/// Pictures for a person, only with PROSPER_RENDER_DIR.
func keepPicture(_ picture: NSBitmapImageRep, _ name: String) throws {
    guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { return }
    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
}
