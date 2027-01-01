import AppKit

/// #3094: everything the Process Inspector's menus and buttons do. Each one says how it looks now, and does its work, in
/// one place; `ProcessMenu` and `ProcessToolList` say where it stands.
enum ProcessCommand: Hashable {
    case settings, close
    /// #3167: the list of the open tab.
    case save
    case columns, colours, refresh, every(ProcessInterval), automatic, mode(RowSearch.Mode), toolbar, statusBar, onTop
    case options, end, forceEnd, details, pause
    /// #3103, #3169
    case stuck, notes
    /// #3234: the list of every window of the Mac.
    case windows
    /// #3430: what started and ended.
    case log
    /// #3235
    case stacks
    /// #3375: who has this file open.
    case findFiles
    /// #3100: at this page; nil: where it was left.
    case systemInfo(String?)
    /// #3133: this small graph in the toolbar.
    case graph(String)
    /// #3361: of all graphs.
    case classicGraphs
    /// #3569: what stands in all graphs; the totals in the header.
    case graphs(ProcessGraphSwitch), headerTotals
    /// #3124
    case hide(ProcessHideRule), collapse, expand, tree(ProcessTreeOption), scrollToNew, field(ProcessStatusField)
    /// #3148: an option of the tab Services, by its name.
    case services(ServiceOption)
    /// #3374: likewise of the tab Network.
    case network(NetworkOption)
    /// #3370
    case grouping(ServiceGrouping)
    /// #3150: from a window on the screen to its program.
    case findWindow
    /// #3170: the panel for the toolbar; this many percent; the Mac's own program.
    case customize, opacity(Int), activityMonitor
    /// #3180, #3181, #3184: asks for an address or a name.
    case ping, trace, whois
    /// #3678: of the tab Network.
    case closeConnection
    /// #3238: the search box stands there; the window starts in it; and what Command-F does.
    case searchBox, startInSearch, find
    /// #3233
    case tipArguments
    /// #3202: only in a build that has the helper.
    case allFacts
    /// #3561: only in a build that has the memory tool.
    case memoryContents
    /// #3538
    case fullScreen
    /// #3543: see `ProcessEndRule`; this many seconds.
    case asksToEnd, markTime(Int)

    /// #3148: these are about the programs, columns, colours, rules and search of the tab Processes.
    private var isOfProcesses: Bool {
        switch self {
        case .columns, .colours, .headerTotals, .mode, .hide, .collapse, .expand, .tree, .scrollToNew, .tipArguments, .end, .forceEnd, .details, .stuck, .stacks: true
        default: false
        }
    }

    struct Look: Equatable {
        var title: String
        var tip: String
        var symbol: String?
        var isEnabled = true
        /// nil: not a thing that is on or off.
        var isOn: Bool?
        /// With Command, shown in a menu; a capital letter also with Shift. Command-P works only while the table has the keys, so no menu shows it.
        var key = ""
        /// #3538: and with Control.
        var isControlKey = false
    }

    @MainActor
    func look(in model: ProcessInspectorModel) -> Look {
        var look = usualLook(in: model)
        guard isOfProcesses, model.frame.otherList != nil else { return look }
        look.isEnabled = false
        look.tip = self == .columns ? "Right-click the header of the list to choose its columns" : "Only for the tab Processes"
        return look
    }

    @MainActor
    private func usualLook(in model: ProcessInspectorModel) -> Look {
        let frame = model.frame.settings, actions = model.actions, selection = actions.selection
        func ending(_ title: String, _ tip: String, _ symbol: String) -> Look {
            let why = selection.count == 0 ? "\(title): select a program first" : selection.refusal.map { "\(title) is not possible: \($0)" }
            return Look(title: title + "\u{2026}", tip: why ?? "\(title): \(tip)", symbol: symbol, isEnabled: selection.canEnd)
        }
        switch self {
        case .settings: return Look(title: "Settings\u{2026}", tip: "Open the settings of the Process Inspector")
        case .save:
            let isEmpty = model.frame.otherList?.visible.isEmpty ?? model.rows.isEmpty
            if model.frame.otherList?.isPrivate == true { return Look(title: "Save\u{2026}", tip: "Save is not possible: this list is not written to a file", symbol: "square.and.arrow.down", isEnabled: false, key: "s") }     // #3661
            return Look(title: "Save\u{2026}", tip: isEmpty ? ProcessListSaver.none : "Write the list of this tab to a file, as it is shown (\u{2318}S)", symbol: "square.and.arrow.down", isEnabled: !isEmpty, key: "s")
        case .options: return Look(title: "Options", tip: "Open the settings of the Process Inspector", symbol: "gearshape")
        case .close: return Look(title: "Close Window", tip: "Close this window", key: "w")
        case .systemInfo:
            return Look(title: "System Information", tip: "Graphs of the processor, the memory and the disks (\u{2318}I)", symbol: "chart.xyaxis.line", key: "i")
        case .stuck:
            let isOne = selection.count == 1 && actions.stuck != nil
            return Look(title: ProcessStuckWindows.menuTitle, tip: isOne ? "Look at the selected program for a second and say what it waits for" : "Why Is It Stuck: select one program first", symbol: "hourglass", isEnabled: isOne)
        case .stacks:
            let why = actions.stacks == nil ? "Search Stacks is not here" : ProcessStackSearchWindow.refusal(selection.count)
            return Look(title: ProcessStackSearchWindow.menuTitle, tip: why ?? "Look at each of the selected programs for a second and find a function, a library or a thread in their stacks", symbol: "text.magnifyingglass", isEnabled: why == nil)
        case .notes: return Look(title: ProcessNoteWindow.title + "\u{2026}", tip: "Every program that you gave a comment, a highlight or a rule, also those that do not run", symbol: "text.bubble")
        case .findWindow: return Look(title: "Find Window", tip: ProcessWindowFinder.tip, symbol: "scope")
        case .windows: return Look(title: ProcessWindowListWindow.title + "\u{2026}", tip: "Every window of this Mac, with its app, its size and its screen", symbol: "macwindow.on.rectangle")
        case .log: return Look(title: ProcessLogWindow.title + "\u{2026}", tip: "What started and ended while the Process Inspector was open", symbol: "list.bullet.rectangle")
        case .findFiles: return Look(title: ProcessFileFinderWindow.title + "\u{2026}", tip: "Which of your programs has this file or folder open (\u{21E7}\u{2318}F)", symbol: "doc.text.magnifyingglass", key: "F")
        case .columns: return Look(title: "Columns\u{2026}", tip: "Choose the columns and their order", symbol: "rectangle.split.3x1")
        case .colours: return Look(title: "Row Colours\u{2026}", tip: "What the colours of the rows mean, and which are on", symbol: "paintpalette")
        case .refresh:
            return Look(title: "Refresh", tip: "Read the list now (\u{2318}R)", symbol: "arrow.clockwise", key: "r")
        case .every(let interval):
            return Look(title: "Every \(interval.title)", tip: "How often the list is read", isOn: model.refresh.interval == interval)
        case .automatic:
            return Look(title: "Refresh Automatically", tip: "Off: the list stands still (\u{2318}P in the table)", isOn: !model.refresh.isPaused)
        case .pause:
            return Look(title: "Pause", tip: model.refresh.isPaused ? "Paused. Press to read the list again (\u{2318}P in the table)"
                            : "Pause: stop reading the list (\u{2318}P in the table)",
                        symbol: "pause.fill", isOn: model.refresh.isPaused)
        case .mode(let mode):
            return Look(title: mode.rawValue, tip: "How the search text is read", isOn: model.search.modes.contains(mode))
        case .toolbar: return Look(title: "Show Toolbar", tip: "Without it the search field stands beside the menus", isOn: frame.showsToolbar)
        case .searchBox:
            return Look(title: "Search Box", tip: "Off: its room is for the buttons, and \u{2318}F brings it for one search", isOn: frame.hasSearchBox)
        case .startInSearch:
            return Look(title: "Start in the Search Box", tip: "This window opens with the keys in the search box, so you can type at once", isOn: frame.startsInSearch)
        case .find: return Look(title: "Find", tip: "Type in the search box (\u{2318}F)", symbol: "magnifyingglass")
        case .graphs(let one): return Look(title: one.title, tip: one.tip, isOn: frame[keyPath: one.path])
        case .headerTotals:
            return Look(title: "Totals in the Header", tip: "The number of all programs together under the title of each column", isOn: frame.hasHeaderTotals)
        case .classicGraphs:
            return Look(title: "Classic Graph Colours", tip: "All graphs in bright colours on a black ground, or on a light one in a light theme", isOn: frame.hasClassicGraphs)
        case .graph(let name):
            return Look(title: name, tip: "A small graph in the toolbar, where there is room for it", isOn: ProcessToolGraph.isOn(name, frame))
        case .services(let option):
            let one = ServiceOption.all.first { $0.id == option.rawValue }
            return Look(title: one?.title ?? "", tip: one?.hint ?? "", isOn: model.frame.services.list.isOn(option.rawValue))
        case .network(let option):
            return Look(title: option.title, tip: NetworkOption.all.first { $0.id == option.rawValue }?.hint ?? "", isOn: model.frame.network.list.isOn(option.rawValue))
        case .grouping(let one): return Look(title: one.title, tip: one.hint, isOn: model.frame.services.list.group == one.column)
        case .hide(let rule): return Look(title: rule.title, tip: rule.tip, isOn: frame.hides.contains(rule))
        case .collapse, .expand:
            let title = self == .collapse ? "Collapse All" : "Expand All", isTree = model.tree.isTree
            let tip = self == .collapse ? "Close every branch of the tree" : "Open every branch of the tree"
            return Look(title: title, tip: isTree ? tip : "\(title): the list is sorted by a column. Click its title until the arrow is gone, or switch on \(ProcessTreeOption.children.title) in the View menu",
                        symbol: self == .collapse ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", isEnabled: isTree)
        case .tree(let option): return Look(title: option.title, tip: option.tip, isOn: frame[keyPath: option.path])
        case .scrollToNew:
            return Look(title: "Scroll to New Processes", tip: "Show the row of a program that has just started, while you do nothing in the list", isOn: frame.scrollsToNew)
        case .tipArguments:
            return Look(title: "Arguments in the Tip", tip: "Point at a name to see what the program was started with. " + ProcessArgumentWords.secret, isOn: frame.tipsArguments)
        case .field(let field): return Look(title: field.title, tip: field.tip, isOn: frame.fields.contains(field))
        case .statusBar: return Look(title: "Show Status Bar", tip: "The Mac's own numbers at the bottom", isOn: frame.showsStatusBar)
        case .onTop: return Look(title: "Keep on Top", tip: "Keep this window above the windows of other apps", symbol: "pin", isOn: frame.isOnTop)
        case .fullScreen:
            let isFull = model.frame.isFull()
            return Look(title: isFull ? "Exit Full Screen" : "Enter Full Screen", tip: isFull ? "Back to the size from before (Esc)" : "This window alone on the whole screen (\u{2303}\u{2318}F)", key: "f", isControlKey: true)
        case .asksToEnd: return Look(title: ProcessEndRule.title, tip: "Off: End, Suspend and a lower priority act at once on one ordinary program of yours. " + ProcessEndRule.stillAsked, isOn: frame.asksToEnd)
        case .markTime(let seconds): return Look(title: ProcessMarkTime.title(seconds), tip: "How long the row of a program that has just started or ended keeps its colour", isOn: frame.markSeconds == seconds)
        case .customize:
            return Look(title: "Customize Toolbar\u{2026}", tip: frame.showsToolbar ? "Choose the buttons, their order and their texts" : "The toolbar is hidden. Switch on Show Toolbar first",
                        isEnabled: frame.showsToolbar)
        case .opacity(let percent):
            return Look(title: percent == ProcessFrame.Settings.opaque ? "Opaque" : "\(percent)%", tip: "How solid this window is. Below 100% what is behind it shows through", isOn: frame.opacity == percent)
        case .ping: return Look(title: "Ping Address\u{2026}", tip: "Ask a computer for an answer every second, and see how long it takes")
        case .trace: return Look(title: "Traceroute Address\u{2026}", tip: "Show the routers between this Mac and a computer, and how long each takes to answer")
        case .whois: return Look(title: "Whois Address\u{2026}", tip: "Ask public whois servers who holds an address or a name")
        case .closeConnection:
            let entry = model.frame.network.closeEntry()
            return Look(title: entry.title, tip: entry.hint, isEnabled: entry.isEnabled)
        case .activityMonitor: return Look(title: "Open Activity Monitor", tip: "The program of macOS that shows what runs")
        case .allFacts:
            let state = model.frame.helper.state
            return Look(title: ProcessHelperSwitch.title + (state.canTurnOff ? "" : "\u{2026}"), tip: state.tip, symbol: ProcessHelperSwitch.symbol, isEnabled: !state.isBusy, isOn: state.isOn)
        case .memoryContents: return Look(title: ProcessMemoryPanel.title + "\u{2026}", tip: ProcessMemoryPanel.tip, isOn: model.frame.memory.isOn)
        case .end: return ending("End", "ask the selected programs to quit (\u{2318}\u{232B})", "xmark.circle")
        case .forceEnd: return ending("Force End", "end the selected programs at once (\u{2325}\u{2318}\u{232B})", "exclamationmark.octagon")
        case .details:
            let isOpen = actions.isCardOpen, title = isOpen ? "Hide Details" : "Show Details"
            // Open with nothing selected any more, it can still be closed.
            return Look(title: title, tip: selection.count == 0 && !isOpen ? "\(title): select a program first" : title,
                        symbol: "info.circle", isEnabled: isOpen || selection.count > 0, isOn: isOpen)
        }
    }

    /// Nothing while it is grey, and nothing under a question or a panel.
    @MainActor
    func run(in model: ProcessInspectorModel) {
        guard !model.isAsking, look(in: model).isEnabled else { return }
        let frame = model.frame, actions = model.actions
        switch self {
        case .settings, .options: frame.openSettings()
        case .close: frame.close()
        case .save: model.save()
        case .systemInfo(let page): frame.openSystem(page)
        case .stuck: actions.openStuck(actions.selected)
        case .stacks: actions.openStacks(actions.selected)
        case .notes: frame.openNotes()
        case .windows: frame.openWindows()
        case .log: frame.openLog()
        case .findFiles: frame.openFindFiles()
        case .findWindow: frame.finder.begin(in: model, isHeld: false)
        case .columns: model.choice.openChooser()
        case .colours: model.choice.openColours()
        case .refresh: if frame.isOnServices { frame.services.ask(isFull: true) } else if frame.isOnNetwork { frame.network.ask() } else if frame.isOnDisk { frame.disk.renew() } else { model.refreshNow() }
        case .services(let option): frame.services.list.turn(option.rawValue)
        case .network(let option): frame.network.list.turn(option.rawValue)
        case .grouping(let one): frame.services.list.set(group: one.column)
        case .every(let interval): model.choose(interval)
        case .automatic, .pause: model.togglePause()
        case .mode(let mode): model.toggle(mode)
        case .toolbar:
            model.focusTable?(false)            // the search field moves to another row, and would drop the keys
            frame.change { $0.showsToolbar.toggle() }
        case .searchBox: model.turnSearchBox()
        case .startInSearch: frame.change { $0.startsInSearch.toggle() }
        case .find: model.find()
        case .classicGraphs: frame.change { $0.hasClassicGraphs.toggle() }
        case .graphs(let one): frame.change { $0[keyPath: one.path].toggle() }
        case .headerTotals: model.turnHeaderTotals()
        case .graph(let name): frame.change { ProcessToolGraph.turn(name, &$0) }
        case .hide(let rule):
            frame.change { $0.hides.formSymmetricDifference([rule]) }
            model.hidesChanged()
            model.announce("\(rule.title), \(frame.settings.hides.contains(rule) ? "on" : "off")")
        case .collapse: model.setAllOpen(false)
        case .expand: model.setAllOpen(true)
        case .tree(let option):
            frame.change { $0[keyPath: option.path].toggle() }
            model.treeOptionsChanged()
            model.announce("\(option.title), \(frame.settings[keyPath: option.path] ? "on" : "off")")
        case .scrollToNew: frame.change { $0.scrollsToNew.toggle() }
        case .tipArguments:
            frame.change { $0.tipsArguments.toggle() }
            model.point(at: nil)
        case .field(let field):
            frame.change { $0.fields.formSymmetricDifference([field]) }
            model.fieldsChanged()
        case .statusBar: frame.change { $0.showsStatusBar.toggle() }
        case .onTop: frame.change { $0.isOnTop.toggle() }
        case .fullScreen: frame.turnFull()
        case .asksToEnd:
            let isOn = !frame.settings.asksToEnd
            frame.change { $0.asksToEnd = isOn }
            frame.services.actions.forget(ProcessEndRule.noteID)
            // A line that every tab has, and VoiceOver says it.
            if isOn { model.announce("\(ProcessEndRule.title), on") } else { frame.services.actions.tell(ProcessEndRule.noteID, ProcessEndRule.stillAsked) }
        case .markTime(let seconds): frame.change { $0.markSeconds = seconds }
        case .customize: model.choice.openToolbar()
        case .ping: model.choice.openAddress(.ping)
        case .trace: model.choice.openAddress(.trace)
        case .whois: model.choice.openAddress(.whois)
        case .closeConnection: frame.network.closeEntry().run()
        case .opacity(let percent): frame.change { $0.opacity = percent }
        case .allFacts: if frame.helper.state.canTurnOff { frame.helper.turnOff() } else { model.choice.openHelper() }
        case .memoryContents: model.choice.openMemory()
        case .activityMonitor:
            frame.services.actions.forget(ProcessActivityMonitor.noteID)
            frame.openActivityMonitor { [weak model] in
                if let why = $0 { model?.frame.services.actions.tell(ProcessActivityMonitor.noteID, "Activity Monitor was not opened: \(why)") }
            }
        case .end: actions.ask(force: false, actions.selected)
        case .forceEnd: actions.ask(force: true, actions.selected)
        case .details: actions.toggleCard()
        }
    }
}

/// #3196: the options of the tree in the View menu, in their order there.
enum ProcessTreeOption: CaseIterable {
    case children, roots, atStart, sums

    var title: String {
        switch self {
        case .children: "Sort Child Processes"
        case .roots: "Sort Root Processes"
        case .atStart: "Collapse All at Start"
        case .sums: "Include Hidden Programs in a Closed Branch"
        }
    }
    var tip: String {
        switch self {
        case .children: "The list stays a tree when you sort by a column: the programs below each program are put in that order"
        case .roots: "The first level of the tree is sorted too. It counts together with \(Self.children.title); without that the sorted list is flat"
        case .atStart: "Every branch is closed when this window opens. A window that is open stays as it is"
        case .sums: "CPU, memory, disk and other numbers of a closed branch are the sum of the program and all below it"
        }
    }
    var path: WritableKeyPath<ProcessFrame.Settings, Bool> {
        switch self {
        case .children: \.sortsChildren
        case .roots: \.sortsRoots
        case .atStart: \.foldsAtStart
        case .sums: \.sumsClosed
        }
    }
}

/// The row of menus, as data.
struct ProcessMenu {
    indirect enum Entry {
        case command(ProcessCommand), line, below(String, [Entry])
    }
    let name: String
    let entries: [Entry]

    /// #3148: the View menu has the options of the tab Services while that is shown.
    @MainActor
    func entries(in model: ProcessInspectorModel) -> [Entry] {
        if name == "Tools" {
            let entries = entries + (model.frame.isOnNetwork ? [.line, .command(.closeConnection)] : [])      // #3678
            let more = (model.frame.helper.state != .absent ? [Entry.command(.allFacts)] : [])     // #3202
                + (model.frame.memory.isOffered ? [.command(.memoryContents)] : [])     // #3561
            return more.isEmpty ? entries : entries + [.line] + more
        }
        if name == "View", model.frame.isOnNetwork { return NetworkOption.allCases.map { .command(.network($0)) } + [.line] + entries }     // #3374
        return name == "View" && model.frame.isOnServices ? ServiceOption.allCases.map { .command(.services($0)) } + [Self.groupings, .line] + entries : entries
    }

    /// #3370
    static let groupings = Entry.below("Group by", ServiceGrouping.allCases.map { .command(.grouping($0)) })

    /// #3133: also in the right-click menu of the toolbar.
    static let graphs = ProcessToolGraph.all.map { Entry.command(.graph($0)) }
    static let ofToolbar = graphs + [.line, inGraphs, .command(.classicGraphs), .command(.customize)]
    /// #3569
    static let inGraphs = Entry.below("Graphs", ProcessGraphSwitch.allCases.map { .command(.graphs($0)) })

    /// #3124: of the list; and the right-click menu of the status bar.
    static let list = ProcessHideRule.allCases.map { Entry.command(.hide($0)) } + [.command(.collapse), .command(.expand)]
        + ProcessTreeOption.allCases.map { .command(.tree($0)) } + [.command(.scrollToNew), .command(.tipArguments)]
    static let fields = ProcessStatusField.allCases.map { Entry.command(.field($0)) }

    /// #3543
    static let markTimes = Entry.below("Colour New and Ended Rows For", ProcessMarkTime.choices.map { .command(.markTime($0)) })

    static let all: [ProcessMenu] = [
        ProcessMenu(name: "System", entries: [.command(.save), .line, .command(.settings), .command(.asksToEnd), .line, .command(.close)]),
        ProcessMenu(name: "View", entries: [
            .command(.systemInfo(nil)), .command(.log), .line,
            .command(.columns), .command(.headerTotals), .command(.colours), markTimes, .below("Search Options", RowSearch.Mode.allCases.map { .command(.mode($0)) }), .command(.searchBox), .command(.startInSearch), .line,
        ] + list + ofWindow),
        // #3170
        ProcessMenu(name: "Tools", entries: [.command(.stuck), .command(.stacks), .command(.findWindow), .command(.findFiles), .command(.windows), .command(.notes), .line, .command(.ping), .command(.trace), .command(.whois), .line, .command(.activityMonitor)]),
    ]
    private static let ofWindow: [Entry] = [.line,
            .command(.refresh), .below("Refresh Interval", ProcessInterval.allCases.map { .command(.every($0)) }), .command(.automatic), .line,
            .command(.toolbar), .command(.customize), .below("Toolbar Graphs", graphs), inGraphs, .command(.classicGraphs), .command(.statusBar), .below("Status Bar Fields", fields), .command(.onTop), .command(.fullScreen),
            .below("Opacity", ProcessFrame.Settings.opacities.map { .command(.opacity($0)) }),
    ]

    /// Made anew each time it opens, so it shows what is true then.
    @MainActor
    static func menu(_ entries: [Entry], in model: ProcessInspectorModel) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .line: menu.addItem(.separator())
            case .below(let title, let entries):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = Self.menu(entries, in: model)
                menu.addItem(item)
            case .command(let command):
                let look = command.look(in: model)
                let item = ProcessMenuItem(title: command == .refresh ? "Refresh Now" : look.title) { [weak model] in
                    if let model { command.run(in: model) }
                }
                item.isEnabled = look.isEnabled
                item.state = look.isOn == true ? .on : .off
                item.toolTip = command == .findWindow ? ProcessWindowFinder.menuTip : look.tip
                item.keyEquivalent = look.key
                if look.isControlKey { item.keyEquivalentModifierMask = [.command, .control] }
                // #3466: the only entry with a symbol: the one of its field in the status bar.
                if command == .allFacts { item.image = look.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) } }
                menu.addItem(item)
            }
        }
        return menu
    }
}
