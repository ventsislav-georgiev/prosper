import SwiftUI

/// #2884: the Sessions mode's result area in the launcher. Everything a session says is drawn as plain text on one line:
/// `Text(verbatim:)`, so nothing in it becomes a link or markdown.
struct SessionTalkView: View {
    let page: SessionTalkPage
    /// Index into `page.rows`; under 0: none.
    let selected: Int
    let activate: (SessionTalkPage.Act) -> Void

    /// As the launcher's other lists.
    static var maxListHeight: CGFloat { sz(360) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if page.order != nil {
                SessionTalkOrderView(page: page)
            } else {
                summary
                if !page.rows.isEmpty { list }
            }
            if let footer = page.footer { line(footer).padding(.bottom, sz(8)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, sz(8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sessions")
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            Text(verbatim: page.summary)
                .font(Neon.font(14, weight: .semibold))
                .foregroundColor(Neon.textPrimary)
                .lineLimit(2)
                .padding(.horizontal, sz(18))
                .accessibilityAddTraits(.isHeader)
            ForEach(page.notes, id: \.self) { line($0) }
        }
        .padding(.bottom, sz(8))
        .accessibilitySortPriority(1)   // read before the rows
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Neon.font(12))
            .foregroundColor(Neon.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, sz(18))
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: sz(2)) {
                    ForEach(Array(numbered.enumerated()), id: \.offset) { _, section in
                        if let title = section.title {
                            Text(verbatim: title)
                                .font(Neon.font(11, weight: .bold))
                                .textCase(.uppercase)
                                .tracking(1.2)
                                .foregroundColor(Neon.textSecondary)
                                .padding(.horizontal, sz(10))
                                .padding(.top, sz(4))
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(section.rows, id: \.index) { one in
                            SessionTalkRowView(row: one.row, isSelected: one.index == selected) { activate(one.row.act) }
                                .id(one.index)
                        }
                    }
                }
                .padding(.horizontal, sz(8))
                .padding(.bottom, sz(6))
            }
            .frame(maxHeight: Self.maxListHeight)
            .onChange(of: selected) { _, index in
                if index >= 0 { withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(index) } }
            }
        }
    }

    private struct Numbered { let title: String?; let rows: [(index: Int, row: SessionTalkPage.Row)] }

    /// The sections with each row's index in `page.rows`.
    private var numbered: [Numbered] {
        var next = 0
        return page.sections.map { section in
            defer { next += section.rows.count }
            return Numbered(title: section.title, rows: section.rows.enumerated().map { (next + $0.offset, $0.element) })
        }
    }
}

/// A message or a stop as it was understood. It sends nothing and has nothing to press.
/// #2885: SessionTalkCard's view, with its second step, takes this view's place (`page.order` is what it is made from).
struct SessionTalkOrderView: View {
    let page: SessionTalkPage

    var body: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            Text(verbatim: page.summary)
                .font(Neon.font(14, weight: .semibold))
                .foregroundColor(Neon.textPrimary)
                .lineLimit(2)
            ForEach(page.notes, id: \.self) { note in
                Text(verbatim: note).font(Neon.font(12)).foregroundColor(Neon.textSecondary)
            }
        }
        .padding(.horizontal, sz(18))
        .padding(.bottom, sz(10))
        .accessibilityElement(children: .combine)
    }
}

private struct SessionTalkRowView: View {
    let row: SessionTalkPage.Row
    let isSelected: Bool
    let onActivate: () -> Void

    var body: some View {
        Button(action: onActivate) {
            VStack(alignment: .leading, spacing: sz(2)) {
                HStack(spacing: sz(8)) {
                    Text(verbatim: row.title)
                        .font(Neon.font(14, weight: .medium))
                        .foregroundColor(Neon.textPrimary)
                        .lineLimit(1)
                    if let word = row.word {
                        Text(verbatim: word)
                            .font(Neon.font(11, weight: .medium))
                            .foregroundColor(Neon.textPrimary)
                            .padding(.horizontal, sz(6))
                            .padding(.vertical, sz(1))
                            .background(Capsule().fill(Neon.blue.opacity(0.14)))
                    }
                    Spacer(minLength: sz(8))
                    Text(verbatim: [row.old ? SessionTalkAnswer.oldText : "", row.age].filter { !$0.isEmpty }.joined(separator: " \u{B7} "))
                        .font(Neon.font(12))
                        .foregroundColor(Neon.textSecondary)
                        .lineLimit(1)
                }
                if !row.text.isEmpty {
                    Text(verbatim: row.text)
                        .font(Neon.font(13))
                        .foregroundColor(Neon.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, sz(10))
            .padding(.vertical, sz(6))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: sz(8))
                    .fill(isSelected ? Neon.blue.opacity(0.16) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: sz(8))
                            .strokeBorder(Neon.blue.opacity(isSelected ? 0.45 : 0), lineWidth: 1))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.spoken))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onActivate() }
    }
}
