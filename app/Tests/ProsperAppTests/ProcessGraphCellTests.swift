import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// Near now: a history keeps its times as short numbers from its own start.
private let start = Date()
private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
private func program(_ pid: Int32, cpu: Double? = 0.5, system: Double? = 0.1, memory: UInt64 = 40 << 20, read: Double = 0, write: Double = 0,
                     state: ProcessState = .running) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 500, userID: geteuid(), user: "example", state: state,
               nice: 0, name: "p\(pid)", path: "/opt/tools/x", numbers: ProcessNumbers(cpuSeconds: 1, memory: memory, diskRead: 0, diskWritten: 0),
               rates: cpu.map { ProcessRates(cpu: $0, diskRead: read, diskWritten: write, cpuSystem: system) })
}
/// macOS tells nothing of it, but of its group, in which it is alone or not.
private func refused(_ pid: Int32, members: Int = 1, cpu: Double = 2) -> ProcessRow {
    var row = ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 0, user: "root", state: .running,
                         nice: 0, name: "p\(pid)", path: "/opt/tools/x", numbers: nil, rates: nil)
    row.group = ProcessGroup(members: members, usage: .given(CoalitionUsage()), rates: .init(cpu: cpu, diskRead: 5, diskWritten: 6), hasOwnRates: true)
    return row
}

private extension ProcessGraphBar {
    /// Of one reading.
    init(x: CGFloat, lower: CGFloat, height: CGFloat) { self.init(x: x, end: x + 2, lower: lower, height: height) }
}

/// The same graph drawn the plain way: a bar, a piece of line and a colour for each reading. The product's has to look like it.
@MainActor
enum PlainGraph {
    struct Bar { let x: CGFloat, lower: CGFloat, height: CGFloat }
    typealias Parts = (lower: [CGRect], upper: [CGRect], lowerLine: [CGRect], upperLine: [CGRect])

    static func bars(_ samples: [ProcessSample], _ kind: ProcessGraphKind, _ mac: ProcessTotals, size: CGSize, scale: CGFloat) -> [Bar] {
        guard size.height > 0 else { return [] }
        let cores = ProcessFormat.cores
        let values = samples.suffix(ProcessGraphBar.most(size.width)).map { sample -> (lower: Double, all: Double)? in
            let (part, all): (Double?, Double?) = switch kind {
            case .cpu: (sample.cpuSystem.map { $0 / cores }, sample.cpu.map { $0 / cores })
            case .memory: (nil, sample.memory)
            case .disk: (sample.diskRead, sample.disk)
            case .gpu: (nil, sample.gpu)
            }
            return all.map { all in (part.map { min($0, all) } ?? 0, all) }
        }
        let full = kind.full(highest: values.reduce(0) { max($0, $1?.all ?? 0) }, mac)
        func pixels(_ height: CGFloat) -> CGFloat { (height * scale).rounded() / scale }
        return values.enumerated().compactMap { place, value in
            guard let value else { return nil }
            let share = full > 0 ? min(value.all / full, 1) : 0
            let height = share > 0.0005 ? min(max(pixels(size.height * share), 1), size.height) : 0
            return Bar(x: size.width - 2 * CGFloat(values.count - place), lower: value.all > 0 ? pixels(height * (value.lower / value.all)) : 0, height: height)
        }
    }

    static func parts(_ bars: [Bar]) -> Parts {
        var parts: Parts = ([], [], [], [])
        for (place, bar) in bars.enumerated() where bar.height > 0 {
            if bar.lower > 0 { parts.lower.append(CGRect(x: bar.x, y: 0, width: 2, height: bar.lower)) }
            if bar.height > bar.lower { parts.upper.append(CGRect(x: bar.x, y: bar.lower, width: 2, height: bar.height - bar.lower)) }
            var line = [CGRect(x: bar.x, y: bar.height - 1, width: 2, height: 1)]
            for (beside, x) in [(place - 1, bar.x), (place + 1, bar.x + 1)] where bars.indices.contains(beside) {
                let other = bars[beside]
                guard abs(other.x - bar.x) == 2, other.height < bar.height - 1 else { continue }
                line.append(CGRect(x: x, y: other.height, width: 1, height: bar.height - 1 - other.height))
            }
            if bar.height > bar.lower { parts.upperLine += line } else { parts.lowerLine += line }
        }
        return parts
    }

    static func fill(_ parts: Parts, _ inks: ProcessGraphInks, _ kind: ProcessGraphKind, _ paint: ProcessRowKind?, in place: CGRect, isDim: Bool, _ context: CGContext) {
        let upper = inks.color(kind.upper, on: paint), lower = inks.color(kind.lower ?? kind.upper, on: paint)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: place)
        context.translateBy(x: place.minX, y: place.minY)
        if isDim { context.setAlpha(0.5) }
        for (rects, color, alpha) in [(parts.lower, lower, 0.75), (parts.upper, upper, 0.45), (parts.lowerLine, lower, 1), (parts.upperLine, upper, 1)] {
            guard !rects.isEmpty else { continue }
            context.setFillColor(color.withAlphaComponent(alpha).cgColor)
            context.fill(rects)
        }
    }
}

/// #3092: which samples a graph in a cell shows, and how high.
final class ProcessGraphBarTests: XCTestCase {
    private func cpu(_ all: Double?, _ system: Double? = 0) -> ProcessSample { ProcessSample(time: at(0), cpu: all, cpuSystem: all == nil ? nil : system) }
    /// 16 points high, a Mac of 10 cores; the samples as the history keeps them.
    private func runs(_ samples: [ProcessSample], _ kind: ProcessGraphKind = .cpu, _ mac: ProcessTotals = ProcessTotals(), width: CGFloat = 20,
                      height: CGFloat = 16, scale: CGFloat = 1) -> [ProcessGraphBar] {
        ProcessGraphBar.bars(samples.map { PackedProcessSample($0, since: at(0)).point(kind) }, kind, mac, size: CGSize(width: width, height: height), scale: scale, cores: 10)
    }
    /// One for each reading again.
    private func bars(_ samples: [ProcessSample], _ kind: ProcessGraphKind = .cpu, _ mac: ProcessTotals = ProcessTotals(), width: CGFloat = 20,
                      height: CGFloat = 16, scale: CGFloat = 1) -> [ProcessGraphBar] {
        runs(samples, kind, mac, width: width, height: height, scale: scale)
            .flatMap { run in stride(from: run.x, to: run.end, by: 2).map { ProcessGraphBar(x: $0, lower: run.lower, height: run.height) } }
    }

    func testTheNewestStandsAtTheRightAndOnlyWhatFitsIsThere() {
        XCTAssertEqual(bars([]), [])
        XCTAssertEqual(bars([cpu(5)]), [ProcessGraphBar(x: 18, lower: 0, height: 8)])
        let many = bars((1...30).map { cpu(Double($0) / 3) })
        XCTAssertEqual(many.map(\.x), stride(from: 0, to: 20, by: 2).map { CGFloat($0) })
        XCTAssertEqual(many.last?.height, 16)
        XCTAssertEqual(many.first?.height, 11, "21 thirds of 10 cores")
        XCTAssertEqual([0, -1, .nan, 1, 2, 3, 96, 1e9].map { ProcessGraphBar.most($0) }, [0, 0, 0, 1, 1, 2, 48, 512])
        XCTAssertEqual(bars([cpu(5), cpu(5)], width: 0), [])
        XCTAssertEqual(bars([cpu(5), cpu(5)], width: 1).map(\.x), [-1], "half of the newest")
        XCTAssertEqual(bars([cpu(5)], height: 0), [])
    }

    func testHeightsOfAShareOfTheWholeMac() {
        func height(_ all: Double?, scale: CGFloat = 1) -> CGFloat? { bars([cpu(all)], scale: scale).first?.height }
        XCTAssertEqual(height(0), 0)
        XCTAssertEqual(height(0.005), 0, "0.05% of the Mac is nothing yet")
        XCTAssertEqual(height(0.0051), 1, "a little more is seen")
        XCTAssertEqual(height(0.0051, scale: 2), 1)
        XCTAssertEqual(height(1), 2)
        XCTAssertEqual(height(1, scale: 2), 1.5, "in halves of a point where the screen has them")
        XCTAssertEqual(height(10), 16)
        XCTAssertEqual(height(25), 16, "more than the whole Mac")
        XCTAssertTrue(height(nil) == nil && height(.nan) == nil && height(-1) == nil, "not known is no 0")
        XCTAssertEqual(bars([cpu(5)], height: 0.5).first?.height, 0.5, "never over the edge")
    }

    func testTheSystemPartStandsBelow() {
        XCTAssertEqual(bars([cpu(5, 2.5)]), [ProcessGraphBar(x: 18, lower: 4, height: 8)])
        XCTAssertEqual(bars([cpu(5, nil)]), [ProcessGraphBar(x: 18, lower: 0, height: 8)], "missing: all of it is known")
        XCTAssertEqual(bars([cpu(5, 9)]).first?.lower, 8)
        XCTAssertEqual([bars([cpu(0.02, 0.018)]).first?.lower, bars([cpu(0.02, 0.002)]).first?.lower], [1, 0], "one point has the colour of the larger part")
        let parts = ProcessGraphBar.Parts(runs([cpu(5, 2.5)]))
        XCTAssertEqual(parts.lower, [CGRect(x: 18, y: 0, width: 2, height: 4)])
        XCTAssertEqual(parts.upper, [CGRect(x: 18, y: 4, width: 2, height: 4)])
        XCTAssertEqual(parts.upperLine, [CGRect(x: 18, y: 7, width: 2, height: 1)])
        XCTAssertTrue(parts.lowerLine.isEmpty)
        XCTAssertEqual(ProcessGraphBar.Parts(runs([cpu(5, 5)])).lowerLine.count, 1, "system alone")
    }

    func testAGapIsNoLineAndZeroHasNoInk() {
        let gap = bars([cpu(5), cpu(nil), cpu(5)])
        XCTAssertEqual(gap.map(\.x), [14, 18])
        XCTAssertEqual(ProcessGraphBar.Parts(runs([cpu(5), cpu(nil), cpu(5)])).upperLine.count, 2, "nothing goes down at a gap")
        let zero = bars([cpu(5), cpu(0), cpu(5)])
        XCTAssertEqual(zero.map(\.height), [8, 0, 8])
        let line = ProcessGraphBar.Parts(runs([cpu(5), cpu(0), cpu(5)])).upperLine
        XCTAssertEqual(line.count, 4, "but the line does at a 0")
        XCTAssertTrue(line.contains(CGRect(x: 15, y: 0, width: 1, height: 7)) && line.contains(CGRect(x: 18, y: 0, width: 1, height: 7)))
        XCTAssertTrue(line.allSatisfy { !$0.intersects(CGRect(x: 16, y: 0, width: 2, height: 16)) })
        let none = ProcessGraphBar.Parts(runs([cpu(0), cpu(0)]))
        XCTAssertTrue(none.lower.isEmpty && none.upper.isEmpty && none.lowerLine.isEmpty && none.upperLine.isEmpty)
    }

    func testReadingsThatLookTheSameAreOneBar() {
        XCTAssertEqual(runs([cpu(5), cpu(5.01), cpu(5)]), [ProcessGraphBar(x: 14, end: 20, lower: 0, height: 8)])
        XCTAssertEqual(runs([cpu(5), cpu(5, 5), cpu(5)]).map(\.lower), [0, 8, 0], "another part is another bar")
        XCTAssertEqual(runs([cpu(5), cpu(nil), cpu(5)]).count, 2)
        let parts = ProcessGraphBar.Parts(runs([cpu(5, 2.5), cpu(5, 2.5)]))
        XCTAssertEqual([parts.lower.count, parts.upper.count, parts.lowerLine.count, parts.upperLine.count], [1, 1, 0, 1])
        for (isCovering, filled) in [(false, 1), (true, 0)] {
            let low = ProcessGraphBar.Parts(runs([cpu(0.02), cpu(0.02)]), isCovering: isCovering)
            XCTAssertEqual([low.upper.count, low.upperLine.count], [filled, 1], "only line")
        }
        XCTAssertEqual(ProcessGraphBar.Parts(runs([cpu(5, 2.5)]), isCovering: true).upper.count, 1)
    }

    /// nil: the next reading moves the picture.
    func testWhichPicturesStandStill() {
        func still(_ samples: [ProcessSample], width: CGFloat = 20) -> ProcessGraphBar.Still? { ProcessGraphBar.Still(runs(samples, width: width), width: width) }
        func many(_ sample: ProcessSample) -> [ProcessSample] { Array(repeating: sample, count: 10) }
        let none = still([])
        XCTAssertTrue(none != nil)
        for blank in [[cpu(0)], many(cpu(0)), many(cpu(nil)), [cpu(0), cpu(nil), cpu(0.001)]] { XCTAssertEqual(still(blank), none, "no ink") }
        let full = still(many(cpu(5, 2.5)))
        XCTAssertTrue(full != nil && full != none)
        XCTAssertNotEqual(full, still(many(cpu(5, 5))), "another part")
        XCTAssertNotEqual(full, still(many(cpu(6, 2.5))), "another height")
        XCTAssertTrue(still(many(cpu(5)), width: 19) != nil, "the oldest is half over the edge")
        XCTAssertTrue(still(Array(many(cpu(5)).dropFirst())) == nil, "it grows to the left")
        for one in [cpu(0), cpu(nil), cpu(9)] { XCTAssertTrue(still(Array(many(cpu(5)).dropFirst()) + [one]) == nil && still([one] + many(cpu(5)).dropFirst()) == nil) }
    }

    func testTheScalesOfMemoryAndDisk() {
        func memory(_ values: [Double], mac: Double?) -> [CGFloat] {
            bars(values.map { ProcessSample(time: at(0), memory: $0) }, .memory, ProcessTotals(memory: mac)).map(\.height)
        }
        XCTAssertEqual(memory([100, 200], mac: 1_600), [4, 8], "a quarter of the memory in use")
        XCTAssertEqual(memory([400, 800], mac: 1_600), [8, 16], "or its own highest")
        XCTAssertEqual(memory([400, 800], mac: nil), [8, 16])
        XCTAssertEqual(memory([0, 0], mac: nil), [0, 0])
        func disk(_ values: [(Double, Double)], _ mac: ProcessTotals) -> [ProcessGraphBar] {
            bars(values.map { ProcessSample(time: at(0), diskRead: $0.0, diskWrite: $0.1) }, .disk, mac)
        }
        XCTAssertEqual(disk([(50, 50)], ProcessTotals(diskRead: 150, diskWritten: 50)), [ProcessGraphBar(x: 18, lower: 4, height: 8)], "the traffic of the Mac")
        XCTAssertEqual(disk([(300, 100)], ProcessTotals(diskRead: 150, diskWritten: 50)), [ProcessGraphBar(x: 18, lower: 12, height: 16)])
        XCTAssertEqual(disk([(0, 0)], ProcessTotals()).map(\.height), [0])
    }

    func testTheWords() {
        let samples = [(0.0, 3.1), (20, 0.2), (40, 0.42)].map { ProcessSample(time: at($0.0), cpu: $0.1 * ProcessFormat.cores / 10, cpuSystem: 0) }
        XCTAssertEqual(ProcessGraphKind.cpu.words(now: "4.2%", samples), "CPU now 4.2% of this Mac, highest 31.00% in the last 40 s")
        XCTAssertEqual(ProcessGraphKind.cpu.words(now: "4.2%", Array(samples.suffix(1))), "CPU now 4.2% of this Mac", "one reading has no highest")
        XCTAssertEqual(ProcessGraphKind.memory.words(now: nil, []), "Memory now not known")
        let disk = [ProcessSample(time: at(9), diskRead: 1_000_000, diskWrite: 1_000_000), ProcessSample(time: at(3), diskRead: 0, diskWrite: 0)]
        XCTAssertEqual(ProcessGraphKind.disk.words(now: "0 B/s", disk), "Disk now 0 B/s, highest 2.0 MB/s", "the clock was set back")
    }
}

/// #3092: the graphs in the table, in a window that is never ordered in.
@MainActor
final class ProcessGraphCellTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed, mac = FakeTotals(), w = ProcessInspectorWindow(), window: NSWindow, model: ProcessInspectorModel, controller: ProcessTableController
        var asked: [(id: ProcessIdentity, most: Int)] = [], seconds = 0.0
        var history: ProcessHistory { w.details.history }
        var table: ProcessNSTableView { controller.table }

        init(_ rows: [ProcessRow], columns: [ProcessColumn], off: Set<ProcessRowKind>) throws {
            let feed = ProcessFeed(rows), mac = self.mac
            self.feed = feed
            (mac.load, mac.used) = (0.1, 8 << 30)
            w.present = { _ in }
            w.rememberFrame = { _ in }
            w.isCovered = { _ in false }
            w.makeModel = { feed.model(columns: columns, coloursOff: off, totals: mac.book()) }
            w.extLive = true
            w.details.now = { at(0) }
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            window.contentView?.layoutSubtreeIfNeeded()
            func find(_ view: NSView?) -> ProcessNSTableView? { (view as? ProcessNSTableView) ?? view?.subviews.lazy.compactMap { find($0) }.first }
            controller = try XCTUnwrap(find(window.contentView)?.delegate as? ProcessTableController)
            w.details.now = { [weak self] in at(self?.seconds ?? 0) }
            controller.onAsk = { [weak self] in self?.asked.append(($0, $1)) }
        }
        func lay() { window.contentView?.layoutSubtreeIfNeeded() }
        func first() async {
            await eventually("first") { feed.waits.count == 1 }
            lay()
        }
        func next(_ rows: [ProcessRow]? = nil, after time: Double = 2) async {
            let waits = feed.waits.count
            seconds += time
            if let rows { feed.rows = rows }
            mac.pass()
            feed.go()
            await eventually("next") { feed.waits.count == waits + 1 }
            lay()
        }
        func cell(_ pid: Int32, _ column: ProcessColumn = .cpuHistory) -> ProcessGraphCell? {
            let n = table.column(withIdentifier: .init(column.rawValue))
            guard n >= 0, let row = controller.shown.firstIndex(where: { $0.id.pid == pid }) else { return nil }
            return table.view(atColumn: n, row: row, makeIfNecessary: false) as? ProcessGraphCell
        }
        /// Draws all that is on screen, into a picture.
        @discardableResult func draw() throws -> NSBitmapImageRep {
            let view = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: picture)
            return picture
        }
        /// Asked while all is drawn.
        func drawn() throws -> Set<ProcessIdentity> {
            asked = []
            try draw()
            return Set(asked.map(\.id))
        }
        /// How often AppKit had the cell of this program draw itself.
        func drawings(_ pid: Int32) -> Int { cell(pid)?.drawings ?? -1 }
        func settle() async { try? await Task.sleep(for: .milliseconds(100)) }
        /// What the cell draws now. It counts as a drawing: take it before the number of drawings.
        func picture(_ pid: Int32) throws -> Data {
            let cell = try XCTUnwrap(cell(pid)), picture = try XCTUnwrap(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
            cell.cacheDisplay(in: cell.bounds, to: picture)
            return Data(bytes: try XCTUnwrap(picture.bitmapData), count: picture.bytesPerRow * picture.pixelsHigh)
        }
        func fillPast(_ rows: [ProcessRow], readings: Int = 60) {
            for n in 1...readings { history.take(rows, at: at(seconds - Double(readings + 1 - n) / 10)) }
        }
    }

    private func stage(_ rows: [ProcessRow], columns: [ProcessColumn] = ProcessColumn.usual, off: Set<ProcessRowKind> = Set(ProcessRowKind.allCases)) async throws -> Stage {
        let s = try Stage(rows, columns: columns, off: off)
        addTeardownBlock { @MainActor in s.window.close() }
        await s.first()
        return s
    }
    /// The colours of a cell on the ground of its row, one for each pixel.
    private func pixels(_ s: Stage, _ pid: Int32, _ column: ProcessColumn = .cpuHistory, scale: Int = 2) throws -> (at: (Int, Int) -> NSColor?, wide: Int, high: Int) {
        let cell = try XCTUnwrap(s.cell(pid, column)), row = try XCTUnwrap(cell.superview), size = cell.frame.size
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = size
        row.cacheDisplay(in: cell.frame, to: picture)
        return ({ x, y in picture.colorAt(x: x, y: y) }, picture.pixelsWide, picture.pixelsHigh)
    }

    func testTheHistoryHasAReadingBeforeTheTableDrawsIt() async throws {
        let s = try await stage([program(1), program(2)])
        XCTAssertEqual(s.model.columns.firstIndex(of: .cpuHistory), 3)
        XCTAssertEqual(s.cell(1)?.frame.width ?? 0, sz(100), accuracy: 0.5)
        let refresh = try XCTUnwrap(s.model.onChange)
        var seen: [Double?] = []
        s.model.onChange = {
            seen.append(s.controller.samples(program(1).id, 1).last?.cpu)
            refresh()
        }
        await eventually("first") { s.drawings(1) > 0 }
        await s.settle()
        let old = try s.picture(1), before = s.drawings(1)
        XCTAssertTrue(old.contains { $0 != 0 }, "it has ink")
        await s.next([program(1, cpu: 0.75), program(2)])
        XCTAssertEqual(seen, [0.75])
        await eventually("drawn") { s.drawings(1) > before }
        await s.settle()
        XCTAssertNotEqual(try s.picture(1), old, "and it is another picture")
        let after = s.drawings(1)
        refresh()
        await s.settle()
        XCTAssertEqual(s.drawings(1), after, "no new reading: nothing is drawn again")
    }

    func testOnlyCellsOnScreenAskAndOnlyForWhatFits() async throws {
        let rows = (1...300).map { program(Int32($0)) }, s = try await stage(rows)
        await s.next()
        await s.next()
        let range = s.table.rows(in: s.table.visibleRect), visible = Set((range.location..<range.location + range.length).map { s.controller.shown[$0].id })
        await s.settle()
        XCTAssertTrue(Set(s.asked.map(\.id)).isSubset(of: visible))
        XCTAssertLessThanOrEqual(s.asked.count, 3 * visible.count, "three readings, each drawn once at most")
        XCTAssertGreaterThan(visible.count, 10)
        XCTAssertLessThan(visible.count, 60)
        let drawn = try s.drawn()
        XCTAssertTrue(drawn.isSuperset(of: visible))
        XCTAssertLessThanOrEqual(drawn.count, visible.count + 2, "no row far from the edge")
        XCTAssertEqual(Set(s.asked.map(\.most)), [ProcessGraphBar.most((s.cell(1)?.bounds.width ?? 0) - 4)])
        s.table.scrollRowToVisible(250)
        s.lay()
        let there = try s.drawn(), row = program(251).id
        XCTAssertTrue(there.contains(row))
        XCTAssertEqual(s.controller.samples(row, 48).count, 3, "its whole past at once")
    }

    func testWithoutTheColumnsNothingIsAsked() async throws {
        let s = try await stage([program(1), program(2)], columns: ProcessColumn.texts)
        await s.next()
        XCTAssertEqual(try s.drawn(), [])
        XCTAssertEqual(s.asked.count, 0)
        s.model.setShown(.diskHistory, true)
        s.lay()
        XCTAssertEqual(try s.drawn().count, 2, "shown anew it has its past")
    }

    func testThreeColumnsReadTheMacTheyNeed() {
        XCTAssertEqual(ProcessColumn.reads([.name, .cpuHistory], sort: nil), .coalitions)
        XCTAssertEqual(ProcessColumn.reads([.name, .memoryHistory], sort: nil), .memoryTotal)
        XCTAssertEqual(ProcessColumn.reads([.name, .diskHistory], sort: nil), [.coalitions, .diskTotal])
        for column in ProcessColumn.allCases where column.graph != nil {
            let title = ProcessHeaderCell.text(column.spec.title + " \u{2193}", isOn: true).size().width
            XCTAssertLessThanOrEqual(title, sz(column.spec.width) - sz(12), "\(column): the title with its arrow")
        }
    }

    func testSortedByTheValueOfNow() {
        let rows = [program(1, cpu: 0.1, memory: 9, read: 5), refused(2, members: 2), program(3, cpu: 3, memory: 1, read: 1, write: 9), program(4, cpu: 0.2, memory: 5)]
        func order(_ column: ProcessColumn) -> [Int32] { column.spec.sorted(rows, false).map(\.id.pid) }
        XCTAssertEqual(order(.cpuHistory), [3, 4, 1, 2])
        XCTAssertEqual(order(.memoryHistory), [1, 4, 3, 2])
        XCTAssertEqual(order(.diskHistory), [3, 1, 4, 2])
        XCTAssertEqual(ProcessSort.after(nil, click: .cpuHistory), ProcessSort(column: .cpuHistory, ascending: false), "the largest first")
    }

    /// Nothing is stored until the person changes a column, so a stored list is a choice, also the old usual one.
    func testAStoredChoiceStaysAsItIs() {
        let old = ["name", "pid", "cpu", "memory", "disk", "user"]
        XCTAssertTrue(ProcessColumn.shown(stored: nil).contains(.cpuHistory) && ProcessColumn.shown(stored: nil).contains(.gpu))
        XCTAssertEqual(ProcessColumn.shown(stored: old).map(\.rawValue), old)
        XCTAssertEqual(ProcessColumn.shown(stored: ["name", "from-the-future", "memoryHistory"]), [.name, .memoryHistory])
        XCTAssertEqual(ProcessColumnSet(name: "Graphs", stored: ["name", "diskHistory", "cpuHistory"]).columns, [.name, .diskHistory, .cpuHistory])
        let key = "processInspectorColumns", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        let model = ProcessInspectorWindow().makeModel()        // never started: it reads no real process
        XCTAssertEqual(model.columns, ProcessColumn.usual)
        XCTAssertTrue(Preferences.defaults.object(forKey: key) == nil, "opening the window is no choice")
        model.setShown(.cpuHistory, false)
        model.setShown(.gpu, false)
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? [String], ["name", "pid", "cpuOfMac", "memory", "disk", "user"])
        XCTAssertEqual(Preferences.processInspectorColumns, [.name, .pid, .cpuOfMac, .memory, .disk, .user], "hidden it stays hidden")
        model.stop()
    }

    func testPausedTheGraphsStandStill() async throws {
        let s = try await stage([program(1), program(2)])
        await s.next()
        s.model.togglePause()
        await s.settle()
        let before = s.drawings(1)
        s.seconds += 1
        s.history.add(program(1, cpu: 4), at: at(s.seconds))         // the window of this program reads for itself
        XCTAssertEqual(s.history.newest(program(1).id).count, 3)
        s.model.onChange?()
        await s.settle()
        XCTAssertEqual(s.drawings(1), before)
        XCTAssertEqual(s.controller.samples(program(1).id, 48).map(\.cpu), [0.5, 0.5], "drawn for another reason it is the same graph")
        s.model.togglePause()
        await eventually("it goes on") { s.feed.waits.count == 3 }
        XCTAssertEqual(s.controller.samples(program(1).id, 48).count, 4)
    }

    func testAnEndedRowKeepsItsGraphForItsSecond() async throws {
        let s = try await stage([program(1), program(2)], off: [])
        await s.next()
        await s.next([program(1)])
        XCTAssertEqual(s.controller.shown.map(\.id.pid), [1, 2])
        XCTAssertTrue(s.model.isEnded(program(2).id))
        XCTAssertEqual(s.controller.samples(program(2).id, 48).count, 2, "its last graph")
        XCTAssertTrue(try s.drawn().contains(program(2).id))
        s.model.togglePause()                                       // the marks go
        XCTAssertEqual(s.controller.shown.map(\.id.pid), [1])
        XCTAssertEqual(s.history.count, 1, "and its past is freed")
        s.model.togglePause()
        await eventually("on") { s.feed.waits.count == 4 }
        await s.next([])
        XCTAssertEqual(s.history.count, 1)
        s.window.close()
        XCTAssertEqual(s.history.count, 0, "closed in that second")
    }

    /// CPU of programs that macOS tells nothing of stands in the column beside it, so it is in the graph; the window of the
    /// program says that it is not told, so there it is not.
    func testAProgramAloneInItsGroupHasAGraph() {
        let history = ProcessHistory(start: at(0))
        history.take([refused(1), refused(2, members: 2)], at: at(0))
        let alone = history.newestListed(refused(1).id, 9)
        XCTAssertEqual(alone.map(\.cpu), [2])
        XCTAssertTrue(alone.allSatisfy { $0.memory == nil && $0.cpuSystem == nil })
        XCTAssertEqual(alone.last?.diskRead ?? 0, 5, accuracy: 0.001)
        XCTAssertEqual(alone.last?.diskWrite ?? 0, 6, accuracy: 0.001)
        XCTAssertEqual(history.newestListed(refused(2).id, 9), [ProcessSample(time: at(0))])
        XCTAssertEqual(history.newest(refused(1).id), [ProcessSample(time: at(0))])
        XCTAssertEqual(history.newestListed(program(9).id, 9), [])
        for n in 1...600 { history.take([refused(1, cpu: Double(n))], at: at(Double(n))) }
        history.add(refused(1, cpu: 7_000), at: at(601))
        XCTAssertEqual(history.newestListed(refused(1).id, 2).map(\.cpu), [599, 600])
    }

    func testAGapInTimeIsNoInk() async throws {
        let s = try await stage([program(1, cpu: ProcessFormat.cores, system: 0)])
        await s.next()
        await s.next(after: 60)
        await s.next()
        XCTAssertEqual(s.controller.samples(program(1).id, 48).map { $0.cpu == nil }, [false, false, true, true, false], "the gap, and the reading after it has no rate")
        let p = try pixels(s, 1), middle = p.high / 2, right = p.wide - 4
        let ground = p.at(8, middle)
        XCTAssertNotEqual(p.at(right - 2, middle), ground)
        for x in [right - 6, right - 10] { XCTAssertEqual(p.at(x, middle), ground, "\(x)") }
        XCTAssertNotEqual(p.at(right - 14, middle), ground)
        XCTAssertEqual(p.at(right - 2, 0), p.at(8, 0), "a point stays free above")
        XCTAssertEqual(p.at(right - 2, p.high - 1), p.at(8, p.high - 1), "and below")
        XCTAssertNotEqual(p.at(right - 2, 2), p.at(8, 2), "the whole Mac is the full height")
    }

    func testTheGroundIsTheRowsOwnAndTheInkIsSeenOnIt() async throws {
        let rows = [program(1, cpu: ProcessFormat.cores), program(2, cpu: ProcessFormat.cores), program(3, cpu: ProcessFormat.cores, state: .stopped)]
        let s = try await stage(rows, off: [.own, .new, .ended])
        s.table.selectRowIndexes([1], byExtendingSelection: false)
        s.lay()
        let plain = try pixels(s, 1), chosen = try pixels(s, 2), coloured = try pixels(s, 3)
        let grounds = [plain, chosen, coloured].map { $0.at(20, $0.high / 2) }, inks = [plain, chosen, coloured].map { $0.at($0.wide - 6, 3) }
        XCTAssertEqual(Set(grounds.compactMap { $0 }).count, 3, "three grounds")
        for (ground, ink) in zip(grounds, inks) {
            XCTAssertGreaterThan(ProcessRowPaint.contrast(try XCTUnwrap(ground), try XCTUnwrap(ink)), 2)
        }
    }

    func testEveryColourReadsOnEveryRowOfEveryTheme() throws {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let themes = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        XCTAssertGreaterThan(themes.count, 10)
        for theme in themes {
            ThemeRuntime.palette = .resolve(try ThemeSpec.decode(Data(contentsOf: theme.appendingPathComponent("theme.json"))))
            let paints = ProcessRowPaint.all(), inks = ProcessGraphInks(paints)
            for color in ProcessGraphColor.allCases {
                XCTAssertEqual(inks.color(color, on: nil), color.color, "as on the page Performance")
                for (kind, paint) in paints {
                    XCTAssertGreaterThanOrEqual(ProcessRowPaint.contrast(inks.color(color, on: kind), paint.fill), 3, "\(theme.lastPathComponent) \(color) \(kind)")
                }
            }
        }
    }

    func testThemeAndSizeOfTheOpenWindow() async throws {
        let scale = ThemeRuntime.scale, palette = ThemeRuntime.palette
        defer { (ThemeRuntime.scale, ThemeRuntime.palette) = (scale, palette) }
        let s = try await stage([program(1, cpu: ProcessFormat.cores)])
        await eventually("first") { s.drawings(1) > 0 }
        await s.settle()
        let old = try s.picture(1), before = s.drawings(1), cell = try XCTUnwrap(s.cell(1))
        XCTAssertTrue(old.contains { $0 != 0 })
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let theme = "theme-daylight"
        ThemeRuntime.palette = .resolve(try ThemeSpec.decode(Data(contentsOf: folder.appendingPathComponent("\(theme)/theme.json"))))
        s.controller.look(at: 900)
        await eventually("drawn in the new theme") { s.drawings(1) > before }
        await s.settle()
        XCTAssertTrue(s.cell(1) === cell, "the same cell, no new one")
        XCTAssertNotEqual(try s.picture(1), old, "in the new colours")
        for (n, size) in [0.7, 1, 1.45].enumerated() {
            ThemeRuntime.scale = size
            s.controller.look(at: 901 + n)
            s.lay()
            let cell = try XCTUnwrap(s.cell(1))
            XCTAssertEqual(cell.frame.height, sz(18), accuracy: 0.5)
            XCTAssertEqual(cell.most, ProcessGraphBar.most(cell.bounds.width - 4))
            for pixel in [1, 2] {
                let p = try pixels(s, 1, scale: pixel), x = p.wide - 3 * pixel
                XCTAssertNotEqual(p.at(x, p.high / 2), p.at(20, p.high / 2), "\(size) \(pixel)")
                XCTAssertNotEqual(p.at(x, p.high - 1 - 2 * pixel), p.at(20, p.high - 1 - 2 * pixel), "it stands on the ground, \(size) \(pixel)")
            }
        }
    }

    /// A program that does nothing costs no drawing; what it does then is seen at once.
    func testAPictureThatStandsStillIsNotDrawnAgain() async throws {
        let rows = [program(1, cpu: 0, system: 0), program(2, cpu: 2), program(3, cpu: 0, system: 0)], s = try Stage(rows, columns: ProcessColumn.usual, off: Set(ProcessRowKind.allCases))
        addTeardownBlock { @MainActor in s.window.close() }
        s.fillPast(rows)
        await s.first()
        await eventually("first") { (1...3).allSatisfy { s.drawings($0) > 0 } }
        await s.settle()
        let before = [s.drawings(1), s.drawings(2)], changed = s.controller.changedCells
        await s.next()
        await s.settle()
        await s.next()
        await s.settle()
        XCTAssertEqual([s.drawings(1), s.drawings(2)], before, "nothing used, and always the same from edge to edge")
        XCTAssertEqual(s.controller.changedCells, changed)
        XCTAssertEqual(s.controller.samples(rows[0].id, 1).last?.time.timeIntervalSince(at(s.seconds)) ?? 9, 0, accuracy: 0.02, "but it was read")
        let old = try s.picture(1), quiet = s.drawings(1)
        await s.next([program(1, cpu: 4), program(2, cpu: 2), program(3, cpu: 0, system: 0)])
        await eventually("it does something") { s.drawings(1) > quiet }
        await s.settle()
        XCTAssertNotEqual(try s.picture(1), old)
        await s.next([program(1, cpu: 4), program(2, cpu: 0, system: 0), program(3, cpu: 0, system: 0)])
        await eventually("it stops") { s.drawings(2) > before[1] }
        let still = s.drawings(3)
        s.controller.look(at: 950)
        await eventually("a new theme draws it all the same") { s.drawings(3) > still }
    }

    /// Memory of a program that stays the same is another height when the Mac uses more.
    func testAStillPictureFollowsTheScaleOfTheMac() async throws {
        let rows = [program(1, memory: 1 << 30)], s = try Stage(rows, columns: [.name, .memoryHistory], off: Set(ProcessRowKind.allCases))
        addTeardownBlock { @MainActor in s.window.close() }
        s.fillPast(rows)
        await s.first()
        func drawings() -> Int { s.cell(1, .memoryHistory)?.drawings ?? -1 }
        await eventually("first") { drawings() > 0 }
        await s.next()
        await s.settle()
        let before = drawings()
        await s.next()
        await s.settle()
        XCTAssertEqual(drawings(), before)
        s.mac.used = 16 << 30
        await s.next()
        await eventually("half as high") { drawings() > before }
    }

    /// Pixel for pixel, for made-up histories in the way the table keeps them.
    func testItLooksLikeTheOneDrawnThePlainWay() throws {
        var seed: UInt64 = 3092
        func chance() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 40) / Double(1 << 24)
        }
        let cores = ProcessFormat.cores
        let kinds: [(name: String, count: Int, cpu: (Int) -> Double?)] = [
            ("nothing", 0, { _ in nil }), ("one", 1, { _ in cores / 2 }), ("zero", 60, { _ in 0 }), ("flat", 60, { _ in cores / 3 }),
            ("noise", 90, { _ in chance() * cores }), ("quiet", 90, { _ in chance() * cores / 100 }), ("spikes", 90, { $0 % 7 == 0 ? cores : 0.02 }),
            ("steps", 90, { Double($0 / 5 % 4) * cores / 4 }), ("gaps", 90, { _ in chance() < 0.2 ? nil : chance() * cores }), ("few", 11, { _ in chance() * cores * 1.5 }),
        ]
        let inks = ProcessGraphInks(ProcessRowPaint.all()), mac = ProcessTotals(memory: 4e9, diskRead: 2e6, diskWritten: 1e6)
        var inked = 0
        for history in kinds {
            let kept = ProcessHistory(start: at(0)), id = program(1).id
            for n in 0..<history.count {
                let cpu = history.cpu(n), part = cpu.map { $0 * (n % 3 == 0 ? 1 : chance()) }
                var row = program(1, cpu: cpu, system: n % 11 == 0 ? nil : part, memory: UInt64((cpu ?? 0) / cores * 2e9), read: (part ?? 0) * 1e6, write: (cpu ?? 0) * 3e5)
                row.gpu = cpu.map { .given(ProcessGPU(clients: 1, seconds: 1, share: $0 / cores)) } ?? .refused
                kept.take([row], at: at(Double(n)))
            }
            for kind in [ProcessGraphKind.cpu, .memory, .disk, .gpu] {
                for scale in [1, 2] {
                    for place in [CGRect(x: 2, y: 1, width: 96, height: 16), CGRect(x: 2, y: 1, width: 141, height: 24), CGRect(x: 2, y: 1, width: 67, height: 10.6)] {
                        for (paint, isDim) in [(nil, false), (ProcessRowKind.allCases.first, false), (nil, true)] {
                            func picture(_ draw: (CGContext) -> Void) throws -> Data {
                                let wide = 150 * scale, high = 30 * scale
                                let context = try XCTUnwrap(CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4,
                                                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                                context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                                draw(context)
                                return Data(bytes: try XCTUnwrap(context.data), count: wide * 4 * high)
                            }
                            let most = ProcessGraphBar.most(place.width), size = place.size
                            let bars = ProcessGraphBar.bars(kept.points(id, most, kind), kind, mac, size: size, scale: CGFloat(scale))
                            let new = try picture { ProcessGraphPens(inks, kind, on: paint).draw(bars, in: place, isDim: isDim, $0) }
                            let plain = try picture {
                                PlainGraph.fill(PlainGraph.parts(PlainGraph.bars(kept.newestListed(id, most), kind, mac, size: size, scale: CGFloat(scale))), inks, kind, paint, in: place, isDim: isDim, $0)
                            }
                            XCTAssertTrue(new == plain, "\(history.name) \(kind) \(scale) \(place) \(isDim)")
                            if plain.contains(where: { $0 != 0 }) { inked += 1 }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(inked, 300, "and there is something to see")
    }

    func testTooltipAndVoiceOverAreMadeWhenAsked() async throws {
        let cores = ProcessFormat.cores, s = try await stage([program(1, cpu: 0.31 * cores), refused(2, members: 2), refused(3)])
        await s.next([program(1, cpu: 0.042 * cores), refused(2, members: 2), refused(3)])
        let cell = try XCTUnwrap(s.cell(1)), said = "CPU now 4.20% of this Mac, highest 31.00% in the last 2 s"
        XCTAssertEqual(cell.view(cell, stringForToolTip: 0, point: .zero, userData: nil), said)
        XCTAssertEqual(cell.accessibilityValue() as? String, said)
        XCTAssertEqual(cell.accessibilityRole(), .staticText, "no picture")
        XCTAssertTrue(cell.isAccessibilityElement() && cell.toolTip == nil)
        XCTAssertEqual((s.cell(2)?.accessibilityValue() as? String)?.hasPrefix("CPU now not known\nShared by 2 processes"), true)
        XCTAssertEqual((s.cell(3)?.accessibilityValue() as? String)?.hasSuffix(ProcessColumnSpec.countedTogether), true)
    }

    /// Printed; the limits are ones only a mistake reaches. A debug build on a shared machine. `isBusy`: every program does
    /// something else at each reading; else one of five, as on a Mac in use.
    func testTheCostWithAndWithoutTheColumn() async throws {
        func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
        func rows(_ round: Int, _ isBusy: Bool) -> [ProcessRow] {
            (1...1_300).map { (n: Int) -> ProcessRow in
                let cpu = isBusy || n % 5 == 0 ? Double((n * 7 + round * 131) % 300) / 100 : 0, read = Double(n % 7) * 1_000
                return program(Int32(n), cpu: cpu, system: min(cpu, 0.1), memory: UInt64(n) << 20, read: read)
            }
        }
        var medians: [Double] = []
        for (columns, isBusy) in [(ProcessColumn.texts, true), (ProcessColumn.usual, true), (ProcessColumn.texts, false), (ProcessColumn.usual, false)] {
            let s = try await stage(rows(0, isBusy), columns: columns), view = try XCTUnwrap(s.window.contentView)
            s.window.setContentSize(NSSize(width: 980, height: 960))
            s.lay()
            for n in 1...60 { s.history.take(rows(n, isBusy), at: at(Double(n) - 61)) }
            let refresh = try XCTUnwrap(s.model.onChange)
            var update: [Double] = [], draw: [Double] = [], own: [Double] = [], bare: [Double] = []
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = NSSize(width: 100, height: 20)
            var cells = 0
            s.model.onChange = {
                let a = now()
                refresh()
                view.layoutSubtreeIfNeeded()
                CATransaction.flush()
                update.append(now() - a)
                let all = (1...40).compactMap { s.cell(s.controller.shown[$0].id.pid) }, b = now()
                for cell in all { cell.cacheDisplay(in: cell.bounds, to: picture) }
                draw.append(now() - b)
                // The same without AppKit around each cell, and AppKit alone: an empty view in the same row.
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
                let c = now()
                for cell in all { cell.draw(cell.bounds) }
                own.append(now() - c)
                NSGraphicsContext.restoreGraphicsState()
                if let cell = all.first {
                    let empty = NSView(frame: cell.frame)
                    cell.superview?.addSubview(empty)
                    let d = now()
                    for _ in all { empty.cacheDisplay(in: empty.bounds, to: picture) }
                    bare.append(now() - d)
                    empty.removeFromSuperview()
                }
                cells = all.count
            }
            for n in 1...30 { await s.next(rows(n, isBusy)) }
            XCTAssertEqual(update.count, 30)
            guard update.count == 30 else { return }
            update.sort(); draw.sort(); own.sort(); bare.sort()
            medians.append(update[15])
            let visible = s.table.rows(in: s.table.visibleRect).length
            print("GRAPH CELLS \(isBusy ? "all busy" : "one of five busy"), 1300 rows, \(visible) visible, \(columns.contains(.cpuHistory) ? "with" : "without") CPU History:",
                  "refresh median \(update[15]) worst \(update[29]) ms; \(cells) cells drawn: median \(draw[15]) worst \(draw[29]) ms, their own part \(own[15]) ms, as many empty views \(bare.isEmpty ? 0 : bare[15]) ms")
            XCTAssertEqual(cells, columns.contains(.cpuHistory) ? 40 : 0)
            XCTAssertLessThan(draw[15], 100)
            XCTAssertLessThan(own[15], 40)
        }
        guard medians.count == 4 else { return XCTFail("four measurements") }
        print("GRAPH CELLS more for each reading: all busy \(medians[1] - medians[0]) ms, one of five \(medians[3] - medians[2]) ms")
    }
}
