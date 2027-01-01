import SwiftUI

/// #3561: the switch of the memory contents, from the menu Tools: one check box, and what it means. Nothing else turns it on.
struct ProcessMemoryPanel: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var desk: ProcessMemoryDesk
    let choice: ProcessColumnChoice
    @State private var keys = ProcessChooserKeys()

    static let title = "Memory Contents", box = "Let me look into the memory of a program"
    static let tip = "Whether you can open the memory of a program to read it. Prosper asks you for each program"
    /// The second one is macOS's doing, not ours.
    static let about = [
        "Prosper asks you for each program. No agent can ask for this. An agent that may look at your screen sees what these windows show, and one that may click can use them.",
        "macOS may ask for your password too. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.",
    ]
    private func close() { choice.close() }
    var isOn: Binding<Bool> { Binding(get: { desk.isOn }, set: { desk.turn(on: $0) }) }

    var body: some View {
        ProcessPanel(title: Self.title, size: CGSize(width: sz(440), height: 0), close: close, first: { [keys] in keys.stop(at: 1) }) {
            ViewThatFits(in: .vertical) {
                words
                ScrollView { words }
            }
            HStack {
                Spacer(minLength: 0)
                ProcessPanelButton(keys: keys, place: 1, title: "Close", hint: "Close this panel (Escape)", cancel: close, action: close)
            }
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Toggle(Self.box, isOn: isOn).toggleStyle(.checkbox)
            ForEach(Self.about, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
        }
        .font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
