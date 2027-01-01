import ProcessMemoryCore
import SwiftUI

/// #3447: under the buttons: what a search will look through, and that it will likely stop.
struct ProcessLabAmountLine: View {
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    @ObservedObject var amount: ProcessLabAmount

    var body: some View {
        if let text = session.panel.amount(amount.bytes, of: amount.all) {
            Text(text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                .help("Kinds of pages, From and To say which memory that is")
        }
        if let text = session.panel.warning { ProcessLabWrong(text: text) }
    }
}

/// #3447: the table of several values with what belongs to it. The typed line stands above it.
struct ProcessLabValues: View {
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession

    var body: some View {
        let table = ProcessLabItem(.table, session.panel)
        if table.look.isThere {
            ProcessLabControl(item: table, model: model)
            ForEach([ScanControl.order, .stretch, .spacing], id: \.self) { ProcessLabLine(item: ProcessLabItem($0, session.panel), model: model) }
        }
    }
}

struct ProcessLabTableRows: View {
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    static let kinds = 112.0, add = "Add a value", remove = "Remove value"

    var body: some View {
        let panel = session.panel, table = panel.fields.table, isOn = panel.look(.table).isOn
        VStack(alignment: .leading, spacing: sz(4)) {
            ForEach(Array(table.rows.enumerated()), id: \.element.id) { index, row in
                line(row, index + 1, isOn, canRemove: table.rows.count > 1 || !row.text.isEmpty)
                if let wrong = panel.note(row: row.id) { ProcessLabWrong(text: wrong.text).padding(.leading, sz(22)) }
            }
            ProcessButton(title: "+", isOn: isOn && table.canAdd) { [weak session] in session?.send(.row(.add)) }
                .accessibilityLabel(Self.add)
                .help(table.canAdd ? Self.add : "\(ScanTogether.mostValues) values is the most")
                .padding(.leading, sz(22))
        }
        .accessibilityElement(children: .contain)
    }

    private func line(_ row: ScanTableRow, _ number: Int, _ isOn: Bool, canRemove: Bool) -> some View {
        HStack(spacing: sz(4)) {
            Text(verbatim: "\(number)").font(Neon.font(11)).monospacedDigit().foregroundStyle(Neon.textPrimary).lineLimit(1)
                .frame(width: sz(18), alignment: .trailing).accessibilityHidden(true)
            StableMenu("processlab.valuekind", entries: row.kind, run: { [weak session] (kind: ScanTableKind) in session?.send(.row(.kind(row.id, kind))) }) { _, run in
                ForEach(ScanTableKind.allCases, id: \.self) { kind in Button(ScanWords.name(kind)) { run(kind) } }
            } label: { kind in Text(ScanWords.name(kind)).font(Neon.font(12)).lineLimit(1) }
                .frame(width: sz(Self.kinds), alignment: .leading)
                .accessibilityLabel("Kind of value \(number)").accessibilityValue(ScanWords.name(row.kind))
            ProcessLabField(prompt: ScanWords.prompt(row.kind), voice: "Value \(number)", text: row.text, isOn: isOn,
                            set: { [weak session] in session?.send(.row(.text(row.id, $0))) }, enter: { [weak session] in session?.send(.enter) },
                            escape: { [weak model] in _ = model?.escape() })
                .help(ScanWords.hint(row.kind))
            ProcessButton(title: "\u{2212}", isOn: isOn && canRemove) { [weak session] in session?.send(.row(.remove(row.id))) }
                .accessibilityLabel("\(Self.remove) \(number)").help("\(Self.remove) \(number)")
        }
    }
}
