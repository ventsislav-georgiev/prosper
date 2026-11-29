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
}
