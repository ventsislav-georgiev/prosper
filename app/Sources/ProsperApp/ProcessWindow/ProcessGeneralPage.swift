import AppKit
import StatsCore
import SwiftUI

/// #3122: what is known of the program so far.
struct ProcessDetailState {
    var row: ProcessRow
    /// nil: gone, or its pid is somebody else's now; or no reading has told yet (`isParentKnown`).
    var parent: ProcessRow?
    var isParentKnown = false
    var isEnded = false
    var facts = ProcessDetailAnswer<ProcessDetailFacts>.late
    var bundle = ProcessDetailAnswer<ProcessBundle>.late
    var signature = ProcessDetailAnswer<ProcessSignature>.late
    var folder = ProcessDetailAnswer<String>.late
    var session: ProcessRowSession?         // #3198
    var isNotResponding = false             // #3369
    var terminal = ProcessDetailAnswer<ProcessTerminal>.late        // #3237
}

/// The texts of the General page, and what can be pressed. No field is ever empty: it says why there is no value.
struct ProcessGeneralContent: Equatable {
    static let reading = "Reading\u{2026}"

    let name, signature, version, path, folder, started, parent, responsible, terminal, user, kind, bundleID, sandboxed, hardened: String
    let canOpenParent, canReveal, canAskArguments: Bool
    /// #3198: the only one without a line where there is none.
    let session: String?
    /// #3369: likewise: only for an app that takes no events now.
    let responding: String?

    init(_ state: ProcessDetailState, now: Date, locale: Locale = .current, zone: TimeZone = .current) {
        let row = state.row, bundle = state.bundle
        name = ProcessText.shown(bundle.value?.name ?? row.name)
        path = row.path.map(ProcessText.shown) ?? "macOS does not tell its file"
        signature = row.path == nil ? "Not known: macOS does not tell its file" : Self.text(state.signature, Self.text)
        version = Self.text(bundle) { Self.text($0, $0.version) }
        bundleID = Self.text(bundle) { Self.text($0, $0.identifier) }
        folder = Self.text(state.folder, ProcessText.shown)
        started = Self.started(row.id.started, now: state.isEnded ? nil : now, locale, zone)
        if let above = state.parent {
            parent = "\(above.shownName) (\(above.id.pid))"
        } else if row.parentPID == row.id.pid {
            parent = "None"
        } else {
            parent = state.isParentKnown ? "No longer there (\(row.parentPID))" : state.isEnded ? String(row.parentPID) : Self.reading
        }
        responsible = Self.text(state.facts) { facts in
            Self.text(facts.responsible) { $0.pid == row.id.pid ? "Itself" : "\($0.name.map(ProcessText.shown) ?? "Name not known") (\($0.pid))" }
        }
        terminal = Self.text(state.terminal) { Self.text($0, state.session) }
        user = row.user.map { "\(ProcessText.shown($0)) (\(row.userID))" } ?? String(row.userID)
        kind = switch row.architecture {
        case .apple: "Apple"
        case .rosetta: "Intel, under Rosetta"
        case .intel: "Intel"
        case nil: "Not known"
        }
        sandboxed = Self.text(state.facts) { Self.text($0.isSandboxed) { $0 ? "Yes" : "No" } }
        hardened = Self.text(state.facts) { Self.text($0.signing) { $0.isHardened ? "Yes" : "No" } }
        session = state.session?.tip
        responding = state.isNotResponding && !state.isEnded ? "Not responding: it takes no clicks or keys now" : nil
        canOpenParent = state.parent != nil && !state.isEnded
        canReveal = row.path != nil && !state.isEnded
        canAskArguments = !state.isEnded
    }

    // MARK: texts

    static func text(_ why: ProcessDetailFault) -> String {
        switch why {
        case .ended: "Not known: it ended before this was read"
        case .belongsTo(let user): "Not told: it belongs to \(ProcessText.shown(user))"
        case .refused: "Not told: macOS refuses"
        case .protected: "Never shown: it is a password or security program"
        }
    }

    private static func text<Value>(_ answer: ProcessDetailAnswer<Value>, _ given: (Value) -> String) -> String {
        switch answer {
        case .late: reading
        case .given(let value): given(value)
        case .not(let why): text(why)
        }
    }

    static func text<Value>(_ answer: ProcessAnswer<Value>, _ given: (Value) -> String) -> String {
        switch answer {
        case .notAsked, .late: reading
        case .given(let value): given(value)
        case .missing: "This macOS does not tell"
        case .refused: text(.refused)
        }
    }

    /// The session is named only when its own master opened the terminal: a program in a session can have opened another one.
    private static func text(_ terminal: ProcessTerminal, _ session: ProcessRowSession?) -> String {
        guard case .device(let name, let opener) = terminal else { return "None" }
        let shown = name.map(ProcessText.shown) ?? "One that has no name"
        guard let session, let opener, session.master?.pid == opener else { return shown }
        return "\(shown), of the Agent Session \(session.shownName)"
    }

    private static func text(_ bundle: ProcessBundle, _ value: String?) -> String {
        if let value { return ProcessText.shown(value) }
        return switch bundle.problem {
        case .noBundle: "None: it is in no bundle"
        case .guarded: "Not read: macOS guards its folder"
        case .unreadable: "Its bundle cannot be read"
        case nil: "Its bundle does not say"
        }
    }

    static func text(_ signature: ProcessSignature) -> String {
        switch signature {
        case .apple: return "Apple"
        case .appStore(let team): return "Mac App Store" + (team.map { ", team \(ProcessText.shown($0))" } ?? "")
        case .developer(let name, let team):
            let kind = "Developer ID Application: ", whole = name.map(ProcessText.shown) ?? "name not known"
            let who = whole.hasPrefix(kind) ? String(whole.dropFirst(kind.count)) : whole
            guard let team = team.map(ProcessText.shown), !who.contains(team) else { return "Developer: \(who)" }
            return "Developer: \(who), team \(team)"
        case .other(let name): return "Signed, but not with a certificate from Apple: \(name.map(ProcessText.shown) ?? "name not known")"
        case .adHoc: return "Ad hoc: signed, but by nobody in particular"
        case .notSigned: return "Not signed"
        case .notValid(let why): return "Not valid: \(ProcessText.shown(why))"
        case .notRead(let why): return "Not known: \(ProcessText.shown(why))"
        }
    }

    static func time(_ date: Date, _ locale: Locale = .current, _ zone: TimeZone = .current) -> String {
        var time = Date.FormatStyle(date: .omitted, time: .standard, locale: locale), day = Date.FormatStyle(date: .numeric, time: .omitted, locale: locale)
        (time.timeZone, day.timeZone) = (zone, zone)
        return "\(date.formatted(time)) \(date.formatted(day))"
    }

    /// Without `now`, and for a start after it (the clock was set back), the time alone.
    static func started(_ start: Date, now: Date?, _ locale: Locale = .current, _ zone: TimeZone = .current) -> String {
        guard let seconds = now?.timeIntervalSince(start), seconds >= 0 else { return time(start, locale, zone) }
        let units = [(86_400.0, "day"), (3_600.0, "hour"), (60.0, "minute"), (1.0, "second")]
        guard let (length, unit) = units.first(where: { seconds >= $0.0 }) else { return "Just now (\(time(start, locale, zone)))" }
        let count = (seconds / length).rounded(.down)
        return "\(count.formatted(.number.locale(locale))) \(unit)\(count == 1 ? "" : "s") ago (\(time(start, locale, zone)))"
    }

    /// One argument on one line: an empty one is "", and a line break or another sign without a picture is written out.
    static func line(_ argument: String) -> String {
        guard !argument.isEmpty else { return "\"\"" }
        var out = ""
        for scalar in argument.unicodeScalars {
            switch scalar {
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                let one = String(scalar)
                out += scalar != " " && ProcessText.shown(one) != one ? "\\u{\(String(scalar.value, radix: 16, uppercase: true))}" : one
            }
        }
        return out
    }
}

// MARK: - The page

/// Framed groups: the file, the process, and the comment (#3095).
struct ProcessGeneralPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessDetailModel

    var body: some View {
        let now = model.general
        ScrollView(.vertical) {
            VStack(spacing: sz(8)) {
                ProcessFramedGroup(title: "File") { file(now) }
                ProcessFramedGroup(title: "Process") { process(now) }
                if let note = model.note { ProcessNoteGroup(editor: note) }
            }
            .padding(sz(10))
        }
    }

    @ViewBuilder private func file(_ now: ProcessGeneralContent) -> some View {
        HStack(spacing: sz(10)) {
            Group {
                if let icon = model.icon {
                    Image(decorative: icon, scale: 2).resizable().interpolation(.high)
                } else {
                    Image(systemName: "gearshape").resizable().foregroundStyle(Neon.textSecondary).padding(sz(3)).accessibilityHidden(true)
                }
            }
            .frame(width: sz(32), height: sz(32))
            VStack(spacing: sz(2)) {
                ProcessValue(title: "Name", text: now.name, isPlain: true, isBold: true)
                ProcessValue(title: "Signature", text: now.signature, isPlain: true,
                             hint: "Checked on the file, not on the running program. Not known: whether Apple has notarised it.")
            }
            let refusal = model.endRefusal          // #3237
            ProcessButton(title: "End\u{2026}", isOn: refusal == nil) { model.askToEnd() }
                .help(refusal.map { "End is not possible: \($0)" } ?? "Asks the program to end. A question comes first, as in the list.")
        }
        line("Version") { ProcessValue(title: "Version", text: now.version) }
        line("Path") {
            ProcessValue(title: "Path", text: now.path, isPath: true)
            ProcessSmallButton(symbol: "folder", title: "Show in Finder", isOn: now.canReveal) { model.showInFinder() }
        }
    }

    @ViewBuilder private func process(_ now: ProcessGeneralContent) -> some View {
        if let responding = now.responding {
            line("State") { ProcessValue(title: "State", text: responding, hint: "macOS says so. The app is busy, or it hangs") }
        }
        arguments(now)
        line("Working folder") { ProcessValue(title: "Working folder", text: now.folder, isPath: true) }
        line("Started") { ProcessValue(title: "Started", text: now.started) }
        line("Parent") {
            ProcessValue(title: "Parent", text: now.parent)
            ProcessSmallButton(symbol: "magnifyingglass", title: "Open the parent's window", isOn: now.canOpenParent) { model.openParent() }
        }
        line("Responsible app") { ProcessValue(title: "Responsible app", text: now.responsible) }
        if let session = now.session {
            line("Agent Session") { ProcessValue(title: "Agent Session", text: session, hint: "The session that started this program, with the memory of all its programs") }
        }
        line("Terminal") { ProcessValue(title: "Terminal", text: now.terminal, hint: "The terminal that the program hangs on; one that macOS started has none") }
        line("User") { ProcessValue(title: "User", text: now.user) }
        line("Kind") { ProcessValue(title: "Kind", text: now.kind) }
        line("Bundle ID") { ProcessValue(title: "Bundle ID", text: now.bundleID) }
        line("Sandboxed") { ProcessValue(title: "Sandboxed", text: now.sandboxed) }
        line("Hardened") { ProcessValue(title: "Hardened", text: now.hardened) }
    }

    @ViewBuilder private func arguments(_ now: ProcessGeneralContent) -> some View {
        let state = model.arguments
        line("Arguments") {
            ProcessValue(title: "Arguments", text: Self.text(state))
            if case .shown = state {
                ProcessSmallButton(title: "Hide", hint: "Take the arguments off the screen", isOn: true) { model.hideArguments() }
            } else {
                ProcessSmallButton(title: "Show", hint: "Read the arguments and show them, one on each line",
                                   isOn: now.canAskArguments && state != .late) { model.showArguments() }
            }
        }
        if case .shown(let list, _) = state, !list.isEmpty {
            ProcessTextBox(title: "Arguments, one on each line", text: list.joined(separator: "\n"), generation: liveTheme.generation)
                .overlay(Rectangle().strokeBorder(Neon.stroke, lineWidth: 1))
        }
    }

    static func text(_ state: ProcessArgumentsState) -> String {
        switch state {
        case .hidden: "Not shown: they can hold passwords"
        case .late: ProcessGeneralContent.reading
        case .shown(let list, let isCut):
            (list.isEmpty ? "None" : list.count == 1 ? "1 argument" : "\(list.count) arguments") + (isCut ? ", cut short" : "")
        case .not(let why): why
        }
    }

    private func line(_ title: String, @ViewBuilder _ value: @escaping () -> some View) -> some View { ProcessTitledLine(title: title, value: value) }
}

/// A value with its name before it.
struct ProcessTitledLine<Value: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let title: String
    @ViewBuilder let value: () -> Value

    var body: some View {
        HStack(spacing: sz(6)) {
            Text(title + ":").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                .frame(width: sz(100), alignment: .leading).accessibilityHidden(true)       // the value says it
            value()
        }
    }
}

/// A frame with its title in the line at the top.
struct ProcessFramedGroup<Content: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let title: String
    /// #3128: in the line at the top right: the scale of a graph.
    var trailing: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: sz(4)) { content() }
            .padding(.horizontal, sz(10)).padding(.top, sz(14)).padding(.bottom, sz(10))
            .frame(maxWidth: .infinity)
            .overlay {
                RoundedRectangle(cornerRadius: sz(4)).strokeBorder(Neon.stroke, lineWidth: 1).padding(.top, sz(6))
                    .mask {
                        Rectangle().overlay(alignment: .topLeading) { label(Color.black).blendMode(.destinationOut) }
                            .overlay(alignment: .topTrailing) { end(Color.black).blendMode(.destinationOut) }
                            .compositingGroup()
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .overlay(alignment: .topLeading) { label(Color.clear).foregroundStyle(Neon.textPrimary).accessibilityAddTraits(.isHeader) }
            .overlay(alignment: .topTrailing) {
                end(Color.clear).foregroundStyle(Neon.textSecondary).help("The value at the upper edge")
                    .accessibilityLabel("Scale up to \(trailing ?? "")")
            }
    }

    @ViewBuilder private func end(_ fill: Color) -> some View {
        if let trailing {
            Text(trailing).font(Neon.font(11)).monospacedDigit().padding(.horizontal, sz(4)).frame(height: sz(13)).background(fill)
                .padding(.trailing, sz(8))
        }
    }

    private func label(_ fill: Color) -> some View {
        Text(title).font(Neon.font(11, weight: .semibold)).padding(.horizontal, sz(4)).frame(height: sz(13)).background(fill)
            .padding(.leading, sz(8))
    }
}

/// As high as the values it stands beside. Without a symbol it has its title, and `hint` says more.
struct ProcessSmallButton: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    var symbol: String?
    let title: String
    var hint: String?
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let symbol { Image(systemName: symbol) } else { Text(title).lineLimit(1).fixedSize() }
            }
            .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
                .padding(.horizontal, symbol == nil ? sz(8) : 0)
                .frame(minWidth: sz(24)).frame(height: sz(20))
                .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
                .overlay(RoundedRectangle(cornerRadius: sz(4)).strokeBorder(Neon.stroke, lineWidth: 1))
        }
        .buttonStyle(.plain).disabled(!isOn).help(hint ?? title).accessibilityLabel(title)
    }
}

// MARK: - Text that can be selected

/// One value on one line. `isPlain`: without the box.
struct ProcessValue: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let title: String, text: String
    var isPlain = false, isBold = false, isPath = false
    var hint: String?

    var body: some View {
        ProcessValueText(title: title, text: text, hint: hint, isBold: isBold, isPath: isPath, generation: liveTheme.generation)
            .padding(.horizontal, isPlain ? 0 : sz(5))
            .frame(maxWidth: .infinity).frame(height: isPlain ? sz(16) : sz(20))
            .background { if !isPlain { Rectangle().fill(Neon.card).overlay(Rectangle().strokeBorder(Neon.stroke, lineWidth: 1)) } }
    }
}

struct ProcessValueText: NSViewRepresentable {
    let title: String, text: String
    let hint: String?
    let isBold: Bool, isPath: Bool
    let generation: Int

    func makeNSView(context: Context) -> ProcessValueField { ProcessValueField() }
    func updateNSView(_ field: ProcessValueField, context: Context) {
        field.setAccessibilityLabel(title)
        field.look(generation, isBold: isBold, isPath: isPath)
        field.show(text, hint: hint)
    }
    func sizeThatFits(_ size: ProposedViewSize, nsView field: ProcessValueField, context: Context) -> CGSize? {
        CGSize(width: size.width ?? 100, height: field.intrinsicContentSize.height)
    }
}

/// While the person is in it (a text is selected), a new text waits, so no refresh takes the selection away.
final class ProcessValueField: NSTextField {
    private var waiting: String?, hint: String?
    private var generation = -1

    init() {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        cell?.isScrollable = false
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func look(_ generation: Int, isBold: Bool, isPath: Bool) {
        guard generation != self.generation else { return }
        self.generation = generation
        font = .systemFont(ofSize: sz(isBold ? 12 : 11), weight: isBold ? .semibold : .regular)
        textColor = NSColor(Neon.textPrimary)
        lineBreakMode = isPath ? .byTruncatingMiddle : .byTruncatingTail
    }

    func show(_ text: String, hint: String? = nil) {
        self.hint = hint
        guard text != waiting ?? stringValue else { return }
        if isInUse { waiting = text } else { put(text) }
    }

    /// `currentEditor()` tells only of a field that can be edited.
    private var isInUse: Bool { (window?.firstResponder as? NSTextView)?.delegate === self }

    /// macOS gives the keyboard only to a field that can be edited; `super` says no to both of these.
    override var acceptsFirstResponder: Bool { true }

    /// Reached by the keyboard, all of it is selected, as in a field for typing. A click selects by itself.
    override func becomeFirstResponder() -> Bool {
        if NSApp.currentEvent?.type == .leftMouseDown { return true }
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.firstResponder === self else { return }
            selectText(nil)
        }
        return true
    }

    private func put(_ text: String) {
        waiting = nil
        stringValue = text
        toolTip = [text, hint].compactMap { $0 }.joined(separator: "\n")
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        if let waiting { put(waiting) }
    }
}

/// Several lines, for the arguments.
struct ProcessTextBox: NSViewRepresentable {
    let title: String, text: String
    let generation: Int
    private static var font: NSFont { .monospacedSystemFont(ofSize: sz(11), weight: .regular) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 0, height: 3)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        view.setAccessibilityLabel(title)
        view.toolTip = title
        view.font = Self.font
        view.textColor = NSColor(Neon.textPrimary)
        if view.string != text { view.string = text }
    }

    /// As high as its text, up to eight lines; more is scrolled to.
    func sizeThatFits(_ size: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let view = scroll.documentView as? NSTextView, let width = size.width, width.isFinite else { return nil }
        let bar = scroll.scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let room = max(width - bar - 2 * (view.textContainer?.lineFragmentPadding ?? 0), 1), line = NSLayoutManager().defaultLineHeight(for: Self.font)
        // The first part is enough: it is more than eight lines.
        let text = String(text.prefix(10_000)) as NSString
        let high = text.boundingRect(with: NSSize(width: room, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: Self.font]).height
        return CGSize(width: width, height: min(ceil(high), line * 8) + 2 * view.textContainerInset.height + 2)
    }

    /// Nothing of it outlives the view.
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) { (scroll.documentView as? NSTextView)?.string = "" }
}
