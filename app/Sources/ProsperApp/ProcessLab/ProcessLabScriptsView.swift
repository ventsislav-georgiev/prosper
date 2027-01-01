import AppKit
import SwiftUI

/// #3546: left the scripts, right the text of the chosen one, below it what it printed, and beside them the help.
struct ProcessLabScriptsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var scripts: ProcessLabScripts
    static let runHint = "Runs the text as it is now (\u{2318}Return)", stopHint = "Ends the run (\u{2318}.)"
    static let before = "This run is of the text before your change."
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 980 * scale, height: 620 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 700 * scale, height: 360 * scale) }

    enum Act { case rename, duplicate, delete, undoDelete }
    struct Acts: Equatable { let isChosen: Bool, isRead: Bool, deleted: String? }

    var body: some View {
        VStack(spacing: 0) {
            top
            border
            HStack(spacing: 0) {
                left.frame(width: sz(180))
                side
                VStack(spacing: 0) {
                    notes
                    halves
                }
                if scripts.kept.isHelpOpen {
                    side
                    ProcessLabScriptsHelp(scripts: scripts).frame(width: sz(220))
                }
            }
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }
    private var side: some View { Rectangle().fill(Neon.stroke).frame(width: 1) }
    private func say(_ text: String) -> some View { Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary) }

    private var acts: Acts { Acts(isChosen: scripts.chosen != nil, isRead: scripts.chosen?.isRead == true, deleted: scripts.deleted.last.map { ProcessText.shown($0.name) }) }
    private func run(_ act: Act) {
        switch act {
        case .rename: scripts.isRenaming = true
        case .duplicate: scripts.duplicate()
        case .delete: scripts.delete()
        case .undoDelete: scripts.undoDelete()
        }
    }
    @ViewBuilder private static func items(_ acts: Acts, _ run: @escaping (Act) -> Void) -> some View {
        Button("Rename\u{2026}") { run(.rename) }.disabled(!acts.isChosen)
        Button("Duplicate") { run(.duplicate) }.disabled(!acts.isRead)
        Button("Delete") { run(.delete) }.disabled(!acts.isChosen)
        if let name = acts.deleted { Button("Bring Back \u{201C}\(name)\u{201D}") { run(.undoDelete) } }
    }

    private var top: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: "New") { [weak scripts] in scripts?.add() }.help("Makes an empty script (\u{2318}N)")
            StableMenu("processlab.scripts", entries: acts, run: { run($0) }) { Self.items($0, $1) } label: { _ in Text("Script").font(Neon.font(12)) }
                .menuStyle(.borderlessButton).fixedSize().help("Rename, duplicate or delete the chosen script")
            if scripts.isRenaming, let chosen = scripts.chosen {
                ProcessLabScriptsName(name: chosen.name, done: { [weak scripts] in scripts?.rename($0) }, leave: { [weak scripts] in scripts?.isRenaming = false })
                    .id(chosen.id).frame(minWidth: sz(120))
            } else { Spacer(minLength: 0) }
            if let chosen = scripts.chosen {
                let words = chosen.words
                Text(verbatim: words).monospacedDigit().font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .accessibilityLabel("State").accessibilityValue(words)
                if chosen.state.isActive {
                    ProcessButton(title: "Stop", isOn: chosen.state != .stopping) { [weak scripts] in scripts?.stop() }.help(Self.stopHint)
                } else {
                    ProcessButton(title: "Run", isOn: chosen.isRead) { [weak scripts] in scripts?.run() }.help(Self.runHint)
                }
            }
            ProcessButton(title: scripts.kept.isHelpOpen ? "Hide Help" : "Show Help") { [weak scripts] in scripts?.toggleHelp() }.help("The calls a script can make, each with an example")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).frame(minHeight: sz(36)).background(Neon.card)
    }

    private var left: some View {
        VStack(spacing: 0) {
            ProcessLabScriptsListView(scripts: scripts, turn: scripts.turn, generation: liveTheme.generation)
                .overlay { if scripts.items.isEmpty { say("No scripts yet. New makes one.").multilineTextAlignment(.center).padding(sz(12)).allowsHitTesting(false) } }
                .stableContextMenu("processlab.scripts.list", entries: acts, run: { run($0) }) { Self.items($0, $1) }
            if let name = acts.deleted {
                border
                HStack(spacing: sz(6)) {
                    say("Deleted \u{201C}\(name)\u{201D}").lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    ProcessButton(title: "Undo") { [weak scripts] in scripts?.undoDelete() }.help("Brings the script back. That is possible until this window closes.")
                }
                .padding(sz(6)).background(Neon.card)
            }
        }
    }

    /// What is wrong, and what can be done about it.
    @ViewBuilder private var notes: some View {
        if let problem = scripts.problem { note { ProcessLabWrong(text: problem) } }
        if let chosen = scripts.chosen {
            if let isGone = chosen.outside {
                note {
                    ProcessLabWrong(text: isGone ? "The file of this script is gone from the disk. Its text is still here." : "Another program changed this script. The text here is the one from before.")
                    Spacer(minLength: 0)
                    ProcessButton(title: isGone ? "Leave It Out" : "Take the New Text") { [weak scripts] in scripts?.takeOutside() }
                        .help(isGone ? "Takes the script out of the list" : "What you typed here since then is lost")
                    if chosen.isRead {
                        ProcessButton(title: isGone ? "Save It Again" : "Keep Mine") { [weak scripts] in scripts?.keepMine() }.help("Saves the text that is here")
                    }
                }
            } else if let problem = chosen.problem {
                note {
                    ProcessLabWrong(text: chosen.isRead ? "This script is not saved. \(problem.words) The text stays here." : "This script was not opened. \(problem.words)")
                    Spacer(minLength: 0)
                    ProcessButton(title: "Try Again") { [weak scripts] in scripts?.tryAgain() }
                }
            }
            if let why = chosen.whyNot { note { ProcessLabWrong(text: why) } }
            if let unseen = chosen.unseen {
                note {
                    ProcessLabWrong(text: unseen.words)
                    Spacer(minLength: 0)
                    ProcessButton(title: "Go to Line") { [weak scripts] in scripts?.goToUnseen() }
                        .help("The line can read otherwise than it runs").accessibilityLabel("Go to line \(unseen.line + 1)")
                }
            }
            if chosen.written > 0 || chosen.backWords != nil {
                note {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: sz(8)) { backWords(chosen); Spacer(minLength: 0); backButton(chosen) }
                        VStack(alignment: .leading, spacing: sz(4)) { backWords(chosen); backButton(chosen) }
                    }
                }
            }
            if chosen.isOfTextBefore { note { say(Self.before) } }
        }
    }
    static let takeBack = "Take Back What This Script Wrote"
    /// #3592: what the newest run wrote, and the way back.
    private func backWords(_ item: ProcessLabScriptsItem) -> some View {
        let count = item.written.formatted()
        return say(item.backWords ?? (item.written == 1 ? "This script wrote at 1 place." : "This script wrote at \(count) places.")).monospacedDigit().fixedSize(horizontal: false, vertical: true)
    }
    @ViewBuilder private func backButton(_ item: ProcessLabScriptsItem) -> some View {
        if item.written > 0 {
            ProcessButton(title: item.isTakingBack ? "Taking It Back\u{2026}" : Self.takeBack, isOn: !item.isTakingBack) { [weak scripts] in scripts?.takeBack() }
                .help("Puts back what lay at these places before the newest run, where the values of the script still lie. A script that runs is stopped first. What earlier runs wrote stands in Changes.")
        }
    }
    private func note<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(8)) { content() }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).frame(maxWidth: .infinity, alignment: .leading).background(Neon.card)
    }

    private var halves: some View {
        GeometryReader { space in
            let bar = sz(30), high = max(0, space.size.height - bar)
            VStack(spacing: 0) {
                ProcessLabScriptsTextView(scripts: scripts, generation: liveTheme.generation, size: scripts.kept.size)
                    .frame(height: (high * scripts.kept.share).rounded())
                    .overlay { if scripts.chosen == nil { say("Choose a script, or make a new one.").allowsHitTesting(false) } }
                outputBar(space.frame(in: .global), high).frame(height: bar)
                ProcessLabScriptsOutputView(scripts: scripts, generation: liveTheme.generation, size: scripts.kept.size).frame(maxHeight: .infinity)
            }
        }
    }

    private func outputBar(_ all: CGRect, _ high: CGFloat) -> some View {
        HStack(spacing: sz(8)) {
            say("Output").fontWeight(.semibold)
            if let notice = scripts.chosen?.runner.output.notice { say(notice).lineLimit(1).truncationMode(.tail).help(notice) }
            Spacer(minLength: 0)
            ProcessButton(title: "Copy", isOn: hasOutput) { [weak scripts] in scripts?.copyOutput() }.help("Copies all lines. \u{2318}C in the output copies the chosen ones.")
            ProcessButton(title: "Clear", isOn: hasOutput) { [weak scripts] in scripts?.clearOutput() }.help("Empties the output")
        }
        .padding(.horizontal, sz(10)).frame(maxHeight: .infinity).background(Neon.card)
        .overlay(alignment: .top) { border }
        .contentShape(Rectangle())
        .onHover { if $0 { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() } }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { [weak scripts] drag in
            if high > 0 { scripts?.set(share: Double((drag.location.y - all.minY) / high)) }
        })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Divider between text and output").accessibilityValue("\(Int((scripts.kept.share * 100).rounded())) percent for the text")
        .accessibilityAdjustableAction { [weak scripts] way in
            if let scripts { scripts.set(share: scripts.kept.share + (way == .increment ? 0.05 : -0.05)) }
        }
    }

    private var hasOutput: Bool { scripts.chosen.map { !$0.runner.output.lines.isEmpty || $0.fault != nil } ?? false }
}

/// The name while it is typed.
private struct ProcessLabScriptsName: View {
    @State var name: String
    let done: (String) -> Void, leave: () -> Void

    var body: some View {
        ProcessLabField(prompt: "Name", voice: "Name of the script", text: name, set: { name = $0 }, enter: { done(name) }, escape: leave, made: { field in
            DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
        })
        .help("Return takes the name, Escape leaves it as it was")
    }
}

/// Made from the list of calls.
struct ProcessLabScriptsHelp: View {
    @ObservedObject var scripts: ProcessLabScripts

    var body: some View {
        VStack(spacing: 0) {
            ProcessLabField(prompt: "Find a call", voice: "Find a call", text: scripts.help, set: { [weak scripts] in scripts?.help = $0 }, escape: { [weak scripts] in scripts?.help = "" })
                .padding(sz(8))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: sz(12)) {
                    let calls = scripts.helpCalls
                    if calls.isEmpty { Text("No call has these words.").font(Neon.font(11)).foregroundStyle(Neon.textPrimary) }
                    ForEach(calls, id: \.name) { call in
                        VStack(alignment: .leading, spacing: sz(4)) {
                            Text(verbatim: call.name).font(Neon.font(12, weight: .semibold, design: .monospaced)).foregroundStyle(Neon.textPrimary)
                            Text(verbatim: call.help).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                            Text(verbatim: call.example).font(Neon.font(11, design: .monospaced)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                                .padding(sz(6)).frame(maxWidth: .infinity, alignment: .leading).background(Neon.cardHi)
                            ProcessButton(title: "Put It In", isOn: scripts.chosen?.isRead == true) { [weak scripts] in scripts?.insert(call.example) }
                                .help("Puts the example in at the cursor").accessibilityLabel("Put the example of \(call.name) in")
                        }
                    }
                }
                .padding(.horizontal, sz(8)).padding(.bottom, sz(8)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Neon.card)
    }
}

/// The names, with what runs and what is new.
final class ProcessLabScriptsList: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NSScrollView(), table = ProcessLabScriptsNames()
    private weak var scripts: ProcessLabScripts?
    private var turn = -1, generation = -1, isSetting = false, look = ProcessTableLook(generation: -1)

    init(_ scripts: ProcessLabScripts) {
        self.scripts = scripts
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        (table.headerView, table.style, table.backgroundColor) = (nil, .plain, .clear)
        (table.allowsMultipleSelection, table.allowsEmptySelection, table.columnAutoresizingStyle) = (false, true, .uniformColumnAutoresizingStyle)
        (table.dataSource, table.delegate, table.target, table.doubleAction) = (self, self, self, #selector(rename))
        table.setAccessibilityLabel("Scripts")
        table.onReturn = { [weak self] in self?.rename() }
        table.onDelete = { [weak self] in self?.scripts?.delete() }
        (scroll.documentView, scroll.hasVerticalScroller, scroll.drawsBackground) = (table, true, false)
        addSubview(scroll)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
    }

    func look(_ turn: Int, _ generation: Int) {
        guard let scripts, turn != self.turn || generation != self.generation else { return }
        if generation != self.generation { look = ProcessTableLook(generation: generation) }
        (self.turn, self.generation, isSetting) = (turn, generation, true)
        table.rowHeight = sz(24)
        table.reloadData()
        let row = scripts.items.firstIndex { $0 === scripts.chosen }
        table.selectRowIndexes(row.map { IndexSet(integer: $0) } ?? [], byExtendingSelection: false)
        isSetting = false
    }

    @objc private func rename() { if scripts?.chosen != nil { scripts?.isRenaming = true } }

    func numberOfRows(in tableView: NSTableView) -> Int { scripts?.items.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let scripts, scripts.items.indices.contains(row) else { return nil }
        let item = scripts.items[row], cell = NSTableCellView(), name = NSTextField(labelWithString: ProcessText.shown(item.name)), sign = NSImageView()
        let kind = Self.sign(item)
        name.font = .systemFont(ofSize: sz(12))
        name.textColor = NSColor(Neon.textPrimary)
        name.lineBreakMode = .byTruncatingMiddle
        sign.image = kind.image.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        sign.contentTintColor = NSColor(Neon.textPrimary)
        sign.setAccessibilityElement(false)
        for view in [name, sign] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: sz(6)), name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            sign.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: sz(4)), sign.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -sz(4)),
            sign.centerYAnchor.constraint(equalTo: cell.centerYAnchor), sign.widthAnchor.constraint(equalToConstant: sz(14)),
        ])
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.textField = name
        cell.toolTip = kind.words.map { "\(ProcessText.shown(item.name)): \($0)" }
        name.setAccessibilityLabel([ProcessText.shown(item.name), kind.words].compactMap { $0 }.joined(separator: ", "))
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        if let scripts, scripts.items.indices.contains(row) { view.show(ProcessText.shown(scripts.items[row].name), look) }
        return view
    }

    /// What needs the person first, then what runs, then what is new.
    static func sign(_ item: ProcessLabScriptsItem) -> (image: String?, words: String?) {
        if item.problem != nil { return ("exclamationmark.triangle", item.isRead ? "not saved" : "not opened") }
        if item.state.isActive { return (item.hasNews ? "play.circle.fill" : "play.fill", ProcessLabScripts.words(item.state) + (item.hasNews ? ", new output" : "")) }
        return item.hasNews ? ("circle.fill", "new output") : (nil, nil)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSetting, let scripts, scripts.items.indices.contains(table.selectedRow) else { return }
        scripts.choose(scripts.items[table.selectedRow])
    }
}

final class ProcessLabScriptsNames: NSTableView {
    var onReturn: () -> Void = {}, onDelete: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: if !event.isARepeat { onReturn() }
        case 51, 117: if !event.isARepeat { onDelete() }
        default: super.keyDown(with: event)
        }
    }
}

struct ProcessLabScriptsListView: NSViewRepresentable {
    let scripts: ProcessLabScripts
    let turn: Int, generation: Int

    func makeNSView(context: Context) -> ProcessLabScriptsList { ProcessLabScriptsList(scripts) }
    func updateNSView(_ list: ProcessLabScriptsList, context: Context) { list.look(turn, generation) }
}
