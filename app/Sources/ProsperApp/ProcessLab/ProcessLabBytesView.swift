import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3445: from top to bottom: the program and the ways to a place, Find, the name of a bookmark, the bytes, the line about the place.
struct ProcessLabBytesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabBytes
    @ObservedObject var find: ProcessLabBytesFind
    @ObservedObject var marks: ProcessLabBytesMarks
    @State private var places = [ProcessMenuPlace(), ProcessMenuPlace(), ProcessMenuPlace()]
    static let goVoice = "Address to go to", findVoice = "What to find in the bytes", nameVoice = "Name of the bookmark"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 640 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 400 * scale) }

    init(model: ProcessLabBytes) { (self.model, find, marks) = (model, model.find, model.marks) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ways
                if let message = model.message { note(message, choices: !model.choices.isEmpty) }
                finding
                if marks.naming != nil { naming }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if let view = model.view {
                ByteViewPane(model: view)
                line(model.info).background(Neon.card).overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            } else {
                Text(verbatim: model.instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(SettingsBackground())
    }

    private var isOn: Bool { model.view != nil }

    private var ways: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.program.isEmpty ? ProcessLabView.none : model.program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: sz(170), alignment: .leading).fixedSize(horizontal: true, vertical: false).help(Text(verbatim: model.program))
            ProcessButton(title: "\u{2039}", isOn: !model.back.isEmpty) { [weak model] in model?.goBack() }.help("Back (\u{2318}[)").accessibilityLabel("Back")
            ProcessButton(title: "\u{203A}", isOn: !model.forward.isEmpty) { [weak model] in model?.goForward() }.help("Forward (\u{2318}])").accessibilityLabel("Forward")
            ProcessLabField(prompt: "Go to an address, a file+offset or [pointer]", voice: Self.goVoice, text: model.typed, isOn: isOn, set: { [weak model] in model?.typed = $0 },
                            enter: { [weak model] in model?.goToTyped() }, escape: { [weak model] in model?.typed = "" },
                            made: { [weak model] field in model?.goField = .init(field) })
                .help("Return goes there (\u{2318}L)")
            ProcessButton(title: "?") { [weak model] in model?.help() }.help("What can be typed here").accessibilityLabel("What can be typed as an address")
            ProcessButton(title: "Bookmarks") { [weak model] in if let model, let view = places[0].view { model.popUp(model.marks.menu(model), view) } }
                .background(ProcessMenuAnchor(place: places[0])).help("Places with a name; \u{2318}D adds this one. They are gone when this window closes.")
            if model.showRegions != nil { ProcessButton(title: "Regions") { [weak model] in model?.showRegions?() }.help("Shows the map of all regions") }
        }
    }

    private func note(_ text: String, choices: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: text))
                .frame(maxWidth: .infinity, alignment: .leading)
            if choices {
                ProcessButton(title: "Choose\u{2026}") { [weak model] in if let model, let view = places[1].view { model.popUp(model.choicesMenu(), view) } }
                    .background(ProcessMenuAnchor(place: places[1]))
            }
        }
    }

    private var finding: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: find.kind.title) { [weak model] in if let model, let view = places[2].view { model.popUp(Self.kinds(model.find), view) } }
                .background(ProcessMenuAnchor(place: places[2])).help("What is looked for").accessibilityLabel("Find: \(find.kind.title)")
            ProcessLabField(prompt: find.kind == .bytes ? "Find, as in 1F ?? 0A" : "Find", voice: Self.findVoice, text: find.text, isOn: isOn, set: { [weak find] in find?.text = $0 },
                            enter: { [weak model] in model?.look(for: .next) }, escape: { [weak find] in find?.stop() },
                            made: { [weak model] field in model?.findField = .init(field) })
                .help("Return looks from the selection on (\u{2318}F)")
            if find.kind == .text {
                Toggle(isOn: Binding(get: { find.matchesCase }, set: { find.matchesCase = $0 })) {
                    Text("Match case").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                }
                .toggleStyle(.checkbox)
            }
            switch find.phase {
            case .idle:
                if let words = find.words { status(words) }
                ProcessButton(title: "Previous", isOn: isOn && !find.text.isEmpty) { [weak model] in model?.look(for: .back) }.help("Looks before the selection (\u{21E7}\u{2318}G)")
                ProcessButton(title: "Next", isOn: isOn && !find.text.isEmpty) { [weak model] in model?.look(for: .next) }.help("Looks behind the selection (\u{2318}G)")
            case .running:
                status(find.words ?? "Looking\u{2026}")
                ProcessButton(title: "Stop") { [weak find] in find?.stop() }
            case .asks:
                status(find.words ?? "")
                ProcessButton(title: "Go On") { [weak find] in find?.goOn() }
                ProcessButton(title: "Stop") { [weak find] in find?.stop() }
            }
        }
    }
    private func status(_ words: String) -> some View {
        Text(verbatim: words).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).help(Text(verbatim: words))
            .frame(maxWidth: sz(250), alignment: .leading)
    }

    private var naming: some View {
        HStack(spacing: sz(8)) {
            Text("Bookmark").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
            ProcessLabField(prompt: "Name", voice: Self.nameVoice, text: marks.name, set: { [weak marks] in marks?.name = $0 }, enter: { [weak marks] in marks?.endNaming(true) },
                            escape: { [weak marks] in marks?.endNaming(false) }, made: { field in DispatchQueue.main.async { field.window?.makeFirstResponder(field) } })
            ProcessButton(title: "Done") { [weak marks] in marks?.endNaming(true) }
        }
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(Text(verbatim: text))
            .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
    }

    static func kinds(_ find: ProcessLabBytesFind) -> NSMenu {
        let menu = NSMenu()
        for kind in ByteWanted.Kind.all {
            let item = ProcessMenuItem(title: kind.title) { [weak find] in find?.kind = kind }
            item.state = find.kind == kind ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
}
