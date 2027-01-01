import ProcessMemoryCore
import SwiftUI

/// #3400: from top to bottom: the program, the progress, the hits beside the search panel, a border, the kept list.
struct ProcessLabView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    /// #3511
    @ObservedObject var offers: ProcessLabOffers
    /// The height when the drag began.
    @State private var from: Double?
    static let none = "No program is open", pick = "Choose Program\u{2026}", again = "Open Again", files = "Loaded Files", regions = "Memory Regions", bytes = "Bytes"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 980 * scale, height: 700 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 520 * scale) }

    init(model: ProcessLabModel) { (self.model, session, offers) = (model, model.session, model.picker.offers) }

    var body: some View {
        VStack(spacing: 0) {
            top
            ProcessLabPauseLine(session: session)
            ProcessLabGoToView(model: model).zIndex(2)
            if isBusy { progress }
            ProcessLabSavedLine(saved: model.saved)
            border
            GeometryReader { space in
                let scale = Double(ThemeRuntime.scale), high = ProcessLabSplit.shown(model.keptHeight, in: Double(space.size.height) / scale - 1 - ProcessLabTabRow.height(session))
                VStack(spacing: 0) {
                    if session.tabs.count > 1 { ProcessLabTabRow(model: model, session: session, room: space.size.width) }     // #3603
                    HStack(spacing: 0) {
                        hits
                        Rectangle().fill(Neon.stroke).frame(width: 1)
                        ProcessLabPanelView(model: model)
                    }
                    .frame(maxHeight: .infinity)
                    border.overlay { handle(high, scale) }.zIndex(1)
                    KeptTableView(model: model.kept, generation: liveTheme.generation, saved: model.saved).frame(height: (high * scale).rounded())
                }
            }
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    // MARK: the program

    private var top: some View {
        HStack(spacing: sz(8)) {
            if let program = session.program {
                Image(nsImage: model.icons.image(for: program.path)).resizable().scaledToFit().frame(width: sz(24), height: sz(24))
                    .foregroundStyle(Neon.textPrimary).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: sz(4)) {
                // #3511: the offer stands in the place of "No program is open", and under a program that has ended.
                let showsName = session.program != nil || offers.offer == nil
                if showsName || session.status != nil {
                    VStack(alignment: .leading, spacing: sz(1)) {
                        if showsName {
                            HStack(spacing: sz(6)) {
                                Text(verbatim: name).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(name)
                                ProcessLabPausedWord(session: session)
                            }
                        }
                        if let status = session.status {
                            Text(verbatim: status).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(status)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if let offer = offers.offer { ProcessLabOfferLine(offers: offers, row: offer, icon: model.icons.image(for: offer.found.seen.path)) }
            }
            Spacer(minLength: sz(8))
            if let look = ProcessLabChanging(session) {
                if look.isAllowed { Text(ProcessLabChanging.allowed).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }
                ProcessButton(title: look.title, isOn: look.isOn) { [weak session] in session?.pressChanging() }.help(look.hint).accessibilityHint(look.hint)
            }
            ProcessLabPauseButton(session: session)
            if model.openAgain != nil {
                ProcessButton(title: Self.again) { [weak session] in session?.openItAgain() }.help("Opens the same program, which was started again. You are asked first.")
            }
            if session.state == .open {
                ProcessLabWindowButtons(model: model) {
                    ProcessButton(title: Self.files) { [weak model] in model?.showFiles() }
                        .help("Shows the files this program has loaded and the names in them (\u{2325}\u{2318}L)")
                }
            }
            if session.state == .none { ProcessLabPracticeButton(practice: model.practice) }      // #3558
            ProcessButton(title: Self.pick) { [weak model] in model?.open(.picker) }.help("Choose the program to look into")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).frame(minHeight: sz(44))
        .background(Neon.card)
        .contentShape(Rectangle())
        .stableContextMenu("process-lab-bar", entries: ProcessLabBarMenu(session, model.practice), run: { [weak model] (verb: ProcessLabBarMenu.Verb) in model?.run(verb) }) { look, run in
            if let changing = look.changing { Button(changing.title) { run(.changing) }.disabled(!changing.isOn) }
            Button(Self.pick) { run(.pick) }
            if look.hasPractice { Button(ProcessLabPracticeWords.title) { run(.practice) } }      // #3558
            // #3603
            Button(ProcessLabTabRow.new) { run(.newTab) }.keyboardShortcut("t").disabled(look.whyNotAdd != nil).help(look.whyNotAdd ?? "")
            Button(ProcessLabTabRow.reopen) { run(.reopenTab) }.keyboardShortcut("t", modifiers: [.command, .shift]).disabled(look.whyNotReopen != nil).help(look.whyNotReopen ?? "")
            Button(Self.files) { run(.files) }.disabled(!look.isOpen)
            Button(Self.bytes) { run(.bytes) }.disabled(!look.isOpen)
            Button(ProcessLabCodeWindow.title) { run(.code) }.disabled(!look.isOpen)
            Button(Self.regions) { run(.regions) }.disabled(!look.isOpen)
            Button(ProcessLabMemoryTextsWindow.title) { run(.texts) }.disabled(!look.isOpen)       // #3530
            Button(ProcessLabPictureWindow.title) { run(.picture) }.disabled(!look.isOpen)       // #3502
            Button(ProcessLabStructuresWindow.title) { run(.structures) }
            Button(ProcessLabChangesWindow.title) { run(.changes) }
            Button(ProcessLabScriptsWindow.title) { run(.scripts) }       // #3546
            Button(ProcessLabPathsWindow.title) { run(.ways) }.disabled(!look.isOpen)
            Button(ProcessLabModel.names + "\u{2026}") { run(.names) }
            Button(ProcessLabModel.goTo + "\u{2026}") { run(.goTo) }.disabled(!look.isOpen)
            Button(ProcessLabTypesWindow.item) { run(.types) }       // #3573
            Button("Hotkeys for the Search\u{2026}") { run(.hotkeys) }
            Button(ProcessLabSmallPanel.title) { run(.smallPanel) }
            Button(ProcessLabFileBytesWindow.menuTitle) { run(.openFile) }
        }
    }


    private var name: String {
        guard let program = session.program else { return Self.none }
        let name = ProcessText.shown(program.name)
        return name.isEmpty ? "Without a name" : name
    }

    // MARK: the progress

    private var isBusy: Bool { if case .searching = session.panel.phase { true } else { session.state == .opening } }

    private var progress: some View {
        HStack(spacing: sz(8)) {
            GeometryReader { space in
                ZStack(alignment: .leading) {
                    Capsule().fill(Neon.cardHi).overlay(Capsule().stroke(Neon.stroke, lineWidth: 1))
                    Capsule().fill(Neon.blue).frame(width: space.size.width * share)
                }
            }
            .frame(height: sz(6))
            .accessibilityElement().accessibilityLabel("Progress").accessibilityValue(session.status ?? "")
            if session.state == .opening {
                ProcessButton(title: "Cancel") { [weak model] in _ = model?.escape() }.help("Does not open this program (\(ScanKey.escape.rawValue))")
            } else {
                ProcessLabControl(item: ProcessLabItem(.cancel, session.panel), model: model)
            }
        }
        .padding(.horizontal, sz(10)).padding(.bottom, sz(6)).background(Neon.card)
    }

    private var share: Double {
        guard case .searching(let search) = session.panel.phase, let now = search.progress, now.all > 0 else { return 0 }
        return min(1, Double(now.done) / Double(now.all))
    }

    // MARK: the hits

    private var hits: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                Text(count).monospacedDigit().font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                if let note = model.note { Text(note).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(note) }
                if let left = model.hand.left, left.box !== model.kept {
                    ProcessButton(title: "Put Back Anyway") { [weak model] in model?.hand.putBackAnyway() }.help("Writes the values from before over those that are there now")
                }
                Spacer(minLength: 0)
                ProcessButton(title: "Add Address\u{2026}") { [weak model] in model?.open(.add) }.help("Puts an address that you type into the list below")
                ProcessButton(title: "Keep \u{2193}", isOn: model.whyNotKeep == nil) { [weak model] in if let model { model.keep(model.chosen) } }
                    .help(model.whyNotKeep ?? "Puts the selected results into the list below (Return)")
                    .accessibilityLabel("Keep the selected results").accessibilityHint(model.whyNotKeep ?? "")
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).background(Neon.card)
            border
            ProcessLabHitsView(model: model, session: session, generation: liveTheme.generation)
                .overlay {
                    if let instead {
                        Text(instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
        }
        .frame(maxWidth: .infinity)
    }

    private var count: String {
        guard session.count > 0 else { return "Results" }
        let number = session.count.formatted(.number.locale(session.locale))
        return (session.count == 1 ? "1 result" : "\(number) results") + (session.isOld ? ", as last seen" : "")
    }
    private var instead: String? {
        guard session.count == 0 else { return nil }
        switch session.panel.phase {
        case .noProgram, .programRefused, .programEnded: return session.state == .opening ? nil : "Choose a program to look into."
        case .before: return session.panel.fields.rule == .formula ? "Type a formula about the value, then press Return." : "Type the value that the program shows now, then press Return."
        case .searching, .between: return nil
        }
    }

    // MARK: the border that can be moved

    private func handle(_ now: Double, _ scale: Double) -> some View {
        Color.clear.frame(height: sz(7)).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeUpDown.set() } else if from == nil { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = from ?? now
                    from = start
                    model.move(kept: start - Double(drag.translation.height) / scale, isDone: false)
                }
                .onEnded { _ in
                    from = nil
                    model.move(kept: model.keptHeight, isDone: true)
                    NSCursor.arrow.set()
                })
            .accessibilityElement()
            .accessibilityLabel("Border between the results and the kept list")
            .accessibilityAdjustableAction { way in model.move(kept: now + (way == .increment ? 20 : -20), isDone: true) }
    }
}

/// #3418: how the button and the menu item stand that ask whether the program may be changed, or take that back.
struct ProcessLabChanging: Equatable {
    static let ask = "Allow Changing\u{2026}", asking = "Waiting for Your Answer", stop = "Stop Changing", allowed = "Changing allowed"
    let title: String, hint: String, isOn: Bool, isAllowed: Bool

    /// nil: no program is open.
    @MainActor init?(_ session: ProcessLabSession) {
        guard session.state == .open else { return nil }
        (title, hint, isOn, isAllowed) = switch session.changing {
        case .no: (Self.ask, "Asks you whether Prosper may change values in this program", true, false)
        case .asking: (Self.asking, "The question whether Prosper may change this program is open. Answer it there.", false, false)
        case .yes: (Self.stop, "Prosper may then only read this program, until you allow changing again", true, true)
        case .stopping: (Self.stop, "Changing is being stopped", false, true)
        }
    }
}

/// The picker as a sheet.
struct ProcessLabPickerSheet: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessLabModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Choose a Program").font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                Spacer()
                ProcessButton(title: "Cancel") { [weak model] in model?.close(.picker) }.help("Closes this list (Escape)")
            }
            .padding(.horizontal, sz(8)).padding(.vertical, sz(6)).background(Neon.card)
            ProcessLabPickerView(picker: model.picker)
        }
    }
}

/// #3400: an address typed by hand.
struct ProcessLabAddSheet: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var add: ProcessLabAdd
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 440 * scale, height: 320 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text("Add an Address").font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            ProcessLabLabelled("Address") {
                ProcessLabField(prompt: "", voice: "Address", text: add.address, set: { [weak add] in add?.address = $0 }, enter: { [weak add] in add?.add() }, escape: { [weak add] in add?.leave() },
                                // A moment later: while it is made it is in no window.
                                made: { field in DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) } })
            }
            Group {
                if let refusal = add.refusal {
                    HStack(alignment: .firstTextBaseline, spacing: sz(6)) {
                        ProcessLabWrong(text: PlaceWords.refusal(refusal.reason, locale: .current))
                        if let better = refusal.suggestion { ProcessButton(title: PlaceWords.suggestion(better)) { [weak add] in add?.address = better } }
                    }
                } else {
                    Text(add.quoted.map(PlaceWords.quoted) ?? PlaceWords.hint).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
            ProcessLabLabelled("Kind") {
                Picker("", selection: $add.kind) {
                    ForEach(ProcessLabAdd.kinds.map(ProcessLabAdd.Kind.number) + ProcessLabAdd.lengths, id: \.self) { Text($0.title(add.locale)).tag($0) }
                    if !add.own.isEmpty {
                        Divider()
                        ForEach(add.own.map(ProcessLabAdd.Kind.own), id: \.self) { Text($0.title(add.locale)).tag($0) }
                    }
                }
                .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel("Kind of value")
            }
            // #3590
            if add.kind.hasLength {
                ProcessLabLabelled("Length") {
                    HStack(spacing: sz(6)) {
                        ProcessLabField(prompt: "", voice: "Length in bytes", text: add.length, set: { [weak add] in add?.length = $0 }, enter: { [weak add] in add?.add() }, escape: { [weak add] in add?.leave() })
                            .frame(width: sz(90))
                        Text("bytes").font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
                        Spacer(minLength: 0)
                    }
                }
                if let fault = add.lengthFault { ProcessLabWrong(text: fault).padding(.leading, sz(ProcessLabPanelView.labels) + sz(8)) }
            }
            ProcessLabLabelled("Name") {
                ProcessLabField(prompt: "", voice: "Name", text: add.name, set: { [weak add] in add?.name = $0 }, enter: { [weak add] in add?.add() }, escape: { [weak add] in add?.leave() })
            }
            Spacer(minLength: 0)
            HStack(spacing: sz(8)) {
                Spacer()
                ProcessButton(title: "Cancel") { [weak add] in add?.leave() }.help("Adds nothing (Escape)")
                ProcessButton(title: "Add") { [weak add] in add?.add() }.help("Adds this address to the kept list (Return)")
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }
}
