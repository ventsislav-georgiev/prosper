import SwiftUI

/// #3170: "Customize Toolbar…": what can be added on the left, the toolbar itself on the right.
struct ProcessToolbarEditorView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var editor: ProcessToolEditor
    /// It has the list and the labels.
    @ObservedObject var frame: ProcessFrame
    let close: () -> Void
    @State private var keys = ProcessChooserKeys()

    static let available = "Available buttons", shown = "Shown buttons in their order"

    var body: some View {
        ProcessPanel(title: "Customize Toolbar", size: CGSize(width: sz(560), height: sz(480)), close: close, first: { [keys] in keys.field }) {
            HStack(alignment: .top, spacing: sz(12)) {
                VStack(alignment: .leading, spacing: sz(6)) {
                    heading("Available")
                    ProcessPickList(label: Self.available, rows: editor.available.map {
                        ProcessPickRow(id: $0, text: ProcessToolList.title($0), spoken: ProcessToolList.title($0))
                    }, picked: editor.offered, generation: liveTheme.generation, focusOnAppear: true, onPick: { editor.offer($0) },
                    onToggle: { editor.add($0) }, onCancel: close, onMake: { [keys] in
                        keys.add($0, at: 0)
                        keys.field = $0
                    }, onTab: { [keys] in keys.turn(from: $0, back: $1) })
                }
                VStack(alignment: .leading, spacing: sz(6)) {
                    heading("Shown")
                    ProcessPickList(label: Self.shown, rows: editor.shown.enumerated().map {
                        ProcessPickRow(id: String($0.offset), text: ProcessToolList.title($0.element), spoken: editor.spoken($0.offset))
                    }, picked: editor.picked.map(String.init), generation: liveTheme.generation, onPick: { editor.pick($0.flatMap(Int.init)) },
                    onToggle: { if let place = Int($0) { editor.remove(at: place) } },
                    onMove: { if let from = Int($0) { editor.move(from: from, to: $1) } }, onStep: { editor.move(by: $0) },
                    onCancel: close, onMake: { [keys] in keys.add($0, at: 2) }, onTab: { [keys] in keys.turn(from: $0, back: $1) })
                }
            }
            HStack(spacing: sz(8)) {
                button(1, "Add", isOn: editor.offered != nil, hint: "Add it after the one picked on the right (Space)") { editor.add() }
                Spacer(minLength: 0)
                button(3, "Remove", isOn: editor.canRemove, hint: "Take it out of the toolbar (Space)") { editor.remove() }
                button(4, "Move Up", isOn: editor.step(-1) != nil, hint: "Move it to the left (\u{2318}\u{2191})") { editor.move(by: -1) }
                button(5, "Move Down", isOn: editor.step(1) != nil, hint: "Move it to the right (\u{2318}\u{2193})") { editor.move(by: 1) }
            }
            HStack(spacing: sz(8)) {
                heading("Labels").fixedSize()
                ForEach(Array(ProcessToolLabels.allCases.enumerated()), id: \.element) { n, labels in
                    ProcessPanelButton(keys: keys, place: 6 + n, title: labels.title, isMarked: labels == editor.labels, cancel: close) {
                        editor.choose(labels)
                    }
                }
            }
            HStack(spacing: sz(8)) {
                button(9, "Reset", isOn: editor.canReset, hint: "The usual buttons and labels") { editor.reset() }
                Spacer(minLength: 0)
                button(10, "Close", action: close)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
    }
    private func button(_ place: Int, _ title: String, isOn: Bool = true, hint: String = "", action: @escaping () -> Void) -> ProcessPanelButton {
        ProcessPanelButton(keys: keys, place: place, title: title, isOn: isOn, hint: hint, cancel: close, action: action)
    }
}
