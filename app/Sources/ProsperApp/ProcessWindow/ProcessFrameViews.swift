import SwiftUI

/// #3094: System, View and Tools. While the toolbar is hidden the search field stands at the right end of this row.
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
            if !frame.settings.showsToolbar, frame.showsSearch {
                if let list = frame.otherList { ServiceSearchStatus(list: list) } else { ProcessSearchStatus(model: model) }
                if let list = frame.otherList { ServiceSearchField(model: model, list: list, words: frame.searchWords).id(frame.tab.name) } else { ProcessSearchField(model: model) }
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
    /// #3170: for Save, Collapse All and Expand All: on this tab and on the tab Services.
    @ObservedObject private var state: ProcessToolState
    @ObservedObject private var services: PlainList
    @ObservedObject private var network: PlainList
    @ObservedObject private var disk: PlainList

    init(model: ProcessInspectorModel, actions: ProcessActions, frame: ProcessFrame) {
        self.model = model
        self.actions = actions
        self.frame = frame
        state = frame.toolState
        services = frame.services.list
        network = frame.network.list
        disk = frame.disk.list
    }

    var body: some View {
        let graphs = Self.graphs(frame.settings)
        ProcessBarLayout(graphs: graphs.count, isNamed: frame.otherList == nil && !model.search.modes.isEmpty,
                         isEmpty: ProcessToolList.shown(frame.settings.tools).isEmpty) {
            ProcessStrip(kind: .tools, items: Self.items(model), graphs: graphs, generation: liveTheme.generation, model: model) { [weak model] id, _ in
                let graph = ProcessToolGraph.all.first { Self.id(.systemInfo($0)) == id }.map { ProcessCommand.systemInfo(ProcessToolGraph.page($0)) }
                if let model, let command = graph ?? ProcessTool.allCases.map(\.command).first(where: { Self.id($0) == id }) { command.run(in: model) }
            }
            if frame.showsSearch {
                if let list = frame.otherList { ServiceSearchStatus(list: list) } else { ProcessSearchStatus(model: model) }
                if let list = frame.otherList { ServiceSearchField(model: model, list: list, words: frame.searchWords).id(frame.tab.name) } else { ProcessSearchField(model: model) }
            }
        }
        .padding(.horizontal, sz(4))
        .background(Neon.card)
    }

    static func id(_ command: ProcessCommand) -> String { "\(command)" }

    /// #3133: those that are switched on.
    static func graphs(_ settings: ProcessFrame.Settings) -> [ProcessStripItem] {
        ProcessToolGraph.all.filter { ProcessToolGraph.isOn($0, settings) }.map {
            ProcessStripItem(id: id(.systemInfo($0)), title: $0, tip: "Opens System Information")
        }
    }

    static func items(_ model: ProcessInspectorModel) -> [ProcessStripItem] {
        let frame = model.frame.settings
        return ProcessToolList.shown(frame.tools).map { tool, line in
            let look = tool.command.look(in: model)
            return ProcessStripItem(id: id(tool.command), title: look.title, tip: look.tip, symbol: look.symbol,
                                    showsText: frame.toolLabels == .all || frame.toolLabels == .selected && tool.isNamed,
                                    isEnabled: look.isEnabled, isOn: look.isOn, isDragged: tool == .findWindow, line: line)
        }
    }
}

struct ProcessTabRow: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessInspectorModel
    @ObservedObject var frame: ProcessFrame

    var body: some View {
        ProcessStrip(kind: .tabs, items: frame.tabs.map {
            ProcessStripItem(id: $0.name, title: $0.name, tip: "\($0.name) (Control-Tab: the next tab)\nTo move it, drag it or right-click it", isOn: $0.name == frame.tab.name)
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
    /// #3170: a mode of the search is on, and its name stands in the field.
    var isNamed = false
    /// #3170: a toolbar without a button has the room beside the field all the same: a right click there opens its menu.
    var isEmpty = false
    static var field: CGFloat { sz(295) }
    static var leastField: CGFloat { sz(150) }
    private static var gap: CGFloat { sz(6) }
    /// "1234 of 1234 shown", with the gaps beside it.
    static var count: CGFloat { sz(130) + 2 * gap }
    private var gap: CGFloat { Self.gap }

    /// #3133: a graph stands there only where all buttons do and the field keeps `ProcessToolGraph.field`. Beyond that the
    /// field grows first, and the strip has the rest.
    /// #3151: by the room without a count beside the field: that one comes and changes while the person types, and takes its
    /// width from the field, not from a graph.
    /// #3170: while a mode is on a graph gives way to its name in the field, beside a count of usual length: whether there
    /// is a count or not, so that this too moves when the person chooses a mode and never while they type.
    static func widths(room: CGFloat, strip: CGFloat, status: CGFloat, graphs: Int = 0, isNamed: Bool = false) -> (strip: CGFloat, field: CGFloat) {
        var seen = ProcessToolGraph.fitting(graphs, room: room - strip - min(status, gap) - ProcessToolGraph.field - 0.5)   // `fitting` forgives 0.5
        if isNamed { seen = min(seen, ProcessToolGraph.fitting(graphs, room: room - strip - count - ProcessSearchField.named - 0.5)) }
        if seen > 0 {
            let field = min(Self.field, max(leastField, room - strip - status - CGFloat(seen) * (ProcessToolGraph.least + ProcessToolGraph.gap)))
            // The strip shows what fits in it: the room that would bring the next graph back is the field's.
            let over = isNamed && seen < graphs ? room - strip - status - CGFloat(seen + 1) * (ProcessToolGraph.least + ProcessToolGraph.gap) + 1 : 0
            return (room - max(field, over) - status, max(field, over))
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
        let widths = Self.widths(room: bounds.width, strip: strip.sizeThatFits(.unspecified).width, status: status, graphs: graphs, isNamed: isNamed)
        let whole = isEmpty ? max(bounds.width - widths.field - status, 0) : widths.strip
        strip.place(at: bounds.origin, proposal: .init(width: whole, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.maxX - widths.field - gap, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        field.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .init(width: widths.field, height: bounds.height))
    }
}

/// #3374: a tab that has a field of its own in the status bar. `length`: 0 is the longest text, 2 the shortest.
@MainActor
protocol ProcessTabField {
    func field(length: Int) -> ProcessStatusBar.Field
}

/// One thin row at the bottom: the Mac's numbers, how many processes, how many are selected, and how often it is read.
struct ProcessStatusBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessInspectorModel
    @ObservedObject var actions: ProcessActions
    @ObservedObject var numbers: ProcessStatusNumbers
    @ObservedObject var frame: ProcessFrame
    @ObservedObject var services: ProcessServicesLive
    /// #3374
    @ObservedObject var network: ProcessNetworkLive
    /// #3661
    @ObservedObject var disk: ProcessDiskLive
    /// For its option that hides those of Apple.
    @ObservedObject var list: PlainList
    /// #3202
    @ObservedObject var helper: ProcessHelperSwitch

    init(model: ProcessInspectorModel) {
        self.model = model
        helper = model.frame.helper
        actions = model.actions
        numbers = model.frame.numbers
        frame = model.frame
        services = model.frame.services
        network = model.frame.network
        disk = model.frame.disk
        list = model.frame.services.list
    }

    struct Field: Equatable, Identifiable {
        let id: String, text: String, tip: String
    }

    /// #3148: on the tab Services: how many of them, in place of what is about the list of processes; its words give way
    /// after the free memory, then the rest.
    static func fields(_ numbers: ProcessStatusNumbers, _ tab: any ProcessTabField, on: Set<ProcessStatusField> = ProcessStatusField.usual, less: Int) -> [Field] {
        let mac = on.subtracting(ProcessStatusField.ofTheList), free = mac.contains(.free) ? 1 : 0
        let gone = min(less, free) + max(less - free - 2, 0), length = min(max(less - free, 0), 2)
        return fields(numbers, selected: 0, on: mac, less: gone) + (on.contains(.count) ? [tab.field(length: length)] : [])
    }

    var body: some View {
        HStack(spacing: 0) {
            let on = frame.settings.fields
            let tab: (any ProcessTabField)? = frame.isOnServices ? services as any ProcessTabField : frame.isOnNetwork ? network as any ProcessTabField : frame.isOnDisk ? disk as any ProcessTabField : nil
            let own = tab != nil ? Self.going(on.subtracting(ProcessStatusField.ofTheList)).count + 2 : Self.going(on).count
            ViewThatFits(in: .horizontal) {
                ForEach(0...(own + Self.helperSteps(helper.state)), id: \.self) { less in
                    HStack(spacing: 0) {
                        ForEach(tab.map { Self.fields(numbers, $0, on: on, less: min(less, own)) } ?? Self.fields(numbers, selected: actions.selection.count, on: on, less: min(less, own))) { field in
                            SystemField(field: field, model: model) { text(field.text) }
                            line
                        }
                        if let words = Self.helperText(helper.state, less: less - own) {
                            ProcessHelperField(state: helper.state, choice: model.choice) { text(words, symbol: ProcessHelperSwitch.symbol) }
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

    /// #3202: at the end, after all others have given way: first its words, then the field.
    static func helperSteps(_ state: ProcessHelperSwitch.State) -> Int { state.field == nil ? 0 : state.field == ProcessHelperSwitch.State.shortField ? 1 : 2 }
    static func helperText(_ state: ProcessHelperSwitch.State, less: Int) -> String? {
        guard let whole = state.field, less < helperSteps(state) else { return nil }
        return less <= 0 ? whole : ProcessHelperSwitch.State.shortField
    }

    private func text(_ text: String, symbol: String? = nil) -> some View {
        HStack(spacing: sz(4)) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }     // #3466
            Text(text).monospacedDigit().lineLimit(1).fixedSize()
        }
        .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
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
