import AppKit
import SwiftUI
import XCTest

@testable import ProsperApp
@testable import StatsCore

/// A window that is never shown and says how many pixels a point has, so one run proves Retina and CI's displays.
final class StatsItemWindow: NSWindow {
    private let pixels: CGFloat
    init(_ view: NSView, pixels: CGFloat) {
        self.pixels = pixels
        super.init(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        contentView = view
    }
    override var backingScaleFactor: CGFloat { pixels }
}

/// Counts how often it is asked to draw again.
private final class CountedItemView: StatsItemView {
    private(set) var asked = 0
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            if newValue { asked += 1 }
            super.needsDisplay = newValue
        }
    }
}

/// #3153: what a menu bar item draws and how much one tick makes it do, counted, not timed.
@MainActor
final class StatsTickWorkTests: XCTestCase {
    private func sample(cpu: Double = 0.07, history: [Double] = [0.05, 0.09, 0.07], charge: Double = 0.5, charging: Bool = false,
                        up: Double = 10, down: Double = 2_000) -> StatsSnapshot {
        var s = StatsSnapshot()
        s.cpu = CPUSample(total: cpu, performance: 0, efficiency: 0, system: 0, user: cpu, idle: 1 - cpu, perCore: [])
        s.memory = MemorySample(total: 1000, used: 550, app: 550, wired: 0, compressed: 0, free: 450, pressure: 0.55, swapUsed: 0)
        s.network = NetworkSample(uploadBytesPerSec: up, downloadBytesPerSec: down, totalUploaded: 0, totalDownloaded: 0)
        s.battery = BatterySample(charge: charge, isCharging: charging, isPluggedIn: charging, timeToEmpty: 10, timeToFull: -1, cycleCount: 1,
                                  health: 0.9, powerWatts: -5, temperature: 30)
        s.histories = ["cpu": history, "memory": [0.55, 0.55, 0.55]]
        return s
    }

    private func style(_ m: StatsModule, _ change: (inout ModuleWidgetConfig) -> Void) -> StatsWidgetStyle {
        var st = StatsWidgetStyle.default, cfg = st.config(m)
        change(&cfg)
        st.modules[m.rawValue] = cfg
        return st
    }

    /// An item in a window of its own, as wide as it asks for; the caller closes the window.
    private func item(_ m: StatsModule, _ s: StatsSnapshot, style: StatsWidgetStyle = .default, pixels: CGFloat = 2) -> (view: CountedItemView, window: NSWindow) {
        let view = CountedItemView(m), window = StatsItemWindow(view, pixels: pixels)
        let wide = view.take(s, style: style, length: 0) ?? 0
        view.frame = NSRect(x: 0, y: 0, width: wide, height: view.plan()?.size.height ?? 0)
        return (view, window)
    }

    private func picture(_ view: StatsItemView, pixels: CGFloat, _ look: NSAppearance.Name = .darkAqua) throws -> NSBitmapImageRep {
        view.appearance = NSAppearance(named: look)
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((view.bounds.width * pixels).rounded(.up)),
                                                 pixelsHigh: Int((view.bounds.height * pixels).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// The colours with any ink in `box` (points), and where the ink is.
    private func ink(_ rep: NSBitmapImageRep, in box: CGRect? = nil) -> (colors: [NSColor], area: CGRect) {
        let k = CGFloat(rep.pixelsWide) / max(1, rep.size.width)
        var out: [NSColor] = [], area = CGRect.null
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                let r = CGRect(x: CGFloat(x) / k, y: CGFloat(y) / k, width: 1 / k, height: 1 / k)
                if let box, !box.contains(CGPoint(x: r.midX, y: r.midY)) { continue }
                guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.1 else { continue }
                out.append(c)
                area = area.union(r)
            }
        }
        return (out, area)
    }

    // MARK: Work

    func testNothingNewIsNeitherMeasuredNorDrawn() throws {
        for m in [StatsModule.cpu, .memory, .network, .battery] {
            let (view, window) = item(m, sample())
            defer { window.close() }
            _ = try picture(view, pixels: 2)
            let measured = view.measured, asked = view.asked
            XCTAssertNil(view.take(sample(), style: .default, length: view.frame.width))
            XCTAssertNil(view.take(sample(cpu: 0.0701, history: [0.0501, 0.0901, 0.0701], down: 2_010), style: .default, length: view.frame.width),
                         "other raw values, the same text and line")
            XCTAssertEqual(view.asked, asked, "\(m)")
            _ = view.plan()
            XCTAssertEqual(view.measured, measured, "\(m)")
        }
    }

    func testOneChangedNumberDrawsItsOwnItemOnly() {
        func drawn(_ next: StatsSnapshot) -> Set<StatsModule> {
            Set([StatsModule.cpu, .memory, .network, .battery].filter { m in
                let (view, window) = item(m, sample())
                defer { window.close() }
                let asked = view.asked
                _ = view.take(next, style: .default, length: view.frame.width)
                return view.asked > asked
            })
        }
        XCTAssertEqual(drawn(sample(cpu: 0.09)), [.cpu])
        XCTAssertEqual(drawn(sample(history: [0.05, 0.09, 0.12])), [.cpu], "the line moved")
        XCTAssertEqual(drawn(sample(charge: 0.49)), [.battery])
        XCTAssertEqual(drawn(sample(charging: true)), [.battery])
        XCTAssertEqual(drawn(sample(down: 9_000)), [.network])
    }

    /// A copy for an appearance lays nothing out: the plan is made once per change.
    func testCopiesMeasureNothing() throws {
        let (view, window) = item(.cpu, sample())
        defer { window.close() }
        let drawn = view.drawn
        for look in [NSAppearance.Name.aqua, .darkAqua, .aqua, .darkAqua] {
            _ = try picture(view, pixels: 2, look)
            view.layoutSubtreeIfNeeded()
        }
        XCTAssertGreaterThanOrEqual(view.drawn, drawn + 4)
        XCTAssertEqual(view.measured, 1)
        XCTAssertTrue(view.subviews.isEmpty && view.constraints.isEmpty)
    }

    /// The item is hosted by no SwiftUI view, whose layout was the cost.
    func testTheControllerHostsNoSwiftUIView() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/SystemStats/StatsController.swift"), encoding: .utf8)
        XCTAssertFalse(text.contains("NSHostingView"))
        XCTAssertTrue(text.contains("button.addSubview(view)"))
    }

    // MARK: Width

    /// Round one measured the text before: after EACH change the length holds what is drawn now.
    func testTheLengthIsOfTheTextShownNow() throws {
        let label = style(.cpu) { $0.showLabel = false }, unit = style(.cpu) { $0.showUnit = false }, bare = style(.cpu) { $0.mode = .textOnly; $0.showLabel = false }
        let steps: [(StatsModule, [(StatsSnapshot, StatsWidgetStyle)])] = [
            (.cpu, [(sample(cpu: 0.09), bare), (sample(cpu: 0.10), bare), (sample(cpu: 1), bare), (sample(cpu: 12.34), bare), (sample(cpu: 0.09), .default)]),
            (.cpu, [(sample(cpu: 0.09), unit), (sample(cpu: 0.10), .default), (sample(cpu: 0.10), label), (sample(cpu: 0.10), unit)]),
            (.network, [(sample(), .default), (sample(down: 99_900_000), .default), (sample(down: 100_000_000), .default),
                        (sample(up: 999_900_000, down: 2_000), .default), (sample(), .default)]),
        ]
        for pixels in [1, 2] as [CGFloat] {
            for (m, all) in steps {
                let view = StatsItemView(m), window = StatsItemWindow(view, pixels: pixels)
                defer { window.close() }
                var length: CGFloat = 0
                for (n, (s, st)) in all.enumerated() {
                    length = view.take(s, style: st, length: length) ?? length
                    let now = StatsItemPlan(StatsItemFace(m, s, style: st), pixels: pixels, mirrored: false)
                    XCTAssertEqual(length, now.size.width, accuracy: 0.5, "\(m) step \(n)")
                    for p in try XCTUnwrap(view.plan()).pieces {
                        XCTAssertTrue(p.frame.minX >= 2.9 && p.frame.maxX <= length - 2.4, "\(m) step \(n): \(p.frame) in \(length)")
                    }
                }
            }
        }
        let wide = item(.network, sample(down: 100_000_000)), usual = item(.network, sample(down: 99_900_000))
        defer { wide.window.close(); usual.window.close() }
        XCTAssertGreaterThan(wide.view.frame.width, usual.view.frame.width)
    }

    /// The widths of the SwiftUI item this one replaced, measured beside it; the same in en_US and de_DE.
    func testTheWidthsAreThoseOfTheSwiftUIItem() {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        ThemeRuntime.scale = 1
        for pixels in [1, 2] as [CGFloat] {
            func width(_ m: StatsModule, _ mode: StatsDisplayMode, label: Bool) -> CGFloat {
                let st = style(m) { $0.mode = mode; $0.showLabel = label }
                return StatsItemPlan(StatsItemFace(m, sample(), style: st), pixels: pixels, mirrored: false).size.width
            }
            let wide: [(StatsModule, text: CGFloat, bare: CGFloat, graph: CGFloat, both: CGFloat)] = pixels == 1
                ? [(.cpu, 39, 39, 30, 67), (.memory, 39, 39, 30, 67), (.disk, 39, 39, 30, 67), (.gpu, 39, 39, 30, 67),
                   (.power, 44, 44, 30, 72), (.sensors, 35, 34, 6, 35), (.network, 62, 62, 62, 62)]
                : [(.cpu, 38.5, 38.5, 30, 66.5), (.memory, 38.5, 38.5, 30, 66.5), (.disk, 38.5, 38.5, 30, 66.5), (.gpu, 38.5, 38.5, 30, 66.5),
                   (.power, 43.5, 43.5, 30, 71.5), (.sensors, 34.5, 34, 6, 34.5), (.network, 61.5, 61.5, 61.5, 61.5)]
            for w in wide {
                XCTAssertEqual(width(w.0, .textOnly, label: true), w.text, accuracy: 0.5, "\(w.0) text at \(pixels)")
                XCTAssertEqual(width(w.0, .textOnly, label: false), w.bare, accuracy: 0.5, "\(w.0) bare at \(pixels)")
                XCTAssertEqual(width(w.0, .graph, label: true), w.graph, accuracy: 0.5, "\(w.0) graph at \(pixels)")
                XCTAssertEqual(width(w.0, .both, label: true), w.both, accuracy: 0.5, "\(w.0) both at \(pixels)")
            }
            let bar = StatsItemFace(.battery, sample(), style: .default).height   // 30 with a bar of 22 points
            XCTAssertEqual(width(.battery, .both, label: true), max(11, bar - 11) * 1.9 + 9, accuracy: 0.5)
        }
    }

    func testAThemeScaleChangedWhileItRuns() {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        ThemeRuntime.scale = 1
        let (view, window) = item(.cpu, sample())
        defer { window.close() }
        ThemeRuntime.scale = 1.25
        let length = view.take(sample(), style: .default, length: view.frame.width)
        XCTAssertEqual(length ?? 0, view.frame.width + (24 + 4 + 6) * 0.25, accuracy: 0.51, "graph, gap and padding grow, the text does not")
    }

    // MARK: Drawing

    func testTheValueAndTheLabelAreDrawn() throws {
        for pixels in [1, 2] as [CGFloat] {
            let st = style(.cpu) { $0.mode = .textOnly }
            let (view, window) = item(.cpu, sample(cpu: 0.11), style: st, pixels: pixels)
            defer { window.close() }
            let boxes = try XCTUnwrap(view.plan()).pieces.map(\.frame)
            let label = try XCTUnwrap(boxes.first), value = try XCTUnwrap(boxes.last)
            let first = try picture(view, pixels: pixels), dark = ink(first, in: label).colors
            let light = ink(try picture(view, pixels: pixels, .aqua), in: label).colors
            XCTAssertGreaterThan(dark.map(\.brightnessComponent).max() ?? 0, 0.9, "a light label in the dark, at \(pixels)")
            XCTAssertLessThan(light.map(\.brightnessComponent).min() ?? 1, 0.1, "a dark one in the light, at \(pixels)")
            let green = ink(first, in: value.insetBy(dx: 0, dy: 2)).colors
            XCTAssertTrue(green.contains { $0.greenComponent > $0.redComponent + 0.2 && $0.alphaComponent > 0.6 }, "the ramp's colour")
            _ = view.take(sample(cpu: 0.88), style: st, length: view.frame.width)
            let second = try picture(view, pixels: pixels), red = ink(second, in: value.insetBy(dx: 0, dy: 2)).colors
            XCTAssertGreaterThan(red.count, green.count, "88% has more ink than 11%")
            XCTAssertTrue(red.contains { $0.redComponent > $0.greenComponent + 0.2 && $0.alphaComponent > 0.6 }, "hot")
        }
    }

    func testTheBatteryFillsAndShowsItsBolt() throws {
        for pixels in [1, 2] as [CGFloat] {
            func whiteAndGreen(_ s: StatsSnapshot) throws -> (white: Int, green: Int) {
                let (view, window) = item(.battery, s, pixels: pixels)
                defer { window.close() }
                let all = ink(try picture(view, pixels: pixels, .aqua)).colors
                return (all.filter { $0.redComponent > 0.7 && $0.blueComponent > 0.7 && $0.alphaComponent > 0.9 }.count,
                        all.filter { $0.greenComponent > $0.redComponent + 0.2 && $0.alphaComponent > 0.9 }.count)
            }
            let full = try whiteAndGreen(sample(charge: 1)), most = try whiteAndGreen(sample(charge: 0.6)), bolt = try whiteAndGreen(sample(charge: 1, charging: true))
            XCTAssertGreaterThan(full.green, most.green)
            XCTAssertEqual(full.white, 0)
            XCTAssertGreaterThan(bolt.white, 0)
        }
    }

    func testOddSeries() throws {
        XCTAssertEqual(StatsLine([0, 0.5, 1, 2, -1, .nan, .infinity], normalizeToMax: false).levels, [0, 128, 255, 255, 0, 0, 255])
        XCTAssertEqual(StatsLine([1, 2, .nan, 4], normalizeToMax: true).levels, [64, 128, 0, 255])
        XCTAssertEqual(StatsLine([], normalizeToMax: true).levels, [])
        let graph = style(.cpu) { $0.mode = .graph }
        for (history, any) in [([], false), ([0.5], false), ([.nan, .nan], true), ([0.2, .infinity], true)] as [([Double], Bool)] {
            let (view, window) = item(.cpu, sample(history: history), style: graph)
            defer { window.close() }
            XCTAssertEqual(!ink(try picture(view, pixels: 2)).colors.isEmpty, any, "\(history)")
            XCTAssertEqual(view.frame.width, 30 * ThemeRuntime.scale, accuracy: 0.01)
        }
        let (view, window) = item(.battery, sample(charge: .nan))
        defer { window.close() }
        XCTAssertNil(view.take(sample(charge: .nan), style: .default, length: view.frame.width))
        XCTAssertFalse(ink(try picture(view, pixels: 2)).colors.isEmpty)
    }

    /// Where SwiftUI had the base lines, in a bar of 22 points: 8 and 19, 15 for a value alone, 10 and 19 for the rates.
    func testTheBaseLinesStand() {
        func lines(_ m: StatsModule, label: Bool, _ pixels: CGFloat) -> [CGFloat] {
            let face = StatsItemFace(m, sample(), style: style(m) { $0.mode = .textOnly; $0.showLabel = label })
            return StatsItemPlan(face, pixels: pixels, mirrored: false).pieces.compactMap { p in
                guard case .text(_, let ascent) = p.shape else { return nil }
                return p.frame.minY + ascent - (face.height - 22) / 2
            }
        }
        for pixels in [1, 2] as [CGFloat] {
            for (got, want) in [(lines(.cpu, label: true, pixels), [8, 19]), (lines(.cpu, label: false, pixels), [15]),
                                (lines(.network, label: true, pixels), [10, 10, 19, 19])] as [([CGFloat], [CGFloat])] {
                XCTAssertEqual(got.count, want.count)
                for (a, b) in zip(got, want) { XCTAssertEqual(a, b, accuracy: 0.51, "at \(pixels)") }
            }
        }
    }

    /// A spike to the top is cut at the graph's box, two and a half points of the bar stay free above it.
    func testTheGraphEndsAtItsBox() throws {
        let (view, window) = item(.cpu, sample(history: [0, 1, 0, 1, 0]), style: style(.cpu) { $0.mode = .graph })
        defer { window.close() }
        let box = try XCTUnwrap(view.plan()?.pieces.first).frame, area = ink(try picture(view, pixels: 2)).area
        XCTAssertGreaterThan(area.height, box.height - 1)
        XCTAssertTrue(box.insetBy(dx: -0.01, dy: -0.01).contains(area), "\(area) in \(box)")
    }

    func testRightToLeftTurnsTheOrder() {
        func plan(_ mirrored: Bool) -> StatsItemPlan { StatsItemPlan(StatsItemFace(.cpu, sample(), style: .default), pixels: 2, mirrored: mirrored) }
        let left = plan(false), right = plan(true)
        XCTAssertEqual(left.size, right.size)
        XCTAssertLessThan(left.pieces.first?.frame.minX ?? 99, left.pieces.last?.frame.minX ?? 0, "the graph, then the value")
        XCTAssertGreaterThan(right.pieces.first?.frame.minX ?? 0, right.pieces.last?.frame.minX ?? 99)
        if case .fill(let path)? = right.pieces.first?.shape { XCTAssertEqual(path.boundingBox.maxX, right.size.width - 3 * ThemeRuntime.scale, accuracy: 0.1) } else { XCTFail("no graph") }
    }

    // MARK: Button

    func testClicksAndVoiceOver() {
        func said(_ m: StatsModule, _ s: StatsSnapshot) -> [String?] {
            let (view, window) = item(m, s)
            defer { window.close() }
            XCTAssertTrue(view.hitTest(NSPoint(x: view.frame.midX, y: view.frame.midY)) == nil, "the button's click")
            XCTAssertTrue(view.isAccessibilityElement())
            return [view.accessibilityLabel(), view.accessibilityValue() as? String]
        }
        XCTAssertEqual(said(.cpu, sample()), ["CPU", "7%"])
        XCTAssertEqual(said(.network, sample()), ["Network", "Up 10 B/s, down 2 KB/s"])
        XCTAssertEqual(said(.battery, sample(charging: true)), ["Battery", "50%, charging"])
    }
}
