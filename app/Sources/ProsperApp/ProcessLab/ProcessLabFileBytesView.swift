import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3490: from top to bottom: the way to a place, Find, the name of a bookmark, the bytes, how long the file is.
struct ProcessLabFileBytesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabFileBytes
    @ObservedObject var marks: ProcessLabBytesMarks
    @State private var bookmarks = ProcessMenuPlace()
    static let goVoice = "Place in the file to go to", readNew = "Read the New File"

    init(model: ProcessLabFileBytes) { (self.model, marks) = (model, model.marks) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ways
                if let words = model.message {
                    Text(verbatim: words).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                ProcessLabBytesFindBar(find: model.find, isOn: model.view != nil, look: { [weak model] in model?.look(for: $0) },
                                       popUp: { [weak model] in model?.popUp($0, $1) }, made: { [weak model] in model?.findField = .init($0) })
                if marks.naming != nil { ProcessLabBytesNaming(marks: marks) }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if let view = model.view { ByteViewPane(model: view) } else {
                Text(verbatim: model.instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text(verbatim: model.line).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(22), alignment: .leading)
                .background(Neon.card).overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
        .background(SettingsBackground())
        .modifier(ProcessLabFileDrop { [weak model] in model?.onOpenFile($0) })
    }

    private var ways: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.name).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: sz(170), alignment: .leading).fixedSize(horizontal: true, vertical: false).help(Text(verbatim: model.name))
            ProcessLabField(prompt: "Go to, as in 1F0 or +20", voice: Self.goVoice, text: model.place, isOn: model.view != nil, set: { [weak model] in model?.place = $0 },
                            enter: { [weak model] in model?.goToTyped() }, made: { [weak model] in model?.placeField = .init($0) })
                .help("Return goes there (\u{2318}L)")
            ProcessButton(title: "?") { [weak model] in model?.help() }.help("What can be typed here").accessibilityLabel("What can be typed as a place")
            ProcessButton(title: "Bookmarks") { [weak model] in if let model, let view = bookmarks.view { model.popUp(model.marks.menu(model), view) } }
                .background(ProcessMenuAnchor(place: bookmarks)).help("Places with a name; \u{2318}D adds this one. They are gone when this window closes.")
            if model.fate == .replaced {
                ProcessButton(title: Self.readNew) { [weak model] in model?.open() }.help("Another file has taken the place of this one. This shows the new one.")
            }
        }
    }
}

/// One file dropped on a window of bytes is opened as "Open File" does it.
struct ProcessLabFileDrop: ViewModifier {
    let open: (URL) -> Void
    /// Several at once, or what is no file: nothing is opened.
    static func file(_ dropped: [URL]) -> URL? { dropped.count == 1 ? dropped.first.flatMap { $0.isFileURL ? $0 : nil } : nil }

    func body(content: Content) -> some View {
        content.dropDestination(for: URL.self) { dropped, _ in
            guard let file = Self.file(dropped) else { return false }
            open(file)
            return true
        }
    }
}
