import AppKit
import SwiftUI

/// #3023: the search field of the Process Inspector and its modes; #3094: at the right end of the toolbar. It draws again
/// when the search or its count changes, not at each refresh. Texts stand on the solid card colours, as the table's do.
struct ProcessSearchField: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel
    static let placeholder = "Search name, path, user or pid:"
    static let menuID = "process.search"
    /// From this width on the names of the modes stand in the field and there is still room to type.
    static var named: CGFloat { sz(280) }

    /// Room for the names of the modes. Without it the menu's filled symbol says that one is on.
    @State private var isWide = true

    var body: some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                .accessibilityHidden(true)
            ScaledTextField(placeholder: Self.placeholder,
                            text: Binding(get: { model.search.text }, set: { model.type($0) }),
                            fontSize: 12, plain: true, onCancel: { model.escape() }, onDown: { model.focusTable?(true) },
                            onTab: { model.tab(from: .search, back: $0) },
                            onMake: { [weak model = model] field in
                                field.setAccessibilityLabel("Search processes")
                                model?.choice.quietField = { [weak field] in field?.refusesFirstResponder = $0 }
                                model?.focusField = { [weak field] in field.map { _ = $0.window?.makeFirstResponder($0) } }
                            })
                .frame(minWidth: sz(40), maxWidth: .infinity)
            if isWide, !model.search.modes.isEmpty {
                Text(Self.names(model.search.modes)).font(Neon.font(10.5, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .fixedSize().padding(.horizontal, sz(4))
                    .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.card))
                    .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
                    .accessibilityHidden(true)          // the menu says it
            }
            if !model.search.text.isEmpty {
                Button { model.type("") } label: { Image(systemName: "xmark.circle.fill").font(Neon.font(11)) }
                    .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                    .help("Clear Search (Esc)").accessibilityLabel("Clear search")
            }
            modes
        }
        .padding(.horizontal, sz(6)).frame(height: sz(21))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
        .onGeometryChange(for: Bool.self) { $0.size.width >= Self.named } action: { isWide = $0 }
    }

    /// The names beside it in the field are the mark that a mode is on.
    private var modes: some View {
        StableMenu(Self.menuID, entries: model.search.modes, run: { model.toggle($0) }) { on, run in
            ForEach(RowSearch.Mode.allCases, id: \.self) { mode in
                Toggle(mode.rawValue, isOn: Binding(get: { on.contains(mode) }, set: { _ in run(mode) }))
            }
        } label: { on in
            Image(systemName: on.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(Neon.font(12)).foregroundStyle(on.isEmpty ? Neon.textSecondary : Neon.textPrimary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Search options")
        .accessibilityLabel("Search options")
        .accessibilityValue(Self.spoken(model.search.modes))
    }

    /// In the menu's order.
    static func names(_ on: Set<RowSearch.Mode>) -> String {
        RowSearch.Mode.allCases.filter(on.contains).map {
            switch $0 {
            case .matchCase: "Case"
            case .regex: "Regex"
            case .fuzzy: "Fuzzy"
            case .exclude: "Exclude"
            }
        }.joined(separator: ", ")
    }

    static func spoken(_ on: Set<RowSearch.Mode>) -> String {
        on.isEmpty ? "None on" : RowSearch.Mode.allCases.filter(on.contains).map(\.rawValue).joined(separator: ", ")
    }
}

/// #3023: how many rows fit, or why the search hides none; at the left of the field. One line, however long the reason is.
struct ProcessSearchStatus: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel

    var body: some View {
        HStack(spacing: sz(4)) {                // always one view, for ProcessBarLayout
            if model.status.isOn {
                if let problem = model.status.problem {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    Text(problem.short).fixedSize().help(problem.rawValue).accessibilityLabel(problem.rawValue)
                } else {
                    Text(model.status.count).monospacedDigit().fixedSize()
                }
            }
        }
        .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
    }
}

/// #3023: in place of the rows when no process fits.
struct ProcessSearchEmpty: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel

    var body: some View {
        if model.status.isEmpty {
            VStack(spacing: sz(8)) {
                Text("No process fits this search").font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                Text("All \(model.status.total) are hidden. Press Escape in the search field to see them again.")
                    .font(Neon.font(12)).foregroundStyle(Neon.textSecondary).multilineTextAlignment(.center)
                Button { model.type("") } label: {
                    Text("Show All Processes").font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                        .padding(.horizontal, sz(12)).padding(.vertical, sz(5))
                        .background(RoundedRectangle(cornerRadius: sz(7)).fill(Neon.cardHi))
                        .overlay(RoundedRectangle(cornerRadius: sz(7)).stroke(Neon.stroke, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(sz(20))
        }
    }
}
