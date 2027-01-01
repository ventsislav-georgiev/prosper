import ProcessMemoryCore
import SwiftUI

/// #3468: a line for each ticked row: a switch that holds it, its name and keys, its value now, and a field for another one.
struct ProcessLabSmallPanelView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabSmallPanelModel
    @ObservedObject var session: ProcessLabSession
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 340 * scale, height: 260 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 280 * scale, height: 130 * scale) }
    private static let space = "prosper.processLabSmallPanel"

    init(model: ProcessLabSmallPanelModel) { (self.model, session) = (model, model.session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.lines.isEmpty {
                Text(ProcessLabSmallPanelModel.noTicks).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                    .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else { list }
            foot
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private var list: some View {
        GeometryReader { space in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.lines) { line in
                        Group {
                            if line.id.isHeading { heading(line) } else if let row = model.rows[line.id.row] ?? model.row(line.id.row) {
                                ProcessLabSmallPanelRow(model: model, id: line.id.row, row: row, isInside: line.isInside)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: sz(line.height))
                    }
                }
                .background(GeometryReader { all in
                    let scale = Double(ThemeRuntime.scale), top = Double(-all.frame(in: .named(Self.space)).minY) / scale
                    Color.clear.onChange(of: [top, top + Double(space.size.height) / scale], initial: true) { _, now in
                        if let from = now.first, let to = now.last, from <= to { model.show(from..<to) }
                    }
                })
            }
            .coordinateSpace(name: Self.space)
        }
    }

    private func heading(_ line: ProcessLabSmallPanelModel.Line) -> some View {
        Text(verbatim: line.heading).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.head)
            .padding(.horizontal, sz(10)).help(line.heading).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var foot: some View {
        if model.missing != nil || model.fault != nil || model.problem != nil {
            VStack(alignment: .leading, spacing: sz(4)) {
                if let missing = model.missing {
                    HStack(spacing: sz(8)) {
                        Text(verbatim: missing).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if let look = ProcessLabChanging(session), session.changing != .yes {
                            ProcessButton(title: look.title, isOn: look.isOn) { [weak session] in session?.pressChanging() }.help(look.hint).accessibilityHint(look.hint)
                        }
                    }
                }
                if let fault = model.fault { ProcessLabWrong(text: fault) } else if let said = model.problem {
                    Text(verbatim: said).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(said)
                }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).frame(maxWidth: .infinity, alignment: .leading)
            .background(Neon.card).overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
    }
}

struct ProcessLabSmallPanelRow: View {
    let model: ProcessLabSmallPanelModel, id: KeptID, row: ProcessLabSmallPanelModel.Row, isInside: Bool

    var body: some View {
        HStack(spacing: sz(6)) {
            // It shows what the tool said: a press alone changes nothing in it.
            Toggle("", isOn: Binding(get: { row.hold.way != nil }, set: { [weak model] _ in model?.switchHold(id) }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden().tint(Neon.blue).disabled(!row.canHold)
                .help(row.hold.hint).accessibilityLabel("Hold \(row.name)").accessibilityHint(row.hold.hint)
            Text(verbatim: row.mark ?? "").font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary).frame(width: sz(10)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: row.name).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail).help(row.name)
                if !row.keys.isEmpty {
                    Text(verbatim: row.keys).font(Neon.font(10)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(row.keysHint).accessibilityLabel("Hotkey \(row.keys)")
                }
            }
            .frame(minWidth: sz(50), maxWidth: .infinity, alignment: .leading)
            Text(verbatim: row.value).monospacedDigit().font(Neon.font(12)).foregroundStyle(Neon.textPrimary).opacity(row.isRead ? 1 : 0.7).lineLimit(1).truncationMode(.tail)
                .layoutPriority(1)          // a long name gives way to the value
                .help(row.hint).accessibilityLabel("Value of \(row.name)").accessibilityValue(row.isRead ? row.value : row.hint)
            ProcessLabField(prompt: "Set to", voice: "New value of \(row.name)\(row.also)", text: model.drafts[id] ?? "", isOn: row.canSet,
                            set: { [weak model] in model?.type(id, $0) }, enter: { [weak model] in model?.set(id) }, escape: { [weak model] in model?.leave(id) })
                .frame(width: sz(76)).disabled(!row.canSet).help(row.canSet ? "Writes this value\(row.also.isEmpty ? "" : ", here\(row.also)") (Return)" : "This value cannot be changed now")
        }
        .padding(.leading, sz(isInside ? 18 : 10)).padding(.trailing, sz(10))
    }
}
