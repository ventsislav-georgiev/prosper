import SwiftUI

// #2961 (#2901, piece C3): the drawing of the cleanup window over CleanupModel. IT ONLY SHOWS. The words about what was found
// are CleanupWords' and come ready to draw with the list; the words of the page itself are here.

enum CleanupPageWords {
    static let title = "Unused folders"
    static let whatItDoes = "A look goes through the folders of this Mac's sessions and lists the work copies and build folders there, and whether anything still seems to use them."
    static let onlyReads = "It only reads, and removes nothing."
    static let stopped = "The look was stopped before it had an answer."
    static let nothingFound = "No work copies or build folders were found."
    static let nothingUnused = "Nothing looks unused."
    static let fewer = "Fewer reasons"
    static let needsIsland = "This needs Agent Island, which is off: it opens in Agent Sessions and looks where those sessions worked."

    static func since(_ date: Date) -> String { "Looking since " + date.formatted(date: .omitted, time: .shortened) }
    static func looked(_ date: Date) -> String { "Looked: " + date.formatted(date: .abbreviated, time: .shortened) }
    static func group(_ g: CleanupRow.Group, _ n: Int) -> String { (g == .unused ? "Looks unused" : "Kept") + " (\(n))" }
    /// Of so many behind the first one the list was cut (CleanupWords.capped), so the number is the least there are.
    static func more(_ n: Int) -> String {
        n == 1 ? "1 more reason" : n < CleanupWords.mostLines ? "\(n) more reasons" : "\(CleanupWords.mostLines) or more other reasons"
    }
    static func skipped(_ n: Int) -> String { n == 1 ? "1 folder was not searched" : "\(n) folders were not searched" }
    static func andMore(_ n: Int) -> String { "And \(n) more." }
    static func lost(_ text: String) -> String { "Would be lost: " + text }

    /// A row as one sentence, in the order it is drawn.
    static func spoken(_ row: CleanupRow, facts: [String]) -> String {
        ([[row.path, row.kind, row.size, row.lastChange].joined(separator: ", ") + "."] + facts + [row.lost.map(lost)].compactMap { $0 })
            .joined(separator: " ")
    }
}

/// Fills the room it gets. Whoever closes it calls the model's `stop()`.
struct CleanupView: View {
    @ObservedObject var model: CleanupModel
    let close: () -> Void

    var body: some View {
        CleanupPage(state: model.state, look: { model.look() }, stop: { model.stop() }, close: close)
    }
}

/// The page for one state of the model.
struct CleanupPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // re-themes in place, as AgentMapView
    let state: CleanupModel.State
    let look: () -> Void
    let stop: () -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Tests: the event a press comes from.
    static var event: () -> NSEvent? = { NSApp?.currentEvent }

    /// #2965: the second click of a double click. VoiceOver presses without an event, and then the last one is an old one.
    static func isSecondClick(_ e: NSEvent?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let e, [.leftMouseDown, .leftMouseUp].contains(e.type) else { return false }
        return e.clickCount > 1 && now - e.timestamp < 1
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Neon.stroke).frame(height: 1)
            // The zeros: text asked for its least size breaks at every letter, and that height would push the window open.
            content.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsBackground())
    }

    private var topBar: some View {
        HStack(spacing: sz(8)) {
            Button(action: close) { Image(systemName: "chevron.left").font(Neon.font(12, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(Neon.textPrimary)
                .help("Back (Esc)")
                .accessibilityLabel("Back")
            Text(verbatim: CleanupPageWords.title).font(Neon.font(13.5, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: sz(8))
            // One button whose name and work follow the state, so the keyboard and VoiceOver stay on it.
            // Its name changes under the pointer: a double click on Look must not stop that look, nor one on Stop begin another.
            Button { if state == .notLooked || !Self.isSecondClick(Self.event()) { ask.action() } } label: {
                Text(verbatim: ask.name).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                    .padding(.horizontal, sz(10)).padding(.vertical, sz(3))
                    .background(RoundedRectangle(cornerRadius: sz(6)).fill(Neon.card))
                    .overlay(RoundedRectangle(cornerRadius: sz(6)).strokeBorder(Neon.stroke, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).fixedSize()
            .accessibilityLabel(Text(verbatim: ask.name))
        }
        // the window's buttons sit at the top left: the bar starts past them
        .padding(.leading, sz(78)).padding(.trailing, sz(14))
        .padding(.top, AgentSidebarTitleRow.padTop).padding(.bottom, sz(8))
        .background(AgentWindowDragArea())
    }

    /// Before the first look no earlier click of this button did anything, so there a second one counts.
    private var ask: (name: String, action: () -> Void) {
        switch state {
        case .notLooked: ("Look", look)
        case .looking: ("Stop", stop)
        case .looked, .stopped: ("Look again", look)
        }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .notLooked:
            words([CleanupPageWords.whatItDoes, CleanupPageWords.onlyReads])
        case .looking(let since):
            VStack(spacing: sz(10)) {
                if !reduceMotion { ProgressView().controlSize(.small).accessibilityHidden(true) }
                words([CleanupPageWords.since(since)])
            }
        case .stopped:
            words([CleanupPageWords.stopped])
        case .looked(let at, let list):
            // A new answer is a new view: what was open falls shut and the list starts at its top.
            CleanupAnswer(at: at, list: list).id(at)
        }
    }

    private func words(_ lines: [String]) -> some View {
        VStack(spacing: sz(6)) {
            ForEach(lines, id: \.self) {
                Text(verbatim: $0).font(Neon.font(13)).foregroundStyle(Neon.textPrimary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: sz(460)).padding(sz(20))
    }
}

/// One answer. What is open is held here, not in the rows: a lazy list lets go of a row that scrolls away.
struct CleanupAnswer: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let at: Date
    let list: CleanupList
    @State private var opened: Set<String> = []
    @State private var skippedIsOpen = false

    var body: some View {
        let unused = list.rows.filter { $0.group == .unused }, kept = list.rows.filter { $0.group == .kept }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: sz(8)) {
                line(CleanupPageWords.looked(at), Neon.textSecondary)
                ForEach(list.notes, id: \.self) { line($0) }
                if list.rows.isEmpty {
                    line(CleanupPageWords.nothingFound)
                } else {
                    heading(.unused, unused.count)
                    if unused.isEmpty { line(CleanupPageWords.nothingUnused) }
                    rows(unused)
                    if !kept.isEmpty { heading(.kept, kept.count) }
                    rows(kept)
                }
                if list.skippedCount > 0 { skipped }
                line(CleanupWords.unseen, Neon.textSecondary).padding(.top, sz(8))
            }
            .padding(sz(20))
            .frame(maxWidth: sz(AgentStatsView.contentMaxWidth))
            .frame(maxWidth: .infinity)
        }
    }

    private func line(_ text: String, _ ink: Color = Neon.textPrimary) -> some View {
        Text(verbatim: text).font(Neon.font(12)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
    }

    private func heading(_ g: CleanupRow.Group, _ n: Int) -> some View {
        Text(verbatim: CleanupPageWords.group(g, n)).font(Neon.font(14, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            .padding(.top, sz(8))
            .accessibilityAddTraits(.isHeader)
    }

    private func rows(_ rows: [CleanupRow]) -> some View {
        ForEach(rows) { row in
            CleanupRowView(row: row, isOpen: opened.contains(row.id)) {
                if opened.remove(row.id) == nil { opened.insert(row.id) }
            }
        }
    }

    @ViewBuilder private var skipped: some View {
        CleanupMoreButton(name: CleanupPageWords.skipped(list.skippedCount), isOpen: skippedIsOpen) { skippedIsOpen.toggle() }
            .padding(.top, sz(8))
        if skippedIsOpen {
            ForEach(Array(list.skipped.enumerated()), id: \.offset) { line($0.element) }
            if list.skippedCount > list.skipped.count { line(CleanupPageWords.andMore(list.skippedCount - list.skipped.count)) }
        }
    }
}

/// One thing the look found: its texts as one element, and beside it the button for the rest of its reasons.
struct CleanupRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let row: CleanupRow
    let isOpen: Bool
    let toggle: () -> Void
    /// Tests: the id of each row whose body runs (nil in the product).
    static var bodyProbe: ((String) -> Void)?

    var body: some View {
        let _ = Self.bodyProbe?(row.id)
        // Everything that speaks for "unused" is seen at once; of the reasons to keep something the first is enough.
        let behind = row.group == .kept ? max(0, row.facts.count - 1) : 0
        let facts = isOpen || behind == 0 ? row.facts : Array(row.facts.prefix(1))
        VStack(alignment: .leading, spacing: sz(6)) {
            VStack(alignment: .leading, spacing: sz(3)) {
                Text(verbatim: row.path).font(Neon.font(12.5, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .help(Text(verbatim: row.path))
                Text(verbatim: [row.kind, row.size, row.lastChange].joined(separator: "  ·  "))
                    .font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                ForEach(Array(facts.enumerated()), id: \.offset) { text($0.element) }
                if let lost = row.lost { text(CleanupPageWords.lost(lost), weight: .semibold) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: CleanupPageWords.spoken(row, facts: facts)))
            if behind > 0 {
                CleanupMoreButton(name: isOpen ? CleanupPageWords.fewer : CleanupPageWords.more(behind), isOpen: isOpen, action: toggle)
            }
        }
        .padding(sz(12))
        .background(RoundedRectangle(cornerRadius: sz(10)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(10)).strokeBorder(Neon.stroke, lineWidth: 1))
    }

    private func text(_ s: String, weight: Font.Weight = .regular) -> some View {
        Text(verbatim: s).font(Neon.font(12, weight: weight)).foregroundStyle(Neon.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A line that opens and shuts what is behind it. Its arrow says so too, never a colour alone.
struct CleanupMoreButton: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let name: String
    let isOpen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: sz(5)) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(Neon.font(9, weight: .semibold))
                    .frame(width: sz(10)).accessibilityHidden(true)
                Text(verbatim: name).font(Neon.font(12, weight: .medium))
            }
            .foregroundStyle(Neon.textPrimary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: isOpen ? "open" : "closed"))
    }
}
