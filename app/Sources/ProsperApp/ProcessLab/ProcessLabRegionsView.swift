import AppKit
import SwiftUI

/// #3446: from top to bottom: the program, the filters, the regions, and their sum.
struct ProcessLabRegionsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabRegions
    static let filterVoice = "Filter the regions by kind or file", addressVoice = "Address in a region"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 1_000 * scale, height: 560 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 320 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            top
            border
            ProcessLabRegionsTable(model: model, shown: model.shown, sort: model.sort, generation: liveTheme.generation)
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
                ProcessLabField(prompt: "Filter by kind or file", voice: Self.filterVoice, text: model.filter, set: { [weak model] in model?.filter = $0 },
                                enter: { [weak model] in model?.focusRows?() }, escape: { [weak model] in model?.filter = "" },
                                made: { [weak model] field in model?.filterField = .init(field) })
                    .help("Shows the regions with all these words in their kind, file or path (\u{2318}F). Escape empties it.")
                ProcessLabField(prompt: "Address inside", voice: Self.addressVoice, text: model.address, set: { [weak model] in model?.address = $0 },
                                enter: { [weak model] in model?.focusRows?() }, escape: { [weak model] in model?.address = "" })
                    .frame(width: sz(170))
                    .help("Shows the region that holds this address. Escape empties it.")
                ForEach(ProcessLabRegionQuery.Switch.allCases, id: \.self) { one in
                    Toggle(isOn: Binding(get: { model.only.contains(one) }, set: { _ in model.turn(one) })) {
                        Text(one.rawValue).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                    }
                    .toggleStyle(.checkbox).help(one.hint)
                }
            }
            if case .failure(let fault)? = model.typedAddress { ProcessLabWrong(text: fault.words) }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }

    private var sum: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.shown.map(model.words.sum) ?? " ").monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .help("The sizes count addresses, not memory in use. Free gaps between regions are left out.")
            if model.stand == .open, model.showTexts != nil {
                ProcessButton(title: ProcessLabMemoryTextsWindow.title) { [weak model] in model?.showTexts?() }.help("Finds the texts in the memory of this program")
            }
            if model.shown?.query.isEmpty == false {
                ProcessButton(title: "Show All") { [weak model] in model?.emptyFilters() }.help("Empties the filters")
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).frame(minHeight: sz(32)).background(Neon.card)
    }
}
