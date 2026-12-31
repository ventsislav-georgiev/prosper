import StatsCore
import SwiftUI

/// #3442: Settings › Process Inspector: the switches of the notices and their rules.
struct ProcessNoticePane: View {
    @ObservedObject var model: ProcessNotices

    static let keeps = "macOS keeps notices in its own list, Notification Center, until you clear them there; the names of programs can show on the locked screen. At most one comes in 5 seconds; what happens meanwhile is counted in one notice."
    static let refused = "macOS does not let Prosper send notices, so nothing comes."
    static let waits = "Nothing comes until you answer the question of macOS."

    static func words(_ kind: ProcessNoticeKind) -> String {
        switch kind {
        case .started: "Your own programs, at once. Those of other users only while the Process Inspector's window is open. On a busy Mac this takes about 1 to 2 seconds of processor time in an hour."
        case .ended: "With how long the program ran and how it ended. Together with new programs it costs nothing more."
        case .added: "When a program puts an agent or a daemon where macOS starts it by itself. A hint, no protection: a service whose file is changed in place, or that an app registers from inside itself, is not seen. Watching the folders costs nothing while they stay as they are."
        case .removed: "When an agent or a daemon is taken out of these folders."
        }
    }

    var body: some View {
        NeonSection("Notices", footer: Self.keeps) {
            NeonRow("New programs", subtitle: subtitle(.started)) { control(.started, "New programs") }
            NeonRow("Ended programs", subtitle: subtitle(.ended)) { control(.ended, "Ended programs") }
            NeonRow("New services", subtitle: subtitle(.added)) { control(.added, "New services") }
            NeonRow("Removed services", subtitle: subtitle(.removed)) { control(.removed, "Removed services") }
            NeonRow("Sound with a notice", subtitle: "One for each notice, not one for each program.") {
                Toggle("", isOn: Binding { model.choice.hasSound } set: { model.set(hasSound: $0) }).labelsHidden().accessibilityLabel("Sound with a notice")
            }
        }
        .onAppear { model.look() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.look() }
        NeonSection("Rules for notices of programs", footer: ProcessNoticeRuleWords.programs) { ProcessNoticeRuleList(model: model, isOfServices: false) }
        NeonSection("Rules for notices of services", footer: ProcessNoticeRuleWords.services) { ProcessNoticeRuleList(model: model, isOfServices: true) }
    }

    private func subtitle(_ kind: ProcessNoticeKind) -> String { Self.subtitle(kind, isOn: model.choice.on.contains(kind), isAllowed: model.isAllowed) }
    static func subtitle(_ kind: ProcessNoticeKind, isOn: Bool, isAllowed: Bool?) -> String {
        guard isOn, isAllowed != true else { return words(kind) }
        return isAllowed == nil ? waits : refused
    }

    private func control(_ kind: ProcessNoticeKind, _ title: String) -> some View {
        HStack(spacing: sz(8)) {
            if model.choice.on.contains(kind), model.isAllowed == false {
                Button("System Settings\u{2026}") { model.openSettings() }.buttonStyle(.neon).fixedSize()
            }
            Toggle("", isOn: Binding { model.choice.on.contains(kind) } set: { model.set(kind, $0) }).labelsHidden().accessibilityLabel(title)
        }
    }
}

enum ProcessNoticeRuleWords {
    static let how = "The list is read from the top, and the first rule that fits decides; when none fits there is no notice. * stands for any characters, ? for exactly one, and the pattern has to cover the whole text. Upper and lower case are the same. "
    static let programs = how + "A pattern with a / is compared with the whole path, one without with the name: Safari, git*, /usr/bin/*, /Applications/*."
    static let services = how + "A pattern with a / is compared with the path of the service's file, one without with its label: com.example.*, /Library/LaunchDaemons/*."

    static func rule(_ rule: NoticeRule) -> String { "\(rule.isIncluded ? "Include" : "Leave out") \(ProcessText.shown(rule.pattern))" }
    static func refusal(_ why: NoticeRules.Refusal) -> String {
        switch why {
        case .empty: "Type a pattern first."
        case .tooLong: "This pattern is too long: at most \(NoticeRules.longest) bytes."
        case .tooMany: "The list is full: at most \(NoticeRules.most) rules."
        }
    }

    /// The try-out. A text with a "/" is a path, and the name is its last part.
    static func verdict(_ rules: NoticeRules, _ typed: String, isOfServices: Bool) -> String {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return isOfServices ? "Type a label or the path of a file to see which rule decides." : "Type a name or a path to see which rule decides." }
        let last = (typed as NSString).lastPathComponent, isPath = typed.contains("/")
        let name = !isPath ? typed : isOfServices ? (last as NSString).deletingPathExtension : last
        guard let place = rules.deciding(name: name, path: isPath ? typed : nil), rules.rules.indices.contains(place) else {
            let isUnknown = !isPath && rules.rules.contains(where: \.isOfPath)
            return "No rule fits, so there is no notice." + (isUnknown ? " Rules with a / need the whole path." : "")
        }
        let one = rules.rules[place]
        return "Rule \(place + 1) decides, \(rule(one)): \(one.isIncluded ? "a notice comes." : "no notice.")"
    }
}

/// One list of rules: each is changed where it stands, and moved by its buttons or by its handle.
struct ProcessNoticeRuleList: View {
    @ObservedObject var model: ProcessNotices
    let isOfServices: Bool
    @State private var typed = ""
    @State private var isIncluded = false
    @State private var tried = ""
    @State private var said: String?

    private var rules: NoticeRules { model.rules(isOfServices) }
    private func change(_ change: (inout NoticeRules) -> NoticeRules.Refusal?) -> Bool {
        var new = rules
        let why = change(&new)
        said = why.map(ProcessNoticeRuleWords.refusal)
        if why == nil { model.set(new, isOfServices) }
        return why == nil
    }
    private func add() { if change({ $0.add(NoticeRule(isIncluded, typed)) }) { typed = "" } }

    /// What a dragged rule carries: a text that only this list takes.
    static func mark(_ place: Int, isOfServices: Bool) -> String { "prosper-notice-rule/\(isOfServices ? "services" : "programs")/\(place)" }
    static func place(_ mark: String, isOfServices: Bool) -> Int? {
        let start = "prosper-notice-rule/\(isOfServices ? "services" : "programs")/"
        return mark.hasPrefix(start) ? Int(mark.dropFirst(start.count)) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            HStack(spacing: sz(8)) {
                ProcessNoticeWay(isIncluded: $isIncluded)
                TextField("Pattern", text: $typed).onSubmit(add).accessibilityLabel("Pattern of a new rule")
                Button("Add", action: add).buttonStyle(.neon).fixedSize().help("Puts the rule at the top. One with the same pattern is changed where it is")
            }
            if let said { Text(said).font(Neon.font(.caption)).foregroundStyle(Neon.textPrimary) }
            if rules.rules.isEmpty {
                Text("There is no rule, so there is no notice.").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: sz(4)) {
                        ForEach(Array(rules.rules.enumerated()), id: \.offset) { place, rule in row(place, rule) }
                    }
                    .padding(.trailing, sz(16))         // room for a scroll bar that stays
                }
                .frame(height: sz(min(CGFloat(rules.rules.count) * 30, 240)))
            }
            NeonDivider()
            TextField(isOfServices ? "Try a label or a path" : "Try a name or a path", text: $tried).accessibilityLabel("Try the rules")
            Text(ProcessNoticeRuleWords.verdict(rules, tried, isOfServices: isOfServices)).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .textFieldStyle(.roundedBorder)
    }

    private func row(_ place: Int, _ rule: NoticeRule) -> some View {
        let last = rules.rules.count - 1
        return HStack(spacing: sz(6)) {
            Image(systemName: "line.3.horizontal").foregroundStyle(Neon.textSecondary).help("Drag to move this rule").accessibilityHidden(true)
                .draggable(Self.mark(place, isOfServices: isOfServices))
            Text("\(place + 1)").font(Neon.font(.caption)).monospacedDigit().foregroundStyle(Neon.textSecondary).frame(width: sz(26), alignment: .trailing)
            ProcessNoticeWay(isIncluded: Binding { rule.isIncluded } set: { new in _ = change { $0.change(place, to: NoticeRule(new, rule.pattern)) } })
            ProcessNoticePatternField(pattern: rule.pattern) { new in change { $0.change(place, to: NoticeRule(rule.isIncluded, new)) } }
            button("arrow.up", "Move rule \(place + 1) up", isOn: place > 0) { $0.move(place, to: place - 1) }
            button("arrow.down", "Move rule \(place + 1) down", isOn: place < last) { $0.move(place, to: place + 1) }
            button("minus.circle", "Remove rule \(place + 1)", isOn: true) { $0.remove(place) }
        }
        .frame(height: sz(26))
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { dropped, _ in
            guard let from = dropped.first.flatMap({ Self.place($0, isOfServices: isOfServices) }) else { return false }
            return change { $0.move(from, to: place); return nil }
        }
    }

    private func button(_ image: String, _ words: String, isOn: Bool, _ run: @escaping (inout NoticeRules) -> Void) -> some View {
        Button { _ = change { run(&$0); return nil } } label: { Image(systemName: image) }
            .buttonStyle(.borderless).disabled(!isOn).help(words).accessibilityLabel(words)
    }
}

/// Include or Leave Out.
struct ProcessNoticeWay: View {
    @Binding var isIncluded: Bool
    var body: some View {
        Picker("", selection: $isIncluded) {
            Text("Include").tag(true)
            Text("Leave out").tag(false)
        }
        .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("Include or leave out")
    }
}

/// Changed with Return or by leaving the field. What is refused goes back to what it was.
struct ProcessNoticePatternField: View {
    let pattern: String, change: (String) -> Bool
    @State private var typed: String
    @FocusState private var isFocused: Bool

    init(pattern: String, change: @escaping (String) -> Bool) {
        (self.pattern, self.change) = (pattern, change)
        _typed = State(initialValue: pattern)
    }

    var body: some View {
        TextField("Pattern", text: $typed).focused($isFocused).onSubmit(take).accessibilityLabel("Pattern")
            .onChange(of: isFocused) { _, isIn in if !isIn { take() } }
            .onChange(of: pattern) { _, new in typed = new }
    }
    private func take() { if typed != pattern, !change(typed) { typed = pattern } }
}
