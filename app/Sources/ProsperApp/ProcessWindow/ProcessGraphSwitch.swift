import AppKit

/// #3569: what the person can switch on all graphs at once: in the View menu, and with a right click on a graph. There is one
/// setting, kept in `ProcessFrame.Settings`, for the large windows, the small window and the toolbar.
enum ProcessGraphSwitch: CaseIterable {
    case text, peak, fixed

    var title: String {
        switch self {
        case .text: "Text in Graphs"
        case .peak: "Highest Value"
        case .fixed: "Fixed Scale"
        }
    }
    var tip: String {
        switch self {
        case .text: "The numbers that stand in the graphs. Off: point at a graph to read it"
        case .peak: "A mark with its number at the highest value of each large graph"
        case .fixed: "Each graph goes up to the whole: all cores, all memory, all room for swap. Off: as high as its own highest value. "
            + "Bytes a second, watts and the like have no whole and stay as they are"
        }
    }
    var path: WritableKeyPath<ProcessFrame.Settings, Bool> {
        switch self {
        case .text: \.graphsHaveText
        case .peak: \.graphsHavePeak
        case .fixed: \.graphsAreFixed
        }
    }

    static let isAlways = "The scale of this graph is always fixed", hasNone = "There is no whole for this graph: its scale follows its highest value"

    /// Why it changes nothing on this graph, or nil. The entry is grey then, and its tick is that of all graphs all the same.
    func refusal(_ data: ProcessGraphData) -> String? {
        guard self == .fixed, data.most == nil else { return nil }
        if case .fixed = data.scale { return Self.isAlways }
        return Self.hasNone
    }

    @MainActor var isOn: Bool {
        switch self {
        case .text: ProcessGraphStyle.shown.hasText
        case .peak: ProcessGraphStyle.shown.hasPeak
        case .fixed: ProcessGraphStyle.shown.isFixed
        }
    }

    /// The right click on a graph. Made anew each time it opens.
    @MainActor static func menu(_ data: ProcessGraphData) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        add(to: menu, data)
        return menu
    }

    @MainActor static func add(to menu: NSMenu, _ data: ProcessGraphData) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        for one in allCases {
            let item = ProcessMenuItem(title: one.title) { ProcessGraphStyle.turn(one) }
            let why = one.refusal(data)
            (item.state, item.isEnabled, item.toolTip) = (one.isOn ? .on : .off, why == nil, why ?? one.tip)
            menu.addItem(item)
        }
    }
}
