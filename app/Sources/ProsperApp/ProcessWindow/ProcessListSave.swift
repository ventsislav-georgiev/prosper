import AppKit
import StatsCore
import UniformTypeIdentifiers

// #3167: "Save...": one way for the table of the processes, the tab Services and every PlainList.

/// A list as it stands when Save... is chosen, not when the panel is answered: the file is what the person saw, also when the
/// list goes on under the panel. The rows are values, so taking them costs nothing; their texts are made beside the main thread.
struct ProcessListShot: Sendable {
    /// Of the list, and of the program that it is about.
    let list: String, program: String?
    let count: Int, chosen: Int
    /// What the file can hold that is not for everybody.
    var warning: String?
    let table: @Sendable (_ onlyChosen: Bool) -> ProcessListTable
}

/// Asks where to put a list, and writes it. One panel for each window at a time; it goes with its window.
@MainActor
final class ProcessListSaver {
    struct Question: Equatable {
        /// Without an ending.
        let name: String, kind: ProcessListKind, chosen: Int, warning: String?
    }
    struct Answer: Equatable, Sendable { let file: URL, kind: ProcessListKind, onlyChosen: Bool }
    /// Asks on the window; the answer nil: not at all. What it gives back ends the panel.
    typealias Panel = @MainActor (_ window: NSWindow, _ question: Question, _ answer: @escaping (Answer?) -> Void) -> () -> Void

    static let shared = ProcessListSaver()
    static let none = "Save: the list has no row"

    // Seams: a row shows no panel, keeps nothing and speaks nothing.
    var panel: Panel = ProcessListPanel.show
    var write: @Sendable (Data, URL) -> String? = { ProcessListFile.write($0, to: $1) }
    var kept: () -> ProcessListKind = { Preferences.processInspectorSaveKind }
    var keep: (ProcessListKind) -> Void = { Preferences.processInspectorSaveKind = $0 }
    var now: () -> Date = Date.init
    var announce: (String) -> Void = { text in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    private struct Open { let id: UUID, observer: NSObjectProtocol, end: () -> Void }
    private var open: [ObjectIdentifier: Open] = [:]
    /// Files on their way, for tests.
    private(set) var writing = 0
    var isAsking: Bool { !open.isEmpty }

    /// No question stands in the window: that one is answered first.
    func isFree(_ window: NSWindow?) -> Bool { (window as? ProcessDetailNSWindow)?.isAsking() != true }

    /// `say`: why it was not saved, for the window; nil when a new try begins.
    func save(_ shot: ProcessListShot, in window: NSWindow?, say: @escaping (String?) -> Void) {
        guard let window, shot.count > 0, open[ObjectIdentifier(window)] == nil else { return }
        say(nil)
        let place = ObjectIdentifier(window), id = UUID()
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forget(place, id)?.end() }
        }
        open[place] = Open(id: id, observer: observer, end: {})
        let question = Question(name: ProcessListFile.name(shot.list, shot.program, now()), kind: kept(), chosen: shot.chosen, warning: shot.warning)
        let end = panel(window, question) { [weak self] answer in
            // Answered twice, or after its window went: nothing.
            guard let self, forget(place, id) != nil, let answer else { return }
            keep(answer.kind)
            put(shot, answer, say)
        }
        if open[place]?.id == id { open[place] = Open(id: id, observer: observer, end: end) }
    }

    private func forget(_ place: ObjectIdentifier, _ id: UUID) -> Open? {
        guard let one = open[place], one.id == id else { return nil }
        open[place] = nil
        NotificationCenter.default.removeObserver(one.observer)
        return one
    }

    private func put(_ shot: ProcessListShot, _ answer: Answer, _ say: @escaping (String?) -> Void) {
        let write = write
        writing += 1
        Task {
            let why = await ProcessDetailWork.files { write(ProcessListFile.bytes(shot.table(answer.onlyChosen), answer.kind), answer.file) }
            writing -= 1
            let name = ProcessText.shown(answer.file.lastPathComponent)
            guard let why else { return announce("Saved \(name)") }
            let text = "\u{201C}\(name)\u{201D} was not saved: \(why)."
            say(text)
            announce(text)
        }
    }
}

// MARK: - The panel

@MainActor
enum ProcessListPanel {
    static func show(on window: NSWindow, _ question: ProcessListSaver.Question, _ answer: @escaping (ProcessListSaver.Answer?) -> Void) -> () -> Void {
        // A sheet would bring a window to the screen that is not there.
        guard window.isVisible else { answer(nil); return {} }
        let panel = NSSavePanel(), row = ProcessListPanelRow(question)
        panel.isExtensionHidden = false
        panel.canSelectHiddenExtension = false
        panel.accessoryView = row
        panel.nameFieldStringValue = question.name
        row.onKind = { [weak panel] kind in
            guard let panel else { return }
            let name = kind.named(panel.nameFieldStringValue)       // before macOS changes the ending in its own way
            panel.allowedContentTypes = [kind == .csv ? .commaSeparatedText : .plainText]
            panel.nameFieldStringValue = name
        }
        row.onKind(question.kind)
        panel.beginSheetModal(for: window) { [row] result in
            answer(result == .OK ? panel.url.map { .init(file: $0, kind: row.kind, onlyChosen: row.onlyChosen) } : nil)
        }
        return { [weak panel] in panel?.cancel(nil) }
    }
}

/// What the panel has beside macOS's own: the kind, the chosen rows, and what the file can hold.
final class ProcessListPanelRow: NSView {
    let kinds = NSPopUpButton(frame: .zero, pullsDown: false)
    /// nil: at most one row is chosen.
    private(set) var tick: NSButton?
    private(set) var warning: NSTextField?
    var onKind: (ProcessListKind) -> Void = { _ in }

    var kind: ProcessListKind { ProcessListKind.allCases.indices.contains(kinds.indexOfSelectedItem) ? ProcessListKind.allCases[kinds.indexOfSelectedItem] : .text }
    var onlyChosen: Bool { tick?.state == .on }

    init(_ question: ProcessListSaver.Question) {
        super.init(frame: .zero)
        kinds.addItems(withTitles: ProcessListKind.allCases.map(\.title))
        kinds.selectItem(at: ProcessListKind.allCases.firstIndex(of: question.kind) ?? 0)
        kinds.target = self
        kinds.action = #selector(turned)
        kinds.setAccessibilityLabel("File format")
        let line = NSStackView(views: [NSTextField(labelWithString: "File Format:"), kinds])
        line.alignment = .firstBaseline
        let all = NSStackView(views: [line])
        (all.orientation, all.alignment, all.spacing) = (.vertical, .centerX, 10)
        if question.chosen > 1 {
            let tick = NSButton(checkboxWithTitle: "Only the \(question.chosen.formatted()) chosen rows", target: nil, action: nil)
            all.addArrangedSubview(tick)
            self.tick = tick
        }
        if let text = question.warning {
            let warning = NSTextField(wrappingLabelWithString: text)
            warning.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            warning.alignment = .center
            warning.isSelectable = false
            warning.preferredMaxLayoutWidth = 380
            all.addArrangedSubview(warning)
            self.warning = warning
        }
        all.translatesAutoresizingMaskIntoConstraints = false
        addSubview(all)
        NSLayoutConstraint.activate([
            all.topAnchor.constraint(equalTo: topAnchor, constant: 12), bottomAnchor.constraint(equalTo: all.bottomAnchor, constant: 12),
            all.centerXAnchor.constraint(equalTo: centerXAnchor), all.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
        ])
        frame.size = fittingSize
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @objc private func turned() { onKind(kind) }
}

// MARK: - The lists

extension PlainList {
    /// The rows in sight: after the filter, the options and the order. A value that the list hides is hidden here too; of a
    /// text that is cut in its cell the whole is taken, as Copy does.
    func shot() -> ProcessListShot {
        let columns = shownColumns, places = columns.compactMap { self.places[$0.id] }, rows = visible, selection = selection
        return ProcessListShot(list: name, program: program, count: rows.count, chosen: rows.count { selection.contains($0.id) },
                               warning: warning.flatMap { one in columns.contains { $0.id == one.column } ? one.text : nil }) { onlyChosen in
            ProcessListTable(titles: columns.map(\.title), rows: rows.lazy.filter { !onlyChosen || selection.contains($0.id) }.map { row in
                .init(cells: places.map { row.cell($0).map { $0.whole ?? $0.text } ?? "" })
            })
        }
    }

    func save(in window: NSWindow?) {
        guard !isPrivate else { return }        // #3661: the window's Save too
        saver.save(shot(), in: window) { [weak self] in self?.notSaved = $0 }
    }
}

extension ProcessInspectorModel {
    /// The rows of the tree with the branches that are open, or of the sorted list. A graph is written as its value of now.
    func shot() -> ProcessListShot {
        let columns = columns, rows = rows, chosen = Set(actions.selected)
        let warnings = [columns.contains(.windowTitle) ? ProcessWindowList.privateTitles : nil,                 // #3369
                        columns.contains(.arguments) ? ProcessArgumentWords.secret : nil].compactMap { $0 }     // #3233
        return ProcessListShot(list: ProcessTab.processes.name, program: nil, count: rows.count, chosen: rows.count { chosen.contains($0.id) },
                               warning: warnings.isEmpty ? nil : warnings.joined(separator: " ")) { onlyChosen in
            ProcessListTable(titles: columns.map(\.spec.title), tree: columns.firstIndex(of: .name), rows: rows.lazy.filter { !onlyChosen || chosen.contains($0.id) }.map { item in
                .init(cells: columns.map { item.text($0) ?? $0.spec.none }, depth: item.depth)
            })
        }
    }

    /// Of the open tab.
    func save() {
        if let list = frame.otherList { return list.save(in: frame.finder.window) }
        // It is about no program, so its line has a number of its own, which no program has.
        let line = ProcessIdentity(pid: -2, startSeconds: 0, startMicroseconds: 0)
        frame.saver.save(shot(), in: frame.finder.window) { [weak actions] in
            if let text = $0 { actions?.tell(line, text) } else { actions?.untell(line) }
        }
    }
}
