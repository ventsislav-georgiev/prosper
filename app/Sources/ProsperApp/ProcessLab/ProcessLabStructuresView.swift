import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3453: from top to bottom: the structure and what can be done, the line to type in, the tree, and what the marks mean.
struct ProcessLabStructuresView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabStructures
    @State private var structures = ProcessMenuPlace()
    @State private var addresses = ProcessMenuPlace()
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 900 * scale, height: 600 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 720 * scale, height: 320 * scale) }
    static let differencesTitle = "Only Differences", watchTitle = "Watch"

    var body: some View {
        VStack(spacing: 0) {
            bar
            ProcessLabWaysBar(model: model)
            if let form = model.form { line(form) }
            if let form = model.belowForm { ProcessLabBelowView(model: model, form: form) }
            border
            ProcessLabStructuresTable(model: model, generation: liveTheme.generation)
                .overlay {
                    if let instead {
                        Text(instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            if let found = ProcessLabWaysFound(model) {
                border
                ProcessLabWaysList(model: model, search: found)
            }
            border
            legend
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    private var instead: String? {
        if model.stand == .none { return "Choose a program in the window of Process Lab first." }
        if model.objects.isEmpty { return model.stand == .ended ? KeptTableWords.gone : "Add the address of an object, or choose \u{201C}Show Structure\u{201D} in the menu of a result." }
        return model.root == nil && model.isGuessing ? "Looking at what lies there\u{2026}" : nil
    }

    private var bar: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: (model.root.map(model.structureName) ?? "No Structure") + " \u{25BE}") { open(model.structuresMenu(), structures) }
                .background(ProcessMenuAnchor(place: structures)).help("The structures: choose, rename, make a new one")
                .accessibilityLabel("Structure: \(model.root.map(model.structureName) ?? "none")")
            ProcessButton(title: "Back", isOn: !model.past.isEmpty) { [weak model] in model?.back() }.help("Shows the addresses and the structure from before")
            ProcessButton(title: "Addresses \u{25BE}") { open(model.objectsMenu(), addresses) }
                .background(ProcessMenuAnchor(place: addresses)).help("Add, name, group and remove addresses").accessibilityLabel("Addresses")
            Spacer(minLength: 0)
            toggle(Self.differencesTitle, model.onlyDifferences, isOn: model.objects.count > 1,
                   model.objects.count > 1 ? "Hides fields that are equal in all addresses" : "Add a second address first") { [weak model] in model?.switchDifferences() }
            toggle(Self.watchTitle, model.isWatching, isOn: model.root != nil && !model.objects.isEmpty,
                   "Keeps the values of now, and shows old and new where one changes") { [weak model] in model?.switchWatch() }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }
    private func toggle(_ title: String, _ now: Bool, isOn: Bool, _ hint: String, _ run: @escaping () -> Void) -> some View {
        ProcessButton(title: (now ? "\u{2713} " : "") + title, isOn: isOn, isMarked: now, action: run)
            .help(hint).accessibilityLabel(title).accessibilityValue(now ? "On" : "Off")
    }
    private func open(_ menu: NSMenu, _ place: ProcessMenuPlace) {
        if let view = place.view { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    }

    // MARK: the line to type in

    private func line(_ form: ProcessLabStructureForm) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            HStack(spacing: sz(8)) {
                Text(form.title).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                if form.hasText { field(form.title, form.text, isFirst: true) { [weak model] in model?.form?.text = $0 } }
                if form.hasOffset {
                    if form.hasText { Text(form.secondTitle).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }
                    field(form.secondTitle, form.offset, isFirst: !form.hasText) { [weak model] in model?.form?.offset = $0 }.frame(width: sz(110))
                }
                ProcessButton(title: "Cancel") { [weak model] in model?.leaveForm() }.help("Changes nothing (Escape)")
                ProcessButton(title: form.kind == .ways ? "Find" : "Done") { [weak model] in model?.enterForm() }.help("Takes what is typed (Return)")
            }
            if let fault = form.fault { ProcessLabWrong(text: fault) }
            else if form.kind == .address { Text(PlaceWords.hint).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true).frame(idealWidth: sz(300), alignment: .leading) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, sz(10)).padding(.bottom, sz(6)).background(Neon.card)
    }
    private func field(_ voice: String, _ text: String, isFirst: Bool, _ set: @escaping (String) -> Void) -> some View {
        ProcessLabField(prompt: "", voice: voice, text: text, set: set, enter: { [weak model] in model?.enterForm() }, escape: { [weak model] in model?.leaveForm() },
                        // A moment later: while it is made it is in no window.
                        made: { field in if isFirst { DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) } } })
    }

    // MARK: what the marks mean

    static let signs = "\(ProcessLabStructureCell.between) the groups differ    \(ProcessLabStructureCell.within) differs in its group    \(ProcessLabStructureCell.changed) changed    \(KeptTableWords.unread) cannot be read"
    private var legend: some View {
        HStack(spacing: sz(12)) {
            Text(Self.signs).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                .accessibilityLabel("Marks: a filled diamond, the groups differ. A not equal sign, differs in its group. A dot, changed. Two question marks, cannot be read.")
            Spacer(minLength: 0)
            if let words { Text(words).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail).help(words) }
        }
        .padding(.horizontal, sz(10)).frame(minHeight: sz(22)).background(Neon.card)
    }
    private var words: String? {
        let isCut = if case .limit = model.tail { true } else { false }
        let all = [isCut ? model.tailText : nil, model.stand == .ended && !model.objects.isEmpty ? KeptTableWords.gone + " The values stay." : nil, model.note].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
}
