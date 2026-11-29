import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2151 (operator 2026-11-29, "visual bug: these icons seem misaligned, different line height"): in every count group the glyph's ink
/// (robot, terminal, PRs, merged, questions) and its digit's ink share a vertical centre within 0.5 px, in the three callers' configurations
/// (pane header: size 11, quiet inks; sidebar row: size 10.5, tinted; island card: size 10.5, tinted, own card), at UI scale 0.85, 1 and 1.15.
/// Offscreen: ImageRenderer at scale 4 over black; no window, no event, no file.
final class AgentCountAlignTests: XCTestCase {
    @MainActor
    private func inkRows(_ v: some View) throws -> (glyph: ClosedRange<Int>, digit: ClosedRange<Int>)? {
        let r = ImageRenderer(content: v.fixedSize().padding(4).background(Color.black))
        r.scale = 4
        let cg = try XCTUnwrap(r.cgImage)
        let rep = NSBitmapImageRep(cgImage: cg)
        var cols = [Int: ClosedRange<Int>]()   // lit column -> its lit rows
        for x in 0..<rep.pixelsWide {
            let lit = (0..<rep.pixelsHigh).filter { y in
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return c.redComponent + c.greenComponent + c.blueComponent > 0.3
            }
            if let a = lit.first, let b = lit.last { cols[x] = a...b }
        }
        let xs = cols.keys.sorted()
        // The widest gap between lit columns is the one between the glyph and its (one) digit.
        guard xs.count > 2, let cut = (1..<xs.count).max(by: { xs[$0] - xs[$0 - 1] < xs[$1] - xs[$1 - 1] }) else { return nil }
        func span(_ part: ArraySlice<Int>) -> ClosedRange<Int>? {
            guard let lo = part.compactMap({ cols[$0]?.lowerBound }).min(), let hi = part.compactMap({ cols[$0]?.upperBound }).max() else { return nil }
            return lo...hi
        }
        guard let g = span(xs[..<cut]), let d = span(xs[cut...]) else { return nil }
        return (g, d)
    }

    @MainActor
    func testEveryGlyphAndItsDigitShareAVerticalCentreOnEverySurfaceAndScale() throws {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        let kinds: [AgentSidebar.Count] = [.agents, .shells, .open, .merged, .questions]
        let surfaces: [(String, CGFloat, Bool, Bool)] = [("pane header", 11, false, false), ("sidebar row", 10.5, true, false), ("island card", 10.5, true, true)]
        var checked = 0
        for scale in [0.85, 1.0, 1.15] as [CGFloat] {
            ThemeRuntime.scale = scale
            for (name, size, tinted, card) in surfaces {
                for kind in kinds {
                    let v = AgentCountGroups(counts: [(kind, 4)], size: size, tinted: tinted, ownCard: card)
                    let rows = try XCTUnwrap(inkRows(v), "\(kind) drawn: \(name) \(scale)")
                    let gc = CGFloat(rows.glyph.lowerBound + rows.glyph.upperBound + 1) / 2 / 4   // centre in points (4 px per point)
                    let dc = CGFloat(rows.digit.lowerBound + rows.digit.upperBound + 1) / 2 / 4
                    XCTAssertEqual(gc, dc, accuracy: 0.25, "\(kind): glyph ink centre \(gc) vs digit ink centre \(dc) (\(name), scale \(scale)); 0.5 px at 2x = 0.25 pt")
                    // The group is no taller than its digits' line.
                    let h = NSHostingView(rootView: v.fixedSize()).fittingSize.height
                    let line = NSHostingView(rootView: Text("4").font(Neon.font(size).monospacedDigit()).fixedSize()).fittingSize.height
                    XCTAssertLessThanOrEqual(h, line + 0.01, "\(kind): the group's height is the digits' line (\(name), scale \(scale))")
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 45)
    }

    /// #2151 round 2 (CI 46247687580: on macOS 27.0 every SF symbol sat 0.5-0.75 pt low, green on 27.2): the placement reads the
    /// glyph's own ink, so a glyph whose ink sits low in its box (a fake: a 10 x 20 pt box inked only in rows 12-18, as a symbol whose
    /// baseline metrics moved would draw) still lands its ink centre on the digits' centre, and stays in the digits' line, at every
    /// scale; the box's centre (what a baseline or centre rule trusts) would miss by 5 pt.
    @MainActor
    func testAGlyphInkedLowInItsBoxStillCentresOnTheDigits() throws {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        let low = Rectangle().frame(width: 8, height: 6).padding(.top, 12).padding(.bottom, 2).frame(width: 10)
        let mid = try XCTUnwrap(AgentCountGroups.inkMid(low))
        XCTAssertEqual(mid, 15, accuracy: 0.25, "the ink's centre read from the pixels")
        for scale in [0.85, 1.0, 1.15] as [CGFloat] {
            ThemeRuntime.scale = scale
            func group(_ m: CGFloat) -> some View {
                HStack(alignment: .top, spacing: sz(2)) {
                    AgentCountGroups.placed(low, mid: m, digits: 10.5, text: "4")
                    Text("4").font(Neon.font(10.5).monospacedDigit())
                }.foregroundStyle(Color.white)
            }
            let rows = try XCTUnwrap(inkRows(group(mid)), "drawn (\(scale))")
            let gc = CGFloat(rows.glyph.lowerBound + rows.glyph.upperBound + 1) / 2 / 4, dc = CGFloat(rows.digit.lowerBound + rows.digit.upperBound + 1) / 2 / 4
            XCTAssertEqual(gc, dc, accuracy: 0.25, "the low-inked glyph's centre \(gc) vs the digit's \(dc) (scale \(scale))")
            let boxed = try XCTUnwrap(inkRows(group(10)), "drawn (\(scale))")
            let bc = CGFloat(boxed.glyph.lowerBound + boxed.glyph.upperBound + 1) / 2 / 4
            XCTAssertGreaterThan(abs(bc - dc), 2, "the fake discriminates: its box centre is far off its ink (scale \(scale))")
            let h = NSHostingView(rootView: group(mid).fixedSize()).fittingSize.height
            let line = NSHostingView(rootView: Text("4").font(Neon.font(10.5).monospacedDigit()).fixedSize()).fittingSize.height
            XCTAssertLessThanOrEqual(h, line + 0.01, "a 20 pt glyph box leaves the group the digits' line (scale \(scale))")
        }
    }

    /// #2151 PERFORMANCE: the ink is measured once per (glyph or digits, size, UI scale): more bodies measure nothing, a new scale
    /// measures again (five glyphs and five counts: 10).
    @MainActor
    func testTheInkIsMeasuredOncePerGlyphSizeAndScale() throws {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        let v = AgentCountGroups(counts: [(.agents, 3), (.shells, 2), (.open, 1), (.merged, 9), (.questions, 4)], size: 10.37, tinted: true)   // a size no other row draws: cold
        let before = AgentCountGroups.glyphMeasures
        _ = NSHostingView(rootView: v).fittingSize
        let first = AgentCountGroups.glyphMeasures
        for _ in 0..<9 { _ = NSHostingView(rootView: v).fittingSize }
        XCTAssertEqual(first, before + 10, "the first body measures each of the five glyphs and each of the five counts once")
        XCTAssertEqual(AgentCountGroups.glyphMeasures, first, "nine more bodies measure nothing")
        ThemeRuntime.scale = 0.93
        _ = NSHostingView(rootView: v).fittingSize
        XCTAssertEqual(AgentCountGroups.glyphMeasures, first + 10, "a new UI scale measures each of them once again")
    }
}
