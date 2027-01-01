import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// Memory that a row changes, with regions. Can be held.
final class BytesProgram: ProcessLabBytesMemory, @unchecked Sendable {
    private let lock = NSLock()
    private var memory: [UInt64: [UInt8]], asked: [[MemorySpot]] = [], onMain = 0, walks = 0, held: [CheckedContinuation<Void, Never>] = [], isHolding = false, isOver = false, most = 0, under = 0
    /// In the list of regions, but every reading of it fails.
    let bad: Set<UInt64>
    init(_ memory: [UInt64: [UInt8]], bad: Set<UInt64> = []) { (self.memory, self.bad) = (memory, bad) }

    var reads: [[MemorySpot]] { lock.withLock { asked } }
    var readsOnMain: Int { lock.withLock { onMain } }
    var regionWalks: Int { lock.withLock { walks } }
    var waiting: Int { lock.withLock { held.count } }
    var mostAtOnce: Int { lock.withLock { most } }
    func hold() { lock.withLock { isHolding = true } }
    func go() {
        let all = lock.withLock { isHolding = false; defer { held = [] }; return held }
        for one in all { one.resume() }
    }
    func end() { lock.withLock { isOver = true } }
    /// The list of regions cannot be read for the moment: as `ProcessLabBytesSource.regions` says it.
    private var refuses = false
    func refuseRegions(_ isOn: Bool) { lock.withLock { refuses = isOn } }
    func add(_ start: UInt64, _ bytes: [UInt8]) { lock.withLock { memory[start] = bytes } }
    /// What lies there, and it counts as no reading. nil: nothing, or not all of it.
    func peek(_ address: UInt64, _ count: Int) -> [UInt8]? {
        lock.withLock {
            guard let part = memory.first(where: { address >= $0.key && address - $0.key < UInt64($0.value.count) }), !bad.contains(part.key) else { return nil }
            let bytes = Array(part.value.dropFirst(Int(address - part.key)).prefix(count))
            return bytes.count == count ? bytes : nil
        }
    }
    func put(_ bytes: [UInt8], at address: UInt64) {
        lock.withLock {
            guard let start = memory.keys.first(where: { address >= $0 && address - $0 < UInt64(memory[$0]?.count ?? 0) }) else { return }
            for (place, byte) in bytes.enumerated() { memory[start]?[Int(address - start) + place] = byte }
        }
    }

    func regions() async -> ByteRegions? {
        lock.withLock { walks += 1; return isOver ? nil : refuses ? ByteRegions([], isWhole: false) : ByteRegions(memory.map { ByteFindTests.region($0.key, UInt64($0.value.count)) }) }
    }
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        note(spots)
        await withCheckedContinuation { one in
            let isHeld = lock.withLock { if isHolding { held.append(one) }; return isHolding }
            if !isHeld { one.resume() }
        }
        return lock.withLock {
            under -= 1
            if isOver { return nil }
            return spots.map { spot in
                for (start, bytes) in memory where spot.address >= start && spot.address - start < UInt64(bytes.count) {
                    let from = Int(spot.address - start)
                    return bad.contains(start) || from + spot.count > bytes.count ? nil : Array(bytes[from..<from + spot.count])
                }
                return nil
            }
        }
    }
    private func note(_ spots: [MemorySpot]) { lock.withLock { asked.append(spots); under += 1; most = max(most, under); if Thread.isMainThread { onMain += 1 } } }
}

/// #3445: the byte view reads what is on screen again and again, and marks what changed.
@MainActor
final class ByteViewLiveTests: XCTestCase {
    private final class Hands { var isCovered = false, now = 100.0, reduces = false, signs = false, beats: [() -> LabSessionRig.Beat?] = [], gone = 0 }
    private struct Stage {
        let program: BytesProgram, model: ByteViewModel, view: ByteView, window: NSWindow, hands: Hands
        @MainActor var ticks: [LabSessionRig.Beat] { hands.beats.compactMap { $0() } }
        @MainActor func settle() async {
            let end = ContinuousClock.now + .seconds(30)
            while !model.isIdle, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(model.isIdle)
        }
        @MainActor func beat() async { ticks.forEach { $0.body() }; await settle() }
    }

    private func stage(_ program: BytesProgram? = nil, height: CGFloat = 200) async -> Stage {
        _ = ThemeStore.shared
        let program = program ?? BytesProgram([0x10000: [UInt8](repeating: 0, count: 0x20000)]), hands = Hands()
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let model = ByteViewModel(span: 0...BytePointer.last, source: program, locale: Locale(identifier: "en_US"), clock: clock, now: { hands.now })
        model.reduceMotion = { hands.reduces }
        model.onGone = { hands.gone += 1 }
        model.go(to: ByteViewModel.Place(top: 0x18000, selection: nil))
        let view = ByteView(model: model), size = NSSize(width: 760, height: height)
        view.isCovered = { _ in hands.isCovered }
        view.differentiates = { hands.signs }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        let s = Stage(program: program, model: model, view: view, window: window, hands: hands)
        await s.settle()
        return s
    }
    private func seenAgain(_ s: Stage) { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window) }

    func testEachBeatReadsWhatIsOnScreenAndNoMore() async throws {
        let s = await stage(), before = s.program.reads.count
        XCTAssertEqual(s.ticks.map(\.seconds), [0.1], "one timer, ten times a second")
        await s.beat()
        XCTAssertEqual(s.program.reads.count, before + 1)
        let last = try XCTUnwrap(s.program.reads.last), bytes = last.reduce(0) { $0 + $1.count }
        XCTAssertEqual(last.first?.address, 0x17FFC, "with four bytes before and behind, for the letters of the text")
        XCTAssertEqual(bytes, (s.model.rows + 1) * s.model.layout.length + 8, "the rows on screen and the one that is cut")
        XCTAssertEqual(s.program.readsOnMain, 0)
        XCTAssertTrue(s.model.marks(in: 0x18000...0x18FFF).isEmpty, "the first bytes are no change")
    }

    func testAReadingHas64KilobytesAtMost() async throws {
        let s = await stage(height: 200)
        s.model.length = 64
        s.model.fit(columns: 400, rows: 1_500)
        XCTAssertEqual(s.model.rows, 1_000)
        await s.settle()
        for _ in 0..<3 { await s.beat() }
        let sizes = s.program.reads.map { $0.reduce(0) { $0 + $1.count } }
        XCTAssertTrue(sizes.suffix(3).allSatisfy { $0 <= 64 << 10 }, "\(sizes)")
        XCTAssertEqual(ByteViewModel.mostLive, 64 << 10)
    }

    func testOneReadingAtATime() async {
        let s = await stage(), before = s.program.reads.count
        s.program.hold()
        for _ in 0..<4 { s.ticks.forEach { $0.body() } }
        await eventually { s.program.waiting > 0 }
        for _ in 0..<4 { s.ticks.forEach { $0.body() } }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(s.program.reads.count, before + 1)
        s.program.go()
        await s.settle()
        await s.beat()
        XCTAssertEqual(s.program.reads.count, before + 2)
        XCTAssertEqual(s.program.mostAtOnce, 1)
    }

    func testCoveredItHasNoTimerAndReadsNothing() async {
        let s = await stage(), before = s.program.reads.count
        s.hands.isCovered = true
        // A beat that was already under way.
        s.ticks.forEach { $0.body() }
        await s.settle()
        XCTAssertEqual(s.program.reads.count, before, "covered, nothing is read")
        XCTAssertEqual(s.ticks.count, 0, "and no timer runs")
        s.hands.isCovered = false
        seenAgain(s)
        await s.settle()
        XCTAssertEqual(s.ticks.count, 1)
        s.hands.isCovered = true
        seenAgain(s)
        XCTAssertEqual(s.ticks.count, 0, "covered again")
        s.hands.isCovered = false
        seenAgain(s)
        s.window.contentView = nil
        XCTAssertEqual(s.ticks.count, 0, "taken out of its window")
    }

    func testAnAnswerForAPlaceTheViewHasLeftIsDropped() async {
        let s = await stage()
        s.program.hold()
        s.ticks.forEach { $0.body() }
        await eventually { s.program.waiting > 0 }
        s.program.put([UInt8](repeating: 7, count: 0x1000), at: 0x18000)
        s.model.go(to: ByteViewModel.Place(top: 0x28000, selection: nil))
        var shown: [SeenBytes] = []
        s.model.onChange = { [weak model = s.model] in if let model { shown.append(model.seen) } }
        s.program.go()
        await s.settle()
        XCTAssertFalse(shown.contains { $0[0x18000] == .value(7) }, "the late one was never shown")
        XCTAssertTrue(s.model.seen.covers(0x28000...0x28010))
        XCTAssertEqual(s.model.seen[0x18000], .late, "nothing of the old place")
        XCTAssertTrue(s.model.marks(in: 0x18000...0x18FFF).isEmpty)
    }

    func testAChangedByteIsMarkedAndTheMarkFades() async throws {
        let s = await stage()
        s.program.put([5], at: 0x18012)
        await s.beat()
        XCTAssertEqual(s.model.seen[0x18012], .value(5))
        XCTAssertEqual(s.model.marks(in: 0x18000...0x180FF), [0x18012])
        XCTAssertEqual(s.model.mark(at: 0x18012), 1)
        let spoken = s.model.spoken(row: s.model.layout.row(of: 0x18012))
        XCTAssertTrue(spoken.contains("1 changed"), spoken)
        s.hands.now += 1
        XCTAssertEqual(try XCTUnwrap(s.model.mark(at: 0x18012)), 0.5, accuracy: 0.001)
        s.model.scroll(by: 1)
        await s.beat()
        XCTAssertEqual(try XCTUnwrap(s.model.mark(at: 0x18012)), 0.5, accuracy: 0.001, "it stays while its row is on screen")
        s.hands.reduces = true
        XCTAssertEqual(s.model.mark(at: 0x18012), 1, "with Reduce Motion it does not fade")
        s.hands.now += 1.1
        XCTAssertNil(s.model.mark(at: 0x18012), "it ends")
        await s.beat()
        XCTAssertTrue(s.model.marks(in: 0...BytePointer.last).isEmpty)
        s.program.put([6], at: 0x18012)
        await s.beat()
        s.model.scroll(by: 60)
        await s.beat()
        s.model.scroll(by: -60)
        await s.beat()
        XCTAssertNil(s.model.mark(at: 0x18012), "off screen it is forgotten")
    }

    func testAMarkIsDrawnAndHasASecondSign() async throws {
        let s = await stage()
        func picture() throws -> [NSColor?] {
            let size = s.view.bounds.size
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = size
            s.view.cacheDisplay(in: s.view.bounds, to: picture)
            let row = NSRect(x: 0, y: s.view.room.minY + s.view.look.rowHeight, width: size.width, height: s.view.look.rowHeight)
            return stride(from: Int(row.minY), to: Int(row.maxY), by: 1).flatMap { y in stride(from: 0, to: Int(size.width), by: 1).map { picture.colorAt(x: $0, y: y) } }
        }
        func differ(_ a: [NSColor?], _ b: [NSColor?]) -> Int { zip(a, b).count { $0 != $1 } }
        // The same byte before and after, so that only the mark differs.
        s.program.put([5], at: 0x18012)
        await s.beat()
        let marked = try picture()
        s.hands.signs = true
        let signed = try picture()
        s.hands.signs = false
        s.hands.now += 3
        let plain = try picture()
        XCTAssertGreaterThan(differ(marked, plain), Int(s.view.look.advance * s.view.look.rowHeight), "number and text have another ground")
        XCTAssertGreaterThan(differ(signed, marked), Int(s.view.look.advance), "and a line below, without the color")
    }

    func testAnUnreadablePageIsNoZeroAndAnEndedProgramIsSaid() async {
        let s = await stage(BytesProgram([0x18000: [UInt8](repeating: 0, count: 0x1000), 0x19000: [UInt8](repeating: 0, count: 0x1000)], bad: [0x18000]))
        await s.beat()
        XCTAssertEqual(s.model.seen[0x18000], .hole)
        s.model.go(to: ByteViewModel.Place(top: 0x18FF0, selection: nil))
        await s.settle()
        await s.beat()
        XCTAssertEqual(s.model.seen[0x18FFF], .hole)
        XCTAssertEqual(s.model.seen[0x19000], .value(0), "the page behind it is there")
        s.program.end()
        await s.beat()
        XCTAssertEqual(s.hands.gone, 1)
        XCTAssertEqual(s.ticks.count, 0)
    }

    private func eventually(_ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo())
    }
}
