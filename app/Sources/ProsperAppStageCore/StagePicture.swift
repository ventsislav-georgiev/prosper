import CoreGraphics
import Foundation
import ImageIO

/// #3109: a place in a window that must not be seen, in points from the window's top left corner. Fractions count: it is
/// rounded outwards only when it is painted.
package struct StageCover: Equatable, Sendable {
    package let x: Double, y: Double, width: Double, height: Double
    /// nil: no place, or one without a size.
    package init?(x: Double, y: Double, width: Double, height: Double) {
        let far = Double(StageRect.far)
        guard (-far...far).contains(x), (-far...far).contains(y), width > 0, width <= far, height > 0, height <= far else { return nil }   // false for what is no number
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }

    /// Whole pixels, outwards and clipped to the picture; nil: it lies wholly outside.
    func pixels(scale: Int, width: Int, height: Int) -> (x: Int, y: Int, width: Int, height: Int)? {
        let scale = Double(scale)
        let left = max(0, (x * scale).rounded(.down)), right = min(Double(width), ((x + self.width) * scale).rounded(.up))
        let top = max(0, (y * scale).rounded(.down)), bottom = min(Double(height), ((y + self.height) * scale).rounded(.up))
        guard left < right, top < bottom else { return nil }
        return (Int(left), Int(top), Int(right - left), Int(bottom - top))   // all from 0 to the size of the picture
    }
}

/// What is covered in a picture. That nothing is must be said: an empty list is refused.
package enum StageCovers: Equatable, Sendable {
    case nothing
    case places([StageCover])
    package static let most = 64

    func refusal(in rect: StageRect) -> StageRefusal? {
        guard case .places(let places) = self else { return nil }
        guard (1...Self.most).contains(places.count), places.allSatisfy({ $0.pixels(scale: 1, width: rect.width, height: rect.height) != nil }) else { return .badCovers }
        return nil
    }
}

/// A picture of one window, its covers painted. It may show anything a person has open, so whoever prints it gets the size.
package struct StagePicture: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package static let mostSide = 16_384, scales = 1...4
    package let png: Data
    /// In pixels; `scale` of them are one point.
    package let width: Int, height: Int, scale: Int
    package init?(png: Data, width: Int, height: Int, scale: Int) {
        guard !png.isEmpty, (1...Self.mostSide).contains(width), (1...Self.mostSide).contains(height), Self.scales.contains(scale) else { return nil }
        (self.png, self.width, self.height, self.scale) = (png, width, height, scale)
    }

    package var description: String { "a picture of \(width) x \(height)" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: []) }
}

/// What macOS gave, before anything is covered. The image can be taken out once, so that nothing holds it after the painting.
package final class StageTaken: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?
    let scale: Double
    package init(_ image: CGImage, scale: Double) { (self.image, self.scale) = (image, scale) }
    func take() -> CGImage? { lock.withLock { defer { image = nil }; return image } }
}

/// One question for a picture. On the server's queue only.
final class StageShot: @unchecked Sendable {
    let number: UInt32, hand: StageHand, covers: StageCovers
    /// It was handed to the outbox (StageOutbox).
    var isWriting = false
    init(_ number: UInt32, _ hand: StageHand, _ covers: StageCovers) { (self.number, self.hand, self.covers) = (number, hand, covers) }
}

enum StagePainter {
    /// The covered picture, encoded, or why there is none. The uncovered one is gone before the encoding begins.
    static func answer(_ taken: StageTaken, of rect: StageRect, _ covers: StageCovers, most: Int) -> StageAnswer {
        guard let scale = Int(exactly: taken.scale), StagePicture.scales.contains(scale),
              let painted = autoreleasepool(invoking: { taken.take().flatMap { paint($0, scale: scale, of: rect, covers) } }) else { return .refused(.wrongPicture) }
        let out = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return .refused(.noPicture) }
        CGImageDestinationAddImage(file, painted, nil)
        guard CGImageDestinationFinalize(file) else { return .refused(.noPicture) }
        guard out.length <= most else { return .refused(.tooLarge) }
        return StagePicture(png: out as Data, width: painted.width, height: painted.height, scale: scale).map(StageAnswer.picture) ?? .refused(.wrongPicture)
    }

    /// nil: the image is not exactly as large as the window, so nobody knows where the covers belong.
    private static func paint(_ image: CGImage, scale: Int, of rect: StageRect, _ covers: StageCovers) -> CGImage? {
        let width = rect.width * scale, height = rect.height * scale   // at most StageRect.far times 4
        guard image.width == width, image.height == height, width <= StagePicture.mostSide, height <= StagePicture.mostSide,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let page = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        page.interpolationQuality = .none
        page.setShouldAntialias(false)
        page.setBlendMode(.copy)
        page.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        page.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        if case .places(let places) = covers {
            for place in places {
                guard let p = place.pixels(scale: scale, width: width, height: height) else { return nil }
                page.fill(CGRect(x: p.x, y: height - p.y - p.height, width: p.width, height: p.height))   // its origin is at the bottom
            }
        }
        return page.makeImage()
    }
}
