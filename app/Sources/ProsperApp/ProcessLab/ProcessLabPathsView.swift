import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3497: from top to bottom: the program, the address and the options, the map and what runs, the ways, and a word about them.
struct ProcessLabPathsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabPaths
    @ObservedObject var goTo: ProcessLabGoTo
    @ObservedObject var starts: ProcessLabStarts
    static let voice = "Address the ways lead to"
    static let goOn = "Go On", stop = "Stop Here", newMap = "New Map"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 960 * scale, height: 640 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 800 * scale, height: 500 * scale) }

    init(model: ProcessLabPaths) { (self.model, goTo, starts) = (model, model.goTo, model.starts) }

    private typealias Field = ProcessLabPathsForm.Field

    var body: some View {
        let read = model.read, line = starts.line
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
                    Text(verbatim: model.program.isEmpty ? ProcessLabView.none : model.program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: model.status).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(Text(verbatim: model.status)).frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                address.zIndex(1)
                options(read)
                if model.form.showsMore { more(read) }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card).zIndex(1)
            border
            if line.isShown {
                ProcessLabStartsLine(line: line, press: press)
                border
            }
            work(line)
            border
            bar
            border
            ProcessLabPathsTable(model: model, turn: model.listTurn, count: model.shownRows, columns: model.columns, generation: liveTheme.generation)
                .overlay {
                    if let instead = model.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            if model.found != nil {
                border
                Text(ProcessLabPaths.foot).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .padding(.horizontal, sz(10)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading).background(Neon.card)
            }
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    // MARK: the address

    private var address: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            HStack(spacing: sz(8)) {
                label("Address")
                ProcessLabGoToField(goTo: goTo, voice: Self.voice, hint: "Your names, functions, files and numbers, as in [health+8]+10. Down chooses a name, Return searches.") { [weak model] in model?.search() }
                    .overlay(alignment: .topLeading) { if !goTo.rows.isEmpty { ProcessLabGoToList(goTo: goTo).frame(minWidth: sz(340)).fixedSize(horizontal: false, vertical: true).offset(y: sz(23)) } }
                if model.isBusy || starts.isBusy {
                    ProcessButton(title: "Cancel") { [weak model] in model?.cancel() }.help(starts.isBusy ? ProcessLabStarts.Act.cancel.help : "Ends the search; what was found stays (Escape)")
                } else {
                    ProcessButton(title: "Search", isOn: model.whyNotSearch == nil) { [weak model] in model?.search() }
                        .help(Text(verbatim: model.whyNotSearch ?? "Searches for ways over pointers to this address (Return)")).accessibilityHint(Text(verbatim: model.whyNotSearch ?? ""))
                }
            }
            .zIndex(1)
            if !goTo.text.allSatisfy(\.isWhitespace) {
                if goTo.isWrong { ProcessLabWrong(text: goTo.said) } else {
                    Text(verbatim: goTo.said).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: the options

    private func options(_ read: ProcessLabPathsForm.Read) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            HStack(spacing: sz(8)) {
                choice("Most steps", PointerSearchSettings.depths.map { ($0, "\($0)") }, \.depth, "How many pointers a way can go over, one after the other")
                field("Largest offset", \.largest, width: 70, "How far from where a pointer leads the next one can lie. In hex; # before a decimal number.")
                field("Offsets per step", \.each, width: 44, prompt: "All", "How many offsets each step goes on with, the nearest first. Empty: all.")
                field("Known last offsets", \.known, width: nil, prompt: "+10 -8", "What the offsets of a way end with, in the order of the steps. In hex; # before a decimal number.")
            }
            HStack(spacing: sz(10)) {
                label("Start in")
                tick("The program", \.inProgram, "Ways that start in the program itself")
                tick("Its own libraries", \.inOwn, "Ways that start in libraries that came with the program")
                tick("macOS\u{2019} libraries", \.inApple, "Ways that start in libraries of macOS. The map gets larger.")
                Rectangle().fill(Neon.stroke).frame(width: 1, height: sz(14))
                tick("Also back", \.goesBack, "Offsets can be negative too. The search takes longer.")
                Spacer(minLength: 0)
                ProcessButton(title: model.form.showsMore ? "Less" : "More") { [weak model] in model?.form.showsMore.toggle() }
                    .help("Shows or hides the other options").accessibilityValue(model.form.showsMore ? "open" : "closed")
            }
            wrongs(read, [(.depth, ""), (.largest, "Largest offset"), (.each, "Offsets per step"), (.known, "Known last offsets"), (.starts, "")])
        }
    }

    private func more(_ read: ProcessLabPathsForm.Read) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            HStack(spacing: sz(8)) {
                choice("Offsets go in steps of", PointerSearchSettings.steps.map { ($0, "\($0)") }, \.step, "An offset that is no multiple of it is left out")
                field("Known ones may differ by", \.difference, width: 60, "How far from a known last offset, either way. In hex.")
                field("Most ways", \.most, width: 84, "At so many ways the search asks whether to go on")
                tick("Stop at a start", \.stopsAtStart, "Does not go further back from a place a way can start at")
                Spacer(minLength: 0)
            }
            HStack(spacing: sz(8)) {
                field("Start from address", \.lowest, width: 130, prompt: "any", "Ways that start before this address are left out")
                field("to", \.highest, width: 130, prompt: "any", "Ways that start after this address are left out")
                Spacer(minLength: 0)
            }
            wrongs(read, [(.step, ""), (.difference, "The difference"), (.most, "Most ways"), (.lowest, "Start from address"), (.highest, "Start to address")])
        }
    }

    private func label(_ text: String, isWrong: Bool = false) -> some View {
        Text(verbatim: text).font(Neon.font(11, weight: isWrong ? .semibold : .regular)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize().accessibilityHidden(true)
    }
    /// Right below the fields, with the name of the one meant.
    @ViewBuilder private func wrongs(_ read: ProcessLabPathsForm.Read, _ fields: [(Field, String)]) -> some View {
        ForEach(fields.filter { read.wrong[$0.0] != nil }, id: \.0) { field, name in ProcessLabWrong(text: (name.isEmpty ? "" : name + ": ") + (read.wrong[field] ?? "")) }
    }
    private func field(_ title: String, _ path: WritableKeyPath<ProcessLabPathsForm, String> & Sendable, width: Double?, prompt: String = "", _ hint: String) -> some View {
        HStack(spacing: sz(4)) {
            label(title)
            ProcessLabField(prompt: prompt, voice: title, text: model.form[keyPath: path], set: { [weak model] in model?.form[keyPath: path] = $0 }, enter: { [weak model] in model?.search() })
                .frame(width: width.map { sz($0) })
        }
        .help(hint)
    }
    private func tick(_ title: String, _ path: WritableKeyPath<ProcessLabPathsForm, Bool> & Sendable, _ hint: String) -> some View {
        Toggle(isOn: Binding(get: { model.form[keyPath: path] }, set: { model.form[keyPath: path] = $0 })) {
            Text(title).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
        }
        .toggleStyle(.checkbox).help(hint)
    }
    private func choice(_ title: String, _ all: [(Int, String)], _ path: WritableKeyPath<ProcessLabPathsForm, Int> & Sendable, _ hint: String) -> some View {
        HStack(spacing: sz(4)) {
            label(title)
            Picker("", selection: Binding(get: { model.form[keyPath: path] }, set: { model.form[keyPath: path] = $0 })) { ForEach(all, id: \.0) { Text(verbatim: $0.1).tag($0.0) } }
                .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel(title)
        }
        .help(hint)
    }

    // MARK: the map, and what runs

    private var press: (ProcessLabStarts.Act) -> Void { { [weak starts] in starts?.press($0) } }

    private func work(_ line: ProcessLabStarts.Line) -> some View {
        HStack(spacing: sz(8)) {
            switch model.work {
            case .none:
                Text(verbatim: line.besideMap ?? model.mapWords).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if model.made != nil, !starts.isBusy {
                    ProcessButton(title: Self.newMap) { [weak model] in model?.newMap() }.help("Makes the map anew, with the pointers of now. The ways stay until you search again.")
                }
                // #3618: alone, until the first start is saved.
                if !line.isShown, let save = line.buttons.first(where: { $0.act == .save }) { ProcessLabStartsButton(button: save, press: press) }
            case .asks:
                Image(systemName: "questionmark.circle").foregroundStyle(Neon.textPrimary).accessibilityHidden(true)
                Text(verbatim: model.progress).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                ProcessButton(title: Self.goOn) { [weak model] in model?.answer(goOn: true) }.help("Searches on, with twice as much room")
                ProcessButton(title: Self.stop) { [weak model] in model?.answer(goOn: false) }.help("Ends the search and lists what was found")
            case .map, .search:
                Text(verbatim: model.progress).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                GeometryReader { space in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Neon.cardHi).overlay(Capsule().stroke(Neon.stroke, lineWidth: 1))
                        Capsule().fill(Neon.blue).frame(width: space.size.width * model.share)
                    }
                }
                .frame(height: sz(6)).accessibilityElement().accessibilityLabel("Progress").accessibilityValue(Text(verbatim: model.progress))
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(4)).frame(minHeight: sz(32)).background(Neon.card)
    }

    // MARK: above the ways

    private var bar: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.countWords).monospacedDigit().font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(Text(verbatim: model.countWords))
            if model.canGoOn {
                ProcessButton(title: Self.goOn) { [weak model] in model?.goOn() }.help(Text(verbatim: model.goOnHint)).accessibilityHint(Text(verbatim: model.goOnHint))
            }
            Spacer(minLength: 0)
            HStack(spacing: sz(4)) {
                label("Value as")
                Picker("", selection: Binding(get: { model.form.type }, set: { model.form.type = $0 })) { ForEach(ProcessLabAdd.kinds, id: \.rawValue) { Text(ScanWords.name($0)).tag($0.rawValue) } }
                    .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("Type of the value")
            }
            .help("The type of the value where the ways lead, also of the rows that are kept")
            ProcessButton(title: "Copy", isOn: canAct) { [weak model] in if let model { model.copy(model.chosen) } }.help("Copies the selected ways as text (\u{2318}C)")
            ProcessButton(title: "Keep", isOn: canAct) { [weak model] in if let model { model.keep(model.chosen) } }
                .help(canAct ? "Puts rows into the kept list that follow the selected ways (Return)" : "Select ways first")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(4)).background(Neon.card)
    }
    private var canAct: Bool { model.stand == .open && model.found != nil && !model.chosen.isEmpty }
}
