import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3540: what is typed for the search below an object. It is kept until the program goes, and written nowhere.
struct ProcessLabBelowForm: Equatable {
    var object: Int
    var kind = StructureBelowWish.Kind.word, type = ValueType.int32, ignoresCase = true
    /// A word, a number or an address. The shortest length has a text of its own, so that none of them takes the place of the other.
    var first = "", second = "", least = "\(StructureBelowWish.usualLeast)"
    var bytes = "\(StructureWaySettings.usual.bytes)", steps = "\(StructureWaySettings.usual.steps)"
    var fault: String?

    static func title(_ kind: StructureBelowWish.Kind) -> String {
        switch kind {
        case .word: "Text that contains"
        case .anyText: "Any text, shortest length"
        case .number: "Number"
        case .between: "Number from, to"
        case .address: "Address from, to"
        }
    }
    var hasType: Bool { kind == .number || kind == .between }
    var hasSecond: Bool { kind == .between || kind == .address }
    /// For VoiceOver.
    var firstVoice: String {
        switch kind {
        case .word: "Text to look for"
        case .anyText: "Shortest length in characters"
        case .number: "Number to look for"
        case .between: "Lowest number"
        case .address: "First address"
        }
    }
    var secondVoice: String { kind == .address ? "Last address" : "Highest number" }
}
extension ProcessLabBelowForm: SizesOnly { var sizes: String { "\(first.count) and \(second.count) characters" } }

extension ProcessLabStructures {
    static let belowTitle = "Search Below This Object\u{2026}"

    /// `object`: that of the column or the menu. Nil: the one of the last time, or the first; the line says which it is, and has the others.
    func askBelow(_ object: Int? = nil) {
        guard whyNoBelow == nil else { return }
        let last = waysWork.below.flatMap { old in objects.contains { $0.id == old.object } ? old.object : nil }
        guard let id = object ?? last ?? ordered.first?.id else { return }
        var new = waysWork.below ?? ProcessLabBelowForm(object: id)
        (new.object, new.fault) = (id, nil)
        belowForm = new
    }
    func leaveBelow() { belowForm = nil }

    func enterBelow() {
        guard var now = belowForm else { return }
        now.fault = nil
        if let why = startBelow(now) { belowForm?.fault = why } else { (waysWork.below, belowForm) = (now, nil) }
    }

    /// Nil: it was started.
    private func startBelow(_ now: ProcessLabBelowForm) -> String? {
        if let why = whyNoBelow { return why + "." }
        guard objects.contains(where: { $0.id == now.object }) else { return "This address is not here any more. Choose another one." }
        let wish: StructureBelowWish
        do throws(StructureBelowWish.Fault) {
            switch now.kind {
            case .word: wish = try StructureBelowWish(word: now.first, ignoresCase: now.ignoresCase, locale: locale)
            case .anyText: wish = try StructureBelowWish(least: now.least)
            case .number: wish = try StructureBelowWish(number: now.first, type: now.type, locale: locale)
            case .between: wish = try StructureBelowWish(number: now.first, to: now.second, type: now.type, locale: locale)
            case .address:
                let first = readAddress(now.first), last = readAddress(now.second)
                guard let from = first.address, let to = last.address else { return first.fault ?? last.fault }
                wish = try StructureBelowWish(addresses: from, to: to)
            }
        } catch { return error.words }
        switch waySettings(bytes: now.bytes, steps: now.steps) {
        case (let settings?, _): findBelow(now.object, wish, settings)
        case (nil, let why): return why
        }
        return nil
    }
}

/// The lines to type in, where the other lines of this window are.
struct ProcessLabBelowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabStructures
    let form: ProcessLabBelowForm

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            HStack(spacing: sz(8)) {
                label("Search below")
                if model.objects.count > 1 {
                    Picker("", selection: bound(\.object)) { ForEach(model.ordered, id: \.id) { Text(verbatim: model.title($0)).tag($0.id) } }
                        .labelsHidden().pickerStyle(.menu).frame(maxWidth: sz(300), alignment: .leading).accessibilityLabel("Object to search below")
                } else if let object = model.objects.first {
                    Text(verbatim: model.title(object)).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: sz(8)) {
                Picker("", selection: bound(\.kind)) { ForEach(StructureBelowWish.Kind.allCases, id: \.self) { Text(ProcessLabBelowForm.title($0)).tag($0) } }
                    .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("What to look for")
                if form.hasType {
                    Picker("", selection: bound(\.type)) { ForEach(ValueType.allCases, id: \.self) { Text(ScanWords.name($0)).tag($0) } }
                        .labelsHidden().pickerStyle(.menu).frame(maxWidth: sz(220), alignment: .leading).accessibilityLabel("Type of the number")
                }
                if form.kind == .anyText {
                    field(form.firstVoice, \.least).frame(width: sz(70))
                    Spacer(minLength: 0)
                } else {
                    field(form.firstVoice, \.first, isFirst: true)
                    if form.hasSecond { field(form.secondVoice, \.second) }
                }
                if form.kind == .word {
                    Toggle("Ignore case", isOn: bound(\.ignoresCase)).toggleStyle(.checkbox).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize()
                        .help("Small and capital letters count as the same")
                }
            }
            HStack(spacing: sz(8)) {
                label("Bytes of each thing")
                field("Bytes of each thing", \.bytes).frame(width: sz(70))
                label("Pointers in a row")
                field("Pointers in a row", \.steps).frame(width: sz(50))
                Spacer(minLength: 0)
                ProcessButton(title: "Cancel") { [weak model] in model?.leaveBelow() }.help("Searches nothing (Escape)")
                ProcessButton(title: "Search") { [weak model] in model?.enterBelow() }.help("Starts the search (Return)")
            }
            if let fault = form.fault { ProcessLabWrong(text: fault) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, sz(10)).padding(.bottom, sz(6)).background(Neon.card)
    }

    private func label(_ text: String) -> some View { Text(text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }
    private func bound<Value: Equatable>(_ path: WritableKeyPath<ProcessLabBelowForm, Value>) -> Binding<Value> {
        Binding(get: { form[keyPath: path] }, set: { [weak model] new in
            guard let model, let now = model.belowForm, now[keyPath: path] != new else { return }
            model.belowForm?[keyPath: path] = new
            model.belowForm?.fault = nil
        })
    }
    private func field(_ voice: String, _ path: WritableKeyPath<ProcessLabBelowForm, String>, isFirst: Bool = false) -> some View {
        ProcessLabField(prompt: "", voice: voice, text: form[keyPath: path], set: { bound(path).wrappedValue = $0 }, enter: { [weak model] in model?.enterBelow() }, escape: { [weak model] in model?.leaveBelow() },
                        // A moment later: while it is made it is in no window.
                        made: { field in if isFirst { DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) } } })
    }
}
