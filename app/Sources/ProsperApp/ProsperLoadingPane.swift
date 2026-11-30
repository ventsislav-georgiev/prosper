import SwiftUI

/// #2206 (operator, #2143: the hand trace loader is used wherever Prosper shows a pane- or area-level loading state):
/// an area that has nothing yet draws the hand trace loader (Core Animation, its own Reduce Motion rule, no timer of
/// ours) centred in the area, `text` faint under it and `detail` under that; one AX element read as the texts. The same
/// shape as the X-ray drawer's XrayLoadingPane (#2205), plus `size` (unscaled points; sz() applies) for small areas.
/// It leaves the tree with the branch that draws it, which stops its animation (viewDidMoveToWindow).
/// An area that sizes to its content (a sheet, the runner list) adds `.fixedSize(horizontal: false, vertical: true)`
/// so the max-height frame does not stretch it.
struct ProsperLoadingPane: View {
    static let loading = "Loading\u{2026}"
    var text = ProsperLoadingPane.loading
    var detail: String? = nil
    var size: CGFloat = 40

    var spoken: String { [text, detail].compactMap { $0 }.joined(separator: ", ") }

    var body: some View {
        VStack(spacing: sz(6)) {
            ProsperTraceLoader().frame(width: sz(size), height: sz(size))
            Text(verbatim: text).font(Neon.font(.caption, weight: .medium)).foregroundStyle(Neon.textSecondary).lineLimit(1)
            if let detail {
                Text(verbatim: detail).font(Neon.font(.caption2)).foregroundStyle(Neon.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
