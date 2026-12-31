import SwiftUI

/// #3440: the item in the menu bar, on the page of the Process Inspector.
struct ProcessMenuBarSettings: View {
    @State private var choice = Preferences.processInspectorMenuBar
    /// The menu of the item changes the meters too.
    var reload: () -> Void = { ProcessMenuBar.shared.reload() }

    var body: some View {
        NeonSection("Menu Bar", footer: "Click the item for the Process Inspector, right-click it for the busiest programs. Without a meter it is an icon.") {
            NeonRow("Show in the menu bar", subtitle: "Small meters of your Mac. Nothing is read for them while this is off.") {
                Toggle("", isOn: $choice.isOn).labelsHidden().accessibilityLabel("Show in the menu bar")
            }
            ForEach(choice.meters, id: \.self) { meter in
                NeonRow(meter.title) {
                    HStack(spacing: sz(8)) {
                        button("chevron.up", "Move \(meter.title) up", isOff: meter == choice.meters.first) { choice.move(meter, by: -1) }
                        button("chevron.down", "Move \(meter.title) down", isOff: meter == choice.meters.last) { choice.move(meter, by: 1) }
                        button("minus.circle", "Remove \(meter.title)", isOff: false) { choice.toggle(meter) }
                    }
                }
            }
            NeonRow("Add a meter", subtitle: "From top to bottom here is from left to right in the menu bar.") {
                Picker("", selection: Binding<ProcessMenuBarMeter?>(get: { nil }, set: { if let new = $0 { choice.toggle(new) } })) {
                    Text("Choose\u{2026}").tag(ProcessMenuBarMeter?.none)
                    ForEach(ProcessMenuBarMeter.all.filter { !choice.meters.contains($0) }, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("Add a meter")
            }
        }
        .onChange(of: choice) { _, new in
            guard new != Preferences.processInspectorMenuBar else { return }
            Preferences.processInspectorMenuBar = new
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessMenuBar.changed)) { _ in
            choice = Preferences.processInspectorMenuBar
        }
    }

    private func button(_ symbol: String, _ label: String, isOff: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Image(systemName: symbol) }
            .buttonStyle(.borderless).disabled(isOff).help(label).accessibilityLabel(label)
    }
}
