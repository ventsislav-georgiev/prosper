import AppKit
import StatsCore
import SwiftUI

/// #3441: from top to bottom: the graphs or the list, what could not be ended, the bar.
struct ProcessSmallView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessSmallModel
    let actions: ProcessActions
    let pin: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if model.section == .graphs { ProcessSmallGraphs(model: model) } else { ProcessSmallList(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            ProcessEndResults(actions: actions)
            ProcessSmallBar(model: model, pin: pin)
        }
        .overlay { ProcessQuestionLayer(actions: actions) }
        .background(SettingsBackground())
        .ignoresSafeArea()
    }
}

// MARK: - The bar

private struct ProcessSmallOptions: Equatable { var isAutomatic: Bool }
private enum ProcessSmallVerb { case refresh, automatic }

struct ProcessSmallBar: View {
    @ObservedObject var model: ProcessSmallModel
    let pin: () -> Void

    private var isPinned: Bool { model.layout.isPinned }

    var body: some View {
        HStack(spacing: sz(8)) {
            StableMenu("process.small.section", entries: model.section, run: { [weak model] in model?.turn(to: $0) }) { now, run in
                ForEach(ProcessSmallSection.allCases, id: \.self) { section in
                    Toggle(section.title, isOn: Binding(get: { now == section }, set: { _ in run(section) }))
                }
            } label: { now in
                Text(now.title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Choose what is shown").accessibilityLabel("Section").accessibilityValue(model.section.title)
            Text(model.content.total).font(Neon.font(13)).monospacedDigit().foregroundStyle(Neon.textPrimary).lineLimit(1)
                .accessibilityLabel("Of the whole Mac").accessibilityValue(model.content.total)
            Spacer(minLength: 0)
            StableMenu("process.small.options", entries: ProcessSmallOptions(isAutomatic: model.layout.isAutomatic), run: { [weak model] (verb: ProcessSmallVerb) in
                switch verb {
                case .refresh: model?.refresh()
                case .automatic: model.map { $0.setAutomatic(!$0.layout.isAutomatic) }
                }
            }) { now, run in
                Button("Refresh") { run(.refresh) }.keyboardShortcut("r")
                Toggle("Refresh Automatically", isOn: Binding(get: { now.isAutomatic }, set: { _ in run(.automatic) }))
            } label: { _ in
                Image(systemName: "gearshape").font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Options").accessibilityLabel("Options")
            Button(action: pin) {
                Image(systemName: isPinned ? "pin.fill" : "pin").font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
                    .frame(width: sz(20), height: sz(20)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isPinned ? "Unpin: a click elsewhere closes the window" : "Pin: the window stays open and can be moved")
            .accessibilityLabel("Pin").accessibilityValue(isPinned ? "on" : "off")
        }
        .padding(.horizontal, sz(10)).frame(height: sz(32))
        .background(Neon.cardHi)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}

// MARK: - The list

struct ProcessSmallList: View {
    @ObservedObject var model: ProcessSmallModel

    private var content: ProcessSmallModel.Content { model.content }
    /// In place of the rows.
    private var instead: String? {
        guard content.rows.isEmpty, content.section != .gpuMemory else { return nil }
        if !content.isRead || content.isLate { return "Reading\u{2026}" }
        if !content.isKnown { return "There is nothing to show." }
        return switch content.section {
        case .disk: "No program uses a disk now."
        case .network: "No program uses the network now."
        case .gpu: "No program uses the GPU now."
        case .cpu, .memory, .graphs, .gpuMemory: "There is nothing to show."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let notice = content.notice {
                Text(notice).font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, sz(12)).padding(.top, sz(8)).padding(.bottom, sz(4))
            }
            if let instead {
                Text(instead).font(Neon.font(12)).foregroundStyle(Neon.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if content.section == .gpuMemory {
                Text(content.total).font(Neon.font(20, weight: .semibold)).monospacedDigit().foregroundStyle(Neon.textPrimary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(content.rows) { ProcessSmallRow(model: model, group: $0, section: content.section, isChosen: $0.id == model.chosen).id($0.id) }
                        }
                        .padding(.vertical, sz(4))
                    }
                    .onChange(of: model.chosen) { _, new in if let new { scroll.scrollTo(new) } }
                }
                .onHover { [weak model] in model?.isPointerIn = $0 }
                .onDisappear { [weak model] in model?.isPointerIn = false }
            }
        }
    }
}

struct ProcessSmallRow: View {
    let model: ProcessSmallModel
    let group: ProcessSmallGroup, section: ProcessSmallSection, isChosen: Bool

    private var value: String { ProcessSmallMade.text(group, section) }

    var body: some View {
        HStack(spacing: sz(8)) {
            Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).foregroundStyle(Neon.textSecondary).frame(width: sz(26), height: sz(26))
            VStack(alignment: .leading, spacing: 1) {
                Text(group.name).font(Neon.font(12.5)).foregroundStyle(group.isEnded ? Neon.textSecondary : Neon.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Text(group.below).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
            }
            Spacer(minLength: sz(8))
            Text(value).font(Neon.font(12.5)).monospacedDigit().foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, sz(12)).frame(height: sz(38))
        .background(isChosen ? Neon.cardHi : .clear)
        .overlay { if isChosen { Rectangle().stroke(Neon.stroke, lineWidth: 1) } }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.goToProcess(group.id) }
        .simultaneousGesture(TapGesture().onEnded { model.choose(group.id) })
        .overlay { ProcessRightClick { [weak model] in model?.menu(group.id) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(group.name).accessibilityValue("\(value), \(group.below)")
        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.choose(group.id) }
        .accessibilityAction(named: "Go to Process") { model.goToProcess(group.id) }
        .accessibilityAction(named: "End") {
            model.choose(group.id)
            model.end(force: false)
        }
    }

    private var icon: NSImage {
        model.icons.use(points: sz(26))
        return model.icons.image(for: group.row.path)
    }
}

// MARK: - The graphs

struct ProcessSmallGraphs: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessSmallModel

    /// Without the graph of a part that this Mac does not have.
    @MainActor static func all(_ reading: SystemReading) -> [(section: ProcessSmallSection, data: ProcessGraphData, values: [String])] {
        var all: [(section: ProcessSmallSection, data: ProcessGraphData, values: [String])] = []
        for (section, shown) in [(ProcessSmallSection.cpu, SystemSection.cpu), (.memory, .memory), (.disk, .disk), (.network, .network)] {
            all.append((section, shown.series(reading), shown.values(reading)))
        }
        guard reading.hasGPU else { return all }
        all.append((.gpu, SystemSection.gpu.series(reading), [SystemText.text(reading.newest?.gpu, .percent)]))
        let memory = reading.machine.memory
        all.append((.gpuMemory, reading.graph("GPU Memory", .init(name: "GPU memory", color: .memory), \.gpuMemory, unit: .bytes,
                                              scale: memory > 0 ? .fixed(memory) : .peak(floor: 1_073_741_824)), [SystemText.used(reading, \.gpuMemory)]))
        return all
    }

    var body: some View {
        VStack(spacing: sz(6)) {
            ForEach(Self.all(model.graphs), id: \.section) { one in
                ProcessSmallGraph(data: one.data, value: one.values.joined(separator: ", "), generation: liveTheme.generation) { model.turn(to: one.section) }
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: sz(6)) {
                            Text(one.section.title).font(Neon.font(11.5, weight: .semibold))
                            if ProcessGraphStyle.shown.hasText { Text(one.values.joined(separator: "  ")).font(Neon.font(11.5)).monospacedDigit() }     // #3569
                        }
                        .foregroundStyle(Neon.textPrimary).lineLimit(1)
                        .padding(.horizontal, sz(5)).padding(.vertical, sz(1))
                        .background(Neon.card.opacity(0.8))
                        .padding(sz(3))
                        .allowsHitTesting(false).accessibilityHidden(true)      // the graph says it
                    }
            }
        }
        .padding(sz(10))
    }
}

private struct ProcessSmallGraph: NSViewRepresentable {
    let data: ProcessGraphData, value: String, generation: Int
    let press: () -> Void

    func makeNSView(context: Context) -> ProcessSmallGraphView { ProcessSmallGraphView(data, style: .small) }
    func updateNSView(_ view: ProcessSmallGraphView, context: Context) {
        (view.press, view.value) = (press, value)
        view.look(at: generation)
        view.show(data)
    }
}

/// A framed graph that is a button.
final class ProcessSmallGraphView: ProcessGraphView {
    var press: () -> Void = {}, value = ""

    override func mouseDown(with event: NSEvent) { if event.modifierFlags.contains(.control) { super.mouseDown(with: event) } else { press() } }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func draw(_ dirtyRect: NSRect) {
        look.background.setFill()
        bounds.fill()
        super.draw(dirtyRect)
        look.line.setFill()
        bounds.frame(withWidth: 1, using: .sourceOver)
    }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityRoleDescription() -> String? { NSAccessibility.Role.button.description(with: nil) }
    override func accessibilityValue() -> Any? { value }
    override func accessibilityHelp() -> String? { "Shows the busiest programs" }
    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}
