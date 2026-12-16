import CoreGraphics
import ProsperShortcuts

// #2683 (docs/prosper-as-library.md section 3 step 7): WindowManager is ProsperShortcuts'. Its layout entry point stays
// here because LayoutZone (WindowLayout.swift) is the app's layout model.
@MainActor
extension WindowManager {
    /// All zone target rects for a layout. The overlay tiles AND the drop placement
    /// both come from here, so the preview is exactly where the window lands.
    static func targetFrames(layout zones: [LayoutZone], visible v: CGRect, gap: CGFloat) -> [CGRect] {
        zones.map { targetFrame(zone: $0.rect, visible: v, gap: gap) }
    }
}
