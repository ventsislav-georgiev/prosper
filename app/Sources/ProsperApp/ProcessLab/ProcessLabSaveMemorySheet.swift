import AppKit
import SwiftUI

/// #3531: what will be saved, the question, the work, and the end of it.
struct ProcessLabSaveMemoryView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabSaveMemory
    static let fromVoice = "First address to save", toVoice = "Last address to save", plainTitle = "Only the bytes, without addresses and names"
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 560 * scale, height: 360 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(verbatim: "Save Memory of \u{201C}\(model.program)\u{201D}").font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: model.program)).accessibilityAddTraits(.isHeader)
            switch model.phase {
            case .form, .choosing: form
            case .working: working
            case .done: line(model.result, 12)
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(sz(14)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private func line(_ text: String, _ size: CGFloat = 11) -> some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(size)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var form: some View {
        if model.isOne {
            HStack(spacing: sz(8)) {
                field("From", Self.fromVoice, model.from) { [weak model] in model?.from = $0 }
                field("To", Self.toVoice, model.to) { [weak model] in model?.to = $0 }
            }
            .help("Both addresses belong to what is saved")
        }
        ScrollView {
            VStack(alignment: .leading, spacing: sz(6)) {
                if let wrong = model.wrong { ProcessLabWrong(text: wrong) }
                if let lines = model.lines {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, one in
                        VStack(alignment: .leading, spacing: sz(2)) {
                            line(one.range + " \u{B7} " + one.what)
                            if let gap = one.gap { ProcessLabWrong(text: gap) }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } else if model.wrong == nil { line("Reading\u{2026}") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
        if model.wrong == nil { line("Will be saved: " + model.sum, 12) }
        if model.isOne {
            Toggle(isOn: Binding(get: { model.isPlain }, set: { [weak model] in model?.isPlain = $0 })) {
                Text(Self.plainTitle).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
            .toggleStyle(.checkbox).help("For other programs. Prosper cannot tell later where these bytes were.")
        }
        line(model.moment)
        if model.isFirst { ProcessLabWrong(text: ProcessLabSaveMemory.secrets) }
        if let note = model.note { ProcessLabWrong(text: note) }
    }

    private func field(_ title: String, _ voice: String, _ text: String, _ set: @escaping (String) -> Void) -> some View {
        HStack(spacing: sz(5)) {
            Text(title).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize().accessibilityHidden(true)
            ProcessLabField(prompt: "Address", voice: voice, text: text, set: set, enter: { [weak model] in model?.enter() }, escape: { [weak model] in model?.escape() })
        }
    }

    @ViewBuilder private var working: some View {
        let part = model.all == 0 ? 0 : min(Double(model.done) / Double(model.all), 1)
        line(model.progress, 12)
        GeometryReader { space in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: sz(3)).fill(Neon.cardHi)
                RoundedRectangle(cornerRadius: sz(3)).fill(Neon.textPrimary).frame(width: space.size.width * part)
            }
        }
        .frame(height: sz(6)).accessibilityElement().accessibilityLabel("Saved so far").accessibilityValue(part.formatted(.percent.precision(.fractionLength(0)).locale(model.locale)))
        line(model.isWaiting ? ProcessLabSaveMemory.waits : model.moment)
    }

    private var buttons: some View {
        HStack(spacing: sz(8)) {
            Spacer(minLength: 0)
            switch model.phase {
            case .form, .choosing:
                ProcessButton(title: "Cancel") { [weak model] in model?.escape() }.help("Saves nothing (Escape)")
                ProcessButton(title: "Save\u{2026}", isOn: model.canSave) { [weak model] in model?.save() }.help("Asks where, then saves (Return)")
            case .working: ProcessButton(title: "Cancel") { [weak model] in model?.cancel() }.help("Ends it; nothing of the file stays (Escape)")
            case .done:
                ProcessButton(title: "Show in Finder") { [weak model] in model?.showInFinder() }
                ProcessButton(title: "Done") { [weak model] in model?.close() }.help("Closes this sheet (Return)")
            }
        }
    }
}

final class ProcessLabSaveMemorySheet: NSWindow {
    let model: ProcessLabSaveMemory
    var onLeave: () -> Void = {}
    var askWhere: (NSWindow?, Bool, @escaping (URL?) -> Void) -> Void = { ProcessLabSaveMemory.askWhere($0, $1, $2) }

    init(_ model: ProcessLabSaveMemory) {
        self.model = model
        let size = ProcessLabSaveMemoryView.size(scale: ThemeRuntime.scale)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds addresses
        isExcludedFromWindowsMenu = true
        title = "Save Memory"           // never a text of the program
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabSaveMemoryView(model: model) })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(size)
        model.askWhere = { [weak self] isPlain, answer in if let self { askWhere(self, isPlain, answer) } else { answer(nil) } }
        model.close = { [weak self] in self?.leave() }
    }

    override func cancelOperation(_ sender: Any?) { model.escape() }
    override func keyDown(with event: NSEvent) {
        let isPlain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if isPlain, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { model.enter() }
        } else { super.keyDown(with: event) }
    }
    /// Also when the window below it closes.
    func leave() {
        model.end()
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
        onLeave()
    }
}
