import AppKit
import SwiftUI

/// #3532: what both sheets have below what they ask: the pause, the sum, the work, and how it ended.
struct ProcessLabWriteFrame<Form: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabLargeWrite
    let title: String, press: String, sum: String, isWrong: Bool
    @ViewBuilder let form: () -> Form

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(verbatim: title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: title)).accessibilityAddTraits(.isHeader)
            switch model.phase {
            case .form:
                form()
                if isWrong { ProcessLabWrong(text: sum) } else { ProcessLabWriteLine(text: sum, size: 12) }
                HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
                    ProcessLabWriteLine(text: model.moment)
                    ProcessLabPauseButton(session: model.session)
                }
                if model.isOpen, !model.mayChange { ProcessLabWrong(text: ProcessLabLargeWrite.needsRight) }
            case .working, .puttingBack: working
            case .done: ProcessLabWriteLine(text: model.result, size: 12)
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(sz(14)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    @ViewBuilder private var working: some View {
        let part = model.all == 0 ? 0 : min(Double(model.done) / Double(model.all), 1)
        ProcessLabWriteLine(text: model.phase == .puttingBack ? "Putting back what was written\u{2026}" : "\(model.size(model.done)) of \(model.size(model.all))", size: 12)
        GeometryReader { space in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: sz(3)).fill(Neon.cardHi)
                RoundedRectangle(cornerRadius: sz(3)).fill(Neon.textPrimary).frame(width: space.size.width * part)
            }
        }
        .frame(height: sz(6)).accessibilityElement().accessibilityLabel("Written so far").accessibilityValue(part.formatted(.percent.precision(.fractionLength(0)).locale(model.locale)))
        if model.isStuck { ProcessLabWrong(text: ProcessLabLargeWrite.noAnswer) }
    }

    private var buttons: some View {
        HStack(spacing: sz(8)) {
            Spacer(minLength: 0)
            switch model.phase {
            case .form:
                ProcessButton(title: "Cancel") { [weak model] in model?.escape() }.help("Writes nothing (Escape)")
                ProcessButton(title: press, isOn: model.canWrite) { [weak model] in model?.enter() }.help("Writes it; \(ProcessLabLargeWrite.list) can put it back (Return)")
            case .working: ProcessButton(title: "Cancel") { [weak model] in model?.cancel() }.help("Ends it and puts back what was written (Escape)")
            case .puttingBack: ProcessButton(title: "Cancel", isOn: false) {}
            case .done: ProcessButton(title: "Done") { [weak model] in model?.close() }.help("Closes this sheet (Return)")
            }
        }
    }
}

struct ProcessLabWriteLine: View {
    let text: String
    var size: CGFloat = 11
    var body: some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(size)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ProcessLabLoadMemoryView: View {
    @ObservedObject var model: ProcessLabLoadMemory
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 600 * scale, height: 480 * scale) }

    var body: some View {
        ProcessLabWriteFrame(model: model, title: "Load Saved Memory into \u{201C}\(model.program)\u{201D}", press: "Load", sum: model.sum, isWrong: !model.isOpen || model.wrong != nil || model.fault != nil || model.isTooMuch) {
            if !model.about.isEmpty { ProcessLabWriteLine(text: model.about) }
            if model.isDownloaded { ProcessLabWrong(text: ProcessLabLoadMemory.downloaded) }
            if let warning = model.warning { ProcessLabWrong(text: warning) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: sz(10)) { ForEach(model.rows) { row($0) } }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func row(_ row: ProcessLabLoadMemory.Row) -> some View {
        let wrong = model.trouble(row), id = row.id, name = "Range \(id + 1)"
        return VStack(alignment: .leading, spacing: sz(3)) {
            Toggle(isOn: Binding(get: { model.isOn(row) }, set: { [weak model] in model?.tick(id, $0) })) {
                Text(verbatim: row.was).monospacedDigit().font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail).help(Text(verbatim: row.was))
            }
            .toggleStyle(.checkbox).disabled(wrong != nil).accessibilityLabel(Text(verbatim: "\(name), \(row.was)")).accessibilityHint(Text(verbatim: wrong ?? ""))
            HStack(spacing: sz(5)) {
                Text("Goes to").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize().accessibilityHidden(true)
                ProcessLabField(prompt: "Address", voice: "First address for \(name.lowercased())", text: row.to, set: { [weak model] in model?.move(id, to: $0) }, enter: { [weak model] in model?.enter() }, escape: { [weak model] in model?.escape() })
                    .frame(width: sz(190))
                Spacer(minLength: 0)
            }
            if let wrong { ProcessLabWrong(text: wrong) } else { ProcessLabWriteLine(text: model.lines(row).joined(separator: " ")) }
        }
    }
}

struct ProcessLabFillView: View {
    @ObservedObject var model: ProcessLabFill
    static let fromVoice = "First address to fill", toVoice = "Last address to fill", withVoice = "What to fill with"
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 560 * scale, height: 300 * scale) }

    var body: some View {
        ProcessLabWriteFrame(model: model, title: "Fill Memory of \u{201C}\(model.program)\u{201D}", press: "Fill", sum: model.sum, isWrong: !model.isOpen || model.refused != nil || model.fault != nil || model.isTooMuch || model.found[0]?.wrong != nil) {
            HStack(spacing: sz(8)) {
                field("From", "Address", Self.fromVoice, model.from) { [weak model] in model?.from = $0 }
                field("To", "Address", Self.toVoice, model.to) { [weak model] in model?.to = $0 }
            }
            .help("Both addresses belong to what is filled")
            HStack(spacing: sz(8)) {
                field("With", model.isText ? "Text" : "Bytes, as 00 or DE AD", Self.withVoice, model.with) { [weak model] in model?.with = $0 }
                Picker("Kind of what to fill with", selection: Binding(get: { model.isText }, set: { [weak model] in model?.isText = $0 })) {
                    Text("Hex").tag(false)
                    Text("Text").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .help("Repeated from the first address on. A text is written as UTF-8.")
            if let large = model.large { ProcessLabWriteLine(text: large) }
            if let cut = model.cut { ProcessLabWriteLine(text: cut) }
            if let held = model.heldWords { ProcessLabWriteLine(text: held) }
        }
    }

    private func field(_ title: String, _ prompt: String, _ voice: String, _ text: String, _ set: @escaping (String) -> Void) -> some View {
        HStack(spacing: sz(5)) {
            Text(title).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize().accessibilityHidden(true)
            ProcessLabField(prompt: prompt, voice: voice, text: text, set: set, enter: { [weak model] in model?.enter() }, escape: { [weak model] in model?.escape() })
        }
    }
}

final class ProcessLabWriteSheet: NSWindow {
    let model: ProcessLabLargeWrite
    var onLeave: () -> Void = {}
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }

    static func loading(_ model: ProcessLabLoadMemory) -> ProcessLabWriteSheet {
        ProcessLabWriteSheet(model, "Load Saved Memory", ProcessLabLoadMemoryView.size(scale: ThemeRuntime.scale)) { ProcessLabLoadMemoryView(model: model) }
    }
    static func filling(_ model: ProcessLabFill) -> ProcessLabWriteSheet {
        ProcessLabWriteSheet(model, "Fill Memory", ProcessLabFillView.size(scale: ThemeRuntime.scale)) { ProcessLabFillView(model: model) }
    }

    private init<Content: View>(_ model: ProcessLabLargeWrite, _ title: String, _ size: NSSize, @ViewBuilder _ content: @escaping () -> Content) {
        self.model = model
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds addresses
        isExcludedFromWindowsMenu = true
        self.title = title              // never a text of the program or the file
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { content() })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(size)
        model.close = { [weak self] in self?.leave() }
        // By selector: macOS forgets it with this object.
        NotificationCenter.default.addObserver(self, selector: #selector(look), name: NSWindow.didChangeOcclusionStateNotification, object: self)
    }
    @objc private func look() { model.isVisible = !isCovered(self) }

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
