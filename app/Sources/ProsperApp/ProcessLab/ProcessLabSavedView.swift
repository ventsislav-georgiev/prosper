import AppKit
import ProcessMemoryCore
import SwiftUI

// #3444: what the window of Process Lab shows of the kept list as a file.

extension ProcessLabSaved {
    enum Command: Equatable { case save, saveAs, open, add, notes, clear, recent(String), forgetRecents }
    /// What the menu is made of.
    struct MenuLook: Equatable {
        struct Recent: Equatable { let path: String, title: String }
        let isFree: Bool, hasRows: Bool, recents: [Recent]
    }

    var menu: MenuLook { MenuLook(isFree: work == nil, hasRows: kept.list.count > 0, recents: Self.titles(recents)) }

    /// By name; two of one name also with their folder.
    static func titles(_ paths: [String]) -> [MenuLook.Recent] {
        let all = paths.map { URL(fileURLWithPath: $0) }, count = Dictionary(all.map { (name($0), 1) }, uniquingKeysWith: +)
        return zip(paths, all).map { path, url in
            let folder = ProcessText.shown(String(url.deletingLastPathComponent().lastPathComponent.prefix(100)))
            return .init(path: path, title: count[name(url)] == 1 ? name(url) : "\(name(url)) \u{2013} \(folder)")
        }
    }

    func run(_ command: Command) {
        switch command {
        case .save: save()
        case .saveAs: save(isAs: true)
        case .open: open()
        case .add: add()
        case .notes: editNotes()
        case .clear: clear()
        case .recent(let path): open(URL(fileURLWithPath: path))
        case .forgetRecents: forgetRecents()
        }
    }

    /// Command-S, Shift-Command-S and Command-O. By the letter, not the key.
    func key(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.type == .keyDown, held.contains(.command), held.isSubset(of: [.command, .shift]) else { return false }
        let command: Command
        switch ((event.typedWithoutOption ?? event.charactersIgnoringModifiers)?.lowercased(), held.contains(.shift)) {
        case ("s", false): command = .save
        case ("s", true): command = .saveAs
        case ("o", false): command = .open
        default: return false
        }
        if !event.isARepeat { run(command) }
        return true
    }
}

struct ProcessLabSavedMenu: View {
    static let title = "List"
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var saved: ProcessLabSaved

    var body: some View {
        StableMenu("processlab.saved", entries: saved.menu, run: { [weak saved] in saved?.run($0) }) { menu, run in
            Button("Save (\u{2318}S)") { run(.save) }.disabled(!menu.isFree)
            Button("Save As\u{2026} (\u{21E7}\u{2318}S)") { run(.saveAs) }.disabled(!menu.isFree)
            Divider()
            Button("Open\u{2026} (\u{2318}O)") { run(.open) }.disabled(!menu.isFree)
            Menu("Open Recent") {
                ForEach(menu.recents, id: \.path) { one in Button(one.title) { run(.recent(one.path)) } }
                Divider()
                Button("Clear Menu") { run(.forgetRecents) }
            }
            .disabled(!menu.isFree || menu.recents.isEmpty)
            Button("Add from File\u{2026}") { run(.add) }.disabled(!menu.isFree)
            Divider()
            Button("Notes\u{2026}") { run(.notes) }
            Button("Clear List") { run(.clear) }.disabled(!menu.isFree || !menu.hasRows)
        } label: { _ in Text(Self.title).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary) }
            .menuStyle(.borderlessButton).fixedSize().help("Saves and opens the kept list, and its notes")
    }
}

/// While a file is read or written.
struct ProcessLabSavedLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var saved: ProcessLabSaved

    var body: some View {
        if let work = saved.work {
            HStack(spacing: sz(8)) {
                Text(verbatim: Self.text(work)).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if Self.canBeCancelled(work) { ProcessButton(title: "Cancel") { [weak saved] in saved?.cancel() }.help("Leaves the list as it is") }
            }
            .padding(.horizontal, sz(10)).padding(.bottom, sz(6)).background(Neon.card)
        }
    }

    static func text(_ work: ProcessLabSaved.Work) -> String {
        switch work {
        case .opening(let name): "Reading \u{201C}\(name)\u{201D}\u{2026}"
        case .saving(let name): "Saving \u{201C}\(name)\u{201D}\u{2026}"
        case .adding(let name): "Adding \u{201C}\(name)\u{201D}\u{2026}"
        case .names: "Waiting for a change of your names\u{2026}"
        }
    }
    static func canBeCancelled(_ work: ProcessLabSaved.Work) -> Bool { if case .saving = work { false } else { true } }
}

// MARK: - The sheets

struct ProcessLabSavedSheet: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var saved: ProcessLabSaved
    /// Kept while the sheet goes away.
    private let sheet: ProcessLabSaved.Sheet?

    init(saved: ProcessLabSaved) { (self.saved, sheet) = (saved, saved.sheet) }

    nonisolated static func size(_ sheet: ProcessLabSaved.Sheet?, scale: CGFloat) -> NSSize {
        switch sheet {
        case .adding(let adding):
            NSSize(width: 460 * scale, height: (270 + (adding.own == nil || adding.names.names.isEmpty ? 0 : 44) + ((adding.own?.otherCount ?? 0) > 0 ? 100 : 0)) * scale)
        case .foreign: ProcessLabForeignRoom.usual(scale: scale)
        case .notes, nil: NSSize(width: 560 * scale, height: 420 * scale)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            switch sheet {
            case .adding(let adding): ProcessLabAddingView(saved: saved, adding: adding)
            case .foreign(let foreign): ProcessLabForeignView(saved: saved, foreign: foreign)
            case .notes: notes
            case nil: EmptyView()
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    static func title(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(2).truncationMode(.middle)
    }

    @ViewBuilder private var notes: some View {
        Self.title("Notes of This List")
        ProcessLabNotesText(saved: saved, generation: liveTheme.generation)
        if saved.areNotesFull { ProcessLabWrong(text: KeptWords.refusal(.notesTooLong(limit: KeptFrame.notesLimit), locale: saved.kept.locale)) }
        buttons("Done") { [weak saved] in saved?.takeNotes() }
    }

    private func buttons(_ title: String, _ run: @escaping () -> Void) -> some View { Self.buttons(title, saved, run) }
    static func buttons(_ title: String, _ saved: ProcessLabSaved, _ run: @escaping () -> Void) -> some View {
        HStack(spacing: sz(8)) {
            Spacer()
            ProcessButton(title: "Cancel") { [weak saved] in saved?.closeSheet() }.keyboardShortcut(.cancelAction).help("Changes nothing (Escape)")
            ProcessButton(title: title, action: run).keyboardShortcut(.defaultAction)
        }
    }
}

/// What adding a file will do, before it is done.
struct ProcessLabAddingView: View {
    let saved: ProcessLabSaved, adding: ProcessLabSaved.Adding
    @State private var choice = KeptMerge.Choice.mine
    @State private var names = OwnNamesMerge.Choice.mine

    var body: some View {
        ProcessLabSavedSheet.title("Add \u{201C}\(adding.name)\u{201D} to the list?")
        ForEach(Array(ProcessLabSavedWords.plan(adding.plan, locale: saved.kept.locale).enumerated()), id: \.offset) { _, line in
            Text(verbatim: line.prefix(1).uppercased() + line.dropFirst()).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
        }
        if adding.plan.other > 0 {
            Picker("Where both have a row", selection: $choice) {
                Text("Keep mine").tag(KeptMerge.Choice.mine)
                Text("Take theirs").tag(KeptMerge.Choice.theirs)
            }
            .pickerStyle(.radioGroup).font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
        }
        if let own = adding.own {
            if let lines = ProcessLabSavedWords.names(own, locale: saved.kept.locale) {
                Text(verbatim: lines).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            if let question = OwnNamesWords.question(own, locale: saved.kept.locale) {
                Text(verbatim: question).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                // One answer for all of them.
                Picker("Own names", selection: $names) {
                    ForEach(OwnNamesMerge.Choice.allCases, id: \.self) { Text(OwnNamesWords.choice($0)).tag($0) }
                }
                .pickerStyle(.radioGroup).font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
            }
        }
        Spacer(minLength: 0)
        ProcessLabSavedSheet.buttons("Add", saved) { [weak saved] in saved?.take(adding, choice, names: names) }
    }
}

/// Plain text: no link in it can be clicked, and nothing but text comes in.
struct ProcessLabNotesText: NSViewRepresentable {
    let saved: ProcessLabSaved, generation: Int

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let undo = UndoManager()
        weak var saved: ProcessLabSaved?
        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString new: String?) -> Bool {
            guard let new else { return true }
            let old = view.string as NSString, fits: Bool
            // Three bytes at most for each unit; only near the limit they are counted.
            if (old.length + new.utf16.count) <= KeptFrame.notesLimit / 3 { fits = true } else {
                fits = old.replacingCharacters(in: range, with: new).utf8.count <= KeptFrame.notesLimit
            }
            if saved?.areNotesFull == fits { saved?.areNotesFull = !fits }
            return fits
        }
        /// Escape: what was typed is not lost by a key.
        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            saved?.takeNotes()
            return true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        context.coordinator.saved = saved
        Self.plain(view)
        view.string = saved.kept.list.frame.notes
        view.delegate = context.coordinator
        saved.typedNotes = { [weak view] in view?.string }
        look(view)
        DispatchQueue.main.async { [weak view] in view?.window?.makeFirstResponder(view) }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { (scroll.documentView as? NSTextView).map(look) }

    static func plain(_ view: NSTextView) {
        (view.isRichText, view.importsGraphics, view.allowsUndo) = (false, false, true)
        (view.isAutomaticLinkDetectionEnabled, view.isAutomaticDataDetectionEnabled) = (false, false)
        (view.isAutomaticTextReplacementEnabled, view.isAutomaticQuoteSubstitutionEnabled, view.isAutomaticDashSubstitutionEnabled) = (false, false, false)
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.setAccessibilityLabel("Notes of this list")
    }

    private func look(_ view: NSTextView) {
        view.font = .systemFont(ofSize: sz(12))
        (view.textColor, view.insertionPointColor, view.backgroundColor) = (NSColor(Neon.textPrimary), NSColor(Neon.textPrimary), NSColor(Neon.card))
    }
}

/// What came from a file, and what a file would change.
enum ProcessLabSavedWords {
    static func came(_ file: KeptFile, locale: Locale) -> String {
        let groups = file.lines.count { $0.content.data == nil }
        var parts = [count(file.lines.count - groups, "row", locale)]
        if groups > 0 { parts.append(count(groups, "group", locale)) }
        if !file.frame.notes.isEmpty { parts.append("notes") }
        if !file.frame.names.names.isEmpty { parts.append(count(file.frame.names.names.count, "own name", locale)) }
        var text = parts.joined(separator: ", ") + "."
        var left: [String] = []
        if !file.values.isEmpty { left.append(count(file.values.count, "saved value", locale)) }
        if !file.frame.names.left.isEmpty { left.append(count(file.frame.names.left.count, "own name", locale) + " that cannot be read") }
        if file.frame.types.leftCount > 0 { left.append(count(file.frame.types.leftCount, "own type", locale) + " that cannot be read (kept in the file)") }
        if file.hasOtherNames { left.append("own names that this Prosper cannot read") }
        if !left.isEmpty { text += " Left out: " + left.joined(separator: ", ") + "." }
        return text
    }

    static func plan(_ plan: KeptMerge, locale: Locale) -> [String] {
        var lines = ["\(count(plan.added, "new row", locale))", "\(count(plan.same, "row", locale)) already there",
                     "\(count(plan.other, "row", locale)) there with another name, type or look"]
        if plan.joinsNotes { lines.append("notes below yours") }
        return lines
    }

    /// Nil: the file has none.
    static func names(_ plan: OwnNamesMerge, locale: Locale) -> String? {
        guard plan.addedCount + plan.sameCount + plan.otherCount > 0 else { return nil }
        return "\(count(plan.addedCount, "new own name", locale)), \(count(plan.sameCount, "own name", locale)) already there"
    }

    private static func count(_ number: Int, _ word: String, _ locale: Locale) -> String {
        "\(number.formatted(.number.locale(locale))) \(word)\(number == 1 ? "" : "s")"
    }
}
