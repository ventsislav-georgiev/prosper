import AppKit

/// A number on a picture, and the place of its element: in points or in dots, as whoever has it says.
package struct BlockMark: Equatable, Sendable {
    package let number: Int, rect: CGRect
    package init(number: Int, rect: CGRect) { (self.number, self.rect) = (number, rect) }
}

/// #3448: the numbers on a picture that an agent gets, of a page (WebShot, #2957) and of an app (AppPictureJoiner). It is drawn here
/// and nowhere else. The one file of this module that needs AppKit: a number is text.
package enum BlockMarks {
    /// Dots of the longer side of such a picture, at most.
    package static let longest = 1568

    /// After the covers. `context`: the whole picture, with y going down. `marks`: in dots. `unit`: dots for a point of the numbers, at least 1.
    /// How many are in the picture; nil: its dots cannot be read, and nothing was drawn.
    package static func draw(_ marks: [BlockMark], on context: CGContext, unit: CGFloat) -> Int? {
        let all = CGRect(x: 0, y: 0, width: context.width, height: context.height)
        // Whole dots around all that a dot of the element is in; cut at the edge of the picture.
        let shown = marks.compactMap { mark -> BlockMark? in
            let seen = mark.rect.intersection(all)
            return seen.isEmpty ? nil : BlockMark(number: mark.number, rect: seen.integral.intersection(all))
        }
        let line = unit.rounded()
        let words = shown.map { NSAttributedString(string: String($0.number), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * unit, weight: .bold), .foregroundColor: NSColor.black]) }
        // Before anything is drawn over the page: the places depend on what is there.
        guard let ground = BlockGround(context) else { return nil }
        let labels = Self.labels(for: zip(shown, words).map { mark, text in
            let size = text.size()
            return (mark.rect, CGSize(width: ceil(size.width + 5 * unit), height: ceil(size.height + unit)))
        }, in: all, frame: 2 * line, on: ground)
        for mark in shown { Self.frame(mark.rect, line: line, beside: shown.map(\.rect), all, context) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        for (label, text) in zip(labels, words) {
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(label)
            context.setFillColor(CGColor(srgbRed: 1, green: 0.95, blue: 0.5, alpha: 1))
            context.fill(label.insetBy(dx: unit, dy: unit))
            text.draw(at: CGPoint(x: label.minX + 2.5 * unit, y: label.minY + unit / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        return shown.count
    }

    /// White and black lines around `r`, never on it, and not on an element right beside it either.
    private static func frame(_ r: CGRect, line: CGFloat, beside marks: [CGRect], _ all: CGRect, _ context: CGContext) {
        func out(_ by: CGFloat) -> CGRect { r.insetBy(dx: -by, dy: -by) }
        context.saveGState()
        defer { context.restoreGState() }
        // Two that touch can share a dot, because both were made whole dots.
        for other in marks where other.intersects(out(2 * line)) && !other.insetBy(dx: 1, dy: 1).intersects(r) {
            context.addRects([all, other])
            context.clip(using: .evenOdd)
        }
        for (gray, inner) in [(1.0, 0), (0.0, line)] {
            context.setFillColor(CGColor(gray: gray, alpha: 1))
            context.addRects([out(inner + line), out(inner)])
            context.fillPath(using: .evenOdd)
        }
    }

    /// A place for each label, inside `all` and near the top left corner of its element or right of it, never on its frame. The first that no label has yet,
    /// that is close, on no other element and where the page shows nothing; else the one with the least text of those no label has; else over another label.
    /// `marks`: in whole dots. `frame`: how wide the frame around each is.
    package static func labels(for marks: [(CGRect, CGSize)], in all: CGRect, frame: CGFloat, on ground: BlockGround) -> [CGRect] {
        let rects = marks.map(\.0)
        var out: [CGRect] = []
        for (r, size) in marks {
            let w = size.width, h = size.height, o = r.insetBy(dx: -frame, dy: -frame)
            func spots(_ corners: [(CGFloat, CGFloat)]) -> [CGRect] { corners.map { CGRect(x: $0.0, y: $0.1, width: w, height: h) } }
            let beside = spots([(o.minX - w, r.minY), (r.minX, o.minY - h), (o.minX - w, o.minY - h), (r.minX + w, o.minY - h), (o.minX - w, r.minY + h), (o.maxX, r.minY), (o.minX - 2 * w, r.minY)]
                + (r.height < 2 * h ? [(r.minX, max(r.minY + h, o.maxY))] : []))
            // On the element itself last: it can be a field or a colour that looks empty.
            let within = spots([(r.minX, r.minY), (r.minX + w, r.minY), (r.minX, r.minY + h)]).filter(r.contains)
            let reach = o.insetBy(dx: -2 * w, dy: -2 * h), taken = out.filter(reach.intersects)
            // Not those it lies in, such as a card that is a link as a whole.
            let others = rects.filter { $0.intersects(reach) && !$0.contains(r) }
            let free = (beside + within).filter { spot in all.contains(spot) && !taken.contains(where: spot.intersects) }
            func isOnOther(_ spot: CGRect) -> Bool { others.contains(where: spot.intersects) }
            // The place far left only when each near one hides text: away from its element a number reads as part of the page.
            var best = free.first { $0.minX > o.minX - 2 * w && !isOnOther($0) && ground.isPlain($0) }
            if best == nil {
                var least = Int.max / 4   // twice that must fit
                for spot in free where least > 0 {
                    // Text decides; without a difference in it, rather over a line of a table than on another element.
                    let text = ground.corners(spot, atMost: least / 2 + 1), cost = 2 * text + (isOnOther(spot) ? 1 : 0)
                    if cost < least { (best, least) = (spot, cost) }
                }
            }
            out.append(best ?? CGRect(x: max(all.minX, min(r.minX, all.maxX - w)), y: max(all.minY, min(r.minY, all.maxY - h)), width: w, height: h))
        }
        return out
    }
}

/// The dots of the picture while it is drawn, first row on top. Each `spot` is in whole dots and inside the picture.
package struct BlockGround {
    private let context: CGContext, dots: UnsafePointer<UInt8>, row: Int

    /// nil: not four bytes for each dot, with red, green and blue first.
    package init?(_ context: CGContext) {
        guard context.bitsPerPixel == 32, [CGImageAlphaInfo.noneSkipLast, .premultipliedLast].map(\.rawValue).contains(context.bitmapInfo.rawValue), let data = context.data else { return nil }
        (self.context, dots, row) = (context, UnsafePointer(data.assumingMemoryBound(to: UInt8.self)), context.bytesPerRow)
    }

    private func start(_ spot: CGRect) -> (UnsafePointer<UInt8>, Int, Int)? {
        guard spot.width >= 2, spot.height >= 2, CGRect(x: 0, y: 0, width: context.width, height: context.height).contains(spot) else { return nil }
        return (dots + Int(spot.minY) * row + Int(spot.minX) * 4, Int(spot.width), Int(spot.height))
    }

    @inline(__always) private static func isNear(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>) -> Bool {
        abs(Int(a[0]) - Int(b[0])) <= 8 && abs(Int(a[1]) - Int(b[1])) <= 8 && abs(Int(a[2]) - Int(b[2])) <= 8
    }

    /// All dots have nearly the same colour.
    func isPlain(_ spot: CGRect) -> Bool {
        guard let (first, width, height) = start(spot) else { return false }
        for y in 0..<height {
            let line = first + y * row
            if !Self.isNear(line, first) { return false }
            if memcmp(line, line + 4, (width - 1) * 4) == 0 { continue }   // all the same: most rows of most pages
            for x in 1..<width where !Self.isNear(line + 4 * x, first) { return false }
        }
        return true
    }

    /// How often four dots together are neither two equal rows nor two equal columns. Text is full of that; a straight line has none.
    func corners(_ spot: CGRect, atMost most: Int) -> Int {
        guard let (first, width, height) = start(spot) else { return most }
        var n = 0
        for y in 0..<(height - 1) {
            let line = first + y * row, under = line + row
            if memcmp(line, under, width * 4) == 0 { continue }
            for x in 0..<(width - 1) {
                let a = line + 4 * x, b = under + 4 * x
                if Self.isNear(a, b) && Self.isNear(a + 4, b + 4) { continue }
                if Self.isNear(a, a + 4) && Self.isNear(b, b + 4) { continue }
                n += 1
                if n >= most { return n }
            }
        }
        return n
    }
}
