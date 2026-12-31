import AppKit
import ProcessMemoryCore
import UniformTypeIdentifiers

// #3444: the disk, the panels and the questions of the kept list.

/// What tells one state of a file from another. Its tags are none of it.
struct ProcessLabSavedStamp: Equatable, Sendable {
    let node: UInt64, size: Int64, seconds: Int, nanoseconds: Int

    /// nil: nothing is there.
    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        (node, size, seconds, nanoseconds) = (info.st_ino, info.st_size, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
    }
}

enum ProcessLabSavedEnd: Sendable {
    case done(ProcessLabSavedStamp?), failed(SavedListFault)
    /// It is not the file any more that was opened or saved here.
    case other(isGone: Bool)
}

/// A file as it was read, off the main thread.
enum ProcessLabSavedRead: Sendable {
    case ours(KeptFile)
    /// `problem`: why our list cannot take all of it. A part of it may still go.
    case foreign(ProcessLabForeignRows, lines: [String], problem: String?)
    case refused(String, isGone: Bool)

    init(_ url: URL, _ locale: Locale) {
        do throws(SavedListFault) {
            let bytes = try SavedListFile.bytes(url)
            let first = bytes.first { !" \n\r\t".utf8.contains($0) }
            if first == UInt8(ascii: "{") || url.pathExtension.lowercased() == SavedListFile.ending {
                do { self = .ours(try KeptFile(reading: bytes)) } catch { throw .content(error) }
            } else { self = Self.foreign(bytes, locale) }
        } catch { self = .refused(KeptWords.file(error, locale: locale), isGone: error == .missing) }
    }

    private static func foreign(_ bytes: [UInt8], _ locale: Locale) -> ProcessLabSavedRead {
        let list: ForeignList
        do throws(ForeignListFault) { list = try ForeignList(reading: bytes) } catch { return .refused(ForeignListWords.fault(error, locale: locale), isGone: false) }
        let rows = ProcessLabForeignRows(list)
        // Said now, not after the person has taken it.
        var problem: String?
        if case .failure(let refusal) = ProcessLabForeignOrder(rows: rows, chosen: nil, scripts: [], mine: nil).file() { problem = KeptWords.refusal(refusal, locale: locale) }
        return .foreign(rows, lines: ForeignListWords.lines(list.summary, locale: locale), problem: problem)
    }
}

/// The file for a list that was not saved. One act after the other, so a late write never comes after its removal.
///
/// #3454: a copy that this window did not write is of a list that nobody has answered for yet, or of another Prosper. It is never
/// written over: it gets a second name, and stays until the person has answered.
final class ProcessLabSavedCopy: Sendable {
    /// One that is there, of whomever. It is told by its node: names can change.
    struct Left: Equatable, Sendable {
        let url: URL, node: UInt64
        fileprivate let seconds: Int, nanoseconds: Int
    }
    /// So many more can wait beside the newest.
    static let mostAside = 5
    static let name = "Not Saved"

    let url: URL
    private let aside: [URL]
    private let queue = DispatchQueue(label: "eu.illegible.prosper.process-lab-copy", qos: .utility)
    /// The one that is of this window. Only on the queue.
    nonisolated(unsafe) private var mine: UInt64?

    /// - Parameter folder: Prosper's own; made when it is missing.
    init(folder: URL) {
        url = folder.appendingPathComponent(Self.name + "." + SavedListFile.ending)
        aside = (0..<Self.mostAside).map { folder.appendingPathComponent("\(Self.name) \($0 + 2)." + SavedListFile.ending) }
    }

    /// A copy that cannot be written is no reason to disturb the person: the list is still there. `told` says when
    /// the one of others there could not be put aside.
    func keep(_ file: KeptFile, told: @escaping @Sendable (Kept) -> Void = { _ in }) { queue.async { [self] in told(write(file)) } }
    /// Only that of this window, under whatever name.
    func drop() {
        queue.async { [self] in
            if let mine { remove(mine) }
            mine = nil
        }
    }
    func drop(_ left: Left) { queue.async { [self] in remove(left.node) } }
    /// Those of others, the oldest first.
    func left() async -> [Left] {
        await ask { copy in
            copy.all().filter { $0.node != copy.mine }.sorted { ($0.seconds, $0.nanoseconds, $0.url.path) < ($1.seconds, $1.nanoseconds, $1.url.path) }
        }
    }
    func read<Value: Sendable>(_ left: Left, _ made: @escaping @Sendable (KeptFile) -> Value) async -> Result<Value, SavedListFault> {
        await ask { copy in
            // It can have another name by now.
            guard let there = copy.all().first(where: { $0.node == left.node }) else { return .failure(.missing) }
            do throws(SavedListFault) { return .success(made(try SavedListFile.readKept(there.url))) } catch { return .failure(error) }
        }
    }
    /// It is the list of this window now. Its old file goes only when the new one is on the disk.
    func take(_ left: Left, _ file: KeptFile) {
        queue.async { [self] in
            mine = left.node
            _ = write(file)
        }
    }
    /// All that was asked for is done. For the end of the window: Prosper can be gone a moment later.
    func finish() { queue.sync {} }

    // MARK: on the queue

    enum Kept: Sendable {
        case done
        /// Too many others wait for an answer, and none of them may go.
        case tooMany
        /// macOS did not give the one there another name.
        case failed
    }
    private func write(_ file: KeptFile) -> Kept {
        let lock = lock()
        defer { if lock >= 0 { close(lock) } }
        let place = setAside()
        guard place == .done else { return place }
        do throws(SavedListFault) { try SavedListFile.keep(file, as: url) } catch { return .done }
        let old = mine
        mine = Self.look(url)?.node
        // Another Prosper has given it a second name.
        if let old, old != mine { remove(old) }
        return .done
    }
    /// Another Prosper puts no copy there between the look and the writing. It is waited for a second at most: one that stands still
    /// must not hold this one up at its end. -1: there is no folder yet, or it took too long.
    private func lock() -> Int32 {
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { return -1 }
        for _ in 0..<50 {
            if flock(folder, LOCK_EX | LOCK_NB) == 0 { return folder }
            usleep(20_000)
        }
        close(folder)
        return -1
    }
    private func setAside() -> Kept {
        guard let there = Self.look(url), there.node != mine else { return .done }
        for place in aside {
            // Never over another one.
            if renamex_np(url.path, place.path, UInt32(RENAME_EXCL)) == 0 { return .done }
            if errno != EEXIST { return Self.look(url) == nil ? .done : .failed }
        }
        return .tooMany
    }
    private func remove(_ node: UInt64) { for one in all() where one.node == node { _ = unlink(one.url.path) } }
    private func all() -> [Left] { ([url] + aside).compactMap(Self.look) }
    /// A link is none, nor what is somebody else's.
    private static func look(_ url: URL) -> Left? {
        var info = stat()
        guard SavedListFile.kept(url), lstat(url.path, &info) == 0 else { return nil }
        return Left(url: url, node: info.st_ino, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    private func ask<Value: Sendable>(_ body: @escaping @Sendable (ProcessLabSavedCopy) -> Value) async -> Value {
        await withCheckedContinuation { done in queue.async { [self] in done.resume(returning: body(self)) } }
    }
}

struct ProcessLabSavedQuestion: Equatable {
    enum Why: Equatable { case closing, program, opening }
    enum Answer: Equatable { case save, dontSave, cancel, saveAs, open, delete }
    struct Button: Equatable { let title: String, answer: Answer }
    let title: String, text: String
    /// The first is the one for Return.
    let buttons: [Button]

    static func changes(_ why: Why) -> Self {
        let text = switch why {
        case .closing: "If you don\u{2019}t save, the changes are lost."
        case .program: "The list stays in the window, but its addresses are those of the program that is open now."
        case .opening: "The other list takes its place."
        }
        return Self(title: "Save the changes of the kept list?", text: text,
                    buttons: [.init(title: "Save", answer: .save), .init(title: "Cancel", answer: .cancel), .init(title: "Don\u{2019}t Save", answer: .dontSave)])
    }
    /// The name is cleaned already.
    static func otherFile(name: String, isGone: Bool) -> Self {
        Self(title: isGone ? "\u{201C}\(name)\u{201D} is no longer there." : "\u{201C}\(name)\u{201D} was changed by someone else.",
             text: isGone ? "It was moved, renamed or deleted. Nothing was saved yet." : "Saving now replaces what is in the file. Nothing was saved yet.",
             buttons: [.init(title: "Save As\u{2026}", answer: .saveAs), .init(title: "Cancel", answer: .cancel),
                       .init(title: isGone ? "Save It There Again" : "Replace", answer: .save)])
    }
    static let left = Self(title: "A list was not saved.", text: "Prosper kept a copy of it, without values.",
                           buttons: [.init(title: "Open", answer: .open), .init(title: "Cancel", answer: .cancel), .init(title: "Delete", answer: .delete)])
    /// #3454: own names of the file that a save would drop. `lines`: the first of them.
    static func unread(_ words: String, _ lines: [String], isMore: Bool) -> Self {
        Self(title: "Save without what could not be read?", text: ([words] + lines + (isMore ? ["\u{2026}"] : []) + ["The names were changed, so the saved file will not have it. Nothing was saved yet."]).joined(separator: "\n"),
             buttons: [.init(title: "Save Without It", answer: .save), .init(title: "Cancel", answer: .cancel)])
    }
}

/// Seams: a row shows no panel, asks nobody, and writes in its own folder only. As it stands here nothing outlives the window.
@MainActor
struct ProcessLabSavedHands {
    struct Place: Equatable { let url: URL, values: KeptFileValues }
    static let mostRecents = 20, pause = 30.0

    var ask: (NSWindow?, ProcessLabSavedQuestion, @escaping (ProcessLabSavedQuestion.Answer) -> Void) -> Void = { $2(.cancel) }
    var askWhere: (NSWindow?, _ name: String, @escaping (Place?) -> Void) -> Void = { $2(nil) }
    var askWhich: (NSWindow?, _ isAdding: Bool, @escaping (URL?) -> Void) -> Void = { $2(nil) }
    var write: @Sendable (KeptFile, URL) -> SavedListFault? = { file, url in
        do throws(SavedListFault) { try SavedListFile.write(file, to: url) } catch { return error }
        return nil
    }
    var copy: ProcessLabSavedCopy?
    /// Once, after this many seconds. What it gives back stops it.
    var later: (Double, @escaping @MainActor () -> Void) -> () -> Void = { seconds, run in
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { run() }
        }
        return { task.cancel() }
    }
    var loadRecents: () -> [String] = { [] }, saveRecents: ([String]) -> Void = { _ in }
    var announce: (String) -> Void = { _ in }

    static func live() -> Self {
        var hands = Self()
        (hands.ask, hands.askWhere, hands.askWhich) = (ProcessLabSavedPanels.ask, ProcessLabSavedPanels.askWhere, ProcessLabSavedPanels.askWhich)
        hands.copy = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map { ProcessLabSavedCopy(folder: $0.appendingPathComponent("Prosper/Process Lab", isDirectory: true)) }
        (hands.loadRecents, hands.saveRecents) = ({ Preferences.processLabRecentLists }, { Preferences.processLabRecentLists = $0 })
        hands.announce = { ProcessListSaver.shared.announce($0) }
        return hands
    }
}

// MARK: - The panels of macOS

@MainActor
enum ProcessLabSavedPanels {
    // Each only on a window that is on screen: a sheet would bring it there.
    static func ask(_ window: NSWindow?, _ question: ProcessLabSavedQuestion, _ answer: @escaping (ProcessLabSavedQuestion.Answer) -> Void) {
        guard let window, window.isVisible else { return answer(.cancel) }
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (question.title, question.text)
        for button in question.buttons { alert.addButton(withTitle: button.title).hasDestructiveAction = button.answer == .delete }
        alert.beginSheetModal(for: window) { response in
            let at = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            answer(question.buttons.indices.contains(at) ? question.buttons[at].answer : .cancel)
        }
    }

    static func askWhere(_ window: NSWindow?, _ name: String, _ answer: @escaping (ProcessLabSavedHands.Place?) -> Void) {
        guard let window, window.isVisible else { return answer(nil) }
        let panel = NSSavePanel(), row = ProcessLabSavedPanelRow()
        panel.isExtensionHidden = false
        panel.canSelectHiddenExtension = false
        panel.accessoryView = row
        if let type = UTType(filenameExtension: SavedListFile.ending) { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = name
        panel.beginSheetModal(for: window) { [row] result in
            answer(result == .OK ? panel.url.map { .init(url: $0, values: row.values) } : nil)
        }
    }

    /// Every file can be chosen: what it is, its content says.
    static func askWhich(_ window: NSWindow?, _ isAdding: Bool, _ answer: @escaping (URL?) -> Void) {
        guard let window, window.isVisible else { return answer(nil) }
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.allowsMultipleSelection) = (false, false)
        panel.prompt = isAdding ? "Add" : "Open"
        panel.beginSheetModal(for: window) { result in answer(result == .OK ? panel.url : nil) }
    }
}

/// Which values go into the file: none, each time anew.
final class ProcessLabSavedPanelRow: NSView {
    static let warning = "Values can be private. Without them the list has only names, addresses and types."
    let numbers = NSButton(checkboxWithTitle: "Save the values last read too", target: nil, action: nil)
    let texts = NSButton(checkboxWithTitle: "Also texts and bytes", target: nil, action: nil)

    var values: KeptFileValues { numbers.state != .on ? .none : texts.state == .on ? .all : .numbers }

    init() {
        super.init(frame: .zero)
        (numbers.target, numbers.action) = (self, #selector(turned))
        let warning = NSTextField(wrappingLabelWithString: Self.warning)
        warning.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        warning.isSelectable = false
        warning.preferredMaxLayoutWidth = 380
        let all = NSStackView(views: [numbers, texts, warning])
        (all.orientation, all.alignment, all.spacing) = (.vertical, .leading, 8)
        all.translatesAutoresizingMaskIntoConstraints = false
        addSubview(all)
        NSLayoutConstraint.activate([
            all.topAnchor.constraint(equalTo: topAnchor, constant: 12), bottomAnchor.constraint(equalTo: all.bottomAnchor, constant: 12),
            all.centerXAnchor.constraint(equalTo: centerXAnchor), all.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
        ])
        turned()
        frame.size = fittingSize
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @objc func turned() {
        texts.isEnabled = numbers.state == .on
        if !texts.isEnabled { texts.state = .off }
    }
}
