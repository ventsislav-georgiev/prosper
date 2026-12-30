import ProsperDCH
import ProsperEngineKernel
import SwiftUI

/// #2885: a message or a stop before it goes out: what it is, who gets it, the words in full, and its keys. In its second
/// step it asks, with Cancel first and selected. What a session says of itself is drawn with `Text(verbatim:)` only.
struct SessionTalkCardView: View {
    let card: SessionTalkCard
    let asking: Bool
    let refused: String?
    let press: (SessionTalkDesk.Press) -> Void

    static var maxWhoHeight: CGFloat { sz(180) }
    static var maxWordsHeight: CGFloat { sz(140) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(verbatim: asking ? card.question : card.headline)
                .font(Neon.font(14, weight: .semibold))
                .foregroundColor(Neon.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilitySortPriority(4)
            who.accessibilitySortPriority(3)
            if case .message(let words) = card.action { box(words).accessibilitySortPriority(2) }
            if let why = card.refusal ?? refused {
                Text(verbatim: why)
                    .font(Neon.font(12, weight: .medium))
                    .foregroundColor(Neon.magenta)
                    .accessibilitySortPriority(1)
            }
            if card.refusal == nil { buttons }
        }
        .padding(.horizontal, sz(18))
        .padding(.bottom, sz(10))
        .accessibilityElement(children: .contain)
    }

    private var who: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: sz(4)) {
                ForEach(card.targets, id: \.key) { row($0.label, Self.about($0, stop: card.action == .stop)) }
                ForEach(card.unable, id: \.key) { row($0.label, Self.about($0, stop: card.action == .stop)) }
                ForEach(card.missing, id: \.self) { row(Self.missing($0), Self.goneText) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: Self.maxWhoHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.action == .stop ? "Sessions to stop" : "Sessions that get it")
    }

    static let goneText = "not here any more"

    static func missing(_ key: AgentSessionKey) -> String {
        key.remoteHost.map { SessionTalkFar.label(key.name, AgentSidebar.shortHost($0)) } ?? OutsideText.shown(key.name, max: SessionTalkAnswer.maxText)
    }

    /// dch's name when the title is another, folder, state, and the card's own note.
    static func about(_ t: SessionTalkCard.Target, stop: Bool) -> String {
        [t.otherName ?? "", t.folder, t.state?.label ?? "", t.note?.text(stop: stop) ?? ""].filter { !$0.isEmpty }.joined(separator: " \u{B7} ")
    }

    private func row(_ title: String, _ about: String) -> some View {
        VStack(alignment: .leading, spacing: sz(1)) {
            Text(verbatim: title).font(Neon.font(13, weight: .medium)).foregroundColor(Neon.textPrimary).lineLimit(1)
            Text(verbatim: about).font(Neon.font(12)).foregroundColor(Neon.textSecondary).lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    private func box(_ words: String) -> some View {
        ScrollView {
            Text(verbatim: words)
                .font(Neon.font(13))
                .foregroundColor(Neon.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(sz(8))
        }
        .frame(maxHeight: Self.maxWordsHeight)
        .overlay(RoundedRectangle(cornerRadius: sz(8)).strokeBorder(Neon.stroke, lineWidth: 1))
    }

    private var buttons: some View {
        HStack(spacing: sz(8)) {
            if asking {
                Button("Cancel  \u{21A9}") { press(.cancel) }
                    .buttonStyle(.neon)
                    .overlay(RoundedRectangle(cornerRadius: sz(8), style: .continuous).strokeBorder(Neon.blue, lineWidth: 2))
                    .accessibilityLabel("Cancel")
                    .accessibilityAddTraits(.isSelected)
                Button("\(verb)  \u{2318}\u{21A9}") { press(.confirm(card.id)) }
                    .buttonStyle(NeonButtonStyle(destructive: card.action == .stop))
                    .accessibilityLabel(verb)
            } else {
                Button("\(verb)\(card.next == .ask ? "\u{2026}" : "")  \u{21A9}") { press(.go(card.id)) }
                    .buttonStyle(NeonButtonStyle(destructive: card.action == .stop))
                    .accessibilityLabel(card.next == .ask ? "\(verb), asks first" : verb)
            }
        }
    }

    private var verb: String { card.action == .stop ? "Stop" : "Send" }
}

/// #2885: what dch said for each session of one card, as it comes.
struct SessionTalkRunView: View {
    @ObservedObject var run: SessionTalkRun
    let open: (AgentSessionKey) -> Void

    static var maxHeight: CGFloat { sz(220) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            Text("Results")
                .font(Neon.font(11, weight: .bold))
                .textCase(.uppercase)
                .foregroundColor(Neon.textSecondary)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(alignment: .leading, spacing: sz(6)) { ForEach(run.rows, id: \.key) { line($0) } }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.maxHeight)
        }
        .padding(.horizontal, sz(18))
        .padding(.bottom, sz(10))
        .accessibilityElement(children: .contain)
    }

    /// Each state its own sign, so that no colour is needed to tell them apart.
    static func symbol(_ state: SessionTalkRun.State) -> String {
        switch state {
        case .running: "ellipsis.circle"
        case .ok: "checkmark.circle.fill"
        case .skipped: "minus.circle"
        case .failed: "xmark.octagon.fill"
        case .unconfirmed: "questionmark.circle"
        case .notSent: "nosign"
        }
    }

    /// Only what may or may not have arrived sends the person to look.
    static func offersOpen(_ row: SessionTalkRun.Row) -> Bool { row.state == .unconfirmed }

    private static func colour(_ state: SessionTalkRun.State) -> Color {
        switch state {
        case .ok: Neon.blue
        case .failed, .notSent: Neon.magenta
        case .unconfirmed: Neon.textPrimary
        case .running, .skipped: Neon.textSecondary
        }
    }

    private func line(_ row: SessionTalkRun.Row) -> some View {
        HStack(alignment: .top, spacing: sz(8)) {
            Image(systemName: Self.symbol(row.state))
                .font(Neon.font(13))
                .foregroundColor(Self.colour(row.state))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: sz(1)) {
                Text(verbatim: row.title).font(Neon.font(13, weight: .medium)).foregroundColor(Neon.textPrimary).lineLimit(1)
                Text(verbatim: row.text).font(Neon.font(12)).foregroundColor(Neon.textSecondary).lineLimit(3)
                if Self.offersOpen(row), let detail = row.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(Neon.font(12)).foregroundColor(Neon.textSecondary).lineLimit(3)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: sz(8))
            if Self.offersOpen(row) {
                Button("Open") { open(row.key) }
                    .buttonStyle(.neon)
                    .accessibilityLabel(Text(verbatim: "Open \(row.title)"))
            }
        }
    }
}
