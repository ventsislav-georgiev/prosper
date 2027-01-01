import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3428: from top to bottom: the program, the files with their filter, and the names of the chosen file with theirs.
struct ProcessLabFilesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabFiles
    static let filesVoice = "Filter the files by name or path", namesVoice = "Filter the names", textsVoice = "Filter the texts", headVoice = "Filter the parts and libraries", fixedVoice = "Filter the addresses"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 980 * scale, height: 680 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 440 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                files
                PlainListView(list: model.list, instead: model.insteadOfFiles, status: "", isBare: true)
            }
            .frame(maxHeight: .infinity)
            border
            VStack(spacing: 0) {
                if model.page == .texts {
                    ProcessLabTextsHead(texts: model.texts) { title($0, $1) }
                    border
                    ProcessLabTextsView(texts: model.texts)
                } else if model.page == .fixed {
                    ProcessLabFixedHead(fixed: model.fixed, texts: model.texts) { title($0, $1) }
                    border
                    ProcessLabFixedView(fixed: model.fixed, texts: model.texts)
                } else if model.page == .head {
                    ProcessLabHeadTop(head: model.head) { title($0, $1) }
                    border
                    ProcessLabHeadView(head: model.head)
                } else {
                    names
                    border
                    ProcessLabNamesView(model: model, found: model.found, generation: liveTheme.generation)
                        .overlay {
                            if let instead = model.insteadOfNames {
                                Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                            }
                        }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    private func title(_ name: String, _ words: String) -> some View {
        HStack(spacing: sz(8)) {
            line(name, words)
            Picker("", selection: $model.page) { ForEach(ProcessLabFiles.Page.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityLabel("Shown part of the file")
        }
    }
    private func line(_ name: String, _ words: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
            Text(verbatim: name).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(Text(verbatim: name))
            Text(verbatim: words).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(Text(verbatim: words))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            ProcessLabTextsStatus(texts: model.texts, status: model.status) { line(model.stand == .none ? ProcessLabView.none : model.program, $0) }
            HStack(spacing: sz(8)) {
                ProcessLabField(prompt: "Filter files", voice: Self.filesVoice, text: model.filter, set: { [weak model] in model?.filter = $0 },
                                enter: { [weak model] in model?.list.focusTable?() }, escape: { [weak model] in model?.filter = "" },
                                made: { [weak model] field in model?.filesField = .init(field) })
                    .help("Shows the files with all these words in their name or path (\u{2318}F). Escape empties it.")
                count(model.filter.allSatisfy(\.isWhitespace) ? "\(text(model.counts.all)) \(model.counts.all == 1 ? "file" : "files")" : "\(text(model.counts.fits)) of \(text(model.counts.all)) files")
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            title(model.chosen.map { "Names in \(ProcessLabFiles.cut(ProgramNamesWords.name($0)))" } ?? "Names", model.note ?? model.stateWords)
            HStack(spacing: sz(10)) {
                ProcessLabField(prompt: "Filter names", voice: Self.namesVoice, text: model.typed, set: { [weak model] in model?.typed = $0 },
                                enter: { [weak model] in model?.focusNames?() }, escape: { [weak model] in model?.typed = "" },
                                made: { [weak model] field in model?.namesField = .init(field) })
                    .help("Shows the names with this text in them (\u{2318}F while the names have the keys). Escape empties it.")
                ForEach(ProcessLabFiles.Switch.allCases, id: \.self) { kind in
                    Toggle(isOn: Binding(get: { !model.off.contains(kind) }, set: { _ in model.turn(kind) })) {
                        Text(kind.rawValue).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                    }
                    .toggleStyle(.checkbox).help(kind.hint)
                }
                count(model.countWords)
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }

    private func text(_ number: Int) -> String { number.formatted(.number.locale(model.locale)) }
    private func count(_ text: String) -> some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
    }
}
