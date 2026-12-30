import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// Made-up bytes: the lowest eight bits of an address times three. Can be held, and has a bad stretch.
final class ByteViewFeed: ByteViewSource, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [ClosedRange<UInt64>] = [], onMain = 0, held: [CheckedContinuation<Void, Never>] = []
    private var isHolding = false, isOver = false
    let bad: ClosedRange<UInt64>?
    /// Answers with less than was asked for.
    let isShort: Bool

    init(bad: ClosedRange<UInt64>? = nil, isShort: Bool = false) { (self.bad, self.isShort) = (bad, isShort) }

    var reads: [ClosedRange<UInt64>] { lock.withLock { asked } }
    var readsOnMain: Int { lock.withLock { onMain } }
    var waiting: Int { lock.withLock { held.count } }
    func hold() { lock.withLock { isHolding = true } }
    func go() {
        let all = lock.withLock { isHolding = false; defer { held = [] }; return held }
        for one in all { one.resume() }
    }
    func end() { lock.withLock { isOver = true } }

    static func byte(_ address: UInt64) -> UInt8 { UInt8(truncatingIfNeeded: address &* 3) }

    func read(_ range: ClosedRange<UInt64>) async -> SeenBytes? {
        note(range)
        await withCheckedContinuation { one in
            let isHeld = lock.withLock { if isHolding { held.append(one) }; return isHolding }
            if !isHeld { one.resume() }
        }
        if lock.withLock({ isOver }) { return nil }
        let count = Int(range.upperBound - range.lowerBound) + 1
        return SeenBytes(start: range.lowerBound, bytes: (0..<(isShort ? count / 2 : count)).map {
            let address = range.lowerBound + UInt64($0)
            return bad?.contains(address) == true ? nil : Self.byte(address)
        })
    }
    private func note(_ range: ClosedRange<UInt64>) { lock.withLock { asked.append(range); if Thread.isMainThread { onMain += 1 } } }
}

/// #3376: the byte view in a window that is nowhere on screen.
@MainActor
final class ByteViewTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ByteViewFeed, model: ByteViewModel, view: ByteView, window: NSWindow
        var said: [String] = [], isCovered = false

        init(_ span: ClosedRange<UInt64>, _ feed: ByteViewFeed, way: ByteWay, size: NSSize) {
            self.feed = feed
            model = ByteViewModel(span: span, source: feed, way: way, locale: Locale(identifier: "en_US"))
            view = ByteView(model: model)
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            model.say = { [unowned self] in said.append($0) }
            view.isCovered = { [unowned self] _ in isCovered }
            view.frame = NSRect(origin: .zero, size: size)
        }
        func show() async {
            window.contentView = view
            await settle()
        }
        func settle() async { await eventually("read") { model.isIdle } }
        func key(_ code: UInt16, _ held: NSEvent.ModifierFlags = [], _ letter: String = "") -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                             characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code) ?? NSEvent()
        }
        /// The middle of the character at a column of a row on screen.
        func point(_ column: Int, _ row: Int) -> NSPoint {
            NSPoint(x: view.look.pad + (CGFloat(column) + 0.5) * view.look.advance - view.left, y: view.room.minY + (CGFloat(row) + 0.5) * view.look.rowHeight)
        }
        func picture(_ scale: Int = 2) throws -> NSBitmapImageRep {
            let size = view.bounds.size
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = size
            view.cacheDisplay(in: view.bounds, to: picture)
            return picture
        }
        /// Pixels in a part of the view that differ from its ground.
        func ink(_ rect: NSRect, in picture: NSBitmapImageRep, scale: Int) -> Int {
            let ground = picture.colorAt(x: Int(rect.minX) * scale, y: Int(rect.minY) * scale)
            var count = 0
            for x in Int(rect.minX) * scale..<Int(rect.maxX) * scale {
                for y in Int(rect.minY) * scale..<Int(rect.maxY) * scale where picture.colorAt(x: x, y: y) != ground { count += 1 }
            }
            return count
        }
        func rect(_ column: Int, _ width: Int, _ row: Int) -> NSRect {
            NSRect(x: view.look.pad + CGFloat(column) * view.look.advance - view.left, y: view.room.minY + CGFloat(row) * view.look.rowHeight,
                   width: CGFloat(width) * view.look.advance, height: view.look.rowHeight).insetBy(dx: 0, dy: 2)
        }
    }

    private func stage(_ span: ClosedRange<UInt64> = 0x1000...0xFFFF, _ feed: ByteViewFeed = ByteViewFeed(), way: ByteWay = .hex1, size: NSSize = NSSize(width: 760, height: 300)) async -> Stage {
        _ = ThemeStore.shared
        let s = Stage(span, feed, way: way, size: size)
        Pasteboard.general.clearContents()
        addTeardownBlock { @MainActor in feed.go(); s.window.contentView = nil; Pasteboard.general.clearContents() }
        await s.show()
        return s
    }
    private var copied: String? { Pasteboard.general.string(forType: .string) }

    // MARK: Reading

    func testItReadsWhatIsOnScreenOnceAndNeverOnTheMainThread() async {
        let s = await stage()
        XCTAssertEqual(s.feed.reads.count, 1)
        XCTAssertEqual(s.model.layout.length, 16)
        s.view.needsDisplay = true
        s.model.scroll(by: 3)
        await s.settle()
        XCTAssertEqual(s.feed.reads.count, 1, "a screen further is there already")
        s.model.scroll(by: 1_000)
        await s.settle()
        XCTAssertEqual(s.feed.reads.count, 2)
        XCTAssertEqual(s.feed.readsOnMain, 0)
        let row = s.model.layout.row(s.model.top)
        XCTAssertEqual(s.model.seen[row.range.lowerBound], .value(ByteViewFeed.byte(row.range.lowerBound)))
    }

    func testItReadsNothingWhileItIsNotOnScreen() async {
        let feed = ByteViewFeed(), s = Stage(0x1000...0xFFFF, feed, way: .hex1, size: NSSize(width: 760, height: 300))
        s.model.scroll(by: 50)
        await s.settle()
        XCTAssertEqual(feed.reads.count, 0, "in no window")
        s.isCovered = true
        await s.show()
        s.model.scroll(by: 500)
        await s.settle()
        XCTAssertEqual(feed.reads.count, 0, "covered")
        s.isCovered = false
        s.view.isHidden = true
        s.model.scroll(by: 5)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await s.settle()
        XCTAssertEqual(feed.reads.count, 0, "hidden")
        s.view.isHidden = false
        await s.settle()
        XCTAssertEqual(feed.reads.count, 1, "shown again")
        s.isCovered = true
        s.model.scroll(by: 1_000)
        s.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await s.settle()
        XCTAssertEqual(feed.reads.count, 2, "uncovered")
        s.window.contentView = nil
    }

    func testASlowAnswerIsFollowedByWhatIsOnScreenNow() async {
        let feed = ByteViewFeed()
        feed.hold()
        let s = Stage(0...(UInt64(1) << 47), feed, way: .hex1, size: NSSize(width: 760, height: 300))
        s.window.contentView = s.view
        await eventually("asked") { feed.waiting == 1 }
        for _ in 0..<5 { s.model.scroll(by: 10_000) }
        XCTAssertEqual(feed.reads.count, 1, "one at a time")
        XCTAssertEqual(s.model.spoken(row: 0).contains("not read yet"), true)
        feed.go()
        await s.settle()
        XCTAssertEqual(feed.reads.count, 2, "and the places between are never read")
        let first = s.model.layout.row(s.model.top).range.lowerBound
        XCTAssertEqual(first, 50_000 * UInt64(s.model.layout.length))
        XCTAssertEqual(s.model.seen[first], .value(ByteViewFeed.byte(first)))
        s.window.contentView = nil
    }

    func testAnAnswerAfterTheViewIsGoneHoldsNothing() async {
        let feed = ByteViewFeed()
        feed.hold()
        weak var model: ByteViewModel?
        do {
            let own = ByteViewModel(span: 0...0xFFFF, source: feed)
            own.isOnScreen = { true }
            own.fit(columns: 100, rows: 10)
            model = own
            await eventually("asked") { feed.waiting == 1 }
        }
        XCTAssertTrue(model == nil)
        feed.go()
    }

    func testAnEndedProgramAndAShortAnswer() async {
        let short = await stage(0x1000...0xFFFF, ByteViewFeed(isShort: true))
        XCTAssertEqual(short.feed.reads.count, 1, "what is missing is a hole, and nobody asks for ever")
        XCTAssertEqual(short.model.seen.bytes.last, .some(nil))
        XCTAssertFalse(short.model.isGone)
        let feed = ByteViewFeed()
        feed.end()
        let s = await stage(0x1000...0xFFFF, feed)
        XCTAssertEqual(s.model.status, "The program has ended.")
        s.model.scroll(by: 900)
        await s.settle()
        XCTAssertEqual(feed.reads.count, 1)
        s.model.select(0x1000)
        s.model.copy(.hex)
        XCTAssertNil(copied)
        XCTAssertTrue(s.model.status.contains("It cannot be read any more."), s.model.status)
    }

    func testTheReaderOfAProgram() async {
        let target = FakeTarget([(0x10000, [UInt8](repeating: 3, count: FakeTarget.page))]), end = 0x10000 + UInt64(FakeTarget.page)
        let found = await ByteViewTarget(target).read((end - 2)...(end + 1))
        XCTAssertEqual(found, SeenBytes(start: end - 2, bytes: [3, 3, nil, nil]))
        target.end()
        let gone = await ByteViewTarget(target).read(0x10002...0x10005)
        XCTAssertTrue(gone == nil)
    }

    // MARK: Drawing

    func testARowDrawsAddressBytesAndTextAtOneAndTwoPixels() async throws {
        let s = await stage(0x1003...0xFFFF, ByteViewFeed(bad: 0x1024...0x1024), size: NSSize(width: 760, height: 300)), layout = s.model.layout
        for scale in [1, 2] {
            let picture = try s.picture(scale)
            func ink(_ column: Int, _ width: Int, _ row: Int) -> Int { s.ink(s.rect(column, width, row), in: picture, scale: scale) }
            for row in 0...2 { XCTAssertGreaterThan(ink(0, layout.digits, row), 0, "address") }
            for place in 0..<3 {
                XCTAssertEqual(ink(layout.column(number: place), 2, 0), 0, "an empty place in front")
                XCTAssertEqual(ink(layout.column(text: place), 1, 0), 0)
            }
            for place in 3..<16 { XCTAssertGreaterThan(ink(layout.column(number: place), 2, 0), 0, "byte \(place)") }
            XCTAssertGreaterThan(ink(layout.column(number: 4), 2, 2), 0, "a hole is drawn")
            XCTAssertGreaterThan(ink(layout.column(text: 4), 1, 2), 0)
            XCTAssertEqual(ink(layout.columns, 2, 1), 0, "nothing behind the text")
        }
    }

    func testOnlyWhatIsOnScreenIsDrawn() async throws {
        let s = await stage(0...UInt64.max)
        s.model.move(.last, extending: false)
        await s.settle()
        XCTAssertEqual(s.model.top, s.model.lastTop)
        XCTAssertEqual(s.model.selection?.range, UInt64.max...UInt64.max, "End without a selection goes to the end")
        let before = s.view.drawnRows
        _ = try s.picture()
        // AppKit may draw once more for the window itself.
        XCTAssertLessThanOrEqual(s.view.drawnRows - before, 2 * (s.model.rows + 1))
        XCTAssertGreaterThan(s.view.drawnRows - before, 0)
        s.model.move(.first, extending: false)
        await s.settle()
        _ = try s.picture()
        XCTAssertEqual(s.model.top, 0)
    }

    /// The text of each row fits, whatever the way; a narrow view can be moved to the side.
    func testNothingIsCutAtTheSmallestWidth() async {
        for width in [300.0, 520, 760, 1_600] {
            for way in ByteWay.allCases {
                let s = await stage(way: way, size: NSSize(width: width, height: 200))
                let needs = CGFloat(s.model.layout.columns) * s.view.look.advance + 2 * s.view.look.pad
                XCTAssertEqual(s.view.level.isHidden, needs <= s.view.room.width, "\(way) \(width)")
                if s.model.layout.length > 8 { XCTAssertLessThanOrEqual(needs, s.view.room.width) }
                s.view.scroll(right: 100_000)
                if !s.view.level.isHidden { XCTAssertEqual(needs - s.view.left, s.view.room.width, accuracy: 0.01, "the last sign can be reached") }
                XCTAssertGreaterThan(s.model.rows, 0)
            }
        }
    }

    func testTheBarAndTheLineBelowFit() throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.8, 1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = size
            var widest: CGFloat = 0
            for way in ByteWay.allCases {
                let model = ByteViewModel(span: 0...0xFFFF, source: ByteViewFeed(), way: way)
                model.length = 64
                model.code = .windowsLatin
                let host = NSHostingView(rootView: ByteViewPane(model: model))
                widest = max(widest, host.fittingSize.width)
            }
            XCTAssertLessThanOrEqual(widest, 520 * size, "\(size)")
            XCTAssertGreaterThan(widest, 200 * size)
        }
    }

    func testItsTextsCanBeReadInEveryTheme() throws {
        _ = ThemeStore.shared
        let palette = ThemeRuntime.palette
        defer { ThemeRuntime.palette = palette }
        for spec in try Self.themes() {
            ThemeRuntime.palette = .resolve(spec)
            let look = ByteViewLook(generation: 0)
            for ground in [look.background, look.raised] {
                for text in [look.text, look.dim] { XCTAssertGreaterThanOrEqual(ThemeContrastTests.contrast(text, on: ground), 4.5) }
            }
        }
    }
    static func themes() throws -> [ThemeSpec] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let all = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        XCTAssertGreaterThan(all.count, 20)
        return try all.sorted { $0.path < $1.path }.map { try ThemeSpec.decode(Data(contentsOf: $0.appendingPathComponent("theme.json"))) }
    }

    // MARK: Scrolling

    func testItScrollsExactlyOver47BitsAndToTheTopOfAllAddresses() async {
        for span in [0...(UInt64(1) << 47), 0...UInt64.max] {
            let s = await stage(span), last = s.model.lastTop
            s.view.scroll(toFraction: 1)
            XCTAssertEqual(s.model.top, last)
            s.view.scroll(points: s.view.look.rowHeight)
            XCTAssertEqual(s.model.top, last - 1, "one row is one row")
            s.view.scroll(points: s.view.look.rowHeight / 2)
            XCTAssertEqual(s.model.top, last - 1)
            s.view.scroll(points: s.view.look.rowHeight / 2)
            XCTAssertEqual(s.model.top, last - 2, "two halves are one")
            s.view.scroll(points: -1e18)
            s.view.scroll(points: .nan)
            s.view.scroll(points: -10 * s.view.look.rowHeight)
            XCTAssertEqual(s.model.top, last)
            await s.settle()
            XCTAssertEqual(s.model.seen[span.upperBound], .value(ByteViewFeed.byte(span.upperBound)))
            for fraction in [Double.nan, -1] { s.view.scroll(toFraction: fraction) }
            XCTAssertEqual(s.model.top, 0)
        }
    }

    func testAnotherRowLengthKeepsThePlace() async {
        let s = await stage(0...0xFFFFF)
        s.model.scroll(to: 1_001)
        let place = s.model.layout.row(1_001).range.lowerBound
        for length in [64, 8, 24, 48, 16] {
            s.model.length = length
            XCTAssertTrue(s.model.layout.row(s.model.top).range.contains(place), "\(length)")
        }
        XCTAssertEqual(s.model.top, 1_001, "and does not drift")
        s.view.setFrameSize(NSSize(width: 400, height: 200))
        s.model.length = nil
        XCTAssertEqual(s.model.layout.length, 8)
        s.view.setFrameSize(NSSize(width: 760, height: 200))
        XCTAssertEqual(s.model.top, 1_001)
    }

    // MARK: Selecting

    func testTheMouseSelects() async throws {
        let s = await stage(way: .signed4), layout = s.model.layout
        s.view.press(s.point(layout.column(number: 1) + 3, 0), extending: false)
        XCTAssertEqual(s.model.selection?.range, 0x1004...0x1007)
        s.view.press(s.point(layout.column(number: 2) + 3, 1), extending: true)
        XCTAssertEqual(s.model.selection?.range, 0x1004...0x101B)
        s.view.press(s.point(layout.column(text: 5), 2), extending: false)
        XCTAssertEqual(s.model.selection?.range, 0x1024...0x1027, "in the text too")
        let top = s.model.top
        s.view.drag(to: NSPoint(x: 100, y: s.view.room.maxY + 40))
        XCTAssertEqual(s.model.top, top + 1, "beyond the rows it goes on")
        s.view.drag(to: NSPoint(x: 100, y: -40))
        XCTAssertEqual(s.model.top, top)
        XCTAssertEqual(s.model.selection?.range.lowerBound, 0x1000)
        s.view.press(NSPoint(x: -1e9, y: -1e9), extending: false)
        XCTAssertEqual(s.model.selection?.range.lowerBound, 0x1000)
        // A right click inside leaves the selection, one beside it moves it.
        s.view.press(s.point(layout.column(number: 0) + 3, 0), extending: false)
        s.view.press(s.point(layout.column(number: 3) + 3, 0), extending: true)
        _ = s.view.menu(at: s.point(layout.column(number: 1) + 3, 0))
        XCTAssertEqual(s.model.selection?.count, 16)
        _ = s.view.menu(at: s.point(layout.column(number: 1) + 3, 4))
        XCTAssertEqual(s.model.selection?.range, 0x1044...0x1047)
    }

    func testTheKeysSelect() async {
        let s = await stage()
        s.window.makeFirstResponder(s.view)
        let page = UInt64(s.model.rows - 1) * 16
        func press(_ code: UInt16, _ held: NSEvent.ModifierFlags = []) -> ClosedRange<UInt64>? {
            s.view.keyDown(with: s.key(code, held))
            return s.model.selection?.range
        }
        XCTAssertEqual(press(125), 0x1000...0x1000, "the first key takes the first byte on screen")
        XCTAssertEqual(press(125), 0x1010...0x1010)
        XCTAssertEqual(press(124, .shift), 0x1010...0x1011)
        XCTAssertEqual(press(123), 0x1010...0x1010)
        XCTAssertEqual(press(121), (0x1010 + page)...(0x1010 + page))
        XCTAssertEqual(press(116), 0x1010...0x1010)
        XCTAssertEqual(press(124, .command), 0x101F...0x101F)
        XCTAssertEqual(press(119), 0xFFFF...0xFFFF)
        XCTAssertEqual(s.model.top, s.model.lastTop, "it is on screen")
        XCTAssertEqual(press(115, .shift), 0x1000...0xFFFF)
        XCTAssertEqual(s.model.top, 0)
        XCTAssertEqual(press(125, .command), 0xFFFF...0xFFFF)
        XCTAssertEqual(press(126, .command), 0x1000...0x1000)
        XCTAssertTrue(s.view.performKeyEquivalent(with: s.key(0, .command, "a")))
        XCTAssertEqual(s.model.selection?.range, 0x1000...0xFFFF)
    }

    func testAnotherWayTakesWholeNumbersOfTheSelection() async {
        let s = await stage()
        s.model.select(0x1005)
        s.model.way = .unsigned8
        XCTAssertEqual(s.model.selection?.range, 0x1000...0x1007)
        XCTAssertEqual(s.model.status, "00001000 to 00001007, 8 bytes")
    }

    // MARK: Copy

    func testCopyAndItsMenu() async throws {
        let s = await stage(way: .unsigned2)
        s.window.makeFirstResponder(s.view)
        XCTAssertEqual(ByteViewMenu.menu(s.model).items.prefix(3).map(\.isEnabled), [false, false, false])
        s.model.select(0x1020)
        s.model.select(0x1023, extending: true)
        XCTAssertTrue(s.view.performKeyEquivalent(with: s.key(8, .command, "c")))
        XCTAssertEqual(copied, "25440\t26982")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true, "nobody should keep it")
        let menu = ByteViewMenu.menu(s.model)
        for (title, text) in [("Copy as Hex", "60 63 66 69"), ("Copy as Text", "`cfi"), ("Copy as Shown", "25440\t26982")] {
            let item = try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem)
            XCTAssertTrue(item.isEnabled)
            item.press()
            XCTAssertEqual(copied, text)
        }
    }

    func testALongSelectionIsReadFirstAndAnotherCopyWins() async throws {
        let s = await stage(0...0xFFFFFF)
        s.model.select(0)
        s.model.select(0x1FFFF, extending: true)
        let reads = s.feed.reads.count
        s.model.copy(.hex)
        await s.settle()
        XCTAssertTrue(s.feed.reads.count > reads && s.feed.reads.contains(0...0x1FFFF))
        XCTAssertEqual(s.feed.readsOnMain, 0)
        XCTAssertEqual(try ByteCopy.bytes(hex: XCTUnwrap(copied)).count, 0x20000)
        s.feed.hold()
        s.model.copy(.hex)
        await eventually("held") { s.feed.waiting > 0 }
        Pasteboard.general.clearContents()
        Pasteboard.general.setString("other", forType: .string)
        s.feed.go()
        await s.settle()
        XCTAssertEqual(copied, "other")
        s.model.selectAll()
        s.model.copy(.hex)
        XCTAssertEqual(copied, "other")
        XCTAssertTrue(s.model.status.hasPrefix("At most 1 MB"), s.model.status)
        s.model.select(5)
        XCTAssertEqual(s.model.status, "00000005, 1 byte")
    }

    // MARK: Menus and VoiceOver

    func testTheMenusChoose() async throws {
        let s = await stage()
        func press(_ menu: NSMenu, _ title: String) throws { try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem, title).press() }
        XCTAssertEqual(ByteViewMenu.ways(s.model).items.count, 14)
        try press(ByteViewMenu.ways(s.model), "Decimal, 8 bytes")
        XCTAssertEqual(s.model.way, .double)
        XCTAssertEqual(ByteViewMenu.ways(s.model).items.filter { $0.state == .on }.map(\.title), ["Decimal, 8 bytes"])
        try press(ByteViewMenu.lengths(s.model), "32 bytes a row")
        XCTAssertEqual(s.model.layout.length, 32)
        try press(ByteViewMenu.lengths(s.model), "Rows as wide as fits")
        XCTAssertNil(s.model.length)
        try press(ByteViewMenu.codes(s.model), "UTF-16")
        XCTAssertEqual(s.model.code, .utf16)
        let below = ByteViewMenu.menu(s.model).items.compactMap(\.submenu).map(\.items.count)
        XCTAssertEqual(below, [14, 7, 5])
    }

    func testVoiceOverHearsRowsAndTheSelection() async throws {
        let s = await stage(0x1000...0x101F, ByteViewFeed(bad: 0x1011...0x1011))
        let rows = try XCTUnwrap(s.view.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.accessibilityValue() as? String, "Address 00001000. Bytes 00, 03, 06, 09, 0C, 0F, 12, 15, 18, 1B, 1E, 21, 24, 27, 2A, 2D. Text ...........!$'*-")
        XCTAssertTrue((rows.last?.accessibilityValue() as? String)?.hasPrefix("Address 00001010. Bytes 30, cannot be read, 36") == true)
        s.model.select(0x1010)
        XCTAssertEqual(rows.map { $0.isAccessibilitySelected() }, [false, true], "the same elements know it")
        s.model.select(0x1011)
        s.model.select(0x1012, extending: true)
        XCTAssertEqual(s.said, ["Selected: 30, 00001010, 1 byte", "Selected: cannot be read, 00001011, 1 byte", "Selected: 00001011 to 00001012, 2 bytes"])
        XCTAssertEqual(s.view.accessibilityValue() as? String, "00001011 to 00001012, 2 bytes")
    }
}
