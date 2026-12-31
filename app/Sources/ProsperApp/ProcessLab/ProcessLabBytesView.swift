import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3445: from top to bottom: the program and the ways to a place, Find, the name of a bookmark, the bytes, the line about the place.
struct ProcessLabBytesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabBytes
    @ObservedObject var find: ProcessLabBytesFind
    @ObservedObject var marks: ProcessLabBytesMarks
    @ObservedObject var goTo: ProcessLabGoTo
    @State private var places = [ProcessMenuPlace()]
    static let goVoice = "Address to go to", findVoice = "What to find in the bytes", nameVoice = "Name of the bookmark", fillVoice = "Byte to fill the selection with"
    /// #3461: narrower than this the second view stands below.
    static let besideFrom = 1_000.0
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 640 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 400 * scale) }

    init(model: ProcessLabBytes) { (self.model, find, marks, goTo) = (model, model.find, model.marks, model.goTo) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ways.zIndex(1)
                if let words = model.words { note(words.text, isWrong: words.isWrong) }
                if model.isLocked, let changing = model.changing { locked(changing) }
                ProcessLabBytesFindBar(find: find, isOn: isOn, look: { [weak model] in model?.look(for: $0) }, popUp: { [weak model] in model?.popUp($0, $1) },
                                       made: { [weak model] in model?.findField = .init($0) })
                if marks.naming != nil { ProcessLabBytesNaming(marks: marks) }
                if model.filling != nil { filling }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card).zIndex(1)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if let view = model.view {
                bytes(view)
                HStack(spacing: 0) {
                    line(model.info)
                    ProcessButton(title: model.pair == nil ? "Split" : "Close Split") { [weak model] in if model?.pair == nil { model?.split() } else { model?.unsplit() } }
                        .help(model.pair == nil ? "Shows a second place beside this one" : "Closes the second view").padding(.trailing, sz(8)).padding(.vertical, sz(3))
                }
                .background(Neon.card).overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            } else {
                Text(verbatim: model.instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(SettingsBackground())
        .modifier(ProcessLabFileDrop { [weak model] in model?.onOpenFile($0) })       // #3490
    }

    /// #3461: the first view keeps its place in the tree, so that a split leaves it, its keys and what is typed alone.
    private func bytes(_ view: ByteViewModel) -> some View {
        VStack(spacing: 0) {
            if let pair = model.pair { ProcessLabBytesPairBar(model: model, pair: pair) }
            GeometryReader { space in
                let layout = space.size.width >= sz(Self.besideFrom) ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    pane(view, "First view", isActive: !model.isSecond)
                    if let pair = model.pair {
                        Rectangle().fill(Neon.stroke).frame(maxWidth: space.size.width >= sz(Self.besideFrom) ? 1 : nil, maxHeight: space.size.width >= sz(Self.besideFrom) ? nil : 1)
                        pane(pair.second, "Second view", isActive: model.isSecond)
                    }
                }
            }
        }
    }
    private func pane(_ view: ByteViewModel, _ title: String, isActive: Bool) -> some View {
        VStack(spacing: 0) {
            if model.pair != nil {
                Text(verbatim: isActive ? "\u{25B8} \(title): Go To and Find act here" : title).font(Neon.font(11, weight: isActive ? .semibold : .regular)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(18), alignment: .leading).background(isActive ? Neon.cardHi : Neon.card)
            }
            ByteViewPane(model: view)
        }
    }

    private var isOn: Bool { model.view != nil }

    private var ways: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.program.isEmpty ? ProcessLabView.none : model.program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: sz(170), alignment: .leading).fixedSize(horizontal: true, vertical: false).help(Text(verbatim: model.program))
            ProcessButton(title: "\u{2039}", isOn: !model.back.isEmpty) { [weak model] in model?.goBack() }.help("Back (\u{2318}[)").accessibilityLabel("Back")
            ProcessButton(title: "\u{203A}", isOn: !model.forward.isEmpty) { [weak model] in model?.goForward() }.help("Forward (\u{2318}])").accessibilityLabel("Forward")
            ProcessLabGoToField(goTo: goTo, voice: Self.goVoice, hint: ProcessLabGoToView.hint) { [weak model] in model?.goToTyped() }
                .opacity(isOn ? 1 : 0.55)
                .overlay(alignment: .topLeading) { if isOn, !goTo.rows.isEmpty { ProcessLabGoToList(goTo: goTo).frame(minWidth: sz(340)).fixedSize(horizontal: false, vertical: true).offset(y: sz(23)) } }
                .zIndex(1)
            ProcessButton(title: "?") { [weak model] in model?.help() }.help("What can be typed here").accessibilityLabel("What can be typed as an address")
            ProcessButton(title: "Bookmarks") { [weak model] in if let model, let view = places[0].view { model.popUp(model.marks.menu(model), view) } }
                .background(ProcessMenuAnchor(place: places[0])).help("Places with a name; \u{2318}D adds this one. They are gone when this window closes.")
            if model.showRegions != nil { ProcessButton(title: "Regions") { [weak model] in model?.showRegions?() }.help("Shows the map of all regions") }
        }
    }

    @ViewBuilder private func note(_ text: String, isWrong: Bool) -> some View {
        if isWrong { ProcessLabWrong(text: text) } else {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: text))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// #3461: why a digit did nothing, with the one button that asks.
    private func locked(_ changing: ProcessLabChanging) -> some View {
        HStack(spacing: sz(8)) {
            Text("Prosper may only read this program now, so nothing was changed.").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            ProcessButton(title: changing.title, isOn: changing.isOn) { [weak model] in model?.pressChanging() }.help(changing.hint)
        }
    }

    private var filling: some View {
        HStack(spacing: sz(8)) {
            Text("Fill with").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
            ProcessLabField(prompt: "A byte in hex, as in 00", voice: Self.fillVoice, text: model.filling ?? "", set: { [weak model] in model?.filling = $0 }, enter: { [weak model] in model?.endFilling(true) },
                            escape: { [weak model] in model?.endFilling(false) }, made: { field in DispatchQueue.main.async { field.window?.makeFirstResponder(field) } })
            ProcessButton(title: "Fill") { [weak model] in model?.endFilling(true) }.help("Shows the byte over the whole selection; Return then writes it")
        }
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).help(Text(verbatim: text))
            .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
    }
}

/// #3461: above two views: whether they scroll together, what differs, and the ways to the next difference.
struct ProcessLabBytesPairBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessLabBytes
    @ObservedObject var pair: ProcessLabBytesPair

    var body: some View {
        HStack(spacing: sz(8)) {
            Toggle(isOn: Binding(get: { pair.isLinked }, set: { [weak pair] in pair?.link($0) })) {
                Text("Linked").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
            .toggleStyle(.checkbox).help("Both views scroll by the same distance")
            Text(verbatim: pair.note ?? pair.words).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(Text(verbatim: pair.words))
                .frame(maxWidth: .infinity, alignment: .leading)
            if pair.isLooking {
                ProcessButton(title: "Stop") { [weak pair] in pair?.stop() }
            } else {
                ProcessButton(title: "Previous Difference") { [weak model] in model?.difference(.back) }.help("Goes to the difference before the selection")
                ProcessButton(title: "Next Difference") { [weak model] in model?.difference(.next) }.help("Goes to the difference behind the selection")
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(4)).background(Neon.card)
    }
}

/// #3445: Find. #3490: the window of a file has it too.
struct ProcessLabBytesFindBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var find: ProcessLabBytesFind
    let isOn: Bool, look: (ByteFind.Way) -> Void, popUp: (NSMenu, NSView) -> Void, made: (NSTextField) -> Void
    @State private var place = ProcessMenuPlace()

    var body: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: find.kind.title) { [weak find] in if let find, let view = place.view { popUp(Self.kinds(find), view) } }
                .background(ProcessMenuAnchor(place: place)).help("What is looked for").accessibilityLabel("Find: \(find.kind.title)")
            ProcessLabField(prompt: find.kind == .bytes ? "Find, as in 1F ?? 0A" : "Find", voice: ProcessLabBytesView.findVoice, text: find.text, isOn: isOn, set: { [weak find] in find?.text = $0 },
                            enter: { look(.next) }, escape: { [weak find] in find?.stop() },
                            made: made)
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
                ProcessButton(title: "Previous", isOn: isOn && !find.text.isEmpty) { look(.back) }.help("Looks before the selection (\u{21E7}\u{2318}G)")
                ProcessButton(title: "Next", isOn: isOn && !find.text.isEmpty) { look(.next) }.help("Looks behind the selection (\u{2318}G)")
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

/// #3445: the name of a new bookmark.
struct ProcessLabBytesNaming: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var marks: ProcessLabBytesMarks

    var body: some View {
        HStack(spacing: sz(8)) {
            Text("Bookmark").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
            ProcessLabField(prompt: "Name", voice: ProcessLabBytesView.nameVoice, text: marks.name, set: { [weak marks] in marks?.name = $0 }, enter: { [weak marks] in marks?.endNaming(true) },
                            escape: { [weak marks] in marks?.endNaming(false) }, made: { field in DispatchQueue.main.async { field.window?.makeFirstResponder(field) } })
            ProcessButton(title: "Done") { [weak marks] in marks?.endNaming(true) }
        }
    }
}
