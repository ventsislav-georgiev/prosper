import AppKit
import SwiftUI

/// #3530: from top to bottom: the program, the filter, the texts, and how many there are.
struct ProcessLabMemoryTextsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabMemoryTexts
    static let voice = "Filter the texts in the memory", readOnly = "Also read-only memory"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 900 * scale, height: 560 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 640 * scale, height: 320 * scale) }
    static func least(_ count: Int) -> String { "From \(count) characters" }

    var body: some View {
        VStack(spacing: 0) {
            top
            border
            ProcessLabRowsView(source: model, turn: model.rowsTurn, generation: liveTheme.generation, made: { [weak model] in model?.pane = $0 })
                .overlay {
                    if let instead = model.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            border
            sum
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    private var top: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
                Text(verbatim: model.program.isEmpty ? ProcessLabView.none : model.program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                Text(verbatim: model.status).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(Text(verbatim: model.status)).frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: sz(10)) {
                ProcessLabField(prompt: "Filter texts", voice: Self.voice, text: model.typed, set: { [weak model] in model?.typed = $0 },
                                enter: { [weak model] in model?.pane.map { _ = $0.window?.makeFirstResponder($0.table) } }, escape: { [weak model] in model?.typed = "" },
                                made: { [weak model] field in model?.field = .init(field) })
                    .help("Finds the texts with this in them (\u{2318}F). Escape empties it.")
                Toggle(isOn: Binding(get: { model.readOnlyToo }, set: { [weak model] in model?.readOnlyToo = $0 })) {
                    Text(Self.readOnly).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                }
                .toggleStyle(.checkbox).help("Looks also in memory that the program can only read, as the texts in its files")
                StableMenu("processlab.texts.least", entries: model.least, run: { [weak model] (count: Int) in model?.least = count }) { now, run in
                    ForEach(ProcessLabMemoryTexts.leasts, id: \.self) { count in
                        Button { run(count) } label: { if count == now { Label(Self.least(count), systemImage: "checkmark") } else { Text(Self.least(count)) } }
                    }
                } label: { now in Text(Self.least(now)).font(Neon.font(11)) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help("The smallest length of a text. With a larger one fewer texts are found that are none.")
                    .accessibilityLabel("Smallest length").accessibilityValue(Self.least(model.least))
                if model.isLooking {
                    ProcessButton(title: "Stop") { [weak model] in model?.stop() }.help("Ends the look. The texts found until then stay.")
                } else {
                    ProcessButton(title: "Look Again") { [weak model] in model?.lookAgain() }.disabled(!model.mayLookAgain).help("Looks through the memory as it is now")
                }
            }
            .disabled(model.stand != .open)
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }

    private var sum: some View {
        VStack(alignment: .leading, spacing: sz(2)) {
            Text(verbatim: model.countWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail)
            if let under = model.under {
                Text(verbatim: under).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).frame(minHeight: sz(32)).background(Neon.card)
    }
}
