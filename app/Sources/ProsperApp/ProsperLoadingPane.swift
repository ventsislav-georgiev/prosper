import SwiftUI

/// #2206 (operator, #2143: the hand trace loader is used wherever Prosper shows a pane- or area-level loading state):
/// an area that has nothing yet draws the hand trace loader (Core Animation, its own Reduce Motion rule, no timer of
/// ours) centred in the area, `text` faint under it and `detail` under that; one AX element read as the texts. The same
/// shape as the X-ray drawer's loader (#2205, folded in by #2214), plus `size` (unscaled points; sz() applies) for small
/// areas. `xray` (#2214) keeps the drawer's own look at its sites: XrayText.small medium caption in XrayInk.textSecondary
/// (the drawer's ink follows its own Preferences switch), where the default is the Neon caption and Neon.textSecondary.
/// It leaves the tree with the branch that draws it, which stops its animation (viewDidMoveToWindow).
/// #2216: `lineLimit` is the caption's (1 by default; nil wraps, centred, where the caller passes an extension's title,
/// which has no length bound); `caption: false` draws the loader alone (no text, no detail; the AX label stays).
/// An area that sizes to its content (a sheet, the runner list) adds `.fixedSize(horizontal: false, vertical: true)`
/// so the max-height frame does not stretch it.
struct ProsperLoadingPane: View {
    static let loading = "Loading\u{2026}"
    /// #2216: the side of the system spinner the launcher's result area drew before #2206: a regular-size circular
    /// ProgressView (NSProgressIndicator, spinning style, regular control size: 32 x 32 pt). The result area's loader
    /// is this size so the area keeps its old height (ProsperLoadingPaneTests measures both shapes).
    static let spinnerSide: CGFloat = 32
    var text = ProsperLoadingPane.loading
    var detail: String? = nil
    var size: CGFloat = 40
    var xray = false
    var lineLimit: Int? = 1
    var caption = true

    var spoken: String { [text, detail].compactMap { $0 }.joined(separator: ", ") }

    var ink: Color { xray ? XrayInk.textSecondary : Neon.textSecondary }
    var captionFont: Font { xray ? Neon.font(XrayText.small, weight: .medium) : Neon.font(.caption, weight: .medium) }

    var body: some View {
        VStack(spacing: sz(6)) {
            ProsperTraceLoader().frame(width: sz(size), height: sz(size))
            if caption {
                Text(verbatim: text).font(captionFont).foregroundStyle(ink).lineLimit(lineLimit)
                    .multilineTextAlignment(.center)
            }
            if caption, let detail {
                Text(verbatim: detail).font(Neon.font(.caption2)).foregroundStyle(ink)
                    .multilineTextAlignment(.center)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
