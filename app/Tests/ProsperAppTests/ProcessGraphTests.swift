import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #3123: the pure layout.
final class ProcessGraphPlotTests: XCTestCase {
    private func samples(_ values: [Double?], _ second: [Double?]? = nil) -> [ProcessGraphSample] {
        values.enumerated().map { place, value in
            ProcessGraphSample(time: Date(timeIntervalSince1970: Double(place)), first: value, second: second?[place])
        }
    }
    private func plot(_ values: [Double?], _ second: [Double?]? = nil, scale: ProcessGraphScale = .fixed(1), newest: Int = 0,
                      width: CGFloat = 100, height: CGFloat = 101) -> ProcessGraphPlot {
        ProcessGraphPlot(samples: samples(values, second), isStacked: second != nil, scale: scale, newest: newest,
                         size: CGSize(width: width, height: height))
    }

    func testTheNewestIsAtTheRightEdgeAndASampleHasTwoPoints() {
        let points = plot([0, 0.5, 1]).runs.flatMap { $0 }
        XCTAssertEqual(points.map(\.x), [95, 97, 99])
        XCTAssertEqual(points.map(\.total), [101, 51, 1])
        XCTAssertEqual(points.map(\.index), [0, 1, 2])
    }

    func testOnlyWhatFitsIsLookedAt() {
        let values: [Double?] = [9] + Array(repeating: 0.5, count: 60)   // the 9 is far to the left
        let wide = plot(values, scale: .peak(floor: 0.1)), odd = plot(values, width: 99)
        XCTAssertEqual(wide.visible, 11..<61)
        XCTAssertEqual(wide.top, 0.5, accuracy: 1e-9)
        XCTAssertEqual(wide.runs.first?.first?.x, 1)
        XCTAssertEqual(odd.visible.count, 50, "a half visible one too")
        XCTAssertEqual(plot(values, width: 5_000).visible, 0..<61)
    }

    func testTwoSeriesAreStacked() {
        let plot = self.plot([0.2, 0.6], [0.3, 0.9])
        let points = plot.runs.flatMap { $0 }
        XCTAssertEqual(points.map(\.first), [81, 41])
        XCTAssertEqual(points.map(\.total), [51, 1], "more than the top stays inside")
        XCTAssertEqual(points.map(\.value), [0.5, 1.5])
        XCTAssertEqual(plot.highest?.index, 1)
        XCTAssertEqual(plot.lowest?.index, 0)
    }

    func testAGapSplitsTheLine() {
        let plot = self.plot([0.1, 0.2, nil, 0.3, nil])
        XCTAssertEqual(plot.runs.map { $0.map(\.index) }, [[0, 1], [3]])
        XCTAssertEqual(plot.index(at: 99.5), 4, "a gap can be pointed at")
        XCTAssertTrue(plot.point(4) == nil)
        XCTAssertEqual(plot.point(3)?.value, 0.3)
        XCTAssertEqual(plot.point(1)?.value, 0.2)
    }

    func testWhatIsNoNumberIsAGap() {
        XCTAssertEqual(plot([.nan, .infinity, -1, -.infinity, 0.5]).runs.map(\.count), [1])
        XCTAssertEqual(plot([0.1, 0.1, 0.1], [nil, .nan, 0.2]).runs.map { $0.map(\.index) }, [[2]], "half a sum is no sum")
        XCTAssertEqual(plot([.greatestFiniteMagnitude], [.greatestFiniteMagnitude]).runs.count, 0)
    }

    func testNoneOneAndNoRoom() {
        let none = plot([])
        XCTAssertTrue(none.runs.isEmpty)
        XCTAssertTrue(none.highest == nil)
        XCTAssertTrue(none.index(at: 50) == nil)
        XCTAssertEqual(plot([0.5]).runs.map { $0.map(\.x) }, [[99]])
        for (width, height) in [(0, 100), (-5, 100), (.nan, 100), (.infinity, 100), (1e300, 100), (100, 0)] as [(CGFloat, CGFloat)] {
            let flat = plot([0.5, 0.6], width: width, height: height)
            XCTAssertTrue(flat.runs.isEmpty && flat.columns.isEmpty && flat.visible.isEmpty, "\(width) \(height)")
            XCTAssertTrue(flat.index(at: 0) == nil)
        }
    }

    func testTheValueUnderAPoint() {
        let plot = self.plot([0.1, 0.2, 0.3])
        XCTAssertEqual([100, 98.5, 97.9, 94.5].map { plot.index(at: $0) }, [2, 2, 1, 0])
        for x in [93.9, 0, -1, 101, .nan] as [CGFloat] { XCTAssertTrue(plot.index(at: x) == nil, "\(x)") }
        XCTAssertEqual(plot.x(of: 1), 97)
        XCTAssertTrue(plot.x(of: 3) == nil)
    }

    func testTheScaleGoesInSteps() {
        func top(_ peak: Double, _ floor: Double = 1_000_000) -> Double { ProcessGraphPlot.top(.peak(floor: floor), peak: peak) }
        XCTAssertEqual([0, 900_000, 1_000_000].map { top($0) }, [1_000_000, 1_000_000, 1_000_000])
        XCTAssertEqual([1_100_000, 1_999_999, 2_000_001, 5_100_000, 11_000_000, 480_000_000].map { top($0) },
                       [2_000_000, 2_000_000, 5_000_000, 10_000_000, 20_000_000, 500_000_000])
        XCTAssertEqual(top(3, 0), 5)
        XCTAssertEqual(top(3, .nan), 5)
        XCTAssertGreaterThanOrEqual(top(.greatestFiniteMagnitude, 0.001), .greatestFiniteMagnitude)
        XCTAssertEqual([0, -1, .nan, .infinity, 16].map { ProcessGraphPlot.top(.fixed($0), peak: 3) }, [1, 1, 1, 1, 16])
    }

    func testTheGridMovesWithTheSamples() {
        XCTAssertEqual(plot([0.5], newest: 20).columns, [99, 79, 59, 39, 19])
        XCTAssertEqual(plot([0.5], newest: 21).columns, [97, 77, 57, 37, 17])
        XCTAssertEqual(plot([0.5], newest: 30).columns, plot([0.5], newest: 20).columns)
        XCTAssertEqual(plot([0.5]).rows, [26, 51, 76])
        XCTAssertEqual(plot([0.5], height: 25).rows.count, 1)
        XCTAssertEqual(plot([0.5], height: 12).rows.count, 0)
    }

    func testLabelsStayInsideAndOffTheCornerText() {
        let size = CGSize(width: 50, height: 16), bounds = CGSize(width: 300, height: 100)
        func label(_ x: CGFloat, _ y: CGFloat, _ corner: CGRect = .null) -> CGRect {
            ProcessGraphPlot.label(size, at: CGPoint(x: x, y: y), in: bounds, under: corner)
        }
        XCTAssertEqual(label(200, 50).origin, CGPoint(x: 145, y: 31))
        XCTAssertEqual(label(20, 50).minX, 25, "right of it at the left edge")
        XCTAssertEqual(label(200, 1).minY, 3)
        XCTAssertEqual(label(70, 1, CGRect(x: 5, y: 5, width: 80, height: 18)).minY, 26)
        func plate(_ x: CGFloat, _ y: CGFloat) -> CGRect { ProcessGraphPlot.plate(size, at: CGPoint(x: x, y: y), in: bounds) }
        XCTAssertEqual(plate(100, 50).origin, CGPoint(x: 110, y: 42))
        XCTAssertEqual(plate(290, 99).origin, CGPoint(x: 230, y: 81))
    }
}

/// Counts what asks for a drawing, and the drawings: a window that is never shown draws no layer by itself.
private final class CountingGraph: ProcessGraphView {
    var asked = 0, draws = 0
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            if newValue { asked += 1 }
            super.needsDisplay = newValue
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        draws += 1
        super.draw(dirtyRect)
    }
}

/// #3123: the view, in a window that is never shown.
@MainActor final class ProcessGraphViewTests: XCTestCase {
    private func data(_ values: [Double?], _ second: [Double?]? = nil, newest: Int? = nil) -> ProcessGraphData {
        ProcessGraphData(title: "CPU", first: .init(name: "System", color: .cpuSystem), second: second == nil ? nil : .init(name: "User", color: .cpuUser),
                         samples: values.enumerated().map { place, value in
                             ProcessGraphSample(time: Date(timeIntervalSince1970: Double(place)), first: value, second: second?[place])
                         }, newest: newest ?? values.count)
    }
    private func stage(_ data: ProcessGraphData, _ style: ProcessGraphView.Style = .large, width: CGFloat = 200, height: CGFloat = 100) -> (NSWindow, CountingGraph) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        content.wantsLayer = true
        window.contentView = content
        let view = CountingGraph(data, style: style)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        content.addSubview(view)
        settle(window)
        return (window, view)
    }
    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
        CATransaction.flush()
    }
    private func press(_ key: Int, _ code: UInt16, _ view: NSView) throws {
        let text = String(UnicodeScalar(UInt32(key)).map(Character.init) ?? " ")
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                                                          windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                                          isARepeat: false, keyCode: code)))
    }

    func testItDrawsOncePerSampleSizeAndTheme() throws {
        let (window, view) = stage(data([0.1, 0.2]))
        func asked(_ change: () -> Void) -> Int {
            let before = view.asked
            change()
            settle(window)
            return view.asked - before
        }
        XCTAssertEqual(asked { view.show(data([0.1, 0.2])) }, 0, "the same again")
        XCTAssertEqual(asked { view.show(data([0.1, 0.2, 0.3])) }, 1)
        XCTAssertEqual(asked { view.look(at: 7) }, 1)
        XCTAssertEqual(asked { view.look(at: 7) }, 0)
        XCTAssertGreaterThanOrEqual(asked { view.setFrameSize(NSSize(width: 220, height: 100)) }, 1)
        XCTAssertEqual(asked { view.set(.pointer(219)) }, 0, "the mark is a view of its own")
        XCTAssertTrue(view.markView.shown != nil)

        let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
        func draws() -> Int {
            let before = view.draws
            page.cacheDisplay(in: page.bounds, to: picture)
            return view.draws - before
        }
        // cacheDisplay may draw a view with an open request twice, so only drawn or not drawn is said here.
        XCTAssertGreaterThan(draws(), 0)
        view.isHidden = true
        view.show(data([0.1, 0.2, 0.3, 0.4]))
        XCTAssertEqual(draws(), 0, "hidden")
        view.isHidden = false
        XCTAssertGreaterThan(draws(), 0, "shown again")
        XCTAssertEqual(view.plot.visible.count, 4)
    }

    func testTheHoverTextNamesTheStackFromTheTop() {
        var data = self.data([0.2, nil], [0.3, 0.1])
        data.samples[0].note = "compiler 40.0%"
        let time = ProcessGraphData.clock.string(from: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(data.lines(0).map(\.text), ["CPU 50.0%", "User 30.0%", "System 20.0%", time, "compiler 40.0%"])
        XCTAssertEqual(data.lines(0).map(\.color), [nil, .cpuUser, .cpuSystem, nil, nil])
        XCTAssertEqual(data.lines(1).first?.text, "No reading")
        XCTAssertEqual(data.lines(2), [])
        let (_, view) = stage(data, .small)
        XCTAssertEqual(view.view(view, stringForToolTip: 0, point: NSPoint(x: 197, y: 5), userData: nil).components(separatedBy: "\n").first, "CPU 50.0%")
        XCTAssertEqual(view.view(view, stringForToolTip: 0, point: NSPoint(x: 5, y: 5), userData: nil), "")
        view.set(.pointer(197))
        XCTAssertEqual(view.markView.shown?.lines, [], "a small one has no room for text")
        XCTAssertTrue(view.markView.shown?.point != nil)
    }

    func testThePointerStaysAndTheKeyboardGoesWithItsSample() throws {
        let (window, view) = stage(data([0.1, 0.2, 0.3]))
        view.set(.pointer(199))
        XCTAssertEqual(view.marked, 2)
        view.show(data([0.1, 0.2, 0.3, 0.4]))
        XCTAssertEqual(view.marked, 3, "the newest is under the pointer now")
        view.set(nil)
        XCTAssertTrue(window.makeFirstResponder(view))
        try press(NSLeftArrowFunctionKey, 123, view)
        XCTAssertEqual(view.marked, 3, "first the newest")
        try press(NSLeftArrowFunctionKey, 123, view)
        XCTAssertEqual(view.marked, 2)
        view.show(data([0.1, 0.2, 0.3, 0.4, 0.5]))
        XCTAssertEqual(view.marked, 2)
        view.show(data([0.2, 0.3, 0.4, 0.5, 0.6], newest: 6))   // a full history drops its oldest
        XCTAssertEqual(view.marked, 1)
        try press(NSRightArrowFunctionKey, 124, view)
        XCTAssertEqual(view.marked, 2)
        for _ in 0..<9 { try press(NSRightArrowFunctionKey, 124, view) }
        XCTAssertEqual(view.marked, 4, "it stops at the edge")
        try press(NSHomeFunctionKey, 115, view)
        XCTAssertEqual(view.marked, 0)
        view.show(data([0.3, 0.4, 0.5, 0.6, 0.7], newest: 7))
        XCTAssertTrue(view.marked == nil, "its sample is gone")
        XCTAssertTrue(view.markView.shown == nil)
        try press(NSEndFunctionKey, 119, view)
        XCTAssertEqual(view.marked, 4)
        try press(27, 53, view)
        XCTAssertTrue(view.mark == nil)
        try press(NSLeftArrowFunctionKey, 123, view)
        window.makeFirstResponder(nil)
        XCTAssertTrue(view.mark == nil, "the mark goes with the focus")
    }

    func testVoiceOverReadsTheLastValueAndTheRange() throws {
        let (_, view) = stage(data([0.1, 0.8, 0.2]))
        func time(_ second: Double) -> String { ProcessGraphData.clock.string(from: Date(timeIntervalSince1970: second)) }
        XCTAssertEqual(view.accessibilityLabel(), "CPU")
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityValue() as? String, "System 20.0%, \(time(2)), lowest 10.0%, highest 80.0% since \(time(0))")
        try press(NSLeftArrowFunctionKey, 123, view)
        try press(NSLeftArrowFunctionKey, 123, view)
        XCTAssertEqual(view.accessibilityValue() as? String, "System 80.0%, \(time(1))")
        XCTAssertEqual(stage(data([])).1.accessibilityValue() as? String, "No reading yet")
        XCTAssertFalse(stage(data([0.1]), .small).1.acceptsFirstResponder)
    }

    func testAGapHasNoInk() throws {
        let (_, view) = stage(data([0.9, 0.9, 0.9, nil, nil, nil, nil, nil, 0.9, 0.9, 0.9]), .small, width: 22, height: 20)
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 22, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: picture)
        func ink(_ x: Int) -> CGFloat { (0..<20).map { picture.colorAt(x: x, y: $0)?.alphaComponent ?? 0 }.max() ?? 0 }
        XCTAssertGreaterThan(ink(2), 0.2)
        XCTAssertGreaterThan(ink(20), 0.2)
        XCTAssertEqual(ink(11), 0, accuracy: 0.01)
    }

    func testEveryColourReadsOnEveryTheme() throws {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let themes = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        XCTAssertGreaterThan(themes.count, 10)
        for theme in themes {
            ThemeRuntime.palette = .resolve(try ThemeSpec.decode(Data(contentsOf: theme.appendingPathComponent("theme.json"))))
            for color in ProcessGraphColor.allCases {
                XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: color.color), Neon.card), 3, "\(theme.lastPathComponent) \(color)")
            }
        }
        var pale = ThemePalette.default
        pale.magenta = pale.card   // a custom theme may do that
        ThemeRuntime.palette = pale
        XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: ProcessGraphColor.swap.color), Neon.cardHi), 3)
    }

    func testTheSwiftUIViewShowsItsData() throws {
        let host = NSHostingView(rootView: ProcessGraph(data: data([0.1, 0.2])))
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        settle(window)
        func find(_ view: NSView) -> ProcessGraphView? {
            if let graph = view as? ProcessGraphView { return graph }
            for child in view.subviews { if let graph = find(child) { return graph } }
            return nil
        }
        let view = try XCTUnwrap(find(host))
        XCTAssertEqual(view.data.samples.count, 2)
        XCTAssertEqual(view.bounds.size, host.bounds.size)
        host.rootView = ProcessGraph(data: data([0.1, 0.2, 0.3]))
        settle(window)
        XCTAssertEqual(view.data.samples.count, 3, "the same view, new data")
    }

    /// Printed, with a limit only a mistake reaches: a debug build on a shared machine.
    func testTheCostOfADraw() throws {
        func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
        func wave(_ shift: Int) -> ProcessGraphData {
            let values = (0..<512).map { Double(($0 * 37 + shift * 11) % 50) / 100 }
            return data(values, values, newest: shift)
        }
        func median(_ views: [ProcessGraphView]) throws -> Double {
            let size = try XCTUnwrap(views.first).bounds.size
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = size
            let times = (1...21).map { round -> Double in
                let next = wave(round), start = now()
                for view in views {
                    view.show(next)
                    view.cacheDisplay(in: view.bounds, to: picture)
                }
                return now() - start
            }
            return times.sorted()[10]
        }
        let large = ProcessGraphView(wave(0), style: .large)
        large.frame = NSRect(x: 0, y: 0, width: 1_200, height: 200)
        let small = (0..<100).map { _ in
            let view = ProcessGraphView(wave(0), style: .small)
            view.frame = NSRect(x: 0, y: 0, width: 80, height: 18)
            return view
        }
        let one = try median([large]), hundred = try median(small)
        print("GRAPH 1200x200, 512 samples, two series: \(one) ms; 100 of 80x18: \(hundred) ms (medians of 21)")
        XCTAssertLessThan(one, 500)
        XCTAssertLessThan(hundred, 2_000)
    }
}
