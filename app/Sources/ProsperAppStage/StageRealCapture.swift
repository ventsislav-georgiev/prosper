import CoreGraphics
import ProsperAppStageCore
import ScreenCaptureKit

/// #3109: the picture of one window through ScreenCaptureKit. No test runs it. Whether the window may be captured is judged in
/// StageApps, before and after.
extension StageRealRunner {
    func mayCapture() -> Bool { CGPreflightScreenCaptureAccess() }

    func capture(_ window: UInt32, of app: StageAppID, _ done: @escaping @Sendable (StageTaken?) -> Void) {
        guard mayCapture() else { return done(nil) }   // without the right the next call would make macOS ask
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
            guard let found = content?.windows.first(where: { $0.windowID == window && $0.owningApplication?.processID == app.pid }) else { return done(nil) }
            let filter = SCContentFilter(desktopIndependentWindow: found), scale = Double(filter.pointPixelScale)
            // The size macOS means to draw, not the one Prosper knows: when a shadow or a sheet makes it larger, StagePainter refuses it.
            let width = (filter.contentRect.width * scale).rounded(), height = (filter.contentRect.height * scale).rounded(), most = Double(StagePicture.mostSide)
            guard (1...most).contains(width), (1...most).contains(height) else { return done(nil) }
            let how = SCStreamConfiguration()
            (how.width, how.height) = (Int(width), Int(height))
            how.captureResolution = .best
            how.scalesToFit = false
            how.showsCursor = false
            how.includeChildWindows = false
            how.ignoreShadowsSingleWindow = true
            how.ignoreGlobalClipSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: how) { image, _ in done(image.map { StageTaken($0, scale: scale) }) }
        }
    }
}
