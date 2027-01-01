import AppKit
import SwiftUI

/// #3566: from top to bottom: the program, what a filter looks at, how the access stands, the texts that fitted, and how many there are.
/// Its window is one of ProcessTextsWindows.
struct ProcessTextsFilterView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessTextsFilter
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 460 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 320 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(5)) {
                HStack(spacing: sz(10)) {
                    Text(verbatim: model.name).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.isFiltering {
                        ProcessButton(title: "Stop") { [weak model] in model?.stopFiltering() }.help("Ends the filter. The texts found until then stay.")
                    }
                    ProcessTextsFilterButton(model: model)
                }
                ProcessTextsWords(text: ProcessTextsFilter.looksAt)
                ProcessTextsQuestionLine(model: model)
                ProcessTextsAccess(model: model)
                if let note = model.note { ProcessLabWrong(text: note) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            border
            ProcessLabRowsView(source: model, turn: model.rowsTurn, generation: liveTheme.generation, made: { [weak model] in model?.pane = $0 })
                .overlay {
                    if let instead = model.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            border
            ProcessTextsSum(model: model)
        }
        .background(SettingsBackground())
    }
    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }
}

// What both kinds of windows with texts have.

struct ProcessTextsWords: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    let text: String
    var body: some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ProcessTextsFilterButton: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    @ObservedObject var model: ProcessTextsRows
    var body: some View {
        ProcessButton(title: "Filter\u{2026}", isOn: model.whyNoFilter == nil) { [weak model] in model?.askFilter() }
            .help(model.whyNoFilter ?? "Opens a window with those of these texts that fit")
    }
}

/// The question before a filter: a line in the window, as the search of the Process Inspector is one.
struct ProcessTextsQuestionLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    @ObservedObject var model: ProcessTextsRows
    static let voice = "Text or expression to filter by", contains = "Contains", expression = "Regular Expression"

    var body: some View {
        if let question = model.question {
            VStack(alignment: .leading, spacing: sz(4)) {
                HStack(spacing: sz(10)) {
                    StableMenu("processtexts.filter", entries: question.isExpression, run: { [weak model] (new: Bool) in model?.question?.isExpression = new }) { now, run in
                        ForEach([false, true], id: \.self) { one in
                            Button { run(one) } label: { if one == now { Label(Self.name(one), systemImage: "checkmark") } else { Text(Self.name(one)) } }
                        }
                    } label: { now in Text(Self.name(now)).font(Neon.font(11)) }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("How what you type is read").accessibilityLabel("Kind of filter").accessibilityValue(Self.name(question.isExpression))
                    ProcessLabField(prompt: "Filter these texts", voice: Self.voice, text: question.typed, set: { [weak model] in model?.question?.typed = $0 },
                                    enter: { [weak model] in model?.beginFilter() }, escape: { [weak model] in model?.leaveFilter() }, made: { [weak model] in model?.made($0) })
                        .help("Return begins, Escape leaves. What you type is not kept.")
                    Toggle(isOn: Binding(get: { question.matchesCase }, set: { [weak model] in model?.question?.matchesCase = $0 })) {
                        Text("Match Case").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                    }
                    .toggleStyle(.checkbox).help("Capital and small letters, and accents, count")
                    ProcessButton(title: "Cancel") { [weak model] in model?.leaveFilter() }
                    ProcessButton(title: "Filter", isOn: question.mayBegin) { [weak model] in model?.beginFilter() }.help("Opens a window with the texts that fit")
                }
                if let why = question.whyNot(model.locale) { ProcessLabWrong(text: why) }
                if !(model is ProcessTextsFilter) { ProcessTextsWords(text: ProcessTextsFilter.looksAt) }
            }
        }
    }
    private static func name(_ isExpression: Bool) -> String { isExpression ? expression : contains }
}

struct ProcessTextsAccess: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    @ObservedObject var model: ProcessTextsRows
    var body: some View {
        if let words = model.access {
            HStack(spacing: sz(8)) {
                ProcessTextsWords(text: words)
                switch model.phase {
                case .asking: ProcessButton(title: "Cancel") { [weak model] in model?.onCancel() }
                case .over: ProcessButton(title: "Ask Again\u{2026}") { [weak model] in model?.askAgain() }
                case .open: EmptyView()
                }
            }
        }
    }
}

struct ProcessTextsSum: View {
    @ObservedObject var liveTheme = ThemeStore.shared
    @ObservedObject var model: ProcessTextsRows
    var body: some View {
        VStack(alignment: .leading, spacing: sz(3)) {
            Text(verbatim: model.countWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
            if model.isRunning {
                GeometryReader { space in
                    Capsule().fill(Neon.stroke).overlay(alignment: .leading) { Capsule().fill(Neon.textPrimary).frame(width: space.size.width * (model.done ?? 0)) }
                }
                .frame(height: sz(4))
                .accessibilityElement().accessibilityLabel("Progress").accessibilityValue(Text(verbatim: model.countWords))
            }
            if let under = model.under { ProcessTextsWords(text: under) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).frame(minHeight: sz(32)).background(Neon.card)
    }
}
