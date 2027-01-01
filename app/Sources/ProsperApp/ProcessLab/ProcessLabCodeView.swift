import AppKit
import InstructionLines
import SwiftUI

/// #3481: from top to bottom: the program and the ways to a place, what became of the last press, the lines, the line about the place.
struct ProcessLabCodeView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabCode
    @ObservedObject var goTo: ProcessLabGoTo
    @State private var places = [ProcessMenuPlace(), ProcessMenuPlace()]
    static let goVoice = "Address of code to go to"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 900 * scale, height: 600 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 720 * scale, height: 320 * scale) }

    init(model: ProcessLabCode) { (self.model, goTo) = (model, model.goTo) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ways.zIndex(1)
                if let words = model.words { note(words.text, isWrong: words.isWrong) }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card).zIndex(1)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if let instead = model.instead {
                Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Host(model: model, generation: liveTheme.generation)
                Text(verbatim: model.foot).monospacedDigit().font(Neon.font(11, weight: model.isOld ? .semibold : .regular)).foregroundStyle(Neon.textPrimary)
                    .lineLimit(1).truncationMode(.middle).help(Text(verbatim: model.info))
                    .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
                    .background(Neon.card).overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            }
        }
        .background(SettingsBackground())
    }

    private var ways: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.program.isEmpty ? ProcessLabView.none : model.program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: sz(150), alignment: .leading).fixedSize(horizontal: true, vertical: false).help(Text(verbatim: model.program))
            ProcessButton(title: "\u{2039}", isOn: !model.back.isEmpty && !model.isOld) { [weak model] in model?.goBack() }.help("Back (\u{2318}[)").accessibilityLabel("Back")
            ProcessButton(title: "\u{203A}", isOn: !model.forward.isEmpty && !model.isOld) { [weak model] in model?.goForward() }.help("Forward (\u{2318}])").accessibilityLabel("Forward")
            ProcessLabGoToField(goTo: goTo, voice: Self.goVoice, hint: "Your names, functions, files and numbers, as in [health+8]+10 (\u{2318}G). Down chooses a name, Return goes there.") { [weak model] in model?.goToTyped() }
                .opacity(model.stand == .open ? 1 : 0.55)
                .overlay(alignment: .topLeading) { if model.stand == .open, !goTo.rows.isEmpty { ProcessLabGoToList(goTo: goTo).frame(minWidth: sz(300)).fixedSize(horizontal: false, vertical: true).offset(y: sz(23)) } }
                .zIndex(1)
            button(0, "Go", "Ways through the code, with their keys", ProcessLabCodeMenu.ways)
            button(1, "Addresses", "How addresses are shown", ProcessLabCodeMenu.addresses)
        }
    }
    private func button(_ place: Int, _ title: String, _ hint: String, _ menu: @escaping (ProcessLabCode) -> NSMenu) -> some View {
        ProcessButton(title: title) { [weak model] in if let model, let view = places[place].view { model.popUp(menu(model), view) } }
            .background(ProcessMenuAnchor(place: places[place])).help(hint).accessibilityLabel("\(title): \(hint)")
    }

    @ViewBuilder private func note(_ text: String, isWrong: Bool) -> some View {
        if isWrong { ProcessLabWrong(text: text) } else {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: text))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct Host: NSViewRepresentable {
        let model: ProcessLabCode
        let generation: Int
        func makeNSView(context: Context) -> ProcessLabCodePane { ProcessLabCodePane(model) }
        func updateNSView(_ view: ProcessLabCodePane, context: Context) { view.look(at: generation) }
    }
}

@MainActor
enum ProcessLabCodeMenu {
    static let forms: [(CodeCopy.Form, String)] = [(.bytesAndInstructions, "Copy"), (.instructions, "Copy Instructions"), (.bytes, "Copy Bytes"), (.addresses, "Copy Addresses")]

    private static func key(_ special: Int) -> String { UnicodeScalar(special).map { String(Character($0)) } ?? "" }
    private static func add(_ title: String, _ menu: NSMenu, _ isOn: Bool = true, key: String = "", _ held: NSEvent.ModifierFlags = [], _ hint: String? = nil, _ run: @escaping () -> Void) {
        let item = ProcessMenuItem(title: title, run: run)
        (item.isEnabled, item.toolTip, item.keyEquivalent, item.keyEquivalentModifierMask) = (isOn, hint, key, held)
        menu.addItem(item)
    }
    private static func empty() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        return menu
    }

    /// Every key that moves about.
    static func ways(_ model: ProcessLabCode) -> NSMenu {
        let menu = empty(), isOn = !model.lines.isEmpty, isLive = isOn && !model.isOld
        add("Go to Address\u{2026}", menu, model.stand == .open, key: "g", .command) { [weak model] in model?.typeAddress() }
        add(ProcessLabCodeFind.menuTitle, menu, model.stand == .open, key: "f", .command, "Looks for instructions by their text and lists them") { [weak model] in model?.showFind() }
        add("Follow", menu, isLive && model.chosen.flatMap(ProcessLabCode.goal) != nil, key: " ", [], "Goes where the chosen line leads (also a double click)") { [weak model] in model?.follow() }
        add("Back", menu, !model.back.isEmpty && !model.isOld, key: "[", .command) { [weak model] in model?.goBack() }
        add("Forward", menu, !model.forward.isEmpty && !model.isOld, key: "]", .command) { [weak model] in model?.goForward() }
        menu.addItem(.separator())
        add("Previous Function", menu, isLive, key: key(NSUpArrowFunctionKey), .command) { [weak model] in model?.previousFunction() }
        add("Next Function", menu, isLive, key: key(NSDownArrowFunctionKey), .command) { [weak model] in model?.nextFunction() }
        add("Start of Function", menu, isLive, key: key(NSHomeFunctionKey)) { [weak model] in model?.functionStart() }
        add("End of Function", menu, isLive, key: key(NSEndFunctionKey)) { [weak model] in model?.functionEnd() }
        menu.addItem(.separator())
        add("Line Up", menu, isOn, key: key(NSUpArrowFunctionKey)) { [weak model] in model?.move(by: -1) }
        add("Line Down", menu, isOn, key: key(NSDownArrowFunctionKey)) { [weak model] in model?.move(by: 1) }
        add("Page Up", menu, isOn, key: key(NSPageUpFunctionKey)) { [weak model] in model?.page(-1) }
        add("Page Down", menu, isOn, key: key(NSPageDownFunctionKey)) { [weak model] in model?.page(1) }
        return menu
    }

    static func addresses(_ model: ProcessLabCode) -> NSMenu {
        let menu = empty()
        for one in ProcessLabCode.Addresses.allCases {
            add(one.title, menu) { [weak model] in model?.addresses = one }
            menu.items.last?.state = model.addresses == one ? .on : .off
        }
        return menu
    }

    /// The right click. The items hold the line they were opened for.
    static func menu(_ model: ProcessLabCode) -> NSMenu {
        let menu = empty(), line = model.chosen, isLive = !model.isOld, value = line.flatMap(ProcessLabCode.value), at = line?.address
        add("Follow", menu, isLive && line.flatMap(ProcessLabCode.goal) != nil, key: " ", [], "Goes where this line leads (also a double click)") { [weak model] in model?.follow() }
        for (form, title) in forms {
            add(title, menu, model.selection != nil, key: form == .bytesAndInstructions ? "c" : "", .command) { [weak model] in model?.copy(form) }
        }
        add("Show in Bytes", menu, isLive && at != nil && model.showBytes != nil) { [weak model] in if let at { model?.showBytes?(at) } }
        add("Keep", menu, isLive && value != nil && model.keep != nil, key: "", [], value == nil ? "This line speaks of no value in memory" : "Puts the address of the value this line speaks of into the list") { [weak model] in
            if let model, let value, let keep = model.keep { model.say(keep(value)) }
        }
        menu.addItem(processLabNameItem(at, isOn: model.nameSheet != nil) { [weak model] in model?.nameSheet?($0) })
        add(at.map(model.hasNote) == true ? "Edit Note\u{2026}" : "Write a Note\u{2026}", menu, isLive && at != nil && model.noteSheet != nil, key: ";", .command, "What you found out about this line (also a double click in the column of the notes)") { [weak model] in
            if let at { model?.noteSheet?(at) }
        }
        menu.addItem(.separator())
        for (title, below) in [("Go", ways(model)), ("Addresses", addresses(model))] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = below
            menu.addItem(item)
        }
        addNotes(model, menu)
        return menu
    }

    /// The right click on the header.
    static func columns(_ model: ProcessLabCode) -> NSMenu {
        let menu = empty()
        addNotes(model, menu)
        return menu
    }
    private static func addNotes(_ model: ProcessLabCode, _ menu: NSMenu) {
        add("Show Notes", menu, true, key: "", [], "The column of your notes") { [weak model] in model?.showsNotes.toggle() }
        menu.items.last?.state = model.showsNotes ? .on : .off
    }
}
