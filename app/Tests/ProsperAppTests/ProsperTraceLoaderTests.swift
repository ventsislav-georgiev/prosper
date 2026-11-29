import AppKit
import Combine
import XCTest
@testable import ProsperApp

/// #2143: the Vulcan-hand trace loader. Offscreen only: a never-shown borderless window, bare layers, a private
/// NotificationCenter for the Reduce Motion change, a private subject for the theme generation.
@MainActor
final class ProsperTraceLoaderTests: XCTestCase {
    private func loader(_ side: CGFloat = 48, reduce: Bool = false, center: NotificationCenter = NotificationCenter(),
                        generation: PassthroughSubject<Int, Never> = PassthroughSubject()) -> ProsperTraceLoaderView {
        ProsperTraceLoaderView(frame: NSRect(x: 0, y: 0, width: side, height: side), reduceMotion: { reduce },
                               center: center, generation: generation.eraseToAnyPublisher())
    }

    /// Never ordered front, never key: only gives the view a window.
    private func offscreenWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 120), styleMask: [.borderless],
                         backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        return w
    }

    private func elements(_ p: CGPath) -> (moves: Int, curves: Int, closes: Int, other: Int) {
        var r = (moves: 0, curves: 0, closes: 0, other: 0)
        p.applyWithBlock { e in
            switch e.pointee.type {
            case .moveToPoint: r.moves += 1
            case .addCurveToPoint: r.curves += 1
            case .closeSubpath: r.closes += 1
            default: r.other += 1
            }
        }
        return r
    }

    func testOutlineIsOneClosedSubpathWithBoundedElementCount() {
        let e = elements(VulcanOutline.path(in: CGRect(x: 0, y: 0, width: 100, height: 100)))
        XCTAssertEqual(e.moves, 1, "several subpaths make the lit segment jump")
        XCTAssertEqual(e.closes, 1)
        XCTAssertEqual(e.other, 0)
        XCTAssertTrue((20..<100).contains(e.curves), "\(e.curves) cubics")
        XCTAssertEqual(VulcanOutline.cubics.count % 6, 0)
        // the last cubic ends where the path starts: the close adds no visible line
        XCTAssertEqual(VulcanOutline.cubics.suffix(2).first ?? -1, VulcanOutline.start.x, accuracy: 1e-9)
        XCTAssertEqual(VulcanOutline.cubics.last ?? -1, VulcanOutline.start.y, accuracy: 1e-9)
        let doubled = elements(VulcanOutline.path(in: CGRect(x: 0, y: 0, width: 100, height: 100), laps: 2))
        XCTAssertEqual(doubled.moves, 1, "the track is one subpath too")
        XCTAssertEqual(doubled.curves, 2 * e.curves)
    }

    /// Alpha >= 128 of what `draw` paints into a w x h alpha bitmap, rows top-down.
    private func alphaMask(_ w: Int, _ h: Int, draw: (CGContext) -> Void) throws -> [Bool] {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
        draw(ctx)
        let data = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<(w * h)).map { data[$0] >= 128 }
    }

    func testFilledOutlineMatchesTheIconHandMask() throws {
        let png = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/MenuBarIcon.png")
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(png as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let w = image.width, h = image.height
        // the hand's box in the PNG (the generator fits this box, longer side = 1, centred)
        let full = try alphaMask(w, h) { $0.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        var minX = w, maxX = -1, minY = h, maxY = -1
        for i in full.indices where full[i] {
            let x = i % w, y = i / w
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
        XCTAssertTrue(maxX > minX && maxY > minY, "the PNG has a hand")
        let bw = CGFloat(maxX - minX + 1), bh = CGFloat(maxY - minY + 1)
        let n = 256, s = CGFloat(n) / max(bw, bh)
        // image pixel (x, row) lands at (ox + x*s, oyTop + row*s) counted from the top-left of the n x n square
        let ox = (CGFloat(n) - bw * s) / 2 - CGFloat(minX) * s
        let oyTop = (CGFloat(n) - bh * s) / 2 - CGFloat(minY) * s
        let mask = try alphaMask(n, n) { ctx in
            ctx.draw(image, in: CGRect(x: ox, y: CGFloat(n) - oyTop - CGFloat(h) * s, width: CGFloat(w) * s, height: CGFloat(h) * s))
        }
        let fill = try alphaMask(n, n) { ctx in
            ctx.addPath(VulcanOutline.path(in: CGRect(x: 0, y: 0, width: n, height: n))); ctx.fillPath()
        }
        let inter = zip(mask, fill).filter { $0 && $1 }.count, union = zip(mask, fill).filter { $0 || $1 }.count
        let iou = Double(inter) / Double(max(union, 1))
        XCTAssertGreaterThanOrEqual(iou, 0.9, "IoU \(iou) of the filled outline and the icon's hand mask")
    }

    func testLitLayerLapsTheDoubledTrackInOnePointSixSecondsLinearForever() throws {
        let v = loader(), win = offscreenWindow()
        win.contentView?.addSubview(v)
        let group = try XCTUnwrap(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) as? CAAnimationGroup)
        XCTAssertEqual(group.duration, 1.6, accuracy: 1e-9)
        XCTAssertEqual(group.repeatCount, .infinity)
        var c1: [Float] = [0, 0], c2: [Float] = [0, 0]
        group.timingFunction?.getControlPoint(at: 1, values: &c1)
        group.timingFunction?.getControlPoint(at: 2, values: &c2)
        XCTAssertEqual(c1 + c2, [0, 0, 1, 1], "linear")
        let parts = (group.animations ?? []).compactMap { $0 as? CABasicAnimation }
        let tail = try XCTUnwrap(parts.first { $0.keyPath == "strokeStart" })
        let head = try XCTUnwrap(parts.first { $0.keyPath == "strokeEnd" })
        let (t0, t1) = ((tail.fromValue as? CGFloat) ?? -1, (tail.toValue as? CGFloat) ?? -1)
        let (h0, h1) = ((head.fromValue as? CGFloat) ?? -1, (head.toValue as? CGFloat) ?? -1)
        XCTAssertEqual(t1 - t0, 0.5, accuracy: 1e-9, "one lap of the doubled track")
        XCTAssertEqual(h0 - t0, 0.14, accuracy: 1e-9, "28% of one lap = 0.14 of the doubled track")
        XCTAssertEqual(h1 - t1, 0.14, accuracy: 1e-9, "fixed length: no draw-then-erase")
        XCTAssertFalse(v.litLayer.isHidden)
        XCTAssertEqual(v.litLayer.lineCap, .round)
        let track = elements(try XCTUnwrap(v.litLayer.path)), lap = elements(try XCTUnwrap(v.outlineLayer.path))
        XCTAssertEqual(track.moves, 1)
        XCTAssertEqual(track.curves, 2 * lap.curves, "the lit track is the outline twice, end to end")
        XCTAssertEqual(try XCTUnwrap(v.outlineLayer.strokeColor?.alpha), 0.32, accuracy: 1e-6, "the dim outline")
    }

    func testLineWidthScalesWithTheSide() {
        let small = loader(24), big = loader(96)
        XCTAssertEqual(big.litLayer.lineWidth, 4 * small.litLayer.lineWidth, accuracy: 1e-6)
        XCTAssertEqual(big.outlineLayer.lineWidth, big.litLayer.lineWidth)
        let box = big.outlineLayer.path?.boundingBoxOfPath ?? .zero
        XCTAssertTrue(box.width > 60 && box.height > 60, "the outline fills the view: \(box)")
    }

    func testReduceMotionGivesNoStrokeAnimationButAPulseAtFullInk() throws {
        let v = loader(reduce: true), win = offscreenWindow()
        win.contentView?.addSubview(v)
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) == nil)
        XCTAssertTrue(v.litLayer.animationKeys()?.isEmpty ?? true)
        XCTAssertTrue(v.litLayer.isHidden)
        XCTAssertTrue(v.outlineLayer.animation(forKey: ProsperTraceLoaderView.pulseKey) != nil)
        XCTAssertEqual(try XCTUnwrap(v.outlineLayer.strokeColor?.alpha), 1, accuracy: 1e-6)
    }

    func testReduceMotionChangeNotificationRestartsTheLoader() {
        var reduce = false
        let center = NotificationCenter()
        let v = ProsperTraceLoaderView(frame: NSRect(x: 0, y: 0, width: 48, height: 48), reduceMotion: { reduce },
                                       center: center, generation: Empty().eraseToAnyPublisher())
        let win = offscreenWindow()
        win.contentView?.addSubview(v)
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) != nil)
        reduce = true
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        let deadline = Date().addingTimeInterval(5)   // the change is delivered through DispatchQueue.main
        while v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) != nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        // CI 46247687580 drew no pulse here: restart() bails without a window, so say which precondition went
        XCTAssertTrue(v.window === win, "the loader is still in its window")
        XCTAssertFalse(v.isHiddenOrHasHiddenAncestor, "and shown")
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) == nil)
        XCTAssertTrue(v.outlineLayer.animation(forKey: ProsperTraceLoaderView.pulseKey) != nil)
        withExtendedLifetime(win) {}
    }

    func testAnimationStopsOffWindowOrHiddenAndIsReAddedOnReentry() {
        let v = loader(), win = offscreenWindow()
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) == nil, "no window: not running")
        win.contentView?.addSubview(v)
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) != nil)
        v.removeFromSuperview()
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) == nil, "removed: stopped")
        win.contentView?.addSubview(v)
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) != nil, "re-entry re-adds it")
        v.isHidden = true
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) == nil, "hidden: stopped")
        v.isHidden = false
        XCTAssertTrue(v.litLayer.animation(forKey: ProsperTraceLoaderView.traceKey) != nil)
    }

    private func rgba(_ c: CGColor?) -> [CGFloat] {
        guard let c, let s = c.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)
        else { return [] }
        return (s.components ?? []).map { ($0 * 1000).rounded() / 1000 }
    }

    func testInkFollowsAThemeChange() {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let gen = PassthroughSubject<Int, Never>()
        let v = loader(generation: gen)
        let dark = rgba(v.litLayer.strokeColor)
        XCTAssertEqual(dark, rgba(NSColor(Neon.blue).cgColor))
        ThemeRuntime.palette = AgentWindowD1Tests.lightPalette
        gen.send(1)
        let light = rgba(v.litLayer.strokeColor)
        XCTAssertNotEqual(light, dark, "re-inked on the generation bump")
        XCTAssertEqual(light, rgba(NSColor(Neon.blue).cgColor))
        XCTAssertEqual(rgba(v.outlineLayer.strokeColor).last ?? 0, 0.32, accuracy: 0.001)
    }

    func testAccessibilityIsOneLoadingElement() {
        let v = loader()
        XCTAssertTrue(v.isAccessibilityElement())
        XCTAssertEqual(v.accessibilityLabel(), "Loading")
        XCTAssertEqual(v.accessibilityRole(), .progressIndicator)
    }

    /// Renders 24/48/96 pt, light and dark, the segment at three phases (model values; the render server is not
    /// involved), at 2x. Asserts lit ink in each; writes PNGs when PROSPER_2143_RENDER names a folder.
    func testRendersAtThreeSizesBothAppearancesThreePhases() throws {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let out = ProcessInfo.processInfo.environment["PROSPER_2143_RENDER"].map { URL(fileURLWithPath: $0) }
        for dark in [true, false] {
            ThemeRuntime.palette = dark ? saved : AgentWindowD1Tests.lightPalette
            for side: CGFloat in [24, 48, 96] {
                for (i, phase) in [0.0, 1.0 / 3, 2.0 / 3].enumerated() {
                    let v = loader(side)
                    v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    v.reink()
                    v.litLayer.strokeStart = phase * 0.5
                    v.litLayer.strokeEnd = phase * 0.5 + 0.14
                    let px = Int(side * 2)
                    let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                        bytesPerRow: 0, bitsPerPixel: 0))
                    let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
                    ctx.setFillColor(NSColor(Neon.bgTop).cgColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: px, height: px))
                    ctx.scaleBy(x: 2, y: 2)
                    try XCTUnwrap(v.layer).render(in: ctx)
                    let bg = rep.colorAt(x: 0, y: 0)
                    var inked = 0
                    for y in stride(from: 0, to: px, by: 1) { for x in stride(from: 0, to: px, by: 1)
                        where rep.colorAt(x: x, y: y) != bg { inked += 1 } }
                    XCTAssertGreaterThan(inked, px, "\(side) pt \(dark ? "dark" : "light") phase \(i): drawn")
                    if let out {
                        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                        try png.write(to: out.appendingPathComponent("loader-\(Int(side))pt-\(dark ? "dark" : "light")-phase\(i).png"))
                    }
                }
            }
        }
    }
}
