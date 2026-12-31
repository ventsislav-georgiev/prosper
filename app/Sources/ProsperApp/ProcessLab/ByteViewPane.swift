import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3376: the byte view with its bar above and one line below. #3445: the window of the bytes shows it.
struct ByteViewPane: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ByteViewModel
    @State private var places = [ProcessMenuPlace(), ProcessMenuPlace(), ProcessMenuPlace()]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                button(0, model.way.title, "How the bytes are shown", ByteViewMenu.ways)
                button(1, ByteViewMenu.title(length: model.length), "How many bytes a row has", ByteViewMenu.lengths)
                button(2, "Text: \(model.code.title)", "How the column at the right reads the bytes", ByteViewMenu.codes)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, sz(6)).padding(.vertical, sz(4))
            if let words = model.questionWords { ask(words) }
            Host(model: model, generation: liveTheme.generation)
                .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            Text(model.status).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
                .help(model.status)
                .background(Neon.card)
                .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
    }

    /// #3461
    private func ask(_ words: String) -> some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: words).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).help(Text(verbatim: words))
            ProcessButton(title: "Paste All") { [weak model] in model?.answer(true) }
            ProcessButton(title: "Cancel") { [weak model] in model?.answer(false) }
        }
        .padding(.horizontal, sz(6)).padding(.bottom, sz(4))
    }

    private func button(_ place: Int, _ title: String, _ hint: String, _ menu: @escaping (ByteViewModel) -> NSMenu) -> some View {
        ProcessButton(title: title) { if let view = places[place].view { model.popUp(menu(model), view) } }
            .background(ProcessMenuAnchor(place: places[place]))
            .help(hint)
            .accessibilityLabel("\(hint): \(title)")
    }

    private struct Host: NSViewRepresentable {
        let model: ByteViewModel
        let generation: Int
        func makeNSView(context: Context) -> ByteView { ByteView(model: model) }
        func updateNSView(_ view: ByteView, context: Context) {
            view.show(model)
            view.look(at: generation)
        }
    }
}

@MainActor
enum ByteViewMenu {
    static func title(length: Int?) -> String { length.map { "\($0) bytes a row" } ?? "Rows as wide as fits" }

    /// The right click.
    static func menu(_ model: ByteViewModel) -> NSMenu {
        let menu = empty(), canCopy = model.selection != nil, more = model.more()
        if !more.isEmpty { menu.items = more + [.separator()] }
        for (title, form) in [("Copy as Shown", ByteCopy.Form.numbers), ("Copy as Hex", .hex), ("Copy as Text", .text)] {
            let item = ProcessMenuItem(title: title) { [weak model] in model?.copy(form) }
            item.isEnabled = canCopy
            if form == .numbers { item.keyEquivalent = "c" }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if model.mayType != nil { menu.items += typing(model) + [.separator()] }
        for (title, below) in [("Show As", ways(model)), ("Row Length", lengths(model)), ("Gap", groups(model)), ("Addresses", starts(model)), ("Text", codes(model))] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = below
            menu.addItem(item)
        }
        if let show = model.onStructure {
            let item = ProcessMenuItem(title: ProcessLabStructures.showTitle) { [weak model] in if let at = model?.selection?.range.lowerBound { show(at) } }
            item.isEnabled = canCopy
            menu.addItem(item)
        }
        return menu
    }

    /// #3461
    private static func typing(_ model: ByteViewModel) -> [NSMenuItem] {
        let paste = ProcessMenuItem(title: "Paste Over the Selection") { [weak model] in model?.paste() }
        paste.keyEquivalent = "v"
        let fill = ProcessMenuItem(title: "Fill With\u{2026}") { [weak model] in model?.onFill() }
        for item in [paste, fill] { item.isEnabled = model.selection != nil }
        let text = ProcessMenuItem(title: "Type Into the Text Column") { [weak model] in model?.isText.toggle() }
        text.state = model.isText ? .on : .off
        return [paste, fill, text]
    }

    static func ways(_ model: ByteViewModel) -> NSMenu { choice(ByteWay.allCases, model.way, \.title) { [weak model] in model?.way = $0 } }
    static func lengths(_ model: ByteViewModel) -> NSMenu {
        choice([nil] + ByteLayout.lengths.map(Optional.some), model.length, { title(length: $0) }) { [weak model] in model?.length = $0 }
    }
    /// #3387: only single bytes in hex have a gap to choose.
    static func groups(_ model: ByteViewModel) -> NSMenu {
        let menu = choice(ByteLayout.groups, model.layout.group, { "Every \($0) bytes" }) { [weak model] in model?.group = $0 }
        if model.way != .hex1 { for item in menu.items { item.isEnabled = false } }
        return menu
    }
    /// #3387: what the rows count from. A start chosen before stands there with its address.
    static func starts(_ model: ByteViewModel) -> NSMenu {
        let first = model.span.lowerBound, now = model.layout.start
        let all = [nil, first] + (now.map { $0 == first ? [] : [$0] } ?? [])
        let menu = choice(all, now, { $0.map { $0 == first ? "From the First Address" : "From \(model.layout.text(address: $0))" } ?? "In Full" }) { [weak model] in model?.start = $0 }
        let item = ProcessMenuItem(title: "From the Selection") { [weak model] in if let model, let new = model.selection?.range.lowerBound { model.start = new } }
        item.isEnabled = model.selection != nil
        menu.addItem(item)
        return menu
    }
    static func codes(_ model: ByteViewModel) -> NSMenu { choice(ByteCode.allCases, model.code, \.title) { [weak model] in model?.code = $0 } }

    private static func choice<T: Equatable>(_ all: [T], _ now: T, _ title: (T) -> String, _ pick: @escaping (T) -> Void) -> NSMenu {
        let menu = empty()
        for one in all {
            let item = ProcessMenuItem(title: title(one)) { pick(one) }
            item.state = one == now ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
    private static func empty() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        return menu
    }
}
