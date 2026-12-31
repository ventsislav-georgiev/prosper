import AppKit
import StatsCore
import SwiftUI

/// #3430: what is known of a program that has ended.
struct ProcessEnded {
    let id: ProcessIdentity, name: String
    var path: String?, user: String?, parent: ProcessLogEntry.Parent?
    /// The entry of its end, if the log saw it.
    var end: ProcessLogEntry?

    init(id: ProcessIdentity, name: String) { (self.id, self.name) = (id, name) }

    /// Each fact from the first source that has it: the log's entry of the end, the row of the list, another entry.
    init(id: ProcessIdentity, name: String?, row: ProcessRow?, entry: ProcessLogEntry?, end: ProcessLogEntry?) {
        self.init(id: id, name: end?.name ?? entry?.name ?? row?.name ?? name ?? "")
        path = end?.path ?? entry?.path ?? row?.path
        user = end?.user ?? entry?.user ?? row.map { $0.user ?? "\($0.userID)" }
        parent = end?.parent ?? entry?.parent ?? row.flatMap { $0.parentPID > 0 ? .init(pid: $0.parentPID, name: nil) : nil }
        self.end = end
    }
}

@MainActor
final class ProcessEndedModel: ObservableObject, ProcessAddressModel {
    static func key(_ asked: ProcessEnded) -> ProcessIdentity { asked.id }
    static let gone = "The file is not there any more."

    let ended: ProcessEnded
    @Published private(set) var icon: NSImage = ProcessIcons.general
    @Published private(set) var said: String?
    private let icons: ProcessIcons, reveal: (URL) -> Void, isThere: @Sendable (String) -> Bool
    private var isStopped = false

    init(_ ended: ProcessEnded, icons: ProcessIcons, reveal: @escaping (URL) -> Void, isThere: @escaping @Sendable (String) -> Bool) {
        (self.ended, self.icons, self.reveal, self.isThere) = (ended, icons, reveal, isThere)
        icons.use(points: 32)
        icons.onCome = { [weak self] in self?.look() }
    }

    var name: String { ended.name.isEmpty ? "A program without a known name" : ProcessLogWords.text(ended.name) }
    var title: String { "\(name) (\(ended.id.pid)), Ended" }
    func start() { look() }
    func stop() {
        isStopped = true
        icons.onCome = nil
    }
    private func look() { icon = icons.image(for: ended.path) }

    /// What it was, then when; what is not known says why.
    var lines: [(title: String, text: String)] {
        let end = ended.end, notSeen = "Not known: Prosper did not see it end"
        let time: String = if let end {
            if let since = end.since, end.time.timeIntervalSince(since) > ProcessLogBook.longest { "Between \(ProcessLogWords.stamp(since)) and \(ProcessLogWords.stamp(end.time))" } else { ProcessLogWords.stamp(end.time) }
        } else { notSeen }
        let lived = end.map { end in ProcessLogWords.whyNoLife(end).map { "Not known: \($0.prefix(1).lowercased())\($0.dropFirst())" } ?? ProcessLogWords.lived(end.lived ?? 0) } ?? notSeen
        return [
            ("Path", ended.path.map(ProcessLogWords.text) ?? "Not known: nobody read it while the program ran"),
            ("PID", "\(ended.id.pid)"),
            ("User", ended.user.map(ProcessLogWords.text) ?? "Not known"),
            ("Parent", ended.parent.map(ProcessLogWords.parent) ?? "Not known"),
            ("Started", ProcessLogWords.stamp(ended.id.started)),
            ("Ended", time),
            ("Lived", lived),
            ("How It Ended", end?.ending.map(ProcessLogWords.whole) ?? (end == nil ? notSeen : "Not known: macOS tells it only for your own programs")),
        ]
    }

    var canShow: Bool { ended.path?.hasPrefix("/") == true }
    /// The disk may not answer, so it is asked beside the main thread.
    func show() {
        guard canShow, let path = ended.path else { return }
        said = nil
        let isThere = isThere
        Task { [weak self] in
            let isFound = await ProcessDetailWork.files { isThere(path) }
            guard let self, !isStopped else { return }
            if isFound { reveal(URL(fileURLWithPath: path)) } else { said = Self.gone }
        }
    }
}

/// #3430: the small windows of ended programs, one for each. They stay when the main window closes, and keep only what they show.
@MainActor
final class ProcessEndedWindows: ProcessAddressWindows<ProcessEndedModel> {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processEndedWindow")
    static let full = "\(most) windows of ended programs are open. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 400 * scale, height: 290 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 300 * scale) }

    /// What the windows ask of this Mac. Until the app sets it: nothing.
    @MainActor final class Ways {
        var reveal: (URL) -> Void = { _ in }, isThere: @Sendable (String) -> Bool = { _ in false }
    }
    let ways: Ways

    init() {
        let ways = Ways()
        self.ways = ways
        super.init(Kind(identifier: Self.themedIdentifier, full: Self.full, frameName: "ProsperProcessEndedWindow",
                        minSize: { ProcessEndedWindows.contentMinSize(scale: $0) }, usualSize: { ProcessEndedWindows.usualSize(scale: $0) },
                        make: { ended, _ in ProcessEndedModel(ended, icons: ProcessIcons(), reveal: { ways.reveal($0) }, isThere: ways.isThere) },
                        view: { AnyView(ProcessEndedView(model: $0)) }))
        // A row of another window that asks for a program that is gone touches no saved frame.
        saved = (rememberFrame, keepFrame)
        (rememberFrame, keepFrame) = ({ _, _ in }, { _ in })
    }
    private var saved: (remember: (NSWindow, NSWindow?) -> Void, keep: (NSWindow) -> Void)?

    func goLive() {
        if let saved { (rememberFrame, keepFrame) = (saved.remember, saved.keep) }
        ways.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        ways.isThere = { FileManager.default.fileExists(atPath: $0) }
    }
}

struct ProcessEndedView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessEndedModel
    @State private var place = ProcessMenuPlace()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(10)) {
                Image(nsImage: model.icon).resizable().aspectRatio(contentMode: .fit).frame(width: sz(32), height: sz(32)).accessibilityHidden(true)
                Text(verbatim: model.name).font(Neon.font(14, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                    .help(Text(verbatim: model.name)).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, sz(12)).padding(.vertical, sz(8))
            VStack(spacing: sz(4)) {
                ForEach(model.lines, id: \.title) { line in
                    HStack(spacing: sz(8)) {
                        Text(line.title).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1).frame(width: sz(86), alignment: .trailing).accessibilityHidden(true)
                        ProcessValue(title: line.title, text: line.text, isPlain: true, isPath: line.title == "Path", hint: line.text)
                    }
                }
            }
            .padding(.horizontal, sz(12))
            Spacer(minLength: sz(6))
            if let said = model.said {
                Text(said).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, sz(12)).padding(.bottom, sz(4))
            }
            HStack(spacing: sz(8)) {
                Spacer(minLength: 0)
                ProcessButton(title: "Show in Finder", isOn: model.canShow) { model.show() }.help(model.canShow ? "Selects the program's file" : "Show in Finder: the path is not known")
                ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window (Escape)")
                    .background(ProcessMenuAnchor(place: place))
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
            .background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
        .background(SettingsBackground())
    }
}
