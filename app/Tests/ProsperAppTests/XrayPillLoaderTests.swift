import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2550 (operator 2026-12-13, the count slot's loader read as empty on the selected pill): the loader is a spinning arc in
/// the pill's own text ink at full strength, a digit's size in the "99+" slot. Offscreen only: never-shown ImageRenderer
/// bitmaps and hosting-view sizes; no window, no input.
@MainActor
final class XrayPillLoaderTests: XCTestCase {
    private func scaled(_ s: CGFloat, _ body: () -> Void) {
        let old = ThemeRuntime.scale
        defer { ThemeRuntime.scale = old }
        ThemeRuntime.scale = s
        body()
    }

    /// RGBA pixels (non-premultiplied, 0...1) of the view drawn at 4x, nil when nothing renders.
    private func pixels<V: View>(_ v: V) -> [(r: Double, g: Double, b: Double, a: Double)] {
        let r = ImageRenderer(content: v)
        r.scale = 4
        guard let cg = r.cgImage else { return [] }
        let rep = NSBitmapImageRep(cgImage: cg)
        var out: [(Double, Double, Double, Double)] = []
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                out.append((Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent)))
            }
        }
        return out.map { (r: $0.0, g: $0.1, b: $0.2, a: $0.3) }
    }

    private func slotOnly(loading: Bool, count: String? = nil) -> some View {
        XrayPillText(name: "", count: count, slot: true, loading: loading)
            .font(Neon.font(10.5, weight: .medium))
            .foregroundStyle(Color(red: 1, green: 0, blue: 0))
    }

    func testLoaderIsDrawnWhileLoadingAndNotOnceKnown() {
        scaled(1.0) {
            let drawn = pixels(slotOnly(loading: true)).filter { $0.a > 0.1 }
            XCTAssertTrue(drawn.count > 8, "a visible arc in the slot: \(drawn.count) px")
            XCTAssertEqual(pixels(slotOnly(loading: false)).filter { $0.a > 0.1 }.count, 0, "no count, not loading: blank")
        }
    }

    /// The loader takes the foreground the pill's label gives it (selected: dark on the accent; else the secondary text), at
    /// full strength: the arc's pixels are the inherited red, the strongest fully opaque.
    func testLoaderTakesThePillInkAtFullStrength() {
        scaled(1.0) {
            let drawn = pixels(slotOnly(loading: true)).filter { $0.a > 0.5 }   // edge pixels carry 8-bit rounding
            XCTAssertFalse(drawn.isEmpty)
            XCTAssertTrue(drawn.allSatisfy { $0.r > 0.8 && $0.g < 0.25 && $0.b < 0.25 }, "the inherited ink, not system grey")
            XCTAssertTrue((drawn.map(\.a).max() ?? 0) > 0.95, "no fade: some pixel is fully opaque")
        }
    }

    func testLoaderFitsTheCountSlotAtScale1AndScale15() {
        for s in [CGFloat(1.0), 1.5] {
            scaled(s) {
                let slot = NSHostingView(rootView: Text(verbatim: XrayPillText.template).monospacedDigit()
                    .font(Neon.font(10.5, weight: .medium))).fittingSize
                let side = XrayPillText.loaderSide
                XCTAssertTrue(side > 0)
                XCTAssertTrue(side <= slot.width, "scale \(s): loader \(side) vs slot width \(slot.width)")
                XCTAssertTrue(side <= slot.height, "scale \(s): loader \(side) vs slot height \(slot.height)")
                XCTAssertTrue(side >= slot.height * 0.5, "scale \(s): a digit-sized loader, not a speck")
            }
        }
    }

    func testPillWidthDoesNotMoveWhenLoadingEnds() {
        for s in [CGFloat(1.0), 1.5] {
            scaled(s) {
                func w(_ count: String?, _ loading: Bool) -> CGFloat {
                    NSHostingView(rootView: XrayPillText(name: "Questions", count: count, slot: true, loading: loading)
                        .font(Neon.font(10.5, weight: .medium))).fittingSize.width
                }
                XCTAssertEqual(w(nil, true), w("5", false), accuracy: 0.5)
                XCTAssertEqual(w(nil, true), w("99+", false), accuracy: 0.5)
            }
        }
    }

    /// The spinner on its own (not through the slot) takes the inherited ink at the slot's size.
    func testSpinnerViewTakesTheInheritedInkAtTheSlotSize() {
        scaled(1.0) {
            let side = XrayPillText.loaderSide
            let drawn = pixels(XrayPillSpinner().frame(width: side, height: side)
                .foregroundStyle(Color(red: 0, green: 0, blue: 1))).filter { $0.a > 0.5 }
            XCTAssertTrue(drawn.count > 8, "a visible ring: \(drawn.count) px")
            XCTAssertTrue(drawn.allSatisfy { $0.b > 0.8 && $0.r < 0.25 && $0.g < 0.25 }, "the inherited ink")
        }
    }

    /// The turn cannot strand (review r1): a one-shot repeatForever started by an onAppear @State flip can be dropped by
    /// SwiftUI on a re-host or hide/show, leaving a still ring. Source anchor: XrayPillSpinner turns by a repeating
    /// keyframeAnimator, with no implicit repeatForever, no onAppear and no @State.
    func testSpinnerTurnsByARepeatingKeyframeAnimatorNotAnOnAppearFlip() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/AgentWindow/XrayPanel.swift")
        let src = try String(contentsOf: url, encoding: .utf8)
        guard let start = src.range(of: "struct XrayPillSpinner: View {") else { return XCTFail("XrayPillSpinner not found") }
        let tail = src[start.upperBound...]
        let body = tail.range(of: "\n}\n").map { String(tail[..<$0.lowerBound]) } ?? String(tail)
        XCTAssertTrue(body.contains(".keyframeAnimator(") && body.contains("repeating: true"), "a repeating keyframeAnimator")
        XCTAssertFalse(body.contains(".repeatForever("), "no implicit repeatForever")
        XCTAssertFalse(body.contains(".onAppear"), "no onAppear start")
        XCTAssertFalse(body.contains("@State"), "no @State flip")
    }

    func testFillingRowsAreUnchanged() {
        XCTAssertEqual(XrayPillText.filling(count: nil, loading: true), .loader)
        XCTAssertEqual(XrayPillText.filling(count: "0", loading: true), .count("0"))
        XCTAssertEqual(XrayPillText.filling(count: nil, loading: false), .blank)
    }
}
