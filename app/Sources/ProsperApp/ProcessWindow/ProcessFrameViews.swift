import SwiftUI

/// #3094: System and View. While the toolbar is hidden the search field stands at the right end of this row.
struct ProcessMenuRow: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessInspectorModel
    @ObservedObject var frame: ProcessFrame

    var body: some View {
        ProcessBarLayout {
            ProcessStrip(kind: .menus, items: ProcessMenu.all.map { ProcessStripItem(id: $0.name, title: $0.name, tip: "The \($0.name) menu", opensMenu: true) },
                         generation: liveTheme.generation, model: model) { [weak model] id, view in
                guard let model, let menu = ProcessMenu.all.first(where: { $0.name == id }) else { return }
                model.frame.popUp(ProcessMenu.menu(menu.entries(in: model), in: model), view)
            }
            if !frame.settings.showsToolbar {
                if frame.isOnServices { ServiceSearchStatus(list: frame.services.list) } else { ProcessSearchStatus(model: model) }
                if frame.isOnServices { ServiceSearchField(model: model, list: frame.services.list) } else { ProcessSearchField(model: model) }
            }
        }
        .padding(.horizontal, sz(4))
        .background(Neon.card)
    }
}

struct ProcessToolbar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel
    @ObservedObject var actions: ProcessActions
    @ObservedObject var frame: ProcessFrame

    var body: some View {
        let graphs = Self.graphs(frame.settings)
        ProcessBarLayout(graphs: graphs.count) {
            ProcessStrip(kind: .tools, items: Self.items(model), graphs: graphs, generation: liveTheme.generation, model: model) { [weak model] id, _ in
                let all = ProcessCommand.tools.map(\.command) + ProcessToolGraph.names.map { .systemInfo($0) }
                if let model, let command = all.first(where: { Self.id($0) == id }) { command.run(in: model) }
            }
            if frame.isOnServices { ServiceSearchStatus(list: frame.services.list) } else { ProcessSearchStatus(model: model) }
            if frame.isOnServices { ServiceSearchField(model: model, list: frame.services.list) } else { ProcessSearchField(model: model) }
        }
        .padding(.horizontal, sz(4))
        .background(Neon.card)
    }

    static func id(_ command: ProcessCommand) -> String { "\(command)" }

    /// #3133: those that are switched on.
    static func graphs(_ settings: ProcessFrame.Settings) -> [ProcessStripItem] {
        ProcessToolGraph.names.filter { !settings.graphsOff.contains($0) }.map {
            ProcessStripItem(id: id(.systemInfo($0)), title: $0, tip: "Opens System Information")
        }
    }

    static func items(_ model: ProcessInspectorModel) -> [ProcessStripItem] {
        ProcessCommand.tools.map { tool in
            let look = tool.command.look(in: model)
            return ProcessStripItem(id: id(tool.command), title: look.title, tip: look.tip, symbol: look.symbol, showsText: tool.showsText,
                                    isEnabled: look.isEnabled, isOn: look.isOn, isDragged: tool.command == .findWindow, line: tool.line)
        }
    }
}

struct ProcessTabRow: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessInspectorModel
    @ObservedObject var frame: ProcessFrame

    var body: some View {
        ProcessStrip(kind: .tabs, items: frame.tabs.map {
            ProcessStripItem(id: $0.name, title: $0.name, tip: "\($0.name) (Control-Tab: the next tab)", isOn: $0.name == frame.tab.name)
        }, generation: liveTheme.generation, model: model) { [weak frame] id, _ in frame?.change { $0.tab = id } }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1).allowsHitTesting(false) }
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1).allowsHitTesting(false) }
    }
}

/// A row with the strip at the left, then the count of the search, then its field at the right end. The field is as wide
/// as it should be where there is room; it gives way first, down to its least width, and then the strip does.
struct ProcessBarLayout: Layout {
    /// #3133: how many graphs the strip would show at its right end.
    var graphs = 0
    static var field: CGFloat { sz(295) }
    static var leastField: CGFloat { sz(150) }
    private static var gap: CGFloat { sz(6) }
    private var gap: CGFloat { Self.gap }

    /// #3133: a graph stands there only where all buttons do and the field keeps `ProcessToolGraph.field`. Beyond that the
    /// field grows first, and the strip has the rest.
    /// #3151: by the room without a count beside the field: that one comes and changes while the person types, and takes its
    /// width from the field, not from a graph.
    static func widths(room: CGFloat, strip: CGFloat, status: CGFloat, graphs: Int = 0) -> (strip: CGFloat, field: CGFloat) {
        let seen = ProcessToolGraph.fitting(graphs, room: room - strip - min(status, gap) - ProcessToolGraph.field - 0.5)   // `fitting` forgives 0.5
        if seen > 0 {
            let field = min(Self.field, max(leastField, room - strip - status - CGFloat(seen) * (ProcessToolGraph.least + ProcessToolGraph.gap)))
            return (room - field - status, field)
        }
        let field = min(Self.field, max(leastField, room - strip - status))
        return (max(min(strip, room - field - status), 0), field)
    }

    private func status(_ subviews: Subviews) -> CGFloat {
        guard subviews.count == 3 else { return 0 }
        let width = subviews[1].sizeThatFits(.unspecified).width
        return gap + (width > 0 ? width + gap : 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let strip = subviews.first?.sizeThatFits(.unspecified) else { return .zero }
        let least = subviews.count == 3 ? strip.width + status(subviews) + Self.field : strip.width
        return CGSize(width: proposal.replacingUnspecifiedDimensions(by: CGSize(width: least, height: 0)).width, height: strip.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let strip = subviews.first else { return }
        guard subviews.count == 3, let field = subviews.last else {
            return strip.place(at: bounds.origin, proposal: .init(width: bounds.width, height: bounds.height))
        }
        let status = status(subviews)
        let widths = Self.widths(room: bounds.width, strip: strip.sizeThatFits(.unspecified).width, status: status, graphs: graphs)
        strip.place(at: bounds.origin, proposal: .init(width: widths.strip, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.maxX - widths.field - gap, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        field.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .init(width: widths.field, height: bounds.height))
    }
}

/// One thin row at the bottom: the Mac's numbers, how many processes, how many are selected, and how often it is read.
struct ProcessStatusBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel
    @ObservedObject var actions: ProcessActions
    @ObservedObject var numbers: ProcessStatusNumbers
    @ObservedObject var frame: ProcessFrame
    @ObservedObject var services: ProcessServicesLive
    /// For its option that hides those of Apple.
    @ObservedObject var list: PlainList

    init(model: ProcessInspectorModel) {
        self.model = model
        actions = model.actions
        numbers = model.frame.numbers
        frame = model.frame
        services = model.frame.services
        list = model.frame.services.list
    }

    struct Field: Equatable, Identifiable {
        let id: String, text: String, tip: String
    }

    /// #3148: on the tab Services: how many of them, in place of what is about the list of processes; its words give way
    /// after the free memory, then the rest.
    static func fields(_ numbers: ProcessStatusNumbers, _ services: ProcessServicesLive, on: Set<ProcessStatusField> = ProcessStatusField.usual, less: Int) -> [Field] {
        let mac = on.subtracting(ProcessStatusField.ofTheList), free = mac.contains(.free) ? 1 : 0
        let gone = min(less, free) + max(less - free - 2, 0), length = min(max(less - free, 0), 2)
        return fields(numbers, selected: 0, on: mac, less: gone) + (on.contains(.count) ? [services.field(length: length)] : [])
    }

    var body: some View {
        HStack(spacing: 0) {
            let on = frame.settings.fields
            ViewThatFits(in: .horizontal) {
                ForEach(0...(frame.isOnServices ? Self.going(on.subtracting(ProcessStatusField.ofTheList)).count + 2 : Self.going(on).count), id: \.self) { less in
                    HStack(spacing: 0) {
                        ForEach(frame.isOnServices ? Self.fields(numbers, services, on: on, less: less) : Self.fields(numbers, selected: actions.selection.count, on: on, less: less)) { field in
                            SystemField(field: field, model: model) { text(field.text) }
                            line
                        }
                    }
                }
            }
            .layoutPriority(1)                  // before the empty room beside it
            Spacer(minLength: 0)
            text(model.refresh.text).help("How often the list is read. The View menu changes it.")
                .accessibilityLabel(model.refresh.spoken)
        }
        .frame(height: sz(20))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Status bar")
        .overlay {
            ProcessRightClick { [weak model] in model.flatMap { $0.isAsking ? nil : ProcessMenu.menu(ProcessMenu.fields, in: $0) } }
        }
    }

    private func text(_ text: String) -> some View {
        Text(text).font(Neon.font(11)).monospacedDigit().foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            .padding(.horizontal, sz(7))
    }
    private var line: some View { Rectangle().fill(Neon.stroke).frame(width: 1, height: sz(12)) }
}

/// The tab Processes: the table, and the words of an empty search over it.
struct ProcessListTab: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessInspectorModel

    var body: some View {
        ProcessTableView(model: model, generation: liveTheme.generation).overlay { ProcessSearchEmpty(model: model) }
    }
}
