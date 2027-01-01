import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3400: one control of the search panel as it is drawn: how it stands, what it holds, and the event that each act sends.
struct ProcessLabItem {
    struct Option {
        let title: String, isOn: Bool, event: ScanEvent
        /// #3589: why it is grey; and a line above it.
        var reason: String?, beginsPart = false
    }
    enum Form {
        /// `isChosen`: a preset that holds now.
        case button(ScanEvent, isChosen: Bool)
        case field(String, (String) -> ScanEvent)
        case tick(Bool, (Bool) -> ScanEvent)
        case choice([Option])
        /// #3447: the lines of several values.
        case table
    }
    let control: ScanControl, look: ScanLook, note: ScanNote?, form: Form
    /// What a field takes.
    var prompt = ""

    /// Why it is grey, or what it is and its key.
    var hint: String {
        look.reason ?? look.voice + (look.key.map { " (\($0.rawValue))" } ?? "") + (control == .changedOnly ? ". \(ScanWords.changedOnly)" : "")
    }

    init(_ control: ScanControl, _ panel: ScanPanel) {
        let fields = panel.fields
        (self.control, look, note) = (control, panel.look(control), panel.note(control))
        func pages(_ now: PageNeed, _ event: (PageNeed) -> ScanEvent) -> Form {
            .choice(PageNeed.allCases.map { Option(title: ScanWords.name($0), isOn: $0 == now, event: event($0)) })
        }
        switch control {
        case .search: form = .button(.search, isChosen: false)
        case .next: form = .button(.next, isChosen: false)
        case .undo: form = .button(.undo, isChosen: false)
        case .cancel: form = .button(.cancel, isChosen: false)
        case .value:
            form = .field(fields.typed, ScanEvent.value)
            prompt = fields.rule == .formula ? "value > 100" : fields.shape == .together ? "4:100 F:1.5" : fields.shape == .bits && !fields.asNumber ? "1?0 1101" : ""
        case .secondValue: form = .field(fields.secondValue, ScanEvent.secondValue)
        case .hex: form = .tick(fields.isHex, ScanEvent.hex)
        case .rule:
            form = .choice(panel.allRules.map { Option(title: ScanWords.name($0, shape: fields.shape, isPercent: fields.isPercent), isOn: $0 == fields.rule, event: .rule($0), reason: panel.whyNot($0)) })
        case .not: form = .tick(fields.isNot, ScanEvent.not)
        case .percent: form = .tick(fields.isPercent, ScanEvent.percent)
        case .ignoreCase: form = .tick(fields.ignoresCase, ScanEvent.ignoreCase)
        case .kind: form = .choice(ValueShape.allCases.map { Option(title: ScanWords.name($0), isOn: fields.own == nil && $0 == fields.shape, event: .shape($0)) } + Self.ownTypes(panel))
        case .sign: form = .choice([true, false].map { Option(title: ScanWords.sign($0), isOn: $0 == (fields.own?.type.hasSign ?? fields.withSign), event: .sign($0)) })
        case .step: form = .choice([false, true].map { Option(title: fields.shape.setsStep ? "Set by the kind" : ScanWords.step(everyByte: $0, type: fields.type), isOn: $0 == fields.everyByte, event: .everyByte($0)) })
        case .start: (form, prompt) = (.field(fields.start, ScanEvent.start), "first address")
        case .end: (form, prompt) = (.field(fields.end, ScanEvent.end), "last address")
        case .allMemory: form = .button(.allMemory, isChosen: panel.isAllMemory)
        case .rounding: form = .choice(DecimalRounding.allCases.map { Option(title: ScanWords.name($0), isOn: $0 == fields.rounding, event: .rounding($0)) })
        case .ending: (form, prompt) = (.field(fields.ending, ScanEvent.ending), "any")
        case .writable: form = pages(fields.pages.writable, ScanEvent.writable)
        case .executable: form = pages(fields.pages.executable, ScanEvent.executable)
        case .copied: form = pages(fields.pages.copied, ScanEvent.copied)
        case .changedOnly: form = .tick(fields.pages.changedOnly, ScanEvent.changedOnly)
        case .usualPages: form = .button(.usualPages, isChosen: panel.isUsualPages)
        case .allPages: form = .button(.allPages, isChosen: panel.isAllPages)
        case .asNumber: form = .tick(fields.asNumber, ScanEvent.asNumber)
        case .bitCount: form = .field(fields.bitCount, ScanEvent.bitCount)
        case .table: form = .table
        case .order: form = .choice(ScanTogether.Order.allCases.map { Option(title: ScanWords.name($0), isOn: $0 == fields.table.order, event: .order($0)) })
        case .stretch: (form, prompt) = (.field(fields.table.stretch, ScanEvent.stretch), fields.table.order == .given ? "right behind each other" : "bytes")
        case .spacing: (form, prompt) = (.field(fields.table.spacing, ScanEvent.spacing), "4")
        case .base: form = .choice(panel.bases.map { Option(title: panel.title($0), isOn: $0 == panel.base, event: .base($0)) })
        case .repeats: form = .tick(panel.repeats && panel.still == nil, ScanEvent.repeats)
        }
    }

    /// #3589: after the kinds of everybody. Results keep the version of a type that they were found with, also when the settings have it no more.
    private static func ownTypes(_ panel: ScanPanel) -> [Option] {
        let own = panel.fields.own, all = panel.ownTypes + (own.map { own in panel.ownTypes.contains { $0.id == own.id } ? [] : [own] } ?? [])
        return all.enumerated().map { at, type in
            Option(title: ScanWords.short(.ownType(type.id == own?.id ? own ?? type : type)), isOn: type.id == own?.id, event: .ownType(type.id), beginsPart: at == 0)
        }
    }

    /// The way out that the note offers.
    var offer: ScanEvent? {
        guard note?.offer != nil else { return nil }
        return control == .value ? .takeOffer(.first) : control == .secondValue ? .takeOffer(.second) : nil
    }
}

/// #3400: the search panel: every control of ScanPanel, in the order in which it is filled in.
struct ProcessLabPanelView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    static let width = 330.0, labels = 88.0

    init(model: ProcessLabModel) { (self.model, session) = (model, model.session) }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: sz(6)) {
                HStack(spacing: sz(6)) {
                    part(.search)
                    part(.next)
                    part(.undo)
                    Spacer(minLength: 0)
                }
                .padding(.bottom, sz(2))
                ProcessLabAmountLine(model: model, session: session, amount: model.amount)
                row(.rule)
                row(.base)
                row(.value)
                if let help = session.panel.help { note(help) }
                ProcessLabValues(model: model, session: session)
                row(.bitCount)
                ticks([.asNumber])
                row(.secondValue)
                ticks([.hex, .not, .percent])
                ticks([.ignoreCase])
                row(.kind)
                if let help = session.panel.ownHelp { note(help) }
                row(.sign)
                row(.rounding)
                if item(.rounding).look.isThere { note(ScanWords.example(session.panel.fields.rounding, locale: session.panel.locale)) }
                ticks([.repeats])
                ProcessLabPauseTick(session: session)
                line
                head("Where to look", [.allMemory])
                row(.start)
                row(.end)
                ProcessLabLibraryRow(model: model, session: session)
                row(.step)
                row(.ending)
                line
                head("Kinds of pages", [.usualPages, .allPages])
                row(.writable)
                row(.executable)
                row(.copied)
                ticks([.changedOnly])
                if let left = session.panel.leftOut { note(left) }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(8))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: sz(Self.width))
        .background(Neon.card)
        .accessibilityElement(children: .contain).accessibilityLabel("Search panel")
    }

    private func item(_ control: ScanControl) -> ProcessLabItem { ProcessLabItem(control, session.panel) }
    private func part(_ control: ScanControl) -> some View { ProcessLabControl(item: item(control), model: model) }
    private var line: some View { Rectangle().fill(Neon.stroke).frame(height: 1).padding(.vertical, sz(2)) }

    private func head(_ title: String, _ presets: [ScanControl]) -> some View {
        HStack(spacing: sz(6)) {
            Text(title).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize().accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            ForEach(presets, id: \.self) { part($0) }
        }
    }

    private func row(_ control: ScanControl) -> some View { ProcessLabLine(item: item(control), model: model) }

    @ViewBuilder private func ticks(_ controls: [ScanControl]) -> some View {
        if controls.contains(where: { item($0).look.isThere }) {
            HStack(spacing: sz(12)) { ForEach(controls, id: \.self) { part($0) } }.padding(.leading, sz(Self.labels) + sz(8))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true).padding(.leading, sz(Self.labels) + sz(8))
    }
}

/// The name at the left, the control, and under it what is wrong with it.
struct ProcessLabLine: View {
    let item: ProcessLabItem
    let model: ProcessLabModel

    var body: some View {
        if item.look.isThere {
            ProcessLabLabelled(item.look.title, isOn: item.look.isOn) { ProcessLabControl(item: item, model: model) }
            if let wrong = item.note {
                HStack(alignment: .firstTextBaseline, spacing: sz(6)) {
                    ProcessLabWrong(text: wrong.text)
                    if let title = wrong.offer, let offer = item.offer { ProcessButton(title: title) { [weak model] in model?.session.send(offer) } }
                }
                .padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
            }
        }
    }
}

/// A name in the left column. VoiceOver hears it from the control.
struct ProcessLabLabelled<Content: View>: View {
    let title: String, isOn: Bool, content: Content
    init(_ title: String, isOn: Bool = true, @ViewBuilder content: () -> Content) { (self.title, self.isOn, self.content) = (title, isOn, content()) }

    var body: some View {
        HStack(spacing: sz(8)) {
            Text(title).font(Neon.font(12)).foregroundStyle(isOn ? Neon.textPrimary : Neon.textSecondary).lineLimit(2).multilineTextAlignment(.trailing)
                .frame(width: sz(ProcessLabPanelView.labels), alignment: .trailing).accessibilityHidden(true)
            content
        }
    }
}

/// What is wrong, beside its field.
struct ProcessLabWrong: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(4)) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
    }
}

/// One control. A hidden one is no view at all.
struct ProcessLabControl: View {
    let item: ProcessLabItem
    let model: ProcessLabModel

    var body: some View {
        if item.look.isThere {
            form.disabled(!item.look.isOn).help(item.hint)
                .accessibilityLabel(item.look.voice).accessibilityHint(item.look.reason ?? "")
        }
    }

    @ViewBuilder private var form: some View {
        let send: (ScanEvent) -> Void = { [weak model] in model?.session.send($0) }
        switch item.form {
        case .button(let event, let isChosen):
            ProcessButton(title: item.look.title, isOn: item.look.isOn, isMarked: isChosen) { send(event) }
                .accessibilityAddTraits(isChosen ? .isSelected : [])
        case .field(let text, let event):
            ProcessLabField(prompt: item.prompt, voice: item.look.voice, text: text, isOn: item.look.isOn, set: { send(event($0)) },
                            enter: { send(.enter) }, escape: { [weak model] in _ = model?.escape() }, made: { [weak model] in model?.fields[item.control] = ProcessLabModel.Field($0) })
        case .tick(let isOn, let event):
            Toggle(isOn: Binding(get: { isOn }, set: { send(event($0)) })) {
                Text(item.look.title).font(Neon.font(12)).foregroundStyle(item.look.isOn ? Neon.textPrimary : Neon.textSecondary).lineLimit(1).fixedSize()
            }
            .toggleStyle(.checkbox)
        case .table: ProcessLabTableRows(model: model, session: model.session)
        case .choice(let options):
            Picker("", selection: Binding(get: { options.firstIndex(where: \.isOn) ?? 0 }, set: { if options.indices.contains($0) { send(options[$0].event) } })) {
                let part = options.firstIndex(where: \.beginsPart) ?? options.count
                rows(options, 0..<part)
                // Not in the loop: there the line would bear the number of the option below it and be shown as the chosen one.
                if part < options.count { Divider(); rows(options, part..<options.count) }
            }
            .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func rows(_ options: [ProcessLabItem.Option], _ range: Range<Int>) -> some View {
        ForEach(range, id: \.self) { Text(options[$0].title).tag($0).selectionDisabled(options[$0].reason != nil) }
    }
}

/// A text field as those of the Process Inspector.
struct ProcessLabField: View {
    let prompt: String, voice: String, text: String
    var isOn = true
    let set: (String) -> Void
    var enter: () -> Void = {}, escape: () -> Void = {}, made: (NSTextField) -> Void = { _ in }

    var body: some View {
        ScaledTextField(placeholder: prompt, text: Binding(get: { text }, set: { if $0 != text { set($0) } }), onSubmit: enter, fontSize: 12, plain: true,
                        ground: Neon.cardHi, onCancel: escape, voice: voice, onMake: made)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, sz(6)).frame(height: sz(21))
            .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
            .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
            .opacity(isOn ? 1 : 0.55)
    }
}

/// #3397: one library as the range. It fills From and To.
struct ProcessLabLibraryRow: View {
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    static let voice = "Library to look in"
    static let onlyData = "Its code cannot be written, so with these pages only its data is found."

    var body: some View {
        let look = session.panel.look(.start), names = model.libraryNames
        ProcessLabLabelled("Library", isOn: look.isOn) {
            ProcessLabField(prompt: model.libraries == nil ? "not known" : "any", voice: Self.voice, text: model.libraryText, isOn: look.isOn,
                            set: { [weak model] in model?.libraryText = $0 }, enter: { [weak model] in model?.takeLibrary() }, escape: { [weak model] in _ = model?.escape() })
            // A search that runs draws this row again and again: a plain menu would close.
            StableMenu("processlab.libraries", entries: names, run: { [weak model] (name: String) in model?.takeLibrary(name) }) { names, run in
                ForEach(names, id: \.self) { name in Button(ProcessText.shown(name)) { run(name) } }
            } label: { _ in Image(systemName: "list.bullet").font(Neon.font(12)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(names.isEmpty)
                .accessibilityLabel("Libraries of this program")
        }
        .disabled(!look.isOn).help(look.reason ?? "The name of one library of the program. Return fills in where it begins and ends.")
        if let fault = model.libraryFault { ProcessLabWrong(text: ScanWords.library(fault)).padding(.leading, sz(ProcessLabPanelView.labels) + sz(8)) }
        if model.findsOnlyData {
            HStack(alignment: .firstTextBaseline, spacing: sz(6)) {
                Text(Self.onlyData).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                ProcessLabControl(item: ProcessLabItem(.allPages, session.panel), model: model)
            }
            .padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
        }
    }
}
