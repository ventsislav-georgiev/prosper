import AppKit
import Combine
import StatsCore
import SwiftUI

/// #3562: the windows with the bytes of a region, one for each, for one program at a time; a program whose access has ended can still have
/// its old ones here. They tell the desk which of them are there, so that the last one that is closed ends the access.
@MainActor
final class ProcessBytesWindows {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processBytesWindow")
    static let most = 5
    static let full = "\(most) windows with memory are open. Close one first."

    private struct Entry {
        let window: NSWindow, model: ProcessBytesModel
        var observers: [NSObjectProtocol] = []
    }
    private var entries: [Entry] = []
    private weak var newest: NSWindow?
    let desk: ProcessMemoryDesk
    /// #3565: the window with the texts asks over the same one.
    let line: ProcessBytesLine
    /// #3566: opens the window with the texts of this program. The answer: why not.
    var onTexts: (ProcessLabChoice, @escaping @Sendable () async -> MemoryMapReading?) -> String? = { _, _ in nil }
    private var states: AnyCancellable?

    var extLive = false { didSet { if !extLive { close { _ in true } } } }
    var windows: [(window: NSWindow, model: ProcessBytesModel)] { entries.map { ($0.window, $0.model) } }

    // Seams: a row orders no window front and touches no saved frame.
    var user = getuid()
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void = { window, beside in
        if !window.setFrameUsingName(ProcessBytesWindows.frameName) { window.centerOnScreen() }
        guard let beside else { return }
        window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
    }
    var keepFrame: (NSWindow) -> Void = { $0.saveFrame(usingName: ProcessBytesWindows.frameName) }
    var begin: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    var makeSave: (ProcessBytesSave) -> ProcessBytesSaveSheet = { .live($0) }
    private static let frameName = "ProsperProcessBytesWindow"

    init(_ desk: ProcessMemoryDesk) {
        (self.desk, line) = (desk, ProcessBytesLine(desk))
        // It comes before `state` is set; program and reader are set before it.
        states = desk.$state.sink { [weak self] in self?.take($0) }
    }

    /// Asks the person, if this program is not open already, and opens the window; or brings the one that shows this region to the front.
    /// The answer: why not, or nil.
    /// `bytes`: of the region, to be chosen (#3565).
    func open(_ program: ProcessLabChoice, _ region: StatsCore.MemoryRegion, in map: MemoryMapReading, readMap: @escaping @Sendable () async -> MemoryMapReading?,
              at bytes: ClosedRange<UInt64>? = nil) -> String? {
        guard extLive else { return ProcessMemoryDesk.isOff }
        if let entry = entries.first(where: { $0.model.program.isSame(program) && $0.model.shows(region.address) }) {
            present(entry.window)
            if let bytes { entry.model.go(to: bytes) }
            return nil
        }
        guard entries.count < Self.most else { return Self.full }
        if let why = desk.open(program) { return why }
        let model = ProcessBytesModel(program, region, in: map, source: ProcessBytesSource(line: line, program: program), readMap: readMap), window = Self.build(model)
        model.onCancel = { [weak self] in self?.desk.cancel() }
        model.onSave = { [weak self, weak model, weak window] in if let self, let model, let window { save(model, window) } }
        model.onTexts = { [weak self] in self?.onTexts(program, readMap) }
        model.onAsk = { [weak self] in
            guard let self else { return nil }
            if let why = desk.open(program) { return why }
            hold(program)
            return nil
        }
        rememberFrame(window, newest)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        newest = window
        entries.append(Entry(window: window, model: model, observers: [
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated { if let window { self?.closed(window) } }
            },
        ]))
        hold(program)
        present(window)
        window.makeFirstResponder(nil)
        if let bytes { model.go(to: bytes) }
        return nil
    }

    /// #3563: one for each window. It counts for nothing at the desk: the access ends with the windows, whatever is being saved.
    private(set) var saves: [ObjectIdentifier: ProcessBytesSaveSheet] = [:]
    private func save(_ model: ProcessBytesModel, _ window: NSWindow) {
        let place = ObjectIdentifier(window)
        guard saves[place] == nil, let range = model.rangeToSave else { return }
        let sheet = makeSave(ProcessBytesSave(range, of: model))
        sheet.onLeave = { [weak self] in self?.saves[place] = nil }
        saves[place] = sheet
        begin(sheet, window)
        sheet.focusCancel()
    }

    /// The windows of this program have the access now; old ones of another hold nothing up. First those, or the desk would see none.
    private func hold(_ program: ProcessLabChoice) {
        for entry in entries where entry.model.program.isSame(program) {
            desk.opened(entry.model)
            entry.model.take(desk.state)
        }
        for entry in entries where !entry.model.program.isSame(program) { desk.closed(entry.model) }
    }

    /// The states are of the program that the desk has; without one, of nobody's any more.
    private func take(_ state: ProcessMemoryDesk.State) {
        for entry in entries where desk.program?.isSame(entry.model.program) != false {
            // #3565: asked for again from a window of the other kind: these have the access too.
            if state == .asking { desk.opened(entry.model) }
            entry.model.take(state)
        }
    }

    /// The window of the program is closed.
    func close(of id: ProcessIdentity) { close { $0.program.id == id } }
    private func close(_ which: (ProcessBytesModel) -> Bool) { for entry in entries where which(entry.model) { entry.window.close() } }
    func follow(onTop: Bool) { for entry in entries { entry.window.keep(onTop: onTop) } }

    private func closed(_ window: NSWindow) {
        guard let place = entries.firstIndex(where: { $0.window === window }) else { return }
        let entry = entries.remove(at: place)
        // #3563: the sheet goes first, and what it has written with it.
        saves[ObjectIdentifier(window)]?.leave()
        for observer in entry.observers { NotificationCenter.default.removeObserver(observer) }
        keepFrame(window)
        entry.model.stop()
        desk.closed(entry.model)
        DockPolicy.windowDidHide(window)
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessBytesModel) -> NSWindow {
        // keepsViews: a new theme or size leaves the bytes, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessBytesView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W, not on Escape
        window.onKey = { [weak model] in model?.key($0) ?? false }
        window.title = model.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        window.setContentSize(ProcessBytesView.usualSize(scale: ThemeRuntime.scale))
        window.contentMinSize = ProcessBytesView.smallestSize(scale: ThemeRuntime.scale)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its bytes
        return window
    }
}

/// From top to bottom: the ways to a place, how the access stands, why a way led nowhere, the bytes, the region.
struct ProcessBytesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessBytesModel
    static let voice = "Address to go to"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 520 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 620 * scale, height: 340 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                bar
                access
                if let note = model.note {
                    HStack(spacing: sz(8)) {
                        ProcessLabWrong(text: note.text).frame(maxWidth: .infinity, alignment: .leading)
                        if note.next != nil { ProcessButton(title: "Go There") { [weak model] in model?.goNext() } }
                    }
                }
                if let words = model.blindWords { text(words) }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if let words = model.instead {
                Text(verbatim: words).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let view = model.view {
                ByteViewPane(model: view)
            }
            HStack(spacing: sz(12)) {
                text(model.line, lines: 1).truncationMode(.middle).help(Text(verbatim: model.line))
                Text(verbatim: model.readWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
            .padding(.horizontal, sz(8)).frame(minHeight: sz(22)).background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
        .background(SettingsBackground())
    }

    private var bar: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: "\u{2039}", isOn: !model.back.isEmpty) { [weak model] in model?.goBack() }.help("Back (\u{2318}[)").accessibilityLabel("Back")
            ProcessButton(title: "\u{203A}", isOn: !model.forward.isEmpty) { [weak model] in model?.goForward() }.help("Forward (\u{2318}])").accessibilityLabel("Forward")
            ProcessLabField(prompt: "Go to address", voice: Self.voice, text: model.typed, set: { [weak model] in model?.typed = $0 }, enter: { [weak model] in model?.goTyped() },
                            escape: { [weak model] in model?.escapeField() }, made: { [weak model] in model?.field = $0 })
                .help("Hex, as in 0x1000; decimal with # in front. Return goes there (\u{2318}L)")
            ProcessButton(title: "Refresh", isOn: model.phase != .asking) { [weak model] in model?.refresh() }
                .help(model.old == nil ? "Reads what is on screen again (\u{2318}R)" : "Asks you again, and then reads (\u{2318}R)")
            ProcessButton(title: "Save\u{2026}", isOn: model.rangeToSave != nil) { [weak model] in model?.save() }
                .help("Saves what you selected, or the whole region, to a file; asks you first (\u{2318}S)")
            ProcessButton(title: ProcessDetailModel.findTexts, isOn: model.phase != .asking) { [weak model] in model?.findTexts() }
                .help("Opens the window for texts in the memory of this program")
        }
    }

    @ViewBuilder private var access: some View {
        if model.phase == .asking {
            HStack(spacing: sz(8)) {
                text(ProcessBytesModel.asks)
                ProcessButton(title: "Cancel") { [weak model] in model?.onCancel() }
            }
        } else if let old = model.old {
            HStack(spacing: sz(8)) {
                text(old)
                ProcessButton(title: "Ask Again\u{2026}") { [weak model] in model?.askAgain() }
            }
        }
    }

    private func text(_ words: String, lines: Int = 3) -> some View {
        Text(verbatim: words).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(lines).frame(maxWidth: .infinity, alignment: .leading)
    }
}
