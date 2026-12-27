import CoreGraphics
import Foundation
import ImageIO
import ProsperAppStageCore

/// #3125: one still picture of an app in a block: its windows, each at its place, with the password fields painted over. It holds
/// no title and no word of the app but what is to be seen in it.
package struct AppPicture: Sendable {
    package struct Shown: Equatable, Sendable {
        /// As in AppReader.windows and in a snapshot.
        package var window: Int
        /// For StageClient: the window as it was when the picture was taken.
        package var hand: StageHand
        /// In points, from the upper left corner of the picture.
        package var box: CGRect
    }
    /// A window that is not shown. Where it hides one that is, its area has the colour `hidden`.
    package struct Left: Equatable, Sendable {
        package var id: UInt32
        /// nil: AppReader does not know it.
        package var window: Int?
        package var reason: AppPictureReason
        /// As in Shown. It can lie outside of the picture.
        package var box: CGRect
    }

    package var png: Data
    package var file: URL
    /// In pixels; `scale` of them are one point.
    package var width, height, scale: Int
    /// Both from the back to the front.
    package var windows: [Shown], left: [Left]
    /// Windows that the helper did not list, because there are too many. They are behind all others.
    package var more: Int

    /// Red, green and blue of the area of a window that is left out. A covered field is black.
    package static let hidden: [UInt8] = [153, 51, 204]

    /// What a person must know before an agent may have pictures of an app.
    package static let forThePerson = """
        A picture of this app goes to the agent, and so to the service of the company that makes it. Everything in the window is in \
        it: messages, names, numbers. Prosper paints over every field that the app says is a password field, and over a field that \
        was one before. Prosper cannot know of a password, a key or a code that the app shows as ordinary text or as an image. A \
        window that Prosper cannot check is left out of the picture.
        """
}

package enum AppPictureReason: Sendable, CaseIterable {
    case cannotCheck, sheet, unknown, tooMany, noPicture, notInside

    package var words: String {
        switch self {
        case .cannotCheck: "Prosper cannot check this window for password fields."
        case .sheet: "A sheet is open in this window, and Prosper cannot rule out that it would be in the picture."
        case .unknown: "This window is not one Prosper knows. It may be a menu, a tooltip or a list."
        case .tooMany: "This window has more than \(StageCovers.most) places to paint over."
        case .noPicture: "There is no usable picture of this window."
        case .notInside: "This window is not wholly on the invisible display for app blocks."
        }
    }
}

/// Why there is no picture any more, whatever was on its way.
package enum AppPictureEnd: Equatable, Sendable { case person, appEnded, closed }

package enum AppPictureFailure: Error, Equatable, Sendable {
    case over(AppPictureEnd), cancelled
    /// Another picture of this block is being taken.
    case busy
    /// Three times something changed between the two looks.
    case changing
    /// Not one window can be shown.
    case nothing([AppPicture.Left])
    case refused(StageTrouble), unreadable(AppReadFailure)
    /// The folder for the pictures is not usable, or the picture could not be written.
    case folder, notSaved
    case tooLarge

    /// Never holds a word of the app or a path.
    package var words: String {
        switch self {
        case .over(.person): "The person has taken over this app, so there is no picture of it."
        case .over(.appEnded): "The app ended."
        case .over(.closed): "The app block was closed."
        case .cancelled: "The caller went away."
        case .busy: "Prosper is still taking the last picture of this app."
        case .changing: "The windows of the app changed three times while Prosper took the picture, so there is none. Try again when the app is at rest."
        case .nothing(let left): (["The app has no window that can be shown."] + AppPictureReason.allCases.filter { reason in left.contains { $0.reason == reason } }.map(\.words)).joined(separator: " ")
        case .refused(let trouble): trouble.words
        case .unreadable(let why): why.words
        case .folder: "The folder for the pictures of this app block is not safe to use, so there is no picture."
        case .notSaved: "The picture could not be saved, so there is none."
        case .tooLarge: "The picture of the app is too large."
        }
    }
}

/// Puts the pictures of the windows together. What comes in is covered already.
enum AppPictureJoiner {
    /// `image` nil: left out, so its area is painted over.
    struct Layer { var rect: StageRect, image: CGImage? }

    /// nil: it is no picture of this size.
    static func image(_ picture: StagePicture, of rect: StageRect) -> CGImage? {
        guard picture.width == rect.width * picture.scale, picture.height == rect.height * picture.scale,   // a rect is at most StageRect.far
              let source = CGImageSourceCreateWithData(picture.png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              image.width == picture.width, image.height == picture.height else { return nil }
        return image
    }

    /// From the back to the front. Between the windows it stays clear.
    static func png(_ layers: [Layer], page: CGRect, scale: Int) -> (png: Data, width: Int, height: Int)? {
        guard page.width > 0, page.height > 0, StagePicture.scales.contains(scale) else { return nil }
        let wide = page.width * CGFloat(scale), high = page.height * CGFloat(scale), most = CGFloat(StagePicture.mostSide)
        guard wide <= most, high <= most, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = Int(wide), height = Int(high)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        let hidden = AppPicture.hidden.map { CGFloat($0) / 255 }
        guard hidden.count == 3, let colour = CGColor(colorSpace: space, components: hidden + [1]) else { return nil }
        context.setFillColor(colour)
        for layer in layers {
            let size = CGSize(width: layer.rect.width * scale, height: layer.rect.height * scale)
            let place = CGRect(x: (CGFloat(layer.rect.x) - page.minX) * CGFloat(scale), y: high - (CGFloat(layer.rect.y) - page.minY) * CGFloat(scale) - size.height, width: size.width, height: size.height)   // its origin is at the bottom
            if let image = layer.image { context.draw(image, in: place) } else { context.fill(place) }
        }
        let out = NSMutableData()
        guard let image = context.makeImage(), let file = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(file, image, nil)
        return CGImageDestinationFinalize(file) ? (out as Data, width, height) : nil
    }
}
