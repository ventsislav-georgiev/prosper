import SwiftUI

/// #3618: the saved starts between the options and the map: what to do next, each start with its time and address, and the buttons. All of it comes
/// from `ProcessLabStarts.line`. Two lines of text: the starts have the second one where the sentence needs one only, else they are in the hint.
struct ProcessLabStartsLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let line: ProcessLabStarts.Line, press: (ProcessLabStarts.Act) -> Void
    nonisolated static func height(scale: CGFloat) -> CGFloat { 32 * scale }

    var body: some View {
        HStack(spacing: sz(8)) {
            ViewThatFits(in: .horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    text(line.words).lineLimit(1)
                    HStack(spacing: sz(10)) {
                        ForEach(Array(line.starts.enumerated()), id: \.offset) { text("\($0.element.time) \($0.element.address)").lineLimit(1).truncationMode(.middle) }   // their ends differ
                    }
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)     // they give way, the sentence does not
                }
                text(line.words).lineLimit(2).truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: line.hint))       // for the mouse only: VoiceOver has all of it in the one element
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: line.spoken))
            ForEach(line.buttons, id: \.title) { ProcessLabStartsButton(button: $0, press: press) }
        }
        .padding(.horizontal, sz(10)).frame(height: Self.height(scale: ThemeRuntime.scale)).background(Neon.card)
    }

    private func text(_ words: String) -> Text { Text(verbatim: words).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary) }
}

/// One of `line`, grey with its reason as the hint.
struct ProcessLabStartsButton: View {
    let button: ProcessLabStarts.Button, press: (ProcessLabStarts.Act) -> Void

    var body: some View {
        ProcessButton(title: button.title, isOn: button.whyNot == nil) { press(button.act) }
            .help(Text(verbatim: button.hint)).accessibilityHint(Text(verbatim: button.hint))
    }
}
