import AppKit
import ProsperShortcuts
import SwiftUI

/// #3450: the hotkeys of one kept row, or those of the search.
struct ProcessLabHotkeysView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var hotkeys: ProcessLabHotkeys
    let place: ProcessLabHotkeys.Place, leave: () -> Void
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 580 * scale, height: 380 * scale) }
    static let hint = "Keys with \u{2318}, \u{2303} or \u{2325} work everywhere while the program is open here. A key alone, or with \u{21E7}, works only while that program is in front. All of them are forgotten when this window closes."

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(verbatim: title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(title)
            ScrollView {
                VStack(alignment: .leading, spacing: sz(6)) {
                    if hotkeys[place].isEmpty { Text("There are no hotkeys here yet.").font(Neon.font(12)).foregroundStyle(Neon.textPrimary).padding(.vertical, sz(8)) }
                    ForEach(hotkeys[place]) { ProcessLabHotkeyRow(hotkeys: hotkeys, place: place, line: $0, leave: leave) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(Self.hint).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: sz(8)) {
                ProcessButton(title: "Add Hotkey", isOn: !hotkeys.isFull) { [weak hotkeys] in _ = hotkeys?.add(place) }.help("Adds a line")
                Spacer()
                ProcessButton(title: "Done", action: leave).help("Closes this sheet; the hotkeys stay (Escape)")
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private var title: String { if case .row = place { "Hotkeys for \u{201C}\(hotkeys.name(place))\u{201D}" } else { "Hotkeys for the Search" } }
}

struct ProcessLabHotkeyRow: View {
    let hotkeys: ProcessLabHotkeys, place: ProcessLabHotkeys.Place, line: ProcessLabKeyLine, leave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            HStack(spacing: sz(8)) {
                Toggle("", isOn: binding(\.isOn)).toggleStyle(.checkbox).labelsHidden().accessibilityLabel("Use this hotkey").help("Switches this line on or off")
                ShortcutRecorder(combo: line.keys ?? .none, actionName: "Keys", takesAnyKey: true) { [weak hotkeys] in
                    let keys = $0
                    hotkeys?.change(line.id, in: place) { $0.keys = keys }
                }
                .frame(width: sz(120), height: sz(24)).help("Click, then press the keys")
                StableMenu("processlab.hotkey", entries: Acts(now: line.act, isSearch: place == .search), run: { [weak hotkeys] (act: ProcessLabKeyAct) in
                    hotkeys?.change(line.id, in: place) { $0.act = act }
                }) { acts, run in
                    ForEach(acts.all, id: \.self) { act in Button(act.title) { run(act) } }
                } label: { Text($0.now.title).font(Neon.font(12)) }
                    .frame(width: sz(160), alignment: .leading).accessibilityLabel("What it does").accessibilityValue(line.act.title)
                if line.act.takesValue {
                    ProcessLabField(prompt: "value", voice: "Value", text: line.value, set: { [weak hotkeys] text in hotkeys?.change(line.id, in: place) { $0.value = text } }, escape: leave)
                } else { Spacer(minLength: 0) }
                ProcessButton(title: "Remove") { [weak hotkeys] in hotkeys?.remove(line.id, from: place) }.accessibilityLabel("Remove this hotkey")
            }
            HStack(spacing: sz(14)) {
                if let below = hotkeys.below(line, place) { Text(below).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }
                if place != .search {
                    tick("Only while held", \.onlyWhileHeld).disabled(!line.act.canEnd)
                        .help(line.act.canEnd ? "When you let the keys go, the value is let go, or the one from before comes back" : "This does not end when the keys are let go")
                }
                tick("Sound", \.hasSound).help("One sound when it is done, another when it is not")
            }
            .padding(.leading, sz(24))
            if let why = hotkeys.faults[line.id] { ProcessLabWrong(text: why).padding(.leading, sz(24)) }
        }
        .padding(sz(8))
        .background(RoundedRectangle(cornerRadius: sz(7)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(7)).stroke(Neon.stroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private struct Acts: Equatable {
        let now: ProcessLabKeyAct, isSearch: Bool
        var all: [ProcessLabKeyAct] { isSearch ? ProcessLabKeyAct.ofSearch : ProcessLabKeyAct.ofRow }
    }

    private func tick(_ title: String, _ path: WritableKeyPath<ProcessLabKeyLine, Bool>) -> some View {
        Toggle(isOn: binding(path)) { Text(title).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }.toggleStyle(.checkbox)
    }
    private func binding(_ path: WritableKeyPath<ProcessLabKeyLine, Bool>) -> Binding<Bool> {
        Binding(get: { line[keyPath: path] }, set: { [weak hotkeys] new in hotkeys?.change(line.id, in: place) { $0[keyPath: path] = new } })
    }
}

/// While it stands no hotkey of the lab works.
final class ProcessLabHotkeysWindow: NSWindow {
    private weak var hotkeys: ProcessLabHotkeys?

    init(_ hotkeys: ProcessLabHotkeys, _ place: ProcessLabHotkeys.Place) {
        self.hotkeys = hotkeys
        let size = ProcessLabHotkeysView.size(scale: ThemeRuntime.scale)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds a name and a value
        isExcludedFromWindowsMenu = true
        title = "Hotkeys"
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabHotkeysView(hotkeys: hotkeys, place: place) { [weak self] in self?.leave() } })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(size)
        hotkeys.show(true)
    }

    override func cancelOperation(_ sender: Any?) { leave() }
    func leave() {
        hotkeys?.show(false)
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
    }
}

extension ProcessLabHotkeys {
    func sheet(for place: Place) -> NSWindow { ProcessLabHotkeysWindow(self, place) }
}
